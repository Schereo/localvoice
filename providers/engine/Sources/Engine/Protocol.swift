import Darwin
import Foundation

enum WorkerError: LocalizedError {
    case message(String)
    case system(String, Int32)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .system(let operation, let code): return "\(operation) failed (errno \(code))"
        }
    }
}

enum PCMRequest {
    /// One request's audio for every model but Whisper, which takes `WhisperRequest.maximumSeconds`.
    static let maximumSeconds = 30
    static let maximumPCMBytes = pcmBytes(seconds: maximumSeconds)
    static let maximumBase64Bytes = base64Bytes(seconds: maximumSeconds)
    static let maximumLineBytes = maximumBase64Bytes + 1024

    static func pcmBytes(seconds: Int) -> Int { 16_000 * seconds * 4 }
    static func base64Bytes(seconds: Int) -> Int { ((pcmBytes(seconds: seconds) + 2) / 3) * 4 }
    static let binaryPCMTag: UInt8 = 0x01
    static let binaryQwenTag: UInt8 = 0x03
    static let binaryWhisperTag: UInt8 = 0x04
    static let binaryParakeetTag: UInt8 = 0x05
    static let binaryTags: Set<UInt8> = [binaryPCMTag, binaryQwenTag, binaryWhisperTag, binaryParakeetTag]

    /// The largest payload a binary frame with this tag may carry.
    static func maximumFrameBytes(tag: UInt8) -> Int {
        switch tag {
        case binaryQwenTag: QwenRequest.maximumFrameBytes
        case binaryWhisperTag: WhisperRequest.maximumFrameBytes
        case binaryParakeetTag: ParakeetRequest.maximumFrameBytes
        default: maximumPCMBytes
        }
    }

    private struct Payload: Decodable {
        let pcm: String
    }

    static func decode(_ line: Data) throws -> [Float] {
        if line.first == binaryPCMTag {
            return try decodeRawPCM(line.dropFirst())
        }
        return try decodeBase64((try? JSONDecoder().decode(Payload.self, from: line))?.pcm)
    }

    static func decodeRawPCM(_ bytes: Data, maximumSeconds: Int = PCMRequest.maximumSeconds) throws -> [Float] {
        guard !bytes.isEmpty, bytes.count <= pcmBytes(seconds: maximumSeconds), bytes.count.isMultiple(of: 4) else {
            throw WorkerError.message("Expected nonempty float32 PCM at 16 kHz, at most \(maximumSeconds) seconds")
        }
        let count = bytes.count / 4
        let samples = Array<Float>(unsafeUninitializedCapacity: count) { destination, initializedCount in
            bytes.withUnsafeBytes { raw in
                guard let src = raw.baseAddress, let dst = destination.baseAddress else { return }
                #if _endian(little)
                memcpy(dst, src, bytes.count)
                #else
                for index in 0..<count {
                    let bits = raw.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)
                    dst[index] = Float(bitPattern: UInt32(littleEndian: bits))
                }
                #endif
            }
            initializedCount = count
        }
        for sample in samples {
            guard sample.isFinite else {
                throw WorkerError.message("PCM contains a non-finite sample")
            }
        }
        return samples
    }

    static func decodeBase64(_ pcm: String?, maximumSeconds: Int = PCMRequest.maximumSeconds) throws -> [Float] {
        guard let pcm, !pcm.isEmpty,
              pcm.utf8.count <= base64Bytes(seconds: maximumSeconds),
              let bytes = Data(base64Encoded: pcm) else {
            throw WorkerError.message("Expected nonempty base64 float32 PCM at 16 kHz, at most \(maximumSeconds) seconds")
        }
        return try decodeRawPCM(bytes, maximumSeconds: maximumSeconds)
    }
}

/// One Parakeet utterance: PCM, and optionally the vocabulary its decoder favours.
struct ParakeetRequest: Equatable {
    static let maximumHeaderBytes = 17 * 1024
    static let maximumFrameBytes = 4 + maximumHeaderBytes + PCMRequest.maximumPCMBytes
    static let maximumLineBytes = PCMRequest.maximumLineBytes + maximumHeaderBytes

    let samples: [Float]
    let vocabulary: [String]

    private struct Header: Decodable {
        let vocabulary: [String]
    }

    private struct Payload: Decodable {
        let pcm: String?
        let vocabulary: [String]?
    }

    /// Binary: tag 0x05, then a uint32 LE header length, the JSON header
    /// `{"vocabulary":[…]}` and raw float32 PCM; or tag 0x01 and the PCM alone.
    /// JSON: `{"pcm":…,"vocabulary":[…]}`.
    static func decode(_ line: Data) throws -> Self {
        switch line.first {
        case PCMRequest.binaryParakeetTag:
            let (header, samples) = try HeaderedFrame.split(
                line.dropFirst(), maximumHeaderBytes: maximumHeaderBytes, as: Header.self,
                error: "Expected a Parakeet header with a vocabulary")
            return Self(samples: samples, vocabulary: header.vocabulary)
        case PCMRequest.binaryPCMTag:
            return Self(samples: try PCMRequest.decode(line), vocabulary: [])
        default:
            guard let payload = try? JSONDecoder().decode(Payload.self, from: line) else {
                throw WorkerError.message("Expected a Parakeet request with PCM")
            }
            return Self(samples: try PCMRequest.decodeBase64(payload.pcm), vocabulary: payload.vocabulary ?? [])
        }
    }
}

/// The dictation languages LocalVoice offers; Nemotron Unified takes one per helper.
enum DictationLanguage: String, Equatable {
    case de, en, auto

    init(argument: String) throws {
        guard let language = Self(rawValue: argument) else {
            throw WorkerError.message("Language must be de, en, or auto")
        }
        self = language
    }
}

/// One Qwen3-ASR utterance: PCM plus the language and the context prompt (the vocabulary).
struct QwenRequest: Equatable {
    enum Language: String, Decodable {
        case de, en, auto

        /// The name Qwen3-ASR expects after "language"; nil lets the model detect it.
        var name: String? {
            switch self {
            case .de: "German"
            case .en: "English"
            case .auto: nil
            }
        }
    }

    static let maximumContextBytes = 16 * 1024
    static let maximumHeaderBytes = maximumContextBytes + 1024
    static let maximumFrameBytes = 4 + maximumHeaderBytes + PCMRequest.maximumPCMBytes
    static let maximumLineBytes = PCMRequest.maximumLineBytes + maximumHeaderBytes

    let samples: [Float]
    let language: Language
    let context: String

    private struct Header: Decodable {
        let language: Language?
        let context: String?
    }

    private struct Payload: Decodable {
        let pcm: String?
        let language: Language?
        let context: String?
    }

    /// Binary: tag 0x03, then a uint32 LE header length, the JSON header
    /// `{"language":…,"context":…}` and raw float32 PCM. JSON: `{"pcm":…,"language":…,"context":…}`.
    static func decode(_ line: Data) throws -> Self {
        if line.first == PCMRequest.binaryQwenTag {
            let (header, samples) = try HeaderedFrame.split(
                line.dropFirst(), maximumHeaderBytes: maximumHeaderBytes, as: Header.self,
                error: "Expected a Qwen header with language de, en, or auto")
            return try make(samples, header.language, header.context)
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: line) else {
            throw WorkerError.message("Expected a Qwen request with PCM and language de, en, or auto")
        }
        return try make(PCMRequest.decodeBase64(payload.pcm), payload.language, payload.context)
    }

    private static func make(_ samples: [Float], _ language: Language?, _ context: String?) throws -> Self {
        guard let language else {
            throw WorkerError.message("Qwen requests require language de, en, or auto")
        }
        let context = context ?? ""
        guard context.utf8.count <= maximumContextBytes else {
            throw WorkerError.message("Qwen context exceeds \(maximumContextBytes) bytes")
        }
        return QwenRequest(samples: samples, language: language, context: context)
    }

    /// The decoder's token cap, as mlx-qwen3-asr computes it: 12 tokens per second
    /// plus 32, clamped to 128...512. A greedy loop on noise ends there.
    var maximumTokens: Int {
        let seconds = Double(samples.count) / 16_000
        return min(512, max(128, Int((12 * seconds).rounded(.up)) + 32))
    }
}

enum QwenText {
    /// Collapse a decoder loop the way Qwen3-ASR's reference post-processing (and
    /// mlx-qwen3-asr) does: a character repeated more than `threshold` times in a row
    /// becomes one, and a pattern of up to `maximumPattern` characters repeated at least
    /// `threshold` times in a row becomes one copy. Ordinary text is left alone.
    static func collapsingRepetitions(_ text: String, threshold: Int = 20, maximumPattern: Int = 20) -> String {
        let input = Array(text)
        var characters: [Character] = []
        characters.reserveCapacity(input.count)
        var index = 0
        while index < input.count {
            var end = index + 1
            while end < input.count && input[end] == input[index] { end += 1 }
            if end - index > threshold {
                characters.append(input[index])
            } else {
                characters.append(contentsOf: input[index..<end])
            }
            index = end
        }

        let count = characters.count
        var output: [Character] = []
        output.reserveCapacity(count)
        index = 0
        scan: while index < count {
            guard count - index >= threshold * 2 else {
                output.append(contentsOf: characters[index...])
                break
            }
            for length in 1...maximumPattern {
                guard index + length * threshold <= count else { break }
                let pattern = characters[index..<(index + length)]
                let repeated = (1..<threshold).allSatisfy { copy in
                    characters[(index + copy * length)..<(index + copy * length + length)] == pattern
                }
                guard repeated else { continue }
                var end = index + threshold * length
                while end + length <= count && characters[end..<(end + length)] == pattern { end += length }
                output.append(contentsOf: pattern)
                index = end
                continue scan
            }
            output.append(characters[index])
            index += 1
        }
        return String(output)
    }
}

/// PCM followed by a JSON header, as Qwen and Whisper frames carry it after their tag:
/// a uint32 LE header length, the UTF-8 JSON header, then raw float32 PCM.
enum HeaderedFrame {
    static func split<Header: Decodable>(
        _ body: Data, maximumHeaderBytes: Int, maximumSeconds: Int = PCMRequest.maximumSeconds,
        as: Header.Type, error: String
    ) throws -> (Header, [Float]) {
        guard body.count >= 4 else {
            throw WorkerError.message(error)
        }
        let start = body.startIndex
        let length = Int(UInt32(body[start])
            | (UInt32(body[start + 1]) << 8)
            | (UInt32(body[start + 2]) << 16)
            | (UInt32(body[start + 3]) << 24))
        guard length <= maximumHeaderBytes, length <= body.count - 4,
              let header = try? JSONDecoder().decode(Header.self, from: body[(start + 4)..<(start + 4 + length)]) else {
            throw WorkerError.message(error)
        }
        return (header, try PCMRequest.decodeRawPCM(body[(start + 4 + length)...], maximumSeconds: maximumSeconds))
    }
}

/// The one model file the caller names, opened so that what is loaded is that file and
/// nothing else: by name inside the model directory, never through a symbolic link, a
/// regular file of the expected size. The helper reads the model from this descriptor,
/// so a file swapped in afterwards under the same or another name is not picked up.
enum ModelFile {
    static func open(_ name: String, in directory: URL, expectedSize: Int64?) throws -> Int32 {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
            throw WorkerError.message("Invalid model file name")
        }
        let folder = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { throw WorkerError.message("Cannot open the model directory at \(directory.path)") }
        defer { close(folder) }
        let file = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else {
            throw WorkerError.message(errno == ELOOP
                ? "The model file \(name) is a symbolic link"
                : "Missing model file \(name) in \(directory.path)")
        }
        var info = stat()
        guard fstat(file, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(file)
            throw WorkerError.message("The model file \(name) is not a regular file")
        }
        if let expectedSize, Int64(info.st_size) != expectedSize {
            close(file)
            throw WorkerError.message("The model file \(name) has \(info.st_size) bytes, expected \(expectedSize)")
        }
        // Reads block as usual from here on; O_NONBLOCK only kept the open from waiting.
        _ = fcntl(file, F_SETFL, fcntl(file, F_GETFL) & ~O_NONBLOCK)
        return file
    }

    /// The directory's one `ggml-*.bin`, for callers that name none (the command-line
    /// tools); the app always names its catalog's file.
    static func onlyWhisperModel(in directory: URL) throws -> String {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let models = names.filter { $0.hasPrefix("ggml-") && $0.hasSuffix(".bin") }
        guard models.count == 1 else {
            throw WorkerError.message(models.isEmpty
                ? "Missing Whisper model (ggml-*.bin) in \(directory.path)"
                : "More than one Whisper model in \(directory.path)")
        }
        return models[0]
    }
}

/// One Whisper request: a whole utterance of up to ten minutes of PCM, the language and the
/// prompt (the vocabulary as plain text; the helper tokenizes and caps it). `whisper_full`
/// moves its own 30-second window over the audio and carries the text across windows, so
/// nothing is cut on the way in.
struct WhisperRequest: Equatable {
    enum Language: String, Decodable {
        case de, en, auto

        /// Whisper's language code; nil detects German or English.
        var code: String? {
            self == .auto ? nil : rawValue
        }
    }

    /// Ten minutes: 38.4 MB of PCM in a frame (51.2 MB as base64), about 20 MB of
    /// spectrogram, and well beyond one dictated utterance.
    static let maximumSeconds = 600
    static let maximumPCMBytes = PCMRequest.pcmBytes(seconds: maximumSeconds)
    static let maximumPromptBytes = 16 * 1024
    static let maximumHeaderBytes = maximumPromptBytes + 1024
    static let maximumFrameBytes = 4 + maximumHeaderBytes + maximumPCMBytes
    static let maximumLineBytes = PCMRequest.base64Bytes(seconds: maximumSeconds) + 1024 + maximumHeaderBytes

    let samples: [Float]
    let language: Language
    let prompt: String

    private struct Header: Decodable {
        let language: Language?
        let prompt: String?
    }

    private struct Payload: Decodable {
        let pcm: String?
        let language: Language?
        let prompt: String?
    }

    /// Binary: tag 0x04, then a uint32 LE header length, the JSON header
    /// `{"language":…,"prompt":…}` and raw float32 PCM. JSON: `{"pcm":…,"language":…,"prompt":…}`.
    static func decode(_ line: Data) throws -> Self {
        if line.first == PCMRequest.binaryWhisperTag {
            let (header, samples) = try HeaderedFrame.split(
                line.dropFirst(), maximumHeaderBytes: maximumHeaderBytes, maximumSeconds: maximumSeconds,
                as: Header.self, error: "Expected a Whisper header with language de, en, or auto")
            return try make(samples, header.language, header.prompt)
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: line) else {
            throw WorkerError.message("Expected a Whisper request with PCM and language de, en, or auto")
        }
        return try make(PCMRequest.decodeBase64(payload.pcm, maximumSeconds: maximumSeconds),
                        payload.language, payload.prompt)
    }

    private static func make(_ samples: [Float], _ language: Language?, _ prompt: String?) throws -> Self {
        guard let language else {
            throw WorkerError.message("Whisper requests require language de, en, or auto")
        }
        let prompt = prompt ?? ""
        guard prompt.utf8.count <= maximumPromptBytes else {
            throw WorkerError.message("Whisper prompt exceeds \(maximumPromptBytes) bytes")
        }
        return WhisperRequest(samples: samples, language: language, prompt: prompt)
    }
}

/// The decoding rules LocalVoice's Python Whisper backend (mlx-whisper 0.4.3 plus
/// LocalVoice's guards) applied, as values and pure functions the protocol tests check
/// without a model. `WhisperSession` hands the values to whisper.cpp's `whisper_full`.
enum WhisperRules {
    /// Whisper's fallback ladder: 0.0, 0.2, … 1.0, one sample per rung (mlx-whisper's
    /// `transcribe()` sets no `best_of`).
    static let temperatureIncrement: Float = 0.2
    static let temperatures: [Float] = stride(from: 0, through: 1.0001, by: 0.2).map { Float($0) }
    static let samplesPerTemperature = 1
    /// openai-whisper's thresholds. whisper.cpp tests repetition inside the ladder by the
    /// entropy of the last 32 sampled tokens, at the same 2.4 it documents as the analogue of
    /// openai's compression-ratio threshold; the zlib ratio itself is checked on the result
    /// (`isLooped`).
    static let compressionRatioThreshold: Float = 2.4
    static let entropyThreshold: Float = 2.4
    static let logProbThreshold: Float = -1.0
    /// A window the model scores above this as non-speech is dropped, whatever its text.
    static let noSpeechThreshold: Float = 0.6
    /// openai-whisper keeps the last `n_text_ctx / 2 - 1` prompt tokens (448 / 2 - 1), and
    /// so does whisper.cpp after its <|startofprev|>.
    static let maximumPromptTokens = 448 / 2 - 1

    /// `<|endoftext|>` and the other special-token strings. The tokenizer would read them
    /// as control tokens; the prompt is text only.
    static func strippingSpecialTokens(_ text: String) -> String {
        text.replacingOccurrences(of: #"<\|[^<>|]*\|>"#, with: "", options: .regularExpression)
    }

    /// The prompt tokens: openai-whisper encodes `" " + prompt.strip()`, drops nothing but
    /// special tokens, and keeps the last tokens when the prompt is too long.
    static func promptTokens(_ prompt: String, specialTokenBegin: Int, encode: (String) -> [Int]) -> [Int] {
        let text = strippingSpecialTokens(prompt).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        let tokens = encode(" " + text).filter { $0 < specialTokenBegin }
        return Array(tokens.suffix(maximumPromptTokens))
    }

    /// German or English, whichever the model scores higher. Whisper's own ranking over 99
    /// languages readily picks Dutch or Afrikaans for German speech.
    static func restrictedLanguage(german: Float, english: Float) -> String {
        german > english ? "de" : "en"
    }

    /// zlib ratio of the UTF-8 text, as openai-whisper computes it. Empty text is not a loop.
    static func compressionRatio(_ text: String) -> Float {
        let data = Data(text.utf8)
        guard !data.isEmpty, let compressed = try? (data as NSData).compressed(using: .zlib),
              compressed.length > 0 else { return 0 }
        return Float(data.count) / Float(compressed.length)
    }

    /// A segment that still fails openai's repetition check after the whole ladder:
    /// mlx-whisper returned the last attempt regardless, which is how loops reached the text.
    static func isLooped(compressionRatio: Float, noSpeechProb: Float) -> Bool {
        compressionRatio > compressionRatioThreshold && noSpeechProb <= noSpeechThreshold
    }

    /// One decoded segment: its text, time span in centiseconds and no-speech probability.
    struct Segment: Equatable {
        var text: String
        var start: Int
        var end: Int
        var noSpeechProb: Float

        var isLooped: Bool {
            WhisperRules.isLooped(compressionRatio: WhisperRules.compressionRatio(text), noSpeechProb: noSpeechProb)
        }
    }

    /// The transcript: segments the model scores as non-speech contribute nothing (whisper.cpp
    /// drops them only when they are also unsure, as openai-whisper does), the rest are
    /// trimmed and joined with single spaces.
    static func text(of segments: [Segment]) -> String {
        segments
            .filter { $0.noSpeechProb <= noSpeechThreshold }
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// A loop repair decodes at least this much audio: whisper.cpp skips input of 100 ms
    /// or less and reports success with no segments, which would erase the segment.
    static let repairMinimumSamples = 16_000

    /// The audio of one segment (`start`..<`end` in centiseconds) cut out of the request,
    /// padded with silence to the repair minimum; nil when the span holds no audio. The
    /// repair decodes exactly this, so it can neither hear nor repeat what follows the
    /// segment (the encoder always reads a whole 30-second window from where it starts).
    static func repairAudio(_ samples: [Float], start: Int, end: Int) -> [Float]? {
        let from = max(0, start * 160)
        let to = min(samples.count, end * 160)
        guard from < to else { return nil }
        var audio = Array(samples[from..<to])
        if audio.count < repairMinimumSamples {
            audio.append(contentsOf: [Float](repeating: 0, count: repairMinimumSamples - audio.count))
        }
        return audio
    }

    /// The segments of a repair, whose times count from the start of the repaired
    /// segment's audio, moved to where that audio lies in the request and kept inside it
    /// (the padding of a short repair is not part of the request).
    static func placing(_ retry: [Segment], in segment: Segment) -> [Segment] {
        retry.map { piece in
            var placed = piece
            placed.start = min(segment.start + max(piece.start, 0), segment.end)
            placed.end = min(segment.start + max(piece.end, 0), segment.end)
            return placed
        }
    }

    /// The loudest 100 ms frame must reach this RMS (about -40 dBFS, the level LocalVoice's
    /// recorder treats as speech without its VAD) for a request to be decoded at all.
    static let silenceRMS: Float = 0.01

    /// Whether at least `count` 100 ms frames reach speech level.
    static func hasSpeech(_ samples: ArraySlice<Float>, frames count: Int = 1, frame: Int = 1_600) -> Bool {
        var found = 0
        var index = samples.startIndex
        while index < samples.endIndex {
            let end = min(index + frame, samples.endIndex)
            var sum: Float = 0
            for sample in samples[index..<end] { sum += sample * sample }
            if (sum / Float(end - index)).squareRoot() >= silenceRMS {
                found += 1
                if found >= count { return true }
            }
            index = end
        }
        return false
    }

    /// Whisper Large V3 Turbo never scores silence as non-speech (its no-speech probability
    /// stays near 1e-10, in mlx-whisper too) and reads "Vielen Dank." or "Thank you." into
    /// it. Audio without a single frame at speech level is therefore not decoded.
    static func isSilent(_ samples: [Float]) -> Bool {
        !hasSpeech(samples[...])
    }

    /// `whisper_full` decodes what is left after a window's last timestamp as a window of
    /// its own, and one shorter than this (centiseconds) without the prompt or the text so
    /// far. When that leftover is the quiet end of a recording, Whisper writes "Thank you."
    /// or "Vielen Dank." there.
    static let leftoverWindow = 500
    /// What a segment from such a leftover must hold to count: 0.3 s at speech level, more
    /// than the tail of the previous word.
    static let leftoverSpeechFrames = 3
    /// Requests up to one window are decoded as they always were.
    static let window = 3_000

    /// The silence gate per segment: one whose own time span has no frame at speech level
    /// is dropped, and in a request longer than one window so is one that starts in the
    /// last five seconds, after other text, with less than 0.3 s at speech level. A segment
    /// without a span is kept.
    static func droppingUnvoiced(_ segments: [Segment], samples: [Float]) -> [Segment] {
        let total = samples.count / 160
        return segments.enumerated().filter { index, segment in
            let start = min(max(segment.start, 0) * 160, samples.count)
            let end = min(max(segment.end, 0) * 160, samples.count)
            guard end > start else { return true }
            let leftover = index > 0 && total > window && segment.start >= total - leftoverWindow
            return hasSpeech(samples[start..<end], frames: leftover ? leftoverSpeechFrames : 1)
        }.map(\.element)
    }
}

/// Whisper's byte-level BPE (tiktoken's algorithm): the text is split with GPT-2's
/// pattern, and each piece's bytes are merged pairwise, always the pair whose merged bytes
/// have the lowest rank, which in Whisper's vocabulary is the token ID. whisper.cpp's own
/// tokenizer matches the longest vocabulary entry instead and splits words differently
/// (" Parakeet" as " Para|kee|t" where Whisper was trained on " Par|ake|et"), which
/// weakens the vocabulary prompt.
struct WhisperBPE {
    /// Text token bytes to ID; every single byte has an entry.
    let ranks: [[UInt8]: Int]

    private static let pattern = try! NSRegularExpression(
        pattern: #"'s|'t|'re|'ve|'m|'ll|'d| ?\p{L}+| ?\p{N}+| ?[^\s\p{L}\p{N}]+|\s+(?!\S)|\s+"#)

    /// The pre-tokenized pieces, as tiktoken splits them.
    static func pieces(_ text: String) -> [String] {
        let range = NSRange(text.startIndex..., in: text)
        return pattern.matches(in: text, range: range).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }

    func encode(_ text: String) -> [Int] {
        Self.pieces(text).flatMap { encode(piece: Array($0.utf8)) }
    }

    /// Tiktoken's merge order (always the lowest-ranked pair, the leftmost of equals) in
    /// O(n log n): the parts are a linked list, the candidate pairs a heap, and a pair
    /// whose parts have changed since it was queued is skipped when it comes up. Scanning
    /// every pair again after each merge took seconds for one long piece.
    private func encode(piece: [UInt8]) -> [Int] {
        if let whole = ranks[piece] { return [whole] }
        let count = piece.count
        var parts = piece.map { [$0] }
        var next = Array(1...count)             // count: the end
        var previous = Array(-1..<(count - 1))  // -1: the start
        var alive = [Bool](repeating: true, count: count)
        var version = [Int](repeating: 0, count: count)
        var heap = PairHeap()
        func candidate(_ left: Int) -> PairHeap.Pair? {
            let right = next[left]
            guard right < count, let rank = ranks[parts[left] + parts[right]] else { return nil }
            return PairHeap.Pair(rank: rank, left: left, right: right,
                                 leftVersion: version[left], rightVersion: version[right])
        }
        for index in 0..<(count - 1) {
            if let pair = candidate(index) { heap.push(pair) }
        }
        while let pair = heap.pop() {
            let (left, right) = (pair.left, pair.right)
            guard alive[left], alive[right], next[left] == right,
                  version[left] == pair.leftVersion, version[right] == pair.rightVersion else { continue }
            parts[left] += parts[right]
            parts[right] = []
            alive[right] = false
            version[left] += 1
            next[left] = next[right]
            if next[right] < count { previous[next[right]] = left }
            if previous[left] >= 0, let pair = candidate(previous[left]) { heap.push(pair) }
            if let pair = candidate(left) { heap.push(pair) }
        }
        var tokens: [Int] = []
        var index = 0
        while index < count {
            if let token = ranks[parts[index]] { tokens.append(token) }
            index = next[index]
        }
        return tokens
    }
}

/// A binary min-heap of merge candidates, ordered by rank, then by position.
private struct PairHeap {
    struct Pair {
        let rank: Int
        let left: Int
        let right: Int
        let leftVersion: Int
        let rightVersion: Int

        func precedes(_ other: Pair) -> Bool {
            rank != other.rank ? rank < other.rank : left < other.left
        }
    }

    private var items: [Pair] = []

    mutating func push(_ pair: Pair) {
        items.append(pair)
        var child = items.count - 1
        while child > 0 {
            let parent = (child - 1) / 2
            guard items[child].precedes(items[parent]) else { break }
            items.swapAt(child, parent)
            child = parent
        }
    }

    mutating func pop() -> Pair? {
        guard let first = items.first else { return nil }
        let last = items.removeLast()
        guard !items.isEmpty else { return first }
        items[0] = last
        var parent = 0
        while true {
            let left = 2 * parent + 1, right = left + 1
            var smallest = parent
            if left < items.count, items[left].precedes(items[smallest]) { smallest = left }
            if right < items.count, items[right].precedes(items[smallest]) { smallest = right }
            if smallest == parent { break }
            items.swapAt(parent, smallest)
            parent = smallest
        }
        return first
    }
}

struct LineReader {
    enum Line: Equatable {
        case bytes(Data)
        case oversized
    }

    /// The longest JSON line; a binary frame is also held to its tag's own limit.
    let limit: Int
    /// The audio one request may carry, for the error an oversized request gets.
    let maximumSeconds: Int
    private let nextChunk: () throws -> Data
    private var chunk = Data()

    init(limit: Int = PCMRequest.maximumLineBytes, maximumSeconds: Int = PCMRequest.maximumSeconds,
         nextChunk: (() throws -> Data)? = nil) {
        self.limit = limit
        self.maximumSeconds = maximumSeconds
        self.nextChunk = nextChunk ?? Self.readInput
    }

    private mutating func ensureAvailable(_ needed: Int) throws -> Bool {
        while chunk.count < needed {
            let more = try nextChunk()
            if more.isEmpty { return false }
            chunk.append(more)
        }
        return true
    }

    private mutating func nextBinaryFrame(tag: UInt8) throws -> Line? {
        // Header: 1-byte tag + 4-byte little-endian uint32 byte count.
        guard try ensureAvailable(5) else { return nil }
        let start = chunk.startIndex
        let length = Int(UInt32(chunk[start + 1])
            | (UInt32(chunk[start + 2]) << 8)
            | (UInt32(chunk[start + 3]) << 16)
            | (UInt32(chunk[start + 4]) << 24))
        chunk = chunk[(start + 5)...]

        let maxBytes = min(limit, PCMRequest.maximumFrameBytes(tag: tag))
        if length > maxBytes {
            var remaining = length
            while remaining > 0 {
                if chunk.isEmpty {
                    chunk = try nextChunk()
                    if chunk.isEmpty { break }
                }
                let dropCount = min(remaining, chunk.count)
                chunk = chunk[(chunk.startIndex + dropCount)...]
                remaining -= dropCount
            }
            return .oversized
        }

        var payload = Data(capacity: 1 + length)
        payload.append(tag)
        var remaining = length
        while remaining > 0 {
            if chunk.isEmpty {
                chunk = try nextChunk()
                if chunk.isEmpty { return nil }
            }
            let take = min(remaining, chunk.count)
            let end = chunk.startIndex + take
            payload.append(contentsOf: chunk[..<end])
            chunk = chunk[end...]
            remaining -= take
        }
        return .bytes(payload)
    }

    mutating func next() throws -> Line? {
        if chunk.isEmpty {
            chunk = try nextChunk()
            if chunk.isEmpty { return nil }
        }
        if let first = chunk.first, PCMRequest.binaryTags.contains(first) {
            return try nextBinaryFrame(tag: first)
        }

        var line = Data()
        var oversized = false
        while true {
            if chunk.isEmpty {
                chunk = try nextChunk()
                if chunk.isEmpty {
                    if oversized { return .oversized }
                    return line.isEmpty ? nil : .bytes(line)
                }
            }

            let newline = chunk.firstIndex(of: 0x0a)
            let end = newline ?? chunk.endIndex
            if !oversized {
                let count = end - chunk.startIndex
                if count <= limit - line.count {
                    line.append(contentsOf: chunk[..<end])
                } else {
                    oversized = true
                    line.removeAll()
                }
            }
            if let newline {
                chunk = chunk[(newline + 1)...]
                return oversized ? .oversized : .bytes(line)
            }
            chunk = Data()
        }
    }

    private static func readInput() throws -> Data {
        var data = Data(count: 64 * 1024)
        while true {
            let count = data.withUnsafeMutableBytes { read(STDIN_FILENO, $0.baseAddress, $0.count) }
            if count >= 0 {
                data.count = count
                return data
            }
            let code = errno
            if code != EINTR { throw WorkerError.system("read stdin", code) }
        }
    }
}

struct Response: Encodable {
    let event: String
    var text: String? = nil
    var error: String? = nil
    var binary: Bool? = nil
    var language: String? = nil

    static let ready = Response(event: "ready", binary: true)
    static func result(_ text: String, language: String? = nil) -> Self {
        Response(event: "result", text: text, language: language)
    }
    static func failure(_ error: String) -> Self { Response(event: "error", error: error) }
}

func send(_ response: Response, to output: FileHandle) throws {
    var json = try JSONEncoder().encode(response)
    json.append(0x0a)
    try output.write(contentsOf: json)
}

func serve(
    output: FileHandle,
    reader: LineReader = LineReader(),
    isolation: isolated (any Actor)? = #isolation,
    handle: (Data) async throws -> Response
) async throws {
    var reader = reader
    try send(.ready, to: output)
    while let line = try reader.next() {
        let response: Response
        do {
            guard case .bytes(let data) = line else {
                throw WorkerError.message(
                    "Request exceeds the limit of \(reader.maximumSeconds) seconds of audio (\(reader.limit) bytes)")
            }
            response = try await handle(data)
        } catch {
            response = .failure(error.localizedDescription)
        }
        try send(response, to: output)
    }
}
