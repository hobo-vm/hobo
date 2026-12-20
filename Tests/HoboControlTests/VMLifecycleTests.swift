import CLIOutput
import Foundation
import HoboCore
import Synchronization
import Testing
@testable import HoboControl

/// `stop` and `view` against a fake launchd and a real control socket: which path each takes
/// when the VM process answers, refuses, or is silent.
@Suite struct VMLifecycleTests {
    /// Stands in for `launchctl`: one job, `dev`'s, whose process runs while `pid` is set.
    /// `kill` ends the process unless `killFails`, and every call is recorded. `status` is what
    /// the job's last process exited with.
    final class FakeLaunchctl: Sendable {
        let status: Mutex<Int32> = Mutex(0)
        let label: Mutex<String> = Mutex("")
        let pid: Mutex<Int32?> = Mutex(nil)
        let killFails: Mutex<Bool> = Mutex(false)
        let calls: Mutex<[[String]]> = Mutex([])

        var launchd: Launchd {
            Launchd { arguments in
                self.calls.withLock { $0.append(arguments) }
                switch arguments.first {
                case "list":
                    let pid = self.pid.withLock { $0 }.map(String.init) ?? "-"
                    return (0, "PID\tStatus\tLabel\n\(pid)\t\(self.status.withLock { $0 })\t\(self.label.withLock { $0 })\n")
                case "kill":
                    if self.killFails.withLock({ $0 }) { return (1, "no such process") }
                    self.pid.withLock { $0 = nil }
                    return (0, "")
                default:
                    return (0, "")
                }
            }
        }

        func called(_ verb: String) -> Bool { calls.withLock { $0.contains { $0.first == verb } } }
    }

    let launchctl = FakeLaunchctl()
    let store: VMStore
    let lifecycle: VMLifecycle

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
        lifecycle = VMLifecycle(store: store, executable: URL(filePath: "/bin/hobo")) { _ in }
        let label = store.job(for: "dev").label
        launchctl.label.withLock { $0 = label }
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: store.directory)
        try? FileManager.default.removeItem(at: store.home.root)
    }

    /// A VM process that answers `stop` with `response`, exiting if it is `.accepted`.
    func serve(_ response: ControlResponse) throws -> ControlServer {
        try ControlServer(path: store.job(for: "dev").socket) { [launchctl] request, _ in
            if case .stop = request, response == .accepted { launchctl.pid.withLock { $0 = nil } }
            return response
        }
    }

    @Test func listingSaysWhatARunningVMsProcessIsDoing() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        let server = try serve(.status(VMRunStatus(state: .stopping, pid: 4242, detail: "saving state", windowShown: true)))
        defer { server.close() }
        let summary = try #require(await lifecycle.listing().vms.first)
        #expect(summary.state == .running)
        #expect(summary.windowShown == true)
        #expect(summary.phase == "stopping" && summary.phaseDetail == "saving state")
    }

    @Test func listingHasARunningVMsAddress() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        let server = try serve(.status(VMRunStatus(state: .running, pid: 4242, ipAddress: "192.168.64.5")))
        defer { server.close() }
        let summary = try #require(await lifecycle.listing().vms.first)
        #expect(summary.ipAddress == "192.168.64.5")
    }

    @Test func listingGivesNoPhaseForAVMPlainlyRunning() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        let server = try serve(.status(VMRunStatus(state: .running, pid: 4242)))
        defer { server.close() }
        let summary = try #require(await lifecycle.listing().vms.first)
        #expect(summary.windowShown == false)
        #expect(summary.phase == nil && summary.phaseDetail == nil)
    }

    @Test func listingHasTheLeaseWithoutRenewingIt() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        let requests = Mutex<[ControlRequest]>([])
        let server = try ControlServer(path: store.job(for: "dev").socket) { request, _ in
            requests.withLock { $0.append(request) }
            return .status(VMRunStatus(
                state: .running, pid: 4242, idleTimeoutSeconds: 1800, idleSecondsRemaining: 90, maxLifeSeconds: 10800, lifeSecondsRemaining: 600
            ))
        }
        defer { server.close() }
        let summary = try #require(await lifecycle.listing().vms.first)
        #expect(summary.idleTimeoutSeconds == 1800 && summary.idleSecondsRemaining == 90)
        #expect(summary.maxLifeSeconds == 10800 && summary.lifeSecondsRemaining == 600)
        #expect(requests.withLock { $0 } == [.status])
    }

    @Test func listingSaysWhatStartedARunningVM() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        let starter = VMStarter(pid: 4821, command: "bash run.sh", directory: "/src/app", at: Date(timeIntervalSince1970: 1_800_000_000))
        let server = try serve(.status(VMRunStatus(state: .running, pid: 4242, startedBy: starter)))
        defer { server.close() }
        let summary = try #require(await lifecycle.listing().vms.first)
        #expect(summary.startedBy == starter)
        let json = String(decoding: try CLIJSON.line(summary), as: UTF8.self)
        #expect(json.contains(#""startedBy":{"#) && json.contains(#""pid":4821"#))
    }

    @Test func aStoppedVMsSummaryHasNoIdleTimeoutFields() throws {
        defer { cleanUp() }
        let summary = VMSummary(try store.find("dev"))
        #expect(!String(decoding: try CLIJSON.line(summary), as: UTF8.self).contains("idle"))
    }

    /// Marks `dev` ephemeral, as `clone --ephemeral` leaves it.
    func makeEphemeral() throws {
        let file = store.bundle(for: "dev").appending(path: VMStore.configFile)
        var config = try VMConfig.load(from: file)
        config.ephemeral = true
        try config.write(to: file)
    }

    @Test func startingARunningVMRenewsItsIdleTimeout() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        let requests = Mutex<[ControlRequest]>([])
        let server = try ControlServer(path: store.job(for: "dev").socket) { request, _ in
            requests.withLock { $0.append(request) }
            return .status(VMRunStatus(state: .running, pid: 4242))
        }
        defer { server.close() }
        #expect(try await lifecycle.start("dev", startedBy: nil) == .alreadyRunning(VMRunStatus(state: .running, pid: 4242)))
        #expect(requests.withLock { $0 } == [.renew])
    }

    @Test(arguments: [LeaseLimits(idleTimeout: .off), LeaseLimits(maxLife: .off)])
    func aNormalVMCantHaveALease(limits: LeaseLimits) async throws {
        defer { cleanUp() }
        await #expect(throws: LifecycleError.leaseNeedsEphemeral("dev")) { try await lifecycle.start("dev", leaseLimits: limits, startedBy: nil) }
        launchctl.pid.withLock { $0 = 4242 }
        await #expect(throws: LifecycleError.leaseNeedsEphemeral("dev")) { try await lifecycle.start("dev", leaseLimits: limits, startedBy: nil) }
    }

    /// Refused before the saved state is thrown away.
    @Test func aColdStartWithAnIdleTimeoutOnANormalVMKeepsTheState() async throws {
        defer { cleanUp() }
        try suspend()
        await #expect(throws: LifecycleError.leaseNeedsEphemeral("dev")) {
            try await lifecycle.start("dev", cold: true, leaseLimits: LeaseLimits(idleTimeout: LeaseLimits.standardIdleTimeout), startedBy: nil)
        }
        #expect(isSuspended)
    }

    @Test(arguments: [LeaseLimits(idleTimeout: .after(seconds: 60)), LeaseLimits(maxLife: .after(seconds: 60))])
    func aRunningEphemeralVMsLeaseCantChange(limits: LeaseLimits) async throws {
        defer { cleanUp() }
        try makeEphemeral()
        launchctl.pid.withLock { $0 = 4242 }
        await #expect(throws: LifecycleError.leaseNeedsStop("dev")) { try await lifecycle.start("dev", leaseLimits: limits, startedBy: nil) }
    }

    @Test func listingStillShowsARunningVMWhoseProcessIsSilent() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        let summary = try #require(await lifecycle.listing().vms.first)
        #expect(summary.state == .running)
        #expect(summary.windowShown == nil && summary.phase == nil)
    }

    @Test func listingHasTheDiskUsage() async throws {
        defer { cleanUp() }
        let listing = await lifecycle.listing()
        #expect(listing.vms.map(\.name) == ["dev"])
        #expect(listing.vms.first?.snapshots == [])
        #expect(listing.vms.first?.snapshotBytes == 0)
        #expect(listing.totalBytes > 0)
    }

    @Test func notRunningClearsTheJob() async throws {
        defer { cleanUp() }
        #expect(try await lifecycle.stop("dev", force: false) == .wasNotRunning)
        #expect(launchctl.called("bootout"))
    }

    @Test(arguments: [false, true])
    func acceptedStopWaitsForTheProcessToExit(force: Bool) async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        let server = try serve(.accepted)
        defer { server.close() }
        #expect(try await lifecycle.stop("dev", force: force) == .stopped)
        #expect(!launchctl.called("kill"))
        #expect(launchctl.called("bootout"))
    }

    /// An ephemeral VM's process deletes its bundle as it exits.
    @Test func stopReportsAnEphemeralVMsDeletion() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        let bundle = store.bundle(for: "dev")
        let server = try ControlServer(path: store.job(for: "dev").socket) { [launchctl] _, _ in
            try? FileManager.default.removeItem(at: bundle)
            launchctl.pid.withLock { $0 = nil }
            return .accepted
        }
        defer { server.close() }
        #expect(try await lifecycle.stop("dev", force: false) == .deleted)
    }

    @Test func silentProcessIsReportedWithoutForce() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        await #expect {
            try await lifecycle.stop("dev", force: false)
        } throws: { error in
            guard case LifecycleError.unresponsive("dev", _) = error else { return false }
            return true
        }
        #expect(!launchctl.called("kill"))
    }

    @Test func refusalIsReportedWithoutForce() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        let server = try serve(.error("nope"))
        defer { server.close() }
        await #expect(throws: LifecycleError.refused("dev", "nope")) { try await lifecycle.stop("dev", force: false) }
        #expect(!launchctl.called("kill"))
    }

    @Test func forceKillsASilentProcess() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        #expect(try await lifecycle.stop("dev", force: true) == .stopped)
        #expect(launchctl.calls.withLock { $0 }.contains(["kill", "SIGKILL", "gui/\(getuid())/\(store.job(for: "dev").label)"]))
    }

    /// Makes `dev` an ephemeral VM whose VM process has booted it.
    func makeEphemeralAndStarted() throws {
        let configFile = store.bundle(for: "dev").appending(path: VMStore.configFile)
        var config = try VMConfig.load(from: configFile)
        config.ephemeral = true
        try config.write(to: configFile)
        try Data().write(to: store.bundle(for: "dev").appending(path: VMStore.startedMarker))
    }

    /// A killed VM process can't delete its ephemeral VM as it exits; `stop` finding it again does.
    @Test func forceDeletesAKilledEphemeralVM() async throws {
        defer { cleanUp() }
        try makeEphemeralAndStarted()
        let log = store.job(for: "dev").log
        try Data("x".utf8).write(to: log)
        launchctl.pid.withLock { $0 = 4242 }
        #expect(try await lifecycle.stop("dev", force: true) == .deleted)
        #expect(!FileManager.default.fileExists(atPath: store.bundle(for: "dev").path))
        // As after any failed run, its log stays.
        #expect(FileManager.default.fileExists(atPath: log.path))
    }

    @Test func deleteRefusesARunningVMWithoutForce() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        await #expect(throws: VMStoreError.busy("dev", reason: "running (hobo stop dev)")) { try await lifecycle.delete("dev", force: false) }
        #expect(!launchctl.called("kill"))
        #expect(FileManager.default.fileExists(atPath: store.bundle(for: "dev").path))
    }

    @Test func forceDeleteStopsARunningVMAndDeletesIt() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        // Refuses a graceful stop: delete --force must not wait for the guest to shut down.
        let server = try ControlServer(path: store.job(for: "dev").socket) { [launchctl] request, _ in
            guard case .stop(force: true) = request else { return .error("expected a forced stop") }
            launchctl.pid.withLock { $0 = nil }
            return .accepted
        }
        defer { server.close() }
        try await lifecycle.delete("dev", force: true)
        #expect(!launchctl.called("kill"))
        #expect(!FileManager.default.fileExists(atPath: store.bundle(for: "dev").path))
    }

    @Test func forceDeleteKillsASilentProcess() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        try await lifecycle.delete("dev", force: true)
        #expect(launchctl.called("kill"))
        #expect(!FileManager.default.fileExists(atPath: store.bundle(for: "dev").path))
    }

    /// The bundle must outlive a process that may still be using it, and the error must say why.
    @Test func forceDeleteKeepsAVMItCouldNotStop() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        launchctl.killFails.withLock { $0 = true }
        await #expect(throws: LaunchdError.self) { try await lifecycle.delete("dev", force: true) }
        #expect(FileManager.default.fileExists(atPath: store.bundle(for: "dev").path))
    }

    /// Stopping it deleted it, which mustn't then fail as "not found". The kill keeps the log for a
    /// `stop --force`, but a delete leaves nothing behind.
    @Test func forceDeleteOfAnEphemeralVMLeavesNothingBehind() async throws {
        defer { cleanUp() }
        try makeEphemeralAndStarted()
        let log = store.job(for: "dev").log
        try Data("x".utf8).write(to: log)
        launchctl.pid.withLock { $0 = 4242 }
        try await lifecycle.delete("dev", force: true)
        #expect(!FileManager.default.fileExists(atPath: store.bundle(for: "dev").path))
        #expect(!FileManager.default.fileExists(atPath: log.path))
    }

    @Test func forceDeleteOfAStoppedVMStopsNothing() async throws {
        defer { cleanUp() }
        try await lifecycle.delete("dev", force: true)
        #expect(!launchctl.called("kill"))
        #expect(!FileManager.default.fileExists(atPath: store.bundle(for: "dev").path))
    }

    @Test func forceDeleteDeletesASuspendedVM() async throws {
        defer { cleanUp() }
        try suspend()
        try await lifecycle.delete("dev", force: true)
        #expect(!FileManager.default.fileExists(atPath: store.bundle(for: "dev").path))
    }

    @Test func forceDeleteRefusesAVMBeingBuilt() async throws {
        defer { cleanUp() }
        _ = try store.beginCreate("new")
        await #expect(throws: VMStoreError.busy("new", reason: "being built")) { try await lifecycle.delete("new", force: true) }
        #expect(FileManager.default.fileExists(atPath: store.bundle(for: "new").path))
    }

    @Test func forceKillsARefusingProcess() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        let server = try serve(.error("speaks protocol 2"))
        defer { server.close() }
        #expect(try await lifecycle.stop("dev", force: true) == .stopped)
        #expect(launchctl.called("kill"))
    }

    @Test func tailKeepsTheLastLines() throws {
        defer { cleanUp() }
        let log = store.directory.appending(path: "dev.log")
        try (1...30).map { "line \($0)" }.joined(separator: "\n").appending("\n").write(to: log, atomically: true, encoding: .utf8)
        #expect(VMLifecycle.tail(of: log, lines: 3) == "line 28\nline 29\nline 30")
        #expect(VMLifecycle.tail(of: log.appending(path: "missing")).isEmpty)
    }

    @Test func viewRefusesAStoppedVM() async throws {
        defer { cleanUp() }
        await #expect(throws: LifecycleError.notRunning("dev")) { try await lifecycle.view("dev") }
    }

    @Test func viewAsksTheVMProcessForTheWindow() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        let requests: Mutex<[ControlRequest]> = Mutex([])
        let server = try ControlServer(path: store.job(for: "dev").socket) { request, _ in
            requests.withLock { $0.append(request) }
            return .accepted
        }
        defer { server.close() }
        try await lifecycle.view("dev")
        #expect(requests.withLock { $0 } == [.view()])
    }

    @Test func viewReportsARefusal() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        let server = try serve(.error("dev is shutting down"))
        defer { server.close() }
        await #expect(throws: LifecycleError.refused("dev", "dev is shutting down")) { try await lifecycle.view("dev") }
    }

    @Test func viewReportsASilentProcess() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        await #expect { try await lifecycle.view("dev") } throws: { error in
            guard case LifecycleError.unresponsive("dev", _) = error else { return false }
            return true
        }
    }

    @Test(arguments: [false, true])
    func startingARunningVMShowsItsWindowOnlyWithGUI(gui: Bool) async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        let status = VMRunStatus(state: .running, pid: 4242)
        let requests: Mutex<[ControlRequest]> = Mutex([])
        let server = try ControlServer(path: store.job(for: "dev").socket) { request, _ in
            requests.withLock { $0.append(request) }
            return request == .renew ? .status(status) : .accepted
        }
        defer { server.close() }
        #expect(try await lifecycle.start("dev", gui: gui, startedBy: nil) == .alreadyRunning(status))
        #expect(requests.withLock { $0 } == (gui ? [.view(), .renew] : [.renew]))
    }

    @Test func sharesCantBeAddedToARunningVM() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        let share = VMShare(name: "tmp", path: "/tmp", readOnly: false)
        let refusal = LifecycleError.sharesNeedStop("dev", stop: "hobo stop dev first")
        await #expect(throws: refusal) { try await lifecycle.start("dev", shares: [share], startedBy: nil) }
        #expect(
            refusal.description
                == "dev is already running, and shares can't be added to a running VM "
                + "(hobo stop dev first; or hobo set dev --share while it's stopped)"
        )
    }

    /// Stopping an ephemeral VM deletes it, so the refusal mustn't offer a bare stop as the way to add a share.
    @Test func sharesRefusalSaysAStopDeletesARunningEphemeralVM() async throws {
        defer { cleanUp() }
        try makeEphemeral()
        launchctl.pid.withLock { $0 = 4242 }
        let share = VMShare(name: "tmp", path: "/tmp", readOnly: false)
        let refusal = LifecycleError.sharesNeedStop(
            "dev", stop: "hobo stop dev deletes it, since it is ephemeral, unless hobo set dev --keep comes first"
        )
        await #expect(throws: refusal) { try await lifecycle.start("dev", shares: [share], startedBy: nil) }
        #expect(
            refusal.description
                == "dev is already running, and shares can't be added to a running VM "
                + "(hobo stop dev deletes it, since it is ephemeral, unless hobo set dev --keep comes first; "
                + "or hobo set dev --share while it's stopped)"
        )
    }

    /// Gives `dev` saved state, as a suspend leaves it, recording `shares`; nil leaves out `run.json`.
    func suspend(shares: [VMShare]? = []) throws {
        let directory = SavedState.directory(in: store.bundle(for: "dev"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data(repeating: 1, count: 4096).write(to: directory.appending(path: SavedState.stateFile))
        if let shares { try SuspendedRun(shares: shares, suspendedAt: .now).write(to: directory.appending(path: SavedState.runFile)) }
    }

    var isSuspended: Bool { SavedState.load(in: store.bundle(for: "dev")) != nil }

    @Test(arguments: [false, true])
    func stopRefusesASuspendedVM(force: Bool) async throws {
        defer { cleanUp() }
        try suspend()
        await #expect(throws: LifecycleError.suspended("dev")) { try await lifecycle.stop("dev", force: force) }
        #expect(isSuspended)
    }

    @Test func runSharesCantBeAddedToAResumingVM() async throws {
        defer { cleanUp() }
        try suspend()
        let share = VMShare(name: "tmp", path: "/tmp", readOnly: false)
        await #expect(throws: LifecycleError.sharesNeedCold("dev")) { try await lifecycle.start("dev", shares: [share], startedBy: nil) }
        #expect(isSuspended)
    }

    @Test func resumeNeedsTheRecordedShareFolders() async throws {
        defer { cleanUp() }
        try suspend(shares: [VMShare(name: "gone", path: "/nonexistent-\(UUID().uuidString)", readOnly: false)])
        await #expect { try await lifecycle.start("dev", startedBy: nil) } throws: { error in
            guard case LifecycleError.cantResume("dev", let reason) = error else { return false }
            return reason.contains("nonexistent")
        }
        #expect(isSuspended)
    }

    @Test func resumeNeedsARunFile() async throws {
        defer { cleanUp() }
        try suspend(shares: nil)
        await #expect(throws: LifecycleError.cantResume("dev", "its run.json is unreadable")) { try await lifecycle.start("dev", startedBy: nil) }
    }

    /// The test binary lacks the virtualization entitlement, so this start fails, and must do so
    /// before it discards anything.
    @Test func coldStartKeepsTheStateIfItCantBoot() async throws {
        defer { cleanUp() }
        try suspend()
        await #expect(throws: LifecycleError.unsigned("/bin/hobo")) { try await lifecycle.start("dev", cold: true, startedBy: nil) }
        #expect(isSuspended)
    }

    /// VZ's refusal for Apple's limit reaches `start` as the VM process's exit status, and is the
    /// error the slot check gives, so `--wait-for-slot` waits on both. It names no VM here: the
    /// VMs holding the slots are another app's.
    @Test func aVMProcessRefusedForTheMacVMLimitIsTheLimitError() async throws {
        defer { cleanUp() }
        let job = store.job(for: "dev")
        launchctl.status.withLock { $0 = VMLifecycle.macVMLimitExitStatus }
        let refusal = await #expect(throws: LifecycleError.self) {
            _ = try await lifecycle.waitUntilRunning("dev", job: job, timeout: .seconds(30), launchGrace: .zero)
        }
        #expect(refusal == .macVMLimit(running: []))
        #expect(refusal?.description.contains("counting other apps' (VirtualBuddy, UTM, Parallels), and 2 are running: stopping one") == true)
        #expect(LifecycleError.macVMLimit(running: ["one"]).description.contains("and 2 are running, one among them: ") == true)

        // Any other exit is still reported with its status.
        launchctl.status.withLock { $0 = 1 }
        await #expect(throws: LifecycleError.exited("dev", 1, "")) {
            _ = try await lifecycle.waitUntilRunning("dev", job: job, timeout: .seconds(30), launchGrace: .zero)
        }
    }

    /// Its process runs on, with nothing left that could find it to stop it.
    @Test func aVMDeletedWhileItStartsFailsTheStartAndStopsItsProcess() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        try FileManager.default.removeItem(at: store.bundle(for: "dev"))
        await #expect(throws: LifecycleError.deletedWhileStarting("dev")) {
            _ = try await lifecycle.waitUntilRunning("dev", job: store.job(for: "dev"), timeout: .seconds(30), bundleGoneGrace: .zero)
        }
        #expect(launchctl.called("bootout"))
    }

    /// A failed boot deletes its ephemeral VM just before it exits, and the exit is what's reported.
    @Test func aVMThatDeletesItselfAsItExitsReportsTheExit() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        launchctl.status.withLock { $0 = 1 }
        try FileManager.default.removeItem(at: store.bundle(for: "dev"))
        let exit = Task { [launchctl] in
            try await Task.sleep(for: .milliseconds(200))
            launchctl.pid.withLock { $0 = nil }
        }
        await #expect(throws: LifecycleError.exited("dev", 1, "")) {
            _ = try await lifecycle.waitUntilRunning("dev", job: store.job(for: "dev"), timeout: .seconds(30), bundleGoneGrace: .seconds(20))
        }
        try await exit.value
    }

    /// `start --wait-for-slot` tries again for as long as the limit refuses, says once who holds
    /// the slots, and says again when that changes, but not when only their time left does.
    @Test func waitingForAMacSlotTriesUntilOneIsFree() async throws {
        defer { cleanUp() }
        let logged = Mutex<[String]>([])
        let lifecycle = VMLifecycle(store: store, executable: URL(filePath: "/bin/hobo")) { line in logged.withLock { $0.append(line) } }
        let refusals: Mutex<[[String]]> = Mutex([["one", "two"], ["one", "two"], ["one"], []])
        let waits = Mutex<[Bool]>([])
        let remaining = Mutex(1800)
        let started = try await lifecycle.waitingForMacSlot(
            poll: .milliseconds(1),
            status: { name in
                name == "one" ? VMRunStatus(state: .running, pid: 1, idleTimeoutSeconds: 1800, idleSecondsRemaining: remaining.withLock { $0 -= 60; return $0 }) : nil
            },
            waiting: { now in waits.withLock { $0.append(now) } }
        ) {
            if let running = refusals.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { throw LifecycleError.macVMLimit(running: running) }
            return "dev-1234"
        }
        #expect(started == "dev-1234")
        #expect(logged.withLock { $0 } == [
            "Waiting for a macOS VM slot, held by:\n  one: deleted after 29m more idle\n  two: its VM process isn't answering",
            "Waiting for a macOS VM slot, held by:\n  one: deleted after 27m more idle\n"
                + "  1 VM outside this store, in another hobo store or another app (VirtualBuddy, UTM, Parallels), which hobo can't see",
            "Waiting for a macOS VM slot, held by:\n"
                + "  2 VMs outside this store, in another hobo store or another app (VirtualBuddy, UTM, Parallels), which hobo can't see",
        ])
        #expect(waits.withLock { $0 } == [true, false, true, false, true, false, true, false])
    }

    /// Each holder says what started it and how long it has left, whatever state its timeout is in.
    @Test func aMacSlotHolderSaysWhatStartedItAndItsTimeLeft() {
        let now = Date.now
        let starter = VMStarter(pid: 7, command: "make vm-test", directory: "/src/app", at: now)
        let report = MacSlotHolder.report([
            MacSlotHolder(name: "one", status: VMRunStatus(state: .running, pid: 1, idleTimeoutSeconds: 7200, idleSecondsRemaining: 5400, startedBy: starter)),
            MacSlotHolder(name: "two", status: VMRunStatus(state: .running, pid: 2, idleTimeoutSeconds: 7200)),
            MacSlotHolder(name: "keeper", status: VMRunStatus(state: .running, pid: 3)),
            MacSlotHolder(name: "going", status: VMRunStatus(state: .stopping, pid: 4, idleTimeoutSeconds: 7200)),
            MacSlotHolder(name: "kept-going", status: VMRunStatus(state: .stopping, pid: 5)),
            MacSlotHolder(name: "old", status: VMRunStatus(
                state: .running, pid: 6, idleTimeoutSeconds: 7200, idleSecondsRemaining: 5400, maxLifeSeconds: 10800, lifeSecondsRemaining: 600
            )),
            MacSlotHolder(name: "watched", status: VMRunStatus(state: .running, pid: 7, idleTimeoutSeconds: 7200, maxLifeSeconds: 10800, lifeSecondsRemaining: 600)),
            MacSlotHolder(name: "young", status: VMRunStatus(
                state: .running, pid: 8, idleTimeoutSeconds: 1800, idleSecondsRemaining: 600, maxLifeSeconds: 10800, lifeSecondsRemaining: 9000
            )),
        ], now: now)
        #expect(report == [
            "  one: \(starter.text(now: now)); deleted after 1h 30m more idle",
            "  two: in use, so its idle timeout isn't counting",
            "  keeper: no idle timeout or maximum life, so it runs until stopped",
            "  going: stopping",
            "  kept-going: stopping",
            "  old: deleted in 10m, at its maximum life",
            "  watched: deleted in 10m, at its maximum life",
            "  young: deleted after 10m more idle",
        ])
    }

    /// `--wait-timeout` gives up once it has passed, with the same report of who holds the slots.
    @Test func waitingForAMacSlotGivesUpAfterTheTimeout() async throws {
        defer { cleanUp() }
        let tries = Mutex(0)
        let refusal = await #expect(throws: LifecycleError.self) {
            try await lifecycle.waitingForMacSlot(poll: .milliseconds(1), timeout: WholeDuration(seconds: 1), status: { _ in nil }) {
                tries.withLock { $0 += 1 }
                throw LifecycleError.macVMLimit(running: ["one", "two"])
            }
        }
        #expect(refusal == .macSlotWaitTimedOut(
            after: "1s", holders: ["  one: its VM process isn't answering", "  two: its VM process isn't answering"]
        ))
        #expect(refusal?.description == "gave up after 1s waiting for a macOS VM slot, held by:\n"
            + "  one: its VM process isn't answering\n  two: its VM process isn't answering")
        // It tried for the whole second, not once.
        #expect(tries.withLock { $0 } > 10)
    }

    /// Only the limit is waited on: a start that fails for anything else fails at once.
    @Test func waitingForAMacSlotThrowsAnyOtherError() async throws {
        defer { cleanUp() }
        let tries = Mutex(0)
        await #expect(throws: LifecycleError.unsigned("/bin/hobo")) {
            try await lifecycle.waitingForMacSlot(poll: .milliseconds(1)) {
                tries.withLock { $0 += 1 }
                _ = try await lifecycle.start("dev", startedBy: nil)
            }
        }
        #expect(tries.withLock { $0 } == 1)
    }

    @Test func suspendWaitsForTheSavedState() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        let server = try ControlServer(path: store.job(for: "dev").socket) { [launchctl] request, _ in
            guard request == .suspend else { return .error("unexpected \(request)") }
            try? suspend()
            launchctl.pid.withLock { $0 = nil }
            return .accepted
        }
        defer { server.close() }
        guard case .suspended(let bytes) = try await lifecycle.suspend("dev") else { Issue.record("not suspended"); return }
        #expect(bytes >= 4096)
        #expect(launchctl.called("bootout"))
    }

    @Test func suspendReportsAFailedSave() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        let server = try serve(.error("suspending dev failed: no space"))
        defer { server.close() }
        await #expect(throws: LifecycleError.refused("dev", "suspending dev failed: no space")) { try await lifecycle.suspend("dev") }
    }

    @Test func suspendReportsAProcessThatExitsWithoutState() async throws {
        defer { cleanUp() }
        launchctl.pid.withLock { $0 = 4242 }
        let server = try ControlServer(path: store.job(for: "dev").socket) { [launchctl] _, _ in
            launchctl.pid.withLock { $0 = nil }
            return .accepted
        }
        defer { server.close() }
        await #expect { try await lifecycle.suspend("dev") } throws: { error in
            guard case LifecycleError.exited("dev", _, _) = error else { return false }
            return true
        }
    }

    @Test func suspendOfAStoppedOrSuspendedVMDoesNothing() async throws {
        defer { cleanUp() }
        #expect(try await lifecycle.suspend("dev") == .wasNotRunning)
        try suspend()
        guard case .alreadySuspended = try await lifecycle.suspend("dev") else { Issue.record("not already suspended"); return }
    }

    @Test func discardReportsWhetherThereWasState() throws {
        defer { cleanUp() }
        #expect(try lifecycle.discard("dev") == .notSuspended)
        try suspend()
        #expect(try lifecycle.discard("dev") == .discarded)
        #expect(!isSuspended)
        // Clears a failed resume's exit status, so the VM shows as stopped, not crashed.
        #expect(launchctl.called("bootout"))
    }

    /// With its saved state gone, a suspended ephemeral VM that had run has stopped, so it goes.
    @Test func discardDeletesAnEphemeralVM() throws {
        defer { cleanUp() }
        try makeEphemeralAndStarted()
        try suspend()
        #expect(try lifecycle.discard("dev") == .deleted)
        #expect(!FileManager.default.fileExists(atPath: store.bundle(for: "dev").path))
    }

    @Test func runSharesGoToTheVMProcess() {
        let shares = [VMShare(name: "a", path: "/x/a", readOnly: false), VMShare(name: "b", path: "/x/b", readOnly: true)]
        let arguments = VMLifecycle.runArguments(executable: URL(filePath: "/bin/hobo"), name: "dev", gui: false, shares: shares)
        #expect(arguments == ["/bin/hobo", "_vm-run", "dev", "--share", "/x/a", "--share", "/x/b:ro"])
    }

    /// Left out unless given, so the VM process applies the standard timeout, and only if ephemeral.
    @Test func aRunsLeaseLimitsGoToTheVMProcess() throws {
        func arguments(_ limits: LeaseLimits) -> [String] {
            VMLifecycle.runArguments(executable: URL(filePath: "/bin/hobo"), name: "dev", gui: false, leaseLimits: limits)
        }
        #expect(arguments(LeaseLimits()) == ["/bin/hobo", "_vm-run", "dev"])
        #expect(arguments(LeaseLimits(idleTimeout: .off)) == ["/bin/hobo", "_vm-run", "dev", "--idle-timeout", "off"])
        #expect(arguments(LeaseLimits(idleTimeout: .after(seconds: 90))) == ["/bin/hobo", "_vm-run", "dev", "--idle-timeout", "90s"])
        #expect(arguments(LeaseLimits(maxLife: .after(seconds: 28800))) == ["/bin/hobo", "_vm-run", "dev", "--max-life", "8h"])
    }

    @Test func whatStartedARunGoesToTheVMProcess() throws {
        let starter = VMStarter(pid: 4821, command: "bash 'run it.sh'", directory: "/src/my app", at: Date(timeIntervalSince1970: 1_800_000_000))
        let arguments = VMLifecycle.runArguments(executable: URL(filePath: "/bin/hobo"), name: "dev", gui: false, startedBy: starter)
        #expect(arguments.prefix(4) == ["/bin/hobo", "_vm-run", "dev", "--started-by"])
        #expect(try VMStarter(argument: arguments[4]) == starter)
    }

    @Test(arguments: [false, true])
    func onlyGUIStartsAskTheVMProcessForAWindow(gui: Bool) {
        let arguments = VMLifecycle.runArguments(executable: URL(filePath: "/bin/hobo"), name: "dev", gui: gui)
        #expect(arguments == ["/bin/hobo", "_vm-run", "dev"] + (gui ? ["--gui"] : []))
        let quiet = VMLifecycle.runArguments(executable: URL(filePath: "/bin/hobo"), name: "dev", gui: gui, activate: false)
        #expect(quiet == ["/bin/hobo", "_vm-run", "dev"] + (gui ? ["--gui", "--no-activate"] : []))
    }
}

@Suite struct LifecycleResultJSONTests {
    private func json(_ value: some Encodable) throws -> String { String(decoding: try CLIJSON.line(value), as: UTF8.self) }

    @Test func startResults() throws {
        let status = VMRunStatus(state: .running, pid: 42, ipAddress: "192.168.64.5")
        #expect(try json(VMLifecycle.StartResult.started(status))
            == #"{"outcome":"started","status":{"ipAddress":"192.168.64.5","pid":42,"state":"running","windowShown":false}}"#)
        #expect(try json(VMLifecycle.StartResult.resumed(status))
            == #"{"outcome":"resumed","status":{"ipAddress":"192.168.64.5","pid":42,"state":"running","windowShown":false}}"#)
        #expect(try json(VMLifecycle.StartResult.alreadyRunning(nil)) == #"{"outcome":"alreadyRunning"}"#)
        #expect(try json(NamedResult(name: "dev-3f9a", result: VMLifecycle.StartResult.started(status)))
            == #"{"name":"dev-3f9a","outcome":"started","status":{"ipAddress":"192.168.64.5","pid":42,"state":"running","windowShown":false}}"#)
    }

    @Test func stopResults() throws {
        #expect(try json(VMLifecycle.StopResult.stopped) == #"{"outcome":"stopped"}"#)
        #expect(try json(VMLifecycle.StopResult.deleted) == #"{"outcome":"deleted"}"#)
        #expect(try json(VMLifecycle.StopResult.wasNotRunning) == #"{"outcome":"wasNotRunning"}"#)
    }

    @Test func suspendResults() throws {
        #expect(try json(VMLifecycle.SuspendResult.suspended(savedStateBytes: 7)) == #"{"outcome":"suspended","savedStateBytes":7}"#)
        #expect(try json(VMLifecycle.SuspendResult.alreadySuspended(savedStateBytes: 7))
            == #"{"outcome":"alreadySuspended","savedStateBytes":7}"#)
        #expect(try json(VMLifecycle.SuspendResult.wasNotRunning) == #"{"outcome":"wasNotRunning"}"#)
    }

    @Test func discardResults() throws {
        #expect(try json(VMLifecycle.DiscardResult.discarded) == #"{"outcome":"discarded"}"#)
        #expect(try json(VMLifecycle.DiscardResult.deleted) == #"{"outcome":"deleted"}"#)
        #expect(try json(VMLifecycle.DiscardResult.notSuspended) == #"{"outcome":"notSuspended"}"#)
    }

    /// `stop`, `suspend` and `discard` print their results with the VM's name, as `start` does.
    @Test func resultsTakeTheVMsName() throws {
        #expect(try json(NamedResult(name: "dev", result: VMLifecycle.StopResult.stopped)) == #"{"name":"dev","outcome":"stopped"}"#)
        #expect(try json(NamedResult(name: "dev", result: VMLifecycle.SuspendResult.suspended(savedStateBytes: 7)))
            == #"{"name":"dev","outcome":"suspended","savedStateBytes":7}"#)
        #expect(try json(NamedResult(name: "dev", result: VMLifecycle.DiscardResult.discarded)) == #"{"name":"dev","outcome":"discarded"}"#)
    }
}
