import Darwin
import Foundation

// The recording state machine against fakes for the model, the microphone, the pill,
// sounds, media and insertion. Ports tests/test_recording_boundaries.py (the hotkeys.py
// and transcription.py cases) and the settings application of ctrlspeak.py.

final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func add(_ event: String) { lock.withLock { list.append(event) } }
    var all: [String] { lock.withLock { list } }
    func clear() { lock.withLock { list.removeAll() } }
}

final class FakeBackend: SpeechBackend, @unchecked Sendable {
    var supportsStreaming = false
    var streamingChunkMilliseconds = 1120
    var supportsForcedLanguage = true
    var languageBoundToHelper = false
    let events: Events
    var decode: @Sendable ([Float], String) throws -> String = { _, _ in "recognized" }
    var chunk: @Sendable ([Float], Bool) throws -> String = { _, _ in "partial" }
    var finish: @Sendable () throws -> String = { "final" }
    let calls = Shared<[(Int, String)]>([])
    let loads = Shared(0)
    let unloads = Shared(0)

    init(events: Events) { self.events = events }
    var loadError: Error?
    func load() throws {
        if let loadError { throw loadError }
        loads.mutate { $0 += 1 }
        events.add("load")
    }
    func unload() { unloads.mutate { $0 += 1 }; events.add("unload") }
    func close() { events.add("backend-close") }
    func transcribe(_ samples: [Float], language: String) throws -> String {
        calls.mutate { $0.append((samples.count, language)) }
        return try decode(samples, language)
    }
    func startStream(language: String) throws { events.add("stream-start \(language)") }
    func streamChunk(_ samples: [Float], isFinal: Bool) throws -> String {
        events.add(isFinal ? "tail" : "chunk")
        return try chunk(samples, isFinal)
    }
    func finishStream() throws -> String { events.add("final"); return try finish() }
    /// Decodes after the warmup.
    var decodes: [(Int, String)] { Array(calls.value.dropFirst()) }
}

final class FakeInput: AudioInput, @unchecked Sendable {
    let streamLock = NSRecursiveLock()
    var device: String?
    private(set) var isOpen = false
    var onChunk: (@Sendable ([Float]) -> Void)?
    var onClose: (@Sendable () -> Void)?
    var onFailure: (@Sendable () -> Void)?
    let events: Events
    var openError: Error?
    var openGate: DispatchSemaphore?
    var onCloseHook: (() -> Void)?
    /// The stream ends right after it opened, before the recording collects.
    var endsAfterOpen = false
    /// The device of every open.
    let opened = Shared<[String?]>([])
    init(events: Events) { self.events = events }
    func open(prepareNext: Bool) throws {
        openGate?.wait()
        if let openError { throw openError }
        events.add("open")
        opened.mutate { $0.append(device) }
        isOpen = !endsAfterOpen
    }
    func close() {
        guard isOpen else { return }
        isOpen = false
        onCloseHook?()
        events.add("close")
        onClose?()
    }
    func prewarm() { events.add("prewarm") }
    func discardStandby() { events.add("discard-standby") }
    func restart(device: String?) throws {
        events.add("restart \(device ?? "-")")
        self.device = device
        // Reopens what was capturing, as the real one does.
        if isOpen { opened.mutate { $0.append(device) } }
    }
    /// The stream ends on its own, as when the device is unplugged.
    func fail() {
        isOpen = false
        onFailure?()
    }
}

final class FakeOverlay: OverlaySink, @unchecked Sendable {
    let commands = Shared<[String]>([])
    let statuses = Shared<[String]>([])
    func send(_ command: String) {
        if !command.hasPrefix("level") { commands.mutate { $0.append(command) } }
    }
    func showStatus(_ mode: String, detail: String?) { statuses.mutate { $0.append("\(mode) \(detail ?? "")") } }
    var states: [String] { commands.value.filter { $0.hasPrefix("state ") } }
}

final class FakeSounds: SoundPlayer, @unchecked Sendable {
    let events: Events
    init(events: Events) { self.events = events }
    func playStart() { events.add("start-beep") }
    func playStop() { events.add("beep") }
}

final class FakeMedia: MediaControl, @unchecked Sendable {
    let events: Events
    var pauses = false
    var pauseDelay: useconds_t = 0
    init(events: Events) { self.events = events }
    func pausePlaying() -> Bool { usleep(pauseDelay); events.add("paused"); return pauses }
    func resumePaused() { events.add("resume") }
}

final class RecordingInsertion: InsertionSystem, @unchecked Sendable {
    let events: Events
    let texts = Shared<[String]>([])
    var copies = true
    var onCopy: ((String) -> Void)?
    init(events: Events) { self.events = events }
    func saveClipboard() -> ClipboardSnapshot? { nil }
    func copy(_ text: String) -> Bool {
        onCopy?(text)
        texts.mutate { $0.append(text) }
        events.add("clipboard")
        return copies
    }
    func focusedElementAcceptsText() -> Bool { true }
    func sendPaste() { events.add("paste") }
    func type(_ text: String) -> Bool { false }
    func restoreClipboard(_ snapshot: ClipboardSnapshot, after delay: TimeInterval) {}
}

final class FakeStreamingTarget: StreamingTextTarget {
    let current = Shared(true)
    let updates = Shared<[String]>([])

    func isCurrent() -> Bool { current.value }

    func update(_ text: String, while wanted: () -> Bool) -> Bool {
        guard wanted(), isCurrent() else { return false }
        updates.mutate { $0.append(text) }
        return true
    }
}

final class Harness: @unchecked Sendable {
    let events = Events()
    let settings = Shared<[String: String]>([:])
    let backend: FakeBackend
    let input: FakeInput
    let overlay: FakeOverlay
    let sounds: FakeSounds
    let media: FakeMedia
    let insertion: RecordingInsertion
    let gate: SessionGate
    var service: DictationService!
    let changes = Shared<[Bool]>([])
    let idles = Shared(0)
    let ready = DispatchSemaphore(value: 0)
    /// The input devices connected now.
    let devices = Shared(["MacBook Pro-Mikrofon", "Shure MV7"])

    init(model: String = "whisper-turbo", streaming: Bool = false, settings initial: [String: String] = [:],
          gate: SessionGate = SessionGate(), overlay: FakeOverlay = FakeOverlay(),
         streamingTarget: FakeStreamingTarget? = nil,
         pasteFocus: Shared<Bool> = Shared(true),
          configure: (FakeBackend) -> Void = { _ in }) {
        self.gate = gate
        self.overlay = overlay
        backend = FakeBackend(events: events)
        backend.supportsStreaming = streaming
        input = FakeInput(events: events)
        sounds = FakeSounds(events: events)
        media = FakeMedia(events: events)
        insertion = RecordingInsertion(events: events)
        settings.value = initial
        configure(backend)
        let values = settings
        service = DictationService(environment: DictationEnvironment(
            model: model, backend: backend, input: input, vad: LevelVAD(), overlay: overlay, sounds: sounds,
            media: media, insertion: insertion, settings: DictationSettings { values.value[$0] }, gate: gate,
            devices: { [devices] in devices.value }, streamingTarget: { streamingTarget },
            capturePasteTarget: { { pasteFocus.value } }))
        let changes = self.changes, idles = self.idles, ready = self.ready
        service.onRecordingChanged = { value in changes.mutate { $0.append(value) } }
        service.onIdle = { idles.mutate { $0 += 1 } }
        service.onReady = { ready.signal() }
    }

    func start() throws -> Harness {
        service.start()
        try expect(ready.wait(timeout: .now() + 3) == .success, "the service became ready")
        events.clear()
        return self
    }

    func command(_ command: DictationCommand) {
        service.handle(command)
        service.waitForCommands()
    }

    /// Ten speech chunks as if the VAD had heard them.
    func speak(_ chunks: Int = 8, level: Float = 0.2) {
        service.segmenter.appendForTesting((0..<chunks).map { _ in [Float](repeating: level, count: 1024) })
    }

    func stop() { service.stop() }
}

/// Speech wherever a block holds a sample above 0.1.
final class LevelVAD: VoiceActivityDetector {
    func probability(_ block: [Float]) throws -> Float { block.contains { abs($0) > 0.1 } ? 0.9 : 0 }
    func resetStates() throws {}
}

@main
struct DictationTests {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        runSuite("dictation", [
            ("a toggle records, inserts and tells the app once each way", {
                let h = try Harness().start()
                defer { h.stop() }
                h.command(.toggle)
                try expect(h.service.isRecording, "recording")
                h.speak()
                h.command(.toggle)
                try expectEqual(h.insertion.texts.value, ["recognized"])
                try expectEqual(h.changes.value, [true, false])
                try expectEqual(h.overlay.commands.value.prefix(2), ["arm", "show"])
                try expectEqual(h.overlay.states, ["state processing", "state success"])
                try expect(!h.gate.isHeld, "the session gate is free again")
            }),
            ("warmup after loading: half a second of silence in German for Auto", {
                let h = try Harness().start()
                defer { h.stop() }
                try expectEqual(h.backend.calls.value.first.map { "\($0.0) \($0.1)" }, "8000 de")
                try expectEqual(h.backend.loads.value, 1)
                let streaming = try Harness(model: "streaming-fixture", streaming: true).start()
                defer { streaming.stop() }
                try expectEqual(streaming.backend.calls.value.first?.0, 35_840)
                // Nemotron Unified's helper is started for one language: no stand-in for Auto.
                let bound = try Harness(model: "nemotron-unified-0.6b", configure: { $0.languageBoundToHelper = true }).start()
                defer { bound.stop() }
                try expectEqual(bound.backend.calls.value.first.map { "\($0.0) \($0.1)" }, "8000 auto")
            }),
            ("the language is per model and applies between recordings", {
                let h = try Harness(model: "whisper-turbo-q5",
                                    settings: ["language.whisper-turbo-q5": "de"]).start()
                defer { h.stop() }
                h.command(.toggle)
                h.settings.mutate { $0["language.whisper-turbo-q5"] = "en" }
                h.speak()
                h.command(.finish)
                h.command(.toggle)
                h.speak()
                h.command(.finish)
                try expectEqual(h.backend.decodes.map(\.1), ["de", "en"])
                let parakeet = try Harness(model: "parakeet-ultra", settings: ["language.parakeet-ultra": "de"]).start()
                defer { parakeet.stop() }
                parakeet.command(.toggle)
                parakeet.speak()
                parakeet.command(.finish)
                try expectEqual(parakeet.backend.decodes.map(\.1), ["auto"])
            }),
            ("a decode error is reported as failed, not as silence, and logs no words", {
                let logged = Shared<[String]>([])
                DictationLog.shared.sink = { _, message in logged.mutate { $0.append(message) } }
                defer { DictationLog.shared.sink = nil }
                let h = try Harness().start()
                defer { h.stop() }
                h.backend.decode = { _, _ in throw TestFailure(description: "private exception payload") }
                h.command(.toggle)
                h.speak()
                h.command(.finish)
                try expectEqual(h.overlay.states.last, "state failed")
                try expect(h.insertion.texts.value.isEmpty, "nothing inserted")
                let text = logged.value.joined(separator: "\n")
                try expect(text.contains("TestFailure") && !text.contains("private exception payload"), text)
            }),
            ("stop freezes, then closes, beeps, resumes media and drains in that order", {
                let h = try Harness().start()
                defer { h.stop() }
                h.input.onCloseHook = { [service = h.service!] in
                    // A frame may arrive between freeze and teardown; it must be ignored.
                    service.segmenter.collect([Float](repeating: 0.5, count: 1024))
                }
                h.backend.decode = { [events = h.events] samples, _ in events.add("tail \(samples.count)"); return "text" }
                h.command(.toggle)
                h.speak()
                h.command(.finish)
                h.service.waitForMedia()
                let events = h.events.all.filter { $0 != "resume" && $0 != "open" && $0 != "start-beep" }
                try expectEqual(events, ["close", "beep", "tail 8192", "clipboard", "paste"])
                try expectEqual(h.events.all.filter { $0 == "resume" }.count, 1)
                try expect(h.events.all.firstIndex(of: "close")! < h.events.all.firstIndex(of: "resume")!, "resume after close")
            }),
            ("media pause runs beside the microphone open and capture waits for it", {
                let h = try Harness(settings: ["pause-media": "on"]).start()
                defer { h.stop() }
                h.media.pauses = true
                h.media.pauseDelay = 100_000
                h.service.segmenter.collect([Float](repeating: 0.4, count: 1024))  // music before the pause
                h.command(.toggle)
                try expectEqual(Array(h.events.all.prefix(2)), ["open", "paused"])
                try expectEqual(h.service.segmenter.onsetSampleCount, 0, "the music before the pause is dropped")
                h.command(.discard)
                h.service.waitForMedia()
                try expectEqual(h.events.all.filter { ["paused", "resume"].contains($0) }, ["paused", "resume"])
            }),
            ("the pill appears only once capture is live; a failed open says so", {
                let h = try Harness().start()
                defer { h.stop() }
                h.input.openError = CaptureError.openFailed("no microphone")
                h.command(.toggle)
                try expect(!h.service.isRecording, "nothing records")
                try expectEqual(h.overlay.commands.value, ["arm", "disarm"])
                try expectEqual(h.overlay.statuses.value, ["empty Could not start recording"])
                try expect(!h.gate.isHeld, "the gate is free after a failed open")
                try expectEqual(h.changes.value, [], "the app heard nothing")
            }),
            ("a start that records nothing tells the app", {
                let h = try Harness().start()
                defer { h.stop() }
                h.input.openError = CaptureError.timedOut
                h.command(.start)
                try expectEqual(h.idles.value, 1)
            }),
            ("a release ends the recording its press started, even before capture", {
                for (release, inserted) in [(DictationCommand.stop, true), (.cancel, false)] {
                    let h = try Harness().start()
                    defer { h.stop() }
                    let gate = DispatchSemaphore(value: 0)
                    h.input.openGate = gate
                    h.service.handle(.start)
                    h.service.handle(release)
                    h.speak()
                    gate.signal()
                    h.service.waitForCommands()
                    try expectEqual(h.changes.value, [true, false], "\(release)")
                    try expect(!h.service.isRecording, "ended")
                    _ = inserted
                }
            }),
            ("finish and discard before a recording are dropped, not queued", {
                let h = try Harness().start()
                defer { h.stop() }
                h.command(.finish)
                h.command(.discard)
                h.command(.toggle)
                try expect(h.service.isRecording, "the toggle still starts")
            }),
            ("Esc drops queued audio and a late decode without waiting", {
                let h = try Harness().start()
                defer { h.stop() }
                let entered = DispatchSemaphore(value: 0), unblock = DispatchSemaphore(value: 0)
                let count = Shared(0)
                h.backend.decode = { _, _ in
                    if count.mutate({ $0 += 1; return $0 }) == 1 {
                        entered.signal()
                        _ = unblock.wait(timeout: .now() + 2)
                        return "old result"
                    }
                    return "new result"
                }
                h.command(.toggle)
                let old = h.service.segmenter.recordingID
                h.service.segmenter.queueSegment([0.2], chunks: nil)
                try expect(entered.wait(timeout: .now() + 1) == .success, "decoding")
                h.service.segmenter.queueSegment([0.3], chunks: nil)
                h.service.jobs.put(TranscriptionJob(recordingID: old, kind: .preview, audio: [0.4]))
                h.speak()
                h.command(.discard)
                try expectEqual(h.service.jobs.unfinishedTasks, 1, "only the running decode is left")
                try expect(!h.service.isRecording && h.events.all.contains("close"), "frozen and closed")
                try expectEqual(h.overlay.states.last, "state cancelled")
                h.command(.toggle)
                h.service.endRecording(old, discard: true)  // a delayed command for the old recording
                try expect(h.service.isRecording, "the new recording is untouched")
                unblock.signal()
                h.speak()
                h.command(.finish)
                try expectEqual(h.insertion.texts.value, ["new result"])
                try expectEqual(h.backend.decodes.count, 2)
            }),
             ("a streaming cancel in standby never finalizes or closes", {
                let h = try Harness(model: "streaming-fixture", streaming: true, settings: ["mic-standby": "on"]).start()
                defer { h.stop() }
                h.command(.toggle)
                h.service.segmenter.collect([Float](repeating: 0.2, count: 1024))
                try expect(h.service.segmenter.streamingBufferedSamples > 0, "buffered")
                h.command(.discard)
                try expect(!h.events.all.contains("final") && !h.events.all.contains("chunk"), "\(h.events.all)")
                try expect(!h.events.all.contains("close") && !h.events.all.contains("open"), "standby stays open")
                try expectEqual(h.service.segmenter.streamingBufferedSamples, 0)
             }),
            ("a paste-only prompt receives live words before release, with no duplicate final paste", {
                let focused = Shared(true)
                let h = try Harness(streaming: true, settings: ["live-text": "on"],
                                    pasteFocus: focused) { backend in
                    backend.streamingChunkMilliseconds = 64
                    backend.chunk = { _, _ in "Hallo" }
                    backend.finish = { "Hallo Welt" }
                }.start()
                defer { h.stop() }
                for keepsFocus in [true, false] {
                    focused.value = true
                    h.events.clear()
                    h.insertion.texts.value = []
                    h.command(.start)
                    try expect(h.service.isRecording, "missing live target must not prevent capture")
                    h.input.onChunk?([Float](repeating: 0.1, count: 1024))
                    h.service.jobs.join()
                    try expectEqual(h.insertion.texts.value, ["Hallo"])
                    try expect(h.events.all.contains("paste"), "first word reached prompt during capture")
                    focused.value = keepsFocus
                    h.command(.stop)
                    try expectEqual(h.insertion.texts.value, keepsFocus ? ["Hallo", " Welt"] : ["Hallo"])
                    try expectEqual(h.events.all.filter { $0 == "paste" }.count, keepsFocus ? 2 : 1)
                }
            }),
            ("one shortcut streams or inserts at finish according to the preference at start", {
                let target = FakeStreamingTarget()
                let h = try Harness(streaming: true, streamingTarget: target) { backend in
                    backend.streamingChunkMilliseconds = 64
                }.start()
                defer { h.stop() }
                let chunk = [Float](repeating: 0.1, count: 1024)
                h.command(.start)
                h.settings.mutate { $0["live-text"] = "on" }
                h.input.onChunk?(chunk)
                h.service.jobs.join()
                try expectEqual(target.updates.value, [])
                h.command(.stop)
                try expectEqual(h.insertion.texts.value, ["final"])
                h.command(.toggle)
                h.input.onChunk?(chunk)
                h.service.jobs.join()
                try expectEqual(target.updates.value, ["partial"])
                h.command(.toggle)
                try expectEqual(target.updates.value, ["partial", "final"])
                try expectEqual(h.insertion.texts.value, ["final"], "live text is not pasted twice")
            }),
            ("spoken corrections replace the original selection, including final revisions", {
                var field = "📅 Bis Freitag um zehn."
                let selected = (field as NSString).range(of: "Freitag")
                var stream = StreamingTranscript(selection: selected, in: field)
                func update(_ text: String) {
                    if let (range, replacement) = stream.edit(text, in: field) {
                        field = (field as NSString).replacingCharacters(in: range, with: replacement)
                    }
                }
                update("")
                try expectEqual(field, "📅 Bis Freitag um zehn.")
                update("Mont")
                try expectEqual(field, "📅 Bis Mont um zehn.")
                let edited = "📅 Dann bis Mont um zehn."
                try expect(stream.userEdited(from: field, to: edited), "unrelated edit moves the range")
                field = edited
                update("Montag")
                try expectEqual(field, "📅 Dann bis Montag um zehn.")
                try expect(!stream.userEdited(from: field, to: "📅 Dann bis Dienstag um zehn."), "manual replacement is protected")
                update("")
                try expectEqual(field, "📅 Dann bis Freitag um zehn.", "empty final restores the original")
                var caret = StreamingTranscript(selection: NSRange(location: 1, length: 0), in: "ac")
                let edit = caret.edit("b", in: "ac")
                try expectEqual(edit?.0, NSRange(location: 1, length: 0))
                try expectEqual(edit?.1, "b")
            }),
             ("live output appends at the end and preserves edits inside the field", {
                 var field = "Draft:"
                 var stream = StreamingTranscript(selection: NSRange(location: field.utf16.count, length: 0), in: field)
                 func update(_ text: String) {
                     if let (range, replacement) = stream.edit(text, in: field) {
                         field = (field as NSString).replacingCharacters(in: range, with: replacement)
                     }
                 }
                 update("Ich war bei Cairo")
                 try expectEqual(field, "Draft: Ich war bei Cairo")
                 var before = field
                 field = "Mein Entwurf: Ich war bei Cairo"
                 stream.userEdited(from: before, to: field)
                 update("Ich war bei Kyrok")
                 try expectEqual(field, "Mein Entwurf: Ich war bei Kyrok")
                 before = field
                 field = "Mein Entwurf: Ich war bei KYROK"
                 stream.userEdited(from: before, to: field)
                 update("Ich war gestern bei Kyrok und Orca")
                 try expectEqual(field, "Mein Entwurf: Ich war bei KYROK und Orca")
                 update("Ich war gestern bei Kyrok und Orca")
                 update("Ich war gestern")
                 update("Ich war gestern bei Kyrok und Orca. Danach war ich zu Hause.")
                 try expectEqual(field, "Mein Entwurf: Ich war bei KYROK und Orca. Danach war ich zu Hause.")

                 let selection = NSRange(location: 1, length: 4)
                 let append = NSRange(location: field.utf16.count, length: 0)
                 let caret = NSRange(location: append.location + 3, length: 0)
                 try expectEqual(StreamingTranscript.selectionAfterEdit(selection, replacing: append,
                                                                       with: caret), selection)
                 try expectEqual(StreamingTranscript.selectionAfterEdit(append, replacing: append,
                                                                       with: caret), caret)
             }),
            ("live output drops an in-flight decode when the field changes", {
                let target = FakeStreamingTarget()
                let entered = DispatchSemaphore(value: 0)
                let resume = DispatchSemaphore(value: 0)
                let h = try Harness(streaming: true, settings: ["live-text": "on"], streamingTarget: target) { backend in
                    backend.streamingChunkMilliseconds = 64
                    backend.chunk = { _, _ in
                        entered.signal()
                        _ = resume.wait(timeout: .now() + 2)
                        return "late text"
                    }
                }.start()
                defer { resume.signal(); h.stop() }
                h.command(.start)
                h.input.onChunk?([Float](repeating: 0.1, count: 1024))
                try expect(entered.wait(timeout: .now() + 2) == .success, "decoder has started")
                target.current.value = false
                try expect(eventually { !h.service.isRecording }, "focus loss closes the recording")
                resume.signal()
                h.service.jobs.join()
                h.service.waitForCommands()
                try expectEqual(target.updates.value, [])
                try expectEqual(h.insertion.texts.value, [])
            }),
            ("streaming: the tail is decoded after close and resume; partials reach the pill", {
                let h = try Harness(model: "streaming-fixture", streaming: true, settings: ["live-preview": "on"]).start()
                defer { h.stop() }
                h.backend.streamingChunkMilliseconds = 64
                h.backend.finish = { "complete [literal]" }
                h.command(.toggle)
                h.service.segmenter.collect([Float](repeating: 0.2, count: 1500))
                h.service.jobs.join()
                try expect(h.overlay.commands.value.contains("partial partial"), "\(h.overlay.commands.value)")
                try expect(h.insertion.texts.value.isEmpty, "not yet inserted")
                h.command(.finish)
                h.service.waitForMedia()
                let order = h.events.all.filter { ["close", "tail", "final", "stream-start auto"].contains($0) }
                try expectEqual(order, ["stream-start auto", "close", "tail", "final"])
                try expectEqual(h.insertion.texts.value, ["complete [literal]"])
            }),
            ("an in-flight preview cannot publish into the next recording", {
                let h = try Harness(settings: ["live-preview": "on"]).start()
                defer { h.stop() }
                let entered = DispatchSemaphore(value: 0), unblock = DispatchSemaphore(value: 0)
                h.backend.decode = { _, _ in entered.signal(); _ = unblock.wait(timeout: .now() + 2); return "stale preview" }
                h.command(.toggle)
                h.service.jobs.put(TranscriptionJob(recordingID: h.service.segmenter.recordingID, kind: .preview,
                                                   audio: [0.5], previewSegment: 0))
                try expect(entered.wait(timeout: .now() + 1) == .success, "decoding")
                h.command(.discard)
                h.command(.toggle)
                unblock.signal()
                h.service.jobs.join()
                try expect(!h.overlay.commands.value.contains("partial stale preview"), "\(h.overlay.commands.value)")
            }),
            ("stop reuses a whole-segment preview after a quiet tail and decodes otherwise", {
                for (quiet, decodes) in [(3, 1), (1, 2)] {
                    let h = try Harness().start()
                    defer { h.stop() }
                    let texts = Shared(["Fertiger Satz.", "Fertiger Satz, und noch mehr."])
                    h.backend.decode = { _, _ in texts.mutate { $0.removeFirst() } }
                    h.command(.toggle)
                    let segmenter = h.service.segmenter
                    h.speak(10)
                    h.service.jobs.put(TranscriptionJob(recordingID: segmenter.recordingID, kind: .preview,
                                                       audio: [Float](repeating: 0.2, count: 10_240),
                                                       previewSegment: 0, previewChunks: 10))
                    h.service.jobs.join()
                    segmenter.appendForTesting((0..<3).map { _ in [Float](repeating: quiet == 3 ? 0.001 : 0.2, count: 1024) },
                                               quietTail: quiet)
                    h.command(.finish)
                    try expectEqual(h.backend.decodes.count, decodes, "quiet tail \(quiet)")
                    try expectEqual(h.insertion.texts.value, [quiet == 3 ? "Fertiger Satz." : "Fertiger Satz, und noch mehr."])
                }
            }),
            ("a preview still decoding at stop is used once it finishes", {
                let h = try Harness().start()
                defer { h.stop() }
                let entered = DispatchSemaphore(value: 0), unblock = DispatchSemaphore(value: 0)
                h.backend.decode = { _, _ in entered.signal(); _ = unblock.wait(timeout: .now() + 2); return "Gerade noch rechtzeitig." }
                h.command(.toggle)
                h.speak(10)
                h.service.jobs.put(TranscriptionJob(recordingID: h.service.segmenter.recordingID, kind: .preview,
                                                   audio: [Float](repeating: 0.2, count: 10_240),
                                                   previewSegment: 0, previewChunks: 10))
                try expect(entered.wait(timeout: .now() + 1) == .success, "decoding")
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { unblock.signal() }
                h.command(.finish)
                try expectEqual(h.backend.decodes.count, 1)
                try expectEqual(h.insertion.texts.value, ["Gerade noch rechtzeitig."])
            }),
            ("a language change drops a preview decoded in the old language", {
                let h = try Harness(settings: ["language.whisper-turbo": "de"]).start()
                defer { h.stop() }
                h.backend.decode = { _, language in "text-\(language)" }
                h.command(.toggle)
                h.speak(10)
                h.service.jobs.put(TranscriptionJob(recordingID: h.service.segmenter.recordingID, kind: .preview,
                                                   audio: [Float](repeating: 0.2, count: 10_240),
                                                   previewSegment: 0, previewChunks: 10))
                h.service.jobs.join()
                try expect(h.service.segmenter.lastPreview != nil, "kept")
                h.command(.discard)
                h.settings.mutate { $0["language.whisper-turbo"] = "en" }
                h.command(.toggle)
                h.speak(10)
                h.command(.finish)
                try expectEqual(h.insertion.texts.value, ["text-en"])
            }),
            ("a pause in speech starts one whole-segment decode, without the live preview", {
                let h = try Harness().start()
                defer { h.stop() }
                let gate = DispatchSemaphore(value: 0)
                h.backend.decode = { _, _ in _ = gate.wait(timeout: .now() + 2); return "x" }
                h.command(.toggle)
                let segmenter = h.service.segmenter
                segmenter.appendForTesting((0..<12).map { _ in [Float](repeating: 0.3, count: 1024) }, quietTail: 3)
                usleep(150_000)
                try expectEqual(h.backend.decodes.count, 0, "still speaking, as far as anyone knows")
                segmenter.appendForTesting([[Float](repeating: 0.001, count: 1024)], quietTail: 4)
                segmenter.signalSpeculate()
                try expect(eventually { h.backend.decodes.count == 1 }, "one decode at the pause")
                try expectEqual(h.backend.decodes[0].0, 13 * 1024)
                gate.signal()
                usleep(150_000)
                try expectEqual(h.backend.decodes.count, 1, "once per pause")
                segmenter.appendForTesting((0..<3).map { _ in [Float](repeating: 0.3, count: 1024) }, quietTail: 0)
                segmenter.appendForTesting((0..<4).map { _ in [Float](repeating: 0.001, count: 1024) }, quietTail: 4)
                segmenter.signalSpeculate()
                try expect(eventually { h.backend.decodes.count == 2 }, "the next pause")
                try expectEqual(h.backend.decodes[1].0, 20 * 1024)
                gate.signal()
                h.command(.discard)
            }),
            ("the live preview shows the confirmed text and the guess", {
                let h = try Harness(settings: ["live-preview": "on"]).start()
                defer { h.stop() }
                h.command(.toggle)
                h.service.segmenter.queueSegment([Float](repeating: 0.2, count: 9000), chunks: nil)
                h.service.jobs.join()
                try expect(h.overlay.commands.value.contains("final recognized"), "\(h.overlay.commands.value)")
                h.command(.discard)
                try expectEqual(Array(h.overlay.commands.value.suffix(3)), ["final", "partial", "state cancelled"])
            }),
            ("the session gate refuses a recording during a model switch and is held until delivery", {
                let h = try Harness().start()
                defer { h.stop() }
                let app = h.gate.tryAcquire()
                try expect(app != nil, "the app takes the gate")
                h.command(.toggle)
                try expect(!h.service.isRecording, "refused")
                try expectEqual(h.overlay.statuses.value, ["empty Model is changing — try again in a moment"])
                h.gate.release(app!)
                h.command(.toggle)
                h.speak()
                let gate = h.gate
                let freeDuringDelivery = Shared(false)
                h.insertion.onCopy = { _ in
                    if let token = gate.tryAcquire() { gate.release(token); freeDuringDelivery.value = true }
                }
                try expect(h.gate.tryAcquire() == nil, "held while recording")
                // Only the claim that holds the gate frees it.
                h.gate.release(app!)
                try expect(h.gate.isHeld, "a released claim cannot free someone else's gate")
                h.command(.finish)
                try expect(!freeDuringDelivery.value, "held until the text is inserted")
                let after = h.gate.tryAcquire()
                try expect(after != nil, "free after delivery")
                h.gate.release(after!)
            }),
            ("start and stop sounds follow the setting", {
                for enabled in [true, false] {
                    let h = try Harness(settings: ["sounds": enabled ? "on" : "off"]).start()
                    defer { h.stop() }
                    h.command(.toggle)
                    h.speak()
                    h.command(.finish)
                    try expectEqual(h.events.all.filter { $0.hasSuffix("beep") }.count, enabled ? 2 : 0)
                }
            }),
            ("delivery outcomes map to the pill", {
                let h = try Harness().start()
                defer { h.stop() }
                h.insertion.copies = false
                h.command(.toggle)
                h.speak()
                h.command(.finish)
                try expectEqual(Array(h.overlay.commands.value.suffix(2)), ["detail Clipboard unavailable", "state empty"])
                h.insertion.copies = true
                h.command(.toggle)
                h.command(.finish)
                try expectEqual(h.overlay.states.last, "state empty", "nothing said")
            }),
            ("idle unload ends the model's helper and the next recording reloads it", {
                let h = try Harness().start()
                defer { h.stop() }
                h.service.idleUnloadOverride = 0.1
                h.service.applySettings()  // wakes the worker
                try expect(eventually { h.service.modelUnloaded }, "unloaded after the idle timeout")
                try expectEqual(h.backend.unloads.value, 1)
                h.command(.toggle)  // the start queues a background reload
                try expect(eventually { !h.service.modelUnloaded }, "reloaded while the user speaks")
                try expectEqual(h.backend.loads.value, 2)
                h.speak()
                h.command(.finish)
                try expectEqual(h.insertion.texts.value, ["recognized"])
            }),
            ("settings: a new microphone applies to the next open, standby opens and closes", {
                let h = try Harness(settings: ["microphone": "built-in"]).start()
                defer { h.stop() }
                try expectEqual(h.input.device, "MacBook Pro-Mikrofon")
                h.settings.mutate { $0["microphone"] = "shure" }
                h.service.applySettings()
                try expectEqual(h.input.device, "Shure MV7")
                try expect(!h.events.all.contains { $0.hasPrefix("restart") }, "on demand: nothing to restart")
                h.settings.mutate { $0["mic-standby"] = "on" }
                h.service.applySettings()
                try expectEqual(h.events.all.suffix(2), ["discard-standby", "open"])
                h.settings.mutate { $0["microphone"] = "system" }
                h.service.applySettings()
                try expectEqual(h.events.all.last, "restart -")
                h.settings.mutate { $0["mic-standby"] = "off" }
                h.service.applySettings()
                try expectEqual(h.events.all.suffix(2), ["close", "prewarm"])
            }),
            ("a recording started right after a settings change already has the new microphone", {
                let h = try Harness(settings: ["microphone": "built-in"]).start()
                defer { h.stop() }
                // The change and the hotkey arrive back to back, as from Settings and a
                // press right after it; the device lookup behind the change is slow.
                h.settings.mutate { $0["microphone"] = "shure" }
                h.service.settingsChanged()
                h.service.settingsChanged()
                h.service.handle(.toggle)
                h.service.waitForCommands()
                try expect(h.service.isRecording, "recording")
                try expectEqual(h.input.opened.value, ["Shure MV7"], "the recording opened the previous microphone")
            }),
            ("a wedged insertion is reported; its recording neither blocks nor pastes into the replacement", {
                let h = try Harness().start()
                let wedged = DispatchSemaphore(value: 0)
                h.service.onWedged = { wedged.signal() }
                let entered = DispatchSemaphore(value: 0), unblock = DispatchSemaphore(value: 0)
                h.insertion.onCopy = { _ in
                    entered.signal()
                    _ = unblock.wait(timeout: .now() + 10)
                }
                h.service.handle(.toggle)
                try expect(eventually { h.service.isRecording }, "the recording started")
                h.speak()
                h.service.handle(.finish)
                try expect(entered.wait(timeout: .now() + 3) == .success, "the insertion began")
                // Only now does the watchdog get a short limit: the one command it can
                // time out is the stuck insertion, however slowly the ones before it ran.
                try expect(wedged.wait(timeout: .now()) == .timedOut, "reported before anything was stuck")
                h.service.watchdogTimeout = 0.2
                try expect(wedged.wait(timeout: .now() + 3) == .success, "reported")
                try expectEqual(h.overlay.statuses.value.last, "error ")
                try expect(h.gate.isHeld, "the wedged recording still holds the gate")

                // The app's recovery: stop the wedged service, start a fresh one on the
                // same gate and pill. The old insertion is still stuck.
                h.stop()
                try expect(!h.gate.isHeld, "stopping frees the gate of a recording that is being inserted")
                let replacement = Harness(gate: h.gate, overlay: h.overlay)
                _ = try replacement.start()
                defer { replacement.stop() }
                let shown = h.overlay.commands.value.count
                replacement.command(.toggle)
                try expect(replacement.service.isRecording, "the replacement records")

                // The old command comes back to life: no paste, no pill, and the gate
                // stays with the recording that holds it now.
                unblock.signal()
                try expect(eventually { h.events.all.contains("clipboard") }, "the old copy returned")
                usleep(100_000)
                try expect(!h.events.all.contains("paste"), "the retired recording pasted: \(h.events.all)")
                try expect(h.gate.isHeld, "the old command released the replacement's gate")
                try expectEqual(Array(h.overlay.commands.value.dropFirst(shown)), ["arm", "show"],
                                "only the replacement draws on the pill")
                replacement.speak()
                replacement.command(.finish)
                try expectEqual(replacement.insertion.texts.value, ["recognized"])
                try expect(!h.gate.isHeld, "free after the replacement's delivery")
            }),
            ("stopping wakes a recording that waits for a decode that never returns", {
                let h = try Harness().start()
                let entered = DispatchSemaphore(value: 0), unblock = DispatchSemaphore(value: 0)
                let first = Shared(true)
                h.backend.decode = { _, _ in
                    if first.mutate({ let was = $0; $0 = false; return was }) {
                        entered.signal()
                        _ = unblock.wait(timeout: .now() + 10)
                    }
                    return "too late"
                }
                h.service.handle(.toggle)
                try expect(eventually { h.service.isRecording }, "the recording started")
                h.service.segmenter.queueSegment([Float](repeating: 0.2, count: 9000), chunks: nil)
                try expect(entered.wait(timeout: .now() + 2) == .success, "decoding")
                h.speak()
                let finished = Shared(false)
                h.service.commandFinished = { name in if name == "finish" { finished.value = true } }
                h.service.handle(.finish)
                try expect(eventually { h.events.all.contains("beep") }, "the finish waits for its jobs")
                h.stop()
                // The tail is queued after the decoder was told to stop: the waiting
                // command must still return.
                try expect(eventually(2) { finished.value }, "the finish returned although its decode did not")
                try expect(!h.gate.isHeld, "gate free")
                unblock.signal()
                usleep(100_000)
                try expect(h.insertion.texts.value.isEmpty, "nothing inserted after the stop")
                try expectEqual(h.service.transcript, [], "a late decode is not published")
            }),
            ("a stopped service opens no microphone and calls nobody", {
                let h = try Harness().start()
                h.command(.toggle)
                h.command(.discard)
                h.events.clear()
                h.changes.value = []
                // A start already on its way waits for the microphone lock while the
                // service stops.
                h.input.streamLock.lock()
                h.service.handle(.start)
                usleep(100_000)
                let stopped = DispatchSemaphore(value: 0)
                Thread.detachNewThread { h.stop(); stopped.signal() }
                usleep(100_000)
                h.input.streamLock.unlock()
                try expect(stopped.wait(timeout: .now() + 3) == .success, "stopped")
                usleep(150_000)
                try expect(!h.input.isOpen, "the microphone opened after the stop: \(h.events.all)")
                try expect(!h.service.isRecording && !h.gate.isHeld, "nothing records, gate free")
                try expectEqual(h.changes.value, [], "the app heard nothing from the stopped service")
                try expectEqual(h.idles.value, 0, "nor that the start came to nothing")
                h.service.applySettings()
                try expect(!h.events.all.contains("prewarm") && !h.events.all.contains("open"), "\(h.events.all)")
            }),
            ("stopping while media is being paused still resumes it, and waits for that", {
                let h = try Harness(settings: ["pause-media": "on"]).start()
                h.media.pauses = true
                h.media.pauseDelay = 300_000
                h.service.handle(.toggle)
                usleep(50_000)  // the pause is in flight
                h.stop()
                try expectEqual(h.events.all.filter { ["paused", "resume"].contains($0) }, ["paused", "resume"],
                                "the resume ran before stop returned")
            }),
            ("standby: a microphone that is not open is opened for the recording", {
                let h = Harness(settings: ["mic-standby": "on"])
                h.input.openError = CaptureError.timedOut
                _ = try h.start()
                defer { h.stop() }
                try expect(!h.input.isOpen, "the standby open failed")
                // Still failing: the recording does not start on a dead stream.
                h.command(.toggle)
                try expect(!h.service.isRecording, "no recording without a microphone")
                try expectEqual(h.overlay.statuses.value, ["empty Could not start recording"])
                try expect(!h.gate.isHeld, "gate free")
                h.input.openError = nil
                h.command(.toggle)
                try expect(h.service.isRecording && h.input.isOpen, "opened on the next try")
                h.speak()
                h.command(.finish)
                try expect(h.input.isOpen, "standby keeps it open")
            }),
            ("a capture that ends on its own ends the recording with what was said", {
                let h = try Harness(settings: ["mic-standby": "on"]).start()
                defer { h.stop() }
                h.command(.toggle)
                h.speak()
                h.input.fail()
                h.service.waitForCommands()
                try expect(!h.service.isRecording, "the recording ended")
                try expectEqual(h.insertion.texts.value, ["recognized"])
                try expect(h.input.isOpen, "standby reopened it at once: \(h.events.all)")
                h.command(.toggle)
                try expect(h.service.isRecording, "the next recording runs")
            }),
            ("a capture that ends while the recording starts leaves no recording behind", {
                let h = try Harness().start()
                defer { h.stop() }
                h.input.endsAfterOpen = true
                h.command(.toggle)
                try expect(!h.service.isRecording, "nothing records into a stream that is gone")
                try expectEqual(h.overlay.statuses.value.last, "empty Could not start recording")
                h.input.endsAfterOpen = false
                h.command(.toggle)
                try expect(h.service.isRecording, "the next one records")
            }),
            ("on demand: a capture that ends on its own is reopened by the next recording", {
                let h = try Harness().start()
                defer { h.stop() }
                h.command(.toggle)
                h.speak()
                h.input.fail()
                h.service.waitForCommands()
                try expect(!h.service.isRecording && !h.input.isOpen, "ended, and nothing reopened: \(h.events.all)")
                h.events.clear()
                h.command(.toggle)
                try expect(h.service.isRecording && h.events.all.contains("open"), "the next recording reopens: \(h.events.all)")
            }),
            ("a microphone unplugged after the launch gives way at the next recording, and comes back", {
                let h = try Harness(settings: ["microphone": "shure"]).start()
                defer { h.stop() }
                func notices() -> [String] { h.overlay.commands.value.filter { $0.hasPrefix("show ") } }
                h.command(.toggle)
                h.command(.discard)
                try expectEqual(h.input.opened.value, ["Shure MV7"])
                try expectEqual(notices(), [], "nothing to say while it is connected")

                h.devices.value = ["MacBook Pro-Mikrofon"]
                h.command(.toggle)
                try expect(h.service.isRecording, "it records all the same")
                try expectEqual(h.input.opened.value.last, "MacBook Pro-Mikrofon")
                try expectEqual(notices(), ["show shure not connected — using MacBook Pro-Mikrofon"], "the recording pill opens with it")
                h.command(.discard)
                h.command(.toggle)
                h.command(.discard)
                try expectEqual(notices().count, 1, "said once, not at every recording")

                h.devices.value = ["MacBook Pro-Mikrofon", "Shure MV7"]
                h.command(.toggle)
                h.command(.discard)
                try expectEqual(h.input.opened.value.last, "Shure MV7", "the setting never changed")
                h.devices.value = ["MacBook Pro-Mikrofon"]
                h.command(.toggle)
                try expectEqual(notices().count, 2, "and again when it goes again")
            }),
            ("standby: an unplugged microphone is replaced when its stream ends, a returned one at the next recording", {
                let h = try Harness(settings: ["mic-standby": "on", "microphone": "shure"]).start()
                defer { h.stop() }
                try expectEqual(h.input.opened.value, ["Shure MV7"])
                h.devices.value = ["MacBook Pro-Mikrofon"]
                h.input.fail()
                h.service.waitForCommands()
                try expect(h.input.isOpen, "open again without a recording")
                try expectEqual(h.input.opened.value.last, "MacBook Pro-Mikrofon")
                h.events.clear()
                h.command(.toggle)
                try expect(h.service.isRecording && !h.events.all.contains("open"), "already open: \(h.events.all)")
                h.command(.discard)

                h.devices.value = ["MacBook Pro-Mikrofon", "Shure MV7"]
                h.command(.toggle)
                try expect(h.events.all.contains("restart Shure MV7"), "back on the chosen one: \(h.events.all)")
                try expectEqual(h.input.opened.value.last, "Shure MV7", "and capturing from it")
                try expect(h.service.isRecording, "and recording")
            }),
            ("standby: a microphone chosen during a recording is opened after it", {
                let h = try Harness(settings: ["mic-standby": "on", "microphone": "built-in"]).start()
                defer { h.stop() }
                h.command(.toggle)
                h.settings.mutate { $0["microphone"] = "shure" }
                h.service.applySettings()
                try expect(!h.events.all.contains { $0.hasPrefix("restart") }, "not in the middle of a recording")
                h.speak()
                h.command(.finish)
                try expectEqual(h.events.all.filter { $0.hasPrefix("restart") }, ["restart Shure MV7"])
                h.events.clear()
                h.command(.toggle)
                h.command(.discard)
                try expect(!h.events.all.contains { $0.hasPrefix("restart") }, "once")
            }),
            ("the file test takes only 16 kHz mono 16-bit PCM and gives up when its recording ends early", {
                func wav(rate: Int = 16_000, channels: Int = 1, bits: Int = 16, encoding: Int = 1,
                         samples: [Int16] = [0, 16_384, -32_768]) -> Data {
                    func le<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
                    let audio = samples.reduce(into: Data()) { $0.append(le($1)) }
                    var data = Data("RIFF".utf8) + le(UInt32(36 + audio.count)) + Data("WAVE".utf8)
                    data += Data("LIST".utf8) + le(UInt32(3)) + Data([1, 2, 3, 0])  // an odd chunk before fmt
                    data += Data("fmt ".utf8) + le(UInt32(16)) + le(UInt16(encoding)) + le(UInt16(channels))
                    data += le(UInt32(rate)) + le(UInt32(rate * channels * bits / 8)) + le(UInt16(channels * bits / 8)) + le(UInt16(bits))
                    data += Data("data".utf8) + le(UInt32(audio.count)) + audio
                    return data
                }
                let directory = scratchDirectory("wav")
                func load(_ data: Data) throws -> [Float] {
                    let url = directory.appendingPathComponent("\(UUID().uuidString).wav")
                    try data.write(to: url)
                    return try DevPipelineTest.samples(url)
                }
                try expectEqual(try load(wav()), [0, 0.5, -1])
                for (label, data) in [("44.1 kHz", wav(rate: 44_100)), ("stereo", wav(channels: 2)),
                                      ("24 bit", wav(bits: 24)), ("float", wav(encoding: 3)),
                                      ("empty", wav(samples: [])), ("not a WAV", Data("RIFFxxxxAVI nothing".utf8)),
                                      ("text", Data("hello".utf8))] {
                    do {
                        _ = try load(data)
                        throw TestFailure(description: "\(label) was accepted")
                    } catch is DevPipelineTest.InvalidFile {}
                }
                do {
                    _ = try DevPipelineTest.samples(directory.appendingPathComponent("missing.wav"))
                    throw TestFailure(description: "a missing file was accepted")
                } catch is CocoaError {}

                // The recording is refused (the gate is taken): the run ends, unsuccessfully.
                let h = try Harness().start()
                defer { h.stop() }
                let claim = h.gate.tryAcquire()
                let outcome = Shared<Bool?>(nil)
                DevPipelineTest.run(h.service, input: WavInput(samples: [Float](repeating: 0, count: 160_000))) { outcome.value = $0 }
                try expect(eventually(2) { outcome.value != nil }, "the run hangs when its recording never starts")
                try expectEqual(outcome.value, false)
                h.gate.release(claim!)
            }),
            ("⌥Esc asks the app to stop dictation; stop releases everything", {
                let h = try Harness().start()
                let quit = Shared(false)
                h.service.onQuit = { quit.value = true }
                h.command(.toggle)
                h.command(.quit)
                try expect(quit.value, "asked")
                h.stop()
                try expect(!h.service.isRecording && !h.gate.isHeld, "recording dropped, gate free")
                try expect(h.events.all.contains("close") && h.events.all.contains("backend-close")
                           && h.events.all.contains("discard-standby"), "\(h.events.all)")
                h.service.handle(.toggle)
                try expect(!h.service.isRecording, "a stopped service does not record")
            }),
            ("a model that cannot load reports failure and never opens the microphone", {
                let failed = DispatchSemaphore(value: 0)
                let events = Events()
                let backend = FakeBackend(events: events)
                backend.loadError = EngineError.loadFailed
                let input = FakeInput(events: events)
                let service = DictationService(environment: DictationEnvironment(
                    model: "parakeet-ultra", backend: backend, input: input, vad: nil, overlay: FakeOverlay(),
                    sounds: FakeSounds(events: events), media: FakeMedia(events: events),
                    insertion: RecordingInsertion(events: events), settings: DictationSettings { _ in nil },
                    gate: SessionGate(), devices: { [] }))
                service.onFailed = { failed.signal() }
                service.start()
                try expect(failed.wait(timeout: .now() + 2) == .success, "failed")
                try expect(!events.all.contains("open") && !events.all.contains("prewarm"), "\(events.all)")
                service.stop()
            }),
        ])
    }
}
