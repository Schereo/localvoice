import Accelerate
import CryptoKit
import Foundation

// Silero VAD v6.2.1 in Swift, over the pinned upstream `silero_vad.jit`.
//
// The TorchScript archive is a ZIP whose 16 kHz model consists of 15 raw little-endian
// float32 tensors (STFT basis, four Conv1d encoder blocks, an LSTMCell and a 1x1 output
// head). The file is hashed before anything is read from it; the tensors are then taken
// from the same bytes and the forward pass runs here, one 512-sample block at a time,
// exactly as the NumPy port the Python service ran (utils/localvoice_vad.py).

enum SileroVADError: Error, Equatable {
    case digest
    case archive(String)
}

/// Reads entries of a ZIP archive that stores them uncompressed (method 0), as
/// TorchScript does. Anything else is refused, never guessed at.
struct StoredZip {
    let data: Data
    private var entries: [String: Range<Int>] = [:]

    init(_ data: Data) throws {
        self.data = data
        let bytes = [UInt8](data)
        func u16(_ offset: Int) throws -> Int {
            guard offset >= 0, offset + 2 <= bytes.count else { throw SileroVADError.archive("truncated") }
            return Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
        }
        func u32(_ offset: Int) throws -> Int {
            guard offset >= 0, offset + 4 <= bytes.count else { throw SileroVADError.archive("truncated") }
            return Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]) << 16
                | Int(bytes[offset + 3]) << 24
        }
        // The end-of-central-directory record sits in the last 64 KiB + 22 bytes.
        var end = -1
        var cursor = bytes.count - 22
        let lowest = max(0, bytes.count - 22 - 65_535)
        while cursor >= lowest {
            if try u32(cursor) == 0x0605_4b50 { end = cursor; break }
            cursor -= 1
        }
        guard end >= 0 else { throw SileroVADError.archive("no central directory") }
        var count = try u16(end + 10)
        var offset = try u32(end + 16)
        // ZIP64: PyTorch writes it for every archive; the locator precedes the record.
        if count == 0xFFFF || offset == 0xFFFF_FFFF, end >= 20, try u32(end - 20) == 0x0706_4b50 {
            let record = try u32(end - 12)
            guard try u32(record) == 0x0606_4b50 else { throw SileroVADError.archive("bad zip64 record") }
            count = try u32(record + 32)
            offset = try u32(record + 48)
        }
        for _ in 0..<count {
            guard try u32(offset) == 0x0201_4b50 else { throw SileroVADError.archive("bad central entry") }
            let method = try u16(offset + 10)
            var compressed = try u32(offset + 20)
            var size = try u32(offset + 24)
            let nameLength = try u16(offset + 28)
            let extraLength = try u16(offset + 30)
            let commentLength = try u16(offset + 32)
            var local = try u32(offset + 42)
            guard offset + 46 + nameLength <= bytes.count else { throw SileroVADError.archive("truncated name") }
            let name = String(decoding: bytes[(offset + 46)..<(offset + 46 + nameLength)], as: UTF8.self)
            // ZIP64 extended information: sizes and offset that did not fit 32 bits.
            var extra = offset + 46 + nameLength
            let extraEnd = extra + extraLength
            while extra + 4 <= extraEnd {
                let id = try u16(extra), length = try u16(extra + 2)
                if id == 0x0001 {
                    var field = extra + 4
                    if size == 0xFFFF_FFFF { size = try u32(field); field += 8 }
                    if compressed == 0xFFFF_FFFF { compressed = try u32(field); field += 8 }
                    if local == 0xFFFF_FFFF { local = try u32(field) }
                }
                extra += 4 + length
            }
            offset = extraEnd + commentLength
            guard method == 0, compressed == size else { continue }
            guard try u32(local) == 0x0403_4b50 else { throw SileroVADError.archive("bad local header") }
            let start = local + 30 + (try u16(local + 26)) + (try u16(local + 28))
            guard start + size <= bytes.count else { throw SileroVADError.archive("entry out of bounds") }
            entries[name] = start..<(start + size)
        }
    }

    func entry(_ name: String) -> Data? {
        entries[name].map { data.subdata(in: $0) }
    }
}

/// Silero VAD v6.2.1 for 16 kHz audio in 512-sample blocks.
final class SileroVAD {
    static let sha256 = "e1122837f4154c511485fe0b9c64455f7b929c96fbb8d79fbdb336383ebd3720"
    static let byteCount = 2_272_526
    static let chunkSamples = 512
    static let contextSamples = 64
    private static let archivePrefix = "VADr_v6_10_25_noths_re/data/"
    // (name, archive entry, element count), in upstream order.
    static let tensorSpecs: [(String, String, Int)] = [
        ("stft_basis", "2", 258 * 256),
        ("enc0_w", "3", 128 * 129 * 3), ("enc0_b", "4", 128),
        ("enc1_w", "5", 64 * 128 * 3), ("enc1_b", "6", 64),
        ("enc2_w", "7", 64 * 64 * 3), ("enc2_b", "8", 64),
        ("enc3_w", "9", 128 * 64 * 3), ("enc3_b", "10", 128),
        ("rnn_w_ih", "11", 512 * 128), ("rnn_w_hh", "12", 512 * 128),
        ("rnn_b_ih", "13", 512), ("rnn_b_hh", "14", 512),
        ("dec_w", "15", 128), ("dec_b", "16", 1),
    ]

    // Weights in the layouts the forward pass reads row by row.
    private let basis: [Float]        // (258, 256): one STFT basis row per output bin
    private let enc0: [Float]         // (128, 3*129): [o][k*129 + c] = W[o][c][k]
    private let enc0b: [Float]
    private let enc1: [Float]         // (64, 3*128)
    private let enc1b: [Float]
    private let enc2: [Float]         // (64, 3*64)
    private let enc2b: [Float]
    private let enc3: [Float]         // (128, 64): the centre tap only (the input has one frame)
    private let enc3b: [Float]
    private let wih: [Float]          // (512, 128)
    private let whh: [Float]          // (512, 128)
    private let rnnb: [Float]         // b_ih + b_hh
    private let decw: [Float]
    private let decb: Float

    private var context = [Float](repeating: 0, count: SileroVAD.contextSamples)
    private var h = [Float](repeating: 0, count: 128)
    private var c = [Float](repeating: 0, count: 128)

    /// Hashes the asset's bytes, then reads the tensors from those same bytes.
    static func load(contentsOf url: URL) throws -> SileroVAD {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: byteCount + 1) ?? Data()
        guard data.count == byteCount,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha256 else {
            throw SileroVADError.digest
        }
        return try SileroVAD(archive: data)
    }

    convenience init(archive data: Data) throws {
        let zip = try StoredZip(data)
        var tensors: [String: [Float]] = [:]
        for (name, entry, count) in Self.tensorSpecs {
            guard let raw = zip.entry(Self.archivePrefix + entry), raw.count == count * 4 else {
                throw SileroVADError.archive("unexpected tensor \(name)")
            }
            tensors[name] = raw.withUnsafeBytes { buffer in
                (0..<count).map { Float(bitPattern: UInt32(littleEndian: buffer.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) }
            }
        }
        self.init(tensors: tensors)
    }

    init(tensors t: [String: [Float]]) {
        func conv(_ w: [Float], out: Int, inp: Int) -> [Float] {
            var result = [Float](repeating: 0, count: out * inp * 3)
            for o in 0..<out { for ch in 0..<inp { for k in 0..<3 {
                result[o * inp * 3 + k * inp + ch] = w[(o * inp + ch) * 3 + k]
            } } }
            return result
        }
        basis = t["stft_basis"]!
        enc0 = conv(t["enc0_w"]!, out: 128, inp: 129); enc0b = t["enc0_b"]!
        enc1 = conv(t["enc1_w"]!, out: 64, inp: 128); enc1b = t["enc1_b"]!
        enc2 = conv(t["enc2_w"]!, out: 64, inp: 64); enc2b = t["enc2_b"]!
        let w3 = t["enc3_w"]!
        enc3 = (0..<(128 * 64)).map { index in w3[index * 3 + 1] }
        enc3b = t["enc3_b"]!
        wih = t["rnn_w_ih"]!; whh = t["rnn_w_hh"]!
        rnnb = zip(t["rnn_b_ih"]!, t["rnn_b_hh"]!).map { $0 + $1 }
        decw = t["dec_w"]!; decb = t["dec_b"]![0]
    }

    func resetStates() {
        for index in context.indices { context[index] = 0 }
        for index in 0..<128 { h[index] = 0; c[index] = 0 }
    }

    private static func dot(_ a: UnsafePointer<Float>, _ b: UnsafePointer<Float>, _ n: Int) -> Float {
        var result: Float = 0
        vDSP_dotpr(a, 1, b, 1, &result, vDSP_Length(n))
        return result
    }

    /// out[o] = relu(bias[o] + weights[o] · input) for `outputs` rows of `width`.
    private static func dense(_ input: UnsafePointer<Float>, _ weights: [Float], _ bias: [Float],
                              outputs: Int, width: Int, into out: UnsafeMutablePointer<Float>) {
        weights.withUnsafeBufferPointer { w in
            for o in 0..<outputs {
                out[o] = max(0, bias[o] + dot(input, w.baseAddress! + o * width, width))
            }
        }
    }

    /// The speech probability of one 512-sample block; updates the recurrent state.
    func probability(_ chunk: UnsafeBufferPointer<Float>) -> Float {
        precondition(chunk.count == Self.chunkSamples)
        // 64 samples of context + the block + a 64-sample right reflection pad.
        var buffer = [Float](repeating: 0, count: 640)
        for index in 0..<64 { buffer[index] = context[index] }
        for index in 0..<512 { buffer[64 + index] = chunk[index] }
        for index in 0..<64 { buffer[576 + index] = buffer[574 - index] }
        for index in 0..<64 { context[index] = buffer[512 + index] }

        // STFT: four frames of 256 at hop 128, magnitude of 129 bins, into rows 1...4
        // of the zero-padded input of the first convolution.
        var p0 = [Float](repeating: 0, count: 6 * 129)
        buffer.withUnsafeBufferPointer { samples in
            basis.withUnsafeBufferPointer { b in
                for frame in 0..<4 {
                    let x = samples.baseAddress! + frame * 128
                    for bin in 0..<129 {
                        let re = Self.dot(x, b.baseAddress! + bin * 256, 256)
                        let im = Self.dot(x, b.baseAddress! + (bin + 129) * 256, 256)
                        p0[(frame + 1) * 129 + bin] = (re * re + im * im).squareRoot()
                    }
                }
            }
        }
        // Conv1d(129 -> 128, k3, s1, p1) + ReLU: four frames, into rows 1...4 of p1.
        var p1 = [Float](repeating: 0, count: 6 * 128)
        p0.withUnsafeBufferPointer { input in
            p1.withUnsafeMutableBufferPointer { out in
                for frame in 0..<4 {
                    Self.dense(input.baseAddress! + frame * 129, enc0, enc0b, outputs: 128, width: 387,
                               into: out.baseAddress! + (frame + 1) * 128)
                }
            }
        }
        // Conv1d(128 -> 64, k3, s2, p1) + ReLU: two frames, into rows 1...2 of p2.
        var p2 = [Float](repeating: 0, count: 3 * 64)
        p1.withUnsafeBufferPointer { input in
            p2.withUnsafeMutableBufferPointer { out in
                for frame in 0..<2 {
                    Self.dense(input.baseAddress! + 2 * frame * 128, enc1, enc1b, outputs: 64, width: 384,
                               into: out.baseAddress! + (frame + 1) * 64)
                }
            }
        }
        // Conv1d(64 -> 64, k3, s2, p1) + ReLU: one frame.
        var x2 = [Float](repeating: 0, count: 64)
        p2.withUnsafeBufferPointer { input in
            x2.withUnsafeMutableBufferPointer { out in
                Self.dense(input.baseAddress!, enc2, enc2b, outputs: 64, width: 192, into: out.baseAddress!)
            }
        }
        // Conv1d(64 -> 128, k3, s1, p1) on one frame: only the centre tap sees data.
        var x3 = [Float](repeating: 0, count: 128)
        x2.withUnsafeBufferPointer { input in
            x3.withUnsafeMutableBufferPointer { out in
                Self.dense(input.baseAddress!, enc3, enc3b, outputs: 128, width: 64, into: out.baseAddress!)
            }
        }
        // LSTMCell(128 -> 128), gates i, f, g, o.
        var gates = [Float](repeating: 0, count: 512)
        x3.withUnsafeBufferPointer { x in
            h.withUnsafeBufferPointer { state in
                wih.withUnsafeBufferPointer { wi in
                    whh.withUnsafeBufferPointer { wh in
                        for row in 0..<512 {
                            gates[row] = Self.dot(x.baseAddress!, wi.baseAddress! + row * 128, 128)
                                + Self.dot(state.baseAddress!, wh.baseAddress! + row * 128, 128) + rnnb[row]
                        }
                    }
                }
            }
        }
        func sigmoid(_ value: Float) -> Float { 1 / (1 + Foundation.exp(-value)) }
        var logit = decb
        for index in 0..<128 {
            let i = sigmoid(gates[index]), f = sigmoid(gates[128 + index])
            let g = Foundation.tanh(gates[256 + index]), o = sigmoid(gates[384 + index])
            c[index] = f * c[index] + i * g
            h[index] = o * Foundation.tanh(c[index])
            // Output head: ReLU, 1x1 convolution, sigmoid.
            logit += max(0, h[index]) * decw[index]
        }
        return sigmoid(logit)
    }

    func probability(_ chunk: [Float]) -> Float {
        chunk.withUnsafeBufferPointer { probability($0) }
    }
}
