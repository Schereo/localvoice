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
    static let maximumSeconds = 30
    static let maximumPCMBytes = 16_000 * maximumSeconds * 4
    static let maximumBase64Bytes = ((maximumPCMBytes + 2) / 3) * 4
    static let maximumLineBytes = maximumBase64Bytes + 1024
    static let binaryPCMTag: UInt8 = 0x01
    static let binaryQwenTag: UInt8 = 0x03
    static let binaryWhisperTag: UInt8 = 0x04
    static let binaryTags: Set<UInt8> = [binaryPCMTag, binaryQwenTag, binaryWhisperTag]

    /// The largest payload a binary frame with this tag may carry.
    static func maximumFrameBytes(tag: UInt8) -> Int {
        switch tag {
        case binaryQwenTag: QwenRequest.maximumFrameBytes
        case binaryWhisperTag: WhisperRequest.maximumFrameBytes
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

    static func decodeRawPCM(_ bytes: Data) throws -> [Float] {
        guard !bytes.isEmpty, bytes.count <= maximumPCMBytes, bytes.count.isMultiple(of: 4) else {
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

    static func decodeBase64(_ pcm: String?) throws -> [Float] {
        guard let pcm, !pcm.isEmpty,
              pcm.utf8.count <= maximumBase64Bytes,
              let bytes = Data(base64Encoded: pcm) else {
            throw WorkerError.message("Expected nonempty base64 float32 PCM at 16 kHz, at most \(maximumSeconds) seconds")
        }
        return try decodeRawPCM(bytes)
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
        _ body: Data, maximumHeaderBytes: Int, as: Header.Type, error: String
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
        return (header, try PCMRequest.decodeRawPCM(body[(start + 4 + length)...]))
    }
}

/// One Whisper request: at most 30 seconds of PCM, the language and the prompt (the
/// vocabulary as plain text; the helper tokenizes and caps it).
struct WhisperRequest: Equatable {
    enum Language: String, Decodable {
        case de, en, auto

        /// Whisper's language code; nil detects German or English.
        var code: String? {
            self == .auto ? nil : rawValue
        }
    }

    static let maximumPromptBytes = 16 * 1024
    static let maximumHeaderBytes = maximumPromptBytes + 1024
    static let maximumFrameBytes = 4 + maximumHeaderBytes + PCMRequest.maximumPCMBytes
    static let maximumLineBytes = PCMRequest.maximumLineBytes + maximumHeaderBytes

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
                line.dropFirst(), maximumHeaderBytes: maximumHeaderBytes, as: Header.self,
                error: "Expected a Whisper header with language de, en, or auto")
            return try make(samples, header.language, header.prompt)
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: line) else {
            throw WorkerError.message("Expected a Whisper request with PCM and language de, en, or auto")
        }
        return try make(PCMRequest.decodeBase64(payload.pcm), payload.language, payload.prompt)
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

    /// The loudest 100 ms frame must reach this RMS (about -40 dBFS, the level LocalVoice's
    /// recorder treats as speech without its VAD) for a request to be decoded at all.
    static let silenceRMS: Float = 0.01

    /// Whisper Large V3 Turbo never scores silence as non-speech (its no-speech probability
    /// stays near 1e-10, in mlx-whisper too) and reads "Vielen Dank." or "Thank you." into
    /// it. Audio without a single frame at speech level is therefore not decoded.
    static func isSilent(_ samples: [Float], frame: Int = 1_600) -> Bool {
        var index = 0
        while index < samples.count {
            let end = min(index + frame, samples.count)
            var sum: Float = 0
            for sample in samples[index..<end] { sum += sample * sample }
            if (sum / Float(end - index)).squareRoot() >= silenceRMS { return false }
            index = end
        }
        return true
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

    private func encode(piece: [UInt8]) -> [Int] {
        if let whole = ranks[piece] { return [whole] }
        var parts = piece.map { [$0] }
        while parts.count > 1 {
            var best: (index: Int, rank: Int)?
            for index in 0..<(parts.count - 1) {
                if let rank = ranks[parts[index] + parts[index + 1]], rank < (best?.rank ?? .max) {
                    best = (index, rank)
                }
            }
            guard let (index, _) = best else { break }
            parts[index] += parts.remove(at: index + 1)
        }
        return parts.compactMap { ranks[$0] }
    }
}

struct LineReader {
    enum Line: Equatable {
        case bytes(Data)
        case oversized
    }

    private let limit: Int
    private let nextChunk: () throws -> Data
    private var chunk = Data()

    init(limit: Int = PCMRequest.maximumLineBytes, nextChunk: (() throws -> Data)? = nil) {
        self.limit = limit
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
                throw WorkerError.message("Request exceeds the \(PCMRequest.maximumLineBytes)-byte limit")
            }
            response = try await handle(data)
        } catch {
            response = .failure(error.localizedDescription)
        }
        try send(response, to: output)
    }
}
