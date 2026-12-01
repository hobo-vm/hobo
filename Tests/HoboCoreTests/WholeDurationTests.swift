import Testing
@testable import HoboCore

struct WholeDurationTests {
    @Test(arguments: [("90s", 90), ("30m", 1800), ("2h", 7200), ("1s", 1)])
    func parsesANumberAndAUnit(text: String, seconds: Int) {
        #expect(WholeDuration(parsing: text)?.seconds == seconds)
    }

    /// A bare number or zero must not mean "at once"; `off` is the idle timeout's own word.
    @Test(arguments: ["", "0", "30", "0m", "m", "-5m", "+5m", "1.5h", "5 m", "5M", "1d", "off", "٣m", "99999999999999999h"])
    func refusesAnythingElse(text: String) {
        #expect(WholeDuration(parsing: text) == nil)
    }

    @Test(arguments: [(90, "90s"), (1800, "30m"), (5400, "90m"), (7200, "2h")])
    func describesItselfInTheFormItParses(seconds: Int, text: String) {
        #expect(WholeDuration(seconds: seconds).description == text)
        #expect(WholeDuration(parsing: text) == WholeDuration(seconds: seconds))
    }
}
