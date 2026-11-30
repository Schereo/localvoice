import Darwin
import Foundation
import OSLog

// Small pieces the dictation pipeline shares: a work queue with the join semantics of
// Python's queue.Queue (the transcription worker and the stop path rely on them), and
// the dictation log.

/// A FIFO with task accounting: every item taken with `get` is finished with `taskDone`,
/// and `join` waits until nothing is queued or being worked on.
final class JobQueue<Item>: @unchecked Sendable {
    private let condition = NSCondition()
    private var items: [Item] = []
    private var head = 0
    private(set) var unfinishedTasks = 0

    func put(_ item: Item) {
        condition.lock()
        items.append(item)
        unfinishedTasks += 1
        condition.broadcast()
        condition.unlock()
    }

    /// The next item; waits at most `timeout` seconds (nil: forever).
    func get(timeout: TimeInterval? = nil) -> Item? {
        condition.lock()
        defer { condition.unlock() }
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        while head >= items.count {
            if let deadline {
                if !condition.wait(until: deadline) && head >= items.count { return nil }
            } else {
                condition.wait()
            }
        }
        return takeLocked()
    }

    /// The next item without waiting.
    func getNow() -> Item? {
        condition.lock()
        defer { condition.unlock() }
        return head < items.count ? takeLocked() : nil
    }

    private func takeLocked() -> Item {
        let item = items[head]
        head += 1
        if head > 64 && head * 2 > items.count {
            items.removeFirst(head)
            head = 0
        }
        return item
    }

    func taskDone() {
        condition.lock()
        unfinishedTasks = max(0, unfinishedTasks - 1)
        condition.broadcast()
        condition.unlock()
    }

    /// Waits until every item put so far has been taken and finished.
    func join() {
        condition.lock()
        while unfinishedTasks > 0 { condition.wait() }
        condition.unlock()
    }

    var count: Int {
        condition.lock()
        defer { condition.unlock() }
        return items.count - head
    }

    var isEmpty: Bool { count == 0 }
}

/// The dictation log: `service.log` in the app's data directory (512 KB, two older
/// files kept), like the Python service's. It never receives transcripts or vocabulary.
final class DictationLog: @unchecked Sendable {
    enum Level: String { case debug = "DEBUG", info = "INFO", warning = "WARNING", error = "ERROR" }

    nonisolated(unsafe) static var shared = DictationLog(file: nil)

    private let lock = NSLock()
    private let file: URL?
    private let limit: Int
    private var handle: FileHandle?
    private var written = 0
    private let system = Logger(subsystem: "com.localvoice.app", category: "dictation")
    /// Tests capture lines here.
    var sink: ((Level, String) -> Void)?

    init(file: URL?, limit: Int = 512_000) {
        self.file = file
        self.limit = limit
    }

    func debug(_ message: String) { write(.debug, message) }
    func info(_ message: String) { write(.info, message) }
    func warning(_ message: String) { write(.warning, message) }
    func error(_ message: String) { write(.error, message) }

    func write(_ level: Level, _ message: String) {
        sink?(level, message)
        if level != .debug { system.log("\(level.rawValue, privacy: .public) \(message, privacy: .public)") }
        guard let file, level != .debug else { return }
        lock.lock()
        defer { lock.unlock() }
        if handle == nil { open(file) }
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current,
                                                formatOptions: [.withInternetDateTime, .withFractionalSeconds])
        let line = Data("\(stamp) \(level.rawValue) \(message)\n".utf8)
        if written + line.count > limit { rotate(file) }
        handle?.write(line)
        written += line.count
    }

    private func open(_ file: URL) {
        let manager = FileManager.default
        if !manager.fileExists(atPath: file.path) {
            manager.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        handle = try? FileHandle(forWritingTo: file)
        written = Int((try? handle?.seekToEnd()) ?? 0)
    }

    private func rotate(_ file: URL) {
        try? handle?.close()
        handle = nil
        let manager = FileManager.default
        let one = file.appendingPathExtension("1"), two = file.appendingPathExtension("2")
        try? manager.removeItem(at: two)
        try? manager.moveItem(at: one, to: two)
        try? manager.moveItem(at: file, to: one)
        open(file)
    }
}

var dictationLog: DictationLog { DictationLog.shared }

/// Root mean square of a block of samples.
func rootMeanSquare(_ samples: [Float]) -> Float {
    guard !samples.isEmpty else { return 0 }
    var sum: Float = 0
    for sample in samples { sum += sample * sample }
    return (sum / Float(samples.count)).squareRoot()
}
