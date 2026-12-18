import CLIOutput
import Foundation
import HoboCore
import Synchronization
import Testing
@testable import HoboControl

/// Runs a blocking client call on a GCD thread. The fake VM process's handler needs Swift
/// concurrency's pool, which parallel tests blocking on their own clients can otherwise exhaust.
func offPool<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async { continuation.resume(with: Result(catching: body)) }
    }
}

/// `GuestChannel` against a fake launchd and a real control socket standing in for the VM process.
@Suite struct GuestChannelTests {
    let launchctl = VMLifecycleTests.FakeLaunchctl()
    let store: VMStore
    let channel: GuestChannel

    init() throws {
        // Short, since the socket lives in the home and socket paths are capped at 103 bytes.
        let home = HoboHome(root: URL(filePath: "/tmp/hobo-\(UUID().uuidString.prefix(8))"))
        try FileManager.default.createDirectory(at: home.root, withIntermediateDirectories: true)
        store = VMStore(
            directory: FileManager.default.temporaryDirectory.appending(path: "hobo-vms-\(UUID().uuidString)"),
            home: home, launchd: launchctl.launchd
        )
        _ = try store.beginCreate("dev")
        try store.finishCreate("dev", config: VMConfig(
            os: .macOS, cpus: 4, memory: 8 << 30, disk: 80 << 30, macAddress: "5a:00:00:00:00:01",
            guestOSVersion: "27.2.0 (26B123)", created: Date(timeIntervalSince1970: 1_800_000_000),
            recipeSHA256: String(repeating: "a", count: 64), sourceSHA256: String(repeating: "b", count: 64)
        ), recipe: Data("cpus = 4\n".utf8))
        channel = GuestChannel(store: store)
        let label = store.job(for: "dev").label
        launchctl.label.withLock { $0 = label }
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: store.directory)
        try? FileManager.default.removeItem(at: store.home.root)
    }

    func serve(_ handler: @escaping ControlServer.Handler) throws -> ControlServer {
        launchctl.pid.withLock { $0 = 4242 }
        return try ControlServer(path: store.job(for: "dev").socket, handler: handler)
    }

    @Test func refusesAStoppedVM() {
        defer { cleanUp() }
        #expect(throws: GuestChannelError.notRunning("dev")) { try channel.ipAddress("dev") }
        #expect(throws: GuestChannelError.notRunning("dev")) { try channel.exec("dev", command: ["true"]) { _, _ in } }
    }

    @Test func reportsTheIPOrWhyThereIsNone() async throws {
        defer { cleanUp() }
        let channel = channel
        let ip = try serve { _, _ in .status(VMRunStatus(state: .running, pid: 4242, ipAddress: "192.168.64.5")) }
        #expect(try await offPool { try channel.ipAddress("dev") } == "192.168.64.5")
        #expect(try await offPool { try channel.address("DEV") } == GuestAddress(name: "dev", ipAddress: "192.168.64.5"), "the stored name, not the one typed")
        ip.close()
        let none = try serve { _, _ in .status(VMRunStatus(state: .starting, pid: 4242, detail: "booting")) }
        defer { none.close() }
        await #expect(throws: GuestChannelError.noIPAddress("dev", "booting")) { try await offPool { try channel.ipAddress("dev") } }
    }

    /// Whoever asks for the IP is about to use the guest over SSH, which the VM process can't see.
    @Test func askingForTheIPRenewsTheIdleTimeout() async throws {
        defer { cleanUp() }
        let channel = channel
        let requests = Mutex<[ControlRequest]>([])
        let server = try serve { request, _ in
            requests.withLock { $0.append(request) }
            return .status(VMRunStatus(state: .running, pid: 4242, ipAddress: "192.168.64.5"))
        }
        defer { server.close() }
        _ = try await offPool { try channel.ipAddress("dev") }
        #expect(requests.withLock { $0 } == [.renew])
    }

    /// The VM process runs the steps, so the request itself holds an ephemeral VM's idle timeout.
    @Test func provisionSendsTheRecipesPathAndPassesItsOutput() async throws {
        defer { cleanUp() }
        let channel = channel
        let requests = Mutex<[ControlRequest]>([])
        let server = try serve { request, reply in
            requests.withLock { $0.append(request) }
            try? reply.send(.output(.stderr, Data("Provision step 1/1 (shell)\n".utf8)))
            return .exited(0)
        }
        defer { server.close() }
        let output = Mutex(Data())
        let status = try await offPool {
            try channel.provision("dev", recipeFile: URL(filePath: "/work/Hobo.toml"), allowHostPaths: true) { _, data in output.withLock { $0 += data } }
        }
        #expect(status == 0)
        #expect(output.withLock { $0 } == Data("Provision step 1/1 (shell)\n".utf8))
        #expect(requests.withLock { $0 } == [.provision(recipeFile: "/work/Hobo.toml", allowHostPaths: true)])
        #expect(ControlRequest.provision(recipeFile: "/work/Hobo.toml", allowHostPaths: nil).holdsIdleTimeout)
    }

    /// A request from a hobo older than --allow-host-paths has no such field, and allows nothing.
    @Test func aProvisionRequestWithoutAllowHostPathsDecodes() throws {
        let json = Data(#"{"provision":{"recipeFile":"/work/Hobo.toml"}}"#.utf8)
        #expect(try JSONDecoder().decode(ControlRequest.self, from: json) == .provision(recipeFile: "/work/Hobo.toml", allowHostPaths: nil))
    }

    @Test func execPassesOutputAndReturnsTheExitStatus() throws {
        defer { cleanUp() }
        let server = try serve { _, reply in
            try? reply.send(.output(.stdout, Data("hi\n".utf8)))
            return .exited(7)
        }
        defer { server.close() }
        var output = Data()
        #expect(try channel.exec("dev", command: ["echo", "hi"]) { _, data in output += data } == 7)
        #expect(output == Data("hi\n".utf8))
    }

    @Test(.timeLimit(.minutes(1))) func execPastItsTimeoutEndsTheCommandAndSaysSo() async throws {
        defer { cleanUp() }
        let channel = channel
        let (cancelled, signal) = AsyncStream.makeStream(of: Void.self)
        let server = try serve { _, reply in
            try? reply.send(.output(.stdout, Data("waiting\n".utf8)))
            await withTaskCancellationHandler {
                try? await Task.sleep(for: .seconds(60))
            } onCancel: {
                signal.yield()
            }
            return .exited(0)
        }
        defer { server.close() }
        let output = Mutex(Data())
        await #expect(throws: GuestChannelError.timedOut("dev", WholeDuration(seconds: 1))) {
            try await offPool {
                try channel.exec("dev", command: ["mdfind", "x"], timeout: WholeDuration(seconds: 1)) { _, data in
                    output.withLock { $0 += data }
                }
            }
        }
        // What came before the deadline was passed on.
        #expect(output.withLock { $0 } == Data("waiting\n".utf8))
        var iterator = cancelled.makeAsyncIterator()
        await iterator.next()
        #expect(GuestChannelError.timedOut("dev", WholeDuration(seconds: 1800)).description.contains("after 30m"))
    }

    @Test func execWithinItsTimeoutReturnsTheExitStatus() async throws {
        defer { cleanUp() }
        let channel = channel
        let server = try serve { _, _ in .exited(5) }
        defer { server.close() }
        #expect(try await offPool { try channel.exec("dev", command: ["true"], timeout: WholeDuration(seconds: 30)) { _, _ in } } == 5)
    }

    @Test func execAsksForTheDesktopSessionOnlyWithGUI() async throws {
        defer { cleanUp() }
        let channel = channel
        let requests = Mutex<[ControlRequest]>([])
        let server = try serve { request, _ in
            requests.withLock { $0.append(request) }
            return .exited(0)
        }
        defer { server.close() }
        _ = try await offPool { try channel.exec("dev", command: ["true"]) { _, _ in } }
        _ = try await offPool { try channel.exec("dev", command: ["true"], gui: true) { _, _ in } }
        #expect(requests.withLock { $0 } == [.exec(command: ["true"], gui: false), .exec(command: ["true"], gui: true)])
    }

    @Test func aScreenshotJoinsItsChunksUnderTheStoredName() async throws {
        defer { cleanUp() }
        let channel = channel
        let requests = Mutex<[ControlRequest]>([])
        let server = try serve { request, reply in
            requests.withLock { $0.append(request) }
            try? reply.send(.output(.stdout, GuestScreenshot.pngSignature))
            try? reply.send(.output(.stderr, Data("a warning\n".utf8)))
            try? reply.send(.output(.stdout, Data("rest".utf8)))
            return .exited(0)
        }
        defer { server.close() }
        let screenshot = try await offPool { try channel.screenshot("DEV") }
        #expect(screenshot == GuestScreenshot(name: "dev", png: GuestScreenshot.pngSignature + Data("rest".utf8)))
        #expect(requests.withLock { $0 } == [.exec(command: GuestScreenshot.macOSCommand, gui: true)])
    }

    /// The command is the stored VM's: a Windows guest has no `sh` to run the macOS one.
    @Test func aScreenshotAsksForTheCommandOfTheVMsOS() async throws {
        defer { cleanUp() }
        let channel = channel
        let file = try store.find("dev").bundle.appending(path: VMStore.configFile)
        var config = try VMConfig.load(from: file)
        config.os = .windows
        try config.write(to: file)
        let requests = Mutex<[ControlRequest]>([])
        let server = try serve { request, _ in
            requests.withLock { $0.append(request) }
            return .exited(1)
        }
        defer { server.close() }
        _ = try? await offPool { try channel.screenshot("dev") }
        #expect(requests.withLock { $0 } == [.exec(command: WindowsGuest.screenshotCommand, gui: true)])
    }

    @Test func aFailedScreenshotSaysWhatTheGuestSaid() async throws {
        defer { cleanUp() }
        let channel = channel
        let server = try serve { _, reply in
            try? reply.send(.output(.stdout, GuestScreenshot.pngSignature))
            try? reply.send(.output(.stderr, Data("Screen Recording isn't granted\n".utf8)))
            return .exited(1)
        }
        defer { server.close() }
        await #expect(throws: GuestChannelError.screenshotFailed("dev", "Screen Recording isn't granted")) {
            try await offPool { try channel.screenshot("dev") }
        }
    }

    @Test func aFailedScreenshotWithNothingToSayGivesTheStatus() async throws {
        defer { cleanUp() }
        let channel = channel
        let server = try serve { _, _ in .exited(125) }
        defer { server.close() }
        await #expect(throws: GuestChannelError.screenshotFailed("dev", "the capture exited with status 125")) {
            try await offPool { try channel.screenshot("dev") }
        }
    }

    /// A shell startup file printing would otherwise be saved as a corrupt image.
    @Test func aScreenshotThatIsntAPNGIsAnError() async throws {
        defer { cleanUp() }
        let channel = channel
        let server = try serve { _, reply in
            try? reply.send(.output(.stdout, Data("welcome\n".utf8) + GuestScreenshot.pngSignature))
            return .exited(0)
        }
        defer { server.close() }
        await #expect {
            try await offPool { try channel.screenshot("dev") }
        } throws: { error in
            guard case GuestChannelError.screenshotFailed("dev", let reason) = error else { return false }
            return reason.contains("isn't a PNG")
        }
    }

    /// Nothing printed, so blaming a shell startup file would send someone the wrong way.
    @Test func anEmptyCaptureSaysSo() async throws {
        defer { cleanUp() }
        let channel = channel
        let server = try serve { _, _ in .exited(0) }
        defer { server.close() }
        await #expect(throws: GuestChannelError.screenshotFailed("dev", "the capture came back empty")) {
            try await offPool { try channel.screenshot("dev") }
        }
    }

    @Test func aScreenshotRefusedByTheVMProcessIsTheRefusal() async throws {
        defer { cleanUp() }
        let channel = channel
        let server = try serve { _, _ in .error("exec --gui and screenshot need a macOS guest for now") }
        defer { server.close() }
        await #expect(throws: LifecycleError.refused("dev", "exec --gui and screenshot need a macOS guest for now")) {
            try await offPool { try channel.screenshot("dev") }
        }
    }

    @Test func aScreenshotOfAStoppedVMSaysSo() {
        defer { cleanUp() }
        #expect(throws: GuestChannelError.notRunning("dev")) { try channel.screenshot("dev") }
    }

    @Test func aVMBeingBuiltSaysSo() throws {
        defer { cleanUp() }
        _ = try store.beginCreate("half")
        #expect(throws: VMStoreError.busy("half", reason: "being built")) { try channel.screenshot("half") }
        #expect(throws: VMStoreError.busy("half", reason: "being built")) { try channel.exec("half", command: ["true"]) { _, _ in } }
    }

    @Test func uiRefusesAMacOSGuestOlderThanItsDriverRunsOn() throws {
        defer { cleanUp() }
        var config = try VMConfig.load(from: store.bundle(for: "dev").appending(path: VMStore.configFile))
        config.guestOSVersion = "15.6.1 (24G90)"
        try config.write(to: store.bundle(for: "dev").appending(path: VMStore.configFile))
        let server = try serve { _, _ in .exited(0) }
        defer { server.close() }
        #expect(throws: GuestChannelError.uiNeedsNewerGuest("dev", "macOS 15.6.1 (24G90)")) {
            try channel.ui("dev", arguments: ["snapshot"]) { _, _ in }
        }
    }

    /// Only an older macOS is refused: a Windows guest has a driver of its own, and its version
    /// ("Windows 11…") has no macOS major to compare.
    @Test func uiReachesAMacOS27GuestAndAWindowsGuest() async throws {
        defer { cleanUp() }
        let channel = channel
        let requests = Mutex<[ControlRequest]>([])
        let server = try serve { request, _ in
            requests.withLock { $0.append(request) }
            return .exited(3)
        }
        defer { server.close() }
        #expect(try await offPool { try channel.ui("dev", arguments: ["snapshot"]) { _, _ in } } == 3)
        let file = try store.find("dev").bundle.appending(path: VMStore.configFile)
        var config = try VMConfig.load(from: file)
        config.os = .windows
        config.guestOSVersion = "Windows 11 Pro 25H2"
        try config.write(to: file)
        #expect(try await offPool { try channel.ui("dev", arguments: ["snapshot"]) { _, _ in } } == 3)
        #expect(requests.withLock { $0 } == [.ui(arguments: ["snapshot"]), .ui(arguments: ["snapshot"])])
    }

    /// A script's `hobo ui … >/dev/null 2>&1` leaves no other trace of why it failed.
    @Test func aUICommandThatFailsIsRecordedWithWhatItPrinted() async throws {
        defer { cleanUp() }
        let channel = channel
        let status = Mutex<Int32>(1)
        let server = try serve { _, reply in
            try? reply.send(.output(.stdout, Data("- window \"Main\" [e1]\n".utf8)))
            try? reply.send(.output(.stderr, Data("hobo-ui: timed out after 30s waiting for app Wisp\n".utf8)))
            return .exited(status.withLock { $0 })
        }
        defer { server.close() }
        let failures = store.home.uiFailures
        #expect(try await offPool { try channel.ui("dev", arguments: ["wait", "--app", "Wisp"]) { _, _ in } } == 1)
        let recorded = try String(contentsOf: failures, encoding: .utf8)
        #expect(recorded.hasPrefix("=== "))
        #expect(recorded.hasSuffix(" hobo ui dev wait --app Wisp: exit 1\n- window \"Main\" [e1]\nhobo-ui: timed out after 30s waiting for app Wisp\n\n"))
        // One that works leaves the record as it was.
        status.withLock { $0 = 0 }
        #expect(try await offPool { try channel.ui("dev", arguments: ["wait", "--app", "Wisp"]) { _, _ in } } == 0)
        #expect(try String(contentsOf: failures, encoding: .utf8) == recorded)
    }

    @Test func aUICommandThatCouldntRunIsRecordedWithWhy() throws {
        defer { cleanUp() }
        #expect(throws: GuestChannelError.notRunning("dev")) { try channel.ui("dev", arguments: ["snapshot"]) { _, _ in } }
        #expect(try String(contentsOf: store.home.uiFailures, encoding: .utf8).hasSuffix(" hobo ui dev snapshot: dev is not running (hobo start dev)\n\n"))
    }

    @Test func aRefusalIsAnError() throws {
        defer { cleanUp() }
        let server = try serve { _, _ in .error("dev is stopping") }
        defer { server.close() }
        let copy = GuestCopy(direction: .toGuest, sources: ["/a"], destination: "/tmp/")
        #expect(throws: LifecycleError.refused("dev", "dev is stopping")) { try channel.copy("dev", copy) { _, _ in } }
    }
}

/// The shapes `hobo ip --json`, `exec --json` and `cp --json` print, which scripts depend on.
@Suite struct GuestResultJSONTests {
    private func json(_ value: some Encodable) throws -> String { String(decoding: try CLIJSON.line(value), as: UTF8.self) }

    @Test func shapes() throws {
        #expect(try json(GuestAddress(name: "dev", ipAddress: "192.168.64.5")) == #"{"ipAddress":"192.168.64.5","name":"dev"}"#)
        #expect(try json(GuestCommandResult(exitStatus: 7)) == #"{"exitStatus":7}"#)
        #expect(try json(GuestCommandResult(exitStatus: 124, timedOut: true)) == #"{"exitStatus":124,"timedOut":true}"#)
    }
}
