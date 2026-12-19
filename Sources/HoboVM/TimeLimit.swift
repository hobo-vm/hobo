import Foundation

/// Runs `body` for at most `limit` of the host's awake time, then throws `VMError.timedOut(what)`.
/// `body` is cancelled at the limit but not waited for: a vsock connection VZ never completes
/// ignores its task's cancellation, and is what this is for. If it does finish later, its result is
/// dropped. Cancelling the caller throws `CancellationError` without waiting for `body` either.
func withTimeLimit<T: Sendable>(
    _ limit: Duration, _ what: String, _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    let (results, result) = AsyncThrowingStream<T, any Error>.makeStream()
    let work = Task {
        do {
            result.yield(try await body())
            result.finish()
        } catch {
            result.finish(throwing: error)
        }
    }
    let timer = Task {
        try await Task.sleep(for: limit, clock: .suspending)
        result.finish(throwing: VMError.timedOut(what))
    }
    defer {
        work.cancel()
        timer.cancel()
    }
    for try await value in results { return value }
    throw CancellationError()
}
