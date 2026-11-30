import CryptoKit
import Darwin
import Foundation

// LocalVoice's offline model store: the pinned catalog (localvoice-model-catalog.swift),
// verified installs under ~/Library/Application Support/LocalVoice/Models/<id>, explicit
// downloads from Hugging Face, and removal of LocalVoice's own copies.
//
// * status and resolve never use the network and never write.
// * A download fetches every pinned file into a private staging directory next to the
//   model, hashes it while it streams, and publishes the directory by one rename once
//   every file matched. Cancelling or failing deletes the staging directory; the next
//   download starts from scratch.
// * A model directory belongs to LocalVoice only with an ownership marker naming the
//   model. Remove and repair touch nothing else: an unowned directory, a symlink or a
//   file the manifest does not list stops them.
// * A verified model directory holds the manifest's files and nothing else, at every
//   level: the engines look for optional files beside the pinned ones (an index, a
//   second weights file, another head, under any spelling the file system accepts), and
//   nothing unverified may be there for them to find. Finder's .DS_Store is the one
//   exception: no engine reads it.
// * A staging directory is LocalVoice's only with its generated name and a marker
//   naming the model; cleaning up removes the manifest's files from it and nothing else.
// * One lock file per model keeps two downloads or removals from racing, in this
//   process or another one.

struct ModelStoreError: Error, LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }

    static let cancelled = ModelStoreError("Cancelled")
}

/// What the Model Library shows for one catalog entry.
struct ModelStatus: Sendable {
    enum State: Sendable, Equatable {
        // Every pinned file is in place and matches its SHA256.
        case installed
        // Something is at the model's path, but it does not verify (incomplete, corrupt,
        // extra files, not LocalVoice's). A download repairs an owned copy.
        case partial
        case missing
    }

    let id: String
    let name: String
    let bytes: Int64
    let source: String
    let revision: String
    let state: State
    let path: URL?
    // Bytes of the pinned files found at their paths, up to their pinned sizes.
    let presentBytes: Int64
    let removable: Bool
    // Why this Mac cannot run the model; nil when it can.
    let availabilityReason: String?
}

/// The Mac the models run on, injectable for tests.
struct ModelHost: Sendable {
    var isAppleSilicon: Bool
    var macOSMajor: Int

    static var current: ModelHost {
#if arch(arm64)
        let appleSilicon = true
#else
        let appleSilicon = false
#endif
        return ModelHost(isAppleSilicon: appleSilicon,
                         macOSMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
    }
}

/// Cancels a running download from any thread.
final class ModelStoreCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var task: URLSessionTask?

    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() {
        let task = lock.withLock { () -> URLSessionTask? in
            cancelled = true
            return self.task
        }
        task?.cancel()
    }

    /// Returns false (and cancels the task) if cancellation already happened.
    fileprivate func attach(_ task: URLSessionTask?) -> Bool {
        let cancelled = lock.withLock { () -> Bool in
            self.task = task
            return self.cancelled
        }
        if cancelled { task?.cancel() }
        return !cancelled
    }
}

final class ModelStore: @unchecked Sendable {
    static let ownerFile = ".localvoice-model"
    /// Marks a staging directory as this store's, from its creation until it is published.
    static let stageFile = ".localvoice-download"
    /// Finder's view settings; ignored when verifying, deleted with the directory.
    static let finderFile = ".DS_Store"
    static let timeout: TimeInterval = 30

    let directory: URL
    let catalog: [ModelSpec]
    let engine: URL?
    let host: ModelHost
    private let configuration: URLSessionConfiguration
    private let digests = DigestCache()
    /// Test seam: called with the model directory right after it was published.
    var onPublished: (@Sendable (URL) -> Void)?

    /// `configuration` is the URLSession configuration for downloads (tests register a
    /// URLProtocol in it); the store never sends cookies or caches responses.
    init(directory: URL = ModelStore.defaultDirectory(), catalog: [ModelSpec] = ModelCatalog.all,
         engine: URL?, host: ModelHost = .current, configuration: URLSessionConfiguration = .ephemeral) {
        self.directory = Self.physical(directory)
        self.catalog = catalog
        self.engine = engine
        self.host = host
        let configuration = configuration.copy() as! URLSessionConfiguration
        configuration.timeoutIntervalForRequest = Self.timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.waitsForConnectivity = false
        self.configuration = configuration
    }

    /// ~/Library/Application Support/LocalVoice/Models. In dev builds (LOCALVOICE_DEV_BUILD)
    /// `LOCALVOICE_MODELS_DIR` overrides it, so a test build never touches the app's store;
    /// release builds ignore it.
    static func defaultDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
#if LOCALVOICE_DEV_BUILD
        if let override = environment["LOCALVOICE_MODELS_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
#endif
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LocalVoice/Models", isDirectory: true)
    }

    /// The store's real location. A Models folder that is a symbolic link (to a larger
    /// drive, say) is followed once, here, so that installing, resolving and removing
    /// all work on the same directory; links inside it are still never followed.
    /// A folder that does not exist yet is resolved as far as it does, so the same
    /// setting names the same path before and after the first download creates it.
    static func physical(_ directory: URL) -> URL {
        var existing = directory.standardizedFileURL
        var missing: [String] = []
        while existing.path != "/" {
            if let resolved = realpath(existing.path, nil) {
                defer { free(resolved) }
                return missing.reversed().reduce(URL(fileURLWithPath: String(cString: resolved), isDirectory: true)) {
                    $0.appendingPathComponent($1, isDirectory: true)
                }
            }
            missing.append(existing.lastPathComponent)
            existing = existing.deletingLastPathComponent()
        }
        return directory.standardizedFileURL
    }

    func model(_ id: String) throws -> ModelSpec {
        guard let model = catalog.first(where: { $0.id == id }) else {
            throw ModelStoreError("Unknown model ID: \(id)")
        }
        return model
    }

    // MARK: Engine and availability

    /// The engine helper that runs this model on this Mac, or why there is none.
    func engineHelper(for id: String) throws -> URL {
        let model = try model(id)
        guard host.isAppleSilicon else { throw ModelStoreError("\(model.name) requires an Apple Silicon Mac.") }
        guard host.macOSMajor >= model.minimumMacOS else {
            throw ModelStoreError("\(model.name) requires macOS \(model.minimumMacOS) or later.")
        }
        guard let engine else { throw ModelStoreError("The LocalVoice engine helper is not configured.") }
        var info = stat()
        guard stat(engine.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              access(engine.path, X_OK) == 0 else {
            throw ModelStoreError("The configured LocalVoice engine helper is not executable.")
        }
        return engine
    }

    func availabilityReason(_ id: String) -> String? {
        do {
            _ = try engineHelper(for: id)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: Status and resolve (offline, read-only)

    func destination(_ model: ModelSpec) -> URL {
        directory.appendingPathComponent(model.id, isDirectory: true)
    }

    /// Every catalog entry, in catalog order. Models are verified in parallel; a file
    /// whose identity is unchanged since it was last hashed is not hashed again.
    func status() -> [ModelStatus] {
        parallelMap(catalog) { self.statusEntry($0) }
    }

    private func statusEntry(_ model: ModelSpec) -> ModelStatus {
        let destination = destination(model)
        let installed = isInstalled(model)
        let exists = lstatInfo(destination.path) != nil
        var present: Int64 = 0
        if exists {
            for asset in model.assets {
                if let info = lstatInfo(destination.appendingPathComponent(asset.name).path),
                   (info.st_mode & S_IFMT) == S_IFREG {
                    present += min(Int64(info.st_size), asset.size)
                }
            }
        }
        let removable = exists && (try? inspectOwned(destination, model, remove: false)) != nil
        return ModelStatus(id: model.id, name: model.name, bytes: model.size, source: model.repo,
                           revision: model.revision,
                           state: installed ? .installed : (exists ? .partial : .missing),
                           path: installed ? destination : nil, presentBytes: present,
                           removable: removable, availabilityReason: availabilityReason(model.id))
    }

    /// The verified absolute model directory, without downloads or filesystem writes.
    func resolve(_ id: String) throws -> URL {
        let model = try model(id)
        guard isInstalled(model) else { throw ModelStoreError("Model is not installed: \(model.id)") }
        return destination(model)
    }

    private func isInstalled(_ model: ModelSpec) -> Bool {
        let destination = destination(model)
        return owns(destination, model) && verify(destination, model)
    }

    private func owns(_ directory: URL, _ model: ModelSpec) -> Bool {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return ownsMarker(fd, model)
    }

    /// Every pinned file is a regular file (not a link) of its size and SHA256, and every
    /// directory, the model's own included, holds exactly the manifest's entries (plus
    /// the ownership marker at the top). A directory that cannot be listed does not verify.
    func verify(_ directory: URL, _ model: ModelSpec) -> Bool {
        let tree = AssetTree(model.assets)
        guard verifyTree(directory, tree, allowing: [Self.ownerFile]) else { return false }
        var files: [HashedFile] = []
        for asset in model.assets {
            let path = directory.appendingPathComponent(asset.name).path
            guard let info = lstatInfo(path), (info.st_mode & S_IFMT) == S_IFREG,
                  Int64(info.st_size) == asset.size else { return false }
            files.append(HashedFile(path: path, fingerprint: Fingerprint(info), asset: asset))
        }
        let digests = digests
        return parallelMap(files) { digests.digest($0.path, $0.fingerprint) == $0.asset.sha256 }.allSatisfy { $0 }
    }

    /// The names are compared as the directory lists them, so another spelling of a
    /// pinned name (on a case-insensitive volume) or a second, differently spelled copy
    /// does not pass for it.
    private func verifyTree(_ directory: URL, _ tree: AssetTree, allowing extra: Set<String> = []) -> Bool {
        guard let info = lstatInfo(directory.path), (info.st_mode & S_IFMT) == S_IFDIR,
              let listed = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return false }
        let names = Set(listed).subtracting([Self.finderFile])
        let expected = Set(tree.children.keys)
        guard expected.isSubset(of: names), names.subtracting(expected).isSubset(of: extra) else { return false }
        return tree.children.allSatisfy { name, child in
            child.isFile || verifyTree(directory.appendingPathComponent(name, isDirectory: true), child)
        }
    }

    // MARK: Download

    /// Download, verify and publish the model; return its directory. An installed model
    /// returns at once, without network. `progress` gets (downloaded, total) bytes,
    /// first with 0, at most every 0.1 s, and finally with the total.
    func download(_ id: String, cancellation: ModelStoreCancellation = ModelStoreCancellation(),
                  progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) throws -> URL {
        let model = try model(id)
        _ = try engineHelper(for: model.id)
        let destination = destination(model)
        if isInstalled(model) { return destination }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lock = try ModelLock(directory, model)
        defer { lock.release() }
        sweepStaleStages(model)
        if isInstalled(model) { return destination }
        let replace = lstatInfo(destination.path) != nil
        if replace { try inspectOwned(destination, model, remove: false) }

        let meter = ProgressMeter(total: model.size, report: progress)
        meter.advance(0, force: true)
        let stage = directory.appendingPathComponent(Self.stagePrefix(model) + UUID().uuidString.lowercased(),
                                                     isDirectory: true)
        guard mkdir(stage.path, 0o700) == 0 else { throw posixError("Could not create the staging directory") }
        var published = false
        defer { if !published { removeStage(stage, model) } }
        // First of all: from here on a killed download leaves a directory that says whose it is.
        try writeMarker(stage, Self.stageFile, model)

        var fetched: [(name: String, digest: String, fingerprint: Fingerprint)] = []
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        for asset in model.assets {
            guard !cancellation.isCancelled else { throw ModelStoreError.cancelled }
            let (digest, fingerprint) = try fetch(model, asset, into: stage, session: session,
                                                  cancellation: cancellation, meter: meter)
            fetched.append((asset.name, digest, fingerprint))
        }
        try writeMarker(stage, Self.ownerFile, model)
        guard !cancellation.isCancelled else { throw ModelStoreError.cancelled }
        meter.advance(0, force: true)
        if replace { try inspectOwned(destination, model, remove: true) }
        guard lstatInfo(destination.path) == nil else {
            throw ModelStoreError("Model directory appeared during download: \(destination.path)")
        }
        // Owned by its ownership marker from here; a stage killed between these two steps
        // is still recognized by it.
        guard unlink(stage.appendingPathComponent(Self.stageFile).path) == 0 else {
            throw posixError("Could not finish the staging directory")
        }
        guard rename(stage.path, destination.path) == 0 else { throw posixError("Could not publish the model") }
        published = true
        onPublished?(destination)
        // The files were hashed while they streamed; remember that for status and resolve,
        // but only for a published file that still is the very file that was written. One
        // that was replaced or touched since (a sync or restore tool) is hashed like any other.
        for file in fetched {
            if let info = lstatInfo(destination.appendingPathComponent(file.name).path),
               Fingerprint(info) == file.fingerprint {
                digests.remember(file.fingerprint, file.digest)
            }
        }
        return destination
    }

    /// The asset's SHA256 and the identity of the file it was written to, taken from the
    /// descriptor it was written through.
    private func fetch(_ model: ModelSpec, _ asset: ModelAsset, into stage: URL, session: URLSession,
                       cancellation: ModelStoreCancellation,
                       meter: ProgressMeter) throws -> (String, Fingerprint) {
        let target = stage.appendingPathComponent(asset.name)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let fd = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError("Could not create \(asset.name)") }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }

        let receiver = AssetReceiver(asset: asset, output: output, meter: meter)
        var request = URLRequest(url: model.url(for: asset), timeoutInterval: Self.timeout)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let task = session.dataTask(with: request)
        task.delegate = receiver
        guard cancellation.attach(task) else { throw ModelStoreError.cancelled }
        task.resume()
        receiver.finished.wait()
        _ = cancellation.attach(nil)
        if cancellation.isCancelled { throw ModelStoreError.cancelled }
        let digest = try receiver.result()
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError("Could not check \(asset.name)") }
        return (digest, Fingerprint(info))
    }

    static func stagePrefix(_ model: ModelSpec) -> String { ".\(model.id).download-" }

    /// Whether `name` is a staging directory name this store generates for the model:
    /// the prefix and a lowercase UUID, nothing shorter, longer or otherwise spelled.
    static func isStageName(_ name: String, _ model: ModelSpec) -> Bool {
        let prefix = stagePrefix(model)
        guard name.hasPrefix(prefix) else { return false }
        let suffix = String(name.dropFirst(prefix.count))
        return suffix == suffix.lowercased() && suffix.count == 36 && UUID(uuidString: suffix) != nil
    }

    /// Staging directories a killed download left behind (up to 2.5 GB). Only call this
    /// while holding the model's lock: no download of the model can be running then.
    private func sweepStaleStages(_ model: ModelSpec) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where Self.isStageName(name, model) {
            removeStage(directory.appendingPathComponent(name, isDirectory: true), model)
        }
    }

    /// Deletes a staging directory of the model, if it is one: a real directory on the
    /// store's volume with a staging name and a marker naming the model, holding nothing
    /// but manifest files and the markers. Anything else (someone's backup under a
    /// similar name, a stage with a stranger's file in it) is left exactly as it is.
    private func removeStage(_ stage: URL, _ model: ModelSpec) {
        guard Self.isStageName(stage.lastPathComponent, model) else { return }
        let fd = open(stage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard marks(fd, Self.stageFile, model) || marks(fd, Self.ownerFile, model) else { return }
        var info = stat()
        guard fstat(fd, &info) == 0, let parent = lstatInfo(directory.path), info.st_dev == parent.st_dev else { return }
        var tree = AssetTree(model.assets)
        tree.children[Self.stageFile] = AssetTree()
        tree.children[Self.ownerFile] = AssetTree()
        let unexpected = ModelStoreError("Staging directory contains unexpected files: \(stage.path)")
        do {
            try walkOwned(fd, tree, device: info.st_dev, unexpected: unexpected, remove: false)
            try walkOwned(fd, tree, device: info.st_dev, unexpected: unexpected, remove: true)
        } catch {
            return
        }
        guard let after = lstatInfo(stage.path), Fingerprint(info).sameFile(as: Fingerprint(after)) else { return }
        _ = rmdir(stage.path)
    }

    private func writeMarker(_ stage: URL, _ name: String, _ model: ModelSpec) throws {
        let path = stage.appendingPathComponent(name).path
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw posixError("Could not mark the model directory") }
        let marker = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? marker.close() }
        try marker.write(contentsOf: Data("\(model.id)\n".utf8))
    }

    // MARK: Remove

    /// Remove LocalVoice's copy of the model; false when there is none.
    @discardableResult
    func remove(_ id: String) throws -> Bool {
        let model = try model(id)
        guard let info = lstatInfo(directory.path), (info.st_mode & S_IFMT) == S_IFDIR else { return false }
        let lock = try ModelLock(directory, model)
        defer { lock.release() }
        sweepStaleStages(model)
        let destination = destination(model)
        guard lstatInfo(destination.path) != nil else { return false }
        try inspectOwned(destination, model, remove: true)
        return true
    }

    /// Check (and with `remove`, delete) an owned model directory that holds nothing but
    /// the manifest's files and directories, on one volume, without following links.
    /// Deletion unlinks manifest leaves and removes only emptied directories, so a file
    /// that appears after the check is never deleted.
    private func inspectOwned(_ destination: URL, _ model: ModelSpec, remove: Bool) throws {
        let unowned = ModelStoreError("Not a LocalVoice-owned model directory: \(destination.path)")
        let unexpected = ModelStoreError("Model directory contains unexpected files: \(destination.path)")
        var tree = AssetTree(model.assets)
        tree.children[Self.ownerFile] = AssetTree()
        let fd = open(destination.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw unowned }
        defer { close(fd) }
        guard ownsMarker(fd, model) else { throw unowned }
        var info = stat()
        guard fstat(fd, &info) == 0, let parent = lstatInfo(destination.deletingLastPathComponent().path),
              info.st_dev == parent.st_dev,
              let link = lstatInfo(destination.path), Fingerprint(info) == Fingerprint(link) else { throw unexpected }
        try walkOwned(fd, tree, device: info.st_dev, unexpected: unexpected, remove: false)
        guard remove else { return }
        try walkOwned(fd, tree, device: info.st_dev, unexpected: unexpected, remove: true)
        guard fstat(fd, &info) == 0, let after = lstatInfo(destination.path),
              Fingerprint(info) == Fingerprint(after) else { throw unexpected }
        guard rmdir(destination.path) == 0 else { throw posixError("Could not remove the model directory") }
    }

    private func walkOwned(_ fd: Int32, _ tree: AssetTree, device: dev_t, unexpected: ModelStoreError,
                           remove: Bool) throws {
        var names = try listDirectory(fd)
        if remove {
            // Keep the markers until every asset is gone.
            for marker in [Self.stageFile, Self.ownerFile] {
                if let index = names.firstIndex(of: marker) { names.append(names.remove(at: index)) }
            }
        }
        for name in names {
            var entry = stat()
            guard fstatat(fd, name, &entry, AT_SYMLINK_NOFOLLOW) == 0, entry.st_dev == device else { throw unexpected }
            let kind = entry.st_mode & S_IFMT
            if name == Self.finderFile, tree.children[name] == nil, kind == S_IFREG {
                // Finder's own file goes with the directory it describes.
                if remove, unlinkat(fd, name, 0) != 0 { throw posixError("Could not remove \(name)") }
                continue
            }
            guard let subtree = tree.children[name] else { throw unexpected }
            if subtree.isFile && kind == S_IFREG {
                if remove, unlinkat(fd, name, 0) != 0 { throw posixError("Could not remove \(name)") }
            } else if !subtree.isFile && kind == S_IFDIR {
                let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw unexpected }
                defer { close(child) }
                var opened = stat()
                guard fstat(child, &opened) == 0, Fingerprint(opened) == Fingerprint(entry) else { throw unexpected }
                try walkOwned(child, subtree, device: device, unexpected: unexpected, remove: remove)
                if remove, unlinkat(fd, name, AT_REMOVEDIR) != 0 { throw posixError("Could not remove \(name)") }
            } else {
                throw unexpected
            }
        }
    }

    private func ownsMarker(_ fd: Int32, _ model: ModelSpec) -> Bool { marks(fd, Self.ownerFile, model) }

    /// Whether the directory holds the marker file `name` naming this model.
    private func marks(_ fd: Int32, _ name: String, _ model: ModelSpec) -> Bool {
        let expected = Array("\(model.id)\n".utf8)
        let marker = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard marker >= 0 else { return false }
        defer { close(marker) }
        var info = stat()
        guard fstat(marker, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              Int(info.st_size) == expected.count else { return false }
        var buffer = [UInt8](repeating: 0, count: expected.count + 1)
        let count = read(marker, &buffer, buffer.count)
        return count == expected.count && Array(buffer[..<count]) == expected
    }
}

// MARK: - Helpers

private struct HashedFile: Sendable {
    let path: String
    let fingerprint: Fingerprint
    let asset: ModelAsset
}

/// `transform` over every element on all cores, in order.
private final class ParallelResults<R>: @unchecked Sendable {
    let lock = NSLock()
    var values: [R?]
    init(_ count: Int) { values = Array(repeating: nil, count: count) }
}

private func parallelMap<T: Sendable, R: Sendable>(_ items: [T], _ transform: @Sendable (T) -> R) -> [R] {
    let results = ParallelResults<R>(items.count)
    DispatchQueue.concurrentPerform(iterations: items.count) { index in
        let value = transform(items[index])
        results.lock.withLock { results.values[index] = value }
    }
    return results.values.map { $0! }
}

/// The manifest as a directory tree: a leaf is a file.
private struct AssetTree {
    var children: [String: AssetTree] = [:]
    var isFile = true

    init() {}

    init(_ assets: [ModelAsset]) {
        isFile = false
        for asset in assets { insert(asset.name.split(separator: "/").map(String.init)[...]) }
    }

    private mutating func insert(_ parts: ArraySlice<String>) {
        guard let first = parts.first else { return }
        isFile = false
        var child = children[first] ?? AssetTree()
        child.insert(parts.dropFirst())
        children[first] = child
    }
}

/// A file's identity: a digest is reused only while it is unchanged.
private struct Fingerprint: Hashable, @unchecked Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modified: timespec
    let changed: timespec

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = info.st_mtimespec
        changed = info.st_ctimespec
    }

    static func == (a: Fingerprint, b: Fingerprint) -> Bool {
        a.device == b.device && a.inode == b.inode && a.size == b.size &&
            a.modified.tv_sec == b.modified.tv_sec && a.modified.tv_nsec == b.modified.tv_nsec &&
            a.changed.tv_sec == b.changed.tv_sec && a.changed.tv_nsec == b.changed.tv_nsec
    }

    /// The same file, whatever happened to its contents and times.
    func sameFile(as other: Fingerprint) -> Bool { device == other.device && inode == other.inode }

    func hash(into hasher: inout Hasher) {
        hasher.combine(device)
        hasher.combine(inode)
        hasher.combine(size)
        hasher.combine(modified.tv_sec)
        hasher.combine(modified.tv_nsec)
        hasher.combine(changed.tv_sec)
        hasher.combine(changed.tv_nsec)
    }
}

private final class DigestCache: @unchecked Sendable {
    private let lock = NSLock()
    private var known: [Fingerprint: String] = [:]

    func remember(_ fingerprint: Fingerprint, _ digest: String) {
        lock.withLock { known[fingerprint] = digest }
    }

    /// The file's SHA256, or nil when it cannot be read or changed while it was hashed.
    func digest(_ path: String, _ fingerprint: Fingerprint) -> String? {
        if let digest = lock.withLock({ known[fingerprint] }) { return digest }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, Fingerprint(info) == fingerprint else { return nil }
        var hasher = SHA256()
        let size = 1 << 20
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            let count = read(fd, buffer.baseAddress, size)
            if count < 0 { return nil }
            if count == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[..<count]))
        }
        guard fstat(fd, &info) == 0, Fingerprint(info) == fingerprint else { return nil }
        let digest = hexDigest(hasher.finalize())
        remember(fingerprint, digest)
        return digest
    }
}

private func hexDigest(_ digest: SHA256.Digest) -> String {
    digest.map { String(format: "%02x", $0) }.joined()
}

private final class ProgressMeter: @unchecked Sendable {
    private let lock = NSLock()
    private let total: Int64
    private let report: @Sendable (Int64, Int64) -> Void
    private var downloaded: Int64 = 0
    private var last: TimeInterval = -.infinity

    init(total: Int64, report: @escaping @Sendable (Int64, Int64) -> Void) {
        self.total = total
        self.report = report
    }

    func advance(_ count: Int64, force: Bool = false) {
        let update: Int64? = lock.withLock {
            downloaded += count
            let now = ProcessInfo.processInfo.systemUptime
            guard force || now - last >= 0.1 else { return nil }
            last = now
            return downloaded
        }
        if let update { report(update, total) }
    }
}

/// Streams one asset to its staging file, hashing as it goes. HTTPS only, redirects too.
private final class AssetReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let finished = DispatchSemaphore(value: 0)
    private let asset: ModelAsset
    private let output: FileHandle
    private let meter: ProgressMeter
    private let lock = NSLock()
    private var hasher = SHA256()
    private var written: Int64 = 0
    private var failure: Error?

    init(asset: ModelAsset, output: FileHandle, meter: ProgressMeter) {
        self.asset = asset
        self.output = output
        self.meter = meter
    }

    private func fail(_ error: Error, _ task: URLSessionTask) {
        lock.withLock { if failure == nil { failure = error } }
        task.cancel()
    }

    private var hasFailed: Bool { lock.withLock { failure != nil } }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard request.url?.scheme?.lowercased() == "https" else {
            fail(ModelStoreError("Model download redirected away from HTTPS"), task)
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard response.url?.scheme?.lowercased() == "https" else {
            fail(ModelStoreError("Model download redirected away from HTTPS"), dataTask)
            completionHandler(.cancel)
            return
        }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            fail(ModelStoreError("HTTP \(http.statusCode) for \(asset.name)"), dataTask)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !hasFailed else { return }
        written += Int64(data.count)
        guard written <= asset.size else {
            fail(ModelStoreError("File exceeds expected size: \(asset.name)"), dataTask)
            return
        }
        do {
            try output.write(contentsOf: data)
        } catch {
            fail(ModelStoreError("Could not write \(asset.name): \(error.localizedDescription)"), dataTask)
            return
        }
        hasher.update(data: data)
        meter.advance(Int64(data.count))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            lock.withLock { if failure == nil { failure = ModelStoreError(describe(error)) } }
        }
        finished.signal()
    }

    /// The SHA256 of a complete, matching download, or the reason there is none.
    func result() throws -> String {
        if let failure = lock.withLock({ failure }) { throw failure }
        guard written == asset.size else { throw ModelStoreError("Incorrect file size: \(asset.name)") }
        let digest = hexDigest(hasher.finalize())
        guard digest == asset.sha256 else { throw ModelStoreError("SHA256 mismatch: \(asset.name)") }
        return digest
    }
}

/// An exclusive, non-blocking lock on `.<id>.lock` in the store. The lock file is never
/// replaced, so every holder locks the same inode.
private struct ModelLock {
    private let fd: Int32

    init(_ directory: URL, _ model: ModelSpec) throws {
        let path = directory.appendingPathComponent(".\(model.id).lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError("Could not open the model lock") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw ModelStoreError("Another operation is running for \(model.id)")
        }
        self.fd = fd
    }

    func release() { close(fd) }
}

private func lstatInfo(_ path: String) -> stat? {
    var info = stat()
    return lstat(path, &info) == 0 ? info : nil
}

private func listDirectory(_ fd: Int32) throws -> [String] {
    let copy = dup(fd)
    guard copy >= 0, let stream = fdopendir(copy) else {
        if copy >= 0 { close(copy) }
        throw posixError("Could not read the model directory")
    }
    defer { closedir(stream) }
    rewinddir(stream)
    var names: [String] = []
    while let entry = readdir(stream) {
        let name = withUnsafePointer(to: entry.pointee.d_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
        }
        if name != "." && name != ".." { names.append(name) }
    }
    return names
}

private func describe(_ error: Error) -> String {
    switch (error as? URLError)?.code {
    case .timedOut?: "The download timed out."
    case .notConnectedToInternet?, .networkConnectionLost?, .dataNotAllowed?: "The Mac is offline."
    case .cannotFindHost?, .cannotConnectToHost?, .dnsLookupFailed?: "Hugging Face cannot be reached."
    case .serverCertificateUntrusted?, .serverCertificateHasBadDate?, .serverCertificateHasUnknownRoot?,
         .serverCertificateNotYetValid?, .secureConnectionFailed?: "The secure connection to Hugging Face failed."
    default: error.localizedDescription
    }
}

private func posixError(_ message: String) -> ModelStoreError {
    ModelStoreError("\(message): \(String(cString: strerror(errno)))")
}
