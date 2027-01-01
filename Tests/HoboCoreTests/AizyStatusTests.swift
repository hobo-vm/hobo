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
    @Test func oneLineHasTheVMsTheMacOSSlotsAndTheDisk() {
        let vms = [vm("mac", .macOS), vm("old", .macOS, running: false), vm("dev")]
        #expect(status(vms, totalBytes: 86_214_658_590).items == [.init(
            label: "Hobo v0.14.0", value: "2/3 VMs  1/2 macOS  80 GB used",
            help: "2 of 3 VMs running, 1 of 2 macOS slots used by hobo, 80.29 GB on disk. Running: mac, dev"
        )])
    }

    @Test func withNothingRunningTheTooltipNamesNoVM() {
        #expect(status([vm("dev", running: false)], totalBytes: 512 << 20).items == [.init(
            label: "Hobo v0.14.0", value: "0/1 VMs  0/2 macOS  512 MB used",
            help: "0 of 1 VMs running, 0 of 2 macOS slots used by hobo, 512 MB on disk"
        )])
    }

    @Test func theVersionIsTheOneHoboPrints() {
        let items = AizyStatus(VMListing([], usage: DiskUsage()), macSlots: 2).items
        #expect(items.map(\.label) == ["Hobo v\(Hobo.version)"])
    }

    /// Aizy refuses what isn't its format: one object, `items`, each with texts only.
    @Test func itPrintsAizysFormatOnOneLine() throws {
        let line = try CLIJSON.line(status([vm("dev")]))
        #expect(!line.contains(UInt8(ascii: "\n")))
        let object = try #require(try JSONSerialization.jsonObject(with: line) as? [String: [[String: String]]])
        #expect(Array(object.keys) == ["items"])
        #expect(object["items"]?.map { Set($0.keys) } == [["label", "value", "help"]])
    }
}
