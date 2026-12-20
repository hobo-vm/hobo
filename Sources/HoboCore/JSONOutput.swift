import Foundation

/// A VM as `--json` reports it: by `list`, and as the result of `create` and `rename`.
public struct VMSummary: Encodable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case stopped, running, suspended, crashed, building, failed, broken }

    public var name: String
    public var state: State
    public var bundle: String
    /// Bytes the VM's own files occupy on the host, without its snapshots. Blocks shared with a
    /// clone count in full.
    public var allocatedBytes: UInt64
    /// Bytes its snapshots hold that its own files don't. Only from `list`.
    public var snapshotBytes: UInt64?
    /// Its snapshots, oldest first. Only from `list`.
    public var snapshots: [Snapshot]?
    /// The VM process (`running`) or the build process (`building`).
    public var pid: Int32?
    /// A `running` VM's IP address, once its process knows it. Only from `VMLifecycle.listing()`.
    public var ipAddress: String?
    /// What `adb connect` takes to reach a `running` Android emulator, `127.0.0.1:<port>`. Only
    /// from `VMLifecycle.listing()`.
    public var adbAddress: String?
    /// The VM process's last exit status if `crashed`: negative for a signal.
    public var exitStatus: Int32?
    /// Bytes the saved state occupies, if `suspended`.
    public var savedStateBytes: UInt64?
    /// When it was suspended, if `suspended` and its `run.json` is readable.
    public var suspendedAt: Date?
    /// Absent while `building`, or when `failed` or `broken`.
    public var config: Config?
    /// Whether the VM's window is showing (`hobo view`). Only for a `running` VM whose process
    /// answered; only the VM process knows, so only `VMLifecycle.listing()` fills it in.
    public var windowShown: Bool?
    /// What a `running` VM's process says it is doing, when that isn't plainly running: `starting`
    /// or `stopping` (a suspend is `stopping`, detail `saving state`). Only from `VMLifecycle.listing()`.
    public var phase: String?
    /// The VM process's detail for `phase`, e.g. `booting` or `shutting down the guest`.
    public var phaseDetail: String?
    /// The idle timeout a `running` ephemeral VM's process says this run has; absent with `off`.
    /// Only from `VMLifecycle.listing()`.
    public var idleTimeoutSeconds: Int?
    /// What is left of it, rounded up. Absent while a request or window holds it or it isn't
    /// counting yet. Only from `VMLifecycle.listing()`.
    public var idleSecondsRemaining: Int?
    /// The maximum life a `running` ephemeral VM's process says this run has; absent with `off`.
    /// Only from `VMLifecycle.listing()`.
    public var maxLifeSeconds: Int?
    /// What is left of it, rounded up. Absent while a window holds it or it isn't counting yet;
    /// a running request doesn't hold it. Only from `VMLifecycle.listing()`.
    public var lifeSecondsRemaining: Int?
    /// What started a `running` VM's run (see `VMStarter`), as its process reports it. Only from
    /// `VMLifecycle.listing()`.
    public var startedBy: VMStarter?

    public init(_ vm: VMStore.VM) {
        name = vm.name
        bundle = vm.bundle.path
        allocatedBytes = vm.allocatedBytes
        switch vm.status {
        case .stopped(let config):
            state = .stopped
            self.config = Config(config)
        case .running(let config, let pid):
            state = .running
            self.config = Config(config)
            self.pid = pid
        case .suspended(let config, let saved):
            state = .suspended
            self.config = Config(config)
            savedStateBytes = saved.bytes
            suspendedAt = saved.run?.suspendedAt
        case .crashed(let config, let exitStatus):
            state = .crashed
            self.config = Config(config)
            self.exitStatus = exitStatus
        case .building(let pid):
            state = .building
            self.pid = pid
        case .failed: state = .failed
        case .broken: state = .broken
        }
    }
}

extension VMSummary {
    /// A VM's `config` as `--json` reports it: the fields of its `config.json` that are for users,
    /// named here one by one, so a field added to the file stays private until it is added here too.
    public struct Config: Encodable, Equatable, Sendable {
        public var values: VMConfig

        init(_ values: VMConfig) { self.values = values }

        private enum CodingKeys: String, CodingKey {
            case os, cpus, memory, disk, macAddress, guestOSVersion, created, recipeSHA256, sourceSHA256
            case sip, amfi, guiTesting, diskGrowPending, shares, ephemeral, resizableDisplay, simulator, android
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(values.os, forKey: .os)
            try container.encode(values.cpus, forKey: .cpus)
            try container.encode(values.memory, forKey: .memory)
            try container.encode(values.disk, forKey: .disk)
            try container.encode(values.macAddress, forKey: .macAddress)
            try container.encode(values.guestOSVersion, forKey: .guestOSVersion)
            try container.encode(values.created, forKey: .created)
            try container.encode(values.recipeSHA256, forKey: .recipeSHA256)
            try container.encode(values.sourceSHA256, forKey: .sourceSHA256)
            try container.encode(values.sip, forKey: .sip)
            try container.encode(values.amfi, forKey: .amfi)
            try container.encode(values.guiTesting, forKey: .guiTesting)
            try container.encode(values.diskGrowPending, forKey: .diskGrowPending)
            try container.encode(values.shares, forKey: .shares)
            try container.encode(values.ephemeral, forKey: .ephemeral)
            try container.encode(values.resizableDisplay, forKey: .resizableDisplay)
            try container.encodeIfPresent(values.simulator, forKey: .simulator)
            try container.encodeIfPresent(values.android, forKey: .android)
        }
    }
}

/// What `hobo list --json` reports. Blocks clones share count once in the totals but in full in each
/// VM's `allocatedBytes`, so `totalBytes` can be less than the VMs' sizes add up to.
public struct VMListing: Encodable, Equatable, Sendable {
    public var vms: [VMSummary]
    /// Bytes all the bundles occupy on the host, snapshots included.
    public var totalBytes: UInt64
    public var snapshotCount: Int
    /// The part of `totalBytes` held only by snapshots.
    public var totalSnapshotBytes: UInt64

    init(_ vms: [VMStore.VM], usage: DiskUsage) {
        self.vms = vms.map { vm in
            var summary = VMSummary(vm)
            summary.snapshots = usage.snapshots(of: vm)
            summary.snapshotBytes = usage.snapshotBytes[vm.name] ?? 0
            return summary
        }
        totalBytes = usage.totalBytes
        snapshotCount = self.vms.reduce(0) { $0 + ($1.snapshots?.count ?? 0) }
        totalSnapshotBytes = usage.totalSnapshotBytes
    }
}

/// What `hobo snapshot list --json` reports, oldest first.
public struct SnapshotListing: Encodable, Equatable, Sendable {
    public var snapshots: [Snapshot]

    public init(snapshots: [Snapshot]) { self.snapshots = snapshots }
}

/// What `hobo images --json` reports for macOS, Linux and iOS: each image as its catalog records it.
public struct ImageListing<Image: Encodable>: Encodable {
    public var images: [Image]

    public init(images: [Image]) { self.images = images }
}

/// What `hobo images --os android --json` reports.
public struct AndroidImageListing: Encodable {
    public var images: [AndroidSDK.Image]
    public var deviceTypes: [AndroidDeviceType]

    public init(images: [AndroidSDK.Image], deviceTypes: [AndroidDeviceType] = AndroidDeviceType.all) {
        self.images = images
        self.deviceTypes = deviceTypes
    }
}

/// What `hobo validate --json` reports about a recipe that parsed.
public struct RecipeSummary: Codable, Equatable, Sendable {
    public var path: String
    public var os: VMConfig.OS
    public var cpus: Int
    public var memory: UInt64
    public var disk: UInt64
    /// `latest`, or the pinned IPSW's or image's URL or path, or a simulator's runtime and device
    /// (`iOS 27.2, iPhone 17`), or an emulator's image and device (`android-36 google_apis, Pixel 9`).
    public var source: String
    public var pinned: Bool
    public var provisionSteps: Int
    public var guiTesting: Bool
    public var sip: Bool
    public var amfi: Bool

    public init(_ recipe: Recipe, path: String) {
        self.path = path
        os = recipe.os
        cpus = recipe.cpus
        memory = recipe.memory.bytes
        disk = recipe.disk.bytes
        switch recipe.source {
        case .latest: source = "latest"
        case .remote(let url, _): source = url.absoluteString
        case .local(let url, _): source = url.path
        case .simulator(let runtime, let device): source = "\(runtime), \(device)"
        case .android(let android): source = "android-\(android.apiLevel) \(android.variant), \(android.device)"
        }
        pinned = recipe.source.isPinned
        provisionSteps = recipe.provisioners.count
        guiTesting = recipe.guiTesting != nil
        sip = recipe.security.sip
        amfi = recipe.security.amfi
    }
}
