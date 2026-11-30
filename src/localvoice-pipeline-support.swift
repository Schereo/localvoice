import Darwin
import Foundation
import OSLog

// Small pieces the dictation pipeline shares: a work queue with the join semantics of
// Python's queue.Queue (the transcription worker and the stop path rely on them), and
// the dictation log.

/// Every model takes mono float32 PCM at 16 kHz.
let dictationSampleRate = 16_000

/// A FIFO with task accounting: every item taken with `get` is finished with `taskDone`,
/// and `join` waits until nothing is queued or being worked on. A closed queue takes no
/// more items; its waiters wake.
final class JobQueue<Item>: @unchecked Sendable {
    private let condition = NSCondition()
    // A taken slot is emptied at once, so a finished job's audio is not kept until the
    // array is compacted.
    private var items: [Item?] = []
    private var head = 0
    private var unfinished = 0
    private var closed = false

    /// Items queued or being worked on.
    var unfinishedTasks: Int {
        condition.lock()
        defer { condition.unlock() }
        return unfinished
    }

    /// Queues the item; false (and nothing queued) once the queue is closed.
    @discardableResult
    func put(_ item: Item) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return putLocked(item)
    }

    /// Queues the item only while nothing is queued or being worked on, in one step: a
    /// job put by someone else in between wins.
    @discardableResult
    func putIfIdle(_ item: Item) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard unfinished == 0 else { return false }
        return putLocked(item)
    }

    private func putLocked(_ item: Item) -> Bool {
        guard !closed else { return false }
        items.append(item)
        unfinished += 1
        condition.broadcast()
        return true
    }

    /// The next item; waits at most `timeout` seconds (nil: forever). Nil after the
    /// timeout, and at once when the queue is closed and empty.
    func get(timeout: TimeInterval? = nil) -> Item? {
        condition.lock()
        defer { condition.unlock() }
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        while head >= items.count {
            if closed { return nil }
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

    private func takeLocked() -> Item? {
        let item = items[head]
        items[head] = nil
        head += 1
        if head > 64 && head * 2 > items.count {
            items.removeFirst(head)
            head = 0
        }
        return item
    }

    func taskDone() {
        condition.lock()
        unfinished = max(0, unfinished - 1)
        condition.broadcast()
        condition.unlock()
    }

    /// Waits until every item put so far has been taken and finished, or the queue was
    /// closed with its items dropped.
    func join() {
        condition.lock()
        while unfinished > 0 && !(closed && dropped) { condition.wait() }
        condition.unlock()
    }

    /// Like `join`, for at most `timeout` seconds; false if work was still left then.
    @discardableResult
    func join(timeout: TimeInterval) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while unfinished > 0 && !(closed && dropped) {
            if !condition.wait(until: deadline) { return unfinished == 0 || (closed && dropped) }
        }
        return true
    }

    private var dropped = false

    /// Ends the queue: nothing more is accepted. With `dropping`, what is still queued is
    /// thrown away and `join` returns at once, also for a job that never finishes;
    /// without, the queued items are still handed out and `get` returns nil after them.
    func close(dropping: Bool) {
        condition.lock()
        closed = true
        if dropping {
            dropped = true
            unfinished -= items.count - head
            items.removeAll()
            head = 0
        }
        condition.broadcast()
        condition.unlock()
    }

    var isClosed: Bool {
        condition.lock()
        defer { condition.unlock() }
        return closed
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
    var sink: (@Sendable (Level, String) -> Void)?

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

/// A value shared with callbacks that run on other threads.
final class Shared<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    func mutate<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&stored) } }
}

/// Root mean square of a block of samples.
func rootMeanSquare(_ samples: [Float]) -> Float {
    guard !samples.isEmpty else { return 0 }
    var sum: Float = 0
    for sample in samples { sum += sample * sample }
    return (sum / Float(samples.count)).squareRoot()
}

/// A helper process (the engine, the microphone) started with posix_spawn: only the
/// pipes it is given are inherited, signals the app ignores are reset for it, and it is
/// reaped here, never by a run loop.
final class ChildProcess: @unchecked Sendable {
    enum SpawnError: Error, CustomStringConvertible {
        case failed(String, Int32)
        var description: String {
            switch self {
            case let .failed(path, code): "could not start \((path as NSString).lastPathComponent) (errno \(code))"
            }
        }
    }

    let pid: pid_t
    /// Our ends of the pipes, or -1.
    let input: Int32
    let output: Int32
    let errorOutput: Int32
    private let lock = NSLock()
    private var status: Int32?
    private var open: Set<Int32> = []

    private init(pid: pid_t, input: Int32, output: Int32, errorOutput: Int32) {
        self.pid = pid
        self.input = input
        self.output = output
        self.errorOutput = errorOutput
        open = Set([input, output, errorOutput].filter { $0 >= 0 })
    }

    static func spawn(_ path: String, _ arguments: [String],
                      input: Bool = true, output: Bool = true, errorOutput: Bool = false) throws -> ChildProcess {
        var pipes: [(Int32, Int32)] = []
        func makePipe() throws -> (Int32, Int32) {
            var fds: [Int32] = [-1, -1]
            guard pipe(&fds) == 0 else { throw SpawnError.failed(path, errno) }
            for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
            pipes.append((fds[0], fds[1]))
            return (fds[0], fds[1])
        }
        func closeAll() { for (a, b) in pipes { Darwin.close(a); Darwin.close(b) } }
        let stdinPipe = input ? try makePipe() : nil
        let stdoutPipe = output ? try makePipe() : nil
        let stderrPipe = errorOutput ? try makePipe() : nil

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        if let stdinPipe { posix_spawn_file_actions_adddup2(&actions, stdinPipe.0, 0) }
        else { posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) }
        if let stdoutPipe { posix_spawn_file_actions_adddup2(&actions, stdoutPipe.1, 1) }
        else { posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0) }
        if let stderrPipe { posix_spawn_file_actions_adddup2(&actions, stderrPipe.1, 2) }
        else { posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0) }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Nothing but 0, 1 and 2 crosses into the child (not the app's locks or sockets),
        // and the signals the app ignores or blocks work normally there.
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for number in [SIGPIPE, SIGTERM, SIGINT, SIGHUP] { sigaddset(&defaults, number) }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        let argv = ([path] + arguments).map { strdup($0) } + [nil]
        defer { for pointer in argv { free(pointer) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, path, &actions, &attributes, argv, environ)
        guard result == 0 else {
            closeAll()
            throw SpawnError.failed(path, result)
        }
        // Keep our ends; close the child's.
        if let stdinPipe { Darwin.close(stdinPipe.0) }
        if let stdoutPipe { Darwin.close(stdoutPipe.1) }
        if let stderrPipe { Darwin.close(stderrPipe.1) }
        if let stdinPipe {
            // A write to a helper that died must fail, not kill the app with SIGPIPE.
            _ = fcntl(stdinPipe.1, F_SETNOSIGPIPE, 1)
        }
        return ChildProcess(pid: pid, input: stdinPipe?.1 ?? -1, output: stdoutPipe?.0 ?? -1,
                            errorOutput: stderrPipe?.0 ?? -1)
    }

    /// Whether the child still runs; reaps it once it has exited.
    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return reapLocked(block: false) == nil
    }

    var exitStatus: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return reapLocked(block: false)
    }

    private func reapLocked(block: Bool) -> Int32? {
        if let status { return status }
        var raw: Int32 = 0
        let result = waitpid(pid, &raw, block ? 0 : WNOHANG)
        if result == pid || (result < 0 && errno == ECHILD) {
            status = raw
            return raw
        }
        return nil
    }

    /// Waits up to `timeout` for the child to exit; true once it has.
    @discardableResult
    func wait(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while isRunning {
            if Date() > deadline { return false }
            usleep(2_000)
        }
        return true
    }

    /// SIGTERM, then SIGKILL after `grace` seconds; reaped either way. Closes the pipes.
    func terminate(grace: TimeInterval = 1) {
        if isRunning {
            Darwin.kill(pid, SIGTERM)
            if !wait(timeout: grace) {
                Darwin.kill(pid, SIGKILL)
                wait(timeout: 2)
            }
        }
        closePipes()
    }

    /// SIGTERM, without waiting and without touching the pipes: wakes a thread that is
    /// reading from or writing to the child, which then cleans up itself.
    func interrupt() {
        if isRunning { Darwin.kill(pid, SIGTERM) }
    }

    /// SIGKILL: the kernel releases whatever the child held (the microphone) at once.
    /// `closing: false` leaves the pipes to the threads reading them, which close their
    /// own end at EOF (a descriptor closed under a reader could be reused meanwhile).
    func kill(closing: Bool = true) {
        if isRunning {
            Darwin.kill(pid, SIGKILL)
            wait(timeout: 2)
        }
        if closing { closePipes() } else { close(input) }
    }

    func closePipes() {
        for fd in [input, output, errorOutput] { close(fd) }
    }

    /// Closes one of the pipes once.
    func close(_ fd: Int32) {
        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0, open.remove(fd) != nil else { return }
        Darwin.close(fd)
    }

    /// Writes everything or throws; `deadline` bounds a helper that stopped reading.
    func writeAll(_ data: Data, deadline: Date) throws {
        try data.withUnsafeBytes { raw in
            guard var pointer = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                try Self.waitFor(input, events: Int16(POLLOUT), deadline: deadline)
                let written = Darwin.write(input, pointer, min(remaining, 65_536))
                if written < 0 {
                    if errno == EAGAIN || errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                pointer += written
                remaining -= written
            }
        }
    }

    struct Timeout: Error {}

    static func waitFor(_ fd: Int32, events: Int16, deadline: Date) throws {
        while true {
            let milliseconds = Int32(max(0, min(Double(Int32.max), deadline.timeIntervalSinceNow * 1000)))
            var entry = pollfd(fd: fd, events: events, revents: 0)
            let ready = poll(&entry, 1, milliseconds)
            if ready > 0 { return }
            if ready < 0 && errno == EINTR { continue }
            if ready == 0 { throw Timeout() }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
