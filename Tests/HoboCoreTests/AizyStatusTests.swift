import CLIOutput
import Foundation
import Testing
@testable import HoboCore

struct AizyStatusTests {
    private func vm(_ name: String, _ os: VMConfig.OS = .linux, running: Bool = true) -> VMSummary {
        let config = VMConfig(
            os: os, cpus: 4, memory: 4 << 30, disk: 80 << 30, macAddress: "5a:00:00:00:00:01",
            guestOSVersion: "1", created: .now, recipeSHA256: "", sourceSHA256: ""
        )
        return VMSummary(VMStore.VM(
            name: name, bundle: URL(filePath: "/\(name).hobovm"), status: running ? .running(config, pid: 1) : .stopped(config), allocatedBytes: 1
        ))
    }

    private func status(_ vms: [VMSummary], totalBytes: UInt64 = 0) -> AizyStatus {
        var listing = VMListing([], usage: DiskUsage())
        listing.vms = vms
        listing.totalBytes = totalBytes
        return AizyStatus(listing, macSlots: 2, version: "0.14.0")
    }

    /// A stopped macOS VM holds no slot, and a running Linux one takes none.
    @Test func theVersionTheVMsTheMacOSSlotsAndTheDiskAreEachAnItem() {
        let vms = [vm("mac", .macOS), vm("old", .macOS, running: false), vm("dev")]
        #expect(status(vms, totalBytes: 86_214_658_590).items == [
            .init(label: "Hobo", value: "v0.14.0"),
            .init(label: "VMs", value: "2/3", help: "2 of 3 VMs running: mac, dev"),
            .init(label: "macOS", value: "1/2", help: "1 of 2 macOS slots used by hobo"),
            .init(label: "Disk", value: "80 GB used", help: "80.29 GB on disk"),
        ])
    }

    @Test func withNothingRunningTheTooltipNamesNoVM() {
        #expect(status([vm("dev", running: false)], totalBytes: 512 << 20).items == [
            .init(label: "Hobo", value: "v0.14.0"),
            .init(label: "VMs", value: "0/1", help: "0 of 1 VMs running"),
            .init(label: "macOS", value: "0/2", help: "0 of 2 macOS slots used by hobo"),
            .init(label: "Disk", value: "512 MB used", help: "512 MB on disk"),
        ])
    }

    @Test func theVersionIsTheOneHoboPrints() {
        let items = AizyStatus(VMListing([], usage: DiskUsage()), macSlots: 2).items
        #expect(items.first?.value == "v\(Hobo.version)")
    }

    /// Aizy refuses what isn't its format: one object, `items`, each with texts only. It gives an item
    /// without a label a row of its own.
    @Test func itPrintsAizysFormatOnOneLine() throws {
        let line = try CLIJSON.line(status([vm("dev")]))
        #expect(!line.contains(UInt8(ascii: "\n")))
        let object = try #require(try JSONSerialization.jsonObject(with: line) as? [String: [[String: String]]])
        #expect(Array(object.keys) == ["items"])
        let all: Set = ["label", "value", "help"]
        #expect(object["items"]?.map { Set($0.keys) } == [["label", "value"], all, all, all])
    }

    /// Aizy makes the first label bold only when it is the plugin's title, which is in another file.
    @Test func theFirstLabelIsThePluginsTitle() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let plugin = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "aizy-plugin/aizy.json"))) as? [String: Any]
        let title = try #require((plugin?["status"] as? [String: Any])?["title"] as? String)
        #expect(status([]).items.first?.label == title)
    }
}
