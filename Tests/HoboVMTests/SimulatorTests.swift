import AppKit
import Foundation
import HoboControl
import HoboCore
import Synchronization
import Testing
@testable import HoboVM

/// What a simulator's process does around `simctl`, against stand-ins for it. Needs no simulator,
/// so it runs without HOBO_INTEGRATION.
@Suite struct SimulatorTests {
    /// What came out of a streamed process or an app step, by stream.
    final class Collected: Sendable {
        let value: Mutex<[GuestStream: Data]> = Mutex([:])

        var onOutput: @Sendable (GuestStream, Data) -> Void {
            { stream, data in self.value.withLock { $0[stream, default: Data()] += data } }
        }

        func text(_ stream: GuestStream) -> String { String(decoding: value.withLock { $0[stream] ?? Data() }, as: UTF8.self) }
    }

    let device = SimulatorDevice(udid: "77B51B48-E89F-44EA-A7BE-DA2A443CE355", set: "0000abcd", device: "iPhone 17", deviceType: "t", runtime: "r")
    let work = FileManager.default.temporaryDirectory.appending(path: "hobo-sim-\(UUID().uuidString)", directoryHint: .isDirectory)

    private func cleanUp() { try? FileManager.default.removeItem(at: work) }

    @Test func aStreamedProcessPassesOnBothStreamsAndItsExitStatus() async throws {
        let collected = Collected()
        let status = try await StreamedProcess.run("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"], onOutput: collected.onOutput)
        #expect(status == 3)
        #expect(collected.text(.stdout) == "out\n" && collected.text(.stderr) == "err\n")
    }

    @Test func aStreamedProcessGetsTheEnvironmentItIsGiven() async throws {
        let collected = Collected()
        #expect(try await StreamedProcess.run("/bin/sh", ["-c", "printf %s \"$HOBO_TEST_VALUE\""], environment: ["HOBO_TEST_VALUE": "x y"], onOutput: collected.onOutput) == 0)
        #expect(collected.text(.stdout) == "x y")
    }

    /// A client that hangs up cancels its request, which must end what `hobo exec` started.
    @Test func cancellingAStreamedProcessEndsIt() async throws {
        let started = ContinuousClock.now
        let task = Task { try await StreamedProcess.run("/bin/sleep", ["60"]) { _, _ in } }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        #expect(try await task.value == 128 + SIGTERM)
        #expect(ContinuousClock.now - started < .seconds(30))
    }

    /// A client that hangs up before the tool has even started still ends it.
    @Test func aStreamedProcessCancelledBeforeItStartsEnds() async throws {
        let started = ContinuousClock.now
        let status = try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await StreamedProcess.run("/bin/sleep", ["60"]) { _, _ in }
        }.value
        #expect(status == 128 + SIGTERM)
        #expect(ContinuousClock.now - started < .seconds(30))
    }

    /// Something left running in the background holds the pipes open; the command's own exit ends the wait.
    @Test func aStreamedProcessDoesntWaitForWhatItLeftRunning() async throws {
        let collected = Collected()
        let started = ContinuousClock.now
        #expect(try await StreamedProcess.run("/bin/sh", ["-c", "echo first; sleep 30 &"], onOutput: collected.onOutput) == 0)
        #expect(collected.text(.stdout) == "first\n")
        #expect(ContinuousClock.now - started < .seconds(15))
    }

    @Test func aProgramThatCantBeRunThrows() async {
        await #expect(throws: (any Error).self) { try await StreamedProcess.run("/nonexistent/tool", []) { _, _ in } }
    }

    /// `simctl` standing in: records its calls, and for `launch` runs `app` as the app's process,
    /// with the output files where a simulator would put them. With `failure` the app is gone
    /// before `simctl` can report its process, and the launch fails saying that.
    private func apps(calls: SimulatorTests.Calls, app script: String = "true", failure: String? = nil) -> SimulatorApps {
        let set = work.appending(path: "devices")
        let output = GuestApp.Output(bundleID: "com.example.App", device: device, deviceSet: set)
        let simctl = Simctl { arguments, environment in
            calls.value.withLock { $0.append((arguments, environment)) }
            guard arguments.contains("launch") else { return Simctl.Output(status: 0) }
            try FileManager.default.createDirectory(at: output.stdout.deletingLastPathComponent(), withIntermediateDirectories: true)
            let process = Process()
            process.executableURL = URL(filePath: "/bin/sh")
            process.arguments = ["-c", script]
            process.environment = ["OUT": output.stdout.path, "ERR": output.stderr.path]
            try process.run()
            if let failure {
                process.waitUntilExit()
                return Simctl.Output(status: 3, stderr: failure)
            }
            return Simctl.Output(status: 0, stdout: Data("com.example.App: \(process.processIdentifier)\n".utf8))
        }
        return SimulatorApps(simctl: simctl, device: device, deviceSet: set)
    }

    final class Calls: Sendable {
        let value: Mutex<[(arguments: [String], environment: [String: String])]> = Mutex([])
        var commands: [[String]] { value.withLock { $0.map { Array($0.arguments.dropFirst(2)) } } }
    }

    @Test func installTerminateAndUninstallAreOneSimctlCallEach() async throws {
        defer { cleanUp() }
        let calls = Calls()
        let apps = apps(calls: calls)
        for step in [GuestApp.install(path: "/Build/My.app"), .terminate(bundleID: "com.example.App"), .uninstall(bundleID: "com.example.App")] {
            #expect(try await apps.run(step) { _, _ in } == 0)
        }
        #expect(calls.commands == [
            ["install", device.udid, "/Build/My.app"], ["terminate", device.udid, "com.example.App"], ["uninstall", device.udid, "com.example.App"],
        ])
    }

    @Test func aLaunchAnswersWithTheAppsProcessAndItsOutputFiles() async throws {
        defer { cleanUp() }
        let calls = Calls()
        let collected = Collected()
        let step = GuestApp.launch(bundleID: "com.example.App", arguments: ["--port", "8080"], environment: ["A": "1"], wait: false)
        #expect(try await apps(calls: calls).run(step, onOutput: collected.onOutput) == 0)
        let launch = try JSONDecoder().decode(AppLaunch.self, from: Data(collected.text(.stdout).utf8))
        let data = work.appending(path: "devices/\(device.udid)/data").path
        #expect(launch.bundleID == "com.example.App" && launch.pid > 0)
        #expect(launch.stdout == "\(data)/tmp/hobo-app/com.example.App.stdout" && launch.stderr == "\(data)/tmp/hobo-app/com.example.App.stderr")
        #expect(calls.commands == [[
            "launch", "--terminate-running-process", "--stdout=/tmp/hobo-app/com.example.App.stdout", "--stderr=/tmp/hobo-app/com.example.App.stderr",
            device.udid, "com.example.App", "--port", "8080",
        ]])
        #expect(calls.value.withLock { $0[0].environment } == ["SIMCTL_CHILD_A": "1"])
    }

    @Test func aWaitedLaunchPassesOnWhatTheAppWritesUntilItExits() async throws {
        defer { cleanUp() }
        let collected = Collected()
        let script = #"echo one > "$OUT"; sleep 0.5; echo two >> "$OUT"; echo oops > "$ERR""#
        #expect(try await apps(calls: Calls(), app: script).run(.launch(bundleID: "com.example.App", wait: true), onOutput: collected.onOutput) == 0)
        #expect(collected.text(.stdout) == "one\ntwo\n" && collected.text(.stderr) == "oops\n")
    }

    /// An app that exits at once can be over before `simctl` has its process: waited for, that is a
    /// run like any other, with its output (#118). Without `--wait` there is no process to report.
    @Test(arguments: ["The process did launch, but has since exited or crashed.", "Process failed to launch."])
    func aWaitedLaunchOfAnAppThatEndsAtOncePassesOnItsOutput(failure: String) async throws {
        defer { cleanUp() }
        let calls = Calls()
        let collected = Collected()
        let apps = apps(calls: calls, app: #"echo done > "$OUT"; echo oops > "$ERR""#, failure: failure)
        #expect(try await apps.run(.launch(bundleID: "com.example.App", wait: true), onOutput: collected.onOutput) == 0)
        #expect(collected.text(.stdout) == "done\n" && collected.text(.stderr) == "oops\n")
        #expect(calls.commands.count == 1, "it ran, so it isn't launched again")
        await #expect(throws: SimulatorError.endedAtLaunch("com.example.App")) {
            try await apps.run(.launch(bundleID: "com.example.App", wait: false)) { _, _ in }
        }
    }

    @Test func aWaitedLaunchOfAnAppThatCantRunFails() async throws {
        defer { cleanUp() }
        let apps = apps(calls: Calls(), failure: "Process failed to launch.")
        await #expect(throws: SimulatorError.failed("launching com.example.App", 3, "Process failed to launch.")) {
            try await apps.run(.launch(bundleID: "com.example.App", wait: true)) { _, _ in }
        }
    }

    /// A client that hangs up on `launch --wait` ends the app it was waiting for.
    @Test func cancellingAWaitedLaunchEndsTheApp() async throws {
        defer { cleanUp() }
        let apps = apps(calls: Calls(), app: #"echo $$ > "$OUT"; exec sleep 60"#)
        let output = GuestApp.Output(bundleID: "com.example.App", device: device, deviceSet: work.appending(path: "devices"))
        let started = ContinuousClock.now
        let task = Task { try await apps.run(.launch(bundleID: "com.example.App", wait: true)) { _, _ in } }
        var pid: Int32?
        while pid == nil, ContinuousClock.now - started < .seconds(10) {
            pid = (try? String(contentsOf: output.stdout, encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            try await Task.sleep(for: .milliseconds(50))
        }
        let app = try #require(pid)
        task.cancel()
        #expect(try await task.value == 0)
        while kill(app, 0) == 0, ContinuousClock.now - started < .seconds(10) { try await Task.sleep(for: .milliseconds(50)) }
        #expect(kill(app, 0) != 0, "the app is still running")
        #expect(ContinuousClock.now - started < .seconds(30))
    }

    /// A last launch's output isn't this one's.
    @Test func aLaunchStartsItsOutputFilesAfresh() async throws {
        defer { cleanUp() }
        let apps = apps(calls: Calls(), app: #"echo fresh > "$OUT""#)
        let output = GuestApp.Output(bundleID: "com.example.App", device: device, deviceSet: work.appending(path: "devices"))
        try FileManager.default.createDirectory(at: output.stdout.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stale\n".utf8).write(to: output.stderr)
        let collected = Collected()
        #expect(try await apps.run(.launch(bundleID: "com.example.App", wait: true), onOutput: collected.onOutput) == 0)
        #expect(collected.text(.stdout) == "fresh\n" && collected.text(.stderr).isEmpty)
    }

    @Test func aBundleIDThatCouldLeaveTheOutputFolderIsRefused() async {
        defer { cleanUp() }
        let calls = Calls()
        await #expect(throws: GuestAppError.invalidBundleID("../../x")) {
            try await apps(calls: calls).run(.launch(bundleID: "../../x")) { _, _ in }
        }
        #expect(calls.commands.isEmpty)
    }

    /// A store holding the simulator `iphone`, whose `simctl` answers every call with a new UDID.
    private func simulatorStore(calls: Calls) throws -> VMStore {
        let store = VMStore(
            directory: work.appending(path: "vms"), home: HoboHome(root: work.appending(path: "home")), launchd: Launchd { _ in (0, "") },
            simctl: Simctl { arguments, environment in
                calls.value.withLock { $0.append((arguments, environment)) }
                return Simctl.Output(status: 0, stdout: Data("11111111-2222-3333-4444-555555555555\n".utf8))
            }
        )
        _ = try store.beginCreate("iphone")
        try store.finishCreate("iphone", config: VMConfig(
            os: .iOS, cpus: 0, memory: 0, disk: 0, macAddress: "", guestOSVersion: "27.2 (24B8117)", created: .now,
            recipeSHA256: "a", sourceSHA256: "", ephemeral: true, simulator: device
        ), recipe: Data())
        return store
    }

    /// A device made from another's files writes into that one's on every boot, so a simulator's
    /// clone is a new device of its type and runtime, in a set of its own; a kept one is booted once,
    /// as `create` does, and an ephemeral one pays that as it starts.
    @Test func cloningASimulatorMakesANewDeviceOfItsKind() throws {
        defer { cleanUp() }
        let calls = Calls()
        let store = try simulatorStore(calls: calls)
        let new = "11111111-2222-3333-4444-555555555555"
        let clone = try store.cloneVM("iphone", to: "run") { _ in }
        let made = try #require(clone.config?.simulator)
        #expect(made == SimulatorDevice(udid: new, set: made.set, device: "iPhone 17", deviceType: "t", runtime: "r"))
        #expect(made.set != device.set && clone.config?.ephemeral == false && clone.config?.macAddress == "")
        let set = store.simulatorSet(made.set).path
        #expect(calls.value.withLock { $0.map(\.arguments) } == [
            ["--set", set, "create", "iPhone 17", "t", "r"], ["--set", set, "bootstatus", new, "-b"], ["--set", set, "shutdown", new],
        ])
        calls.value.withLock { $0 = [] }
        let ephemeral = try store.cloneVM("iphone", to: "tmp", ephemeral: true) { _ in }
        let tmp = try #require(ephemeral.config?.simulator)
        #expect(calls.value.withLock { $0.map(\.arguments) } == [["--set", store.simulatorSet(tmp.set).path, "create", "iPhone 17", "t", "r"]])
    }

    @Test func aSimulatorHasNoVMBundleAndNothingToSetButKeep() throws {
        defer { cleanUp() }
        let store = try simulatorStore(calls: Calls())
        let vm = try store.find("iphone")
        #expect(throws: GuestKindError.unavailable(.diskSize, name: "iphone", os: .iOS)) { try vmBundle(at: vm.bundle, config: try #require(vm.config)) }
        #expect(throws: GuestKindError.unavailable(.hardware, name: "iphone", os: .iOS)) { try VMSettings(cpus: 2).apply(to: "iphone", store: store) { _ in } }
        let share = VMShare(name: "tmp", path: "/tmp", readOnly: false)
        #expect(throws: GuestKindError.unavailable(.shares, name: "iphone", os: .iOS)) { try VMSettings(addShares: [share]).apply(to: "iphone", store: store) { _ in } }
        #expect(try !VMSettings(keep: true).apply(to: "iphone", store: store) { _ in }.ephemeral)
    }

    @Test func snapshotsRefuseASimulator() async throws {
        defer { cleanUp() }
        let lifecycle = VMLifecycle(store: try simulatorStore(calls: Calls()), executable: URL(filePath: "/bin/hobo")) { _ in }
        await #expect(throws: GuestKindError.unavailable(.snapshots, name: "iphone", os: .iOS)) { try await lifecycle.saveSnapshot("iphone", tag: "a") }
        await #expect(throws: GuestKindError.unavailable(.snapshots, name: "iphone", os: .iOS)) {
            try await lifecycle.restoreSnapshot("iphone", tag: "a", force: false, startedBy: nil)
        }
    }
}

/// How a simulator's window reads a modifier key's `flagsChanged` event: SimulatorKit takes only
/// a key going down or up, so the window has to say which.
@MainActor
@Suite struct SimulatorModifierKeyTests {
    @Test func aModifierIsDownWhileItsOwnDeviceBitIsSet() {
        let leftShiftDown = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.shift.rawValue | 0x2)
        #expect(SimulatorDeviceView.modifierIsDown(56, flags: leftShiftDown) == true)
        #expect(SimulatorDeviceView.modifierIsDown(56, flags: []) == false)
    }

    @Test func lettingGoOfOneShiftWhileTheOtherIsHeldIsUp() {
        // Right shift still held: the device-independent .shift stays set.
        let rightShiftHeld = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.shift.rawValue | 0x4)
        #expect(SimulatorDeviceView.modifierIsDown(56, flags: rightShiftHeld) == false)
        #expect(SimulatorDeviceView.modifierIsDown(60, flags: rightShiftHeld) == true)
    }

    @Test func capsLockAndFunctionFollowTheirFlags() {
        #expect(SimulatorDeviceView.modifierIsDown(SimulatorDeviceView.capsLock, flags: .capsLock) == true)
        #expect(SimulatorDeviceView.modifierIsDown(63, flags: []) == false)
    }

    @Test func aKeyThatIsntAModifierIsNeither() {
        #expect(SimulatorDeviceView.modifierIsDown(0, flags: .shift) == nil)
    }
}

/// A call Xcode's simulator frameworks refuse, made for real: a device set that is a file. Taking
/// its `NSError` wrongly crashes the process once the pool drains. Needs Xcode, but no simulator.
@MainActor
@Suite(.enabled(if: (try? SimulatorFrameworks.load()) != nil, "needs Xcode's simulator frameworks"))
struct SimulatorFrameworkErrorTests {
    /// What `body` throws, given a file to take for a device set, with the pool drained since.
    private func refusal(_ body: (URL) throws -> Void) throws -> String? {
        let file = FileManager.default.temporaryDirectory.appending(path: "hobo-not-a-set-\(UUID().uuidString)")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return autoreleasepool {
            do {
                try body(file)
                return nil
            } catch {
                return "\(error)"
            }
        }
    }

    @Test func hoboUIReportsWhyADeviceSetWasRefused() throws {
        let message = try #require(try refusal { _ = try SimulatorUIDevice(udid: UUID().uuidString, deviceSet: $0) })
        #expect(message.hasPrefix("CoreSimulator couldn't open the device set"))
        #expect(!message.hasSuffix("no reason given"))
    }

    @Test func theWindowReportsWhyADeviceSetWasRefused() throws {
        let developer = URL(filePath: try SimulatorFrameworks.load().developerDir)
        let message = try #require(
            try refusal { _ = try SimulatorKitDevice(developerDirectory: developer, deviceSet: $0, udid: UUID().uuidString) { _ in } })
        #expect(message.hasPrefix("the simulator frameworks' deviceSetWithPath:error: failed: "))
        #expect(!message.hasSuffix("it returned nothing"))
    }
}
