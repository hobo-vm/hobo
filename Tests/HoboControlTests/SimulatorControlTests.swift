import Foundation
import HoboCore
import Synchronization
import Testing
@testable import HoboControl

/// The lifecycle and the guest channel for an iOS simulator, against a fake launchd, a fake
/// `simctl` and a real control socket standing in for the simulator's process: which verbs work
/// on a simulator as on a VM, and which refuse it.
@Suite struct SimulatorControlTests {
    let launchctl = VMLifecycleTests.FakeLaunchctl()
    /// The `simctl` calls made.
    final class Calls: Sendable {
        let value: Mutex<[[String]]> = Mutex([])
    }

    let simctl = Calls()
    let store: VMStore
    let lifecycle: VMLifecycle
    let channel: GuestChannel
    let udid = "77B51B48-E89F-44EA-A7BE-DA2A443CE355"

    init() throws {
        // Short, since the socket lives in the home and socket paths are capped at 103 bytes.
        let home = HoboHome(root: URL(filePath: "/tmp/hobo-\(UUID().uuidString.prefix(8))"))
        try FileManager.default.createDirectory(at: home.root, withIntermediateDirectories: true)
        store = VMStore(
            directory: FileManager.default.temporaryDirectory.appending(path: "hobo-vms-\(UUID().uuidString)"),
            home: home, launchd: launchctl.launchd,
            simctl: Simctl { [simctl] arguments, _ in
                simctl.value.withLock { $0.append(arguments) }
                return Simctl.Output(status: 0)
            }
        )
        _ = try store.beginCreate("iphone")
        let set = try store.makeSimulatorSet()
        try FileManager.default.createDirectory(at: store.simulatorSet(set).appending(path: udid), withIntermediateDirectories: true)
        try store.finishCreate("iphone", config: VMConfig(
            os: .iOS, cpus: 0, memory: 0, disk: 0, macAddress: "", guestOSVersion: "27.2 (24B8117)",
            created: Date(timeIntervalSince1970: 1_800_000_000), recipeSHA256: String(repeating: "a", count: 64), sourceSHA256: "",
            simulator: SimulatorDevice(udid: udid, set: set, device: "iPhone 17", deviceType: "t", runtime: "r")
        ), recipe: Data())
        _ = try store.beginCreate("dev")
        try store.finishCreate("dev", config: VMConfig(
            os: .macOS, cpus: 4, memory: 8 << 30, disk: 80 << 30, macAddress: "5a:00:00:00:00:01", guestOSVersion: "27.2.0 (26B123)",
            created: Date(timeIntervalSince1970: 1_800_000_000), recipeSHA256: String(repeating: "a", count: 64),
            sourceSHA256: String(repeating: "b", count: 64)
        ), recipe: Data())
        lifecycle = VMLifecycle(store: store, executable: URL(filePath: "/bin/hobo")) { _ in }
        channel = GuestChannel(store: store)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: store.directory)
        try? FileManager.default.removeItem(at: store.home.root)
    }

    /// The simulator's process, running, answering with `handler`.
    func serve(_ name: String = "iphone", _ handler: @escaping ControlServer.Handler) throws -> ControlServer {
        let job = store.job(for: name)
        launchctl.label.withLock { $0 = job.label }
        launchctl.pid.withLock { $0 = 4242 }
        return try ControlServer(path: job.socket, handler: handler)
    }

    private func refusal(_ feature: GuestFeature) -> GuestKindError { .unavailable(feature, name: "iphone", os: .iOS) }

    @Test func startRefusesWhatOnlyAVMHas() async throws {
        defer { cleanUp() }
        await #expect(throws: refusal(.coldStart)) { try await lifecycle.start("iphone", cold: true, startedBy: nil) }
        let share = VMShare(name: "tmp", path: "/tmp", readOnly: false)
        await #expect(throws: refusal(.shares)) { try await lifecycle.start("iphone", shares: [share], startedBy: nil) }
        #expect(!launchctl.called("bootstrap"))
    }

    /// The test runner has no virtualization entitlement, which a VM's start needs and a
    /// simulator's doesn't: it isn't a VM of this process's.
    @Test func startNeedsNoEntitlementAndRunsTheSameProcessAsAVM() async throws {
        defer { cleanUp() }
        await #expect(throws: LifecycleError.unsigned("/bin/hobo")) { try await lifecycle.start("dev", startedBy: nil) }
        let job = store.job(for: "iphone")
        launchctl.label.withLock { $0 = job.label }
        let server = try ControlServer(path: job.socket) { [launchctl] _, _ in
            // The process is there by the time its socket answers.
            launchctl.pid.withLock { $0 = 4242 }
            return .status(VMRunStatus(state: .running, pid: 4242))
        }
        defer { server.close() }
        let result = try await lifecycle.start("iphone", leaseLimits: LeaseLimits(), startedBy: nil, timeout: .seconds(10))
        #expect(result == .started(VMRunStatus(state: .running, pid: 4242)))
        #expect(launchctl.called("bootstrap"))
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: job.plist), format: nil) as? [String: Any]
        #expect(plist?["ProgramArguments"] as? [String] == ["/bin/hobo", "_vm-run", "iphone"])
    }

    @Test func suspendAndDiscardRefuseASimulator() async throws {
        defer { cleanUp() }
        await #expect(throws: refusal(.suspend)) { try await lifecycle.suspend("iphone") }
        #expect(throws: refusal(.discard)) { try lifecycle.discard("iphone") }
    }

    /// A simulator has a window as a VM does: `view`, and `start --gui` on one already running,
    /// ask its process for it.
    @Test func viewAndStartGUIAskTheSimulatorsProcessForItsWindow() async throws {
        defer { cleanUp() }
        let asked = Mutex<[ControlRequest]>([])
        let server = try serve { request, _ in
            asked.withLock { $0.append(request) }
            return request == .renew ? .status(VMRunStatus(state: .running, pid: 4242)) : .accepted
        }
        defer { server.close() }
        try await lifecycle.view("iphone", activate: false)
        _ = try await lifecycle.start("iphone", gui: true, activate: false, startedBy: nil)
        #expect(asked.withLock { $0 } == [.view(activate: false), .view(activate: false), .renew])
    }

    /// A stopped simulator started with `--gui` has its process show the window once it has booted.
    @Test func startGUIPassesTheWindowToTheSimulatorsProcess() async throws {
        defer { cleanUp() }
        let job = store.job(for: "iphone")
        launchctl.label.withLock { $0 = job.label }
        let server = try ControlServer(path: job.socket) { [launchctl] _, _ in
            launchctl.pid.withLock { $0 = 4242 }
            return .status(VMRunStatus(state: .running, pid: 4242))
        }
        defer { server.close() }
        _ = try await lifecycle.start("iphone", gui: true, activate: false, startedBy: nil, timeout: .seconds(10))
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: job.plist), format: nil) as? [String: Any]
        #expect(plist?["ProgramArguments"] as? [String] == ["/bin/hobo", "_vm-run", "iphone", "--gui", "--no-activate"])
    }

    /// A simulator outlives a process of its own that was killed: CoreSimulator runs it.
    @Test func stoppingASimulatorWithNoProcessShutsItsDeviceDown() async throws {
        defer { cleanUp() }
        #expect(try await lifecycle.stop("iphone", force: false) == .wasNotRunning)
        #expect(simctl.value.withLock { $0 } == [["--set", try #require(store.find("iphone").simulatorSet).path, "shutdown", "all"]])
        simctl.value.withLock { $0 = [] }
        #expect(try await lifecycle.stop("dev", force: false) == .wasNotRunning)
        #expect(simctl.value.withLock { $0 }.isEmpty, "a VM has no device to shut down")
    }

    /// A process that had to be killed shut nothing down, and a kept simulator isn't deleted either.
    @Test func aForcedStopThatKillsTheProcessShutsTheDeviceDown() async throws {
        defer { cleanUp() }
        let server = try serve { _, _ in .error("stuck") }
        defer { server.close() }
        #expect(try await lifecycle.stop("iphone", force: true) == .stopped)
        #expect(launchctl.called("kill"))
        #expect(simctl.value.withLock { $0 } == [["--set", try #require(store.find("iphone").simulatorSet).path, "shutdown", "all"]])
    }

    @Test func stopAsksTheSimulatorsProcessAsItWouldAVMs() async throws {
        defer { cleanUp() }
        let server = try serve { [launchctl] request, _ in
            if case .stop = request { launchctl.pid.withLock { $0 = nil } }
            return .accepted
        }
        defer { server.close() }
        #expect(try await lifecycle.stop("iphone", force: false) == .stopped)
    }

    @Test func theGuestChannelRefusesWhatASimulatorHasNoCounterpartFor() async throws {
        defer { cleanUp() }
        let channel = channel
        let asked = Mutex(0)
        let server = try serve { _, _ in
            asked.withLock { $0 += 1 }
            return .error("the process was asked")
        }
        defer { server.close() }
        let copy = GuestCopy(direction: .toGuest, sources: ["/a"], destination: "/tmp/")
        await #expect(throws: refusal(.ip)) { try await offPool { try channel.ipAddress("iphone") } }
        await #expect(throws: refusal(.guiExec)) { try await offPool { try channel.exec("iphone", command: ["true"], gui: true) { _, _ in } } }
        await #expect(throws: refusal(.copy)) { try await offPool { try channel.copy("iphone", copy) { _, _ in } } }
        await #expect(throws: refusal(.remove)) { try await offPool { try channel.remove("iphone", GuestRemove(paths: ["/a"])) { _, _ in } } }
        await #expect(throws: refusal(.provision)) { try await offPool { try channel.provision("iphone", recipeFile: URL(filePath: "/r.toml"), allowHostPaths: false) { _, _ in } } }
        #expect(asked.withLock { $0 } == 0, "refused before the process is asked")
    }

    @Test func execRunsInASimulatorAsInAVM() async throws {
        defer { cleanUp() }
        let channel = channel
        let requests = Mutex<[ControlRequest]>([])
        let server = try serve { request, reply in
            requests.withLock { $0.append(request) }
            try? reply.send(.output(.stdout, Data("hello\n".utf8)))
            return .exited(3)
        }
        defer { server.close() }
        let output = Mutex(Data())
        let status = try await offPool { try channel.exec("iphone", command: ["defaults", "read", "x"]) { _, data in output.withLock { $0 += data } } }
        #expect(status == 3 && output.withLock { $0 } == Data("hello\n".utf8))
        #expect(requests.withLock { $0 } == [.exec(command: ["defaults", "read", "x"], gui: false)])
    }

    /// `hobo ui` goes to the simulator's process as it is, which runs the driver itself (#61).
    @Test func uiGoesToTheSimulatorsProcess() async throws {
        defer { cleanUp() }
        let channel = channel
        let requests = Mutex<[ControlRequest]>([])
        let server = try serve { request, reply in
            requests.withLock { $0.append(request) }
            try? reply.send(.output(.stdout, Data("tapped 10,20\n".utf8)))
            return .exited(0)
        }
        defer { server.close() }
        let output = Mutex(Data())
        let status = try await offPool { try channel.ui("iphone", arguments: ["click", "10,20"]) { _, data in output.withLock { $0 += data } } }
        #expect(status == 0 && output.withLock { $0 } == Data("tapped 10,20\n".utf8))
        #expect(requests.withLock { $0 } == [.ui(arguments: ["click", "10,20"])])
    }

    /// A VM's screen is captured by a command in the guest; a simulator's by its own process.
    @Test func aSimulatorsScreenshotIsItsProcesssToTake() async throws {
        defer { cleanUp() }
        let channel = channel
        let png = GuestScreenshot.pngSignature + Data([1, 2, 3])
        let requests = Mutex<[ControlRequest]>([])
        let server = try serve { request, reply in
            requests.withLock { $0.append(request) }
            try? reply.send(.output(.stdout, png))
            return .exited(0)
        }
        defer { server.close() }
        let screenshot = try await offPool { try channel.screenshot("IPHONE") }
        #expect(screenshot == GuestScreenshot(name: "iphone", png: png))
        #expect(requests.withLock { $0 } == [.screenshot])
    }

    @Test func aFailedCaptureSaysWhatSimctlSaid() async throws {
        defer { cleanUp() }
        let channel = channel
        let server = try serve { _, reply in
            try? reply.send(.output(.stderr, Data("capturing the simulator's screen failed: no display\n".utf8)))
            return .exited(1)
        }
        defer { server.close() }
        await #expect(throws: GuestChannelError.screenshotFailed("iphone", "capturing the simulator's screen failed: no display")) {
            try await offPool { try channel.screenshot("iphone") }
        }
    }

    @Test func appStepsGoToTheSimulatorsProcessAndRefuseAVM() async throws {
        defer { cleanUp() }
        let channel = channel
        let requests = Mutex<[ControlRequest]>([])
        let server = try serve { request, _ in
            requests.withLock { $0.append(request) }
            return .exited(0)
        }
        #expect(try await offPool { try channel.app("iphone", .install(path: "/Build/My.app")) { _, _ in } } == 0)
        #expect(requests.withLock { $0 } == [.app(.install(path: "/Build/My.app"))])
        server.close()
        let vm = try serve("dev") { _, _ in .exited(0) }
        defer { vm.close() }
        await #expect(throws: GuestKindError.unavailable(.apps, name: "dev", os: .macOS)) {
            try await offPool { try channel.app("dev", .terminate(bundleID: "com.example.App")) { _, _ in } }
        }
    }

    @Test func aLaunchReturnsTheAppsProcessAndWhereItsOutputGoes() async throws {
        defer { cleanUp() }
        let channel = channel
        let launch = AppLaunch(bundleID: "com.example.App", pid: 77, stdout: "/o", stderr: "/e")
        let requests = Mutex<[ControlRequest]>([])
        let server = try serve { request, reply in
            requests.withLock { $0.append(request) }
            try? reply.send(.output(.stdout, try! JSONEncoder().encode(launch)))
            return .exited(0)
        }
        let answer = try await offPool {
            try channel.launch("iphone", bundleID: "com.example.App", arguments: ["-x"], environment: ["A": "1"]) { _, _ in }
        }
        #expect(answer == launch)
        #expect(requests.withLock { $0 } == [.app(.launch(bundleID: "com.example.App", arguments: ["-x"], environment: ["A": "1"], wait: false))])
        server.close()

        let failing = try serve { _, reply in
            try? reply.send(.output(.stderr, Data("launching com.example.App failed\n".utf8)))
            return .exited(1)
        }
        defer { failing.close() }
        let errors = Mutex(Data())
        await #expect(throws: GuestChannelError.appFailed("iphone", "launching com.example.App", 1)) {
            try await offPool { try channel.launch("iphone", bundleID: "com.example.App") { _, data in errors.withLock { $0 += data } } }
        }
        #expect(errors.withLock { $0 } == Data("launching com.example.App failed\n".utf8))
    }

    @Test func theNewRequestsRoundTripAndCountAsUse() throws {
        let requests: [ControlRequest] = [
            .screenshot, .app(.install(path: "/a b/My.app")), .app(.terminate(bundleID: "com.example.App")), .app(.uninstall(bundleID: "com.example.App")),
            .app(.launch(bundleID: "com.example.App", arguments: ["a\nb"], environment: ["K": "v=1"], wait: true)),
        ]
        for request in requests {
            let envelope = ControlEnvelope(version: ControlProtocol.version, request: request)
            #expect(try ControlSocket.decode(ControlEnvelope.self, from: ControlSocket.encode(envelope).dropLast()) == envelope)
            #expect(request.holdsIdleTimeout, "\(request)")
        }
    }
}
