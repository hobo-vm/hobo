import Foundation

/// An iOS simulator's device, in `config.json` (decision 28): the one device of its device set,
/// `<store>/.simulators/<set>` (`VMStore.simulatorSet`), which stays where it was made for as long
/// as the simulator lives. A device keeps the absolute path it was booted at in its daemons' own
/// files and writes there on every boot, so a device set never moves, and no device is made from
/// another's files: a clone is a new device of the same type and runtime.
public struct SimulatorDevice: Codable, Equatable, Sendable {
    public var udid: String
    /// The name of its device set's directory under `<store>/.simulators`: random hex, chosen before
    /// the device is made, since `simctl` needs the set's path first.
    public var set: String
    /// The device type's name, e.g. `iPhone 17`.
    public var device: String
    /// e.g. `com.apple.CoreSimulator.SimDeviceType.iPhone-17`.
    public var deviceType: String
    /// e.g. `com.apple.CoreSimulator.SimRuntime.iOS-27-2`.
    public var runtime: String

    public init(udid: String, set: String, device: String, deviceType: String, runtime: String) {
        self.udid = udid
        self.set = set
        self.device = device
        self.deviceType = deviceType
        self.runtime = runtime
    }
}

extension VMStore.VM {
    /// A simulator's device set, beside the bundles in its store; nil for a VM, and for a bundle
    /// with no readable config.
    public var simulatorSet: URL? {
        config?.simulator.map { VMStore.simulatorSet($0.set, in: bundle.deletingLastPathComponent()) }
    }
}
