import Foundation
import HoboControl
@testable import HoboCore
import HoboUICore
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
