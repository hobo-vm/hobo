import Foundation
import Testing
@testable import HoboVM

/// Every ssh and scp to a guest goes through `DisclaimedProcess`, and so do an Android emulator and
/// its adb server (`HostChild`). Needs no VM, so it runs without HOBO_INTEGRATION.
@Suite struct DisclaimedProcessTests {
    @Test func reportsTheExitStatus() async throws {
        let process = try DisclaimedProcess.spawn("/bin/sh", ["-c", "exit 7"])
        #expect(await process.waitForExit() == 7)
    }

    @Test func reportsAKillingSignalAsAShellDoes() async throws {
        let process = try DisclaimedProcess.spawn("/bin/sh", ["-c", "kill -TERM $$"])
        #expect(await process.waitForExit() == 128 + SIGTERM)
    }

    @Test func terminateStopsTheChild() async throws {
        let process = try DisclaimedProcess.spawn("/bin/sleep", ["60"])
        process.terminate()
        #expect(await process.waitForExit() == 128 + SIGTERM)
    }

    @Test func sendsOutputToTheGivenDescriptorsWithTheGivenEnvironment() async throws {
        let stdout = Pipe(), stderr = Pipe()
        let process = try DisclaimedProcess.spawn(
            "/bin/sh", ["-c", #"printf '%s' "$GREETING"; printf oops >&2"#], environment: ["GREETING": "hi"],
            stdout: .fileDescriptor(stdout.fileHandleForWriting.fileDescriptor),
            stderr: .fileDescriptor(stderr.fileHandleForWriting.fileDescriptor)
        )
        try stdout.fileHandleForWriting.close()
        try stderr.fileHandleForWriting.close()
        #expect(await process.waitForExit() == 0)
        #expect(String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == "hi")
        #expect(String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == "oops")
    }

    @Test func stdinIsEmptyByDefault() async throws {
        let process = try DisclaimedProcess.spawn("/bin/sh", ["-c", #"test -z "$(cat)""#])
        #expect(await process.waitForExit() == 0)
    }

    @Test func aMissingExecutableThrows() {
        #expect(throws: VMError.self) { try DisclaimedProcess.spawn("/nonexistent/hobo-test", []) }
    }

    @Test func theChildIsResponsibleForItself() async throws {
        typealias ResponsiblePID = @convention(c) (pid_t) -> pid_t
        let symbol = try #require(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid"))
        let responsible = unsafeBitCast(symbol, to: ResponsiblePID.self)
        let process = try DisclaimedProcess.spawn("/bin/sleep", ["60"])
        #expect(responsible(process.pid) == process.pid)
        process.terminate()
        _ = await process.waitForExit()
    }

    /// launchd kills the rest of a job's process group with it, and an emulator is to outlive a hobo
    /// process that is killed.
    @Test func aHostChildLeadsAProcessGroupOfItsOwn() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "hobo-child-\(UUID().uuidString)")
        #expect(FileManager.default.createFile(atPath: file.path, contents: nil))
        defer { try? FileManager.default.removeItem(at: file) }
        let log = try FileHandle(forWritingTo: file)
        let child = try HostChild(URL(filePath: "/bin/sh"), ["-c", "echo $$; ps -o pgid= -p $$"], environment: [:], log: log)
        try log.close()
        let deadline = Date.now.addingTimeInterval(10)
        while child.exitStatus == nil, Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(child.exitStatus == 0)
        let ids = try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isWhitespace)
        #expect(ids.count == 2 && ids.first == ids.last, "\(ids)")
    }

    @Test func aHostChildLogsItsOutputAndReportsItsExit() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "hobo-child-\(UUID().uuidString)")
        #expect(FileManager.default.createFile(atPath: file.path, contents: nil))
        defer { try? FileManager.default.removeItem(at: file) }
        let log = try FileHandle(forWritingTo: file)
        let child = try HostChild(
            URL(filePath: "/bin/sh"), ["-c", #"echo "$GREETING"; echo oops >&2; exit 7"#], environment: ["GREETING": "hi"], log: log
        )
        try log.close()
        let deadline = Date.now.addingTimeInterval(10)
        while child.exitStatus == nil, Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(child.exitStatus == 7)
        #expect(try String(contentsOf: file, encoding: .utf8) == "hi\noops\n")
    }
}
