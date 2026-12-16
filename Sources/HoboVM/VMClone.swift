import Foundation
import HoboControl
import HoboCore
import Virtualization

extension VMStore {
    /// `hobo clone <source> <destination> [--ephemeral]` (decision 12): an APFS clone of the
    /// stopped VM `source`, with a new machine identifier and MAC so both can run at once. The
    /// clone keeps the source's aux storage and hardware model, which it must: a macOS clone with
    /// fresh aux storage never boots. A simulator's clone is a new device of the source's type and
    /// runtime, with none of its apps or settings (decision 28): a device made from another's files
    /// writes into that one's on every boot. A kept one is booted once, as `create` does; an
    /// ephemeral one pays its first boot's setup as it starts, which comes next. An Android
    /// emulator's clone is a copy of its files, with everything in them, as a VM's is.
    public func cloneVM(
        _ source: String, from sourceStore: VMStore? = nil, to destination: String, ephemeral: Bool = false, log: (String) -> Void
    ) throws -> VM {
        try clone(
            source, from: sourceStore, to: destination, ephemeral: ephemeral, macAddress: VZMACAddress.randomLocallyAdministered().string, log: log
        ) { from, to, config in
            if let simulator = config.simulator {
                config.simulator = try makeSimulatorDevice(
                    deviceType: simulator.deviceType, name: simulator.device, runtime: simulator.runtime, bootOnce: !ephemeral, log: log
                )
                return
            }
            if config.os == .android {
                guard let avd = AndroidAVD(in: from) else { throw RunnerError.noDevice(source) }
                try avd.copy(to: to)
                return
            }
            try vmBundle(at: from, config: config).copyPlatformFiles(to: to)
            try vmBundle(at: to, config: config).writeNewMachineIdentifier()
        }
    }
}

extension VMLifecycle {
    /// `hobo start <source> --ephemeral`: clones the stopped VM `source` to a new, auto-named
    /// ephemeral VM (`VMStore.ephemeralName`) and starts that, returning its name. The clone is
    /// deleted when it stops, as it is if it fails to start. With no macOS slot free for it, it
    /// isn't cloned at all (`checkMacSlot`). A simulator's source may be running: its clone is a
    /// new device that takes nothing from it (`cloneVM`).
    public func startEphemeral(
        from source: String, gui: Bool = false, shares: [VMShare] = [], leaseLimits: LeaseLimits = LeaseLimits(),
        startedBy: VMStarter?, timeout: Duration = .seconds(10 * 60)
    ) async throws -> (name: String, result: StartResult) {
        let vm = try store.find(source)
        // A source in any other state is the clone's to refuse.
        switch vm.status {
        case .stopped(let config), .crashed(let config, _): try checkMacSlot(for: config)
        default: break
        }
        let name = try store.ephemeralName(for: vm.name)
        let clone = try store.cloneVM(vm.name, to: name, ephemeral: true, log: log)
        log(clone.config?.os == .iOS ? "Made \(name), a new \(vm.name) simulator without its apps or settings" : "Cloned \(vm.name) to \(name)")
        do {
            return (name, try await start(name, gui: gui, shares: shares, leaseLimits: leaseLimits, startedBy: startedBy, timeout: timeout))
        } catch {
            // One that booted is deleted once it stops (finding it deletes it, `removeIfEphemeral`).
            // One that never booted is still here and deleted now: stopped (a bad share, say), or
            // crashed if its process died before marking it started (its `started` marker
            // unwritable on a full disk, say); the error already carries its log's tail.
            // One still booting after a timeout is left to run.
            switch try? store.find(name).status {
            case .stopped?, .crashed?: try? store.delete(name)
            default: break
            }
            throw error
        }
    }
}
