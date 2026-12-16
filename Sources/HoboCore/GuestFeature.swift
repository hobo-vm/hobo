import Foundation

/// Something hobo does with a guest that not every kind of guest has a counterpart for (decisions
/// 28 and 33). Every such command asks `VMConfig.require` first, so a guest without the feature is
/// refused with one error, `GuestKindError`, and each verb either works on a guest or says plainly
/// that it doesn't apply.
public enum GuestFeature: Equatable, Sendable {
    case ssh, suspend, discard, coldStart, shares, snapshots, hardware, diskSize, copy, remove, ip, provision, guiExec, window, apps, appEnvironment

    public func isAvailable(on os: VMConfig.OS) -> Bool {
        switch os {
        case .macOS, .linux, .windows:
            switch self {
            case .apps, .appEnvironment: false
            default: true
            }
        case .iOS:
            switch self {
            case .window, .apps, .appEnvironment: true
            default: false
            }
        case .android:
            switch self {
            case .hardware, .copy, .remove, .apps: true
            default: false
            }
        }
    }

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
        case .diskSize: "Changing the disk's size (hobo set --disk)"
        case .copy: "hobo cp"
        case .remove: "hobo rm"
        case .ip: "hobo ip"
        case .provision: "hobo provision"
        case .guiExec: "exec --gui"
        case .window: "A window (hobo view, start --gui)"
        case .apps: "hobo app"
        case .appEnvironment: "app launch --env"
        }
    }

    /// The way to what the command was wanted for on an `os` guest, where there is one.
    func hint(on os: VMConfig.OS) -> String? {
        switch os {
        case .iOS:
            switch self {
            case .ssh: "a simulator has no shell; hobo exec runs one of its tools, such as defaults or log"
            case .ip: "it shares this Mac's network, so it reaches a server on 127.0.0.1 as it is"
            case .guiExec: "a plain hobo exec runs a tool in the simulator, and hobo app launch an app"
            case .suspend, .discard, .coldStart: "a simulator's memory can't be saved; hobo stop shuts it down"
            default: nil
            }
        case .android:
            switch self {
            case .ssh: "hobo exec runs a command in Android's shell"
            case .ip: "it is behind the emulator's own network: hobo list gives the address adb connect takes, and a server on this Mac is at 10.0.2.2 from inside"
            case .guiExec: "a plain hobo exec runs a command in Android's shell, and hobo app launch an app"
            case .suspend, .discard, .coldStart: "hobo stop shuts it down"
            case .diskSize: "create another from a recipe with the disk it needs"
            case .snapshots: "hobo clone copies a stopped emulator, apps and settings included"
            case .provision: "hobo app install and hobo exec prepare it, and its clones keep what they did"
            case .window: "hobo screenshot shows its screen, and hobo ui drives it"
            case .appEnvironment: "an Android app has no environment; pass extras after --, as am start takes them: -- --es KEY value"
            default: nil
            }
        case .macOS, .linux, .windows: nil
        }
    }
}

/// `feature` isn't available on the guest `name`, which runs `os`.
public enum GuestKindError: Error, Equatable, CustomStringConvertible {
    case unavailable(GuestFeature, name: String, os: VMConfig.OS)

    public var description: String {
        switch self {
        case .unavailable(let feature, let name, .iOS):
            "\(feature.name) isn't available for an iOS simulator, which \(name) is" + (feature.hint(on: .iOS).map { " (\($0))" } ?? "")
        case .unavailable(let feature, let name, .android):
            "\(feature.name) isn't available for an Android emulator, which \(name) is" + (feature.hint(on: .android).map { " (\($0))" } ?? "")
        case .unavailable(let feature, let name, let os):
            "\(feature.name) is for iOS simulators and Android emulators, and \(name) is a \(os.rawValue) VM (hobo cp and hobo exec install and run apps there)"
        }
    }
}

extension VMConfig {
    /// Throws if this guest, called `name`, has no `feature`.
    public func require(_ feature: GuestFeature, name: String) throws {
        if !feature.isAvailable(on: os) { throw GuestKindError.unavailable(feature, name: name, os: os) }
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

    /// Throws if this guest has no `feature`. A bundle with no readable config passes, for the
    /// command's own check to say what is wrong with it.
    public func require(_ feature: GuestFeature) throws {
        try config?.require(feature, name: name)
    }
}
