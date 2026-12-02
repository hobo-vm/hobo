/// A limit on an ephemeral VM's run, as `start --idle-timeout` and `start --max-life` take it: a
/// whole number and a unit (`90s`, `30m`, `2h`), or `off`.
public enum TimeLimit: Equatable, Sendable {
    case off
    /// Always a positive number of seconds when parsed.
    case after(seconds: Int)

    /// Refuses a bare number, even `0`: a typo mustn't turn the cleanup off, or expire a VM at once.
    public init(parsing text: String) throws {
        if text == "off" {
            self = .off
            return
        }
        guard let duration = WholeDuration(parsing: text) else { throw TimeLimitError.invalid(text) }
        self = .after(seconds: duration.seconds)
    }

    var duration: Duration? {
        guard case .after(let seconds) = self else { return nil }
        return .seconds(seconds)
    }
}

extension TimeLimit: CustomStringConvertible {
    /// The form `init(parsing:)` reads, in the largest unit that divides evenly: `90s`, `30m`, `off`.
    public var description: String {
        guard case .after(let seconds) = self else { return "off" }
        return WholeDuration(seconds: seconds).description
    }

    /// What is left of a run's idle timeout or maximum life, as `hobo list` and the wait for a
    /// macOS VM slot show it: `45s`, `28m` or `1h 30m`, up to the next minute, with seconds only
    /// under a minute.
    public static func timeLeft(seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        // Not `(seconds + 59) / 60`: `--idle-timeout` takes values large enough to overflow that.
        let minutes = seconds / 60 + (seconds % 60 == 0 ? 0 : 1)
        if minutes < 60 { return "\(minutes)m" }
        return "\(minutes / 60)h" + (minutes % 60 == 0 ? "" : " \(minutes % 60)m")
    }
}

public enum TimeLimitError: Error, Equatable, CustomStringConvertible {
    case invalid(String)

    public var description: String {
        switch self {
        case .invalid(let text): "invalid duration \(text): give a whole number and a unit (90s, 30m, 2h), or off"
        }
    }
}

/// What ends an ephemeral VM's run on its own (decision 18): an idle timeout, which using the VM
/// renews, and a maximum life, which nothing renews, so a watcher's `exec` every minute can't keep
/// a forgotten clone up. Nil for either is its standard value; `.off` turns it off. They last one
/// run, as arguments to `_vm-run`.
public struct LeaseLimits: Equatable, Sendable {
    public static let standardIdleTimeout = TimeLimit.after(seconds: 30 * 60)
    public static let standardMaxLife = TimeLimit.after(seconds: 3 * 60 * 60)

    /// `start --idle-timeout`.
    public var idleTimeout: TimeLimit?
    /// `start --max-life`.
    public var maxLife: TimeLimit?

    public init(idleTimeout: TimeLimit? = nil, maxLife: TimeLimit? = nil) {
        self.idleTimeout = idleTimeout
        self.maxLife = maxLife
    }

    /// Whether neither was given, so the run gets the standard ones; only an ephemeral VM may be
    /// given either.
    public var isStandard: Bool { idleTimeout == nil && maxLife == nil }

    /// The lease these limits make, or nil if both are off.
    public func lease() -> Lease? {
        let idle = (idleTimeout ?? Self.standardIdleTimeout).duration
        let life = (maxLife ?? Self.standardMaxLife).duration
        guard idle != nil || life != nil else { return nil }
        return Lease(idleTimeout: idle, maxLife: life)
    }
}

/// A VM process's countdowns to its idle timeout and its maximum life. Both count only from
/// `start`, once the boot sequence has ended, and only the host's awake time: asleep, the host's
/// agents are frozen along with it. A showing window holds both, since a person may be using the
/// VM through it, and a running request holds the idle timeout; when they end, the idle timeout
/// restarts in full, while the maximum life has gone on counting and may already be over.
public struct Lease: Sendable {
    public typealias Instant = SuspendingClock.Instant

    /// What ran out.
    public enum Expiry: Equatable, Sendable {
        case idle(Duration)
        case maxLife(Duration)
    }

    public let idleTimeout: Duration?
    public let maxLife: Duration?
    private var started: Instant?
    private var lastUse: Instant?
    private var runningRequests = 0
    private var windowShown = false

    public init(idleTimeout: Duration?, maxLife: Duration?) {
        self.idleTimeout = idleTimeout
        self.maxLife = maxLife
    }

    public mutating func start(at now: Instant) {
        started = now
        lastUse = now
    }

    /// Restarts the idle countdown, if it has begun.
    public mutating func renew(at now: Instant) {
        if lastUse != nil { lastUse = now }
    }

    /// For a VM process that can't tell whether the VM was kept: leaves it another full idle timeout
    /// (a minute without one) before either limit can end the run again.
    public mutating func postpone(at now: Instant) {
        renew(at: now)
        guard let maxLife, started != nil, lifeRemaining(at: now) == .zero else { return }
        let grace = idleTimeout ?? .seconds(60)
        // Backdated so that `grace` is what is left of the maximum life.
        started = now.advanced(by: grace - maxLife)
    }

    public mutating func requestBegan(at now: Instant) {
        runningRequests += 1
        renew(at: now)
    }

    public mutating func requestEnded(at now: Instant) {
        runningRequests -= 1
        renew(at: now)
    }

    /// A window's clicks and keys never reach the control socket, so one showing counts as in use.
    public mutating func setWindowShown(_ shown: Bool, at now: Instant) {
        guard shown != windowShown else { return }
        windowShown = shown
        renew(at: now)
    }

    /// What is left of the idle timeout, or nil while it isn't counting: without one, before
    /// `start`, and while held.
    public func idleRemaining(at now: Instant) -> Duration? {
        guard let idleTimeout, let lastUse, runningRequests == 0, !windowShown else { return nil }
        return max(idleTimeout - lastUse.duration(to: now), .zero)
    }

    /// What is left of the maximum life, or nil while it can't end the run: without one, before
    /// `start`, and while the window is showing.
    public func lifeRemaining(at now: Instant) -> Duration? {
        guard let maxLife, let started, !windowShown else { return nil }
        return max(maxLife - started.duration(to: now), .zero)
    }

    /// What has run out, if anything: the maximum life first, since its message says more.
    public func expiry(at now: Instant) -> Expiry? {
        if let maxLife, lifeRemaining(at: now) == .zero { return .maxLife(maxLife) }
        if let idleTimeout, idleRemaining(at: now) == .zero { return .idle(idleTimeout) }
        return nil
    }
}

extension Duration {
    /// Whole seconds, rounded up, so a countdown that hasn't run out never reports 0.
    public var secondsRoundedUp: Int {
        let (seconds, attoseconds) = components
        return Int(seconds) + (attoseconds > 0 ? 1 : 0)
    }
}
