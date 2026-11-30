import Darwin
import Foundation

// Dictation in the app: what the Python service did in hotkeys.py, transcription.py and
// ctrlspeak.py. ShortcutController calls the commands; they only enqueue, and one worker
// thread runs them in order, so a press, its release and Esc are handled exactly in the
// order they came. A second thread decodes: the segments the segmenter queues while the
// speaker goes on, the decode at each pause, the live preview, and the tail at the stop.
//
// - start: arm the pill, pause media beside the microphone open, open the microphone
//   (unless it stays open in standby), start capture, play the start sound, show the
//   recording pill once capture is live, start the segment ticker.
// - finish / stop: freeze capture, release the microphone, play the stop sound, resume
//   media, wait for the queued segments and the tail, insert the transcript.
// - discard / cancel: freeze, release, drop everything queued, the pill says cancelled.
// - stop and cancel (hold to talk) queue behind the start of their press, so a release
//   that comes before the microphone has opened still ends the recording it began;
//   finish and discard only act on a recording that collects when they arrive.
// - A command that makes no progress for 90 s is a wedge (the pasteboard, Apple Events):
//   the watchdog shows a pill and reports it, and the app starts a fresh service.

/// Microphone capture as dictation uses it; MicCapture in the app.
protocol AudioInput: AnyObject {
    var streamLock: NSRecursiveLock { get }
    var device: String? { get set }
    var isOpen: Bool { get }
    var onChunk: (@Sendable ([Float]) -> Void)? { get set }
    var onClose: (@Sendable () -> Void)? { get set }
    func open(prepareNext: Bool) throws
    func close()
    func prewarm()
    func discardStandby()
    func restart(device: String?) throws
}

extension MicCapture: AudioInput {}

/// The recording pill, by its line protocol (src/ctrlspeak-overlay.swift).
protocol OverlaySink: AnyObject, Sendable {
    func send(_ command: String)
    /// A short-lived status pill beside the recording one: "empty" with a detail for a
    /// start that failed, "error" for the watchdog.
    func showStatus(_ mode: String, detail: String?)
}

/// Held by a recording from its start until its text is inserted or it is discarded; a
/// model switch takes it too, so neither happens in the middle of the other.
final class SessionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var held = false

    func tryAcquire() -> Bool {
        lock.withLock {
            guard !held else { return false }
            held = true
            return true
        }
    }

    func release() { lock.withLock { held = false } }
    var isHeld: Bool { lock.withLock { held } }
}

struct DictationEnvironment {
    var model: String
    var backend: SpeechBackend
    var input: AudioInput
    var vad: VoiceActivityDetector?
    var overlay: OverlaySink
    var sounds: SoundPlayer
    var media: MediaControl
    var insertion: InsertionSystem
    var settings: DictationSettings
    var gate: SessionGate
    /// The input devices CoreAudio lists (for the microphone setting).
    var devices: () -> [String] = InputDevices.names
}

final class DictationService: @unchecked Sendable {
    static let pauseMediaWait: TimeInterval = 0.5
    static let previewInterval: TimeInterval = 1.0
    static let previewMaximumSeconds = 15.0
    static let previewMinimumSeconds = 0.6
    static let speculateMaximumSeconds = 28.0
    static let segmentTick: TimeInterval = 0.05
    static let readyTimeout: TimeInterval = 120

    let environment: DictationEnvironment
    /// A command running longer than this is a wedge.
    /// Read by the watchdog under its lock; a change applies to the command that is
    /// running, too.
    var watchdogTimeout: TimeInterval {
        get { watch.withLock { watchdogLimit } }
        set {
            watch.withLock {
                watchdogLimit = newValue
                watch.broadcast()
            }
        }
    }
    let segmenter: AudioSegmenter
    let jobs = JobQueue<TranscriptionJob>()
    private let commands = JobQueue<(String, () -> Void)>()
    private let mediaQueue = JobQueue<() -> Void>()

    // Callbacks, called on dictation's own threads.
    /// A recording started (true) or stopped (false) collecting audio.
    var onRecordingChanged: (@Sendable (Bool) -> Void)?
    /// A start came to nothing (the microphone failed to open).
    var onIdle: (@Sendable () -> Void)?
    /// The model loaded and the microphone is prepared: commands are accepted.
    var onReady: (@Sendable () -> Void)?
    /// The model could not be loaded; dictation has stopped.
    var onFailed: (@Sendable () -> Void)?
    /// A command made no progress for 90 s.
    var onWedged: (@Sendable () -> Void)?
    /// ⌥Esc: dictation is to stop.
    var onQuit: (@Sendable () -> Void)?
    /// Test seam: after each finished command.
    var commandFinished: (@Sendable (String) -> Void)?

    // State shared between the threads; guarded by `segmenter.lock` unless noted.
    private var transcribedChunks: [String] = []
    private var failedRecordingID: Int?
    private var livePreviewActive = false
    private(set) var sourceLanguage = "auto"
    private var streamingRecording = false
    private var recordingStartedAt: Date?
    private(set) var micStandby = false
    private var modelLoaded = false
    private(set) var modelUnloaded = false
    private var stopped = false
    // The watchdog's view of the command worker.
    private let watch = NSCondition()
    private var commandStartedAt: Date?
    private var watchdogLimit: TimeInterval = 90
    private var commandName: String?
    private let overlay: OverlayLevels

    init(environment: DictationEnvironment) {
        self.environment = environment
        segmenter = AudioSegmenter(queue: jobs, vad: environment.vad)
        overlay = OverlayLevels(sink: environment.overlay)
        overlay.level = { [weak segmenter] in segmenter?.lastRMS ?? 0 }
        segmenter.onCollectingChanged = { [weak self] value in self?.onRecordingChanged?(value) }
        environment.input.onChunk = { [weak segmenter] chunk in segmenter?.collect(chunk) }
        environment.input.onClose = { [weak segmenter] in segmenter?.clearOnset() }
    }

    var isRecording: Bool { segmenter.isCollecting }
    var isLoaded: Bool { segmenter.lock.withLock { modelLoaded } }
    var transcript: [String] { segmenter.lock.withLock { transcribedChunks } }

    // MARK: Lifecycle

    /// Loads the model on the transcription worker, warms it up, prepares the microphone
    /// and reports ready (or failed).
    func start() {
        sourceLanguage = environment.settings.language(for: environment.model)
        environment.input.device = InputDevices.resolve(environment.settings.microphone, devices: environment.devices)
        dictationLog.info("Capture device: \(environment.input.device ?? "system default")")
        startThread("TranscriptionWorker") { [weak self] in self?.transcriptionWorker() }
        startThread("dictation-worker") { [weak self] in self?.commandWorker() }
        startThread("dictation-watchdog") { [weak self] in self?.watchdog() }
        startThread("dictation-media") { [weak self] in self?.mediaWorker() }
    }

    private func startThread(_ name: String, _ body: @escaping @Sendable () -> Void) {
        let thread = Thread(block: body)
        thread.name = name
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// The model is loaded: open or prepare the microphone, then accept commands.
    private func becameLoaded() {
        let standby = environment.settings.micStandby
        let input = environment.input
        input.streamLock.withLock {
            micStandby = standby
            dictationLog.info("Microphone standby: \(standby ? "on" : "off (on-demand)")")
            if standby {
                do { try input.open(prepareNext: false) } catch {
                    dictationLog.warning("Could not open the microphone for standby: \(error)")
                }
            } else {
                // The first recording gets a capture helper that is already up.
                input.prewarm()
            }
        }
        onReady?()
    }

    /// Ends dictation: a running recording is dropped, the worker stops, the microphone
    /// and the model's helper go. Blocks until done; call it off the main thread.
    func stop() {
        let alreadyStopped: Bool = segmenter.lock.withLock {
            defer { stopped = true }
            return stopped
        }
        guard !alreadyStopped else { return }
        if segmenter.freeze(discard: true) {
            discardPendingJobs()
            segmenter.discardRecording()
            overlay.send("state cancelled")
            environment.gate.release()
        }
        overlay.stopLevels()
        jobs.put(TranscriptionJob(recordingID: -1, kind: .shutdown))
        commands.put(("shutdown", {}))
        watch.lock()
        watch.broadcast()
        watch.unlock()
        environment.input.close()
        environment.input.discardStandby()
        environment.backend.close()
        queueMedia { [media = environment.media] in media.resumePaused() }
    }

    private var isStopped: Bool { segmenter.lock.withLock { stopped } }

    // MARK: Commands

    func handle(_ command: DictationCommand) {
        switch command {
        case .toggle:
            if isRecording { requestEnd("finish") } else { dispatch("activate") { [weak self] in self?.startRecording() } }
        case .start:
            dispatch("start") { [weak self] in
                guard let self else { return }
                self.startRecording()
                // Nothing collects (the microphone failed, the model is loading): the
                // app must not wait for a release that has nothing to end.
                if !self.isRecording { self.onIdle?() }
            }
        case .stop:
            queuedEnd("stop", discard: false)
        case .cancel:
            queuedEnd("release-cancel", discard: true)
        case .finish:
            requestEnd("finish")
        case .discard:
            requestEnd("cancel", discard: true)
        case .quit:
            dictationLog.info("Shutdown requested.")
            onQuit?()
        }
    }

    private func dispatch(_ name: String, _ body: @escaping () -> Void) {
        guard !isStopped else { return }
        commands.put((name, body))
    }

    /// Ends the recording collecting now, never a later one.
    private func requestEnd(_ name: String, discard: Bool = false) {
        let id: Int? = segmenter.lock.withLock { segmenter.isCollecting ? segmenter.recordingID : nil }
        guard let id else { return }
        dispatch(name) { [weak self] in self?.endRecording(id, discard: discard) }
    }

    /// Unlike finish and discard, this does not look at the recording now: it queues
    /// behind the start, so a press shorter than the microphone takes to open still ends
    /// the recording it began.
    private func queuedEnd(_ name: String, discard: Bool) {
        dispatch(name) { [weak self] in
            guard let self else { return }
            let id: Int? = self.segmenter.lock.withLock { self.segmenter.isCollecting ? self.segmenter.recordingID : nil }
            if let id { self.endRecording(id, discard: discard) }
        }
    }

    private func commandWorker() {
        while let (name, body) = commands.get() {
            defer { commands.taskDone() }
            if name == "shutdown" { return }
            watch.lock()
            commandName = name
            commandStartedAt = Date()
            watch.broadcast()
            watch.unlock()
            body()
            watch.lock()
            commandName = nil
            commandStartedAt = nil
            watch.broadcast()
            watch.unlock()
            commandFinished?(name)
        }
    }

    /// Waits until every command queued so far has run (tests).
    func waitForCommands() { commands.join() }
    func waitForMedia() { mediaQueue.join() }

    private func watchdog() {
        watch.lock()
        defer { watch.unlock() }
        while !isStopped {
            guard let started = commandStartedAt else {
                watch.wait()
                continue
            }
            let elapsed = Date().timeIntervalSince(started)
            if elapsed < watchdogLimit {
                _ = watch.wait(until: started.addingTimeInterval(watchdogLimit))
                continue
            }
            dictationLog.error("Watchdog: '\(commandName ?? "?")' has not finished after \(Int(elapsed)) s; "
                + "the audio or clipboard stack is wedged. Restarting dictation.")
            environment.overlay.showStatus("error", detail: nil)
            commandStartedAt = nil
            let report = onWedged
            watch.unlock()
            report?()
            watch.lock()
            return
        }
    }

    // MARK: Media

    private func mediaWorker() {
        while let operation = mediaQueue.get() {
            operation()
            mediaQueue.taskDone()
            if isStopped && mediaQueue.isEmpty { return }
        }
    }

    /// One serial queue: a resume can never overtake its pause, nor the pause of the
    /// recording started right after it, and neither sits in front of the microphone or
    /// the transcription.
    private func queueMedia(_ operation: @escaping () -> Void) {
        mediaQueue.put(operation)
    }

    private func resumePlayback() {
        queueMedia { [media = environment.media] in media.resumePaused() }
    }

    // MARK: Recording

    private func clearTranscriptLocked() {
        transcribedChunks.removeAll()
        segmenter.lastPreview = nil
    }

    private func startRecording() {
        let settings = environment.settings
        let input = environment.input
        guard !segmenter.isCollecting, isLoaded, !isStopped else { return }
        guard environment.gate.tryAcquire() else {
            dictationLog.info("Recording deferred while the model is changing.")
            environment.overlay.showStatus("empty", detail: "Model is changing — try again in a moment")
            return
        }
        // Before the microphone: a Bluetooth input can take seconds to open, and the
        // hotkey still gets an answer within a frame.
        overlay.send("arm")
        var openedOnDemand = false
        var started = false
        defer {
            if !started {
                overlay.send("disarm")
                if segmenter.isCollecting {
                    endRecording(segmenter.recordingID, discard: true)
                } else {
                    input.streamLock.withLock {
                        if openedOnDemand && !micStandby { input.close() }
                    }
                    resumePlayback()
                    segmenter.lock.withLock {
                        recordingStartedAt = nil
                        streamingRecording = false
                    }
                    environment.gate.release()
                }
            }
        }
        do {
            // A language chosen in Settings applies from the next recording on, never
            // in the middle of one.
            let language = settings.language(for: environment.model)
            segmenter.lock.withLock {
                if language != sourceLanguage { segmenter.lastPreview = nil }
                sourceLanguage = language
            }
            var paused: DispatchSemaphore?
            let pausedAny = Shared(false)
            if settings.pauseMedia {
                // Runs while the microphone opens instead of before it.
                let done = DispatchSemaphore(value: 0)
                paused = done
                queueMedia { [media = environment.media] in
                    pausedAny.value = media.pausePlaying()
                    done.signal()
                }
            }
            try input.streamLock.withLock {
                if !micStandby {
                    openedOnDemand = true
                    // Also readies a standby helper for the next recording.
                    try input.open(prepareNext: true)
                }
                if let paused {
                    // Music still playing from the speakers must not open the dictation.
                    _ = paused.wait(timeout: .now() + Self.pauseMediaWait)
                    if pausedAny.value { segmenter.dropPreroll() }
                }
                let backend = environment.backend
                let streaming = backend.supportsStreaming
                try segmenter.lock.withLock {
                    recordingStartedAt = Date()
                    clearTranscriptLocked()
                    streamingRecording = streaming
                    livePreviewActive = streaming && settings.livePreview
                    if modelUnloaded && !streaming {
                        // Reload the idle-unloaded model while the user speaks.
                        jobs.put(TranscriptionJob(recordingID: segmenter.recordingID, kind: .preload))
                    }
                    if streaming {
                        startStreamingLocked(backend)
                    } else {
                        segmenter.startRecording()
                    }
                    if !segmenter.isCollecting { throw CaptureError.exited }
                }
            }
            if settings.sounds { environment.sounds.playStart() }
            // The recording pill only once capture is live: it never claims a recording
            // the microphone is not yet taking. The armed circle grows into it.
            overlay.show()
            if !streamingRecording { startTicker() }
            started = true
        } catch {
            dictationLog.error("Could not start recording (\(type(of: error))).")
            environment.overlay.showStatus("empty", detail: "Could not start recording")
        }
    }

    private func startStreamingLocked(_ backend: SpeechBackend) {
        let jobs = self.jobs
        let segmenter = self.segmenter
        segmenter.startStreaming(chunkMilliseconds: backend.streamingChunkMilliseconds) { audio, isFinal in
            // A bounded backlog, but the tail is never dropped.
            if isFinal || jobs.count < 50 {
                jobs.put(TranscriptionJob(recordingID: segmenter.recordingID, kind: .stream, audio: audio, isFinal: isFinal))
            }
        }
        jobs.put(TranscriptionJob(recordingID: segmenter.recordingID, kind: .streamStart))
    }

    func endRecording(_ id: Int, discard: Bool = false) {
        let input = environment.input
        let valid = segmenter.lock.withLock { segmenter.isCollecting && id == segmenter.recordingID }
        guard valid else { return }
        var resumed = false
        defer {
            if !resumed { resumePlayback() }
            segmenter.lock.withLock {
                recordingStartedAt = nil
                streamingRecording = false
            }
            environment.gate.release()
        }
        guard segmenter.freeze(discard: discard) else { return }
        segmenter.lock.withLock { livePreviewActive = false }
        input.streamLock.withLock {
            if !micStandby { input.close() }
        }
        if discard {
            // The worker may be decoding already; the invalidated recording id keeps it
            // from publishing.
            discardPendingJobs()
            segmenter.lock.withLock { clearTranscriptLocked() }
            segmenter.discardRecording()
            overlay.discard()
            return
        }
        overlay.send("state processing")
        if environment.settings.sounds { environment.sounds.playStop() }
        resumePlayback()
        resumed = true

        let streaming = segmenter.lock.withLock { streamingRecording }
        if streaming {
            segmenter.finishStreaming()
            jobs.put(TranscriptionJob(recordingID: id, kind: .streamFinish))
        } else {
            // Earlier segments and an in-flight preview finish first; that preview may
            // already be the tail's transcript.
            jobs.join()
            segmenter.finishRecording()
        }
        jobs.join()

        let (text, failed) = segmenter.lock.withLock {
            (transcribedChunks.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines),
             failedRecordingID == id)
        }
        if !text.isEmpty {
            deliver(text)
            if failed { overlay.send(OverlayLevels.line("detail", "Some audio could not be transcribed")) }
        } else if failed {
            overlay.send("state failed")
        } else {
            overlay.send("state empty")
        }
    }

    private func deliver(_ text: String) {
        switch Insertion.deliver(text, using: environment.insertion) {
        case .pasted:
            overlay.send("state success")
        case .copied:
            overlay.send("state clipboard")
        case .typed:
            overlay.send(OverlayLevels.line("detail", "Typed — clipboard unavailable"))
            overlay.send("state success")
        case .failed:
            overlay.send(OverlayLevels.line("detail", "Clipboard unavailable"))
            overlay.send("state empty")
        }
    }

    /// Drops waiting jobs once every producer has stopped; a shutdown stays queued.
    private func discardPendingJobs() {
        var keep: [TranscriptionJob] = []
        while let job = jobs.getNow() {
            if job.kind == .shutdown { keep.append(job) }
            jobs.taskDone()
        }
        for job in keep { jobs.put(job) }
    }

    // MARK: The segment ticker

    /// Feeds snapshots of the open segment to the worker while recording: once per pause
    /// in speech (a decode the segment may reuse), and every second for the live preview.
    private func startTicker() {
        let id = segmenter.recordingID
        let live = environment.settings.livePreview
        segmenter.lock.withLock { livePreviewActive = live }
        if live { dictationLog.info("Live transcript preview enabled for this session.") }
        startThread("dictation-segment-ticker") { [weak self] in self?.tick(recording: id) }
    }

    private struct Covered: Equatable {
        var segment: Int
        var speechEnd: Int
    }

    private func tick(recording id: Int) {
        var lastPreview = Date()
        var covered: Covered?
        while true {
            let live = segmenter.lock.withLock { livePreviewActive }
            let timeout = live
                ? min(Self.segmentTick, max(0.01, Self.previewInterval - Date().timeIntervalSince(lastPreview)))
                : Self.segmentTick
            segmenter.waitForSpeculate(timeout: timeout)
            let done: Bool = segmenter.lock.withLock {
                guard segmenter.isCollecting, segmenter.recordingID == id else { return true }
                // Real segments win; enqueueing here is atomic with a freeze.
                guard jobs.unfinishedTasks == 0, !segmenter.audioBuffer.isEmpty else { return false }
                let chunks = segmenter.audioBuffer.count
                let key = Covered(segment: segmenter.segmentsQueued, speechEnd: chunks - segmenter.quietTailChunks)
                let speculate = segmenter.quietTailChunks >= AudioSegmenter.speculateQuietChunks && key != covered
                let periodic = livePreviewActive && Date().timeIntervalSince(lastPreview) >= Self.previewInterval
                guard speculate || periodic else { return false }
                let window = speculate ? Self.speculateMaximumSeconds : Self.previewMaximumSeconds
                guard let snapshot = segmenter.snapshotLocked(seconds: window) else { return false }
                if speculate { covered = key }  // one try per pause, whole or not
                // A tail is only good for the pill.
                if !snapshot.whole && !livePreviewActive { return false }
                lastPreview = Date()
                if Double(snapshot.audio.count) >= Self.previewMinimumSeconds * Double(dictationSampleRate) {
                    if snapshot.whole { covered = key }
                    jobs.put(TranscriptionJob(recordingID: id, kind: .preview, audio: snapshot.audio,
                                              previewSegment: segmenter.segmentsQueued,
                                              previewChunks: snapshot.whole ? chunks : -1))
                }
                return false
            }
            if done { return }
        }
    }

    // MARK: The transcription worker

    private func isCurrentLocked(_ job: TranscriptionJob) -> Bool {
        guard job.recordingID == segmenter.recordingID else { return false }
        if job.kind == .preview {
            return segmenter.isCollecting && job.previewSegment == segmenter.segmentsQueued
        }
        return true
    }

    /// Test seam: seconds instead of the setting's minutes.
    var idleUnloadOverride: TimeInterval?

    private func idleUnloadSeconds() -> TimeInterval {
        if let idleUnloadOverride { return idleUnloadOverride }
        let minutes = environment.settings.idleUnloadMinutes
        return minutes > 0 ? TimeInterval(minutes * 60) : 0
    }

    private func transcriptionWorker() {
        let backend = environment.backend
        do {
            dictationLog.info("Initializing the model in the transcription worker...")
            try backend.load()
        } catch {
            dictationLog.error("The model could not be loaded (\(error)).")
            onFailed?()
            return
        }
        segmenter.lock.withLock {
            modelLoaded = true
            modelUnloaded = false
        }
        dictationLog.info("Model loaded. Ready to record.")
        warmUp()
        becameLoaded()

        var lastActivity = Date()
        while true {
            let unloaded = segmenter.lock.withLock { modelUnloaded }
            let idleLimit = unloaded ? 0 : idleUnloadSeconds()
            let job: TranscriptionJob
            if idleLimit > 0 {
                let remaining = idleLimit - Date().timeIntervalSince(lastActivity)
                if remaining <= 0 {
                    if segmenter.isCollecting {
                        lastActivity = Date()
                    } else {
                        backend.unload()
                        segmenter.lock.withLock { modelUnloaded = true }
                        dictationLog.info("Model unloaded after \(Int((idleLimit / 60).rounded())) min of inactivity to free memory.")
                    }
                    continue
                }
                guard let next = jobs.get(timeout: remaining) else { continue }
                job = next
            } else {
                guard let next = jobs.get() else { continue }
                job = next
            }
            defer { jobs.taskDone() }
            switch job.kind {
            case .shutdown:
                return
            case .idleCheck:
                continue
            case .preload:
                if segmenter.lock.withLock({ modelUnloaded }) {
                    dictationLog.info("Reloading the idle-unloaded model in the background...")
                    do {
                        try backend.load()
                        segmenter.lock.withLock { modelUnloaded = false }
                    } catch {
                        dictationLog.warning("Could not reload the model (\(error)).")
                    }
                }
                lastActivity = Date()
                continue
            default:
                break
            }
            do {
                if segmenter.lock.withLock({ modelUnloaded }) {
                    dictationLog.info("Reloading the idle-unloaded model...")
                    try backend.load()
                    segmenter.lock.withLock { modelUnloaded = false }
                }
                try run(job)
                lastActivity = Date()
            } catch {
                dictationLog.error("Transcription job failed (\(Self.errorName(error))).")
                if job.kind != .preview {
                    segmenter.lock.withLock {
                        if isCurrentLocked(job) { failedRecordingID = job.recordingID }
                    }
                }
            }
        }
    }

    /// The kind of error, never its message (a backend may put words in it).
    static func errorName(_ error: Error) -> String {
        if let error = error as? EngineError { return "\(error)" }
        return String(describing: type(of: error))
    }

    /// One tiny silent pass after loading, so the first dictation does not wait for
    /// shaders or graphs to compile.
    private func warmUp() {
        guard jobs.isEmpty else { return }
        let backend = environment.backend
        var language = segmenter.lock.withLock { sourceLanguage }
        if language == "auto" && backend.supportsForcedLanguage && !backend.languageBoundToHelper { language = "de" }
        let samples = backend.supportsStreaming ? 35_840 : 8_000
        do {
            _ = try backend.transcribe([Float](repeating: 0, count: samples), language: language)
            dictationLog.info("Worker model warmup complete.")
        } catch {
            dictationLog.debug("Skipping the optional model warmup (\(Self.errorName(error))).")
        }
    }

    private func run(_ job: TranscriptionJob) throws {
        let backend = environment.backend
        let current = segmenter.lock.withLock { isCurrentLocked(job) }
        guard current else { return }
        let language = segmenter.lock.withLock { sourceLanguage }
        let text: String?
        switch job.kind {
        case .streamStart:
            try backend.startStream(language: language)
            return
        case .resolved:
            text = job.text
        case .streamFinish:
            text = try backend.finishStream()
        case .stream:
            text = try backend.streamChunk(job.audio, isFinal: job.isFinal)
        default:
            text = job.audio.isEmpty ? nil : try backend.transcribe(job.audio, language: language)
        }
        // Checking and publishing together: Esc or the next recording cannot land in
        // between.
        segmenter.lock.withLock {
            if job.kind == .preview, job.previewChunks >= 0, job.recordingID == segmenter.recordingID,
               job.previewSegment == segmenter.segmentsQueued, language == sourceLanguage {
                // Kept even if stop froze capture mid-decode: this may be the finished
                // transcript of the segment.
                segmenter.lastPreview = SegmentPreview(recordingID: job.recordingID, segment: job.previewSegment,
                                                       chunks: job.previewChunks, text: text ?? "")
            }
            guard isCurrentLocked(job) else { return }
            let text = text ?? ""
            switch job.kind {
            case .preview:
                if !text.isEmpty && livePreviewActive { overlay.send(OverlayLevels.line("partial", text)) }
            case .streamFinish:
                transcribedChunks = text.isEmpty ? [] : [text]
            case .stream:
                if !text.isEmpty {
                    transcribedChunks = [text]
                    if segmenter.isCollecting && livePreviewActive { overlay.send(OverlayLevels.line("partial", text)) }
                }
            default:
                if !text.isEmpty {
                    transcribedChunks.append(text)
                    if segmenter.isCollecting && livePreviewActive {
                        overlay.send(OverlayLevels.line("final", transcribedChunks.joined(separator: " ")))
                        overlay.send("partial")
                    }
                }
            }
        }
    }

    // MARK: Settings

    private let applying = NSLock()
    private var applyPending = false

    /// Brings the running service in line with the settings: the microphone and standby
    /// (both atomic with the recording decisions), and a changed idle-unload timeout.
    /// Bursts of changes are applied once, off the caller's thread.
    func settingsChanged() {
        let start: Bool = applying.withLock {
            defer { applyPending = true }
            return !applyPending
        }
        guard start else { return }
        startThread("apply-settings") { [weak self] in
            guard let self else { return }
            self.applying.withLock { self.applyPending = false }
            self.applySettings()
        }
    }

    func applySettings() {
        guard isLoaded, !isStopped else { return }
        let settings = environment.settings
        let input = environment.input
        let device = InputDevices.resolve(settings.microphone, devices: environment.devices)
        let standby = settings.micStandby
        input.streamLock.withLock {
            if device != input.device {
                dictationLog.info("Capture device changed to: \(device ?? "system default")")
                if segmenter.isCollecting || !micStandby {
                    input.device = device
                } else {
                    do { try input.restart(device: device) } catch {
                        dictationLog.warning("Could not switch the capture device: \(error)")
                    }
                }
            }
            if standby != micStandby {
                micStandby = standby
                dictationLog.info("Microphone standby: \(standby ? "on" : "off (on-demand)")")
                if standby {
                    input.discardStandby()
                    do { try input.open(prepareNext: false) } catch {
                        dictationLog.warning("Could not apply the microphone standby change: \(error)")
                    }
                } else if !segmenter.isCollecting {
                    input.close()
                    input.prewarm()
                }
            }
        }
        // Wake the worker so a new idle-unload timeout applies at once.
        jobs.put(TranscriptionJob(recordingID: -1, kind: .idleCheck))
    }
}

/// The recording pill's commands, and its level meter while a recording runs (25 times a
/// second, from the capture's RMS).
final class OverlayLevels: @unchecked Sendable {
    let sink: OverlaySink
    var level: () -> Float = { 0 }
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.localvoice.overlay-levels")

    init(sink: OverlaySink) {
        self.sink = sink
    }

    /// A protocol line with its text on one line: a newline would end the command.
    static func line(_ command: String, _ text: String) -> String {
        "\(command) \(text.split(whereSeparator: \.isWhitespace).joined(separator: " "))"
            .trimmingCharacters(in: .whitespaces)
    }

    /// The meter: ctrlSPEAK's RMS as a perceptual 0...1 value (-60 dB to -12 dB).
    static func normalized(_ rms: Float) -> Double {
        let decibels = 20 * log10(Double(max(rms, 1e-7)))
        return max(0, min(1, (decibels + 60) / 48))
    }

    func send(_ command: String) {
        if command.hasPrefix("state ") { stopLevels() }
        sink.send(command)
    }

    /// The armed circle (or the hidden pill) grows into the recording pill.
    func show() {
        sink.send("show")
        lock.withLock {
            timer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 0.04)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.sink.send(String(format: "level %.4f", Self.normalized(self.level())))
            }
            self.timer = timer
            timer.resume()
        }
    }

    func stopLevels() {
        lock.withLock {
            timer?.cancel()
            timer = nil
        }
    }

    /// Esc: the transcript lines go and the pill says cancelled.
    func discard() {
        stopLevels()
        sink.send("final")
        sink.send("partial")
        sink.send("state cancelled")
    }
}
