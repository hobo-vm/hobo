import CLIOutput
import Foundation
import Testing
@testable import HoboCore

struct AizyStatusTests {
    private func vm(_ name: String, _ os: VMConfig.OS = .linux, memory: UInt64 = 4 << 30, running: Bool = true) -> VMSummary {
        let config = VMConfig(
            os: os, cpus: 4, memory: memory, disk: 80 << 30, macAddress: "5a:00:00:00:00:01",
            guestOSVersion: "Ubuntu 26.04 arm64", created: .now, recipeSHA256: "", sourceSHA256: ""
        )
        return VMSummary(VMStore.VM(
            name: name, bundle: URL(filePath: "/\(name).hobovm"), status: running ? .running(config, pid: 1) : .stopped(config), allocatedBytes: 1
        ))
    }

    private func listing(_ vms: [VMSummary], totalBytes: UInt64 = 0) -> VMListing {
        var listing = VMListing([], usage: DiskUsage())
        listing.vms = vms
        listing.totalBytes = totalBytes
        return listing
    }

    private func lines(_ vms: [VMSummary]) -> [AizyStatus.Item] {
        Array(AizyStatus(listing(vms), freeBytes: 0).items.dropFirst(3))
    }

    @Test func theTotalsComeFirstThenTheRunningVMs() {
        let status = AizyStatus(listing([vm("dev"), vm("old", running: false)], totalBytes: 3 << 30), freeBytes: 500 << 30)
        #expect(status.items.map(\.label) == ["Running", "Used", "Free", nil])
        #expect(status.items.map(\.value) == ["1 of 2", "3 GB", "500 GB", "dev  Linux  4 GB"])
    }

    @Test func withNoVMsAndNoFreeSpaceKnownItSaysWhatItCan() {
        #expect(AizyStatus(listing([]), freeBytes: nil).items.map(\.label) == ["Running", "Used"])
        #expect(AizyStatus(listing([]), freeBytes: nil).items.first?.value == "0 of 0")
    }

    @Test func aRunningVMsTooltipHasItsAddressAndWhatItIsDoing() {
        var addressed = vm("dev")
        addressed.ipAddress = "192.168.64.5"
        var emulator = vm("phone", .android)
        emulator.adbAddress = "127.0.0.1:5555"
        var starting = vm("new")
        starting.phase = "starting"
        #expect(lines([vm("a"), addressed, emulator, starting]).map(\.help)
            == ["Running", "Running at 192.168.64.5", "Running at 127.0.0.1:5555", "Starting"])
    }

    @Test func aSimulatorHasNoMemoryToShow() {
        #expect(lines([vm("phone", .iOS, memory: 0)]).map(\.value) == ["phone  iOS"])
    }

    /// Aizy refuses what isn't its format: one object, `items`, with no null where a key is left out.
    @Test func itPrintsAizysFormatOnOneLine() throws {
        let line = try CLIJSON.line(AizyStatus(listing([vm("dev")]), freeBytes: nil))
        #expect(!line.contains(UInt8(ascii: "\n")))
        let object = try #require(try JSONSerialization.jsonObject(with: line) as? [String: [[String: String]]])
        #expect(Array(object.keys) == ["items"])
        #expect(object["items"]?.last == ["value": "dev  Linux  4 GB", "help": "Running"])
        #expect(object["items"]?.first == ["label": "Running", "value": "1 of 1"])
    }

    @Test func freeSpaceIsKnownBeforeTheFirstVM() {
        let missing = FileManager.default.temporaryDirectory.appending(path: "hobo-none-\(UUID().uuidString)/VMs")
        #expect((VMStore(directory: missing).freeBytes() ?? 0) > 0)
    }
}
