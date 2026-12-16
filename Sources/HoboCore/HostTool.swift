import Foundation
import Synchronization

/// Runs a tool of the host's to completion (`simctl`, `adb`).
public enum HostTool {
    /// What a run left: its exit status, its stdout, and its stderr as text.
    public struct Output: Sendable {
        public var status: Int32
        public var stdout: Data
        public var stderr: String

        public init(status: Int32, stdout: Data = Data(), stderr: String = "") {
            self.status = status
            self.stdout = stdout
            self.stderr = stderr
        }

        public var text: String { String(decoding: stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// Runs the tool at `executable` with `environment` added to this process's own. One still
    /// running after `timeout` seconds is ended, and leaves the status of the signal that ended it.
    public static func run(
        _ executable: String, _ arguments: [String], environment: [String: String] = [:], timeout: TimeInterval? = nil
    ) throws -> Output {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, added in added }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let pid = process.processIdentifier
        // Cancelled before the process is reaped below, so the signal can't go to another's PID.
        let expiry = DispatchWorkItem { kill(pid, SIGKILL) }
        if let timeout { DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: expiry) }
        // stderr on a thread of its own, so a tool that fills one pipe can't block on the other.
        let errors = Mutex(Data())
        let collected = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let data = err.fileHandleForReading.readDataToEndOfFile()
            errors.withLock { $0 = data }
            collected.signal()
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        collected.wait()
        expiry.cancel()
        process.waitUntilExit()
        return Output(status: process.terminationStatus, stdout: data, stderr: String(decoding: errors.withLock { $0 }, as: UTF8.self))
    }
}
