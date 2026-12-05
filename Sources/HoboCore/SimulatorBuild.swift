import Foundation

extension Simctl {
    /// `hobo create` for an iOS recipe (decision 28): makes the device set in `bundle` with one
    /// device of the recipe's type on the recipe's runtime, and boots it once. The first boot of a
    /// new device takes some 20 seconds of setup, which every clone made before it would repeat;
    /// one made after starts in two or three. Returns the simulator's `config.json`.
    public func makeSimulator(
        runtime runtimeName: String, device deviceName: String, in bundle: URL, recipeSHA256: String, log: (String) -> Void
    ) throws -> VMConfig {
        let runtime = try catalog().runtime(named: runtimeName)
        let deviceType = try runtime.deviceType(named: deviceName)
        let set = bundle.appending(path: VMStore.simulatorDevices, directoryHint: .isDirectory)
        log("Making an \(deviceType.name) simulator on \(runtime.name) (\(runtime.build))")
        let udid = try create(in: set, name: deviceType.name, deviceType: deviceType.identifier, runtime: runtime.identifier)
        log("Booting it once, so that it and its clones start in seconds from now on")
        try boot(udid, in: set)
        try shutdown(udid, in: set)
        return VMConfig(
            os: .iOS, cpus: 0, memory: 0, disk: 0, macAddress: "", guestOSVersion: runtime.versionAndBuild, created: .now,
            // Nothing is downloaded or hashed: the runtime is Xcode's.
            recipeSHA256: recipeSHA256, sourceSHA256: "",
            simulator: SimulatorDevice(udid: udid, device: deviceType.name, deviceType: deviceType.identifier, runtime: runtime.identifier)
        )
    }
}
