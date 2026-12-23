import Synchronization
import Testing

/// Makes a suite wait until no other suite with this trait runs. Swift Testing starts every suite at
/// once, and `.serialized` orders only the tests inside one, so without it a macOS, a Windows and a
/// Linux guest, an emulator and a simulator all run together, which takes more than the 16 GB of
/// memory a Mac may have: it swaps, and tests time out. Every suite that boots a guest has it, and
/// those that boot none run alongside. The wait is over before the suite's first test starts, so it
/// doesn't count towards a test's time limit.
struct OneGuestAtATime: SuiteTrait, TestScoping {
    /// The turn the suites share; a test of the trait has its own.
    var turn = Turn.shared

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try await turn.run(function)
    }

    /// Runs one function at a time, in the order they came.
    final class Turn: Sendable {
        static let shared = Turn()

        private struct State {
            var taken = false
            var waiting: [CheckedContinuation<Void, Never>] = []
        }

        private let state = Mutex(State())

        func run(_ function: @Sendable () async throws -> Void) async throws {
            await withCheckedContinuation { continuation in
                let free = state.withLock { state in
                    if state.taken {
                        state.waiting.append(continuation)
                        return false
                    }
                    state.taken = true
                    return true
                }
                if free { continuation.resume() }
            }
            defer {
                let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
                    if state.waiting.isEmpty {
                        state.taken = false
                        return nil
                    }
                    return state.waiting.removeFirst()
                }
                next?.resume()
            }
            try await function()
        }
    }
}

extension Trait where Self == OneGuestAtATime {
    static var oneGuestAtATime: Self { Self() }
}
