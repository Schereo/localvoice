import CryptoKit
import Darwin
import Foundation

// Usage: model-store-tests <existing-temp-directory>
// The model store against a fake Hugging Face (a URLProtocol), never the network.
@main
private struct ModelStoreTests {
    static func main() {
        guard CommandLine.arguments.count == 2 else {
            FileHandle.standardError.write(Data("Usage: model-store-tests <existing-temp-directory>\n".utf8))
            exit(2)
        }
        let scratch = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        var failures = 0
        for (name, test) in tests {
            let root = scratch.appendingPathComponent("model-store-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
                defer { try? FileManager.default.removeItem(at: root) }
                FakeHub.reset()
                try test(Fixture(root: root.resolvingSymlinksInPath()))
                print("ok - \(name)")
            } catch {
                failures += 1
                print("FAIL - \(name): \(error)")
            }
        }
        guard failures == 0 else {
            print("\(failures) of \(tests.count) model store tests failed")
            exit(1)
        }
        print("\(tests.count) model store tests passed")
    }

    static var tests: [(String, (Fixture) throws -> Void)] { [
        ("public catalog sizes, order and availability", testPublicCatalog),
        ("Parakeet manifests pin revisions, components and weights", testParakeetManifests),
        ("Nemotron Unified manifest is the offline int8 set", testNemotronManifest),
        ("Qwen manifest pins the 8-bit MLX files", testQwenManifest),
        ("Whisper manifests pin one ggml model file each", testWhisperManifests),
        ("asset paths cannot escape the model directory", testAssetNames),
        ("capability gates download but not offline resolution", testCapabilityGates),
        ("missing model is offline and read-only", testMissing),
        ("unknown ID fails every model operation", testUnknownID),
        ("download, progress, resolve and remove", testDownloadResolveRemove),
        ("assets from other repos download from there", testOtherRepos),
        ("nested install, repair and remove", testNestedRepair),
        ("nested unexpected files and symlinks are neither verified nor removed", testNestedUnexpected),
        ("An extra Nemotron bundle blocks verification and removal", testNemotronShadow),
        ("nothing unpinned that an engine could load passes verification", testShadowingFiles),
        ("a listing that fails does not verify", testUnlistable),
        ("Finder's .DS_Store neither breaks verification nor survives removal", testFinderFile),
        ("a symlinked Models folder installs, resolves and removes", testSymlinkedRoot),
        ("a file replaced right after publishing is hashed, not trusted", testReplacedAfterPublish),
        ("same-size corruption is detected despite the digest cache", testCorruption),
        ("corrupt owned copy can be repaired", testRepairCorrupt),
        ("download failures clean staging", testDownloadFailures),
        ("cancellation mid-download cleans up, and a restart succeeds", testCancellation),
        ("stale staging from a killed download is swept", testStaleStaging),
        ("downloads and removals respect the model lock", testLock),
        ("two concurrent downloads of one model never race", testConcurrentDownloads),
        ("redirects must stay on HTTPS", testRedirects),
        ("unowned path is neither replaced nor removed", testUnowned),
        ("an unexpected top-level file fails verification and is never removed", testUnexpectedTopLevel),
        ("staging lookalikes and stages with foreign files are left alone", testStagingOwnership),
        ("status reports partial bytes", testPartialBytes),
    ] }
}

// MARK: - Fixture

private struct Failure: Error, CustomStringConvertible {
    let description: String
}

private func expect(_ condition: @autoclosure () throws -> Bool, _ message: String,
                    line: Int = #line) throws {
    guard try condition() else { throw Failure(description: "line \(line): \(message)") }
}

private func expectError(_ fragment: String, line: Int = #line, _ body: () throws -> Void) throws {
    do {
        try body()
    } catch {
        let text = error.localizedDescription
        try expect(text.contains(fragment), "expected an error with \"\(fragment)\", got \"\(text)\"", line: line)
        return
    }
    throw Failure(description: "line \(line): expected an error with \"\(fragment)\"")
}

private func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private let fixtureRevision = "a8379a2e2f9e313c9292cdf1af4055ab56d50d55"

private struct Fixture {
    let root: URL
    var app: URL { root.appendingPathComponent("App Models", isDirectory: true) }
    var engine: URL { root.appendingPathComponent("Engine Helper") }

    init(root: URL) throws {
        self.root = root
        try Data("#!/bin/sh\n".utf8).write(to: engine)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: engine.path)
    }

    func model(_ id: String, _ data: [(String, Data)], minimumMacOS: Int = 15,
               sources: [String: ModelAsset.Source] = [:]) -> (ModelSpec, [String: Data]) {
        let spec = ModelSpec(id: id, name: "Fixture", repo: "mlx-community/Fixture", revision: fixtureRevision,
                             assets: data.map { ModelAsset($0.0, Int64($0.1.count), sha256($0.1), source: sources[$0.0]) },
                             minimumMacOS: minimumMacOS)
        return (spec, Dictionary(uniqueKeysWithValues: data))
    }

    var qwen: (ModelSpec, [String: Data]) {
        model("qwen3-asr-fixture", [("config.json", Data(#"{"model_type":"qwen3_asr"}"#.utf8)), ("model.safetensors", Data("fake weights".utf8))])
    }

    func parakeet(_ id: String = "parakeet-redux") -> (ModelSpec, [String: Data]) {
        model(id, [("Encoder.mlmodelc/model.mil", Data("fake compiled graph".utf8)),
                   ("Encoder.mlmodelc/weights/weight.bin", Data("fake nested weights".utf8)),
                   ("parakeet_vocab.json", Data("{}".utf8))])
    }

    var nemotron: (ModelSpec, [String: Data]) {
        model("nemotron-unified-0.6b", [
            ("coreml/nemotron_unified_encoder_int8.mlmodelc/weights/weight.bin", Data("fake encoder weights".utf8)),
            ("coreml/nemotron_unified_decoder.mlmodelc/weights/weight.bin", Data("fake decoder weights".utf8)),
            ("coreml/metadata.json", Data(#"{"prompt_dictionary":{"de":9}}"#.utf8)),
            ("coreml/vocab.json", Data("{}".utf8)),
        ], minimumMacOS: 14)
    }

    func store(_ models: [ModelSpec], engine: URL?? = nil,
               host: ModelHost = ModelHost(isAppleSilicon: true, macOSMajor: 15)) -> ModelStore {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeHub.self]
        return ModelStore(directory: app, catalog: models, engine: engine ?? self.engine, host: host,
                          configuration: configuration)
    }

    /// Serve `data` for the model's own repo; return the download's progress events.
    @discardableResult
    func install(_ store: ModelStore, _ model: ModelSpec, _ data: [String: Data]) throws -> [(Int64, Int64)] {
        FakeHub.serve(model, data)
        let events = Events()
        let path = try store.download(model.id) { events.append(($0, $1)) }
        try expect(path == store.destination(model), "download returned \(path.path)")
        try expect(FakeHub.requests.count == model.assets.count, "expected one request per asset")
        FakeHub.reset()
        return events.values
    }

    func status(_ store: ModelStore, _ id: String) -> ModelStatus {
        store.status().first { $0.id == id }!
    }

    func stages(_ model: ModelSpec) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: app.path)) ?? [])
            .filter { $0.hasPrefix(".\(model.id).download-") }
    }
}

private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [(Int64, Int64)] = []
    func append(_ event: (Int64, Int64)) { lock.withLock { events.append(event) } }
    var values: [(Int64, Int64)] { lock.withLock { events } }
}

// MARK: - Fake Hugging Face

private enum Response {
    case data(Data)
    case status(Int)
    case failure(URLError.Code)
    case redirect(String)
    // Send a first chunk, then wait until the client cancels.
    case hang(Data)
}

private final class FakeHub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var routes: [String: Response] = [:]
    nonisolated(unsafe) private static var requested: [String] = []
    nonisolated(unsafe) private static var stopped = 0
    nonisolated(unsafe) static var unexpectedNetwork = false

    static func reset() {
        lock.withLock {
            routes = [:]
            requested = []
            stopped = 0
            unexpectedNetwork = false
        }
    }

    static func route(_ url: String, _ response: Response) { lock.withLock { routes[url] = response } }

    static func serve(_ model: ModelSpec, _ data: [String: Data]) {
        for asset in model.assets { route(model.url(for: asset).absoluteString, .data(data[asset.name]!)) }
    }

    static var requests: [String] { lock.withLock { requested } }
    static var stops: Int { lock.withLock { stopped } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!.absoluteString
        let response = Self.lock.withLock { () -> Response? in
            Self.requested.append(url)
            return Self.routes[url]
        }
        guard let response else {
            Self.lock.withLock { Self.unexpectedNetwork = true }
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        func ok(_ code: Int = 200) {
            let http = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: [:])!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        }
        switch response {
        case let .data(data):
            ok()
            // Several chunks, as the network delivers them.
            var offset = 0
            while offset < data.count {
                let end = min(offset + 7, data.count)
                client?.urlProtocol(self, didLoad: data.subdata(in: offset..<end))
                offset = end
            }
            client?.urlProtocolDidFinishLoading(self)
        case let .status(code):
            ok(code)
            client?.urlProtocol(self, didLoad: Data("Not found".utf8))
            client?.urlProtocolDidFinishLoading(self)
        case let .failure(code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case let .redirect(target):
            let redirect = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": target])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: target)!), redirectResponse: redirect)
            client?.urlProtocolDidFinishLoading(self)
        case let .hang(first):
            ok()
            client?.urlProtocol(self, didLoad: first)
        }
    }

    override func stopLoading() { Self.lock.withLock { Self.stopped += 1 } }
}

// MARK: - Catalog

private func testPublicCatalog(_ fixture: Fixture) throws {
    let store = ModelStore(directory: fixture.app, engine: nil,
                           host: ModelHost(isAppleSilicon: true, macOSMajor: 15))
    let rows = store.status()
    let expected: [(String, Int64)] = [
        ("whisper-turbo", 874_188_075), ("whisper-turbo-q5", 574_041_195),
        ("parakeet-ultra", 632_162_964), ("parakeet-redux", 220_304_193),
        ("nemotron-unified-0.6b", 626_478_903), ("nemotron-unified-streaming", 620_878_103),
        ("qwen3-asr-1.7b", 2_467_775_902),
    ]
    try expect(rows.map(\.id) == expected.map(\.0), "catalog order: \(rows.map(\.id))")
    try expect(rows.map(\.bytes) == expected.map(\.1), "catalog sizes: \(rows.map(\.bytes))")
    for row in rows {
        try expect(row.state == .missing && row.path == nil && !row.removable && row.presentBytes == 0,
                   "\(row.id) should be missing")
        // Every model runs in the engine helper; without one, none can.
        try expect(row.availabilityReason?.contains("not configured") == true, "\(row.id) must be unavailable")
    }
    try expect(!FileManager.default.fileExists(atPath: fixture.app.path), "status must not create the store")
    // Compiled without LOCALVOICE_DEV_BUILD, like the release app: the override is ignored.
    try expect(ModelStore.defaultDirectory(environment: ["LOCALVOICE_MODELS_DIR": fixture.root.path]).path
               == FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Application Support/LocalVoice/Models",
               "release builds must ignore LOCALVOICE_MODELS_DIR")
    for model in ModelCatalog.all {
        try expect(Set(model.assets.map(\.name)).count == model.assets.count, "\(model.id) has duplicate paths")
        try expect(model.revision.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil,
                   "\(model.id) revision is not a commit")
        for asset in model.assets {
            try expect(asset.size > 0, "\(asset.name) is empty")
            try expect(asset.sha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
                       "\(asset.name) has no SHA256")
            try expect(model.url(for: asset).scheme == "https", "\(asset.name) is not fetched over HTTPS")
        }
    }
}

private func testParakeetManifests(_ fixture: Fixture) throws {
    let expected: [String: (String, String, Int64, String)] = [
        "parakeet-ultra": ("parakeet-ultra-coreml", "95eaa59a39d4394f047a4dc5cce480388a60d1b6",
                           594211328, "315ba01f33cadbf601d43ac7f5c86208b7aa75fdaa34705c9869d5abe3521c9b"),
        "parakeet-redux": ("parakeet-redux-coreml", "8c5ef97a29cd120dc76b354b3f22b7fec3b486f9",
                           182389312, "adbb5550dc6488717d3a1407b53122fbdb1af5e99c330ee20f8d8cfd9ec49252"),
    ]
    for (id, (repo, revision, size, digest)) in expected {
        let model = ModelCatalog.all.first { $0.id == id }!
        try expect(model.repo == "FluidInference/\(repo)" && model.revision == revision, "\(id) repo/revision")
        var paths: Set<String> = ["parakeet_vocab.json"]
        for bundle in ["Encoder", "Preprocessor", "Decoder", "JointDecisionv3"] {
            for leaf in ["analytics/coremldata.bin", "coremldata.bin", "model.mil", "weights/weight.bin"] {
                paths.insert("\(bundle).mlmodelc/\(leaf)")
            }
            if bundle == "Preprocessor" { paths.insert("\(bundle).mlmodelc/metadata.json") }
        }
        try expect(Set(model.assets.map(\.name)) == paths, "\(id) paths")
        let weight = model.assets.first { $0.name == "Encoder.mlmodelc/weights/weight.bin" }!
        try expect(weight.size == size && weight.sha256 == digest, "\(id) encoder weights")
        try expect(model.minimumMacOS == (id == "parakeet-redux" ? 15 : 14), "\(id) minimum macOS")
    }
}

private func testNemotronManifest(_ fixture: Fixture) throws {
    let model = ModelCatalog.all.first { $0.id == "nemotron-unified-0.6b" }!
    try expect(model.repo == "FluidInference/nemotron-labs-unified-asr-0.6b-coreml", "repo")
    try expect(model.revision == "bd13ddde81d3134719c520845346b3252daf3175", "revision")
    try expect(model.minimumMacOS == 14, "minimum macOS")
    var sizes: [String: Int64] = ["metadata.json": 4139, "vocab.json": 67489]
    for (bundle, coremldata, metadata, graph, weights) in [
        ("nemotron_unified_encoder_int8", Int64(538), Int64(3359), Int64(1089283), Int64(599537984)),
        ("nemotron_unified_decoder", 564, 3445, 13106, 18360832),
        ("nemotron_unified_joint_decision_single_step", 560, 3262, 9613, 7384000),
    ] {
        for (leaf, size) in [("analytics/coremldata.bin", Int64(243)), ("coremldata.bin", coremldata),
                             ("metadata.json", metadata), ("model.mil", graph), ("weights/weight.bin", weights)] {
            sizes["\(bundle).mlmodelc/\(leaf)"] = size
        }
    }
    let actual = Dictionary(uniqueKeysWithValues: model.assets.map { ($0.name, $0.size) })
    try expect(actual == Dictionary(uniqueKeysWithValues: sizes.map { ("coreml/\($0.key)", $0.value) }),
               "offline int8 set sizes")
    let encoder = model.assets.first { $0.name == "coreml/nemotron_unified_encoder_int8.mlmodelc/weights/weight.bin" }!
    try expect(encoder.sha256 == "1b26ffb24eec5f5c72e29bb1eb2474151a3f47d33e4a4784937f1288bca29525", "encoder digest")
}

private func testQwenManifest(_ fixture: Fixture) throws {
    let model = ModelCatalog.all.first { $0.id == "qwen3-asr-1.7b" }!
    try expect(model.repo == "mlx-community/Qwen3-ASR-1.7B-8bit", "repo")
    try expect(model.revision == "a8379a2e2f9e313c9292cdf1af4055ab56d50d55", "revision")
    try expect(model.minimumMacOS == 15, "Qwen needs macOS 15")
    try expect(Dictionary(uniqueKeysWithValues: model.assets.map { ($0.name, $0.size) }) ==
               ["config.json": 7188, "model.safetensors": 2463307541, "vocab.json": 2776833,
                "merges.txt": 1671853, "tokenizer_config.json": 12487], "files")
    try expect(model.assets.first { $0.name == "model.safetensors" }!.sha256
               == "bf304b009cc7eca79283056f787b44c952d24ac22cec787b39732bba3c23c13c", "weights digest")
}

private func testWhisperManifests(_ fixture: Fixture) throws {
    for (id, file, size, digest) in [
        ("whisper-turbo", "ggml-large-v3-turbo-q8_0.bin", Int64(874188075),
         "317eb69c11673c9de1e1f0d459b253999804ec71ac4c23c17ecf5fbe24e259a1"),
        ("whisper-turbo-q5", "ggml-large-v3-turbo-q5_0.bin", 574041195,
         "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2"),
    ] {
        let model = ModelCatalog.all.first { $0.id == id }!
        try expect(model.repo == "ggerganov/whisper.cpp" && model.minimumMacOS == 15 &&
                   model.revision == "5359861c739e955e79d9a303bcbc70fb988958b1", "\(id) pin")
        try expect(model.assets == [ModelAsset(file, size, digest)], "\(id) assets")
        try expect(model.url(for: model.assets[0]).absoluteString ==
                   "https://huggingface.co/ggerganov/whisper.cpp/resolve/\(model.revision)/\(file)", "\(id) download URL")
    }
}

private func testAssetNames(_ fixture: Fixture) throws {
    for name in ["", "../escape", "/absolute", "bundle/../escape", "bundle//file", ".localvoice-model", "a/./b"] {
        try expect(!ModelAsset.isValidName(name), "\(name) must be rejected")
    }
    for name in ["config.json", "Encoder.mlmodelc/weights/weight.bin", "multilingual/2240ms/tokenizer.json"] {
        try expect(ModelAsset.isValidName(name), "\(name) must be accepted")
    }
}

// MARK: - Availability, resolve

private func testCapabilityGates(_ fixture: Fixture) throws {
    let (model, data) = fixture.parakeet()
    let available = fixture.store([model])
    try expect(fixture.status(available, model.id).availabilityReason == nil, "should be available")
    try expect(try available.engineHelper(for: model.id) == fixture.engine, "engine helper")
    let cases: [(String, ModelHost, URL?)] = [
        ("Apple Silicon", ModelHost(isAppleSilicon: false, macOSMajor: 15), fixture.engine),
        ("macOS 15", ModelHost(isAppleSilicon: true, macOSMajor: 14), fixture.engine),
        ("not configured", ModelHost(isAppleSilicon: true, macOSMajor: 15), nil),
        ("not executable", ModelHost(isAppleSilicon: true, macOSMajor: 15), fixture.root),
    ]
    for (reason, host, engine) in cases {
        let store = fixture.store([model], engine: .some(engine), host: host)
        try expect(fixture.status(store, model.id).availabilityReason?.contains(reason) == true, reason)
        try expectError(reason) { _ = try store.download(model.id) }
        try expect(!FileManager.default.fileExists(atPath: fixture.app.path), "\(reason): store created")
    }
    try expect(FakeHub.requests.isEmpty, "a refused download must not touch the network")
    // An installed model resolves offline even where it cannot run.
    try fixture.install(available, model, data)
    let unavailable = fixture.store([model], engine: .some(nil))
    try expect(try unavailable.resolve(model.id) == unavailable.destination(model), "resolve without engine")
    let row = fixture.status(unavailable, model.id)
    try expect(row.state == .installed && row.availabilityReason != nil, "installed but unavailable")
    // Parakeet Ultra and Nemotron Unified need macOS 14, the others 15.
    let sonoma = ModelStore(directory: fixture.app, engine: fixture.engine,
                            host: ModelHost(isAppleSilicon: true, macOSMajor: 14))
    try expect(sonoma.availabilityReason("parakeet-ultra") == nil &&
               sonoma.availabilityReason("nemotron-unified-0.6b") == nil, "macOS 14 models")
    try expect(sonoma.availabilityReason("parakeet-redux")?.contains("macOS 15") == true &&
               sonoma.availabilityReason("whisper-turbo")?.contains("macOS 15") == true, "macOS 15 models")
}

private func testMissing(_ fixture: Fixture) throws {
    let (model, _) = fixture.qwen
    let store = fixture.store([model])
    try expect(fixture.status(store, model.id).state == .missing, "missing")
    try expectError("Model is not installed: \(model.id)") { _ = try store.resolve(model.id) }
    try expect(try store.remove(model.id) == false, "removing a missing model is a no-op")
    try expect(!FileManager.default.fileExists(atPath: fixture.app.path), "read-only")
    try expect(FakeHub.requests.isEmpty, "offline")
}

private func testUnknownID(_ fixture: Fixture) throws {
    let store = fixture.store([fixture.qwen.0])
    try expectError("Unknown model ID") { _ = try store.download("../arbitrary") }
    try expectError("Unknown model ID") { _ = try store.resolve("../arbitrary") }
    try expectError("Unknown model ID") { _ = try store.remove("../arbitrary") }
    try expectError("Unknown model ID") { _ = try store.engineHelper(for: "../arbitrary") }
    try expect(!FileManager.default.fileExists(atPath: fixture.app.path), "no store directory")
    try expect(FakeHub.requests.isEmpty, "offline")
}

// MARK: - Download

private func testDownloadResolveRemove(_ fixture: Fixture) throws {
    let (model, data) = fixture.qwen
    let store = fixture.store([model])
    let progress = try fixture.install(store, model, data)
    try expect(progress.first?.0 == 0 && progress.last?.0 == model.size, "progress \(progress)")
    try expect(progress.map(\.0) == progress.map(\.0).sorted(), "progress must not go backwards")
    try expect(progress.allSatisfy { $0.1 == model.size }, "total")
    let destination = store.destination(model)
    try expect(try store.resolve(model.id) == destination, "resolve")
    for (name, bytes) in data {
        try expect(try Data(contentsOf: destination.appendingPathComponent(name)) == bytes, "\(name) content")
    }
    try expect(try String(contentsOf: destination.appendingPathComponent(".localvoice-model"), encoding: .utf8)
               == "\(model.id)\n", "ownership marker")
    let row = fixture.status(store, model.id)
    try expect(row.state == .installed && row.path == destination && row.removable && row.source == model.repo &&
               row.presentBytes == model.size, "installed row")
    try expect(fixture.stages(model).isEmpty, "no staging left")
    // Installed: no network.
    try expect(try store.download(model.id) == destination && FakeHub.requests.isEmpty, "no second download")
    // A fresh store (a new app launch) verifies by hashing again.
    try expect(try fixture.store([model]).resolve(model.id) == destination, "fresh resolve")
    try expect(try store.remove(model.id), "removed")
    try expect(!FileManager.default.fileExists(atPath: destination.path), "directory gone")
    try expect(try store.remove(model.id) == false, "second remove is a no-op")
    try expect(fixture.status(store, model.id).state == .missing, "missing after remove")
}

private func testOtherRepos(_ fixture: Fixture) throws {
    let sources: [String: ModelAsset.Source] = [
        "Encoder.mlmodelc/weights/weight.bin": .init(repo: "org/models", revision: String(repeating: "a", count: 40),
                                                     path: "variant/Encoder.mlmodelc/weights/weight.bin"),
        "tokenizer.json": .init(repo: "org/tokenizer", revision: String(repeating: "b", count: 40), path: "tokenizer.json"),
    ]
    let (model, data) = fixture.model("whisper-fixture", [("Encoder.mlmodelc/weights/weight.bin", Data("fake encoder".utf8)),
                                                          ("tokenizer.json", Data("{}".utf8))], sources: sources)
    let store = fixture.store([model])
    try fixture.install(store, model, data)
    let urls = Set(model.assets.map { model.url(for: $0).absoluteString })
    try expect(urls == ["https://huggingface.co/org/models/resolve/\(String(repeating: "a", count: 40))/variant/Encoder.mlmodelc/weights/weight.bin",
                        "https://huggingface.co/org/tokenizer/resolve/\(String(repeating: "b", count: 40))/tokenizer.json"],
               "source URLs \(urls)")
    try expect(try store.resolve(model.id) == store.destination(model), "resolve")
    try expect(try store.remove(model.id), "remove")
}

private func testNestedRepair(_ fixture: Fixture) throws {
    let (model, data) = fixture.parakeet()
    let store = fixture.store([model])
    let progress = try fixture.install(store, model, data)
    try expect(progress.last?.0 == model.size, "progress")
    let destination = store.destination(model)
    try FileManager.default.removeItem(at: destination.appendingPathComponent("Encoder.mlmodelc/weights/weight.bin"))
    var row = fixture.status(store, model.id)
    try expect(row.state == .partial && row.removable, "partial and removable: \(row)")
    try fixture.install(store, model, data)
    try expect(try store.resolve(model.id) == destination, "repaired")
    try expect(fixture.stages(model).isEmpty, "no staging")
    // Removing needs no engine.
    try expect(try fixture.store([model], engine: .some(nil)).remove(model.id), "removed")
    try expect(!FileManager.default.fileExists(atPath: destination.path), "gone")
    row = fixture.status(store, model.id)
    try expect(row.state == .missing, "missing")
}

private func testNestedUnexpected(_ fixture: Fixture) throws {
    let (model, data) = fixture.parakeet()
    let store = fixture.store([model])
    try fixture.install(store, model, data)
    let destination = store.destination(model)
    let weights = destination.appendingPathComponent("Encoder.mlmodelc/weights", isDirectory: true)
    let leaf = weights.appendingPathComponent("weight.bin")
    let extra = weights.appendingPathComponent("unexpected")
    try Data("keep me".utf8).write(to: extra)
    var row = fixture.status(store, model.id)
    try expect(row.state == .partial && !row.removable, "extra nested file")
    try expectError("unexpected files") { _ = try store.remove(model.id) }
    try expect(try Data(contentsOf: extra) == Data("keep me".utf8), "extra file kept")
    try FileManager.default.removeItem(at: extra)

    let external = fixture.root.appendingPathComponent("external", isDirectory: true)
    try FileManager.default.moveItem(at: weights, to: external)
    try FileManager.default.createSymbolicLink(at: weights, withDestinationURL: external)
    row = fixture.status(store, model.id)
    try expect(row.state == .partial && !row.removable, "symlinked directory")
    try expectError("unexpected files") { _ = try store.remove(model.id) }
    try expect(FileManager.default.fileExists(atPath: leaf.path), "linked file kept")

    try FileManager.default.removeItem(at: weights)
    try FileManager.default.createDirectory(at: weights, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(at: leaf, withDestinationURL: external.appendingPathComponent("weight.bin"))
    row = fixture.status(store, model.id)
    try expect(row.state == .partial && !row.removable, "symlinked file")
    try expectError("unexpected files") { _ = try store.remove(model.id) }
    try expect((try? FileManager.default.destinationOfSymbolicLink(atPath: leaf.path)) != nil, "link kept")
    try expect(try Data(contentsOf: external.appendingPathComponent("weight.bin")) ==
               data["Encoder.mlmodelc/weights/weight.bin"], "link target untouched")
}

private func testNemotronShadow(_ fixture: Fixture) throws {
    let (model, data) = fixture.nemotron
    let sequoialess = fixture.store([model], host: ModelHost(isAppleSilicon: true, macOSMajor: 13))
    try expect(fixture.status(sequoialess, model.id).availabilityReason?.contains("macOS 14") == true, "macOS 13")
    try expectError("macOS 14") { _ = try sequoialess.download(model.id) }
    let store = fixture.store([model], host: ModelHost(isAppleSilicon: true, macOSMajor: 14))
    try fixture.install(store, model, data)
    let destination = store.destination(model)
    for (name, bytes) in data {
        try expect(try Data(contentsOf: destination.appendingPathComponent(name)) == bytes, name)
    }
    // The repository's fp16 encoder is not part of the verified set.
    let shadow = destination.appendingPathComponent("coreml/nemotron_unified_encoder.mlmodelc", isDirectory: true)
    try FileManager.default.createDirectory(at: shadow, withIntermediateDirectories: false)
    let row = fixture.status(store, model.id)
    try expect(row.state == .partial && !row.removable, "extra bundle")
    try expectError("unexpected files") { _ = try store.remove(model.id) }
    try expect(FileManager.default.fileExists(atPath: shadow.path), "shadow kept")
    try FileManager.default.removeItem(at: shadow)
    try expect(try store.remove(model.id), "removed")
}

private func testShadowingFiles(_ fixture: Fixture) throws {
    let (qwen, qwenData) = fixture.model("qwen3-asr-1.7b", [
        ("config.json", Data(#"{"model_type":"qwen3_asr"}"#.utf8)), ("model.safetensors", Data("fake weights".utf8)),
        ("vocab.json", Data("{}".utf8)), ("merges.txt", Data("#version".utf8)), ("tokenizer_config.json", Data("{}".utf8)),
    ])
    let (parakeet, parakeetData) = fixture.parakeet()
    let (whisper, whisperData) = fixture.model("whisper-turbo-q5", [("ggml-large-v3-turbo-q5_0.bin", Data("fake ggml".utf8))])
    let store = fixture.store([qwen, parakeet, whisper])
    try fixture.install(store, qwen, qwenData)
    try fixture.install(store, parakeet, parakeetData)
    try fixture.install(store, whisper, whisperData)
    /// Puts `name` into the verified model directory and expects it to stop verifying.
    func refuses(_ model: ModelSpec, _ name: String, _ make: (URL) throws -> Void) throws {
        let extra = store.destination(model).appendingPathComponent(name)
        try make(extra)
        try expect(fixture.status(store, model.id).state == .partial, "\(name) passed verification")
        try expectError("not installed") { _ = try store.resolve(model.id) }
        try FileManager.default.removeItem(at: extra)
        try expect(try store.resolve(model.id) == store.destination(model), "verified again without \(name)")
    }
    func file(_ url: URL) throws { try Data("unverified".utf8).write(to: url) }
    func folder(_ url: URL) throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
    // speech-swift loads every *.safetensors file, and reads an index if there is one: a
    // stale index naming a missing shard makes the offline load fail.
    try refuses(qwen, "model-00002-of-00002.safetensors", file)
    try refuses(qwen, "model.safetensors.index.json", file)
    try refuses(qwen, "chat_template.jinja", file)
    // FluidAudio probes for an optional CTC head, even a dangling link, and on a
    // case-insensitive volume under any spelling.
    try refuses(parakeet, "CtcHead.mlmodelc") { url in
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: fixture.root.appendingPathComponent("missing").path)
    }
    try refuses(parakeet, "ctchead.MLMODELC", folder)
    // A second model file, a tokenizer folder or a stray config beside Whisper's one file.
    try refuses(whisper, "ggml-large-v3-turbo.bin", file)
    try refuses(whisper, "config.json", file)
    try refuses(whisper, "openai", folder)
    // The pinned file under another spelling is not the pinned file.
    let pinned = store.destination(whisper).appendingPathComponent("ggml-large-v3-turbo-q5_0.bin")
    let respelled = store.destination(whisper).appendingPathComponent("GGML-large-v3-turbo-q5_0.bin")
    try FileManager.default.moveItem(at: pinned, to: respelled)
    try expect(fixture.status(store, whisper.id).state == .partial, "another spelling of the pinned name verified")
    try FileManager.default.moveItem(at: respelled, to: pinned)
    try expect(fixture.status(store, whisper.id).state == .installed, "installed again")
}

private func testUnlistable(_ fixture: Fixture) throws {
    let (model, data) = fixture.parakeet()
    let store = fixture.store([model])
    try fixture.install(store, model, data)
    // Readable files in a directory that cannot be listed: nothing says what else is there.
    let nested = store.destination(model).appendingPathComponent("Encoder.mlmodelc/weights", isDirectory: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: nested.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: nested.path) }
    try expect(fixture.status(store, model.id).state == .partial, "an unlistable directory verified")
    try expectError("not installed") { _ = try store.resolve(model.id) }
}

private func testFinderFile(_ fixture: Fixture) throws {
    let (model, data) = fixture.parakeet()
    let store = fixture.store([model])
    try fixture.install(store, model, data)
    let destination = store.destination(model)
    for folder in ["", "Encoder.mlmodelc", "Encoder.mlmodelc/weights"] {
        try Data("Bud1".utf8).write(to: destination.appendingPathComponent(folder).appendingPathComponent(".DS_Store"))
    }
    let row = fixture.status(store, model.id)
    try expect(row.state == .installed && row.removable, "a folder opened in Finder still verifies")
    try expect(try store.remove(model.id), "removed")
    try expect(!FileManager.default.fileExists(atPath: destination.path), "the directory is gone")
    // Not as a directory or a link, though.
    try fixture.install(store, model, data)
    try FileManager.default.createDirectory(at: destination.appendingPathComponent(".DS_Store"), withIntermediateDirectories: false)
    try expectError("unexpected files") { _ = try store.remove(model.id) }
}

private func testSymlinkedRoot(_ fixture: Fixture) throws {
    let (model, data) = fixture.qwen
    // The Models folder is a link to another place (a larger drive).
    let real = fixture.root.appendingPathComponent("Elsewhere/Models", isDirectory: true)
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
    let link = fixture.root.appendingPathComponent("Linked Models", isDirectory: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FakeHub.self]
    let store = ModelStore(directory: link, catalog: [model], engine: fixture.engine,
                           host: ModelHost(isAppleSilicon: true, macOSMajor: 15), configuration: configuration)
    let physical = ModelStore.physical(real)
    try expect(store.directory.path == physical.path && !store.directory.path.contains("Linked"),
               "the store works on the folder the link names: \(store.directory.path)")
    FakeHub.serve(model, data)
    let path = try store.download(model.id)
    try expect(path.path == physical.appendingPathComponent(model.id).path, "installed at \(path.path)")
    try expect(try store.resolve(model.id) == path, "resolved")
    let row = store.status().first { $0.id == model.id }!
    try expect(row.state == .installed && row.removable, "installed and removable")
    try expect(try store.remove(model.id), "remove reported nothing to remove")
    try expect(!FileManager.default.fileExists(atPath: path.path), "the model is still there")
    try expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil, "the link itself stays")
    // A folder that does not exist yet is taken as given.
    let fresh = fixture.root.appendingPathComponent("Fresh/../Fresh Models", isDirectory: true)
    try expect(ModelStore.physical(fresh).path == ModelStore.physical(fixture.root).appendingPathComponent("Fresh Models").path,
               "a missing folder is resolved as far as it exists")
    // …and names the same path once it exists.
    let before = ModelStore.physical(link.appendingPathComponent("later"))
    try FileManager.default.createDirectory(at: real.appendingPathComponent("later"), withIntermediateDirectories: false)
    try expect(ModelStore.physical(link.appendingPathComponent("later")).path == before.path, "the path changed on creation")
}

private func testReplacedAfterPublish(_ fixture: Fixture) throws {
    let (model, data) = fixture.qwen
    let store = fixture.store([model])
    // A sync or restore tool swaps a file in the moment the directory is published,
    // before the store has looked at it again: same name, same size, other bytes.
    store.onPublished = { destination in
        let weights = destination.appendingPathComponent("model.safetensors")
        let other = Data(repeating: UInt8(ascii: "X"), count: data["model.safetensors"]!.count)
        try? FileManager.default.removeItem(at: weights)
        try? other.write(to: weights)
    }
    FakeHub.serve(model, data)
    _ = try store.download(model.id)
    try expect(fixture.status(store, model.id).state == .partial, "the streamed digest was credited to other bytes")
    try expectError("not installed") { _ = try store.resolve(model.id) }
    // Untouched files keep the digest they streamed with: no second hash is needed.
    store.onPublished = nil
    FakeHub.reset()
    try fixture.install(store, model, data)
    try expect(fixture.status(store, model.id).state == .installed, "repaired")
}

private func testCorruption(_ fixture: Fixture) throws {
    let (model, data) = fixture.qwen
    let store = fixture.store([model])
    try fixture.install(store, model, data)
    try expect(fixture.status(store, model.id).state == .installed, "installed")
    let weights = store.destination(model).appendingPathComponent("model.safetensors")
    let before = try FileManager.default.attributesOfItem(atPath: weights.path)[.modificationDate] as! Date
    try Data(repeating: UInt8(ascii: "X"), count: data["model.safetensors"]!.count).write(to: weights)
    try FileManager.default.setAttributes([.modificationDate: before], ofItemAtPath: weights.path)
    try expect(fixture.status(store, model.id).state == .partial, "same size, same mtime, other bytes")
    try expectError("not installed") { _ = try store.resolve(model.id) }
}

private func testRepairCorrupt(_ fixture: Fixture) throws {
    let (model, data) = fixture.qwen
    let store = fixture.store([model])
    try fixture.install(store, model, data)
    try Data("bad".utf8).write(to: store.destination(model).appendingPathComponent("model.safetensors"))
    try expect(fixture.status(store, model.id).state == .partial, "corrupt")
    // Unlike the initial install, repair replaces an existing (broken) owned directory.
    try fixture.install(store, model, data)
    try expect(try store.resolve(model.id) == store.destination(model), "repaired")
    try expect(fixture.stages(model).isEmpty, "no staging")
}

private func testDownloadFailures(_ fixture: Fixture) throws {
    let (model, data) = fixture.qwen
    let store = fixture.store([model])
    let weights = data["model.safetensors"]!
    let failures: [(Response, String)] = [
        (.data(Data("short".utf8)), "Incorrect file size"),
        (.data(weights + Data("extra".utf8)), "File exceeds expected size"),
        (.data(Data(repeating: UInt8(ascii: "x"), count: weights.count)), "SHA256 mismatch"),
        (.failure(.timedOut), "timed out"),
        (.failure(.notConnectedToInternet), "offline"),
        (.failure(.cannotFindHost), "cannot be reached"),
        (.status(404), "HTTP 404"),
    ]
    for (response, message) in failures {
        FakeHub.reset()
        FakeHub.serve(model, data)
        FakeHub.route(model.url(for: model.assets[1]).absoluteString, response)
        try expectError(message) { _ = try store.download(model.id) }
        try expect(fixture.stages(model).isEmpty, "\(message): staging left")
        try expect(!FileManager.default.fileExists(atPath: store.destination(model).path), "\(message): published")
        try expect(fixture.status(store, model.id).state == .missing, "\(message): not missing")
    }
}

private func testCancellation(_ fixture: Fixture) throws {
    let (model, data) = fixture.qwen
    let store = fixture.store([model])
    FakeHub.serve(model, data)
    FakeHub.route(model.url(for: model.assets[1]).absoluteString, .hang(Data("fake".utf8)))
    let cancellation = ModelStoreCancellation()
    let result = ResultBox()
    let thread = Thread {
        do {
            _ = try store.download(model.id, cancellation: cancellation)
            result.set(nil)
        } catch {
            result.set(error)
        }
    }
    thread.start()
    let deadline = Date().addingTimeInterval(5)
    let weights = model.url(for: model.assets[1]).absoluteString
    while !FakeHub.requests.contains(weights) {
        try expect(Date() < deadline, "the download never reached the second file")
        usleep(10_000)
    }
    try expect(fixture.stages(model).count == 1, "one staging directory while downloading")
    cancellation.cancel()
    try expect(result.wait(5), "the download did not stop after cancellation")
    try expect(result.error as? ModelStoreError == .cancelled, "expected Cancelled, got \(String(describing: result.error))")
    try expect(fixture.stages(model).isEmpty, "staging left after cancellation")
    try expect(!FileManager.default.fileExists(atPath: store.destination(model).path), "published after cancellation")
    try expect(FakeHub.stops >= 1, "the request was not stopped")
    // The lock is free again and a restart downloads everything from the start.
    FakeHub.reset()
    try fixture.install(store, model, data)
    try expect(try store.resolve(model.id) == store.destination(model), "restart succeeded")
    // Cancelled before it started: nothing is fetched.
    FakeHub.reset()
    try store.remove(model.id)
    let early = ModelStoreCancellation()
    early.cancel()
    try expectError("Cancelled") { _ = try store.download(model.id, cancellation: early) }
    try expect(FakeHub.requests.isEmpty && fixture.stages(model).isEmpty, "an early cancel fetches nothing")
}

private final class ResultBox: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var value: Error?
    func set(_ error: Error?) {
        lock.withLock { value = error }
        done.signal()
    }
    func wait(_ seconds: Double) -> Bool { done.wait(timeout: .now() + seconds) == .success }
    var error: Error? { lock.withLock { value } }
}

/// A staging directory as a killed download leaves it: a generated name, the staging
/// marker and whatever had arrived.
private func makeStage(_ fixture: Fixture, _ model: ModelSpec, marker: String? = ModelStore.stageFile) throws -> URL {
    let stage = fixture.app.appendingPathComponent(".\(model.id).download-\(UUID().uuidString.lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
    if let marker { try Data("\(model.id)\n".utf8).write(to: stage.appendingPathComponent(marker)) }
    try Data("partial".utf8).write(to: stage.appendingPathComponent("model.safetensors"))
    return stage
}

private func testStaleStaging(_ fixture: Fixture) throws {
    let (model, data) = fixture.qwen
    let store = fixture.store([model])
    let stale = try makeStage(fixture, model)
    // Killed between the last marker and the rename: the ownership marker is all it has.
    let almost = try makeStage(fixture, model, marker: ModelStore.ownerFile)
    try fixture.install(store, model, data)
    try expect(!FileManager.default.fileExists(atPath: stale.path), "stale staging swept on download")
    try expect(!FileManager.default.fileExists(atPath: almost.path), "a finished stage that was never published is swept")
    let again = try makeStage(fixture, model)
    try expect(try store.remove(model.id), "removed")
    try expect(!FileManager.default.fileExists(atPath: again.path), "stale staging swept on remove")
    try expect(fixture.stages(model).isEmpty, "no staging left")
}

private func testStagingOwnership(_ fixture: Fixture) throws {
    let (model, data) = fixture.parakeet("parakeet-ultra")
    let store = fixture.store([model])
    try FileManager.default.createDirectory(at: fixture.app, withIntermediateDirectories: true)
    var kept: [(URL, String)] = []
    func keep(_ name: String, _ why: String, marker: Bool = false, fill: (URL) throws -> Void = { _ in }) throws {
        let url = fixture.app.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        if marker { try Data("\(model.id)\n".utf8).write(to: url.appendingPathComponent(ModelStore.stageFile)) }
        try Data("years of work".utf8).write(to: url.appendingPathComponent("parakeet_vocab.json"))
        try fill(url)
        kept.append((url, why))
    }
    let uuid = UUID().uuidString.lowercased()
    // Somebody's folder that happens to start like a staging directory.
    try keep(".\(model.id).download-backup", "a backup under the staging prefix")
    try keep(".\(model.id).download-\(uuid)-old", "a renamed stage", marker: true)
    try keep(".\(model.id).download-\(uuid.uppercased())", "another spelling of a staging name", marker: true)
    // A staging name, but nothing says it is this store's.
    try keep(".\(model.id).download-\(UUID().uuidString.lowercased())", "an unmarked directory")
    try keep(".\(model.id).download-\(UUID().uuidString.lowercased())", "a stage marked for another model") { url in
        try Data("some-other-model\n".utf8).write(to: url.appendingPathComponent(ModelStore.stageFile))
    }
    // This store's stage, with something in it the manifest does not list.
    try keep(".\(model.id).download-\(UUID().uuidString.lowercased())", "a stage with a foreign file", marker: true) { url in
        try Data("keep me".utf8).write(to: url.appendingPathComponent("notes.txt"))
    }
    try keep(".\(model.id).download-\(UUID().uuidString.lowercased())", "a stage with a link in it", marker: true) { url in
        try FileManager.default.createSymbolicLink(at: url.appendingPathComponent("Encoder.mlmodelc"),
                                                   withDestinationURL: fixture.root)
    }
    // Another model's stage is not this model's business.
    let other = fixture.app.appendingPathComponent(".some-other-model.download-\(UUID().uuidString.lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
    // A link under a staging name is not followed.
    let target = fixture.root.appendingPathComponent("link target", isDirectory: true)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
    try Data("\(model.id)\n".utf8).write(to: target.appendingPathComponent(ModelStore.stageFile))
    let link = fixture.app.appendingPathComponent(".\(model.id).download-\(UUID().uuidString.lowercased())")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

    try fixture.install(store, model, data)
    try expect(try store.remove(model.id), "removed")
    for (url, why) in kept {
        try expect(try Data(contentsOf: url.appendingPathComponent("parakeet_vocab.json")) == Data("years of work".utf8),
                   "\(why) was deleted or emptied")
    }
    try expect(FileManager.default.fileExists(atPath: other.path), "only this model's staging may be swept")
    try expect(FileManager.default.fileExists(atPath: target.appendingPathComponent(ModelStore.stageFile).path),
               "a link under a staging name was followed")
    // A failed download cleans up its own stage, and still nothing else.
    FakeHub.serve(model, data.merging(["parakeet_vocab.json": Data("xx".utf8)]) { _, new in new })
    try expectError("SHA256 mismatch") { _ = try store.download(model.id) }
    try expect(fixture.stages(model).count == kept.count + 1, "the failed download left its stage: \(fixture.stages(model))")
}

private func testLock(_ fixture: Fixture) throws {
    let (model, data) = fixture.qwen
    let store = fixture.store([model])
    try FileManager.default.createDirectory(at: fixture.app, withIntermediateDirectories: true)
    // Another process (or operation) holds the model's lock.
    let fd = open(fixture.app.appendingPathComponent(".\(model.id).lock").path, O_CREAT | O_RDWR, 0o600)
    try expect(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, "could not take the lock")
    FakeHub.serve(model, data)
    try expectError("Another operation is running for \(model.id)") { _ = try store.download(model.id) }
    try expectError("Another operation is running for \(model.id)") { _ = try store.remove(model.id) }
    try expect(FakeHub.requests.isEmpty, "a locked download must not fetch")
    close(fd)
    try fixture.install(store, model, data)
}

private func testConcurrentDownloads(_ fixture: Fixture) throws {
    let (model, data) = fixture.qwen
    let store = fixture.store([model])
    FakeHub.serve(model, data)
    FakeHub.route(model.url(for: model.assets[1]).absoluteString, .hang(Data("fake".utf8)))
    let cancellation = ModelStoreCancellation()
    let first = ResultBox()
    Thread { do { _ = try store.download(model.id, cancellation: cancellation); first.set(nil) } catch { first.set(error) } }.start()
    let deadline = Date().addingTimeInterval(5)
    while fixture.stages(model).isEmpty {
        try expect(Date() < deadline, "the first download never started")
        usleep(10_000)
    }
    try expectError("Another operation is running") { _ = try fixture.store([model]).download(model.id) }
    try expectError("Another operation is running") { _ = try store.remove(model.id) }
    cancellation.cancel()
    try expect(first.wait(5) && first.error as? ModelStoreError == .cancelled, "first download cancelled")
}

private func testRedirects(_ fixture: Fixture) throws {
    let (model, data) = fixture.qwen
    let store = fixture.store([model])
    let weights = model.url(for: model.assets[1]).absoluteString
    FakeHub.serve(model, data)
    FakeHub.route(weights, .redirect("http://cdn.example.test/weights"))
    try expectError("redirected away from HTTPS") { _ = try store.download(model.id) }
    try expect(!FakeHub.requests.contains("http://cdn.example.test/weights"), "followed a plain HTTP redirect")
    try expect(fixture.stages(model).isEmpty && fixture.status(store, model.id).state == .missing, "cleaned up")
    FakeHub.reset()
    FakeHub.serve(model, data)
    FakeHub.route(weights, .redirect("https://cdn.example.test/weights"))
    FakeHub.route("https://cdn.example.test/weights", .data(data["model.safetensors"]!))
    _ = try store.download(model.id)
    try expect(FakeHub.requests.contains("https://cdn.example.test/weights"), "did not follow the HTTPS redirect")
    try expect(try store.resolve(model.id) == store.destination(model), "installed through the redirect")
}

private func testUnowned(_ fixture: Fixture) throws {
    let (model, data) = fixture.qwen
    let store = fixture.store([model])
    let destination = store.destination(model)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    let unrelated = destination.appendingPathComponent("unrelated")
    try Data("keep me".utf8).write(to: unrelated)
    FakeHub.serve(model, data)
    let row = fixture.status(store, model.id)
    try expect(row.state == .partial && !row.removable, "unowned directory")
    try expectError("Not a LocalVoice-owned model directory") { _ = try store.download(model.id) }
    try expectError("Not a LocalVoice-owned model directory") { _ = try store.remove(model.id) }
    try expect(FakeHub.requests.isEmpty, "no download into an unowned path")
    try expect(try Data(contentsOf: unrelated) == Data("keep me".utf8), "file kept")
    // A forged marker for another model is not ownership either.
    try Data("other-model\n".utf8).write(to: destination.appendingPathComponent(".localvoice-model"))
    try expectError("Not a LocalVoice-owned model directory") { _ = try store.remove(model.id) }
    // A symlink at the model's path is never followed.
    try FileManager.default.removeItem(at: destination)
    let elsewhere = fixture.root.appendingPathComponent("elsewhere", isDirectory: true)
    try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: elsewhere)
    try expectError("Not a LocalVoice-owned model directory") { _ = try store.remove(model.id) }
    try expect(FileManager.default.fileExists(atPath: elsewhere.path), "link target kept")
}

private func testUnexpectedTopLevel(_ fixture: Fixture) throws {
    let (model, data) = fixture.qwen
    let store = fixture.store([model])
    try fixture.install(store, model, data)
    let notes = store.destination(model).appendingPathComponent("notes.txt")
    try Data("keep me".utf8).write(to: notes)
    // Nobody can say which stray file an engine would pick up, so none verifies…
    let row = fixture.status(store, model.id)
    try expect(row.state == .partial && !row.removable, "partial, not removable")
    try expectError("not installed") { _ = try store.resolve(model.id) }
    // …and LocalVoice will not delete what it did not put there, by removing or repairing.
    try expectError("unexpected files") { _ = try store.remove(model.id) }
    FakeHub.serve(model, data)
    try expectError("unexpected files") { _ = try store.download(model.id) }
    try expect(try Data(contentsOf: notes) == Data("keep me".utf8), "notes kept")
    try FileManager.default.removeItem(at: notes)
    try expect(try store.resolve(model.id) == store.destination(model), "verified again without it")
}

private func testPartialBytes(_ fixture: Fixture) throws {
    let (model, data) = fixture.parakeet()
    let store = fixture.store([model])
    try fixture.install(store, model, data)
    let removed = "Encoder.mlmodelc/weights/weight.bin"
    try FileManager.default.removeItem(at: store.destination(model).appendingPathComponent(removed))
    let row = fixture.status(store, model.id)
    try expect(row.state == .partial && row.presentBytes == model.size - Int64(data[removed]!.count),
               "present bytes \(row.presentBytes)")
}
