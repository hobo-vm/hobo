import Foundation
import HoboControl
@testable import HoboCore
import HoboUICore
import Synchronization
import Testing
@testable import HoboVM

@Suite struct AndroidControlsTests {
    /// What a real emulator was seen to turn to. A tablet is made to be held on its side, so each
    /// way up is a quarter turn on from a phone's.
    @Test func gravityPullsFromTheSideTheDeviceIsHeldBy() {
        #expect(AndroidControls.gravity(.portrait, wide: false) == "0:9.81:0")
        #expect(AndroidControls.gravity(.landscapeLeft, wide: false) == "9.81:0:0")
        #expect(AndroidControls.gravity(.landscapeRight, wide: false) == "-9.81:0:0")
        #expect(AndroidControls.gravity(.landscapeLeft, wide: true) == "0:9.81:0")
        #expect(AndroidControls.gravity(.portrait, wide: true) == "-9.81:0:0")
        #expect(AndroidControls.gravity(.upsideDown, wide: true) == "9.81:0:0")
    }
}

/// An emulator in a store, with no SDK behind it.
@Suite struct AndroidStoreTests {
    let work = URL(filePath: "/tmp/hobo-\(UUID().uuidString.prefix(8))")

    private func cleanUp() { try? FileManager.default.removeItem(at: work) }

    private func emulatorStore() throws -> VMStore {
        let store = VMStore(directory: work.appending(path: "vms"), home: HoboHome(root: work.appending(path: "home")), launchd: Launchd { _ in (0, "") })
        let bundle = try store.beginCreate("droid")
        let avd = try AndroidAVD.make(in: bundle)
        try Data("what it holds".utf8).write(to: avd.device.appending(path: "userdata-qemu.img.qcow2"))
        try store.finishCreate("droid", config: VMConfig(
            os: .android, cpus: 4, memory: 4 << 30, disk: 8 << 30, macAddress: "", guestOSVersion: "16 (API 36)", created: .now,
            recipeSHA256: "a", sourceSHA256: "", android: AndroidDevice(apiLevel: "36", variant: "default", device: "Pixel 9")
        ), recipe: Data())
        return store
    }

    /// Unlike a simulator's, an emulator's clone holds what its source did.
    @Test func aCloneIsACopyWithAnIDOfItsOwn() throws {
        defer { cleanUp() }
        let store = try emulatorStore()
        let clone = try store.cloneVM("droid", to: "run", ephemeral: true) { _ in }
        let source = try #require(AndroidAVD(in: store.bundle(for: "droid"))), copy = try #require(AndroidAVD(in: clone.bundle))
        #expect(copy.id != source.id && clone.config?.ephemeral == true && clone.config?.macAddress == "")
        #expect(clone.config?.android == AndroidDevice(apiLevel: "36", variant: "default", device: "Pixel 9"))
        #expect(try String(contentsOf: copy.device.appending(path: "userdata-qemu.img.qcow2"), encoding: .utf8) == "what it holds")
    }

    @Test func itsCPUsAndMemoryChangeAndItsDiskAndSharesDont() throws {
        defer { cleanUp() }
        let store = try emulatorStore()
        let set = try VMSettings(cpus: 2, memory: ByteSize(parsing: "3GB")).apply(to: "droid", store: store) { _ in }
        #expect(set.cpus == 2 && set.memory == 3 << 30)
        #expect(throws: GuestKindError.unavailable(.diskSize, name: "droid", os: .android)) {
            try VMSettings(disk: ByteSize(parsing: "20GB")).apply(to: "droid", store: store) { _ in }
        }
        let share = VMShare(name: "tmp", path: "/tmp", readOnly: false)
        #expect(throws: GuestKindError.unavailable(.shares, name: "droid", os: .android)) {
            try VMSettings(addShares: [share]).apply(to: "droid", store: store) { _ in }
        }
    }

    /// Refused before hobo's process starts, so nothing is left to clean up.
    @Test func lifecycleVerbsItHasNoCounterpartForRefuseIt() async throws {
        defer { cleanUp() }
        let lifecycle = VMLifecycle(store: try emulatorStore(), executable: URL(filePath: "/bin/hobo")) { _ in }
        func refusal(_ feature: GuestFeature) -> GuestKindError { .unavailable(feature, name: "droid", os: .android) }
        await #expect(throws: refusal(.window)) { try await lifecycle.start("droid", gui: true, startedBy: nil) }
        await #expect(throws: refusal(.coldStart)) { try await lifecycle.start("droid", cold: true, startedBy: nil) }
        await #expect(throws: refusal(.suspend)) { try await lifecycle.suspend("droid") }
        await #expect(throws: refusal(.snapshots)) { try await lifecycle.saveSnapshot("droid", tag: "a") }
    }
}

/// `hobo app` in an emulator, against an adb that answers as Android does.
@Suite struct AndroidAppsTests {
    /// What adb was asked to run, and answers each Android shell script with `answer`.
    final class Guest: Sendable {
        let scripts = Mutex<[String]>([])
        let answer: @Sendable (String) -> HostTool.Output

        init(_ answer: @escaping @Sendable (String) -> HostTool.Output) { self.answer = answer }

        var apps: AndroidApps {
            AndroidApps(adb: Adb(executable: URL(filePath: "/sdk/adb"), ports: AndroidPorts(console: 5700)) { [self] arguments, _ in
                let script = arguments.last ?? ""
                scripts.withLock { $0.append(script) }
                return answer(script)
            })
        }
    }

    private static func said(_ text: String) -> HostTool.Output { HostTool.Output(status: 0, stdout: Data(text.utf8)) }

    /// Android as it answers for an installed app with a launcher screen; `started` is what `am start` prints.
    private static func android(started: String = "Status: ok\nComplete\n") -> Guest {
        Guest { script in
            if script.hasPrefix("cmd package resolve-activity") { return said("priority=0 preferredOrder=0\ncom.example.app/.MainActivity\n") }
            if script.hasPrefix("am start") { return said(started) }
            if script.hasPrefix("pidof") { return said("4321\n") }
            return said("")
        }
    }

    @Test func aLaunchOpensTheLauncherScreenAndReportsItsProcess() async throws {
        let guest = Self.android()
        let printed = Mutex(Data())
        let status = try await guest.apps.run(.launch(bundleID: "com.example.app", arguments: ["--es", "k", "a b"])) { _, data in
            printed.withLock { $0.append(data) }
        }
        #expect(status == 0)
        #expect(try JSONDecoder().decode(AppLaunch.self, from: printed.withLock { $0 }) == AppLaunch(bundleID: "com.example.app", pid: 4321))
        let start = try #require(guest.scripts.withLock { $0 }.first { $0.hasPrefix("am start") })
        #expect(start.hasSuffix(" -n 'com.example.app/.MainActivity' '--es' 'k' 'a b'"))
    }

    @Test func anAppWithNoLauncherScreenIsSaidToHaveNone() async {
        let guest = Guest { _ in Self.said("No activity found\n") }
        await #expect(throws: AndroidError.noLauncher("com.example.app")) {
            try await guest.apps.run(.launch(bundleID: "com.example.app")) { _, _ in }
        }
    }

    /// am exits 0 for some failures, which it says only in what it prints.
    @Test func aStartAmRefusesFailsWithWhatItSaid() async {
        let guest = Self.android(started: "Starting: Intent { }\nError: Activity not started, unable to resolve Intent\n")
        await #expect(throws: AndroidError.failed("launching com.example.app", 0, "Error: Activity not started, unable to resolve Intent")) {
            try await guest.apps.run(.launch(bundleID: "com.example.app")) { _, _ in }
        }
    }

    /// A package name goes into Android's shell, so one that isn't a package name never reaches it.
    @Test func aBadPackageNameRunsNothing() async {
        let guest = Self.android()
        for app in [GuestApp.launch(bundleID: "a.b; reboot"), .terminate(bundleID: "a.b && x"), .uninstall(bundleID: "$(x).b")] {
            await #expect(throws: GuestAppError.self) { try await guest.apps.run(app) { _, _ in } }
        }
        #expect(guest.scripts.withLock { $0 }.isEmpty)
    }
}
