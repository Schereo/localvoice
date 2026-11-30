import Darwin
import Foundation

// Shared by the pipeline test executables scripts/check.sh compiles: a named list of
// tests, each a throwing closure, with one line per test and a count at the end.

struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

func expect(_ condition: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String,
            file: String = #fileID, line: Int = #line) throws {
    if try !condition() {
        throw TestFailure(description: "\(file):\(line): \(message())")
    }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String = "",
                               file: String = #fileID, line: Int = #line) throws {
    if actual != expected {
        throw TestFailure(description: "\(file):\(line): \(message) expected \(expected), got \(actual)")
    }
}

/// Polls `condition` (with the main run loop turning) until it holds or `timeout` passes.
@discardableResult
func eventually(_ timeout: TimeInterval = 3, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline { return false }
        if Thread.isMainThread {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        } else {
            usleep(5_000)
        }
    }
    return true
}

func runSuite(_ name: String, _ tests: [(String, () throws -> Void)]) -> Never {
    var failures = 0
    for (title, test) in tests {
        do {
            try test()
            print("ok - \(title)")
        } catch {
            failures += 1
            print("FAIL - \(title): \(error)")
        }
    }
    if failures > 0 {
        print("\(failures) of \(tests.count) \(name) tests failed")
        exit(1)
    }
    print("\(tests.count) \(name) tests passed")
    exit(0)
}

/// A fresh scratch directory under LOCALVOICE_TEST_SCRATCH (check.sh: its build directory).
func scratchDirectory(_ label: String) -> URL {
    let base = ProcessInfo.processInfo.environment["LOCALVOICE_TEST_SCRATCH"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.temporaryDirectory
    let url = base.appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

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
