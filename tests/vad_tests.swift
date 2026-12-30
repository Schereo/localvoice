import Foundation

// Usage: vad-tests [silero_vad.jit]
// The Swift Silero VAD against the upstream model: the probabilities in
// tests/fixtures/silero-vad-vectors.json were computed by PyTorch from the pinned v6.3
// silero_vad.jit for syntheticSignal(). Without the weights (scripts/check.sh finds
// them in build/dev or LOCALVOICE_VAD_PATH) that comparison is skipped, not failed.
@main
struct SileroVADTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    /// Integer arithmetic only, so Python and Swift build the same float32 input: LCG noise
    /// at ±0.01 with a gliding train of ringing pulses (130-189 samples apart) under a
    /// syllable-like envelope from 0.5 s to 2.5 s.
    static func syntheticSignal(count: Int = 48_000) -> [Float] {
        var state: Int64 = 12345
        var phase = 0
        var out = [Float](repeating: 0, count: count)
        for index in 0..<count {
            state = (state * 1_103_515_245 + 12345) % 2_147_483_648
            var value = Int((state >> 16) % 2001) - 1000
            if 8000 <= index && index < 40000 {
                let period = 130 + (index / 160) % 60
                phase = (phase + 1) % period
                let ring = phase < 80 ? 30000 * (80 - phase) / 80 : 0
                let pulse = (phase / 14) % 2 == 0 ? ring : -ring
                let syllable = (index / 250) % 16
                let envelope = syllable < 8 ? syllable : 16 - syllable
                value += pulse * envelope / 8
            }
            out[index] = Float(value) / Float(100000.0)
        }
        return out
    }

    static func weights() -> URL? {
        let candidates: [String?] = [CommandLine.arguments.dropFirst().first,
                          ProcessInfo.processInfo.environment["LOCALVOICE_VAD_PATH"],
                          root.appendingPathComponent("build/dev/silero_vad.jit").path]
        return candidates.compactMap { $0 }.map { URL(fileURLWithPath: $0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func main() {
        runSuite("Silero VAD", [
            ("an asset with the wrong digest is refused before it is read", {
                let scratch = scratchDirectory("vad")
                let path = scratch.appendingPathComponent("silero_vad.jit")
                try Data("x".utf8).write(to: path)
                do {
                    _ = try SileroVAD.load(contentsOf: path)
                    throw TestFailure(description: "loaded a corrupt asset")
                } catch SileroVADError.digest {}
            }),
            ("tensors are read from a stored ZIP archive", {
                // zip -0 stores every entry uncompressed, as TorchScript does.
                let scratch = scratchDirectory("vad-zip")
                let data = scratch.appendingPathComponent("silero_vad/data", isDirectory: true)
                try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
                for (_, entry, count) in SileroVAD.tensorSpecs {
                    try Data(count: count * 4).write(to: data.appendingPathComponent(entry))
                }
                try Data("ignored".utf8).write(to: data.appendingPathComponent("99"))
                let zip = Process()
                zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
                zip.currentDirectoryURL = scratch
                zip.arguments = ["-q", "-0", "-r", "model.zip", "silero_vad"]
                try zip.run()
                zip.waitUntilExit()
                try expectEqual(zip.terminationStatus, 0, "zip")
                let vad = try SileroVAD(archive: Data(contentsOf: scratch.appendingPathComponent("model.zip")))
                // All weights zero: the logit is 0 and the probability exactly one half.
                try expectEqual(vad.probability([Float](repeating: 0.3, count: 512)), 0.5)
                do {
                    _ = try SileroVAD(archive: Data("not a zip".utf8))
                    throw TestFailure(description: "accepted a non-archive")
                } catch SileroVADError.archive {}
            }),
            ("probabilities match the upstream model", {
                guard let url = weights() else {
                    // CI fetches the weights first and sets this: there, a skip would
                    // let an implementation that returns 0.5 for everything pass.
                    try expect(ProcessInfo.processInfo.environment["LOCALVOICE_REQUIRE_VAD"] != "1",
                               "LOCALVOICE_REQUIRE_VAD is set, but there is no silero_vad.jit (scripts/build-dev-app.py --fetch-vad)")
                    print("  (skipped: no silero_vad.jit; run scripts/build-dev-app.py --fetch-vad or pass its path)")
                    return
                }
                let fixture = try JSONSerialization.jsonObject(
                    with: Data(contentsOf: root.appendingPathComponent("tests/fixtures/silero-vad-vectors.json"))
                ) as? [String: Any]
                let expected = (fixture?["probabilities"] as? [Double]) ?? []
                let vad = try SileroVAD.load(contentsOf: url)
                let signal = syntheticSignal()
                for pass in 0..<2 {
                    var worst = 0.0
                    for (block, reference) in expected.enumerated() {
                        let chunk = Array(signal[(block * 512)..<(block * 512 + 512)])
                        let value = Double(vad.probability(chunk))
                        worst = max(worst, abs(value - reference))
                        try expect((value >= 0.5) == (reference >= 0.5), "decision differs at block \(block)")
                    }
                    try expect(worst < 1e-4, "largest difference \(worst)")
                    try expectEqual(expected.count, 93)
                    try expectEqual(expected.filter { $0 >= 0.5 }.count, 64, "speech blocks in the fixture")
                    if pass == 0 { vad.resetStates() }  // the second pass must repeat the first
                }
            }),
        ])
    }
}
