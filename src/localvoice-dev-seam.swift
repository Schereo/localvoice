#if LOCALVOICE_DEV_BUILD
import Foundation

// Dev builds only: dictation end to end without a microphone, the keyboard or the
// permissions they need. With LOCALVOICE_TEST_WAV set, the app records that file instead
// of the microphone (16 kHz mono 16-bit WAV, in 1024-sample blocks at real-time pace, so
// the VAD, the silence cuts and the pause decodes run as for speech), starts a recording
// once the model is ready, ends it a second after the file, and writes the transcript to
// LOCALVOICE_TEST_RESULT instead of inserting it. LOCALVOICE_TEST_QUIT=1 quits afterwards.
// Release builds (build-app.py, and build-dev-app.py under com.localvoice.app, which is
// how build.yml builds tags) compile none of this.

enum DevPipelineTest {
    static var wav: URL? {
        // build-dev-app.py never compiles this for the release identity; this is a
        // second lock on the same door.
        guard Bundle.main.bundleIdentifier != "com.localvoice.app" else { return nil }
        return ProcessInfo.processInfo.environment["LOCALVOICE_TEST_WAV"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
    }

    static var result: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["LOCALVOICE_TEST_RESULT"] ?? "/dev/stdout")
    }

    static var quitsAfterwards: Bool { ProcessInfo.processInfo.environment["LOCALVOICE_TEST_QUIT"] == "1" }

    /// The samples of a 16-bit PCM WAV file, as floats.
    static func samples(_ url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        var offset = 12
        while offset + 8 <= data.count {
            let id = String(decoding: data[offset..<(offset + 4)], as: UTF8.self)
            let size = data[(offset + 4)..<(offset + 8)].withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
            if id == "data" {
                let body = data.subdata(in: (offset + 8)..<min(data.count, offset + 8 + size))
                return body.withUnsafeBytes { raw in
                    (0..<(body.count / 2)).map { Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32768 }
                }
            }
            offset += 8 + size + (size & 1)
        }
        throw CaptureError.openFailed("no PCM data in the test file")
    }

    /// Runs one recording of the file once dictation is ready.
    static func run(_ service: DictationService, input: WavInput, finished: @escaping @Sendable () -> Void) {
        Thread.detachNewThread {
            let started = Date()
            service.handle(.toggle)
            service.waitForCommands()
            while !input.finished { usleep(20_000) }
            usleep(1_000_000)
            service.handle(.finish)
            service.waitForCommands()
            dictationLog.info("Test recording done in \(String(format: "%.2f", Date().timeIntervalSince(started))) s.")
            finished()
        }
    }
}

/// Plays a WAV file into the pipeline as if it were the microphone.
final class WavInput: AudioInput, @unchecked Sendable {
    let streamLock = NSRecursiveLock()
    var device: String?
    var onChunk: (@Sendable ([Float]) -> Void)?
    var onClose: (@Sendable () -> Void)?
    var onFailure: (@Sendable () -> Void)?
    private let samples: [Float]
    private let lock = NSLock()
    private var running = false
    private var done = false

    init(samples: [Float]) {
        self.samples = samples
    }

    var isOpen: Bool { lock.withLock { running } }
    var finished: Bool { lock.withLock { done } }

    func open(prepareNext: Bool) throws {
        guard !isOpen else { return }
        lock.withLock { running = true }
        Thread.detachNewThread { [self] in
            var offset = 0
            let block = MicCapture.blockSize
            while isOpen {
                var chunk = [Float](repeating: 0, count: block)
                if offset < samples.count {
                    let end = min(offset + block, samples.count)
                    chunk.replaceSubrange(0..<(end - offset), with: samples[offset..<end])
                    offset = end
                } else {
                    lock.withLock { done = true }
                }
                onChunk?(chunk)
                usleep(useconds_t(1_000_000 * block / dictationSampleRate))
            }
        }
    }

    func close() {
        lock.withLock { running = false }
        onClose?()
    }

    func prewarm() {}
    func discardStandby() {}
    func restart(device: String?) throws {}
}

/// Writes the transcript to the result file instead of the clipboard ("Copied").
final class FileInsertion: InsertionSystem, @unchecked Sendable {
    let url: URL
    init(url: URL) { self.url = url }
    func saveClipboard() -> ClipboardSnapshot? { nil }
    func copy(_ text: String) -> Bool {
        (try? Data((text + "\n").utf8).write(to: url)) != nil
    }
    func focusedElementAcceptsText() -> Bool { false }
    func sendPaste() {}
    func type(_ text: String) -> Bool { false }
    func restoreClipboard(_ snapshot: ClipboardSnapshot, after delay: TimeInterval) {}
}
#endif
