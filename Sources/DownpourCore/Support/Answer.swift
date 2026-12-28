import Foundation

/// Passes on whichever result comes first: a download can finish at the very moment it is cancelled.
final class Answer<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<Value, Error>?
    private var early: Result<Value, Error>?

    func wait(_ c: CheckedContinuation<Value, Error>) {
        let known = lock.withLock { () -> Result<Value, Error>? in if early == nil { waiting = c }; return early }
        if let known { c.resume(with: known) }
    }

    func give(_ result: Result<Value, Error>) {
        let c = lock.withLock { () -> CheckedContinuation<Value, Error>? in
            guard early == nil else { return nil }
            early = result
            defer { waiting = nil }
            return waiting
        }
        c?.resume(with: result)
    }
}

/// Work that several can wait for. Whoever is cancelled leaves at once, and the others keep waiting. The work itself
/// only stops when nobody is left.
final class SharedWork<Value: Sendable>: @unchecked Sendable {
    private let task: Task<Value, Error>
    private let lock = NSLock()
    private var waiting = 0

    init(_ body: @escaping @Sendable () async throws -> Value) { task = Task { try await body() } }

    func value() async throws -> Value {
        lock.withLock { waiting += 1 }
        let answer = Answer<Value>()
        defer { if lock.withLock({ waiting -= 1; return waiting == 0 }) { task.cancel() } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                answer.wait(c)
                Task { answer.give(await task.result) }
            }
        } onCancel: { answer.give(.failure(CancellationError())) }
    }
}
