#if LOCALVOICE_DEV_BUILD
import Foundation

// Dev builds only: dictation end to end without a microphone, the keyboard or the
// permissions they need. With LOCALVOICE_TEST_WAV set, the app records that file instead
// of the microphone (16 kHz mono 16-bit PCM WAV, in 1024-sample blocks at real-time pace,
// so the VAD, the silence cuts and the pause decodes run as for speech), starts a
// recording once the model is ready, ends it a second after the file, and writes the
// transcript to LOCALVOICE_TEST_RESULT instead of inserting it. LOCALVOICE_TEST_QUIT=1
// quits afterwards, with status 1 if the recording did not run to the end of the file.
// A file that cannot be used ends the app at once (status 66): the test never falls
// back to the real microphone and clipboard.
// Release builds (build-app.py, and build-dev-app.py under com.localvoice.app, which is
// how build.yml builds tags) compile none of this.

enum DevPipelineTest {
    static var wav: URL? {
        // build-dev-app.py never compiles this for the release identity; this is a
        // second lock on the same door.
        guard Bundle.main.bundleIdentifier != "com.localvoice.app" else { return nil }
        return ProcessInfo.processInfo.environment["LOCALVOICE_TEST_WAV"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
    }

    /// The file's samples, read and checked once; nil when no file test was asked for.
    /// Everything the test switches off (permissions, the microphone, the clipboard)
    /// hangs on this, so an unusable file ends the app here.
    static let recording: [Float]? = {
        guard let wav else { return nil }
        do {
            return try samples(wav)
        } catch {
            let message = "LOCALVOICE_TEST_WAV cannot be used: \(error)"
            dictationLog.error(message)
            FileHandle.standardError.write(Data((message + "\n").utf8))
            exit(66)
        }
    }()

    /// What the app exits with after the file test (LOCALVOICE_TEST_QUIT).
    static let exitStatus = Shared<Int32>(0)

    static var result: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["LOCALVOICE_TEST_RESULT"] ?? "/dev/stdout")
    }

    static var quitsAfterwards: Bool { ProcessInfo.processInfo.environment["LOCALVOICE_TEST_QUIT"] == "1" }

    struct InvalidFile: Error, CustomStringConvertible {
        let description: String
    }

    /// The samples of a 16 kHz mono 16-bit PCM WAV file, as floats. Anything else is
    /// refused: at another rate or width the pipeline would hear noise or chipmunks.
    static func samples(_ url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        func tag(_ offset: Int) -> String { String(decoding: data[offset..<(offset + 4)], as: UTF8.self) }
        func u16(_ offset: Int) -> Int {
            data[offset..<(offset + 2)].withUnsafeBytes { Int(UInt16(littleEndian: $0.loadUnaligned(as: UInt16.self))) }
        }
        func u32(_ offset: Int) -> Int {
            data[offset..<(offset + 4)].withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        }
        guard data.count >= 12, tag(0) == "RIFF", tag(8) == "WAVE" else {
            throw InvalidFile(description: "not a WAV file")
        }
        var format: (encoding: Int, channels: Int, rate: Int, bits: Int)?
        var offset = 12
        while offset + 8 <= data.count {
            let id = tag(offset)
            let size = u32(offset + 4)
            let body = offset + 8
            if id == "fmt ", size >= 16, body + 16 <= data.count {
                format = (u16(body), u16(body + 2), u32(body + 4), u16(body + 14))
            } else if id == "data" {
                guard let format else { throw InvalidFile(description: "no format before the audio data") }
                guard format.encoding == 1, format.channels == 1, format.rate == dictationSampleRate,
                      format.bits == 16 else {
                    throw InvalidFile(description: "expected 16 kHz mono 16-bit PCM, got format \(format.encoding), "
                        + "\(format.channels) channel(s), \(format.rate) Hz, \(format.bits) bit")
                }
                let audio = data.subdata(in: body..<min(data.count, body + size))
                guard audio.count >= 2 else { throw InvalidFile(description: "no audio data") }
                return audio.withUnsafeBytes { raw in
                    (0..<(audio.count / 2)).map { Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32768 }
                }
            }
            offset = body + size + (size & 1)
        }
        throw InvalidFile(description: "no audio data")
    }

    /// Runs one recording of the file once dictation is ready; `finished` hears whether
    /// it ran to the end of the file. A recording that is refused, cancelled or lost
    /// before that ends the run instead of waiting for a file nobody plays.
    static func run(_ service: DictationService, input: WavInput, finished: @escaping @Sendable (Bool) -> Void) {
        Thread.detachNewThread {
            let started = Date()
            service.handle(.toggle)
            service.waitForCommands()
            while !input.finished {
                guard service.isRecording, !service.isRetired else {
                    dictationLog.error("The test recording ended before the file did.")
                    finished(false)
                    return
                }
                usleep(20_000)
            }
            usleep(1_000_000)
            service.handle(.finish)
            service.waitForCommands()
            dictationLog.info("Test recording done in \(String(format: "%.2f", Date().timeIntervalSince(started))) s.")
            finished(!service.isRetired)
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
