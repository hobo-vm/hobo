import Foundation

extension VMStore {
    /// `hobo create` for an iOS recipe (decision 28): a device of the recipe's type on the recipe's
    /// runtime, booted once (`makeSimulatorDevice`). Returns the simulator's `config.json`.
    public func makeSimulator(runtime runtimeName: String, device deviceName: String, recipeSHA256: String, log: (String) -> Void) throws -> VMConfig {
        let runtime = try simctl.catalog().runtime(named: runtimeName)
        let deviceType = try runtime.deviceType(named: deviceName)
        log("Making an \(deviceType.name) simulator on \(runtime.name) (\(runtime.build))")
        let device = try makeSimulatorDevice(
            deviceType: deviceType.identifier, name: deviceType.name, runtime: runtime.identifier, bootOnce: true, log: log
        )
        return VMConfig(
            os: .iOS, cpus: 0, memory: 0, disk: 0, macAddress: "", guestOSVersion: runtime.versionAndBuild, created: .now,
            // Nothing is downloaded or hashed: the runtime is Xcode's.
            recipeSHA256: recipeSHA256, sourceSHA256: "", simulator: device
        )
    }

    /// A new device of `deviceType` on `runtime`, alone in a new device set (`makeSimulatorSet`),
    /// which is deleted again if making it fails. What `create` makes, and what a simulator's clone
    /// is: a device made from another's files would write to that one's path (`SimulatorDevice`).
    /// With `bootOnce`, it is booted and shut down, so the some 20 seconds a new device's first boot
    /// takes are paid here and its starts take two or three; it also proves the simulator works.
    public func makeSimulatorDevice(deviceType: String, name: String, runtime: String, bootOnce: Bool, log: (String) -> Void) throws -> SimulatorDevice {
        let id = try makeSimulatorSet()
        let set = simulatorSet(id)
        do {
            let udid = try simctl.create(in: set, name: name, deviceType: deviceType, runtime: runtime)
            if bootOnce {
                log("Booting it once, so that it starts in seconds from now on")
                try simctl.boot(udid, in: set)
                try simctl.shutdown(udid, in: set)
            }
            return SimulatorDevice(udid: udid, set: id, device: name, deviceType: deviceType, runtime: runtime)
        } catch {
            removeSimulatorSet(id)
            throw error
        }
    }
}
