/// Keys as USB HID keyboard usages (page 7), which is how an iOS simulator takes them: as a
/// hardware keyboard on a US layout, the one a new simulator has. `key`'s names and `type`'s
/// characters both come down to these.
public enum HIDKeys {
    /// A key press: the key's usage, and whether Shift and Option go with it.
    public struct Stroke: Equatable, Sendable {
        public var usage: UInt32
        public var shift: Bool
        public var option: Bool

        public init(_ usage: UInt32, shift: Bool = false, option: Bool = false) {
            self.usage = usage
            self.shift = shift
            self.option = option
        }
    }

    /// The usage of a modifier's left-hand key. `fn` has none: a keyboard sends it to its own
    /// firmware, not to the host.
    public static func usage(of modifier: Modifier) -> UInt32? {
        switch modifier {
        case .control: 224
        case .shift: 225
        case .option: 226
        case .command: 227
        case .function: nil
        }
    }

    /// The usage of the key `KeySpec` names (after `KeySpec.canonical`).
    public static func usage(ofKey name: String) -> UInt32? { keys[name] }

    /// The key presses a US keyboard types `character` with, as a Mac's does: Shift for capitals,
    /// Option for å, ß, €, “ and the like, and Option's dead keys then a letter for an accent
    /// (Option-e then e is é). Nil for one it has no keys for, CJK and emoji among them, which `type`
    /// pastes. Checked on an iOS 27.2 simulator.
    public static func strokes(for character: Character) -> [Stroke]? { characters[character] }

    static let keys: [String: UInt32] = {
        var keys: [String: UInt32] = [
            "return": 40, "escape": 41, "delete": 42, "tab": 43, "space": 44,
            "-": 45, "=": 46, "[": 47, "]": 48, "\\": 49, ";": 51, "'": 52, "`": 53, ",": 54, ".": 55, "/": 56,
            "home": 74, "pageup": 75, "forwarddelete": 76, "end": 77, "pagedown": 78,
            "right": 79, "left": 80, "down": 81, "up": 82,
        ]
        for (offset, letter) in "abcdefghijklmnopqrstuvwxyz".enumerated() { keys[String(letter)] = 4 + UInt32(offset) }
        for (offset, digit) in "1234567890".enumerated() { keys[String(digit)] = 30 + UInt32(offset) }
        for number in 1...12 { keys["f\(number)"] = 57 + UInt32(number) }
        return keys
    }()

    static let characters: [Character: [Stroke]] = {
        var characters: [Character: [Stroke]] = [" ": [Stroke(44)], "\n": [Stroke(40)], "\t": [Stroke(43)]]
        func key(_ name: Character) -> UInt32 { keys[String(name)]! }
        for (name, usage) in keys where name.count == 1 {
            let character = Character(name)
            characters[character] = [Stroke(usage)]
            if character.isLetter, let upper = name.uppercased().first { characters[upper] = [Stroke(usage, shift: true)] }
        }
        // What Shift makes of each key on a US keyboard.
        let shifted: [(Character, Character)] = [
            ("!", "1"), ("@", "2"), ("#", "3"), ("$", "4"), ("%", "5"), ("^", "6"), ("&", "7"), ("*", "8"), ("(", "9"), (")", "0"),
            ("_", "-"), ("+", "="), ("{", "["), ("}", "]"), ("|", "\\"), (":", ";"), ("\"", "'"), ("~", "`"), ("<", ","), (">", "."), ("?", "/"),
        ]
        for (character, on) in shifted { characters[character] = [Stroke(key(on), shift: true)] }
        // What Option makes, and with Shift.
        let option: [(Character, Character, Bool)] = [
            ("å", "a", false), ("Å", "a", true), ("ç", "c", false), ("Ç", "c", true), ("ß", "s", false), ("ø", "o", false), ("Ø", "o", true),
            ("æ", "'", false), ("Æ", "'", true), ("œ", "q", false), ("Œ", "q", true), ("¡", "1", false), ("¿", "/", true),
            ("€", "2", true), ("£", "3", false), ("¥", "y", false), ("©", "g", false), ("®", "r", false), ("™", "2", false),
            ("°", "8", true), ("•", "8", false), ("–", "-", false), ("—", "-", true), ("…", ";", false),
            ("“", "[", false), ("”", "[", true), ("‘", "]", false), ("’", "]", true),
        ]
        for (character, on, shift) in option { characters[character] = [Stroke(key(on), shift: shift, option: true)] }
        // Option's dead keys: the accent, then the letter it goes on.
        let accents: [(dead: Character, letters: String, accented: String)] = [
            ("e", "aeiouAEIOU", "áéíóúÁÉÍÓÚ"), ("`", "aeiouAEIOU", "àèìòùÀÈÌÒÙ"), ("i", "aeiouAEIOU", "âêîôûÂÊÎÔÛ"),
            ("u", "aeiouyAEIOU", "äëïöüÿÄËÏÖÜ"), ("n", "anoANO", "ãñõÃÑÕ"),
        ]
        for accent in accents {
            for (letter, accented) in zip(accent.letters, accent.accented) {
                characters[accented] = [Stroke(key(accent.dead), option: true)] + characters[letter]!
            }
        }
        return characters
    }()
}
