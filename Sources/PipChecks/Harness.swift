// Fast deterministic assertion harness (`swift run PipChecks`), Swift 6 strict concurrency safe.
import Foundation
import os

enum Harness {
    private struct State: Sendable {
        var total = 0
        var failed = 0
        var suite = ""
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func run(_ name: String, _ body: () throws -> Void) {
        state.withLock { $0.suite = name }
        do {
            try body()
        } catch {
            state.withLock {
                $0.failed += 1
                $0.total += 1
            }
            print("FAIL [\(name)] threw: \(error)")
        }
    }

    static func record(passed: Bool, failureMessage: @autoclosure () -> String) {
        let suite = state.withLock { s -> String in
            s.total += 1
            if !passed { s.failed += 1 }
            return s.suite
        }
        if !passed {
            print("FAIL [\(suite)] \(failureMessage())")
        }
    }

    static func finish() -> Never {
        let (total, failed) = state.withLock { ($0.total, $0.failed) }
        print("\(total) checks, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}

/// Runs an async body to completion from the sync top-level code (must not require `@MainActor`).
func runBlocking<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
    let semaphore = DispatchSemaphore(value: 0)
    let box = OSAllocatedUnfairLock<Result<T, Error>?>(initialState: nil)
    Task {
        let res: Result<T, Error>
        do { res = .success(try await body()) } catch { res = .failure(error) }
        box.withLock { $0 = res }
        semaphore.signal()
    }
    semaphore.wait()
    return try box.withLock { $0! }.get()
}

/// Runs a `@MainActor` async body to completion from top-level main-thread code by pumping `RunLoop.main`.
func runMainActorBlocking<T: Sendable>(_ body: @escaping @MainActor () async throws -> T) throws -> T {
    let done = OSAllocatedUnfairLock(initialState: false)
    let box = OSAllocatedUnfairLock<Result<T, Error>?>(initialState: nil)
    Task { @MainActor in
        let res: Result<T, Error>
        do { res = .success(try await body()) } catch { res = .failure(error) }
        box.withLock { $0 = res }
        done.withLock { $0 = true }
    }
    while !done.withLock({ $0 }) {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.002))
    }
    return try box.withLock { $0! }.get()
}

func expect(_ condition: Bool, _ name: String, file: StaticString = #fileID, line: UInt = #line) {
    Harness.record(passed: condition, failureMessage: "\(name) (\(file):\(line))")
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ name: String,
                               file: StaticString = #fileID, line: UInt = #line) {
    Harness.record(passed: actual == expected,
                   failureMessage: "\(name): got \(actual), expected \(expected) (\(file):\(line))")
}

func expectNear(_ actual: Double, _ expected: Double, tol: Double, _ name: String,
                file: StaticString = #fileID, line: UInt = #line) {
    Harness.record(passed: abs(actual - expected) <= tol,
                   failureMessage: "\(name): got \(actual), expected \(expected) ± \(tol) (\(file):\(line))")
}
