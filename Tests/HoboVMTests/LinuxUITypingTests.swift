import Foundation
import Testing

/// How `hobo ui type` enters text on a Linux guest: hobo-ui-linux.py's `Input` and `Shell`, run by the host's
/// python3 with the guest's libraries, its input devices and GNOME Shell stubbed. Needs no VM.
@Suite struct LinuxUITypingTests {
    /// Runs `code` with the backend loaded as `backend` and returns the strings it adds to `did`.
    private func run(_ code: String, _ arguments: [String]) throws -> [String] {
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
            did = []
            \(code)
            print(json.dumps(did))
            """
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = ["-c", harness, script.path] + arguments
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return try JSONDecoder().decode([String].self, from: data)
    }

    /// What typing `text` did, in order: `commit:<text>` for text given to the shell's input method,
    /// `settle` for a wait until the keys before it are done, and a key's code for a key, after `C`
    /// and `S` for Ctrl and Shift. Without `commits` no field takes text from the input method, and
    /// `wait` is a wait for one to.
    private func typed(_ text: String, commits: Bool = true) throws -> [String] {
        // As JSON, which keeps the text's own form: Process decomposes an argument's accents.
        let json = text.utf16.map { String(format: "\\u%04x", $0) }.joined()
        return try run("""
            backend["time"].sleep = lambda _: None
            commits = sys.argv[3] == "true"
            class Shell:
                def keys_done(self):
                    did.append("settle")
                def commit(self, text, timeout=1):
                    if commits:
                        did.append("commit:" + text)
                    elif timeout:
                        did.append("wait")
                    return commits
            input = backend["Input"]([0, 0, 100, 100], Shell())
            input.devices = lambda: None
            input.tap = lambda code, mods=(): did.append("".join({"control": "C", "shift": "S"}[m] for m in mods) + str(code))
            input.type(json.loads(sys.argv[2]))
            """, ["\"\(json)\"", "\(commits)"])
    }

    /// What `Shell.commit` came to (`True`, `False` or `failed`), after a `call` for each time it
    /// asked the extension. Each of `replies` answers one call, the last one every later call too:
    /// `true`, `false`, or a D-Bus error's message.
    private func committed(replies: [String]) throws -> [String] {
        try run("""
            replies = sys.argv[2:]
            clock = [0.0]
            backend["time"].monotonic = lambda: clock[0]
            def sleep(seconds):
                clock[0] += seconds
            backend["time"].sleep = sleep
            class Error(Exception):
                message = property(str)
            class Bus:
                def call_sync(self, *_):
                    did.append("call")
                    reply = replies.pop(0) if len(replies) > 1 else replies[0]
                    if reply not in ("true", "false"):
                        raise Error(reply)
                    return types.SimpleNamespace(unpack=lambda: (reply == "true",))
            stub = repository.GLib
            stub.Error = Error
            stub.Variant = stub.VariantType = lambda *_: None
            stub.BusType = types.SimpleNamespace(SESSION=0)
            stub.DBusCallFlags = types.SimpleNamespace(NONE=0)
            stub.bus_get_sync = lambda *_: Bus()
            try:
                did.append(str(backend["Shell"]().commit("é")))
            except backend["Failure"]:
                did.append("failed")
            """, replies)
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

    @Test func aCommitWaitsForAFieldToTakeTheFocus() throws {
        #expect(try committed(replies: ["false", "false", "true"]) == ["call", "call", "call", "True"])
    }

    @Test func aCommitGivesUpWhereNoFieldTakesText() throws {
        #expect(try committed(replies: ["false"]).last == "False")
    }

    /// An extension from before it could commit has no such method, which leaves the text to keys;
    /// any other error may have come after the text went in, so typing it again would double it.
    @Test func onlyAnExtensionWithoutCommitIsTakenAsNoField() throws {
        #expect(try committed(replies: ["GDBus.Error:org.freedesktop.DBus.Error.UnknownMethod: No such method"]).last == "False")
        #expect(try committed(replies: ["Timeout was reached"]) == ["call", "failed"])
    }
}
