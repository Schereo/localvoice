import Foundation

// Usage: model-library-smoke
// The Model Library backend against a fake model store.
@main
@MainActor
private struct ModelLibrarySmoke {
    private static let full = "whisper-turbo"
    private static let q5 = "whisper-turbo-q5"
    private static let parakeet = "parakeet-ultra"
    private static let nemotron = "nemotron-unified-streaming"
    private static let qwen = "qwen3-asr-1.7b"

    static func main() {
        do {
            try run()
            print("Model library smoke test passed")
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(1)
        }
    }

    private static func run() throws {
        let store = FakeStore()
        var activationRequests: [String] = []
        var activationOnMain = true
        var completeActivation: ((Bool) -> Void)?
        let backend = StoreModelLibraryBackend(store: store, selectedModel: full) { id, complete in
            activationOnMain = activationOnMain && Thread.isMainThread
            activationRequests.append(id)
            completeActivation = complete
        }
        defer { backend.perform(.cancel, modelID: q5) }

        var progress: [Double] = []
        backend.onChange = { [weak backend] in
            if case let .downloading(fraction)? = backend?.models.first(where: { $0.id == q5 })?.state {
                progress.append(fraction)
            }
        }
        func isActive(_ id: String) -> Bool {
            if case .active? = backend.models.first(where: { $0.id == id })?.state { return true }
            return false
        }
        func isLoading(_ id: String) -> Bool {
            if case .loading? = backend.models.first(where: { $0.id == id })?.state { return true }
            return false
        }

        backend.refresh()
        try waitFor("initial status") { backend.allows(.download, modelID: q5) }
        try expect(isActive(full), "Q8 should start active")
        try expect(backend.models.filter { $0.name == "Nemotron Unified 0.6B" }.map(\.id) == [nemotron],
                   "The library offers a single Nemotron row for both dictation modes")
        try expect(backend.models.first(where: { $0.id == "unremovable" })?.removable == false,
                   "A model the store cannot remove must not expose Remove")
        try expect(!backend.allows(.remove, modelID: full), "The selected Q8 model must not be removable")
        try expect(Set(ModelCatalog.all.map(\.id).filter { !DictationVocabulary.isSupported(by: $0) })
                       == ["nemotron-unified-0.6b", nemotron],
                   "Every model but Nemotron takes the vocabulary")
        try expect(backend.allows(.use, modelID: parakeet), "An installed Parakeet must be selectable")
        try expect(!backend.allows(.download, modelID: "parakeet-redux"),
                   "An unsupported macOS version must block download")
        backend.perform(.remove, modelID: full)

        backend.perform(.download, modelID: q5)
        try waitFor("streamed progress before completion") { progress.contains(0.2) }
        try expect(!backend.allows(.download, modelID: q5), "A second download must be blocked")
        try expect(!backend.allows(.cancel, modelID: full), "Cancel must target only the managed download")
        backend.perform(.cancel, modelID: q5)
        try waitFor("status recheck after cancellation") { backend.allows(.download, modelID: q5) }
        try expect(store.wasCancelled, "The download was not cancelled")

        store.failDownload = true
        backend.perform(.download, modelID: q5)
        try waitFor("status recheck after failed download") { backend.allows(.download, modelID: q5) }
        try expect(backend.message?.contains("Could not download") == true &&
                   backend.message?.contains("private-path") == false,
                   "Download failure should be shown without the store's raw error")
        store.failDownload = false

        backend.perform(.download, modelID: q5)
        try waitFor("model installed after download") { backend.allows(.use, modelID: q5) }
        try expect(progress.contains(0.8), "The explicit percent update was not displayed")
        try expect(isActive(full) && activationRequests.isEmpty, "Download must not activate the model")

        backend.perform(.use, modelID: q5)
        try expect(isActive(full) && !backend.allows(.remove, modelID: q5),
                   "The previous model must stay active and Remove must be blocked while switching")
        try expect(isLoading(q5), "The model being switched to must show as loading")
        completeActivation?(false)
        try waitFor("failed activation") { backend.allows(.use, modelID: q5) }
        try expect(!isLoading(q5), "A failed switch must clear the loading state")
        try expect(isActive(full) && backend.message?.contains("Could not switch") == true,
                   "Failed activation must keep the previous selection and show an error")

        backend.perform(.use, modelID: q5)
        completeActivation?(true)
        try waitFor("successful activation") { isActive(q5) }
        try expect(activationOnMain && activationRequests == [q5, q5],
                   "Only Use should request activation, on the main thread")
        try expect(!backend.allows(.remove, modelID: q5), "The activated Q5 model must not be removable")
        backend.perform(.remove, modelID: q5)
        backend.perform(.use, modelID: parakeet)
        completeActivation?(true)
        try waitFor("Parakeet selected") { isActive(parakeet) }
        backend.perform(.use, modelID: nemotron)
        completeActivation?(true)
        try waitFor("Nemotron selected") { isActive(nemotron) }
        backend.perform(.use, modelID: qwen)
        completeActivation?(true)
        try waitFor("Qwen selected") { isActive(qwen) }
        backend.perform(.use, modelID: full)
        completeActivation?(true)
        try waitFor("Whisper selected again") { isActive(full) }
        try expect(activationRequests.suffix(4) == [parakeet, nemotron, qwen, full],
                   "The picker must pass the stable IDs when switching providers")
        backend.setActiveModel(full)
        backend.perform(.remove, modelID: q5)
        try waitFor("status recheck after removing inactive Q4") { backend.allows(.download, modelID: q5) }
        try expect(store.removals == [q5], "Only the inactive model may reach the store's remove")
        try expect(store.calledOnMain == false, "Store calls must stay off the main thread")

        // A partial copy offers Download (repair); an unavailable model offers nothing.
        // From an installed copy, so that it is the partial state that changes the offer.
        store.installed = true
        backend.refresh()
        try waitFor("installed status") { backend.allows(.use, modelID: q5) }
        try expect(!backend.allows(.download, modelID: q5), "An installed model offers no download")
        store.partial = true
        backend.refresh()
        try waitFor("partial status") { backend.allows(.download, modelID: q5) }
        try expect(store.reportedPartial, "The store must have reported the copy as partial")
        try expect(!backend.allows(.use, modelID: q5), "A partial copy must not be usable")
        try expect(!backend.allows(.download, modelID: "parakeet-redux"), "Unavailable stays blocked")
        let downloads = store.downloads.count
        backend.perform(.download, modelID: q5)
        try waitFor("repair") { backend.allows(.use, modelID: q5) }
        try expect(store.downloads.count == downloads + 1 && store.downloads.last == q5,
                   "Download on a partial copy must reach the store's download (the repair)")

        // Quitting during a download: the app hears "stopped" only after the store has
        // cleaned up, not when the cancellation was merely requested.
        var idle = false
        backend.stop { idle = true }
        try expect(idle, "With nothing running, stop must report at once")
        store.installed = false
        store.resetCancellation(cleanup: 0.3)
        backend.refresh()
        try waitFor("missing status") { backend.allows(.download, modelID: q5) }
        backend.perform(.download, modelID: q5)
        try waitFor("download running") { store.isDownloading }
        var cleanedUpAtStop: Bool?
        backend.stop { cleanedUpAtStop = !store.isDownloading }
        try expect(cleanedUpAtStop == nil, "stop reported before the download had settled")
        try waitFor("stop") { cleanedUpAtStop != nil }
        try expect(cleanedUpAtStop == true && store.wasCancelled, "stop reported while the store was still cleaning up")
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw Failure(description: message) }
    }

    private static func waitFor(_ label: String, _ condition: () -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !condition() {
            try expect(ProcessInfo.processInfo.systemUptime < deadline, "Timed out waiting for \(label)")
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
    }

}

private final class FakeStore: ModelLibraryStore, @unchecked Sendable {
    private let lock = NSLock()
    private var installedQ4 = false
    private var cancelled = false
    private var failing = false
    private var partialQ4 = false
    private var removed: [String] = []
    private var downloaded: [String] = []
    private var onMain = false
    private var sawPartial = false
    private var downloading = false
    private var cleanup: TimeInterval = 0

    var wasCancelled: Bool { lock.withLock { cancelled } }
    var removals: [String] { lock.withLock { removed } }
    var calledOnMain: Bool { lock.withLock { onMain } }
    var failDownload: Bool {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }
    var partial: Bool {
        get { lock.withLock { partialQ4 } }
        set { lock.withLock { partialQ4 = newValue } }
    }
    var installed: Bool {
        get { lock.withLock { installedQ4 } }
        set { lock.withLock { installedQ4 = newValue } }
    }
    var downloads: [String] { lock.withLock { downloaded } }
    var reportedPartial: Bool { lock.withLock { sawPartial } }
    var isDownloading: Bool { lock.withLock { downloading } }
    /// The next download waits for its cancellation again, then takes `cleanup` seconds
    /// to return (deleting its staging directory).
    func resetCancellation(cleanup seconds: TimeInterval) {
        lock.withLock {
            cancelled = false
            cleanup = seconds
        }
    }

    private func noteThread() { if Thread.isMainThread { lock.withLock { onMain = true } } }

    private func row(_ id: String, _ name: String, _ bytes: Int64, state: ModelStatus.State = .installed,
                     removable: Bool? = nil, reason: String? = nil) -> ModelStatus {
        ModelStatus(id: id, name: name, bytes: bytes, source: "mlx-community/\(id)", revision: "main",
                    state: state, path: nil, presentBytes: state == .installed ? bytes : 0,
                    removable: removable ?? (state == .installed), availabilityReason: reason)
    }

    func status() -> [ModelStatus] {
        noteThread()
        let (installed, partial) = lock.withLock { (installedQ4, partialQ4) }
        if partial { lock.withLock { sawPartial = true } }
        return [
            row("whisper-turbo", "Q8", 874188075),
            row("whisper-turbo-q5", "Q5", 574041195,
                state: partial ? .partial : (installed ? .installed : .missing)),
            row("unremovable", "Unremovable", 463665005, removable: false),
            row("parakeet-ultra", "Parakeet Ultra", 632162964),
            row("nemotron-unified-0.6b", "Nemotron Unified 0.6B", 626478903),
            row("nemotron-unified-streaming", "Nemotron Unified 0.6B", 620878103),
            row("qwen3-asr-1.7b", "Qwen3-ASR 1.7B", 2467775902),
            row("parakeet-redux", "Parakeet Redux", 220000000, state: .missing, reason: "Requires macOS 15+"),
        ]
    }

    func download(_ id: String, cancellation: ModelStoreCancellation,
                  progress: @escaping @Sendable (Int64, Int64) -> Void) throws -> URL {
        noteThread()
        precondition(id == "whisper-turbo-q5")
        lock.withLock {
            downloaded.append(id)
            downloading = true
        }
        defer { lock.withLock { downloading = false } }
        if failDownload { throw ModelStoreError("/fixture/private-path") }
        progress(20, 100)
        if !wasCancelled {
            let deadline = Date().addingTimeInterval(10)
            while !cancellation.isCancelled {
                guard Date() < deadline else { throw ModelStoreError("Expected a cancellation") }
                usleep(10_000)
            }
            lock.withLock { cancelled = true }
            usleep(useconds_t(lock.withLock { cleanup } * 1_000_000))
            throw ModelStoreError.cancelled
        }
        progress(80, 100)
        lock.withLock {
            installedQ4 = true
            partialQ4 = false
        }
        return URL(fileURLWithPath: "/fixture/\(id)")
    }

    func remove(_ id: String) throws -> Bool {
        noteThread()
        lock.withLock {
            removed.append(id)
            installedQ4 = false
        }
        return true
    }
}
