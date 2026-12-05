import Foundation

/// A VM's runtime configuration, the bundle's `config.json`. `create` copies the recipe's defaults
/// here; from then on this, not the recipe, is the truth (`hobo set` changes it).
public struct VMConfig: Codable, Equatable, Sendable {
    /// `iOS` is an iOS simulator (decision 28), which runs on the host rather than in a VM: it has
    /// a `simulator` and no hardware of its own, so its `cpus`, `memory` and `disk` are 0 and its
    /// `macAddress` is empty.
    public enum OS: String, Codable, Sendable { case macOS, linux, windows, iOS }

    public var os: OS
    public var cpus: Int
    public var memory: UInt64
    public var disk: UInt64
    /// Fixed for the VM's life, so its DHCP lease (and `hobo ip`) is stable; a clone gets a new one.
    public var macAddress: String
    /// e.g. `27.2.0 (26B123)` for macOS, or `27.2 (24B8117)` for an iOS simulator; otherwise it
    /// names the OS and that it is Arm, e.g. `Ubuntu 26.04 arm64` or `Windows 11 Pro on Arm (26300)`.
    public var guestOSVersion: String
    public var created: Date
    /// SHA-256 of the recipe file as built (copied verbatim to the bundle's `recipe.toml`).
    public var recipeSHA256: String
    /// SHA-256 of the install image.
    public var sourceSHA256: String
    /// System Integrity Protection, as checked in the guest at the end of create (`[security]`).
    @MissingAsTrue public var sip: Bool
    /// AppleMobileFileIntegrity, as checked in the guest at the end of create (`[security]`).
    @MissingAsTrue public var amfi: Bool
    /// Built from a recipe with `[gui_testing]`, so the guest has its TCC grants (Accessibility,
    /// Screen Recording, Automation) for `ui`, `screenshot` and `exec --gui`.
    @MissingAsFalse public var guiTesting: Bool
    /// Set by `hobo set --disk` once the image has grown: the guest's filesystem still has to
    /// grow into the new space, which the VM process does at the next boot (decision 9).
    @MissingAsFalse public var diskGrowPending: Bool
    /// Persistent shares (`hobo set --share`), names unique case-insensitively.
    @MissingAsEmpty public var shares: [VMShare]
    /// Deleted when its VM process exits, unless it exits suspended (`clone --ephemeral`,
    /// `start --ephemeral`; `hobo set --keep` clears it).
    @MissingAsFalse public var ephemeral: Bool
    /// A Linux guest whose netplan matches its NIC by driver rather than by MAC, so a clone with a
    /// new MAC still gets a network. Linux VMs created before this was recorded match by MAC, and
    /// can't be cloned.
    @MissingAsFalse public var nicMatchedByDriver: Bool
    /// A Windows guest built with `[windows] resizable_display`: its patched display driver can leave
    /// 1024×768, so the display is 1920×1200 and follows the window.
    @MissingAsFalse public var resizableDisplay: Bool
    /// An iOS simulator's device; nil for a VM.
    public var simulator: SimulatorDevice?

    public init(
        os: OS, cpus: Int, memory: UInt64, disk: UInt64, macAddress: String,
        guestOSVersion: String, created: Date, recipeSHA256: String, sourceSHA256: String,
        sip: Bool = true, amfi: Bool = true, guiTesting: Bool = false, diskGrowPending: Bool = false,
        shares: [VMShare] = [], ephemeral: Bool = false, nicMatchedByDriver: Bool = false,
        resizableDisplay: Bool = false, simulator: SimulatorDevice? = nil
    ) {
        self.os = os
        self.cpus = cpus
        self.memory = memory
        self.disk = disk
        self.macAddress = macAddress
        self.guestOSVersion = guestOSVersion
        self.created = created
        self.recipeSHA256 = recipeSHA256
        self.sourceSHA256 = sourceSHA256
        self.sip = sip
        self.amfi = amfi
        self.guiTesting = guiTesting
        self.diskGrowPending = diskGrowPending
        self.shares = shares
        self.ephemeral = ephemeral
        self.nicMatchedByDriver = nicMatchedByDriver
        self.resizableDisplay = resizableDisplay
        self.simulator = simulator
    }

    /// A macOS guest's major version (27 of `27.2.0 (26B123)`); nil for another OS.
    public var macOSMajor: Int? {
        os == .macOS ? IPSWCatalog.major(of: guestOSVersion) : nil
    }

    /// The guest OS for people, e.g. `macOS 27.2.0 (26B123)`, `Ubuntu 26.04` or, for a simulator,
    /// `iOS 27.2 (24B8117), iPhone 17`.
    public var osDescription: String {
        switch os {
        case .macOS: "macOS \(guestOSVersion)"
        case .iOS: "iOS \(guestOSVersion)" + (simulator.map { ", \($0.device)" } ?? "")
        case .linux, .windows: guestOSVersion
        }
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder.sorted
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    public static func load(from url: URL) throws -> VMConfig {
        try decoder.decode(VMConfig.self, from: Data(contentsOf: url))
    }

    public func write(to url: URL) throws {
        try Self.encoder.encode(self).write(to: url, options: .atomic)
    }
}
