import Foundation
import HoboControl
import HoboCore
import Synchronization

/// An iOS simulator's device, as its process drives it with `simctl` (decision 28).
final class SimulatorHost: HostedDevice {
    let kind = "simulator"
    let adbAddress: String? = nil

    let device: SimulatorDevice
    let deviceSet: URL
    let simctl: Simctl
    let name: String
    /// `hobo ui`'s handle on the device, made by its first command and kept for the run, which
    /// keeps the turn it gave the device.
    private let uiDevice = Mutex<SimulatorUIDevice?>(nil)

    init(device: SimulatorDevice, deviceSet: URL, simctl: Simctl, name: String) {
        self.device = device
        self.deviceSet = deviceSet
        self.simctl = simctl
        self.name = name
    }

    /// Runs a blocking `simctl` call off the caller's actor, so the control socket still answers.
    private func onSimctl<T: Sendable>(_ body: @escaping @Sendable (Simctl, URL) throws -> T) async throws -> T {
        try await Task.detached { [simctl, deviceSet] in try body(simctl, deviceSet) }.value
    }

    func boot() async throws { try await onSimctl { [device] simctl, set in try simctl.boot(device.udid, in: set) } }

    func health() async throws -> DeviceHealth {
        switch try await onSimctl({ [device] simctl, set in try simctl.state(of: device.udid, in: set) }) {
        case nil: .failed("the simulator's device is gone")
        case .shutdown: .shutDown
        default: .running
        }
    }

    /// A simulator has no slower, gentler way down for `force` to skip. A device that is missing has
    /// nothing to shut down.
    func shutDown(force: Bool) async throws {
        do {
            try await onSimctl { [device] simctl, set in try simctl.shutdown(device.udid, in: set) }
        } catch SimulatorError.missingDevice {}
    }

    func exec(_ command: [String], onOutput: @escaping Output) async throws -> Int32 {
        try await StreamedProcess.run(Simctl.xcrun, Simctl.arguments(set: deviceSet, ["spawn", device.udid] + command), onOutput: onOutput)
    }

    func screenshot(onOutput: @escaping Output) async throws -> Int32 {
        // `simctl` writes a capture only to a file.
        let file = FileManager.default.temporaryDirectory.appending(path: "hobo-screenshot-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try await onSimctl { [device] simctl, set in try simctl.screenshot(device.udid, in: set, to: file) }
        onOutput(.stdout, try Data(contentsOf: file))
        return 0
    }

    func app(_ app: GuestApp, onOutput: @escaping Output) async throws -> Int32 {
        try await SimulatorApps(simctl: simctl, device: device, deviceSet: deviceSet).run(app, onOutput: onOutput)
    }

    func ui(_ arguments: [String], refs: URL, onOutput: @escaping Output) async throws -> Int32 {
        let ui = try uiDevice.withLock { kept in
            let ui = try kept ?? SimulatorUIDevice(udid: device.udid, deviceSet: deviceSet)
            kept = ui
            return ui
        }
        return await SimulatorUI.run(arguments, device: ui, refs: refs, onOutput: onOutput)
    }

    func copy(_ copy: GuestCopy, onOutput: @escaping Output) async throws -> Int32 {
        throw GuestKindError.unavailable(.copy, name: name, os: .iOS)
    }

    func remove(_ remove: GuestRemove, onOutput: @escaping Output) async throws -> Int32 {
        throw GuestKindError.unavailable(.remove, name: name, os: .iOS)
    }

    @MainActor func makeWindow(log: @escaping @Sendable (String) -> Void) throws -> SimulatorWindow {
        let kit = try SimulatorKitDevice(developerDirectory: try Simctl.developerDirectory(), deviceSet: deviceSet, udid: device.udid, log: log)
        return try SimulatorWindow(device: kit, name: name)
    }
}

/// `hobo app` in a running simulator: each `GuestApp` step, through `simctl`.
struct SimulatorApps: Sendable {
    /// How often a waited-for app's output files and process are looked at.
    static let followInterval: Duration = .milliseconds(200)

    let simctl: Simctl
    let device: SimulatorDevice
    let deviceSet: URL

    /// Does `app`, and returns the request's exit status. `simctl` failing throws.
    func run(_ app: GuestApp, onOutput: @escaping @Sendable (GuestStream, Data) -> Void) async throws -> Int32 {
        switch app {
        case .install(let path):
            try simctl.install(URL(filePath: path), on: device.udid, in: deviceSet)
        case .uninstall(let bundleID):
            try simctl.uninstall(bundleID, on: device.udid, in: deviceSet)
        case .terminate(let bundleID):
            // An app that wasn't running is as ended as one that was.
            _ = try simctl.terminate(bundleID, on: device.udid, in: deviceSet)
        case .launch(let bundleID, let arguments, let environment, let wait):
            try GuestApp.validate(bundleID: bundleID, for: .iOS)
            let output = GuestApp.Output(bundleID: bundleID, device: device, deviceSet: deviceSet)
            let pid: Int32?
            do {
                pid = try simctl.launch(
                    bundleID, arguments: arguments, environment: environment, stdout: output.stdoutInDevice, stderr: output.stderrInDevice,
                    on: device.udid, in: deviceSet,
                    // The last launch's output, which this one's replaces.
                    clearOutput: { for file in [output.stdout, output.stderr] { try? FileManager.default.removeItem(at: file) } },
                    hasOutput: { [output.stdout, output.stderr].contains { (try? Data(contentsOf: $0))?.isEmpty == false } }
                )
            } catch SimulatorError.endedAtLaunch where wait {
                // A run like any other, over before there was a process to follow.
                pid = nil
            }
            if wait {
                await follow(output, pid: pid, onOutput: onOutput)
            } else if let pid {
                let launch = AppLaunch(bundleID: bundleID, pid: pid, stdout: output.stdout.path, stderr: output.stderr.path)
                onOutput(.stdout, try JSONEncoder().encode(launch))
            }
        }
        return 0
    }

    /// `launch --wait`: passes on what the app writes to its output files until its process is
    /// gone, then what is left in them. A simulator's processes are this Mac's, so the app's is
    /// watched directly; nil is one already gone. Cancelled (the client hung up), it ends the app.
    private func follow(_ output: GuestApp.Output, pid: Int32?, onOutput: @Sendable (GuestStream, Data) -> Void) async {
        var offsets: [GuestStream: UInt64] = [:]
        func drain() {
            for (stream, file) in [(GuestStream.stdout, output.stdout), (.stderr, output.stderr)] {
                guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
                defer { try? handle.close() }
                try? handle.seek(toOffset: offsets[stream] ?? 0)
                guard let data = try? handle.readToEnd(), !data.isEmpty else { continue }
                offsets[stream, default: 0] += UInt64(data.count)
                onOutput(stream, data)
            }
        }
        while let pid, kill(pid, 0) == 0 {
            if Task.isCancelled {
                kill(pid, SIGTERM)
                return
            }
            drain()
            try? await Task.sleep(for: Self.followInterval)
        }
        drain()
    }
}
