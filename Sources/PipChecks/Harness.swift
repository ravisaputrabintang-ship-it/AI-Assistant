// A tiny assertion harness. `swift test` doesn't work with the Command Line
// Tools alone (PLAN.md R13), so the checks run as `swift run PipChecks`.
import Foundation

enum Harness {
    static var total = 0
    static var failed = 0
    static var suite = ""

    static func run(_ name: String, _ body: () throws -> Void) {
        suite = name
        do {
            try body()
        } catch {
            failed += 1
            total += 1
            print("FAIL [\(name)] threw: \(error)")
        }
    }

    static func finish() -> Never {
        print("\(total) checks, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}

/// Runs an async body to completion from the sync top-level code. The Task runs on the
/// cooperative pool while the main thread waits, so the body must not need the main actor.
func runBlocking<T>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
    let semaphore = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var result: Result<T, Error>?
    Task {
        do { result = .success(try await body()) } catch { result = .failure(error) }
        semaphore.signal()
    }
    semaphore.wait()
    return try result!.get()
}

func expect(_ condition: Bool, _ name: String, file: StaticString = #fileID, line: UInt = #line) {
    Harness.total += 1
    if !condition {
        Harness.failed += 1
        print("FAIL [\(Harness.suite)] \(name) (\(file):\(line))")
    }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ name: String,
                               file: StaticString = #fileID, line: UInt = #line) {
    Harness.total += 1
    if actual != expected {
        Harness.failed += 1
        print("FAIL [\(Harness.suite)] \(name): got \(actual), expected \(expected) (\(file):\(line))")
    }
}

func expectNear(_ actual: Double, _ expected: Double, tol: Double, _ name: String,
                file: StaticString = #fileID, line: UInt = #line) {
    Harness.total += 1
    if abs(actual - expected) > tol {
        Harness.failed += 1
        print("FAIL [\(Harness.suite)] \(name): got \(actual), expected \(expected) ± \(tol) (\(file):\(line))")
    }
}
