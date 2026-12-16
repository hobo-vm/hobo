import Foundation

/// `hobo app`: what to do with an app in a running iOS simulator or Android emulator, which its
/// process does with `simctl` or `adb`. An app's ID is its bundle ID or its package name.
public enum GuestApp: Codable, Equatable, Sendable {
    /// Installs the `.app` bundle or the APK at this absolute host path, replacing a copy already
    /// installed.
    case install(path: String)
    /// Launches an installed app, ending a copy that is already running. With `wait`, the request
    /// streams what the app prints until it exits; without, it answers with an `AppLaunch`.
    case launch(bundleID: String, arguments: [String] = [], environment: [String: String] = [:], wait: Bool = false)
    case terminate(bundleID: String)
    case uninstall(bundleID: String)

    /// `hobo app install <path>`: what is at `path`, which must be an app for an `os` guest: an app
    /// bundle for iOS, an APK for Android.
    public static func install(_ path: String, for os: VMConfig.OS, currentDirectory: URL) throws -> GuestApp {
        let app = resolveHostPath(path, relativeTo: currentDirectory)
        var isDirectory: ObjCBool = false
        if os == .android {
            guard app.pathExtension == "apk", FileManager.default.fileExists(atPath: app.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
                throw GuestAppError.notAnAPK(path)
            }
        } else {
            guard app.pathExtension == "app", FileManager.default.fileExists(atPath: app.appending(path: "Info.plist").path) else {
                throw GuestAppError.notAnApp(path)
            }
        }
        return .install(path: app.path)
    }

    /// An app ID's own alphabet: letters, digits, `-` and `.` in an iOS bundle ID, which names the
    /// files a launch's output goes to, and names joined by `.`, which may hold `_`, in an Android
    /// package name, which goes into the guest's shell commands. Nothing else gets through.
    public static func validate(bundleID: String, for os: VMConfig.OS) throws {
        if os == .android {
            guard bundleID.wholeMatch(of: /[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+/) != nil else { throw GuestAppError.invalidPackage(bundleID) }
        } else {
            guard bundleID.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9.-]*/) != nil else { throw GuestAppError.invalidBundleID(bundleID) }
        }
    }

    /// `KEY=value`, as `hobo app launch --env` takes it.
    public static func environment(parsing arguments: [String]) throws -> [String: String] {
        var environment: [String: String] = [:]
        for argument in arguments {
            guard let equals = argument.firstIndex(of: "="), equals != argument.startIndex else {
                throw GuestAppError.invalidEnvironment(argument)
            }
            environment[String(argument[..<equals])] = String(argument[argument.index(after: equals)...])
        }
        return environment
    }

    /// Where an app launched in a simulator has its output go: `simctl launch --stdout` takes a path in the device's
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

/// What `hobo app launch` reports: the app's process and, for an iOS simulator's, the host files
/// its output goes to for as long as the simulator's bundle is there. An Android app's goes to
/// Android's own log.
public struct AppLaunch: Codable, Equatable, Sendable {
    public var bundleID: String
    /// A process of this Mac for a simulator's app, whose processes are the host's own, and of the
    /// emulator's for an Android app.
    public var pid: Int32
    public var stdout: String?
    public var stderr: String?

    public init(bundleID: String, pid: Int32, stdout: String? = nil, stderr: String? = nil) {
        self.bundleID = bundleID
        self.pid = pid
        self.stdout = stdout
        self.stderr = stderr
    }
}

public enum GuestAppError: Error, Equatable, CustomStringConvertible {
    case invalidBundleID(String)
    case invalidPackage(String)
    case invalidEnvironment(String)
    case notAnApp(String)
    case notAnAPK(String)

    public var description: String {
        switch self {
        case .invalidBundleID(let id): "\"\(id)\" isn't a bundle ID (e.g. com.example.MyApp)"
        case .invalidPackage(let id): "\"\(id)\" isn't an Android package name (e.g. com.example.myapp)"
        case .invalidEnvironment(let argument): "--env takes KEY=value, not \"\(argument)\""
        case .notAnApp(let path): "\(path) isn't an app bundle: give the .app folder a simulator build makes"
        case .notAnAPK(let path): "\(path) isn't an APK: give the .apk file an Android build makes"
        }
    }
}
