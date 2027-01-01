import Foundation

/// What `hobo _aizy-status` prints: hobo's line under a computer's name in Aizy's sidebar, in the
/// format of Aizy's status plugins. `aizy-plugin/aizy.json` has Aizy run the command. Aizy decides
/// the format, so this is no part of what hobo's `--json` promises.
public struct AizyStatus: Encodable, Equatable, Sendable {
    /// One figure: `label` and `value`, with `help` as its tooltip.
    public struct Item: Encodable, Equatable, Sendable {
        public var label: String
        public var value: String
        public var help: String?
    }

    /// `Hobo v0.14.0  VMs 2/5  macOS 1/2  Disk 80 GB used`. Each figure is an item of its own, since
    /// Aizy collapses repeated spaces in a value but spaces items itself, and moves whole ones to the
    /// next line in a narrow sidebar. Each has a label: Aizy gives one without a row of its own.
    public var items: [Item]

    /// `macSlots` is how many macOS VMs the Mac runs at once.
    public init(_ listing: VMListing, macSlots: Int, version: String = Hobo.version) {
        let running = listing.vms.filter { $0.state == .running }
        let macs = running.count { $0.config?.values.os == .macOS }
        // The names last, since Aizy cuts a long text at its end.
        let names = running.isEmpty ? "" : ": " + running.map(\.name).joined(separator: ", ")
        items = [
            // Aizy makes the label bold only when it is exactly the title in `aizy-plugin/aizy.json`.
            Item(label: "Hobo", value: "v\(version)"),
            Item(
                label: "VMs", value: "\(running.count)/\(listing.vms.count)",
                help: "\(running.count) of \(listing.vms.count) VMs running" + names
            ),
            Item(label: "macOS", value: "\(macs)/\(macSlots)", help: "\(macs) of \(macSlots) macOS slots used by hobo"),
            Item(
                label: "Disk", value: "\(Self.short(listing.totalBytes)) used",
                help: "\(ByteSize.text(listing.totalBytes)) on disk"
            ),
        ]
    }

    /// Whole gigabytes, which is as much as a glance needs; what is smaller as hobo shows it elsewhere.
    private static func short(_ bytes: UInt64) -> String {
        bytes < 1 << 30 ? ByteSize.text(bytes) : "\(Int((Double(bytes) / Double(1 << 30)).rounded())) GB"
    }
}
