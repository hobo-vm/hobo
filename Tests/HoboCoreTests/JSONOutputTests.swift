import CLIOutput
import Foundation
import Testing
@testable import HoboCore

/// The shapes `--json` prints, which keep their fields until 2.0.0 (decision 31).
struct JSONOutputTests {
    private func config(
        _ os: VMConfig.OS = .linux, shares: [VMShare] = [], simulator: SimulatorDevice? = nil, android: AndroidDevice? = nil
    ) -> VMConfig {
        VMConfig(
            os: os, cpus: 4, memory: 8 << 30, disk: 80 << 30, macAddress: "5a:00:00:00:00:01",
            guestOSVersion: "Ubuntu 26.04 arm64", created: Date(timeIntervalSince1970: 1_800_000_000),
            recipeSHA256: "r", sourceSHA256: "s", shares: shares, nicMatchedByDriver: true, simulator: simulator, android: android
        )
    }

    private func object(_ value: some Encodable) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: CLIJSON.line(value)) as? [String: Any])
    }

    private func summary(_ config: VMConfig) -> VMSummary {
        VMSummary(VMStore.VM(name: "dev", bundle: URL(filePath: "/dev.hobovm"), status: .stopped(config), allocatedBytes: 1))
    }

    private let configFields: Set = [
        "os", "cpus", "memory", "disk", "macAddress", "guestOSVersion", "created", "recipeSHA256", "sourceSHA256",
        "sip", "amfi", "guiTesting", "diskGrowPending", "shares", "ephemeral", "resizableDisplay",
    ]

    /// Exact, so neither a field of `config.json` nor a change to one reaches users by accident.
    @Test func aVMsConfigHasExactlyItsPublicFields() throws {
        let shared = config(shares: [VMShare(name: "src", path: "/src", readOnly: true)])
        let fields = try #require(try object(summary(shared))["config"] as? [String: Any])
        #expect(Set(fields.keys) == configFields)
        #expect(fields["os"] as? String == "linux" && fields["cpus"] as? Int == 4 && fields["sip"] as? Bool == true)
        #expect(fields["created"] as? String == "2027-01-15T08:00:00Z")
        let share = try #require((fields["shares"] as? [[String: Any]])?.first)
        #expect(Set(share.keys) == ["name", "path", "readOnly"])
    }

    /// The same values as `config.json` has, which still keeps the private field.
    @Test func aVMsConfigHasItsFilesValues() throws {
        let file = try #require(try JSONSerialization.jsonObject(with: VMConfig.encoder.encode(config())) as? [String: Any])
        let fields = try #require(try object(summary(config()))["config"] as? [String: Any])
        #expect(file["nicMatchedByDriver"] as? Bool == true)
        #expect(NSDictionary(dictionary: fields) == NSDictionary(dictionary: file.filter { $0.key != "nicMatchedByDriver" }))
    }

    @Test func aDevicesConfigAddsItsDevice() throws {
        let simulator = config(.iOS, simulator: SimulatorDevice(udid: "U", set: "0000abcd", device: "iPhone 17", deviceType: "t", runtime: "r"))
        var fields = try #require(try object(summary(simulator))["config"] as? [String: Any])
        #expect(Set(fields.keys) == configFields.union(["simulator"]))
        #expect(Set(try #require(fields["simulator"] as? [String: Any]).keys) == ["udid", "set", "device", "deviceType", "runtime"])

        let android = config(.android, android: AndroidDevice(apiLevel: "36", variant: "google_apis", device: "Pixel 9"))
        fields = try #require(try object(summary(android))["config"] as? [String: Any])
        #expect(Set(fields.keys) == configFields.union(["android"]))
        #expect(Set(try #require(fields["android"] as? [String: Any]).keys) == ["apiLevel", "variant", "device"])
    }

    @Test func snapshotsAreAnObjectsList() throws {
        #expect(String(decoding: try CLIJSON.line(SnapshotListing(snapshots: [])), as: UTF8.self) == #"{"snapshots":[]}"#)
        let snapshot = Snapshot(
            tag: "clean", record: SnapshotRecord(config: config(), createdAt: .now), savedStateBytes: nil, uniqueBytes: 1
        )
        let listing = try object(SnapshotListing(snapshots: [snapshot]))
        #expect(Array(listing.keys) == ["snapshots"])
        let entry = try #require((listing["snapshots"] as? [[String: Any]])?.first)
        #expect(Set(entry.keys) == ["tag", "kind", "createdAt", "cpus", "memory", "disk", "uniqueBytes"])
    }

    @Test func imagesAreAnObjectsList() throws {
        #expect(String(decoding: try CLIJSON.line(ImageListing(images: ["a", "b"])), as: UTF8.self) == #"{"images":["a","b"]}"#)
        // Android's has the device types beside them.
        #expect(Set(try object(AndroidImageListing(images: [])).keys) == ["images", "deviceTypes"])
    }
}
