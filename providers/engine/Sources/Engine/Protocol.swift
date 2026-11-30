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
    static let binaryTags: Set<UInt8> = [binaryPCMTag, binaryQwenTag]

    /// The largest payload a binary frame with this tag may carry.
    static func maximumFrameBytes(tag: UInt8) -> Int {
        tag == binaryQwenTag ? QwenRequest.maximumFrameBytes : maximumPCMBytes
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
            let body = line.dropFirst()
            guard body.count >= 4 else {
                throw WorkerError.message("Qwen frame is missing its header")
            }
            let start = body.startIndex
            let length = Int(UInt32(body[start])
                | (UInt32(body[start + 1]) << 8)
                | (UInt32(body[start + 2]) << 16)
                | (UInt32(body[start + 3]) << 24))
            guard length <= maximumHeaderBytes, length <= body.count - 4,
                  let header = try? JSONDecoder().decode(Header.self, from: body[(start + 4)..<(start + 4 + length)]) else {
                throw WorkerError.message("Expected a Qwen header with language de, en, or auto")
            }
            let samples = try PCMRequest.decodeRawPCM(body[(start + 4 + length)...])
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

    static let ready = Response(event: "ready", binary: true)
    static func result(_ text: String) -> Self { Response(event: "result", text: text) }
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
    handle: (Data) async throws -> String
) async throws {
    var reader = reader
    try send(.ready, to: output)
    while let line = try reader.next() {
        let response: Response
        do {
            guard case .bytes(let data) = line else {
                throw WorkerError.message("Request exceeds the \(PCMRequest.maximumLineBytes)-byte limit")
            }
            response = try await .result(handle(data))
        } catch {
            response = .failure(error.localizedDescription)
        }
        try send(response, to: output)
    }
}
