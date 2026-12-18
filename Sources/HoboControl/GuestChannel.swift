import Foundation
import HoboCore

/// Reaches a running VM's guest on behalf of a client (the CLI, MCP): its IP, and `exec`, `cp` and
/// `provision`, which the VM process runs through the guest's agent (or SSH) and streams back
/// (decision 15).
public struct GuestChannel: Sendable {
    public var store: VMStore

    public init(store: VMStore = .standard()) {
        self.store = store
    }

    /// The guest's IP as its VM process knows it (its DHCP lease).
    public func ipAddress(_ name: String) throws -> String {
        try address(name).ipAddress
    }

    /// The VM's name as stored and its guest's IP, as `hobo ip --json` reports them. Whoever asks is
    /// about to use the guest, so this renews its idle timeout; SSH itself never reaches the socket.
    public func address(_ name: String) throws -> GuestAddress {
        let (vm, job) = try runningJob(name)
        try vm.require(.ip)
        let status = try ControlClient.renew(at: job.socket)
        guard let ip = status.ipAddress else { throw GuestChannelError.noIPAddress(vm.name, status.detail) }
        return GuestAddress(name: vm.name, ipAddress: ip)
    }

    /// Runs `command` in the guest, in its desktop session if `gui`, and returns its exit status.
    /// With a `timeout`, a command still running when it has passed is ended, and this throws
    /// `GuestChannelError.timedOut`.
    public func exec(
        _ name: String, command: [String], gui: Bool = false, timeout: WholeDuration? = nil,
        onOutput: (GuestStream, Data) throws -> Void
    ) throws -> Int32 {
        if gui { try store.find(name).require(.guiExec) }
        let request = ControlRequest.exec(command: command, gui: gui)
        guard let timeout else { return try stream(request, name: name, onOutput: onOutput) }
        do {
            let deadline = SuspendingClock().now.advanced(by: timeout.duration)
            return try stream(request, name: name, deadline: deadline, onOutput: onOutput)
        } catch ControlError.deadlinePassed {
            // stream() has closed the connection, which cancels the request: the VM process has the
            // agent kill the command's process group.
            throw GuestChannelError.timedOut(name, timeout)
        }
    }

    /// `hobo ui`: runs hobo-ui in a macOS guest with `arguments`, or the driver in the VM process for
    /// another guest, and returns its exit status. A command that fails, or can't run, goes in the
    /// home's `UIFailureLog` with what it printed.
    public func ui(_ name: String, arguments: [String], onOutput: (GuestStream, Data) throws -> Void) throws -> Int32 {
        let failures = UIFailureLog(file: store.home.uiFailures)
        var printed = Data()
        do {
            let status = try uiUnrecorded(name, arguments: arguments) { stream, data in
                // Both streams, in the order they came.
                printed += data
                try onOutput(stream, data)
            }
            if status != 0 { try? failures.record(vm: name, arguments: arguments, result: "exit \(status)", output: printed) }
            return status
        } catch {
            try? failures.record(vm: name, arguments: arguments, result: "\(error)", output: printed)
            throw error
        }
    }

    private func uiUnrecorded(_ name: String, arguments: [String], onOutput: (GuestStream, Data) throws -> Void) throws -> Int32 {
        let (vm, _) = try runningJob(name)
        let config = try VMConfig.load(from: vm.bundle.appending(path: VMStore.configFile))
        if let major = config.macOSMajor, major < Conventions.uiToolMinimumMajor {
            throw GuestChannelError.uiNeedsNewerGuest(vm.name, config.osDescription)
        }
        return try stream(.ui(arguments: arguments), name: name, onOutput: onOutput)
    }

    /// Captures the guest's screen from inside its desktop session (decision 17), or a simulator's
    /// or an emulator's from the host, by its process.
    public func screenshot(_ name: String) throws -> GuestScreenshot {
        // Says that a VM is being built or stopped, before its config.json is read.
        let (vm, _) = try runningJob(name)
        var png = Data()
        var errors = Data()
        let config = try VMConfig.load(from: vm.bundle.appending(path: VMStore.configFile))
        let collect: (GuestStream, Data) -> Void = { stream, data in
            switch stream {
            case .stdout: png += data
            case .stderr: errors += data
            }
        }
        let status = if let command = GuestScreenshot.command(for: config.os) {
            try exec(name, command: command, gui: true, onOutput: collect)
        } else {
            try stream(.screenshot, name: name, onOutput: collect)
        }
        guard status == 0 else {
            let reason = String(decoding: errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw GuestChannelError.screenshotFailed(vm.name, reason.isEmpty ? "the capture exited with status \(status)" : reason)
        }
        // The script's temp file starts out empty, so a `screencapture` that succeeds without writing sends nothing.
        guard !png.isEmpty else { throw GuestChannelError.screenshotFailed(vm.name, "the capture came back empty") }
        guard png.starts(with: GuestScreenshot.pngSignature) else {
            throw GuestChannelError.screenshotFailed(vm.name, "the guest's output isn't a PNG (does a shell startup file print something?)")
        }
        return GuestScreenshot(name: vm.name, png: png)
    }

    /// Where `subject` is on the guest's screen, asked of `hobo ui` there, for `cropped(to:)`.
    public func screenshotCrop(_ name: String, around subject: ScreenshotSubject) throws -> ScreenshotCrop {
        var answer = Data()
        var errors = Data()
        // hobo ui prints a failure as JSON too, so its exit status says nothing more.
        _ = try ui(name, arguments: subject.uiArguments) { stream, data in
            switch stream {
            case .stdout: answer += data
            case .stderr: errors += data
            }
        }
        return try subject.crop(fromUIOutput: answer, errors: errors)
    }

    /// Copies and returns its exit status; the copy's messages arrive as output.
    public func copy(_ name: String, _ copy: GuestCopy, onOutput: (GuestStream, Data) throws -> Void) throws -> Int32 {
        try store.find(name).require(.copy)
        return try stream(.copy(copy), name: name, onOutput: onOutput)
    }

    /// Removes guest paths and returns the exit status; what couldn't be removed arrives as output.
    public func remove(_ name: String, _ remove: GuestRemove, onOutput: (GuestStream, Data) throws -> Void) throws -> Int32 {
        try store.find(name).require(.remove)
        return try stream(.remove(remove), name: name, onOutput: onOutput)
    }

    /// Runs the `[[provision]]` steps of the recipe at `recipeFile` in the guest; progress and the
    /// steps' output arrive as output.
    public func provision(
        _ name: String, recipeFile: URL, allowHostPaths: Bool, onOutput: (GuestStream, Data) throws -> Void
    ) throws -> Int32 {
        try store.find(name).require(.provision)
        return try stream(.provision(recipeFile: recipeFile.path, allowHostPaths: allowHostPaths), name: name, onOutput: onOutput)
    }

    /// What `name` runs, for a `hobo app` command to check its app and the app's ID by; throws
    /// for a guest that has no `hobo app`.
    public func appOS(_ name: String) throws -> VMConfig.OS {
        let vm = try store.find(name)
        try vm.require(.apps)
        // One with no readable config can't be running, which the command then says.
        return vm.config?.os ?? .iOS
    }

    /// `hobo app install`, `terminate`, `uninstall`, and `launch --wait`: does `app` in the running
    /// simulator or emulator `name` and returns its exit status, 0 unless it failed. `simctl`'s or
    /// `adb`'s messages, and with `launch --wait` what the app prints or logs, arrive as output.
    public func app(_ name: String, _ app: GuestApp, onOutput: (GuestStream, Data) throws -> Void) throws -> Int32 {
        let vm = try store.find(name)
        try vm.require(.apps)
        if case .launch(_, _, let environment, _) = app, !environment.isEmpty { try vm.require(.appEnvironment) }
        return try stream(.app(app), name: name, onOutput: onOutput)
    }

    /// `hobo app launch` without `--wait`: launches the app and returns its process and where its
    /// output goes. What the tool says of a launch that failed arrives as output, and this throws.
    public func launch(
        _ name: String, bundleID: String, arguments: [String] = [], environment: [String: String] = [:],
        onOutput: (GuestStream, Data) throws -> Void
    ) throws -> AppLaunch {
        var answer = Data()
        let status = try app(name, .launch(bundleID: bundleID, arguments: arguments, environment: environment, wait: false)) { stream, data in
            if stream == .stdout { answer += data } else { try onOutput(stream, data) }
        }
        guard status == 0 else { throw GuestChannelError.appFailed(name, "launching \(bundleID)", status) }
        return try JSONDecoder().decode(AppLaunch.self, from: answer)
    }

    private func stream(
        _ request: ControlRequest, name: String, deadline: SuspendingClock.Instant? = nil,
        onOutput: (GuestStream, Data) throws -> Void
    ) throws -> Int32 {
        let (vm, job) = try runningJob(name)
        let response = try ControlClient.stream(request, to: job.socket, deadline: deadline, onOutput: onOutput)
        switch response {
        case .exited(let status): return status
        case .error(let message): throw LifecycleError.refused(vm.name, message)
        default: throw ControlError.badMessage("expected an exit status, got \(response)")
        }
    }

    private func runningJob(_ name: String) throws -> (VMStore.VM, VMJob) {
        let vm = try store.find(name)
        // Its VM runs inside `hobo create` until the build is done, with no socket to reach it by.
        if case .building = vm.status { throw VMStoreError.busy(vm.name, reason: "being built") }
        guard vm.job?.pid != nil else { throw GuestChannelError.notRunning(vm.name) }
        return (vm, store.job(for: vm.name))
    }
}

/// `hobo ip --json`.
public struct GuestAddress: Codable, Equatable, Sendable {
    public var name: String
    public var ipAddress: String

    public init(name: String, ipAddress: String) {
        self.name = name
        self.ipAddress = ipAddress
    }
}

/// `hobo exec --json`, `hobo cp --json` and `hobo rm --json`: the guest command's (or the copy's
/// or removal's) exit status. Its output went to stderr, keeping stdout for this.
public struct GuestCommandResult: Codable, Equatable, Sendable {
    public var exitStatus: Int32
    /// `exec --timeout` ended the command, and `exitStatus` is `timedOutStatus`; absent otherwise.
    public var timedOut: Bool?

    public init(exitStatus: Int32, timedOut: Bool? = nil) {
        self.exitStatus = exitStatus
        self.timedOut = timedOut
    }

    /// `exec --timeout`'s exit status for a command it ended, coreutils `timeout`'s.
    public static let timedOutStatus: Int32 = 124
}

public enum GuestChannelError: Error, Equatable, CustomStringConvertible {
    case notRunning(String)
    case noIPAddress(String, String?)
    case screenshotFailed(String, String)
    case uiNeedsNewerGuest(String, String)
    /// `exec --timeout` ended the command.
    case timedOut(String, WholeDuration)
    /// A `hobo app` step failed in the simulator or emulator; its tool's own message went to stderr.
    case appFailed(String, String, Int32)

    public var description: String {
        switch self {
        case .notRunning(let name): "\(name) is not running (hobo start \(name))"
        case .noIPAddress(let name, let detail): "\(name) has no IP yet\(detail.map { " (\($0))" } ?? "")"
        case .screenshotFailed(let name, let reason): "can't screenshot \(name): \(reason)"
        case .uiNeedsNewerGuest(let name, let os):
            "hobo ui needs a guest on macOS \(Conventions.uiToolMinimumMajor) or later, and \(name) runs \(os); exec --gui and screenshot work there"
        case .timedOut(let name, let timeout): "the command in \(name) was still running after \(timeout), so hobo ended it"
        case .appFailed(let name, let what, let status): "\(what) in \(name) failed (status \(status))"
        }
    }
}
