import Foundation

/// What `hobo _aizy-status` prints: the "VMs" section Aizy shows under a computer's name, in the
/// format of Aizy's status plugins. `aizy-plugin/aizy.json` has Aizy run the command. Aizy decides
/// the format, so this is no part of what hobo's `--json` promises.
public struct AizyStatus: Encodable, Equatable, Sendable {
    /// A line of the section: `label` and `value`, or a `value` alone. `help` is its tooltip.
    public struct Item: Encodable, Equatable, Sendable {
        public var label: String?
        public var value: String
        public var help: String?
    }

    public var items: [Item]

    /// `freeBytes` is what the disk the VMs are on has free, if known.
    public init(_ listing: VMListing, freeBytes: Int64?) {
        let running = listing.vms.filter { $0.state == .running }
        items = [
            Item(label: "Running", value: "\(running.count) of \(listing.vms.count)"),
            Item(label: "Used", value: ByteSize.text(listing.totalBytes), help: "What the VMs and their snapshots take on disk"),
        ]
        if let freeBytes {
            items.append(Item(label: "Free", value: ByteSize.text(UInt64(max(0, freeBytes))), help: "What is free on the disk the VMs are on"))
        }
        items += running.map(Self.item)
    }

    private static func item(_ vm: VMSummary) -> Item {
        var words = [vm.name]
        if let config = vm.config?.values {
            words.append(name(of: config.os))
            // A simulator has no memory of its own: it runs on the host's.
            if config.memory > 0 { words.append(ByteSize.text(config.memory)) }
        }
        let address = vm.ipAddress ?? vm.adbAddress
        return Item(value: words.joined(separator: "  "), help: (vm.phase ?? "running").capitalized + (address.map { " at \($0)" } ?? ""))
    }

    private static func name(of os: VMConfig.OS) -> String {
        switch os {
        case .macOS: "macOS"
        case .linux: "Linux"
        case .windows: "Windows"
        case .iOS: "iOS"
        case .android: "Android"
        }
    }
}
