import Foundation
import HoboControl
import Synchronization

/// Runs a host tool, passing on what it prints as it prints it, for a request whose client is
/// watching (`simctl spawn` for `hobo exec` in a simulator, `adb shell` in an Android emulator).
/// Cancelling the task ends the tool with SIGTERM, which `simctl` passes on to what it spawned, and
/// which closes `adb`'s connection, ending what it ran.
enum StreamedProcess {
    /// How long after the tool exits its output is still read: something it left running may hold
    /// the pipes open for good, and what that writes from then on is dropped, as `hobo exec` says.
    static let drainTimeout: Duration = .seconds(2)

    /// Returns the tool's exit status: 128 + the signal if one ended it, as a shell reports it.
    /// `input` writes the tool's stdin, on a thread of its own, and has returned by the time this
    /// does; what it throws is dropped, since a tool that stops reading says why itself.
    static func run(
        _ executable: String, _ arguments: [String], environment: [String: String] = [:],
        input: (@Sendable (FileHandle) throws -> Void)? = nil,
        onOutput: @escaping @Sendable (GuestStream, Data) -> Void
    ) async throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, added in added }
        let stdin = input.map { _ in Pipe() }
        process.standardInput = stdin ?? FileHandle.nullDevice
        let fed = DispatchSemaphore(value: 0)
        let pipes = [(GuestStream.stdout, Pipe()), (GuestStream.stderr, Pipe())]
        process.standardOutput = pipes[0].1
        process.standardError = pipes[1].1
        // One signal from each pipe at its end of file.
        let drained = DispatchSemaphore(value: 0)
        for (stream, pipe) in pipes {
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    drained.signal()
                } else {
                    onOutput(stream, data)
                }
            }
        }
        let runner = Mutex(process)
        return try await withTaskCancellationHandler {
            // The exit is awaited through the handler, never `waitUntilExit`, which can block for
            // good on a thread other than the one that launched the process.
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, any Error>) in
                process.terminationHandler = { process in
                    let deadline = DispatchTime.now() + .milliseconds(Int(drainTimeout.components.seconds * 1000))
                    for _ in pipes { _ = drained.wait(timeout: deadline) }
                    for (_, pipe) in pipes { pipe.fileHandleForReading.readabilityHandler = nil }
                    if input != nil { fed.wait() }
                    let status = process.terminationStatus
                    continuation.resume(returning: process.terminationReason == .uncaughtSignal ? 128 + status : status)
                }
                do {
                    try runner.withLock { process in
                        try process.run()
                        // A cancel that came before the run found nothing to end.
                        if Task.isCancelled { process.terminate() }
                    }
                    if let input, let handle = stdin?.fileHandleForWriting {
                        // A tool that has stopped reading makes a write fail rather than kill this process.
                        _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
                        Thread.detachNewThread {
                            try? input(handle)
                            try? handle.close()
                            fed.signal()
                        }
                    }
                } catch {
                    for (_, pipe) in pipes { pipe.fileHandleForReading.readabilityHandler = nil }
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            runner.withLock { if $0.isRunning { $0.terminate() } }
        }
    }
}
