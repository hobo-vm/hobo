import Foundation

/// What `hobo _aizy-status` prints: hobo's line under a computer's name in Aizy's sidebar, in the
/// format of Aizy's status plugins. `aizy-plugin/aizy.json` has Aizy run the command. Aizy decides
/// the format, so this is no part of what hobo's `--json` promises.
public struct AizyStatus: Encodable, Equatable, Sendable {
    /// A line: `label` and `value`, with `help` as its tooltip.
    public struct Item: Encodable, Equatable, Sendable {
        public var label: String
        public var value: String
        public var help: String
    }

    /// Only one, `Hobo v0.14.0  2/5 VMs  1/2 macOS  80 GB used`: the sidebar has little room, and other
    /// plugins' lines beside this one, with no heading to say whose it is.
    public var items: [Item]

    /// `macSlots` is how many macOS VMs the Mac runs at once.
    public init(_ listing: VMListing, macSlots: Int, version: String = Hobo.version) {
        let running = listing.vms.filter { $0.state == .running }
        let macs = running.count { $0.config?.values.os == .macOS }
        let counts = "\(running.count) of \(listing.vms.count) VMs running, \(macs) of \(macSlots) macOS slots used by hobo, "
            + "\(ByteSize.text(listing.totalBytes)) on disk"
        // The names last, since Aizy cuts a long text at its end.
        let names = running.isEmpty ? "" : ". Running: " + running.map(\.name).joined(separator: ", ")
        items = [Item(
            label: "Hobo v\(version)",
            value: "\(running.count)/\(listing.vms.count) VMs  \(macs)/\(macSlots) macOS  \(Self.short(listing.totalBytes)) used",
            help: counts + names
        )]
    }

    /// Whole gigabytes, which is as much as a glance needs; what is smaller as hobo shows it elsewhere.
    private static func short(_ bytes: UInt64) -> String {
        bytes < 1 << 30 ? ByteSize.text(bytes) : "\(Int((Double(bytes) / Double(1 << 30)).rounded())) GB"
    }
}
