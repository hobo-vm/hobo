import Foundation
import HoboControl
import HoboCore
import Synchronization
import Testing
@testable import HoboVM

/// A failed provision step's error carries the end of its output, which in a create can be
/// thousands of lines above the error. Needs no VM: the guest is a stub that prints and fails.
@Suite struct ProvisioningTests {
    /// Uploads succeed; the step's command prints `output` to stdout and exits with `status`.
    struct FailingShell: GuestShell {
        var output: String
        var status: Int32

        func run(_ command: String, quiet: Bool) async throws -> Int32 { 0 }
        func stream(_ command: String, onOutput: @escaping @Sendable (GuestStream, Data) -> Void) async throws -> Int32 {
            onOutput(.stdout, Data(output.utf8))
            return status
        }
        func copy(_ copy: GuestCopy, onOutput: @escaping @Sendable (GuestStream, Data) -> Void) async throws -> Int32 { 0 }
        func upload(_ local: URL, to remote: String) async throws {}
        func waitUntilReachable(timeout: Duration) async throws {}
    }

    @Test func aFailedStepsErrorEndsWithItsLastLines() async throws {
        let recipe = try Recipe.parse("""
        [source]
        ipsw = "latest"
        [[provision]]
        type = "shell"
        inline = "snap install foo"
        """, directory: URL(filePath: "/recipes"))
        let noise = (1...5000).map { "line \($0)\n" }.joined()
        let shell = FailingShell(output: noise + "Downloading 10%\r50%\r\n\nerror: snap store timed out\n", status: 100)
        do {
            try await Provisioning.run(recipe, shell: shell, log: { _ in }, onOutput: { _, _ in })
            Issue.record("the step should have failed")
        } catch let error as VMError {
            #expect(error.description == """
            provision step 1 exited with status 100; its output ended:
              line 4994
              line 4995
              line 4996
              line 4997
              line 4998
              line 4999
              line 5000
              Downloading 10%
              50%
              error: snap store timed out
            """)
        }
    }

    /// Records what a step copies into the guest.
    final class CopyingShell: GuestShell, Sendable {
        let copied = Mutex<[GuestCopy]>([])

        func run(_ command: String, quiet: Bool) async throws -> Int32 { 0 }
        func stream(_ command: String, onOutput: @escaping @Sendable (GuestStream, Data) -> Void) async throws -> Int32 { 0 }
        func copy(_ copy: GuestCopy, onOutput: @escaping @Sendable (GuestStream, Data) -> Void) async throws -> Int32 {
            copied.withLock { $0.append(copy) }
            return 0
        }
        func upload(_ local: URL, to remote: String) async throws {}
        func waitUntilReachable(timeout: Duration) async throws {}
    }

    /// The VM process checks the recipe again itself, so a request that doesn't allow host paths
    /// copies nothing from outside the recipe's folder, and one that does copies it.
    @Test func theVMProcessCopiesAFileOutsideTheRecipesFolderOnlyWhenAllowed() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "hobo-provision-\(UUID().uuidString)", directoryHint: .isDirectory)
        let dir = root.appending(path: "recipe", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appending(path: "secret"))
        let recipeFile = dir.appending(path: "Hobo.toml")
        try """
        [source]
        ipsw = "latest"
        [[provision]]
        type = "file"
        source = "../secret"
        destination = "/tmp/secret"
        """.write(to: recipeFile, atomically: true, encoding: .utf8)

        let refused = CopyingShell()
        await #expect(throws: RecipeError.hostPathsOutside(["../secret"])) {
            try await Provisioning.provision(recipeFile, allowHostPaths: false, shell: refused, onOutput: { _, _ in })
        }
        #expect(refused.copied.withLock { $0 }.isEmpty)

        let allowed = CopyingShell()
        #expect(try await Provisioning.provision(recipeFile, allowHostPaths: true, shell: allowed, onOutput: { _, _ in }) == 0)
        #expect(allowed.copied.withLock { $0 }.map(\.destination) == ["/tmp/secret"])
    }

    @Test func aStepWithNoOutputFailsWithJustItsStatus() {
        #expect(VMError.provisionFailed(step: 2, status: 1, lastLines: []).description
            == "provision step 2 exited with status 1")
    }
}
