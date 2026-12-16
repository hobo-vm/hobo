import Foundation
import HoboControl
import HoboCore

/// An ephemeral run's lease (decision 18) as its process keeps it, a VM's (`VMRunner`) or a
/// simulator's or an emulator's (`DeviceRunner`): the countdowns to its idle timeout and maximum life, and
/// `config.json` read again wherever they matter, since `hobo set --keep` ends the lease by
/// changing only that file. A run that isn't ephemeral, or has both limits off, has no lease, and
/// everything here does nothing for it.
@MainActor
final class RunLease {
    /// Stops while the host sleeps, along with whatever was using the VM.
    private let clock = SuspendingClock()
    /// Nil if nothing ends this run on its own: a normal VM, both limits off, or `hobo set --keep`.
    private var lease: Lease?
    private let configFile: URL
    private let name: String
    private let log: @Sendable (String) -> Void

    /// `config` is `configFile` as it was read when the run began.
    init(limits: LeaseLimits, config: VMConfig, configFile: URL, name: String, log: @escaping @Sendable (String) -> Void) {
        lease = config.ephemeral ? limits.lease() : nil
        self.configFile = configFile
        self.name = name
        self.log = log
    }

    /// Starts the countdowns, once the boot sequence has ended, however it ended, so a short
    /// timeout can't end a guest still booting and a stuck boot still gets cleaned up. A 1 s tick
    /// rather than a sleep until the deadline, which requests and the window keep moving. `expire`
    /// runs when either limit is reached, unless the run `isStopping` by then.
    func startCountdown(
        windowShown: @escaping @MainActor () -> Bool, isStopping: @escaping @MainActor () -> Bool, expire: @escaping @MainActor () -> Void
    ) {
        guard lease != nil else { return }
        lease?.start(at: clock.now)
        Task {
            while lease != nil {
                try? await Task.sleep(for: .seconds(1), clock: clock)
                if !isStopping() { check(windowShown: windowShown(), expire: expire) }
            }
        }
    }

    private func check(windowShown: Bool, expire: () -> Void) {
        let now = clock.now
        lease?.setWindowShown(windowShown, at: now)
        guard let expiry = lease?.expiry(at: now) else { return }
        guard refreshFromConfig() else {
            // It may have been kept; only `config.json` can say, so nothing is deleted on a guess.
            log("warning: \(VMStore.configFile) is unreadable, so \(name) stays up past its lease")
            lease?.postpone(at: now)
            return
        }
        guard lease != nil else { return } // Kept since the countdown started.
        switch expiry {
        case .idle(let timeout): log("Idle for \(TimeLimit.after(seconds: timeout.secondsRoundedUp)); stopping")
        case .maxLife(let life): log("Up for its maximum life of \(TimeLimit.after(seconds: life.secondsRoundedUp)); stopping")
        }
        expire()
    }

    /// `hobo set --keep` only changes `config.json`, so it is read again wherever the lease matters:
    /// a kept VM has no lease from then on. Returns whether the file could be read.
    private func refreshFromConfig() -> Bool {
        guard let config = try? VMConfig.load(from: configFile) else { return false }
        if !config.ephemeral { lease = nil }
        return true
    }

    /// Restarts the idle countdown without holding it (`ControlRequest.renew`).
    func renew() { lease?.renew(at: clock.now) }

    /// A request that holds the idle countdown for as long as it runs: a long `exec` is the
    /// opposite of idle. It doesn't hold the maximum life, or a watcher's `exec` could keep a
    /// clone up forever.
    func requestBegan() { lease?.requestBegan(at: clock.now) }
    func requestEnded() { lease?.requestEnded(at: clock.now) }

    /// Fills in what `status` says of the lease: its limits, and what is left of each unless the
    /// run is stopping. `status.windowShown` must already be set.
    func report(in status: inout VMRunStatus) {
        if lease != nil { _ = refreshFromConfig() }
        let now = clock.now
        lease?.setWindowShown(status.windowShown, at: now)
        guard let lease else { return }
        status.idleTimeoutSeconds = lease.idleTimeout?.secondsRoundedUp
        status.maxLifeSeconds = lease.maxLife?.secondsRoundedUp
        if status.state != .stopping {
            status.idleSecondsRemaining = lease.idleRemaining(at: now)?.secondsRoundedUp
            status.lifeSecondsRemaining = lease.lifeRemaining(at: now)?.secondsRoundedUp
        }
    }
}
