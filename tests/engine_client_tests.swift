import Darwin
import Foundation

// The engine clients against a stand-in for localvoice-engine: this binary, started as
// `--fake-engine` through a small /bin/sh wrapper, speaks the helper's protocol, logs
// each request as a JSON line and answers as FAKE_ENGINE_MODE says. Ports
// tests/test_parakeet_backend.py, test_qwen_backend.py and test_whisper_backend.py.

// MARK: - The fake engine

enum FakeEngine {
    static func run(_ arguments: [String]) -> Never {
        let environment = ProcessInfo.processInfo.environment
        let mode = environment["FAKE_ENGINE_MODE"] ?? "size"
        let binary = environment["FAKE_ENGINE_BINARY"] != "0"
        let log = environment["FAKE_ENGINE_LOG"].flatMap { FileHandle(forWritingAtPath: $0) }
        _ = try? log?.seekToEnd()
        let variant = arguments.first ?? ""
        func send(_ object: [String: Any]) {
            var data = try! JSONSerialization.data(withJSONObject: object)
            data.append(0x0A)
            FileHandle.standardOutput.write(data)
        }
        if mode == "ready-error" {
            send(["event": "error", "error": "Missing model file at /models/x\nsecond line"])
            exit(1)
        }
        if mode == "ready-crash" { exit(3) }
        if mode == "slow-ready" { usleep(300_000) }
        send(["event": "ready", "binary": binary])
        let input = FileHandle.standardInput
        var buffer = Data()
        func read(_ count: Int) -> Data? {
            while buffer.count < count {
                let chunk = input.availableData
                if chunk.isEmpty { return nil }
                buffer.append(chunk)
            }
            let data = buffer.prefix(count)
            buffer.removeFirst(count)
            return Data(data)
        }
        func readLine() -> Data? {
            while buffer.firstIndex(of: 0x0A) == nil {
                let chunk = input.availableData
                if chunk.isEmpty { return nil }
                buffer.append(chunk)
            }
            let index = buffer.firstIndex(of: 0x0A)!
            let line = buffer[buffer.startIndex..<index]
            buffer.removeSubrange(buffer.startIndex...index)
            return Data(line)
        }
        func u32(_ data: Data) -> Int { data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) } }
        func floats(_ data: Data) -> [Float] {
            data.withUnsafeBytes { raw in (0..<(data.count / 4)).map { Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) } }
        }
        while let first = read(1) {
            var header: [String: Any] = [:]
            var samples: [Float] = []
            let tag = first[0]
            if tag <= 0x05 {
                let body = read(u32(read(4)!))!
                if (0x03...0x05).contains(tag) {
                    let length = u32(body.prefix(4))
                    header = (try? JSONSerialization.jsonObject(with: body.subdata(in: 4..<(4 + length)))) as? [String: Any] ?? [:]
                    samples = floats(body.subdata(in: (4 + length)..<body.count))
                } else {
                    samples = floats(body)
                }
                header["framing"] = "binary"
            } else {
                var line = first
                line.append(readLine() ?? Data())
                header = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] ?? [:]
                if let pcm = header.removeValue(forKey: "pcm") as? String, let data = Data(base64Encoded: pcm) {
                    samples = floats(data)
                }
                header["framing"] = "json"
            }
            header["samples"] = samples.count
            if let first = samples.first { header["first"] = Double(first) }
            header["variant"] = variant
            header["arguments"] = Array(arguments.dropFirst(2))
            if let log, let data = try? JSONSerialization.data(withJSONObject: header, options: [.sortedKeys]) {
                log.write(data + Data([0x0A]))
            }
            let language = header["language"] as? String ?? ""
            switch mode {
            case "slow":
                usleep(400_000)
                send(["event": "result", "text": "slow"])
            case "error":
                send(["event": "error", "error": "bad"])
            case "garbage":
                FileHandle.standardOutput.write(Data("not json\n".utf8))
            case "count":
                send(["event": "result", "text": "\(samples.count)"])
            case "en-auto":
                send(["event": "result", "text": "part", "language": language == "auto" ? "en" : language])
            case "nl":
                send(["event": "result", "text": "x", "language": "nl"])
            case let text where text.hasPrefix("text:"):
                send(["event": "result", "text": String(text.dropFirst(5)), "language": "de"])
            default:
                send(["event": "result", "text": " \(samples.count) samples ",
                      "language": language == "auto" ? "de" : language])
            }
        }
        exit(0)
    }
}

// MARK: - Fixture

final class EngineFixture {
    let root: URL
    let model: URL
    let log: URL
    let helper: URL

    init() {
        root = scratchDirectory("engine")
        model = root.appendingPathComponent("model", isDirectory: true)
        try? FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        log = root.appendingPathComponent("requests.jsonl")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        helper = root.appendingPathComponent("localvoice-engine")
        let me = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
        try? "#!/bin/sh\nexec '\(me)' --fake-engine \"$@\"\n".write(to: helper, atomically: true, encoding: .utf8)
        chmod(helper.path, 0o700)
        configure()
    }

    func configure(mode: String = "size", binary: Bool = true) {
        setenv("FAKE_ENGINE_MODE", mode, 1)
        setenv("FAKE_ENGINE_BINARY", binary ? "1" : "0", 1)
        setenv("FAKE_ENGINE_LOG", log.path, 1)
    }

    func requests() -> [[String: Any]] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }

    func connection(_ variant: String) -> EngineConnection {
        EngineConnection(helper: helper, variant: variant, modelDirectory: model)
    }
}

func full(_ count: Int, _ value: Float) -> [Float] { [Float](repeating: value, count: count) }

func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

@main
struct EngineClientTests {
    static func main() {
        if CommandLine.arguments.dropFirst().first == "--fake-engine" {
            FakeEngine.run(Array(CommandLine.arguments.dropFirst(2)))
        }
        signal(SIGPIPE, SIG_IGN)
        var vocabulary = ["LocalVoice", "Kubernetes"]
        let words = { vocabulary }

        runSuite("engine client", [
            // Parakeet and Nemotron Unified (test_parakeet_backend.py)
            ("Parakeet: a round trip in binary frames, then close ends the helper", {
                let fixture = EngineFixture()
                let backend = ParakeetBackend(connection: fixture.connection("ultra"))
                try backend.load()
                let pid = backend.connection.processIdentifier!
                try expectEqual(try backend.transcribe(full(800, 0.25), language: "auto"), "800 samples")
                try expectEqual(try backend.transcribe(full(1600, 0.5), language: "de"), "1600 samples")
                try expectEqual(backend.connection.processIdentifier, pid, "one helper for the session")
                let requests = fixture.requests()
                try expectEqual(requests.map { $0["framing"] as? String }, ["binary", "binary"])
                try expectEqual(requests.map { $0["variant"] as? String }, ["ultra", "ultra"])
                try expectEqual(requests[0]["first"] as? Double, 0.25)
                backend.close()
                try expect(!isAlive(pid), "the helper is gone after close")
                do {
                    _ = try backend.transcribe(full(10, 0.1), language: "auto")
                    throw TestFailure(description: "a closed backend answered")
                } catch EngineError.closed {}
                try expect(backend.connection.processIdentifier == nil, "a closed backend does not respawn")
            }),
            ("Parakeet: JSON lines with base64 when the helper reports no binary support", {
                let fixture = EngineFixture()
                fixture.configure(binary: false)
                let backend = ParakeetBackend(connection: fixture.connection("ultra"))
                defer { backend.close() }
                try expectEqual(try backend.transcribe(full(400, 0.1), language: "auto"), "400 samples")
                try expectEqual(fixture.requests()[0]["framing"] as? String, "json")
            }),
            ("the vocabulary replaces words that sound like it, and no others", {
                let terms = ["Kyrok", "Analytichem", "hesse", "Konapharma", "Anna Meyer", "Clara", "C#", "東京"]
                for (heard, written) in [
                    ("Kairock, Analyticum, Kona Pharma.", "Kyrok, Analytichem, Konapharma."),
                    ("Bei Kairog und Kairok: Conafarma!", "Bei Kyrok und Kyrok: Konapharma!"),
                    ("Kona-Pharma ruft Ana Maier an", "Konapharma ruft Anna Meyer an"),
                    ("Hesse und KYROK", "Hesse und KYROK"),
                    ("Die Kirche in Kairo, die Kunden in Hessen und Essen.", "Die Kirche in Kairo, die Kunden in Hessen und Essen."),
                    ("mit analytischem Blick", "mit analytischem Blick"),
                    ("Kona. Pharma", "Kona. Pharma"),
                    ("Kona Farmer. Kona, Pharma, Konafama", "Konapharma. Konapharma, Konapharma"),
                    ("Klara wird klarer, Anna, Meyer", "Clara wird klarer, Anna, Meyer"),
                    ("", ""),
                ] {
                    try expectEqual(SoundAlikes.correct(heard, vocabulary: terms), written)
                }
                try expectEqual(SoundAlikes.correct("Kairock", vocabulary: []), "Kairock")
            }),
            ("Parakeet: the vocabulary goes with every request, edits apply at once", {
                for binary in [true, false] {
                    let fixture = EngineFixture()
                    fixture.configure(binary: binary)
                    var terms = ["LocalVoice", "Überprüfung"]
                    let backend = ParakeetBackend(connection: fixture.connection("ultra"), vocabulary: { terms })
                    defer { backend.close() }
                    try expectEqual(try backend.transcribe(full(1600, 0.25), language: "auto"), "1600 samples")
                    terms = []
                    try expectEqual(try backend.transcribe(full(800, 0.25), language: "auto"), "800 samples")
                    let requests = fixture.requests()
                    try expectEqual(requests[0]["vocabulary"] as? [String], ["LocalVoice", "Überprüfung"])
                    try expectEqual(requests[0]["first"] as? Double, 0.25)
                    try expect(requests[1]["vocabulary"] == nil, "an empty vocabulary is not sent")
                    try expectEqual(requests.map { $0["framing"] as? String }, Array(repeating: binary ? "binary" : "json", count: 2))
                }
            }),
            ("a dead helper is replaced on the next request", {
                let fixture = EngineFixture()
                let backend = ParakeetBackend(connection: fixture.connection("ultra"))
                defer { backend.close() }
                try backend.load()
                let first = backend.connection.processIdentifier!
                kill(first, SIGKILL)
                _ = eventually { !isAlive(first) || !backend.connection.isLoaded }
                try expectEqual(try backend.transcribe(full(10, 0.1), language: "auto"), "10 samples")
                try expect(backend.connection.processIdentifier != first, "a new helper")
            }),
            ("a bad reply drops the helper and the next request recovers", {
                let fixture = EngineFixture()
                fixture.configure(mode: "garbage")
                let backend = ParakeetBackend(connection: fixture.connection("ultra"))
                defer { backend.close() }
                do {
                    _ = try backend.transcribe(full(10, 0.1), language: "auto")
                    throw TestFailure(description: "garbage accepted")
                } catch EngineError.invalidReply {}
                try expect(backend.connection.processIdentifier == nil, "the helper was dropped")
                fixture.configure()
                try expectEqual(try backend.transcribe(full(10, 0.1), language: "auto"), "10 samples")
            }),
            ("long audio is split evenly without a tiny tail", {
                try expectEqual(AudioSplitting.evenly(full(9, 0), maximum: 4).map(\.count), [3, 3, 3])
                try expectEqual(AudioSplitting.evenly([], maximum: 4).count, 0)
                let fixture = EngineFixture()
                fixture.configure(mode: "count")
                let backend = ParakeetBackend(connection: fixture.connection("ultra"))
                defer { backend.close() }
                try expectEqual(try backend.transcribe(full(70 * 16_000, 0.1), language: "auto"), "373334 373334 373332")
                try expectEqual(try backend.transcribe([], language: "auto"), "")
            }),
            ("a helper that fails to load is reaped", {
                let fixture = EngineFixture()
                fixture.configure(mode: "ready-error")
                let backend = ParakeetBackend(connection: fixture.connection("ultra"))
                defer { backend.close() }
                do {
                    try backend.load()
                    throw TestFailure(description: "loaded")
                } catch EngineError.loadFailed {}
                try expect(backend.connection.processIdentifier == nil, "no helper kept")
            }),
            ("a startup error is logged in one bounded line, a crash with its exit status", {
                let logged = Shared<[String]>([])
                DictationLog.shared.sink = { _, message in logged.mutate { $0.append(message) } }
                defer { DictationLog.shared.sink = nil }
                let fixture = EngineFixture()
                fixture.configure(mode: "ready-error")
                let backend = ParakeetBackend(connection: fixture.connection("ultra"))
                defer { backend.close() }
                do { try backend.load(); throw TestFailure(description: "loaded") } catch EngineError.loadFailed {}
                try expectEqual(logged.value, ["The engine helper could not start: Missing model file at /models/x second line"])
                try expectEqual(EngineConnection.diagnostic(String(repeating: "x", count: 1000)).count,
                                EngineConnection.maximumDiagnostic + 1)
                logged.value = []
                fixture.configure(mode: "ready-crash")
                do { try backend.load(); throw TestFailure(description: "loaded") } catch EngineError.loadFailed {}
                try expectEqual(logged.value, ["The engine helper ended while loading (exit status 3)."])
            }),
            ("dropping the helper during a request ends the request, not the process's descriptors", {
                let fixture = EngineFixture()
                fixture.configure(mode: "slow")
                let backend = ParakeetBackend(connection: fixture.connection("ultra"))
                defer { backend.close() }
                // Unload from another thread at every point of a request: before it is
                // written, while the helper works, as the reply arrives.
                for round in 0..<12 {
                    try backend.load()
                    let pid = backend.connection.processIdentifier!
                    let outcome = Shared<String?>(nil)
                    let started = Date()
                    let connection = backend.connection
                    Thread.detachNewThread {
                        do {
                            let frame = EngineConnection.frame(tag: 0x01, try EngineConnection.rawPCM(full(16_000, 0.1)[...]))
                            outcome.value = "answered \(try connection.exchange(frame)["text"] as? String ?? "")"
                        } catch { outcome.value = "\(error)" }
                    }
                    usleep(useconds_t(round * 40_000))
                    backend.unload()
                    try expect(eventually(3) { outcome.value != nil }, "round \(round): the request hangs")
                    try expect(Date().timeIntervalSince(started) < 3, "round \(round): waited for the timeout")
                    try expect(!isAlive(pid), "round \(round): the helper survived")
                    // Either the reply won the race or the request failed; never a crash,
                    // and never a reply read from the next helper.
                    try expect(outcome.value == "answered slow" || outcome.value == "\(EngineError.exited)"
                               || outcome.value == "\(EngineError.closed)", "round \(round): \(outcome.value ?? "")")
                }
                fixture.configure()
                try expectEqual(try backend.transcribe(full(10, 0.1), language: "auto"), "10 samples", "recovers")
            }),
            ("closing during the load leaves no helper behind", {
                let fixture = EngineFixture()
                fixture.configure(mode: "slow-ready")
                for delay in [0, 20_000, 100_000, 250_000] as [useconds_t] {
                    let connection = fixture.connection("ultra")
                    let outcome = Shared<String?>(nil)
                    Thread.detachNewThread {
                        do { try connection.load(); outcome.value = "loaded" } catch { outcome.value = "\(error)" }
                    }
                    usleep(delay)
                    let pid = connection.processIdentifier
                    connection.close()
                    try expect(eventually(3) { outcome.value != nil }, "the load hangs")
                    try expect(connection.processIdentifier == nil, "a helper is still registered")
                    if let pid { try expect(eventually { !isAlive(pid) }, "the helper survived the close") }
                    do { try connection.load(); throw TestFailure(description: "loaded after close") } catch EngineError.closed {}
                }
            }),
            ("the model is verified again before every helper start, and extra arguments reach the helper", {
                let fixture = EngineFixture()
                let valid = Shared(true)
                let checks = Shared(0)
                let connection = EngineConnection(helper: fixture.helper, variant: "whisper", modelDirectory: fixture.model,
                                                  arguments: ["ggml-model.bin", "123"], verify: {
                    checks.mutate { $0 += 1 }
                    if !valid.value { throw TestFailure(description: "changed on disk") }
                })
                let backend = ParakeetBackend(connection: connection)
                defer { backend.close() }
                try expectEqual(try backend.transcribe(full(10, 0.1), language: "auto"), "10 samples")
                try expectEqual(try backend.transcribe(full(10, 0.1), language: "auto"), "10 samples")
                try expectEqual(checks.value, 1, "once per helper, not per request")
                try expectEqual(fixture.requests()[0]["arguments"] as? [String], ["ggml-model.bin", "123"])
                // The file is replaced while the app runs; the helper is unloaded when idle.
                backend.unload()
                valid.value = false
                do {
                    _ = try backend.transcribe(full(10, 0.1), language: "auto")
                    throw TestFailure(description: "a model that no longer verifies was loaded")
                } catch EngineError.modelUnavailable {}
                try expect(connection.processIdentifier == nil, "no helper was started")
                try expectEqual(fixture.requests().count, 2)
            }),
            ("a missing helper or model directory is reported before anything starts", {
                let fixture = EngineFixture()
                let missing = ParakeetBackend(connection: EngineConnection(
                    helper: fixture.root.appendingPathComponent("missing-engine"), variant: "qwen", modelDirectory: fixture.model))
                do { try missing.load(); throw TestFailure(description: "started") } catch EngineError.helperUnavailable {}
                let noModel = ParakeetBackend(connection: EngineConnection(
                    helper: fixture.helper, variant: "whisper", modelDirectory: fixture.root.appendingPathComponent("verified-model")))
                do { try noModel.load(); throw TestFailure(description: "started") } catch EngineError.modelUnavailable {}
                try expect(noModel.connection.processIdentifier == nil, "no helper")
            }),
            ("Nemotron Unified: the language is the helper's argument and a new one starts a new helper", {
                let fixture = EngineFixture()
                let backend = NemotronUnifiedBackend(language: { "de" }) { language in
                    EngineConnection(helper: fixture.helper, variant: "nemotron-unified",
                                     modelDirectory: fixture.model, arguments: [language])
                }
                defer { backend.close() }
                try expect(backend.supportsForcedLanguage && backend.languageBoundToHelper && !backend.supportsStreaming,
                           "takes a language, per helper, and does not stream")
                // The first helper starts in the configured language.
                try backend.load()
                let german = backend.connection?.processIdentifier
                try expect(german != nil, "loaded")
                try expectEqual(try backend.transcribe(full(1600, 0.25), language: "DE"), "1600 samples")
                try expectEqual(backend.connection?.processIdentifier, german, "the same language keeps its helper")
                try expectEqual(try backend.transcribe(full(1600, 0.25), language: "auto"), "1600 samples")
                let automatic = backend.connection?.processIdentifier
                try expect(automatic != nil && automatic != german, "another language starts another helper")
                try expect(eventually { !isAlive(german!) }, "the first helper has ended")
                let requests = fixture.requests()
                try expectEqual(requests.map { $0["variant"] as? String }, ["nemotron-unified", "nemotron-unified"])
                try expectEqual(requests.map { $0["arguments"] as? [String] }, [["de"], ["auto"]])
                try expectEqual(requests.map { $0["framing"] as? String }, ["binary", "binary"])
                // Unloading ends the helper; the next request starts one in the same language.
                backend.unload()
                try expectEqual(try backend.transcribe(full(800, 0.25), language: "auto"), "800 samples")
                try expectEqual(fixture.requests().last?["arguments"] as? [String], ["auto"])
                do {
                    _ = try backend.transcribe(full(800, 0), language: "fr")
                    throw TestFailure(description: "accepted fr")
                } catch EngineError.invalidLanguage {}
            }),
            ("Nemotron Unified is made for its model id; the removed models are unknown", {
                try expectEqual(SpeechBackends.variant(for: "nemotron-unified-0.6b"), "nemotron-unified")
                for old in ["parakeet-v3", "nemotron-streaming"] {
                    try expect(SpeechBackends.variant(for: old) == nil, "\(old) must be unknown")
                }
                let backend = SpeechBackends.make(model: "nemotron-unified-0.6b", directory: URL(fileURLWithPath: "/models/n"),
                                                  helper: URL(fileURLWithPath: "/engine"), vocabulary: { [] })
                try expect(backend is NemotronUnifiedBackend, "Nemotron Unified has its own backend")
                try expect(SpeechBackends.make(model: "parakeet-ultra", directory: URL(fileURLWithPath: "/models/u"),
                                               helper: URL(fileURLWithPath: "/engine"), vocabulary: { [] }) is ParakeetBackend,
                           "Parakeet takes no language")
            }),
            // Qwen3-ASR (test_qwen_backend.py)
            ("Qwen: binary requests carry the language and the vocabulary context", {
                let fixture = EngineFixture()
                vocabulary = ["LocalVoice", "Qwen"]
                let backend = PromptedBackend(connection: fixture.connection("qwen"), kind: .qwen, vocabulary: words)
                defer { backend.close() }
                try expectEqual(try backend.transcribe(full(1600, 0.25), language: "de"), "1600 samples")
                let pid = backend.connection.processIdentifier
                try expectEqual(try backend.transcribe(full(1600, 0.25), language: "AUTO"), "1600 samples")
                vocabulary = []
                try expectEqual(try backend.transcribe(full(1600, 0.25), language: "en"), "1600 samples")
                try expectEqual(backend.connection.processIdentifier, pid, "the helper stays loaded")
                let requests = fixture.requests()
                try expectEqual(requests.map { $0["language"] as? String }, ["de", "auto", "en"])
                try expectEqual(requests.map { $0["context"] as? String }, ["LocalVoice, Qwen", "LocalVoice, Qwen", ""])
                try expectEqual(requests.map { $0["framing"] as? String }, ["binary", "binary", "binary"])
            }),
            ("Qwen: JSON fallback without binary support", {
                let fixture = EngineFixture()
                fixture.configure(binary: false)
                vocabulary = ["LocalVoice", "Qwen"]
                let backend = PromptedBackend(connection: fixture.connection("qwen"), kind: .qwen, vocabulary: words)
                defer { backend.close() }
                try expectEqual(try backend.transcribe(full(800, 0), language: "en"), "800 samples")
                try expectEqual(fixture.requests()[0]["framing"] as? String, "json")
                try expectEqual(fixture.requests()[0]["context"] as? String, "LocalVoice, Qwen")
            }),
            ("other languages are refused and empty audio starts nothing", {
                let fixture = EngineFixture()
                for kind in [PromptedBackend.Kind.qwen, .whisper] {
                    let backend = PromptedBackend(connection: fixture.connection("qwen"), kind: kind, vocabulary: words)
                    defer { backend.close() }
                    for language in ["fr", "nl", "af"] {
                        do {
                            _ = try backend.transcribe(full(800, 0), language: language)
                            throw TestFailure(description: "accepted \(language)")
                        } catch EngineError.invalidLanguage {}
                    }
                    try expectEqual(try backend.transcribe([], language: "de"), "")
                    try expect(backend.connection.processIdentifier == nil, "nothing to decode starts no helper")
                }
                try expect(fixture.requests().isEmpty, "no request")
            }),
            ("Qwen: prompt read-backs are removed", {
                let fixture = EngineFixture()
                vocabulary = ["LocalVoice", "Qwen"]
                fixture.configure(mode: "text:LocalVoice, Qwen.")
                var backend = PromptedBackend(connection: fixture.connection("qwen"), kind: .qwen, vocabulary: words)
                try expectEqual(try backend.transcribe(full(800, 0), language: "de"), "")
                backend.close()
                vocabulary = ["Qwen"]
                fixture.configure(mode: "text:Qwen Qwen Qwen ist da")
                backend = PromptedBackend(connection: fixture.connection("qwen"), kind: .qwen, vocabulary: words)
                defer { backend.close() }
                try expectEqual(try backend.transcribe(full(800, 0), language: "de"), "Qwen ist da")
            }),
            ("long audio is cut at a quiet point into requests that fit", {
                let fixture = EngineFixture()
                let backend = PromptedBackend(connection: fixture.connection("qwen"), kind: .qwen, vocabulary: words)
                defer { backend.close() }
                let rate = 16_000
                var speech = full(50 * rate, 0.5)
                let quiet = 26 * rate
                for index in quiet..<(quiet + rate / 2) { speech[index] = 0 }
                let parts = AudioSplitting.atQuietPoints(speech)
                try expectEqual(try backend.transcribe(speech, language: "de"),
                                parts.map { "\($0.count) samples" }.joined(separator: " "))
                let sizes = fixture.requests().compactMap { $0["samples"] as? Int }
                try expectEqual(sizes.reduce(0, +), speech.count)
                try expect(sizes.allSatisfy { $0 <= EngineConnection.maximumSamples }, "parts fit")
                try expect(quiet <= sizes[0] && sizes[0] <= quiet + rate / 2, "cut in the quiet: \(sizes)")
                // Without a quiet point the parts stay about equal and still fit.
                let even = AudioSplitting.atQuietPoints(full(Int(89.9 * Double(rate)), 1))
                try expectEqual(even.count, 3)
                try expect(even.allSatisfy { $0.count <= EngineConnection.maximumSamples }, "fit")
                try expectEqual(even.map(\.count).reduce(0, +), Int(89.9 * Double(rate)))
            }),
            ("the Qwen context is cut at a word to fit the helper", {
                let many = (0..<3000).map { String(format: "Begriff%05d", $0) }
                let context = TranscriptFilters.qwenContext(many)
                try expect(context.utf8.count <= TranscriptFilters.maximumPromptBytes, "fits")
                try expect(context.hasSuffix(many[context.filter { $0 == "," }.count]), "ends on a whole word")
            }),
            ("a vocabulary that needs JSON escaping still fits the helper's header limit", {
                // The helper's limits (providers/engine: Protocol.swift).
                let maximumHeader = 16 * 1024 + 1024
                // Quotes, backslashes and control characters double or sextuple on the
                // wire; umlauts do not (the header is UTF-8, not ASCII escapes).
                let escaped = (0..<4000).map { #"Sagte "Überprüfung\#($0)"\n"# + "\u{1}\t" }
                let umlauts = (0..<4000).map { String(format: "Überprüfung%04d", $0) }
                for (label, words) in [("escaped", escaped), ("umlauts", umlauts)] {
                    for (kind, key, prompt) in [("Qwen", "context", TranscriptFilters.qwenContext(words)),
                                                ("Whisper", "prompt", TranscriptFilters.whisperPrompt(words))] {
                        let frame = try EngineConnection.headed(["language": "auto", key: prompt], Data())
                        let header = Int(frame.prefix(4).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) })
                        try expect(header <= maximumHeader, "\(kind), \(label): a \(header)-byte header exceeds the helper's limit")
                        try expect(prompt.utf8.count <= TranscriptFilters.maximumPromptBytes, "\(kind), \(label): prompt too long")
                        // Cut at a whole word, and not far below the limit.
                        try expect(header > maximumHeader - 1024 - 200, "\(kind), \(label): only \(header) bytes used")
                        let kept = prompt.components(separatedBy: ", ")
                        try expect(kept.allSatisfy(Set(words).contains), "\(kind), \(label): a word was cut")
                        try expect(kind == "Qwen" ? kept.first == words.first : kept.last == words.last,
                                   "\(kind), \(label): the wrong end was cut")
                    }
                }
                for words in [escaped, umlauts] {
                    let terms = TranscriptFilters.parakeetTerms(words)
                    let frame = try EngineConnection.headed(["vocabulary": terms], Data())
                    try expect(frame.count - 4 <= maximumHeader, "Parakeet: a \(frame.count - 4)-byte header exceeds the helper's limit")
                    try expect(frame.count > maximumHeader - 1024 - 200, "Parakeet: only \(frame.count) bytes used")
                    try expectEqual(terms, Array(words.suffix(terms.count)))
                }
                try expectEqual(TranscriptFilters.wireBytes("Überprüfung"), "Überprüfung".utf8.count, "umlauts are sent as UTF-8")
                try expectEqual(TranscriptFilters.wireBytes(#"a"b\c"#), 7)
                try expectEqual(TranscriptFilters.wireBytes("a/b\u{1}"), 9, "slashes stay, a control character takes six bytes")
                // And such a vocabulary reaches the helper whole, in one request.
                let fixture = EngineFixture()
                let backend = PromptedBackend(connection: fixture.connection("qwen"), kind: .qwen, vocabulary: { escaped })
                defer { backend.close() }
                _ = try backend.transcribe(full(800, 0), language: "de")
                try expectEqual(fixture.requests()[0]["context"] as? String, TranscriptFilters.qwenContext(escaped))
            }),
            ("a crashed helper is restarted and unloading frees it", {
                let fixture = EngineFixture()
                for kind in [PromptedBackend.Kind.qwen, .whisper] {
                    let backend = PromptedBackend(connection: fixture.connection("qwen"), kind: kind, vocabulary: words)
                    defer { backend.close() }
                    _ = try backend.transcribe(full(800, 0), language: "de")
                    let first = backend.connection.processIdentifier!
                    kill(first, SIGKILL)
                    _ = eventually { !backend.connection.isLoaded }
                    try expectEqual(try backend.transcribe(full(800, 0), language: "de"), "800 samples")
                    let second = backend.connection.processIdentifier!
                    try expect(second != first, "restarted")
                    backend.unload()
                    try expect(backend.connection.processIdentifier == nil, "unloaded")
                    try expect(!isAlive(second), "unloading ends the helper and frees its memory")
                }
            }),
            ("an error reply raises", {
                let fixture = EngineFixture()
                fixture.configure(mode: "error")
                let backend = PromptedBackend(connection: fixture.connection("qwen"), kind: .whisper, vocabulary: words)
                defer { backend.close() }
                do {
                    _ = try backend.transcribe(full(800, 0), language: "de")
                    throw TestFailure(description: "no error")
                } catch EngineError.requestFailed {}
            }),
            // Whisper (test_whisper_backend.py)
            ("Whisper: binary requests carry the language and the vocabulary prompt", {
                let fixture = EngineFixture()
                vocabulary = ["LocalVoice", "Kubernetes"]
                let backend = PromptedBackend(connection: fixture.connection("whisper"), kind: .whisper, vocabulary: words)
                defer { backend.close() }
                try expectEqual(try backend.transcribe(full(1600, 0.25), language: "de"), "1600 samples")
                try expectEqual(try backend.transcribe(full(1600, 0.25), language: "AUTO"), "1600 samples")
                vocabulary = []
                try expectEqual(try backend.transcribe(full(1600, 0.25), language: "en"), "1600 samples")
                let requests = fixture.requests()
                try expectEqual(requests.map { $0["prompt"] as? String }, ["LocalVoice, Kubernetes", "LocalVoice, Kubernetes", ""])
                try expectEqual(requests.map { $0["language"] as? String }, ["de", "auto", "en"])
            }),
            ("both whisper.cpp models run as the whisper variant; the Core ML IDs are gone", {
                try expectEqual(SpeechBackends.variant(for: "whisper-turbo"), "whisper")
                try expectEqual(SpeechBackends.variant(for: "whisper-turbo-q5"), "whisper")
                for old in ["whisper-turbo-coreml", "whisper-turbo-coreml-q4", "whisper-turbo-fp16", "whisper-turbo-q4"] {
                    try expect(SpeechBackends.variant(for: old) == nil, "\(old) must be unknown")
                }
                let backend = SpeechBackends.make(model: "whisper-turbo-q5", directory: URL(fileURLWithPath: "/models/q5"),
                                                  helper: URL(fileURLWithPath: "/engine"), vocabulary: { [] })
                try expect((backend as? PromptedBackend)?.kind == .whisper, "Whisper takes a language and a prompt")
            }),
            ("Whisper: a long utterance goes in one request, with its prompt and language", {
                let fixture = EngineFixture()
                vocabulary = ["LocalVoice", "Kubernetes"]
                let backend = PromptedBackend(connection: fixture.connection("whisper"), kind: .whisper, vocabulary: words)
                defer { backend.close() }
                try expectEqual(backend.maximumSamples, 600 * 16_000, "ten minutes per request")
                // Quiet in the middle, where the 30 s split used to cut.
                var speech = full(70 * 16_000, 0.5)
                for index in (34 * 16_000)..<(36 * 16_000) { speech[index] = 0 }
                try expectEqual(try backend.transcribe(speech, language: "auto"), "1120000 samples")
                try expectEqual(try backend.transcribe(speech, language: "en"), "1120000 samples")
                let requests = fixture.requests()
                try expectEqual(requests.map { $0["samples"] as? Int }, [1_120_000, 1_120_000])
                try expectEqual(requests.map { $0["language"] as? String }, ["auto", "en"])
                try expectEqual(requests.map { $0["prompt"] as? String }, ["LocalVoice, Kubernetes", "LocalVoice, Kubernetes"])
                try expectEqual(requests.map { $0["framing"] as? String }, ["binary", "binary"])
                // Qwen and Parakeet keep 30 s per request.
                let qwen = PromptedBackend(connection: fixture.connection("qwen"), kind: .qwen, vocabulary: words)
                try expectEqual(qwen.maximumSamples, 30 * 16_000)
                try expectEqual(AudioSplitting.evenly(speech).count, 3)
            }),
            ("Whisper: JSON fallback carries a long utterance too", {
                let fixture = EngineFixture()
                fixture.configure(binary: false)
                let backend = PromptedBackend(connection: fixture.connection("whisper"), kind: .whisper, vocabulary: words)
                defer { backend.close() }
                try expectEqual(try backend.transcribe(full(45 * 16_000, 0.5), language: "de"), "720000 samples")
                try expectEqual(fixture.requests().map { $0["framing"] as? String }, ["json"])
            }),
            ("a request's PCM is float32 little-endian and bounded; long requests get more time", {
                let pcm = try EngineConnection.rawPCM([1, -0.5][...])
                try expectEqual([UInt8](pcm), [0, 0, 128, 63, 0, 0, 0, 191])
                try expectEqual(try EngineConnection.rawPCM(full(10, 0)[2..<5]).count, 12, "a slice sends only itself")
                do {
                    _ = try EngineConnection.rawPCM(full(30 * 16_000 + 1, 0)[...])
                    throw TestFailure(description: "over 30 s accepted")
                } catch EngineError.requestFailed {}
                do {
                    _ = try EngineConnection.rawPCM(full(5, 0)[...], maximum: 4)
                    throw TestFailure(description: "over the maximum accepted")
                } catch EngineError.requestFailed {}
                try expectEqual(EngineConnection.requestTimeout(samples: 16_000), 45)
                try expectEqual(EngineConnection.requestTimeout(samples: 30 * 16_000), 45)
                try expectEqual(EngineConnection.requestTimeout(samples: 600 * 16_000), 615)
            }),
            ("Whisper beyond one request: cut at a quiet point, the detected language kept", {
                let fixture = EngineFixture()
                fixture.configure(mode: "en-auto")
                // A small request size stands in for the helper's ten minutes.
                let backend = PromptedBackend(connection: fixture.connection("whisper"), kind: .whisper,
                                              maximumSamples: 30 * 16_000, vocabulary: words)
                defer { backend.close() }
                try expectEqual(try backend.transcribe(full(70 * 16_000, 0.5), language: "auto"), "part part part")
                try expectEqual(fixture.requests().map { $0["language"] as? String }, ["auto", "en", "en"])
                try expect(fixture.requests().allSatisfy { ($0["samples"] as? Int ?? .max) <= 30 * 16_000 }, "parts fit")
            }),
            ("Whisper does not pin a language it does not take", {
                let fixture = EngineFixture()
                fixture.configure(mode: "nl")
                let backend = PromptedBackend(connection: fixture.connection("whisper"), kind: .whisper,
                                              maximumSamples: 30 * 16_000, vocabulary: words)
                defer { backend.close() }
                _ = try backend.transcribe(full(40 * 16_000, 0.5), language: "auto")
                try expectEqual(fixture.requests().map { $0["language"] as? String }, ["auto", "auto"])
            }),
            ("an oversized vocabulary keeps the newest words in Whisper's prompt", {
                let many = (0..<3000).map { String(format: "Begriff%05d", $0) }
                let prompt = TranscriptFilters.whisperPrompt(many)
                try expect(prompt.utf8.count <= TranscriptFilters.maximumPromptBytes, "fits")
                try expect(prompt.hasSuffix("Begriff02999"), "newest last")
                try expect(prompt.hasPrefix(many[3000 - prompt.filter { $0 == "," }.count - 1]), "whole words")
                try expectEqual(TranscriptFilters.whisperPrompt(["Ada", "MLX"]), "Ada, MLX")
                try expectEqual(TranscriptFilters.whisperPrompt([]), "")
            }),
            ("Whisper: loops collapse, three repeats stay, prompt echo is removed", {
                let fixture = EngineFixture()
                vocabulary = ["LocalVoice", "Kubernetes"]
                let loop = String(repeating: "Will ", count: 30)
                for (reply, expected) in [("Das ist gut. \(loop)Ende.", "Das ist gut. Will Ende."),
                                          ("Nein, nein, nein.", "Nein, nein, nein."),
                                          ("das ist das ist das ist das ist gut", "das ist gut"),
                                          ("LocalVoice, Kubernetes.", "")] {
                    fixture.configure(mode: "text:" + reply)
                    let backend = PromptedBackend(connection: fixture.connection("whisper"), kind: .whisper, vocabulary: words)
                    defer { backend.close() }
                    try expectEqual(try backend.transcribe(full(800, 0), language: "de"), expected, reply)
                }
                try expectEqual(TranscriptFilters.suppressPromptEcho("LocalVoice", vocabulary: ["LocalVoice"]), "LocalVoice",
                                "a single vocabulary word can be real dictation")
            }),
            ("diagnostics never carry words", {
                let logged = Shared<[String]>([])
                DictationLog.shared.sink = { _, message in logged.mutate { $0.append(message) } }
                defer { DictationLog.shared.sink = nil }
                let fixture = EngineFixture()
                vocabulary = ["vocabulary-private"] + (0..<2000).map { "another-private\($0)" }
                fixture.configure(mode: "text:loop-private loop-private loop-private loop-private")
                let backend = PromptedBackend(connection: fixture.connection("whisper"), kind: .whisper,
                                              maximumSamples: 30 * 16_000, vocabulary: words)
                defer { backend.close() }
                try expectEqual(try backend.transcribe(full(40 * 16_000, 0), language: "auto"),
                                "loop-private", "eight repeats over two parts collapse")
                try expect(!logged.value.joined(separator: "\n").contains("-private"), "a word reached the log")
                try expect((fixture.requests()[0]["prompt"] as? String ?? "").hasSuffix("another-private1999"),
                           "the newest words reach the prompt")
            }),
        ])
    }
}
