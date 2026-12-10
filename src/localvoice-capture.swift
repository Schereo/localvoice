import CoreAudio
import Darwin
import Foundation

// Microphone capture for dictation. The stream lives in its own small process,
// Contents/Helpers/ctrlspeak-mic (src/ctrlspeak-mic.swift): CoreAudio's HAL has
// deadlocked in its stream teardown (AudioOutputUnitStop -> HALC_ProxyIOContext::
// StopIOProc -> HALB_Mutex::Lock, see docs/how-it-works.md), and a thread stuck in that
// mutex cannot be freed from inside the process that owns the stream, in Swift no more
// than in Python. Releasing the microphone is therefore killing the helper, which the
// kernel always honours at once; the indicator goes out with it.
//
// The helper protocol: `ctrlspeak-mic <rate> <channels> <block> <device | - | --standby>`
// writes raw float32 PCM blocks to stdout and "standby", then "ready" or
// "open-failed: <reason>" to stderr; a standby helper waits for "open <device>" on stdin
// with the HAL connection already made but no stream open (the indicator stays off).

enum InputDevices {
    /// Names that mark a Mac's internal microphone. Localized names keep the model
    /// ("MacBook Pro-Mikrofon"), so the model prefix is the stable part.
    static let builtInMarkers = ["macbook", "built-in", "imac", "mac mini", "mac studio"]

    /// Every device CoreAudio will record from, in system order.
    static func names() -> [String] {
        var listAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var listSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &listAddress, 0, nil, &listSize
        ) == noErr, listSize > 0 else { return [] }
        var deviceIDs = [AudioDeviceID](repeating: 0, count: Int(listSize) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &listAddress, 0, nil, &listSize, &deviceIDs
        ) == noErr else { return [] }

        var names: [String] = []
        for deviceID in deviceIDs {
            var configAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var configSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(deviceID, &configAddress, 0, nil, &configSize) == noErr,
                  configSize > 0 else { continue }
            let bufferList = UnsafeMutableRawPointer.allocate(
                byteCount: Int(configSize), alignment: MemoryLayout<AudioBufferList>.alignment
            )
            defer { bufferList.deallocate() }
            guard AudioObjectGetPropertyData(
                deviceID, &configAddress, 0, nil, &configSize,
                bufferList.assumingMemoryBound(to: AudioBufferList.self)
            ) == noErr else { continue }
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList.assumingMemoryBound(to: AudioBufferList.self))
            guard buffers.reduce(0, { $0 + Int($1.mNumberChannels) }) > 0 else { continue }

            var nameAddress = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var unmanagedName: Unmanaged<CFString>?
            var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            let status = withUnsafeMutablePointer(to: &unmanagedName) { pointer in
                AudioObjectGetPropertyData(deviceID, &nameAddress, 0, nil, &nameSize, pointer)
            }
            if status == noErr, let name = unmanagedName?.takeRetainedValue() {
                names.append(name as String)
            }
        }
        return names
    }

    /// What records for a `microphone` setting with the devices connected now.
    struct Choice: Equatable {
        /// The device's full name, or nil for the system default.
        var device: String?
        /// The microphone the setting names when it is not connected and another one
        /// records in its place.
        var missing: String?

        /// The pill's line for a recording that is not on the chosen microphone.
        var notice: String? {
            guard let missing else { return nil }
            return "\(missing) not connected — using \(device ?? "the default microphone")"
        }
    }

    private static func builtIn(_ inputs: [String]) -> String? {
        inputs.first { name in builtInMarkers.contains { name.lowercased().contains($0) } }
    }

    /// The device for the `microphone` setting, by its full name (re-resolved by the
    /// helper on every open, so it survives replugging), or nil for the system default.
    /// "system" is the default input (with AirPods connected, the AirPods); "built-in"
    /// the Mac's own microphone; anything else a case-insensitive part of a name. A
    /// named microphone that is not connected gives way to the built-in one (the default
    /// input may be AirPods, which the built-in default exists to avoid), and a Mac
    /// without one to the default, so dictation still works. The setting stays as it is:
    /// resolved again with the microphone back, it records again.
    static func resolve(_ setting: String, devices: () -> [String] = names) -> Choice {
        let trimmed = setting.trimmingCharacters(in: .whitespaces)
        let lowered = trimmed.lowercased()
        if lowered.isEmpty || lowered == "system" { return Choice() }
        let inputs = devices()
        if lowered == "built-in" {
            if let name = builtIn(inputs) { return Choice(device: name) }
            dictationLog.warning("No built-in microphone found; using the system default input.")
            return Choice()
        }
        if let name = inputs.first(where: { $0.lowercased().contains(lowered) }) { return Choice(device: name) }
        let fallback = builtIn(inputs)
        dictationLog.warning("The chosen microphone is not connected; using \(fallback == nil ? "the system default input" : "the built-in one").")
        return Choice(device: fallback, missing: trimmed)
    }
}

enum CaptureError: Error, CustomStringConvertible {
    case openFailed(String)
    case exited
    case timedOut
    case helperMissing

    var description: String {
        switch self {
        case let .openFailed(reason): "microphone capture did not start: \(reason)"
        case .exited: "microphone capture did not start: the capture process exited"
        case .timedOut: "microphone capture did not start: timed out while opening the device"
        case .helperMissing: "microphone capture did not start: the capture helper is missing"
        }
    }
}

/// Owns the capture helper: one standby helper waiting for the next recording, the one
/// capturing now, and the reader that hands its blocks to `onChunk`.
final class MicCapture: @unchecked Sendable {
    static let blockSize = 1024
    var startTimeout: TimeInterval = 5

    let helper: URL
    /// Serializes open, close and device changes with the recording decisions around
    /// them.
    let streamLock = NSRecursiveLock()
    private let lock = NSLock()
    private var active: ChildProcess?
    private var standby: ChildProcess?
    private var standbyWanted = true
    /// The device name to open, or nil for the system default.
    var device: String?
    /// Called on the reader thread with every block of the current helper.
    var onChunk: (@Sendable ([Float]) -> Void)?
    /// Called when the microphone was released (the onset roll ends with it).
    var onClose: (@Sendable () -> Void)?
    /// Called on the reader thread when the capturing helper ended on its own (the device
    /// went away, the helper died); not when `close` or `restart` ended it.
    var onFailure: (@Sendable () -> Void)?

    init(helper: URL) {
        self.helper = helper
    }

    var isOpen: Bool { lock.withLock { active?.isRunning ?? false } }
    var activePID: pid_t? { lock.withLock { active?.pid } }
    var standbyPID: pid_t? { lock.withLock { standby?.pid } }

    private func spawn(_ deviceArgument: String) throws -> ChildProcess {
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw CaptureError.helperMissing }
        return try ChildProcess.spawn(helper.path, ["\(dictationSampleRate)", "1", "\(Self.blockSize)", deviceArgument],
                                      input: deviceArgument == "--standby", output: true, errorOutput: true)
    }

    /// Has a standby helper waiting for the next recording: one idle process and no
    /// microphone access until a recording sends it the device.
    func prewarm() { prepareStandby(wanting: true) }

    /// `wanting`: the caller asks for a standby helper (and may bring back a discarded
    /// one); otherwise one is only prepared while it is still wanted.
    private func prepareStandby(wanting: Bool) {
        lock.lock()
        if wanting { standbyWanted = true }
        if !standbyWanted {
            lock.unlock()
            return
        }
        if let standby, standby.isRunning {
            lock.unlock()
            return
        }
        lock.unlock()
        do {
            let process = try spawn("--standby")
            lock.lock()
            let wanted = standbyWanted && standby == nil
            if wanted { standby = process }
            lock.unlock()
            if !wanted { process.kill() }
        } catch {
            dictationLog.warning("Could not prepare a standby capture process: \(error)")
        }
    }

    /// Stops the standby helper (shutdown, or microphone standby turned on); a prewarm
    /// still on its way cannot bring one back.
    func discardStandby() {
        let process: ChildProcess? = lock.withLock {
            standbyWanted = false
            let process = standby
            standby = nil
            return process
        }
        process?.kill()
    }

    /// Starts capturing. `prepareNext` readies a standby helper for the following
    /// recording once this one captures (on-demand recording passes it).
    func open(prepareNext: Bool = false) throws {
        try streamLock.withLock { try openLocked() }
        if prepareNext {
            // Only while a standby helper is still wanted: one discarded meanwhile
            // (shutdown, standby mode) stays gone.
            Thread.detachNewThread { [weak self] in self?.prepareStandby(wanting: false) }
        }
    }

    private func openLocked() throws {
        if isOpen { return }
        let started = Date()
        let argument = device ?? "-"
        var source = "standby"
        var process = takeStandby(argument)
        if let candidate = process {
            do {
                try awaitCapture(candidate)
            } catch CaptureError.exited {
                // The standby helper died before it could open; a fresh one decides.
                dictationLog.warning("Standby capture process was gone; starting a new one.")
                process = nil
            }
        }
        if process == nil {
            source = "new"
            let fresh = try spawn(argument)
            try awaitCapture(fresh)
            process = fresh
        }
        guard let process else { return }
        dictationLog.info("Microphone open after \(Int(Date().timeIntervalSince(started) * 1000)) ms (\(source) capture process).")
        lock.withLock { active = process }
        let thread = Thread { [weak self] in self?.pump(process) }
        thread.name = "mic-reader"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func takeStandby(_ argument: String) -> ChildProcess? {
        let process: ChildProcess? = lock.withLock {
            let process = standby
            standby = nil
            return process
        }
        guard let process else { return nil }
        if process.isRunning {
            do {
                try process.writeAll(Data("open \(argument)\n".utf8), deadline: Date().addingTimeInterval(1))
                return process
            } catch {}
        }
        process.kill()
        return nil
    }

    /// Waits for the helper to confirm the device is open, so a failure surfaces as an
    /// error here instead of as silent dead air.
    private final class Verdict: @unchecked Sendable {
        let signal = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var decided = false
        private(set) var failure: String?
        private(set) var exited = false

        func decide(failure: String? = nil, exited: Bool = false) {
            let first: Bool = lock.withLock {
                guard !decided else { return false }
                decided = true
                self.failure = failure
                self.exited = exited
                return true
            }
            if first { signal.signal() }
        }

        var outcome: (String?, Bool) { lock.withLock { (failure, exited) } }
    }

    private func awaitCapture(_ process: ChildProcess) throws {
        let verdict = Verdict()
        let fd = process.errorOutput
        let watcher = Thread {
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 1024)
            while true {
                let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                buffer.append(contentsOf: chunk[0..<count])
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
                        .trimmingCharacters(in: .whitespaces)
                    buffer.removeSubrange(buffer.startIndex...newline)
                    if line == "ready" {
                        verdict.decide()
                    } else if line.hasPrefix("open-failed:") {
                        verdict.decide(failure: String(line.dropFirst("open-failed:".count))
                            .trimmingCharacters(in: .whitespaces))
                    } else if !line.isEmpty && line != "standby" {
                        dictationLog.warning("ctrlspeak-mic: \(line)")
                    }
                }
            }
            // Exited without a verdict: fail now, not after the timeout.
            verdict.decide(exited: true)
            process.close(fd)
        }
        watcher.name = "mic-stderr"
        watcher.start()
        // On failure nothing reads stdout yet; the watcher closes stderr at EOF.
        func abandon() {
            process.kill(closing: false)
            process.close(process.output)
        }
        if verdict.signal.wait(timeout: .now() + startTimeout) == .timedOut {
            abandon()
            throw CaptureError.timedOut
        }
        let (failed, gone) = verdict.outcome
        if let failed {
            abandon()
            throw CaptureError.openFailed(failed)
        }
        if gone {
            abandon()
            throw CaptureError.exited
        }
    }

    /// Hands the helper's blocks to `onChunk` until it ends or is replaced.
    private func pump(_ process: ChildProcess) {
        defer { process.close(process.output) }
        let blockBytes = Self.blockSize * 4
        var buffer = [UInt8](repeating: 0, count: blockBytes)
        while true {
            var filled = 0
            while filled < blockBytes {
                let count = buffer.withUnsafeMutableBytes {
                    Darwin.read(process.output, $0.baseAddress! + filled, blockBytes - filled)
                }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else {
                    // Still the capturing helper: nobody closed it, it ended by itself.
                    let lost: Bool = lock.withLock {
                        guard active === process else { return false }
                        active = nil
                        return true
                    }
                    if lost {
                        onFailure?()
                        // Nobody else holds it any more: reap it here.
                        process.kill(closing: false)
                    }
                    return
                }
                filled += count
            }
            let samples = buffer.withUnsafeBytes { raw in
                (0..<Self.blockSize).map { Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) }
            }
            // A newer helper took over: this one's audio no longer belongs anywhere.
            guard lock.withLock({ active === process }) else { return }
            onChunk?(samples)
        }
    }

    /// Releases the microphone by killing the helper that holds it.
    func close() {
        streamLock.withLock {
            let process: ChildProcess? = lock.withLock {
                let process = active
                active = nil
                return process
            }
            onClose?()
            guard let process else { return }
            process.kill(closing: false)
            dictationLog.info("Capture process stopped; microphone released.")
        }
    }

    /// Switches capture to another device; reopens if it was capturing.
    func restart(device newDevice: String?) throws {
        try streamLock.withLock {
            let wasCapturing = lock.withLock { active != nil }
            close()
            device = newDevice
            if wasCapturing { try openLocked() }
        }
    }
}
