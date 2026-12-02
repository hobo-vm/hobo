import Foundation
import Testing
@testable import HoboCore

struct TimeLimitTests {
    @Test(arguments: [("90s", 90), ("30m", 1800), ("2h", 7200), ("1s", 1)])
    func parsesANumberAndAUnit(text: String, seconds: Int) throws {
        #expect(try TimeLimit(parsing: text) == .after(seconds: seconds))
    }

    @Test func parsesOff() throws {
        #expect(try TimeLimit(parsing: "off") == .off)
    }

    /// A bare number or zero must not silently turn the cleanup off or expire the VM at once.
    @Test(arguments: ["", "0", "30", "0m", "m", "-5m", "+5m", "1.5h", "5 m", "5M", "1d", "OFF", "٣m", "99999999999999999h"])
    func refusesAnythingElse(text: String) {
        #expect(throws: TimeLimitError.invalid(text)) { try TimeLimit(parsing: text) }
    }

    @Test(arguments: [(TimeLimit.off, "off"), (.after(seconds: 90), "90s"), (.after(seconds: 1800), "30m"), (.after(seconds: 5400), "90m"), (.after(seconds: 7200), "2h")])
    func describesItselfInTheFormItParses(timeout: TimeLimit, text: String) throws {
        #expect(timeout.description == text)
        #expect(try TimeLimit(parsing: text) == timeout)
    }
}

struct LeaseLimitsTests {
    @Test func theStandardLimitsAreThirtyMinutesIdleAndThreeHoursRunning() {
        #expect(LeaseLimits.standardIdleTimeout == .after(seconds: 30 * 60))
        #expect(LeaseLimits.standardMaxLife == .after(seconds: 3 * 60 * 60))
        let lease = LeaseLimits().lease()
        #expect(lease?.idleTimeout == .seconds(1800) && lease?.maxLife == .seconds(10800))
    }

    @Test func eachTurnsOffAlone() {
        #expect(LeaseLimits(idleTimeout: .off).lease()?.idleTimeout == nil)
        #expect(LeaseLimits(idleTimeout: .off).lease()?.maxLife == .seconds(10800))
        #expect(LeaseLimits(maxLife: .off).lease()?.maxLife == nil)
        #expect(LeaseLimits(idleTimeout: .off, maxLife: .off).lease() == nil)
    }

    @Test func onlyNeitherGivenIsStandard() {
        #expect(LeaseLimits().isStandard)
        #expect(!LeaseLimits(idleTimeout: .off).isStandard && !LeaseLimits(maxLife: .after(seconds: 60)).isStandard)
    }
}

struct LeaseTests {
    private let start = SuspendingClock().now

    private func at(_ seconds: Int) -> Lease.Instant { start.advanced(by: .seconds(seconds)) }

    /// A 100 s idle timeout, and no maximum life unless given, counting from `start`.
    private func counting(maxLife: Int? = nil) -> Lease {
        var lease = Lease(idleTimeout: .seconds(100), maxLife: maxLife.map { .seconds($0) })
        lease.start(at: start)
        return lease
    }

    @Test func nothingCountsBeforeTheBootSequenceEnds() {
        var lease = Lease(idleTimeout: .seconds(100), maxLife: .seconds(50))
        #expect(lease.idleRemaining(at: at(1000)) == nil && lease.lifeRemaining(at: at(1000)) == nil && lease.expiry(at: at(1000)) == nil)
        lease.renew(at: at(1000))
        #expect(lease.idleRemaining(at: at(1000)) == nil, "a renewal doesn't start it")
        lease.start(at: at(2000))
        #expect(lease.idleRemaining(at: at(2010)) == .seconds(90) && lease.lifeRemaining(at: at(2010)) == .seconds(40))
    }

    /// `hobo exec` or `hobo view` during boot: the countdown begins with them already holding it.
    @Test func whatBeganDuringBootHoldsItOnceItStarts() {
        var lease = Lease(idleTimeout: .seconds(100), maxLife: nil)
        lease.requestBegan(at: at(10))
        lease.setWindowShown(true, at: at(20))
        lease.start(at: at(30))
        #expect(lease.idleRemaining(at: at(5000)) == nil && lease.expiry(at: at(5000)) == nil)
        lease.requestEnded(at: at(5000))
        #expect(lease.idleRemaining(at: at(5000)) == nil, "the window is still showing")
        lease.setWindowShown(false, at: at(6000))
        #expect(lease.idleRemaining(at: at(6000)) == .seconds(100))
    }

    @Test func expiresOnceTheIdleTimeoutHasPassed() {
        let lease = counting()
        #expect(lease.idleRemaining(at: at(99))?.secondsRoundedUp == 1 && lease.expiry(at: at(99)) == nil)
        #expect(lease.idleRemaining(at: at(100))?.secondsRoundedUp == 0 && lease.expiry(at: at(100)) == .idle(.seconds(100)))
        #expect(lease.idleRemaining(at: at(500)) == .zero && lease.expiry(at: at(500)) == .idle(.seconds(100)))
    }

    @Test func secondsRoundUp() {
        let lease = counting()
        #expect(lease.idleRemaining(at: start.advanced(by: .milliseconds(99_500)))?.secondsRoundedUp == 1)
    }

    @Test func aRenewalRestartsTheFullTimeout() {
        var lease = counting()
        lease.renew(at: at(90))
        #expect(lease.idleRemaining(at: at(90)) == .seconds(100))
        #expect(lease.expiry(at: at(189)) == nil && lease.expiry(at: at(190)) != nil)
    }

    @Test func aRunningRequestHoldsItAndItsEndRestartsIt() {
        var lease = counting()
        lease.requestBegan(at: at(50))
        #expect(lease.idleRemaining(at: at(5000)) == nil && lease.expiry(at: at(5000)) == nil)
        lease.requestEnded(at: at(5000))
        #expect(lease.idleRemaining(at: at(5000)) == .seconds(100))
    }

    @Test func everyRunningRequestHoldsIt() {
        var lease = counting()
        lease.requestBegan(at: at(10))
        lease.requestBegan(at: at(20))
        lease.requestEnded(at: at(30))
        #expect(lease.idleRemaining(at: at(40)) == nil, "one is still running")
        lease.requestEnded(at: at(50))
        #expect(lease.idleRemaining(at: at(50)) == .seconds(100))
    }

    @Test func aShowingWindowHoldsItAndHidingRestartsIt() {
        var lease = counting()
        lease.setWindowShown(true, at: at(50))
        #expect(lease.idleRemaining(at: at(5000)) == nil && lease.expiry(at: at(5000)) == nil)
        lease.setWindowShown(false, at: at(5000))
        #expect(lease.idleRemaining(at: at(5000)) == .seconds(100))
    }

    /// The VM process reports the window on every tick; only a change may restart the countdown.
    @Test func reportingAnUnchangedWindowDoesntRenew() {
        var lease = counting()
        lease.setWindowShown(false, at: at(50))
        #expect(lease.idleRemaining(at: at(50)) == .seconds(50))
    }

    @Test func theWindowAndARequestHoldItTogether() {
        var lease = counting()
        lease.setWindowShown(true, at: at(10))
        lease.requestBegan(at: at(20))
        lease.setWindowShown(false, at: at(30))
        #expect(lease.idleRemaining(at: at(40)) == nil, "the request is still running")
    }

    /// The incident behind the maximum life: a watcher's `exec` every minute kept a clone up for 11 hours.
    @Test func renewalsDontExtendTheMaximumLife() {
        var lease = counting(maxLife: 300)
        for minute in stride(from: 60, through: 240, by: 60) { lease.renew(at: at(minute)) }
        #expect(lease.lifeRemaining(at: at(250)) == .seconds(50))
        #expect(lease.expiry(at: at(299)) == nil && lease.expiry(at: at(300)) == .maxLife(.seconds(300)))
    }

    @Test func aRunningRequestDoesntHoldTheMaximumLife() {
        var lease = counting(maxLife: 300)
        lease.requestBegan(at: at(10))
        #expect(lease.idleRemaining(at: at(300)) == nil)
        #expect(lease.expiry(at: at(300)) == .maxLife(.seconds(300)))
    }

    /// A person may be using the VM through its window; the life goes on counting, so closing the
    /// window past it ends the run at once.
    @Test func aShowingWindowHoldsTheMaximumLifeUntilItCloses() {
        var lease = counting(maxLife: 300)
        lease.setWindowShown(true, at: at(10))
        #expect(lease.lifeRemaining(at: at(5000)) == nil && lease.expiry(at: at(5000)) == nil)
        lease.setWindowShown(false, at: at(5000))
        #expect(lease.idleRemaining(at: at(5000)) == .seconds(100), "the idle timeout restarts")
        #expect(lease.expiry(at: at(5000)) == .maxLife(.seconds(300)))
    }

    @Test func postponingLeavesAFullIdleTimeoutBeforeEitherCanEndIt() {
        var lease = counting(maxLife: 300)
        lease.postpone(at: at(400))
        #expect(lease.idleRemaining(at: at(400)) == .seconds(100) && lease.lifeRemaining(at: at(400)) == .seconds(100))
        #expect(lease.expiry(at: at(499)) == nil && lease.expiry(at: at(500)) == .maxLife(.seconds(300)))
        var idleOnly = counting()
        idleOnly.postpone(at: at(150))
        #expect(idleOnly.expiry(at: at(249)) == nil && idleOnly.expiry(at: at(250)) == .idle(.seconds(100)))
    }

    @Test func postponingWithoutAnIdleTimeoutLeavesAMinute() {
        var lease = Lease(idleTimeout: nil, maxLife: .seconds(300))
        lease.start(at: start)
        lease.postpone(at: at(400))
        #expect(lease.lifeRemaining(at: at(400)) == .seconds(60))
        #expect(lease.expiry(at: at(459)) == nil && lease.expiry(at: at(460)) == .maxLife(.seconds(300)))
    }

    @Test func postponingALifeNotYetOverLeavesIt() {
        var lease = counting(maxLife: 300)
        lease.postpone(at: at(100))
        #expect(lease.lifeRemaining(at: at(100)) == .seconds(200))
    }

    @Test func withoutAnIdleTimeoutOnlyTheMaximumLifeCounts() {
        var lease = Lease(idleTimeout: nil, maxLife: .seconds(300))
        lease.start(at: start)
        #expect(lease.idleRemaining(at: at(200)) == nil && lease.expiry(at: at(299)) == nil)
        #expect(lease.expiry(at: at(300)) == .maxLife(.seconds(300)))
    }
}
