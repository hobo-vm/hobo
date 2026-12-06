import Foundation

/// An iOS simulator's device, in `config.json` (decision 28): the one device of its device set,
/// `<store>/.simulators/<set>` (`VMStore.simulatorSet`), which stays where it was made for as long
/// as the simulator lives. A device keeps the absolute path it was booted at in its daemons' own
/// files and writes there on every boot, so a device set never moves, and no device is made from
/// another's files: a clone is a new device of the same type and runtime.
public struct SimulatorDevice: Codable, Equatable, Sendable {
    public var udid: String
    /// The name of its device set's directory under `<store>/.simulators`: random hex, chosen before
    /// the device is made, since `simctl` needs the set's path first.
    public var set: String
    /// The device type's name, e.g. `iPhone 17`.
    public var device: String
    /// e.g. `com.apple.CoreSimulator.SimDeviceType.iPhone-17`.
    public var deviceType: String
    /// e.g. `com.apple.CoreSimulator.SimRuntime.iOS-27-2`.
    public var runtime: String

    public init(udid: String, set: String, device: String, deviceType: String, runtime: String) {
        self.udid = udid
        self.set = set
        self.device = device
        self.deviceType = deviceType
        self.runtime = runtime
    }
}

/// `hobo app`: what to do with an app in a running simulator, which its process does with `simctl`.
public enum SimulatorApp: Codable, Equatable, Sendable {
    /// Installs the `.app` bundle at this absolute host path, replacing a copy already installed.
    case install(path: String)
    /// Launches an installed app, ending a copy that is already running. With `wait`, the request
    /// streams what the app prints until it exits; without, it answers with an `AppLaunch`.
    case launch(bundleID: String, arguments: [String] = [], environment: [String: String] = [:], wait: Bool = false)
    case terminate(bundleID: String)
    case uninstall(bundleID: String)

    /// `hobo app install <path>`: the app bundle at `path`, which must be one.
    public static func install(_ path: String, currentDirectory: URL) throws -> SimulatorApp {
        let app = resolveHostPath(path, relativeTo: currentDirectory)
        guard app.pathExtension == "app", FileManager.default.fileExists(atPath: app.appending(path: "Info.plist").path) else {
            throw SimulatorAppError.notAnApp(path)
        }
        return .install(path: app.path)
    }

    /// A bundle ID's own alphabet (letters, digits, `-` and `.`): it names the files a launch's
    /// output goes to, so nothing else gets through.
    public static func validate(bundleID: String) throws {
        guard bundleID.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9.-]*/) != nil else { throw SimulatorAppError.invalidBundleID(bundleID) }
    }

    /// `KEY=value`, as `hobo app launch --env` takes it.
    public static func environment(parsing arguments: [String]) throws -> [String: String] {
        var environment: [String: String] = [:]
        for argument in arguments {
            guard let equals = argument.firstIndex(of: "="), equals != argument.startIndex else {
                throw SimulatorAppError.invalidEnvironment(argument)
            }
            environment[String(argument[..<equals])] = String(argument[argument.index(after: equals)...])
        }
        return environment
    }

    /// Where a launched app's output goes: `simctl launch --stdout` takes a path in the device's
    /// own filesystem, which on the host is under the device's `data` directory.
    public struct Output: Equatable, Sendable {
        /// The paths `simctl` is given.
        public var stdoutInDevice: String
        public var stderrInDevice: String
        /// The same files on the host.
        public var stdout: URL
        public var stderr: URL

        public init(bundleID: String, device: SimulatorDevice, deviceSet: URL) {
            let directory = "/tmp/hobo-app"
            stdoutInDevice = "\(directory)/\(bundleID).stdout"
            stderrInDevice = "\(directory)/\(bundleID).stderr"
            let data = deviceSet.appending(path: "\(device.udid)/data")
            stdout = data.appending(path: stdoutInDevice)
            stderr = data.appending(path: stderrInDevice)
        }
    }
}

/// What `hobo app launch` reports: the app's process, and the host files its output goes to for
/// as long as the simulator's bundle is there.
public struct AppLaunch: Codable, Equatable, Sendable {
    public var bundleID: String
    /// A process of this Mac: a simulator's processes are the host's own.
    public var pid: Int32
    public var stdout: String
    public var stderr: String

    public init(bundleID: String, pid: Int32, stdout: String, stderr: String) {
        self.bundleID = bundleID
        self.pid = pid
        self.stdout = stdout
        self.stderr = stderr
    }
}

public enum SimulatorAppError: Error, Equatable, CustomStringConvertible {
    case invalidBundleID(String)
    case invalidEnvironment(String)
    case notAnApp(String)

    public var description: String {
        switch self {
        case .invalidBundleID(let id): "\"\(id)\" isn't a bundle ID (e.g. com.example.MyApp)"
        case .invalidEnvironment(let argument): "--env takes KEY=value, not \"\(argument)\""
        case .notAnApp(let path): "\(path) isn't an app bundle: give the .app folder a simulator build makes"
        }
    }
}

/// Something hobo does with a VM that a simulator has no counterpart for (decision 28). Every such
/// command refuses a simulator with the same error, `GuestKindError.notForSimulator`, so that each
/// verb either works on a simulator or says plainly that it doesn't apply.
public enum VMOnlyFeature: Equatable, Sendable {
    case ssh, suspend, discard, coldStart, shares, snapshots, hardware, copy, remove, ip, provision, guiExec

    /// The command or option, as the error names it.
    var name: String {
        switch self {
        case .ssh: "hobo ssh"
        case .suspend: "hobo suspend"
        case .discard: "hobo discard"
        case .coldStart: "start --cold"
        case .shares: "A shared folder (--share, --unshare)"
        case .snapshots: "hobo snapshot"
        case .hardware: "Changing hardware (hobo set --cpus, --memory, --disk)"
        case .copy: "hobo cp"
        case .remove: "hobo rm"
        case .ip: "hobo ip"
        case .provision: "hobo provision"
        case .guiExec: "exec --gui"
        }
    }

    /// The way to what the command was wanted for, where there is one.
    var hint: String? {
        switch self {
        case .ssh: "a simulator has no shell; hobo exec runs one of its tools, such as defaults or log"
        case .ip: "it shares this Mac's network, so it reaches a server on 127.0.0.1 as it is"
        case .guiExec: "a plain hobo exec runs a tool in the simulator, and hobo app launch an app"
        case .suspend, .discard, .coldStart: "a simulator's memory can't be saved; hobo stop shuts it down"
        case .shares, .snapshots, .hardware, .copy, .remove, .provision: nil
        }
    }
}

public enum GuestKindError: Error, Equatable, CustomStringConvertible {
    case notForSimulator(VMOnlyFeature, name: String)
    case simulatorsOnly(String, name: String, os: String)

    public var description: String {
        switch self {
        case .notForSimulator(let feature, let name):
            "\(feature.name) isn't available for an iOS simulator, which \(name) is" + (feature.hint.map { " (\($0))" } ?? "")
        case .simulatorsOnly(let command, let name, let os):
            "\(command) is for iOS simulators, and \(name) is a \(os) VM (hobo cp and hobo exec install and run apps there)"
        }
    }
}

extension VMConfig {
    /// Throws if this is a simulator's config: `feature` is only a VM's.
    public func requireVM(for feature: VMOnlyFeature, name: String) throws {
        if os == .iOS { throw GuestKindError.notForSimulator(feature, name: name) }
    }

    /// The simulator's device, or throws if this is a VM's config: `command` is only a simulator's.
    public func requireSimulator(for command: String, name: String) throws -> SimulatorDevice {
        guard let simulator else { throw GuestKindError.simulatorsOnly(command, name: name, os: os.rawValue) }
        return simulator
    }
}

extension VMStore.VM {
    /// The VM's `config.json`, unless it is being built, or its build failed, or the file is bad.
    public var config: VMConfig? {
        switch status {
        case .stopped(let config), .running(let config, _), .suspended(let config, _), .crashed(let config, _): config
        case .building, .failed, .broken: nil
        }
    }

    /// Throws if this is a simulator: `feature` is only a VM's. A bundle with no readable config
    /// passes, for the command's own check to say what is wrong with it.
    public func requireVM(for feature: VMOnlyFeature) throws {
        try config?.requireVM(for: feature, name: name)
    }

    /// A simulator's device set, beside the bundles in its store; nil for a VM, and for a bundle
    /// with no readable config.
    public var simulatorDevices: URL? {
        config?.simulator.map { VMStore.simulatorSet($0.set, in: bundle.deletingLastPathComponent()) }
    }
}
