import Foundation
import HoboControl
import HoboCore
import Synchronization

/// An Android emulator (decision 29): the SDK's `emulator`, headless, running the AVD in the bundle
/// (`AndroidAVD`), with an adb server of its own, which everything hobo does in the guest goes
/// through. Both are child processes, found again by the AVD's ID if this process is killed
/// (`AndroidProcess`).
final class AndroidEmulator: HostedDevice {
    /// How long Android may take to boot. The first boot of an AVD takes some 25 seconds.
    static let bootTimeout: TimeInterval = 5 * 60
    static let bootPoll: TimeInterval = 0.25
    /// How long after that its shared storage may take.
    static let storageTimeout: TimeInterval = 20
    /// How long the adb server may take to open its port.
    static let serverTimeout: TimeInterval = 10

    let kind = "emulator"
    let name: String
    let config: VMConfig
    let android: AndroidDevice
    let avd: AndroidAVD
    private let findSDK: @Sendable () throws -> AndroidSDK

    /// What is running: from the moment there is anything to end, until it has been.
    private struct Run {
        var claim: AndroidPortClaim
        var adb: Adb
        var server: HostChild
        var emulator: HostChild?
        var booted = false
    }
    private let current = Mutex<Run?>(nil)
    /// Android lets one `hobo ui` helper at a time drive it.
    private let uiCommands = NSLock()
    /// Whether this run has put the helper in the guest.
    private let hasHelper = Mutex(false)

    init(bundle: URL, config: VMConfig, name: String, sdk: @escaping @Sendable () throws -> AndroidSDK = { try .find() }) throws {
        guard let android = config.android, let avd = AndroidAVD(in: bundle) else { throw RunnerError.noDevice(name) }
        self.name = name
        self.config = config
        self.android = android
        self.avd = avd
        findSDK = sdk
    }

    var adbAddress: String? { current.withLock { $0?.claim.ports.address } }

    func boot() async throws {
        // Blocking, so off the caller's actor; a detached task has to be cancelled by hand.
        let work = Task.detached { [self] in try bootAndWait() }
        try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    private func bootAndWait() throws {
        let sdk = try findSDK()
        try sdk.requirePackages(for: android)
        // A run whose process was killed left it going, on the files this one is about to use.
        avd.end(gently: true)
        try avd.write(config, android: android)
        _ = FileManager.default.createFile(atPath: avd.log.path, contents: nil)
        let log = try FileHandle(forWritingTo: avd.log)
        defer { try? log.close() }

        let claim = try AndroidPortClaim()
        let ports = claim.ports
        let environment = avd.environment(sdk: sdk, ports: ports)
        let adb = Adb(executable: sdk.adb, ports: ports)
        let server = try HostChild(
            sdk.adb, Adb.serverArguments(ports: ports, id: avd.id), environment: environment.merging(Adb.serverEnvironment) { _, server in server }, log: log
        )
        current.withLock { $0 = Run(claim: claim, adb: adb, server: server) }
        // The emulator tells the server of itself once, as it starts, so the server comes first.
        let serverDeadline = Date.now.addingTimeInterval(Self.serverTimeout)
        while !adb.serverAnswers() {
            try Task.checkCancellation()
            if let status = server.exitStatus { throw AndroidError.failed("starting adb's server", status, logTail()) }
            guard Date.now < serverDeadline else { throw AndroidError.failed("starting adb's server", 0, "it opened no port in \(Int(Self.serverTimeout)) seconds") }
            Thread.sleep(forTimeInterval: 0.05)
        }

        // The emulator runs adb too, which by this starts no server of its own (`Adb.arguments`).
        let emulator = try HostChild(
            sdk.emulator, avd.emulatorArguments(ports: ports),
            environment: environment.merging(["ADB_SERVER_SOCKET": "tcp:\(Adb.serverHost):\(ports.server)"]) { _, emulator in emulator }, log: log
        )
        current.withLock { $0?.emulator = emulator }
        let deadline = Date.now.addingTimeInterval(Self.bootTimeout)
        while !adb.hasBooted() {
            try Task.checkCancellation()
            if let status = emulator.exitStatus { throw AndroidError.exited(status, logTail()) }
            guard Date.now < deadline else { throw AndroidError.bootTimedOut(seconds: Int(Self.bootTimeout)) }
            Thread.sleep(forTimeInterval: Self.bootPoll)
        }
        current.withLock { $0?.booted = true }
        // Worth a wait, but not failing the boot for: only a file copied there would miss it.
        let storageDeadline = Date.now.addingTimeInterval(Self.storageTimeout)
        while !adb.storageIsReady(), Date.now < storageDeadline {
            try Task.checkCancellation()
            Thread.sleep(forTimeInterval: Self.bootPoll)
        }
    }

    /// The end of what the emulator and the server printed.
    private func logTail() -> String {
        let text = (try? String(contentsOf: avd.log, encoding: .utf8)) ?? ""
        return text.split(whereSeparator: \.isNewline).suffix(10).joined(separator: "\n")
    }

    func health() async throws -> DeviceHealth {
        guard let (server, emulator) = current.withLock({ run in run.map { ($0.server, $0.emulator) } }) else { return .shutDown }
        // Android powering off ends the emulator cleanly.
        if let status = emulator?.exitStatus { return status == 0 ? .shutDown : .failed("the emulator exited with status \(status):\n\(logTail())") }
        if let status = server.exitStatus { return .failed("the emulator's adb server exited with status \(status)") }
        return .running
    }

    /// Android is asked to shut down, so that it writes out what it hasn't yet, unless it never
    /// finished booting or `force` says not to wait for it.
    func shutDown(force: Bool) async throws {
        let booted = current.withLock { $0?.booted ?? false }
        await Task.detached { [avd] in avd.end(gently: booted && !force) }.value
        // Its ports are another's to take from here on.
        current.withLock { $0 = nil }
    }

    /// adb for the running emulator.
    func adb() throws -> Adb {
        guard let adb = current.withLock({ $0?.adb }) else { throw RunnerError.notBooted(name) }
        return adb
    }

    /// Runs `script` in Android's shell, passing on what it prints.
    private func stream(
        _ script: String, input: (@Sendable (FileHandle) throws -> Void)? = nil, onOutput: @escaping Output
    ) async throws -> Int32 {
        let adb = try adb()
        return try await StreamedProcess.run(adb.executable.path, adb.shell(script, input: input != nil), input: input, onOutput: onOutput)
    }

    func exec(_ command: [String], onOutput: @escaping Output) async throws -> Int32 {
        try await stream(AndroidFiles.execScript(command), onOutput: onOutput)
    }

    func screenshot(onOutput: @escaping Output) async throws -> Int32 {
        try await stream("screencap -p", onOutput: onOutput)
    }

    func remove(_ remove: GuestRemove, onOutput: @escaping Output) async throws -> Int32 {
        try await stream(AndroidFiles.removeScript(remove.paths, force: remove.force), onOutput: onOutput)
    }

    func copy(_ copy: GuestCopy, onOutput: @escaping Output) async throws -> Int32 {
        switch copy.direction {
        case .toGuest: try await put(copy, onOutput: onOutput)
        case .fromGuest: try await get(copy, onOutput: onOutput)
        }
    }

    /// Sends the sources as one tar stream, for the guest's own `tar` to extract.
    private func put(_ copy: GuestCopy, onOutput: @escaping Output) async throws -> Int32 {
        let (archive, skipped) = HostArchive.of(copy.sources, onOutput: onOutput)
        guard let archive else { return 1 }
        let script = AndroidFiles.putScript(
            to: copy.destination, sources: archive.sources, single: copy.sources.count == 1, replace: copy.replace, id: UUID().uuidString
        )
        let status = try await stream(script, input: { input in try archive.tar.run { try input.write(contentsOf: $0) } }, onOutput: onOutput)
        // A script that gave up stops tar too, having said why itself.
        guard status == 0 else { return status }
        if let problem = archive.tar.problem {
            onOutput(.stderr, Data("tar: \(problem)\n".utf8))
            return 1
        }
        return skipped ? 1 : 0
    }

    /// Fetches each source as a tar stream of its own, since a link's target arrives under its own
    /// name and is to land under the link's.
    private func get(_ copy: GuestCopy, onOutput: @escaping Output) async throws -> Int32 {
        try await HostLanding.receive(copy, onOutput: onOutput) { staging in
            var failed = false
            for source in copy.sources {
                let arrival = staging.appending(path: ".arrival-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: arrival, withIntermediateDirectories: false)
                defer { try? FileManager.default.removeItem(at: arrival) }
                let tar = HostTar(arguments: ["-x", "-f", "-", "-C", arrival.path])
                let input = try tar.startWriting()
                do {
                    let status = try await stream(AndroidFiles.getScript(source)) { stream, data in
                        // tar is done at the end of the archive, before the padding after it.
                        if stream == .stdout { try? input.write(contentsOf: data) } else { onOutput(stream, data) }
                    }
                    if status != 0 { failed = true }
                } catch {
                    try? input.close()
                    tar.finish()
                    throw error
                }
                try? input.close()
                tar.finish()
                // Before what arrived is looked at: a tar that gave up at once leaves nothing, and
                // the copy mustn't then pass for one that worked.
                if let problem = tar.problem {
                    onOutput(.stderr, Data("\(source): tar: \(problem)\n".utf8))
                    return nil
                }
                guard let arrived = try FileManager.default.contentsOfDirectory(atPath: arrival.path).first else { continue }
                let landed = staging.appending(path: AndroidFiles.sourceName(source))
                // Two sources of one name: the later wins, as it does in one archive.
                try? FileManager.default.removeItem(at: landed)
                try FileManager.default.moveItem(at: arrival.appending(path: arrived), to: landed)
            }
            return failed ? 1 : 0
        }
    }

    func app(_ app: GuestApp, onOutput: @escaping Output) async throws -> Int32 {
        try await AndroidApps(adb: try adb()).run(app, onOutput: onOutput)
    }

    func ui(_ arguments: [String], refs: URL, onOutput: @escaping Output) async throws -> Int32 {
        let adb = try adb()
        return await AndroidUI.run(arguments, adb: adb, refs: refs, commands: uiCommands, prepare: { [self] in
            try hasHelper.withLock { has in
                if !has { try AndroidUI.install(adb) }
                has = true
            }
        }, onOutput: onOutput)
    }

    @MainActor func makeWindow(log: @escaping @Sendable (String) -> Void) throws -> SimulatorWindow {
        throw GuestKindError.unavailable(.window, name: name, os: .android)
    }
}

/// A long-running child process, whose output goes to a log. Spawned with responsibility disclaimed
/// (`DisclaimedProcess`), so that what an app in the emulator does on the local network is the
/// emulator's to be allowed, under Google's signature, and not hobo's. In a process group of its own,
/// so that it outlives a hobo process that is killed, and Android can still be shut down gently.
final class HostChild: Sendable {
    private final class Exit: Sendable { let status = Mutex<Int32?>(nil) }
    private let exit = Exit()

    init(_ executable: URL, _ arguments: [String], environment: [String: String], log: FileHandle) throws {
        let output = DisclaimedProcess.Stream.fileDescriptor(log.fileDescriptor)
        let process = try DisclaimedProcess.spawn(
            executable.path, arguments, environment: ProcessInfo.processInfo.environment.merging(environment) { _, added in added },
            stdout: output, stderr: output, ownProcessGroup: true
        )
        Task { [exit] in
            let status = await process.waitForExit()
            exit.status.withLock { $0 = status }
        }
    }

    /// Its exit status once it has exited, 128 + the signal if one ended it.
    var exitStatus: Int32? { exit.status.withLock { $0 } }
}

/// `hobo app` in a running Android emulator: each `GuestApp` step, through `adb` and Android's
/// package and activity managers.
struct AndroidApps: Sendable {
    /// How long a launched app's process may take to show up.
    static let processWait: TimeInterval = 5

    let adb: Adb

    /// Does `app`, and returns the request's exit status. A step that fails throws.
    func run(_ app: GuestApp, onOutput: @escaping @Sendable (GuestStream, Data) -> Void) async throws -> Int32 {
        switch app {
        case .install(let path):
            // Test-only APKs too (`-t`), which is what a debug build from an IDE makes.
            try adb.command(["install", "-r", "-t", "--no-incremental", path], what: "installing \(URL(filePath: path).lastPathComponent)")
        case .uninstall(let package):
            try GuestApp.validate(bundleID: package, for: .android)
            try adb.shell("pm uninstall \(package)", what: "uninstalling \(package)")
        case .terminate(let package):
            try GuestApp.validate(bundleID: package, for: .android)
            try adb.shell("am force-stop \(package)", what: "ending \(package)")
        case .launch(let package, let arguments, _, let wait):
            try GuestApp.validate(bundleID: package, for: .android)
            let pid = try launch(package, arguments: arguments)
            if wait {
                try await follow(package, pid: pid, onOutput: onOutput)
            } else {
                onOutput(.stdout, try JSONEncoder().encode(AppLaunch(bundleID: package, pid: pid)))
            }
        }
        return 0
    }

    /// Opens the app's launcher screen as the launcher would, in a new process, ending any it had
    /// (`-S`), and with nothing left of what was open in it, which can be another app's screen
    /// (`--activity-clear-task`). `arguments` are added as `am start` takes them.
    private func launch(_ package: String, arguments: [String]) throws -> Int32 {
        let what = "launching \(package)"
        let resolved = try adb.shell("cmd package resolve-activity --brief -c android.intent.category.LAUNCHER \(package)", what: what)
        // `<package>/<class>` on the last line, or `No activity found`.
        guard let activity = resolved.split(whereSeparator: \.isNewline).last, activity.hasPrefix(package + "/") else {
            throw AndroidError.noLauncher(package)
        }
        let start = "am start -W -S --activity-clear-task -a android.intent.action.MAIN -c android.intent.category.LAUNCHER"
        let started = try adb.shell("\(start) -n \(shellQuote(String(activity))) " + shellQuote(arguments), what: what)
        // am says some failures only in what it prints.
        if let error = started.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("Error") }) {
            throw AndroidError.failed(what, 0, String(error))
        }
        let deadline = Date.now.addingTimeInterval(Self.processWait)
        while Date.now < deadline {
            if let pid = try adb.shellOutput("pidof -s \(package)").text.split(separator: " ").first.flatMap({ Int32($0) }) { return pid }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw AndroidError.failed(what, 0, "it started and has no process now, so it may have crashed (hobo exec <name> -- logcat -d -b crash)")
    }

    /// `launch --wait`: passes on what the app's process writes to Android's log until it has gone.
    /// Cancelled (the client hung up), it ends the app.
    private func follow(_ package: String, pid: Int32, onOutput: @escaping @Sendable (GuestStream, Data) -> Void) async throws {
        _ = try await StreamedProcess.run(adb.executable.path, adb.shell(AndroidFiles.logScript(pid: pid)), onOutput: onOutput)
        if Task.isCancelled { try adb.shell("am force-stop \(package)", what: "ending \(package)") }
    }
}
