import ArgumentParser
import CLIOutput
import Foundation
import HoboControl
import HoboCore

/// `hobo app`: apps in a running iOS simulator (decision 28) or Android emulator (decision 29). A
/// VM's apps are files and commands like any others there (`hobo cp`, `hobo exec`); in these two an
/// app gets in and starts through `simctl` or `adb`.
struct AppCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "app",
        abstract: "Install, launch, end or remove an app in a running iOS simulator or Android emulator.",
        discussion: """
            For a simulator, the app is a .app bundle built for it (an Xcode build for an iOS Simulator destination), and \
            the simulator shares this Mac's network, so an app reaches a server on 127.0.0.1 as it is. For an emulator, \
            it is an APK, and an app reaches a server on this Mac's 127.0.0.1 at 10.0.2.2. \
            In a VM, hobo cp and hobo exec do this instead.

            An iOS simulator comes from a recipe whose [source] is simulator (hobo init --os ios), and is kept, listed and \
            run headless like a VM: create, start (and --ephemeral, --gui), stop, view, clone, rename, delete, screenshot \
            (with --crop) and set --keep work on it, and exec runs one of the iOS runtime's own tools, with no shell. \
            It takes none of the macOS guest slots. Every other command refuses a simulator and says so.

            An Android emulator comes from a recipe whose [source] is android (hobo init --os android), and is kept the \
            same way, without a window. exec runs a command in Android's shell, cp, rm and set --cpus and --memory work \
            too, and a clone keeps the apps and settings of the emulator it is made from.
            """,
        subcommands: [AppInstall.self, AppLaunchCommand.self, AppTerminate.self, AppUninstall.self]
    )
}

/// What `install`, `terminate` and `uninstall` report.
private struct AppResult: Encodable {
    var name: String
    var app: String
}

/// Runs an app step whose only output is its tool's complaint when it fails.
private func perform(_ app: GuestApp, in name: String, failing what: String) throws {
    let status = try GuestChannel().app(name, app, onOutput: writeOutput)
    if status != 0 { throw GuestChannelError.appFailed(name, what, status) }
}

struct AppInstall: OutputCommand {
    static let configuration = CommandConfiguration(
        commandName: "install",
        abstract: "Install an app bundle or APK, replacing a copy already installed.",
        discussion: "A simulator's clone is a new device without its apps (an Android emulator's keeps them), so install the app under test in each one: hobo start <name> --ephemeral, then this."
    )

    @Argument(help: "Name of the simulator or emulator.")
    var name: String

    @Argument(help: ArgumentHelp("The .app bundle, built for the simulator, or the .apk file.", valueName: "app"))
    var path: String

    @Flag(help: "Print its name and the app's path as JSON.")
    var json = false

    static let jsonStyle = Output.JSONStyle.document

    func execute(_ output: Output) async throws -> Reply {
        let app = try GuestApp.install(path, for: GuestChannel().appOS(name), currentDirectory: .currentDirectory())
        try perform(app, in: name, failing: "installing \(path)")
        return Reply(AppResult(name: name, app: path), text: "Installed \(path) in \(name)")
    }
}

struct AppLaunchCommand: OutputCommand {
    static let configuration = CommandConfiguration(
        commandName: "launch",
        abstract: "Launch an installed app, ending a copy that is already running.",
        discussion: """
            Returns once the app is running, and prints its process ID and, on a simulator, the two files its stdout and \
            stderr go to, which are in the simulator's bundle and so last as long as it does. An Android app opens at its \
            launcher screen and writes to Android's log (hobo exec <name> -- logcat -d). \
            With --wait, it passes the app's output, or what it logs, on as it comes and returns when the app exits; \
            interrupting it ends the app. It exits 0 either way: neither reports an app's exit status. \
            Arguments for the app follow --; on Android they are am start's, such as -- --es greeting hello.
            """
    )

    @Argument(help: "Name of the simulator or emulator.")
    var name: String

    @Argument(help: ArgumentHelp("The app's bundle ID or package name, e.g. com.example.MyApp.", valueName: "bundle-id"))
    var bundleID: String

    @Option(name: .customLong("env"), help: ArgumentHelp("Set an environment variable for the app, on a simulator. Repeatable.", valueName: "KEY=value"))
    var environment: [String] = []

    @Flag(help: "Pass the app's output on, and return when it exits.")
    var wait = false

    @Flag(help: #"Print {"bundleID":…,"pid":…,"stdout":…,"stderr":…}, the last two the files its output goes to, on a simulator only. With --wait, {"exitStatus":0}, and the app's output goes to stderr."#)
    var json = false

    @Argument(parsing: .postTerminator, help: ArgumentHelp("Arguments for the app, after --.", valueName: "argument"))
    var arguments: [String] = []

    static let jsonStyle = Output.JSONStyle.document

    func validate() throws {
        do {
            _ = try GuestApp.environment(parsing: environment)
        } catch {
            throw ValidationError("\(error)")
        }
    }

    func execute(_ output: Output) async throws -> Reply {
        let environment = try GuestApp.environment(parsing: environment)
        let channel = GuestChannel()
        try GuestApp.validate(bundleID: bundleID, for: channel.appOS(name))
        if wait {
            let app = GuestApp.launch(bundleID: bundleID, arguments: arguments, environment: environment, wait: true)
            let status = try channel.app(name, app, onOutput: writeOutput)
            return Reply(GuestCommandResult(exitStatus: status), text: nil, exitStatus: status)
        }
        let launch = try channel.launch(name, bundleID: bundleID, arguments: arguments, environment: environment, onOutput: writeOutput)
        let files = [("stdout", launch.stdout), ("stderr", launch.stderr)].compactMap { label, file in file.map { "\n\(label): \($0)" } }.joined()
        return Reply(launch, text: "Launched \(bundleID) in \(name) (pid \(launch.pid))" + files)
    }
}

struct AppTerminate: OutputCommand {
    static let configuration = CommandConfiguration(commandName: "terminate", abstract: "End a running app. One that isn't running is fine.")

    @Argument(help: "Name of the simulator or emulator.")
    var name: String

    @Argument(help: ArgumentHelp("The app's bundle ID or package name.", valueName: "bundle-id"))
    var bundleID: String

    @Flag(help: "Print its name and the app's ID as JSON.")
    var json = false

    static let jsonStyle = Output.JSONStyle.document

    func execute(_ output: Output) async throws -> Reply {
        try perform(.terminate(bundleID: bundleID), in: name, failing: "terminating \(bundleID)")
        return Reply(AppResult(name: name, app: bundleID), text: "\(bundleID) is not running in \(name)")
    }
}

struct AppUninstall: OutputCommand {
    static let configuration = CommandConfiguration(commandName: "uninstall", abstract: "Remove an installed app and its data.")

    @Argument(help: "Name of the simulator or emulator.")
    var name: String

    @Argument(help: ArgumentHelp("The app's bundle ID or package name.", valueName: "bundle-id"))
    var bundleID: String

    @Flag(help: "Print its name and the app's ID as JSON.")
    var json = false

    static let jsonStyle = Output.JSONStyle.document

    func execute(_ output: Output) async throws -> Reply {
        try perform(.uninstall(bundleID: bundleID), in: name, failing: "uninstalling \(bundleID)")
        return Reply(AppResult(name: name, app: bundleID), text: "Uninstalled \(bundleID) from \(name)")
    }
}
