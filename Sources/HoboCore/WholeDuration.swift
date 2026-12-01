/// A positive whole number of seconds, written as a number and a unit (`90s`, `30m`, `2h`), as
/// `start --idle-timeout` and `exec --timeout` take it.
public struct WholeDuration: Equatable, Sendable {
    /// Always positive when parsed.
    public let seconds: Int

    public init(seconds: Int) { self.seconds = seconds }

    /// Largest first, for `description`.
    private static let units: [(suffix: Character, seconds: Int)] = [("h", 3600), ("m", 60), ("s", 1)]

    /// Nil for anything else, even a bare number or `0`: a typo mustn't mean "at once" or "never".
    public init?(parsing text: String) {
        guard let suffix = text.last, let unit = Self.units.first(where: { $0.suffix == suffix }),
              text.dropLast().allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(text.dropLast()), value > 0,
              case (let seconds, false) = value.multipliedReportingOverflow(by: unit.seconds)
        else { return nil }
        self.seconds = seconds
    }

    public var duration: Duration { .seconds(seconds) }
}

extension WholeDuration: CustomStringConvertible {
    /// The form `init(parsing:)` reads, in the largest unit that divides evenly: `90s`, `30m`, `2h`.
    public var description: String {
        let unit = Self.units.first { seconds % $0.seconds == 0 } ?? (suffix: "s", seconds: 1)
        return "\(seconds / unit.seconds)\(unit.suffix)"
    }
}
