import Foundation
import HoboControl
import HoboCore
import Synchronization
import Testing
@testable import HoboVM

/// `hobo clone` and `start --ephemeral` against a store with a fake launchd and stand-in platform
/// files. Needs no VM, so it runs without HOBO_INTEGRATION.
@Suite struct VMCloneTests {
    let store: VMStore
    /// What `launchctl list` prints: no jobs, until a test adds a running VM's.
    let jobs = VMSettingsApplyTests.JobList()
    let config = VMConfig(
        os: .macOS, cpus: 4, memory: 8 << 30, disk: 80 << 30, macAddress: "5a:00:00:00:00:01",
        guestOSVersion: "27.2.0 (26B123)", created: Date(timeIntervalSince1970: 1_800_000_000),
        recipeSHA256: String(repeating: "a", count: 64), sourceSHA256: String(repeating: "b", count: 64)
    )

    init() throws {
        let temp = FileManager.default.temporaryDirectory
        store = VMStore(
            directory: temp.appending(path: "hobo-vms-\(UUID().uuidString)"),
            home: HoboHome(root: temp.appending(path: "hobo-home-\(UUID().uuidString)")),
            launchd: Launchd { [jobs] arguments in (0, arguments == ["list"] ? jobs.value.withLock { $0 } : "") }
        )
        _ = try store.beginCreate("dev")
        for name in MacVMBundle.platformFiles {
            try Data(name.utf8).write(to: store.bundle(for: "dev").appending(path: name))
        }
        try store.finishCreate("dev", config: config, recipe: Data())
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: store.directory)
        try? FileManager.default.removeItem(at: store.home.root)
    }

    /// Every platform file is copied except the machine identifier, which is new.
    @Test func cloneCopiesThePlatformFilesWithANewMachineIdentifier() throws {
        defer { cleanUp() }
        let vm = try store.cloneVM("dev", to: "exp") { _ in }
        let source = store.bundle(for: "dev")
        for name in MacVMBundle.platformFiles {
            let copied = try Data(contentsOf: vm.bundle.appending(path: name))
            if name == "machine-identifier.bin" {
                #expect(copied != Data(name.utf8))
            } else {
                #expect(try copied == Data(contentsOf: source.appending(path: name)), "\(name)")
            }
        }
        guard case .stopped(let cloned) = vm.status else { Issue.record("not stopped: \(vm.status)"); return }
        #expect(cloned.macAddress != config.macAddress && !cloned.ephemeral)
    }

    /// The integration tests clone a kept VM from the real store into their own: the clone lands in
    /// this store, and the source stays where it was.
    @Test func cloneTakesItsSourceFromAnotherStore() throws {
        defer { cleanUp() }
        let other = VMStore(directory: store.directory.appending(path: "other"), home: store.home, launchd: store.launchd)
        defer { try? FileManager.default.removeItem(at: other.directory) }
        let vm = try other.cloneVM("dev", from: store, to: "exp") { _ in }
        #expect(vm.bundle.deletingLastPathComponent().standardizedFileURL == other.directory.standardizedFileURL)
        #expect(try other.find("exp").name == "exp")
        #expect(throws: (any Error).self) { try other.find("dev") }
        #expect(try store.find("dev").name == "dev")
        #expect(throws: (any Error).self) { try store.find("exp") }
    }

    /// A clone whose VM process never ran can't delete itself, so `startEphemeral` does.
    @Test func anEphemeralCloneThatFailsToStartIsDeleted() async throws {
        defer { cleanUp() }
        let missing = VMShare(name: "gone", path: "/nonexistent-\(UUID().uuidString)", readOnly: false)
        await #expect(throws: (any Error).self) {
            _ = try await VMLifecycle(store: store) { _ in }.startEphemeral(from: "dev", shares: [missing], startedBy: nil)
        }
        #expect(store.list().map(\.name) == ["dev"])
    }

    /// With Apple's two macOS VMs already running, the start would only be refused once the clone
    /// was made and booting, so it is refused first. A running Linux guest takes no slot.
    @Test func anEphemeralStartWithNoMacSlotFreeMakesNoClone() async throws {
        defer { cleanUp() }
        for (index, name) in ["one", "two"].enumerated() {
            _ = try store.cloneVM("dev", to: name) { _ in }
            jobs.value.withLock { $0 += "\(100 + index)\t0\t\(store.job(for: name).label)\n" }
        }
        let lifecycle = VMLifecycle(store: store) { _ in }
        await #expect(throws: LifecycleError.macVMLimit(running: ["one", "two"])) {
            _ = try await lifecycle.startEphemeral(from: "dev", startedBy: nil)
        }
        #expect(store.list().map(\.name) == ["dev", "one", "two"])
        // A plain start is refused the same way, and says which VMs hold the slots.
        let refusal = await #expect(throws: LifecycleError.self) { _ = try await lifecycle.start("dev", startedBy: nil) }
        #expect(refusal == .macVMLimit(running: ["one", "two"]))
        #expect(refusal?.description.contains("at most 2 macOS VMs at once, and one and two are running") == true)

        var linux = config
        linux.os = .linux
        #expect(throws: Never.self) { try lifecycle.checkMacSlot(for: linux) }

        try linux.write(to: store.bundle(for: "two").appending(path: VMStore.configFile))
        #expect(throws: Never.self) { try lifecycle.checkMacSlot(for: config) }
    }
}
