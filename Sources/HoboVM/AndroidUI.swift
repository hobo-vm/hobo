import Foundation
import HoboControl
import HoboCore
import HoboUICore
import Synchronization

/// `hobo ui` for an Android emulator: `UIDriver` runs in the emulator's process, over a small
/// helper in the guest (`UIAndroid`) that speaks `RemoteBackend`'s JSON lines. It is a jar that
/// `app_process` runs as Android's `shell` user, through the same `UiAutomation` that Android's own
/// `uiautomator` uses, so nothing is installed and the app under test needs nothing added.
enum AndroidUI {
    private static let helper = AndroidFiles.toolDirectory + "/hobo-ui.jar"

    /// Puts the helper in the guest.
    static func install(_ adb: Adb) throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "hobo-ui-\(UUID().uuidString).jar")
        try Payloads.data("UI/hobo-ui-android.jar").write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        try adb.command(["push", file.path, helper], what: "copying hobo ui's helper into the emulator", timeout: 60)
    }

    /// Runs the command `arguments` give, printing what `hobo-ui` would, and gives its exit status.
    /// One runs at a time, by `commands`. `prepare` installs the helper if this run hasn't yet.
    static func run(
        _ arguments: [String], adb: Adb, refs: URL, commands: NSLock, prepare: @escaping @Sendable () throws -> Void,
        onOutput: @escaping @Sendable (GuestStream, Data) -> Void
    ) async -> Int32 {
        let json = arguments.contains("--json")
        // Handed to the driver's thread and used nowhere else, so safe though ParsableCommand isn't Sendable.
        nonisolated(unsafe) let command: any ParsableCommand
        do {
            command = try HoboUI.parseAsRoot(arguments)
        } catch {
            onOutput(.stderr, Data((HoboUI.usageError(for: error) + "\n").utf8))
            return 64
        }
        let session = AdbSession(adb: adb, script: "CLASSPATH=\(helper) exec app_process /system/bin app.hobo.ui.Main")
        // The driver blocks on the helper's answers, so off the cooperative pool; cancelling the
        // task (the client hanging up) ends the helper, which wakes it.
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Int32, Never>) in
                Thread.detachNewThread {
                    let status = commands.withLock {
                        defer { session.close() }
                        return GuestUI.drive(command, json: json, refs: refs, onOutput: onOutput) {
                            try prepare()
                            try session.start()
                            return try RemoteBackend(transport: session, device: AndroidControls(adb: adb))
                        }
                    }
                    continuation.resume(returning: status)
                }
            }
        } onCancel: {
            session.cancel()
        }
    }
}

/// What of the device is set through the emulator and Android's settings.
struct AndroidControls: UIDeviceControls {
    /// How long Android takes to turn the screen, which nothing says: an app that can't turn stays put.
    static let turnTime: TimeInterval = 1

    let adb: Adb

    /// Which way gravity pulls on the device held `orientation`, as its accelerometer reads it:
    /// Android turns the screen from that, as it would in a hand. The axes are those of the way up
    /// the device is made to be held, which for a tablet (`wide`) is on its side.
    static func gravity(_ orientation: HoboUI.Orientation, wide: Bool) -> String {
        let turns: [HoboUI.Orientation] = [.portrait, .landscapeLeft, .upsideDown, .landscapeRight]
        let pulls = ["0:9.81:0", "9.81:0:0", "0:-9.81:0", "-9.81:0:0"]
        let turn = turns.firstIndex(of: orientation)! + (wide ? 3 : 0)
        return pulls[turn % pulls.count]
    }

    func rotate(to orientation: HoboUI.Orientation) throws {
        // Turning can be switched off in the guest, which would leave every app put.
        let size = try adb.shell("settings put system accelerometer_rotation 1; wm size", what: "turning the emulator")
        // `Physical size: 1080x2424`, the way up the device is made to be held.
        let sides = size.split(whereSeparator: \.isNewline).first?.split(separator: " ").last?.split(separator: "x").compactMap { Int($0) } ?? []
        let wide = sides.count == 2 && sides[0] > sides[1]
        try adb.command(["emu", "sensor", "set", "acceleration", Self.gravity(orientation, wide: wide)], what: "turning the emulator")
        Thread.sleep(forTimeInterval: Self.turnTime)
    }

    func showKeyboard(_ shown: Bool) throws {
        try adb.shell("settings put secure show_ime_with_hard_keyboard \(shown ? 1 : 0)", what: "setting the on-screen keyboard")
    }
}

/// A command in the emulator spoken to in lines, as `AgentSession` is one in the other guests: each
/// `send` writes a line to its stdin and returns the next it prints. Blocking, for one thread at a time.
final class AdbSession: UITransport, Sendable {
    private struct State {
        var process: Process?
        var cancelled = false
    }
    private let state = Mutex(State())
    private let adb: Adb
    private let script: String
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private let pending = Mutex(Data())
    /// What it has said on stderr, for the error when it ends early.
    private let said = Mutex(Data())
    private let saidAll = DispatchSemaphore(value: 0)

    init(adb: Adb, script: String) {
        self.adb = adb
        self.script = script
    }

    func start() throws {
        try state.withLock { state in
            if state.cancelled { throw CancellationError() }
            let process = Process()
            process.executableURL = adb.executable
            process.arguments = adb.shell(script, input: true)
            process.standardInput = input
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            state.process = process
        }
        // A helper that has gone makes a write fail rather than kill this process.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        Thread.detachNewThread { [self] in
            let data = errors.fileHandleForReading.readDataToEndOfFile()
            said.withLock { $0 = data }
            saidAll.signal()
        }
    }

    func send(_ line: Data) throws -> Data {
        do {
            try input.fileHandleForWriting.write(contentsOf: line + Data("\n".utf8))
        } catch {
            throw ended()
        }
        return try pending.withLock { pending in
            while true {
                if let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
                    let line = Data(pending[pending.startIndex..<newline])
                    pending = Data(pending[(newline + 1)...])
                    return line
                }
                let data = output.fileHandleForReading.availableData
                guard !data.isEmpty else { throw ended() }
                pending.append(data)
            }
        }
    }

    private func ended() -> UIError {
        _ = saidAll.wait(timeout: .now() + 1)
        let said = String(decoding: said.withLock { $0 }, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return .failed("hobo ui's helper in the emulator ended early" + (said.isEmpty ? "" : ": \(said)"))
    }

    /// Ends the helper by ending its input, which it exits on.
    func close() {
        try? input.fileHandleForWriting.close()
        // Read to its end, which is when the helper has gone and the next may start.
        if state.withLock({ $0.process != nil }) { _ = try? output.fileHandleForReading.readToEnd() }
    }

    /// Ends the helper at once, whatever it is doing; a `send` waiting on it throws.
    func cancel() {
        state.withLock { state in
            state.cancelled = true
            if state.process?.isRunning == true { state.process?.terminate() }
        }
    }
}
