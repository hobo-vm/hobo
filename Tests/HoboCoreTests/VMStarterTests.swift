import Darwin
import Foundation
import Testing
@testable import HoboCore

struct VMStarterTests {
    @Test func theCurrentStarterIsThisProcesssParentAndDirectory() {
        let starter = VMStarter.current()
        #expect(starter.pid == getppid())
        #expect(starter.directory == FileManager.default.currentDirectoryPath)
    }

    @Test func readsAProcesssArguments() throws {
        let arguments = try #require(VMStarter.arguments(of: getpid()))
        #expect(arguments == CommandLine.arguments)
    }

    @Test func aProcessThatIsGoneHasNoArguments() {
        #expect(VMStarter.arguments(of: 999_999) == nil)
    }

    private func procArgs(argc: Int32, _ strings: [String], padding: Int = 3) -> [UInt8] {
        var buffer = withUnsafeBytes(of: argc) { Array($0) }
        buffer += Array("/bin/bash".utf8) + [UInt8](repeating: 0, count: padding)
        for string in strings { buffer += Array(string.utf8) + [0] }
        return buffer
    }

    @Test func parsesProcArgsAndLeavesTheEnvironmentOut() {
        let buffer = procArgs(argc: 3, ["bash", "run.sh", "two words", "HOME=/Users/x", "PATH=/bin"])
        #expect(VMStarter.parseProcArgs(buffer) == ["bash", "run.sh", "two words"])
    }

    @Test func refusesTruncatedOrEmptyProcArgs() {
        #expect(VMStarter.parseProcArgs(procArgs(argc: 3, ["bash", "run.sh"])) == nil)
        #expect(VMStarter.parseProcArgs(procArgs(argc: 0, [])) == nil)
        #expect(VMStarter.parseProcArgs([1, 0]) == nil)
    }

    @Test func theArgumentRoundTrips() throws {
        let starter = VMStarter(pid: 42, command: "make 'vm test'", directory: "/src/a b", at: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(try VMStarter(argument: starter.argument) == starter)
        let unread = VMStarter(pid: 42, command: nil, directory: "/", at: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(try VMStarter(argument: unread.argument) == unread)
    }

    @Test func textShortensHomeAndGivesTheDateOnlyIfNotToday() {
        let now = Date.now
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let today = VMStarter(pid: 7, command: "make vm-test", directory: home + "/src/app", at: now)
        let time = now.formatted(date: .omitted, time: .shortened)
        #expect(today.text(now: now) == "started by 7 make vm-test, in ~/src/app, \(time)")
        let earlier = now.addingTimeInterval(-3 * 86400)
        let unread = VMStarter(pid: 7, command: nil, directory: "/tmp", at: earlier)
        #expect(unread.text(now: now)
            == "started by 7, in /tmp, \(earlier.formatted(date: .abbreviated, time: .shortened))")
    }

    /// Make hands `sh -c` a recipe's continued lines as one argument, newlines and all.
    @Test func textKeepsAMultilineCommandOnOneLine() {
        let now = Date.now
        let starter = VMStarter(pid: 7, command: "/bin/sh -c 'hobo start dev \\\n\t--gui'", directory: "/src/a\nb", at: now)
        let text = starter.text(now: now)
        #expect(!text.contains("\n") && !text.contains("\t"))
        #expect(text.hasPrefix(#"started by 7 /bin/sh -c 'hobo start dev \\n\t--gui', in /src/a\nb, "#))
    }
}
