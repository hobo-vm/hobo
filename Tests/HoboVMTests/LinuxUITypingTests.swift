import Foundation
import Testing

/// How `hobo ui type` enters text on a Linux guest: hobo-ui-linux.py's `Input`, run by the host's
/// python3 with the guest's libraries, its input devices and GNOME Shell stubbed. Needs no VM.
@Suite struct LinuxUITypingTests {
    /// Prints what typing `text` did, in order: `commit:<text>` for text given to the shell's input
    /// method, `settle` for a wait until the keys before it are done, and a key's code for a key, after `C` and `S` for Ctrl and Shift.
    /// Without `commits` no field takes text from the input method, and `wait` is a wait for one to.
    private func typed(_ text: String, commits: Bool = true) throws -> [String] {
        let script = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Sources/HoboVM/Resources/UI/hobo-ui-linux.py").standardizedFileURL
        let harness = """
            import json, runpy, sys, types
            gi = types.ModuleType("gi")
            gi.require_version = lambda *_: None
            repository = types.ModuleType("gi.repository")
            repository.Atspi = repository.Gio = repository.GLib = types.SimpleNamespace()
            sys.modules.update({"gi": gi, "gi.repository": repository})
            sys.dont_write_bytecode = True
            backend = runpy.run_path(sys.argv[1])
            backend["time"].sleep = lambda _: None
            did = []
            class Shell:
                def keys_done(self):
                    did.append("settle")
                    return sys.argv[3] == "true"
                def commit(self, text, timeout=1):
                    if sys.argv[3] == "true":
                        did.append("commit:" + text)
                    elif timeout:
                        did.append("wait")
                    return sys.argv[3] == "true"
            input = backend["Input"]([0, 0, 100, 100], Shell())
            input.devices = lambda: None
            input.tap = lambda code, mods=(): did.append("".join({"control": "C", "shift": "S"}[m] for m in mods) + str(code))
            input.type(json.loads(sys.argv[2]))
            print(json.dumps(did))
            """
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/python3")
        // As JSON, which keeps the text's own form: Process decomposes an argument's accents.
        let json = text.unicodeScalars.map { $0.isASCII && $0.value >= 0x20 && $0 != "\"" && $0 != "\\" ? String($0) : $0.utf16.map { String(format: "\\u%04x", $0) }.joined() }.joined()
        process.arguments = ["-c", harness, script.path, "\"\(json)\"", "\(commits)"]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return try JSONDecoder().decode([String].self, from: data)
    }

    @Test func textTheLayoutHasIsTypedWithKeys() throws {
        #expect(try typed("aB 1!\r\n\t~") == ["30", "S48", "57", "2", "S2", "28", "15", "S41"])
    }

    @Test func textWithAnotherCharacterIsCommittedWhole() throws {
        #expect(try typed("Hello, café ✓") == ["settle", "commit:Hello, café ✓"])
        #expect(try typed("🚂") == ["settle", "commit:🚂"])
    }

    @Test func returnsAndTabsStayKeysTheAppHandlesBeforeTheNextCommit() throws {
        #expect(try typed("é\r\nb\té\n") == ["settle", "commit:é", "28", "settle", "commit:b", "15", "settle", "commit:é", "28"])
    }

    @Test func longTextIsCommittedInPieces() throws {
        let long = String(repeating: "é", count: 1200)
        let pieces = try typed(long).filter { $0 != "settle" }.map { $0.dropFirst("commit:".count) }
        #expect(pieces.map(\.count) == [500, 500, 200])
        #expect(pieces.joined() == long)
    }

    /// An X11 app, or a desktop whose extension is from before it could commit.
    @Test func withoutTheShellsInputMethodItIsIBussUnicodeEntry() throws {
        #expect(try typed("a✓ ", commits: false) == ["settle", "wait", "30", "CS22", "3", "8", "2", "4", "57", "57"])
    }

    @Test func withoutTheShellsInputMethodOnlyTheFirstLineWaitsForAField() throws {
        #expect(try typed("✓\na\nb", commits: false) == ["settle", "wait", "CS22", "3", "8", "2", "4", "57", "28", "settle", "30", "28", "settle", "48"])
    }
}
