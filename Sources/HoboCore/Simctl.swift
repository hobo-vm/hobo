import Foundation
import Synchronization

/// Xcode's `simctl`, run through `xcrun`: how hobo makes, boots and drives iOS simulators
/// (decision 28). Every simulator is the one device of a device set of its own, beside the
/// bundles (`VMStore.simulatorSet`), so `--set` goes on every call that names a device, and
/// nothing here touches the simulators Xcode lists.
public struct Simctl: Sendable {
    /// What a `simctl` run left: its exit status, its stdout, and its stderr as text.
    public struct Output: Sendable {
        public var status: Int32
        public var stdout: Data
        public var stderr: String

        public init(status: Int32, stdout: Data = Data(), stderr: String = "") {
            self.status = status
            self.stdout = stdout
            self.stderr = stderr
        }

        var text: String { String(decoding: stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// Runs `xcrun simctl` with these arguments to completion, with `environment` added to this
    /// process's own.
    public typealias Runner = @Sendable (_ arguments: [String], _ environment: [String: String]) throws -> Output

    public static let xcrun = "/usr/bin/xcrun"

    let run: Runner

    public init(run: @escaping Runner) { self.run = run }

    public static let system = Simctl { arguments, environment in
        let process = Process()
        process.executableURL = URL(filePath: xcrun)
        process.arguments = ["simctl"] + arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, added in added }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw SimulatorError.noSimctl(error.localizedDescription)
        }
        // stderr on a thread of its own, so a tool that fills one pipe can't block on the other.
        let errors = Mutex(Data())
        let collected = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let data = err.fileHandleForReading.readDataToEndOfFile()
            errors.withLock { $0 = data }
            collected.signal()
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        collected.wait()
        process.waitUntilExit()
        return Output(status: process.terminationStatus, stdout: data, stderr: String(decoding: errors.withLock { $0 }, as: UTF8.self))
    }

    /// A device's state, as `simctl list` names it.
    public enum State: String, Sendable {
        case shutdown = "Shutdown"
        case booting = "Booting"
        case booted = "Booted"
        case shuttingDown = "Shutting Down"
        /// A state this build has no name for.
        case other
    }

    /// The arguments, after `xcrun`, of a `simctl` command on the device set at `set`: for a
    /// caller that runs the process itself, to stream what it prints.
    public static func arguments(set: URL, _ command: [String]) -> [String] {
        ["simctl", "--set", set.path] + command
    }

    /// The installed iOS runtimes and the device types each can run.
    public func catalog() throws -> SimulatorCatalog {
        try SimulatorCatalog.parse(try checked(["list", "runtimes", "-j"], what: "listing the installed runtimes").stdout)
    }

    /// Makes the device set at `set` and one device in it, and returns the device's UDID.
    public func create(in set: URL, name: String, deviceType: String, runtime: String) throws -> String {
        try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
        return try udid(from: checked(set, ["create", name, deviceType, runtime], what: "creating the simulator"))
    }

    /// Boots the device, if it isn't booted, and waits until it has finished booting.
    public func boot(_ udid: String, in set: URL) throws {
        try checked(set, ["bootstatus", udid, "-b"], what: "booting the simulator")
    }

    /// The device's state, or nil if the set no longer has it.
    public func state(of udid: String, in set: URL) throws -> State? {
        struct Listing: Decodable {
            struct Device: Decodable {
                var udid: String
                var state: String
            }

            var devices: [String: [Device]]
        }
        let output = try checked(set, ["list", "devices", "-j"], what: "reading the simulator's state")
        let listing = try JSONDecoder().decode(Listing.self, from: output.stdout)
        guard let device = listing.devices.values.joined().first(where: { $0.udid == udid }) else { return nil }
        return State(rawValue: device.state) ?? .other
    }

    /// Shuts the device down. One that is already off is fine.
    public func shutdown(_ udid: String, in set: URL) throws {
        let output = try run(set, ["shutdown", udid])
        if output.status != 0, try state(of: udid, in: set) != .shutdown {
            throw SimulatorError.failed("shutting the simulator down", output.status, output.stderr)
        }
    }

    /// Shuts down whatever in the device set at `set` is still booted: a simulator whose hobo
    /// process was killed runs on without it. Before its bundle is deleted, the logs CoreSimulator
    /// keeps for its devices outside the set go too, unless `keepingLogs`. A bundle with no device
    /// set (a VM's) is left alone, and nothing failing here stops the caller.
    public func retire(deviceSet set: URL, keepingLogs: Bool = false) {
        guard let devices = try? FileManager.default.contentsOfDirectory(atPath: set.path) else { return }
        _ = try? run(set, ["shutdown", "all"])
        for udid in devices where !keepingLogs && UUID(uuidString: udid) != nil {
            try? FileManager.default.removeItem(at: Self.logs.appending(path: udid))
        }
    }

    /// Where CoreSimulator keeps each device's logs, by UDID, whatever set the device is in.
    static let logs = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/CoreSimulator")

    /// The Xcode `xcrun` uses (`DEVELOPER_DIR`, else `xcode-select`'s), as its `Contents/Developer`:
    /// a simulator's window loads Xcode's simulator frameworks from beside it.
    public static func developerDirectory() throws -> URL {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/xcode-select")
        process.arguments = ["--print-path"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw SimulatorError.noSimctl(error.localizedDescription)
        }
        let path = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        guard process.terminationStatus == 0, !path.isEmpty else { throw SimulatorError.noSimctl("xcode-select found no Xcode") }
        return URL(filePath: path, directoryHint: .isDirectory)
    }

    /// Saves a PNG of the device's screen at `file`.
    public func screenshot(_ udid: String, in set: URL, to file: URL) throws {
        try checked(set, ["io", udid, "screenshot", "--type=png", file.path], what: "capturing the simulator's screen")
    }

    public func install(_ app: URL, on udid: String, in set: URL) throws {
        try checked(set, ["install", udid, app.path], what: "installing \(app.lastPathComponent)")
    }

    public func uninstall(_ bundleID: String, on udid: String, in set: URL) throws {
        try checked(set, ["uninstall", udid, bundleID], what: "uninstalling \(bundleID)")
    }

    /// Ends the app's process. Returns false if it wasn't running.
    public func terminate(_ bundleID: String, on udid: String, in set: URL) throws -> Bool {
        let output = try run(set, ["terminate", udid, bundleID])
        if output.status == 0 { return true }
        // ESRCH, which is all that tells "not running" from another failure.
        if output.stderr.contains("found nothing to terminate") { return false }
        throw SimulatorError.failed("terminating \(bundleID)", output.status, output.stderr)
    }

    /// How long `launch` goes on retrying an app that isn't launchable yet, and how often, in seconds.
    static let launchRetry: (window: TimeInterval, interval: TimeInterval) = (10, 0.5)

    /// Launches the app, ending a copy that is already running so that this launch's arguments and
    /// environment are the ones it has, and returns its process ID. `stdout` and `stderr` are
    /// paths in the device's own filesystem (`SimulatorApp.Output`), where the app's output goes.
    /// The first launch after an app's first install on a device fails with no process and no
    /// error, and one a second later works, with nothing `simctl` reports telling them apart
    /// beforehand (Xcode 27.2), so that one failure is retried for a while.
    public func launch(
        _ bundleID: String, arguments: [String], environment: [String: String], stdout: String, stderr: String,
        on udid: String, in set: URL
    ) throws -> Int32 {
        let child = Dictionary(uniqueKeysWithValues: environment.map { ("SIMCTL_CHILD_\($0.key)", $0.value) })
        let command = ["launch", "--terminate-running-process", "--stdout=\(stdout)", "--stderr=\(stderr)", udid, bundleID] + arguments
        let deadline = Date.now.addingTimeInterval(Self.launchRetry.window)
        var output = try run(set, command, environment: child)
        while output.status != 0, output.stderr.contains("did not return a process handle"), Date.now < deadline {
            Thread.sleep(forTimeInterval: Self.launchRetry.interval)
            output = try run(set, command, environment: child)
        }
        guard output.status == 0 else { throw SimulatorError.failed("launching \(bundleID)", output.status, output.stderr) }
        // `<bundle ID>: <pid>`.
        guard let pid = output.text.split(separator: ":").last.flatMap({ Int32($0.trimmingCharacters(in: .whitespaces)) }) else {
            throw SimulatorError.failed("launching \(bundleID)", 0, "simctl printed no process ID: \(output.text)")
        }
        return pid
    }

    /// Runs `command` on the device set at `set`. A device the command names that the set doesn't
    /// have is `SimulatorError.missingDevice`, whatever the command was.
    private func run(_ set: URL, _ command: [String], environment: [String: String] = [:]) throws -> Output {
        let output = try run(["--set", set.path] + command, environment)
        guard output.status != 0 else { return output }
        let isMissing = { (argument: String) in UUID(uuidString: argument) != nil && output.stderr.contains("Invalid device: \(argument)") }
        if let udid = command.first(where: isMissing) { throw SimulatorError.missingDevice(udid, set: set.path) }
        return output
    }

    @discardableResult
    private func checked(_ set: URL, _ command: [String], what: String) throws -> Output {
        let output = try run(set, command)
        guard output.status == 0 else { throw SimulatorError.failed(what, output.status, output.stderr) }
        return output
    }

    @discardableResult
    private func checked(_ arguments: [String], what: String) throws -> Output {
        let output = try run(arguments, [:])
        guard output.status == 0 else { throw SimulatorError.failed(what, output.status, output.stderr) }
        return output
    }

    private func udid(from output: Output) throws -> String {
        let text = output.text
        guard UUID(uuidString: text) != nil else { throw SimulatorError.failed("reading the new simulator's ID", 0, "simctl printed \(text)") }
        return text
    }
}

public enum SimulatorError: Error, Equatable, CustomStringConvertible {
    /// `xcrun` couldn't be run at all.
    case noSimctl(String)
    case failed(String, Int32, String)
    case noRuntimes
    case unknownRuntime(String, installed: [String])
    case unknownDevice(String, runtime: String, known: [String])
    /// The device set at `set` has no device `udid` (simctl's "Invalid device"): its files are
    /// gone, or CoreSimulator no longer knows it.
    case missingDevice(String, set: String)

    /// How to get a runtime, which hobo leaves to Xcode: its store of them isn't hobo's.
    static let installHint = "xcodebuild -downloadPlatform iOS installs the newest, and Xcode's Settings > Components has the others"

    public var description: String {
        switch self {
        case .noSimctl(let reason): "can't run \(Simctl.xcrun) simctl (\(reason)); iOS simulators need Xcode"
        case .failed(let what, let status, let stderr):
            // simctl's own message, without the usage text some failures print after it.
            "\(what) failed" + (status == 0 ? "" : " (simctl exited \(status))")
                + (stderr.isEmpty ? "" : ": " + stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        case .noRuntimes: "Xcode has no iOS simulator runtime installed (\(Self.installHint))"
        case .unknownRuntime(let name, let installed):
            "no iOS simulator runtime \"\(name)\" is installed; Xcode has \(installed.joined(separator: ", ")) (\(Self.installHint))"
        case .unknownDevice(let name, let runtime, let known):
            "\(runtime) has no device type \"\(name)\"; it has \(known.joined(separator: ", ")) (hobo images --os ios lists them all)"
        case .missingDevice(let udid, let set):
            "the simulator's device \(udid) is missing from \(set); delete the simulator and create it again"
        }
    }
}
