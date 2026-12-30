import Darwin
import Foundation

// The app's side of localvoice-engine (providers/engine/README.md): one persistent helper
// process per loaded model, PCM in binary frames (or a JSON line with base64 for a
// helper that does not report binary support), one JSON line back. A helper that died
// is replaced on the next request; unloading ends it, which hands its memory back.
// Before this, the Python clients in models/*.py did the same.

enum EngineError: Error, CustomStringConvertible, Equatable {
    case closed
    case helperUnavailable
    case modelUnavailable
    case loadFailed
    case requestFailed
    case exited
    case timedOut
    case invalidReply
    case invalidLanguage

    var description: String {
        switch self {
        case .closed: "The engine backend has closed."
        case .helperUnavailable: "The bundled engine helper is unavailable."
        case .modelUnavailable: "The verified model directory is unavailable."
        case .loadFailed: "The engine helper could not load the model."
        case .requestFailed: "The engine helper could not complete the audio request."
        case .exited: "The engine helper exited unexpectedly."
        case .timedOut: "The engine helper timed out."
        case .invalidReply: "The engine helper returned an invalid reply."
        case .invalidLanguage: "The language must be 'de', 'en' or 'auto'."
        }
    }
}

/// What the dictation pipeline needs from a speech model.
protocol SpeechBackend: AnyObject {
    /// A streaming model gets audio in fixed chunks while recording; the rest are decoded per segment.
    var supportsStreaming: Bool { get }
    var streamingChunkMilliseconds: Int { get }
    /// Whether the model takes a language (Parakeet always detects).
    var supportsForcedLanguage: Bool { get }
    /// Whether the helper is started for one language (Nemotron Unified). Such a model is
    /// warmed up in the configured language, not in a stand-in for "auto".
    var languageBoundToHelper: Bool { get }
    func load() throws
    /// Ends the helper; the next request starts a new one.
    func unload()
    /// Ends the helper for good.
    func close()
    func transcribe(_ samples: [Float], language: String) throws -> String
    func startStream(language: String) throws
    func streamChunk(_ samples: [Float], isFinal: Bool) throws -> String
    func finishStream() throws -> String
}

extension SpeechBackend {
    var languageBoundToHelper: Bool { false }
}

/// One helper process and the request/reply exchange with it.
///
/// Two locks. `io` is held for a whole load or exchange: whoever holds it owns the
/// helper's pipes and its reply buffer, and only that owner closes the pipes. `state`
/// guards which helper is current. Dropping a helper from another thread (unload, close)
/// never touches a pipe that is in use: it signals the process, which ends the I/O in
/// flight, and then waits its turn on `io` to reap it and close its pipes.
final class EngineConnection: @unchecked Sendable {
    /// One request's audio: 30 s, the helper's limit for every model but Whisper.
    static let maximumSamples = 30 * dictationSampleRate
    /// Whisper takes a whole utterance of up to ten minutes (whisper.cpp windows it itself).
    static let maximumWhisperSamples = 600 * dictationSampleRate
    static let maximumReply = 1024 * 1024
    static let loadTimeout: TimeInterval = 110
    static let requestTimeout: TimeInterval = 45
    /// What of a helper's startup error reaches the log.
    static let maximumDiagnostic = 300

    /// One running helper with the bytes read from it so far; `pending` and `binary`
    /// belong to the holder of `io`.
    private final class Helper {
        let process: ChildProcess
        var pending = Data()
        var binary = false
        init(_ process: ChildProcess) { self.process = process }
    }

    /// The time one request may take: 45 s for up to 30 s of audio, as before, and for a
    /// longer one a second more for every second of audio beyond that.
    static func requestTimeout(samples: Int) -> TimeInterval {
        requestTimeout + max(0, Double(samples - maximumSamples) / Double(dictationSampleRate))
    }

    let helper: URL
    let variant: String
    let modelDirectory: URL
    /// Extra arguments after the model directory (Whisper: the model file's name).
    let arguments: [String]
    /// Runs before every helper start, not just the first: the model the store verified
    /// when dictation began may have changed on disk before a respawn (after an idle
    /// unload or a crash). Throwing keeps the helper from starting.
    private let verify: (@Sendable () throws -> Void)?
    private let io = NSRecursiveLock()
    private let state = NSLock()
    private var current: Helper?
    private var closed = false

    init(helper: URL, variant: String, modelDirectory: URL, arguments: [String] = [],
         verify: (@Sendable () throws -> Void)? = nil) {
        self.helper = helper
        self.variant = variant
        self.modelDirectory = modelDirectory
        self.arguments = arguments
        self.verify = verify
    }

    var processIdentifier: pid_t? { state.withLock { current?.process.pid } }
    var isLoaded: Bool { state.withLock { current?.process.isRunning ?? false } }
    var usesBinaryFrames: Bool { io.withLock { state.withLock { current }?.binary ?? false } }

    func load() throws {
        try io.withLock { _ = try loadLocked() }
    }

    /// The running helper, started if there is none (`io` held).
    private func loadLocked() throws -> Helper {
        let (running, stale): (Helper?, Helper?) = try state.withLock {
            if closed { throw EngineError.closed }
            if let current, current.process.isRunning { return (current, nil) }
            // A helper that crashed or was killed is replaced, not mourned.
            defer { current = nil }
            return (nil, current)
        }
        if let running { return running }
        stale?.process.terminate()
        var isDirectory: ObjCBool = false
        let manager = FileManager.default
        guard helper.path.hasPrefix("/"), manager.fileExists(atPath: helper.path, isDirectory: &isDirectory),
              !isDirectory.boolValue, manager.isExecutableFile(atPath: helper.path) else {
            throw EngineError.helperUnavailable
        }
        guard modelDirectory.path.hasPrefix("/"),
              manager.fileExists(atPath: modelDirectory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw EngineError.modelUnavailable
        }
        if let verify {
            do { try verify() } catch {
                dictationLog.error("The model no longer verifies; the engine helper was not started.")
                throw EngineError.modelUnavailable
            }
        }
        // Starting and publishing in one step with the closed check: a close either
        // finds this helper and ends it, or came first and nothing starts.
        let started: Helper = try state.withLock {
            if closed { throw EngineError.closed }
            guard let process = try? ChildProcess.spawn(helper.path, [variant, modelDirectory.path] + arguments) else {
                throw EngineError.helperUnavailable
            }
            _ = fcntl(process.input, F_SETFL, fcntl(process.input, F_GETFL) | O_NONBLOCK)
            let started = Helper(process)
            current = started
            return started
        }
        do {
            let ready = try readMessage(started, deadline: Date().addingTimeInterval(Self.loadTimeout))
            guard ready["event"] as? String == "ready" else {
                // Nothing of the user's has been sent yet: what the helper says about
                // its own startup (a missing file, an unreadable model) is safe to keep.
                if let reason = ready["error"] as? String {
                    dictationLog.error("The engine helper could not start: \(Self.diagnostic(reason))")
                }
                throw EngineError.loadFailed
            }
            started.binary = ready["binary"] as? Bool ?? false
            return started
        } catch {
            // Still current: it ended by itself, nobody here dropped it.
            let ownEnd = state.withLock { current === started }
            drop(started)
            if ownEnd, error as? EngineError == .exited, let status = started.process.exitStatus {
                dictationLog.error("The engine helper ended while loading (\(Self.describe(exit: status))).")
            }
            if state.withLock({ closed }) { throw EngineError.closed }
            throw EngineError.loadFailed
        }
    }

    /// One line of a helper's startup error, bounded.
    static func diagnostic(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.count > maximumDiagnostic ? String(line.prefix(maximumDiagnostic)) + "…" : line
    }

    static func describe(exit status: Int32) -> String {
        let signal = status & 0x7f
        return signal == 0 ? "exit status \((status >> 8) & 0xff)" : "signal \(signal)"
    }

    private func readMessage(_ helper: Helper, deadline: Date) throws -> [String: Any] {
        while true {
            if let newline = helper.pending.firstIndex(of: 0x0A) {
                let line = helper.pending[helper.pending.startIndex..<newline]
                defer { helper.pending.removeSubrange(helper.pending.startIndex...newline) }
                guard line.count <= Self.maximumReply,
                      let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    throw EngineError.invalidReply
                }
                return message
            }
            guard helper.pending.count <= Self.maximumReply else { throw EngineError.invalidReply }
            do {
                try ChildProcess.waitFor(helper.process.output, events: Int16(POLLIN), deadline: deadline)
            } catch is ChildProcess.Timeout {
                throw EngineError.timedOut
            }
            var chunk = [UInt8](repeating: 0, count: 65_536)
            let count = chunk.withUnsafeMutableBytes { Darwin.read(helper.process.output, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw EngineError.exited }
            helper.pending.append(contentsOf: chunk[0..<count])
        }
    }

    /// Sends one request; returns the helper's result event.
    func exchange(_ payload: Data, timeout: TimeInterval = EngineConnection.requestTimeout) throws -> [String: Any] {
        try io.withLock {
            let helper = try loadLocked()
            let reply: [String: Any]
            do {
                let deadline = Date().addingTimeInterval(timeout)
                do {
                    try helper.process.writeAll(payload, deadline: deadline)
                } catch is ChildProcess.Timeout {
                    throw EngineError.timedOut
                } catch let error as EngineError {
                    throw error
                } catch {
                    throw EngineError.exited
                }
                reply = try readMessage(helper, deadline: deadline)
            } catch {
                // The pipe may be out of step; the next request starts a new helper.
                drop(helper)
                throw error
            }
            guard reply["event"] as? String == "result", reply["text"] is String else {
                throw EngineError.requestFailed
            }
            return reply
        }
    }

    /// Ensures the helper runs and reports whether it takes binary frames.
    func prepare() throws -> Bool {
        try io.withLock { try loadLocked().binary }
    }

    /// Ends `helper` if it still is the current one (`io` held: its pipes are ours).
    private func drop(_ helper: Helper) {
        state.withLock { if current === helper { current = nil } }
        helper.process.terminate(grace: 1)
    }

    /// Ends the helper, from any thread. An exchange in flight fails once the process
    /// has the signal; its pipes are closed only after that exchange has let go of them.
    func discard() {
        guard let old = state.withLock({ () -> Helper? in
            defer { current = nil }
            return current
        }) else { return }
        old.process.interrupt()
        io.withLock { old.process.terminate(grace: 1) }
    }

    func close() {
        state.withLock { closed = true }
        discard()
    }

    // MARK: Framing

    static func rawPCM(_ samples: ArraySlice<Float>, maximum: Int = maximumSamples) throws -> Data {
        guard samples.count <= maximum else { throw EngineError.requestFailed }
        #if _endian(little)
        // Float32 in memory is the wire format; ten minutes are one copy, not 9.6 million appends.
        return samples.withUnsafeBytes { Data($0) }
        #else
        var data = Data(capacity: samples.count * 4)
        for sample in samples {
            withUnsafeBytes(of: sample.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
        #endif
    }

    static func frame(tag: UInt8, _ payload: Data) -> Data {
        var data = Data([tag])
        withUnsafeBytes(of: UInt32(payload.count).littleEndian) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }

    /// A header frame body: uint32 length, the JSON header, then the PCM.
    static func headed(_ header: [String: Any], _ pcm: Data) throws -> Data {
        let json = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys, .withoutEscapingSlashes])
        var body = Data()
        withUnsafeBytes(of: UInt32(json.count).littleEndian) { body.append(contentsOf: $0) }
        body.append(json)
        body.append(pcm)
        return body
    }

    static func jsonLine(_ object: [String: Any]) throws -> Data {
        var line = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        line.append(0x0A)
        return line
    }
}

// MARK: - Splitting long audio

enum AudioSplitting {
    static let window = 1_600       // 0.1 s
    static let search = 2 * 16_000  // 2 s around the target

    /// Cuts audio longer than one request (`maximum`) at quiet points near equal parts;
    /// every part fits one request.
    static func atQuietPoints(_ samples: [Float], maximum: Int = EngineConnection.maximumSamples) -> [ArraySlice<Float>] {
        let total = samples.count
        let count = (total + maximum - 1) / maximum
        guard count > 1 else { return [samples[...]] }
        var parts: [ArraySlice<Float>] = []
        var start = 0
        for remaining in stride(from: count, to: 1, by: -1) {
            let target = start + (total - start) / remaining
            // This part and the ones still to come must each fit in one request.
            let low = max(start + 1, total - (remaining - 1) * maximum, target - search)
            let high = min(start + maximum, target + search)
            var cut = (low <= target && target <= high) ? target : low
            if high - low > window {
                let windows = (high - low) / window
                var best = Double.infinity
                var bestIndex = 0
                for index in 0..<windows {
                    var energy = 0.0
                    for sample in samples[(low + index * window)..<(low + (index + 1) * window)] {
                        energy += Double(sample) * Double(sample)
                    }
                    if energy < best {
                        best = energy
                        bestIndex = index
                    }
                }
                cut = low + bestIndex * window + window / 2
            }
            parts.append(samples[start..<cut])
            start = cut
        }
        parts.append(samples[start...])
        return parts
    }

    /// Equal parts that each fit a request: no tail below FluidAudio's 0.3 s minimum.
    static func evenly(_ samples: [Float], maximum: Int = EngineConnection.maximumSamples) -> [ArraySlice<Float>] {
        let count = (samples.count + maximum - 1) / maximum
        guard count > 0 else { return [] }
        let size = (samples.count + count - 1) / count
        return stride(from: 0, to: samples.count, by: size).map { samples[$0..<min($0 + size, samples.count)] }
    }
}

// MARK: - Text clean-up

enum TranscriptFilters {
    /// A word or short phrase this many times in a row is a decoder loop, not dictation.
    static let repeatRunMinimum = 4
    private static let repeatPattern = try! NSRegularExpression(
        pattern: #"(?<![\w])((?:[^\s,.;:!?]+)(?:\s+[^\s,.;:!?]+){0,3}?)(?:[\s,.;:!?]+\1){"#
            + "\(repeatRunMinimum - 1)" + #",}(?![\w])"#,
        options: [.caseInsensitive]
    )

    /// Collapses a word or phrase of up to four words looped four times or more to one
    /// copy ("Will Will Will Will" → "Will"); three repeats are real dictation.
    static func collapseRepetition(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        return repeatPattern.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1")
    }

    /// Removes read-backs of the vocabulary prompt: a vocabulary word stuttered in a row
    /// becomes one, and a transcript of nothing but vocabulary words (at least two)
    /// becomes empty. A single vocabulary word alone is kept.
    static func suppressPromptEcho(_ text: String, vocabulary: [String]) -> String {
        guard !text.isEmpty, !vocabulary.isEmpty else { return text }
        var result = text
        for word in vocabulary {
            let escaped = NSRegularExpression.escapedPattern(for: word)
            guard let pattern = try? NSRegularExpression(
                pattern: "(?:\(escaped)[\\s,.;:!?]+){2,}(\(escaped))", options: [.caseInsensitive]) else { continue }
            result = pattern.stringByReplacingMatches(
                in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "$1")
        }
        let separators = try! NSRegularExpression(pattern: #"[\s,.;:!?]+"#)
        let tokens = separators.stringByReplacingMatches(
            in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "\u{0}"
        ).split(separator: "\u{0}").filter { !$0.isEmpty }
        let vocabularyTokens = Set(vocabulary.flatMap { $0.split(whereSeparator: \.isWhitespace) }.map { $0.lowercased() })
        if tokens.count >= 2 && tokens.allSatisfy({ vocabularyTokens.contains($0.lowercased()) }) {
            return ""
        }
        return result
    }

    static let maximumPromptBytes = 16 * 1024

    /// The bytes `text` takes inside the request's JSON header. The helper limits the
    /// header as it arrives, and quotes, backslashes and control characters arrive
    /// escaped (two to six bytes each), so a prompt is measured the way it is sent.
    static func wireBytes(_ text: String) -> Int {
        // ["…"]: the string with its quotes and the brackets around it.
        guard let data = try? JSONSerialization.data(withJSONObject: [text], options: [.withoutEscapingSlashes]) else {
            return .max
        }
        return data.count - 4
    }

    /// Whisper's prompt: the vocabulary, newest words last. Whisper keeps the end of an
    /// oversized prompt, so the oldest words are the ones that fall off here too.
    static func whisperPrompt(_ vocabulary: [String]) -> String {
        newestWords(vocabulary, separatorBytes: 2, limit: "Whisper prompt").joined(separator: ", ")
    }

    /// Parakeet's terms, sent as a JSON list: two quotes and a comma around each.
    static func parakeetTerms(_ vocabulary: [String]) -> [String] {
        newestWords(vocabulary, separatorBytes: 3, limit: "Parakeet")
    }

    private static func newestWords(_ vocabulary: [String], separatorBytes: Int, limit: String) -> [String] {
        var words: [String] = []
        var bytes = 0
        for word in vocabulary.reversed() {
            let cost = wireBytes(word) + (words.isEmpty ? 0 : separatorBytes)
            if cost > maximumPromptBytes - bytes {
                dictationLog.warning("Vocabulary exceeds the \(limit) limit; the oldest words are left out.")
                break
            }
            bytes += cost
            words.append(word)
        }
        return words.reversed()
    }

    /// Qwen's context prompt: the vocabulary, cut at a whole word to fit the helper.
    static func qwenContext(_ vocabulary: [String]) -> String {
        var words: [String] = []
        var bytes = 0
        for word in vocabulary {
            let cost = wireBytes(word) + (words.isEmpty ? 0 : 2)
            if cost > maximumPromptBytes - bytes {
                dictationLog.warning("Vocabulary exceeds the Qwen3-ASR context limit; later words are left out.")
                break
            }
            bytes += cost
            words.append(word)
        }
        return words.joined(separator: ", ")
    }
}

// MARK: - Vocabulary by sound

/// Puts the vocabulary's spelling where the model wrote a word that sounds the same:
/// "Kairock" becomes "Kyrok", "Kona Pharma" becomes "Konapharma". The sounds are German.
enum SoundAlikes {
    private static let vowels = Set("aeiouäöüAO")
    // Longest spellings first. Capitals are single sounds: S (sch), A (ei), O (eu).
    private static let sounds: [(String, [String])] = [
        ("sch", ["S"]), ("ph", ["f"]), ("ck", ["k"]), ("ch", ["x", "k"]), ("th", ["t"]), ("dt", ["t"]),
        ("qu", ["kw"]), ("ei", ["A"]), ("ai", ["A"]), ("ey", ["A"]), ("ay", ["A"]), ("ie", ["i"]),
        ("eu", ["O"]), ("äu", ["O"]), ("ß", ["s"]), ("x", ["ks"]), ("y", ["i", "A"]), ("c", ["k"]),
        ("z", ["ts"]), ("v", ["f", "w"]),
    ]
    /// From this many sounds on, a small difference still means the same word.
    private static let longKey = 8
    private static let letters = Set("abcdefghijklmnopqrstuvwxyzäöüß")

    /// The ways `word` may sound; empty if it has anything but German letters.
    static func keys(_ word: String) -> [[Character]] {
        let word = Array(word.lowercased().precomposedStringWithCanonicalMapping)
        guard !word.isEmpty, word.allSatisfy(letters.contains) else { return [] }
        // `loose`: read with an r that is barely heard ("Pharma" as "Fama", "Farmer" as "Farma").
        var variants: [(sounds: [Character], loose: Bool)] = [([], false)]
        var index = 0
        while index < word.count {
            var length = 1
            var options = [String(word[index])]
            if let sound = sounds.first(where: { word[index...].starts(with: $0.0) }) {
                length = sound.0.count
                options = sound.1
            } else if word[index] == "h", index > 0, vowels.contains(word[index - 1]) {
                options = [""]
            }
            if variants.count >= 32 { options = [options[0]] }
            var next = variants.flatMap { variant in options.map { (variant.sounds + Array($0), variant.loose) } }
            if variants.count < 32 {
                if index > 0, word[index...].elementsEqual("er") {
                    next = variants.flatMap { [($0.sounds + ["e", "r"], $0.loose), ($0.sounds + ["a"], true)] }
                    length = 2
                } else if word[index] == "r", index > 0, index + 1 < word.count,
                          vowels.contains(word[index - 1]), !vowels.contains(word[index + 1]) {
                    next += variants.map { ($0.sounds, true) }
                }
            }
            variants = next
            index += length
        }
        let hardened: [Character: Character] = ["b": "p", "d": "t", "g": "k"]
        return variants.compactMap { variant in
            var key: [Character] = []
            for sound in variant.sounds where key.last != sound { key.append(sound) }
            if let last = key.last, let hard = hardened[last] { key[key.count - 1] = hard }
            return variant.loose && key.count < longKey ? nil : key
        }
    }

    /// The same sounds, or in a long word all but one vowel ("Analyticum", "Analytichem").
    private static func alike(_ heard: [Character], _ term: [Character], minimum: Int) -> Bool {
        guard heard.count == term.count, heard.count >= minimum else { return false }
        if heard == term { return true }
        guard heard.count >= longKey else { return false }
        let differing = zip(heard, term).filter { $0 != $1 }
        return differing.count == 1 && differing.allSatisfy { vowels.contains($0) && vowels.contains($1) }
    }

    static func correct(_ text: String, vocabulary: [String]) -> String {
        let terms = vocabulary.compactMap { term -> (text: String, words: Int, keys: [[Character]])? in
            let words = term.split(whereSeparator: { $0 == " " || $0 == "-" })
            let keys = keys(words.joined())
            return keys.isEmpty ? nil : (term, words.count, keys)
        }
        guard let longest = terms.map(\.words).max() else { return text }
        var words: [Range<String.Index>] = []
        var start: String.Index?
        for index in text.indices {
            if text[index].isLetter {
                if start == nil { start = index }
            } else if let from = start {
                words.append(from..<index)
                start = nil
            }
        }
        if let from = start { words.append(from..<text.endIndex) }

        var result = ""
        var copied = text.startIndex
        var first = 0
        search: while first < words.count {
            for count in stride(from: min(longest + 1, words.count - first), through: 1, by: -1) {
                let run = words[first..<(first + count)]
                let gaps = zip(run, run.dropFirst()).map { text[$0.upperBound..<$1.lowerBound] }
                guard gaps.allSatisfy({ [" ", "-", ", "].contains($0) }) else { continue }
                let range = run.first!.lowerBound..<run.last!.upperBound
                let heard = keys(run.map { String(text[$0]) }.joined())
                // Two short words sound like a third one easily.
                let minimum = gaps.contains(", ") ? longKey : count > 1 ? 6 : 4
                guard let term = terms.first(where: { term in
                    count <= term.words + 1 && (term.words == 1 || !gaps.contains(", "))
                        && heard.contains { key in term.keys.contains { alike(key, $0, minimum: minimum) } }
                }) else { continue }
                // The word itself keeps the case the model gave it.
                let same = text[range].lowercased() == term.text.lowercased()
                result += text[copied..<range.lowerBound] + (same ? String(text[range]) : term.text)
                copied = range.upperBound
                first += count
                continue search
            }
            first += 1
        }
        return result + text[copied...]
    }
}

// MARK: - The models

/// Parakeet (Ultra, Redux): one utterance per request with the vocabulary, no language.
class ParakeetBackend: SpeechBackend {
    let connection: EngineConnection
    /// Read per utterance, so vocabulary edits apply at once.
    let vocabulary: () -> [String]
    var supportsForcedLanguage: Bool { false }
    var supportsStreaming: Bool { false }
    var streamingChunkMilliseconds: Int { 0 }

    init(connection: EngineConnection, vocabulary: @escaping () -> [String] = { [] }) {
        self.connection = connection
        self.vocabulary = vocabulary
    }

    func load() throws { try connection.load() }
    func unload() { connection.discard() }
    func close() { connection.close() }

    /// One PCM request: a binary frame, or JSON.
    func pcmRequest(_ samples: ArraySlice<Float>, terms: [String] = []) throws -> String {
        let pcm = try EngineConnection.rawPCM(samples)
        let payload: Data
        if try connection.prepare() {
            payload = terms.isEmpty
                ? EngineConnection.frame(tag: 0x01, pcm)
                : EngineConnection.frame(tag: 0x05, try EngineConnection.headed(["vocabulary": terms], pcm))
        } else {
            var request: [String: Any] = ["pcm": pcm.base64EncodedString()]
            if !terms.isEmpty { request["vocabulary"] = terms }
            payload = try EngineConnection.jsonLine(request)
        }
        return try text(connection.exchange(payload))
    }

    func text(_ reply: [String: Any]) -> String {
        (reply["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func transcribe(_ samples: [Float], language: String) throws -> String {
        let vocabulary = vocabulary()
        let terms = TranscriptFilters.parakeetTerms(vocabulary)
        // Equal parts: a fixed 30 s split can leave a tail below FluidAudio's minimum.
        let text = try AudioSplitting.evenly(samples).map { try pcmRequest($0, terms: terms) }.filter { !$0.isEmpty }.joined(separator: " ")
        return SoundAlikes.correct(text, vocabulary: vocabulary)
    }

    func startStream(language: String) throws { throw EngineError.requestFailed }
    func streamChunk(_ samples: [Float], isFinal: Bool) throws -> String { throw EngineError.requestFailed }
    func finishStream() throws -> String { throw EngineError.requestFailed }
}

/// Nemotron Unified 0.6B: one utterance per request, like Parakeet, with a language.
///
/// FluidAudio loads the language prompt together with the encoder, so one helper serves
/// one language: it is the helper's third argument, and a different language ends the
/// helper and starts a new one (about 0.1 s once Core ML has compiled the model).
final class NemotronUnifiedBackend: SpeechBackend {
    static let languages: Set<String> = ["de", "en", "auto"]

    private let connect: (String) -> EngineConnection
    /// The language the first helper starts in, before any request names one.
    private let configuredLanguage: () -> String
    private let lock = NSLock()
    private var current: (language: String, connection: EngineConnection)?
    private var closed = false
    var supportsForcedLanguage: Bool { true }
    let supportsStreaming: Bool
    var streamingChunkMilliseconds: Int { supportsStreaming ? 160 : 0 }
    var languageBoundToHelper: Bool { true }

    /// `connect` makes the connection whose helper is started with the language it is given.
    init(language: @escaping () -> String = { "auto" }, streaming: Bool = false,
         connect: @escaping (String) -> EngineConnection) {
        self.configuredLanguage = language
        self.supportsStreaming = streaming
        self.connect = connect
    }

    /// The helper's connection now, for tests.
    var connection: EngineConnection? { lock.withLock { current?.connection } }

    private static func checked(_ language: String) throws -> String {
        let language = language.lowercased()
        guard languages.contains(language) else { throw EngineError.invalidLanguage }
        return language
    }

    /// The connection for `language`; another language's helper is ended first.
    private func connection(for language: String) throws -> EngineConnection {
        try lock.withLock {
            guard !closed else { throw EngineError.closed }
            if let current, current.language == language { return current.connection }
            current?.connection.close()
            let connection = connect(language)
            current = (language, connection)
            return connection
        }
    }

    func load() throws {
        let language = try lock.withLock { current?.language } ?? Self.checked(configuredLanguage())
        try connection(for: language).load()
    }

    func unload() { lock.withLock { current?.connection }?.discard() }

    func close() {
        let connection = lock.withLock { () -> EngineConnection? in
            closed = true
            return current?.connection
        }
        connection?.close()
    }

    func transcribe(_ samples: [Float], language: String) throws -> String {
        if supportsStreaming {
            try startStream(language: language)
            for part in AudioSplitting.evenly(samples) where !part.isEmpty {
                _ = try streamChunk(Array(part), isFinal: false)
            }
            return try finishStream()
        }
        let connection = try connection(for: Self.checked(language))
        return try ParakeetBackend(connection: connection).transcribe(samples, language: language)
    }

    func startStream(language: String) throws {
        guard supportsStreaming else { throw EngineError.requestFailed }
        let connection = try connection(for: Self.checked(language))
        _ = try connection.exchange(EngineConnection.jsonLine(["stream": "start"]))
    }

    func streamChunk(_ samples: [Float], isFinal: Bool) throws -> String {
        guard supportsStreaming, let connection else { throw EngineError.requestFailed }
        let payload = try EngineConnection.frame(tag: 0x01, EngineConnection.rawPCM(samples[...]))
        return try streamText(connection, payload: payload)
    }

    func finishStream() throws -> String {
        guard supportsStreaming, let connection else { throw EngineError.requestFailed }
        return try streamText(connection, payload: EngineConnection.jsonLine(["stream": "finish"]))
    }

    private func streamText(_ connection: EngineConnection, payload: Data) throws -> String {
        let reply = try connection.exchange(payload)
        guard let text = reply["text"] as? String else { throw EngineError.invalidReply }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Qwen3-ASR and Whisper: a language and the vocabulary with every request, prompt
/// read-backs removed. Qwen gets audio over 30 s cut at quiet points: its decoder stops at
/// 512 tokens, which 40 s of speech can reach. Whisper gets the whole utterance, since
/// whisper.cpp moves its own window over it and carries the text along; a cut only costs
/// it that context (and put an extra word at the seam). Only beyond the helper's ten
/// minutes per request is Whisper's audio cut as well.
final class PromptedBackend: SpeechBackend {
    enum Kind { case qwen, whisper }

    /// The languages Qwen and Whisper are asked for; "auto" chooses among them.
    static let languages: Set<String> = ["de", "en"]

    let connection: EngineConnection
    let kind: Kind
    /// Read per request, so vocabulary edits apply at once.
    let vocabulary: () -> [String]
    /// The most audio one request carries; longer audio is cut at quiet points.
    let maximumSamples: Int
    var supportsForcedLanguage: Bool { true }
    var supportsStreaming: Bool { false }
    var streamingChunkMilliseconds: Int { 0 }

    init(connection: EngineConnection, kind: Kind, maximumSamples: Int? = nil, vocabulary: @escaping () -> [String]) {
        self.connection = connection
        self.kind = kind
        self.maximumSamples = maximumSamples
            ?? (kind == .whisper ? EngineConnection.maximumWhisperSamples : EngineConnection.maximumSamples)
        self.vocabulary = vocabulary
    }

    func load() throws { try connection.load() }
    func unload() { connection.discard() }
    func close() { connection.close() }

    /// One part; returns its text and the language the helper used (Whisper).
    private func request(_ samples: ArraySlice<Float>, language: String, prompt: String) throws -> (String, String?) {
        let pcm = try EngineConnection.rawPCM(samples, maximum: maximumSamples)
        let key = kind == .qwen ? "context" : "prompt"
        let payload: Data
        if try connection.prepare() {
            payload = EngineConnection.frame(tag: kind == .qwen ? 0x03 : 0x04,
                                             try EngineConnection.headed(["language": language, key: prompt], pcm))
        } else {
            payload = try EngineConnection.jsonLine(["pcm": pcm.base64EncodedString(), "language": language, key: prompt])
        }
        let reply = try connection.exchange(payload, timeout: EngineConnection.requestTimeout(samples: samples.count))
        let used = reply["language"] as? String
        return ((reply["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                Self.languages.contains(used ?? "") ? used : nil)
    }

    func transcribe(_ samples: [Float], language: String) throws -> String {
        var language = language.lowercased()
        guard Self.languages.contains(language) || language == "auto" else { throw EngineError.invalidLanguage }
        guard !samples.isEmpty else { return "" }
        let words = vocabulary()
        let prompt = kind == .qwen ? TranscriptFilters.qwenContext(words) : TranscriptFilters.whisperPrompt(words)
        var texts: [String] = []
        for part in AudioSplitting.atQuietPoints(samples, maximum: maximumSamples) {
            let (text, used) = try request(part, language: language, prompt: prompt)
            // Whisper's "auto" is decided once per utterance: the helper keeps its choice
            // within a request, and a second request (beyond ten minutes) is told it.
            if kind == .whisper, language == "auto", let used { language = used }
            texts.append(text)
        }
        var text = texts.filter { !$0.isEmpty }.joined(separator: " ")
        if kind == .whisper { text = TranscriptFilters.collapseRepetition(text) }
        // A prompt can be read back on near-silent audio.
        return TranscriptFilters.suppressPromptEcho(text, vocabulary: words)
    }

    func startStream(language: String) throws { throw EngineError.requestFailed }
    func streamChunk(_ samples: [Float], isFinal: Bool) throws -> String { throw EngineError.requestFailed }
    func finishStream() throws -> String { throw EngineError.requestFailed }
}

enum SpeechBackends {
    /// The engine variant for a model id, as the app's catalogue names them.
    static func variant(for model: String) -> String? {
        switch model {
        case "parakeet-ultra": "ultra"
        case "parakeet-redux": "redux"
        case "nemotron-unified-0.6b": "nemotron-unified"
        case "nemotron-unified-streaming": "nemotron-unified-streaming"
        case "qwen3-asr-1.7b": "qwen"
        case "whisper-turbo", "whisper-turbo-q5": "whisper"
        default: nil
        }
    }

    /// `arguments` and `verify`: see EngineConnection. `language` is the configured
    /// language, for the one model whose helper is started with it (Nemotron Unified).
    static func make(model: String, directory: URL, helper: URL, arguments: [String] = [],
                     verify: (@Sendable () throws -> Void)? = nil,
                     language: @escaping () -> String = { "auto" },
                     vocabulary: @escaping () -> [String]) -> SpeechBackend? {
        guard let variant = variant(for: model) else { return nil }
        if variant == "nemotron-unified" || variant == "nemotron-unified-streaming" {
            return NemotronUnifiedBackend(language: language, streaming: variant == "nemotron-unified-streaming") {
                EngineConnection(helper: helper, variant: variant, modelDirectory: directory,
                                 arguments: [$0], verify: verify)
            }
        }
        let connection = EngineConnection(helper: helper, variant: variant, modelDirectory: directory,
                                          arguments: arguments, verify: verify)
        switch variant {
        case "qwen": return PromptedBackend(connection: connection, kind: .qwen, vocabulary: vocabulary)
        case "whisper": return PromptedBackend(connection: connection, kind: .whisper, vocabulary: vocabulary)
        default: return ParakeetBackend(connection: connection, vocabulary: vocabulary)
        }
    }
}
