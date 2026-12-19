import Foundation
import Testing
@testable import HoboCore

/// `Recipe.desktopInstallScript`, run by sh with stand-ins for apt-get and `sleep`.
@Suite struct DesktopInstallTests {
    /// A snap download that breaks (#124) is tried again rather than ending the create.
    @Test func aFailedInstallIsTriedAgain() throws {
        let result = try install(aptGet: "[ $(wc -l < \"$TRIES\") -ge 3 ]")
        #expect(result.status == 0)
        #expect(result.output.hasSuffix("starting try 3 of 3\ndone\n"), "\(result.output)")
        #expect(result.tries.count == 3)
    }

    @Test func anInstallThatWorksRunsOnce() throws {
        let result = try install(aptGet: "true")
        #expect(result.status == 0)
        #expect(result.output == "done\n")
        #expect(result.tries.count == 1)
    }

    /// One that never works ends the step, so that create fails.
    @Test func anInstallThatKeepsFailingEndsTheStep() throws {
        let result = try install(aptGet: "return 100")
        #expect(result.status == 1)
        #expect(result.output.contains("could not be installed in 3 tries"))
        #expect(!result.output.contains("done"))
        #expect(result.tries.count == 3)
    }

    /// The desktop only recommends firefox, so a second try installs it only when it is named.
    @Test func everyTryNamesFirefox() throws {
        let tries = try install(aptGet: "return 100").tries
        #expect(tries.allSatisfy { $0.split(separator: " ").contains("firefox") })
    }

    @Test func theDesktopStepInstallsWithRetries() {
        #expect(Recipe.desktopScript.contains(Recipe.desktopInstallScript))
    }

    private func install(aptGet: String) throws -> (status: Int32, output: String, tries: [String]) {
        let tries = FileManager.default.temporaryDirectory.appending(path: "hobo-apt-\(UUID().uuidString)")
        try Data().write(to: tries)
        defer { try? FileManager.default.removeItem(at: tries) }
        let sh = Process()
        sh.executableURL = URL(filePath: "/bin/sh")
        sh.arguments = ["-c", """
            set -eu
            TRIES='\(tries.path)'
            fake_apt_get() {
              echo "$*" >> "$TRIES"
              \(aptGet)
            }
            alias apt-get=fake_apt_get
            sleep() { :; }
            \(Recipe.desktopInstallScript)
            echo done
            """]
        let pipe = Pipe()
        sh.standardOutput = pipe
        sh.standardError = pipe
        try sh.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        sh.waitUntilExit()
        let lines = try String(contentsOf: tries, encoding: .utf8).split(separator: "\n").map(String.init)
        return (sh.terminationStatus, output, lines)
    }
}
