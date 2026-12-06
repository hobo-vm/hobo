import Foundation
import HoboControl
import HoboCore

/// An iOS simulator's process (decision 28): `hobo _vm-run <name>` for a bundle whose `config.json`
/// says iOS. It is to a simulator what `VMRunner` is to a VM, so everything that looks for a
/// running VM (launchd's job table, the control socket, an ephemeral clone's lease) finds a
/// simulator the same way. It boots the bundle's device headless with `simctl`, shows its window
/// when asked (`SimulatorWindow`), and exits when the device is shut down, by `hobo stop`, its
/// lease, the window, a signal, or anything else that shuts it down.
/// CoreSimulator, not this process, runs the simulator, so every way out of here shuts the device
/// down first: one left booted would run on with nothing to stop it.
@MainActor
public final class SimulatorRunner {
    /// How often the device's state is read, to notice a simulator shut down from outside hobo.
    static let watchInterval: Duration = .seconds(3)

    let store: VMStore
    let name: String
    /// Whether to show the window once the simulator has booted (`start --gui`).
    let gui: Bool
    /// Whether showing it then activates hobo.
    let activateWindow: Bool
    let leaseLimits: LeaseLimits
    let log: @Sendable (String) -> Void

    /// The process's one runner, held here because nothing else keeps it alive between requests.
    private static var current: SimulatorRunner?

    private var server: ControlServer?
    private var status = VMRunStatus(state: .starting, pid: getpid(), detail: "booting")
    /// The simulator's name as its bundle spells it, once found; `name` may differ in case.
    private var bundleName: String?
    private var device: SimulatorDevice?
    private var deviceSet: URL?
    private var lease: RunLease?
    /// The `simctl boot` task, kept once it has finished. A stop waits for it before shutting the
    /// device down: `simctl` goes on booting the device whatever this process does, so a shutdown
    /// sent during the boot could leave the device booted with no process.
    private var booting: Task<Void, any Error>?
    private var signals: [any DispatchSourceSignal] = []
    /// `hobo ui`'s handle on the device, made by its first command and kept for the run, which
    /// keeps the turn it gave the device.
    private var uiDevice: SimulatorUIDevice?
    /// Made the first time it is shown, and only hidden after that.
    private var window: SimulatorWindow?

    private var simctl: Simctl { store.simctl }

    public init(
        store: VMStore = .standard(), name: String, gui: Bool = false, activateWindow: Bool = true, leaseLimits: LeaseLimits = LeaseLimits(),
        startedBy: VMStarter? = nil, log: @escaping @Sendable (String) -> Void
    ) {
        self.store = store
        self.name = name
        self.gui = gui
        self.activateWindow = activateWindow
        self.leaseLimits = leaseLimits
        status.startedBy = startedBy
        self.log = log
    }

    /// Whether `name` is a simulator, so that this and not `VMRunner` is its process. False for
    /// anything that can't be read, which `VMRunner` then reports.
    public static func owns(_ name: String, in store: VMStore = .standard()) -> Bool {
        (try? store.find(name))?.config?.os == .iOS
    }

    /// Boots the simulator and returns; the process then lives until it is shut down, and exits
    /// from here.
    public func start() async {
        Self.current = self
        do {
            try await boot()
        } catch {
            log("error: \(error)")
            await shutDownAndFinish(1)
        }
    }

    private func boot() async throws {
        let vm = try store.find(name)
        let job = store.job(for: vm.name)
        // As for a VM: launchd's job table is how clients see that it is running.
        guard getppid() == 1 else { throw RunnerError.notUnderLaunchd(vm.name) }
        // Only from here may exiting delete an ephemeral simulator: a stray `hobo _vm-run` mustn't.
        bundleName = vm.name
        let configFile = vm.bundle.appending(path: VMStore.configFile)
        let config = try VMConfig.load(from: configFile)
        let device = try config.requireSimulator(for: "this process", name: vm.name)
        self.device = device
        deviceSet = store.simulatorSet(device.set)
        // `hobo ui`'s refs are this boot's, as a VM's are: each start begins afresh.
        try? FileManager.default.removeItem(at: job.uiState)
        // From now on, the simulator going without a process deletes it.
        if config.ephemeral { try Data().write(to: vm.bundle.appending(path: VMStore.startedMarker)) }
        lease = RunLease(limits: leaseLimits, config: config, configFile: configFile, name: name, log: log)
        server = try ControlServer(path: job.socket) { [weak self] request, reply in
            await self?.handle(request, reply: reply) ?? .error("the simulator's process is shutting down")
        }
        watchSignals()

        log("Booting \(vm.name)")
        let booting = Task { try await onSimctl { simctl, set in try simctl.boot(device.udid, in: set) } }
        self.booting = booting
        do {
            try await booting.value
        } catch {
            // A stop that came during the boot finishes the run, whatever became of the boot.
            if status.state == .stopping { return }
            throw error
        }
        // A stop that came during the boot is waiting for it, and shuts the device down now.
        guard status.state == .starting else { return }
        status.state = .running
        status.detail = nil
        log("Running")
        if gui, let failure = showWindow(activate: activateWindow) { log("error: \(failure)") }
        lease?.startCountdown(
            windowShown: { [weak self] in self?.window?.isShown ?? false },
            isStopping: { [weak self] in self?.status.state == .stopping },
            expire: { [weak self] in self?.beginStop() }
        )
        Task { await watch(device) }
    }

    /// launchd ends a job with SIGTERM (a `bootout`, a logout), and the process's own exit is all
    /// that would otherwise follow: the simulator would stay booted, and an ephemeral one stay on
    /// disk. So both signals stop it as `hobo stop` does.
    private func watchSignals() {
        signals = [SIGTERM, SIGINT].map { signo in
            signal(signo, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signo, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.log("Signal \(signo)")
                    self?.beginStop()
                }
            }
            source.resume()
            return source
        }
    }

    /// Ends the run when the device is off without hobo having shut it down: `simctl shutdown`
    /// from a terminal, or CoreSimulator's service going away.
    private func watch(_ device: SimulatorDevice) async {
        while status.state != .stopping {
            try? await Task.sleep(for: Self.watchInterval)
            guard status.state != .stopping else { return }
            let state: Simctl.State?
            do {
                state = try await onSimctl { simctl, set in try simctl.state(of: device.udid, in: set) }
            } catch {
                // A failed read is no news; only a device that is plainly off, or gone, ends the run.
                continue
            }
            guard state == nil || state == .shutdown, status.state != .stopping else { continue }
            log(state == nil ? "error: the simulator's device is gone" : "The simulator was shut down")
            finish(state == nil ? 1 : 0)
        }
    }

    /// Runs a blocking `simctl` call off the main actor, so the control socket still answers.
    private func onSimctl<T: Sendable>(_ body: @escaping @Sendable (Simctl, URL) throws -> T) async throws -> T {
        guard let deviceSet else { throw RunnerError.notBooted(name) }
        let simctl = simctl
        return try await Task.detached { try body(simctl, deviceSet) }.value
    }

    private func currentStatus() -> VMRunStatus {
        var status = status
        status.windowShown = window?.isShown ?? false
        lease?.report(in: &status)
        return status
    }

    private func handle(_ request: ControlRequest, reply: ControlReply) async -> ControlResponse {
        // As `VMRunner.handle`: `renew` restarts the idle countdown, and anything else that is use
        // holds it for as long as it runs.
        if request == .renew { lease?.renew() }
        if request.holdsIdleTimeout { lease?.requestBegan() }
        defer { if request.holdsIdleTimeout { lease?.requestEnded() } }
        switch request {
        case .status, .renew:
            return .status(currentStatus())
        case .stop:
            // A simulator has no slower, gentler way down for a forced stop to skip.
            beginStop()
            return .accepted
        case .exec(let command, let gui):
            if gui { return refusal(.guiExec) }
            return await whileRunning(reply: reply) { device, set, onOutput in
                try await StreamedProcess.run(Simctl.xcrun, Simctl.arguments(set: set, ["spawn", device.udid] + command), onOutput: onOutput)
            }
        case .screenshot:
            return await whileRunning(reply: reply) { [simctl] device, set, onOutput in
                // `simctl` writes a capture only to a file.
                let file = FileManager.default.temporaryDirectory.appending(path: "hobo-screenshot-\(UUID().uuidString).png")
                defer { try? FileManager.default.removeItem(at: file) }
                try await Task.detached { try simctl.screenshot(device.udid, in: set, to: file) }.value
                onOutput(.stdout, try Data(contentsOf: file))
                return 0
            }
        case .app(let app):
            return await whileRunning(reply: reply) { [simctl] device, set, onOutput in
                try await SimulatorApps(simctl: simctl, device: device, deviceSet: set).run(app, onOutput: onOutput)
            }
        case .suspend: return refusal(.suspend)
        case .snapshot: return refusal(.snapshots)
        case .view(let activate):
            guard status.state == .running else {
                return .error(status.state == .stopping ? "\(name) is shutting down" : "\(name) hasn't booted yet; try again in a moment")
            }
            return showWindow(activate: activate).map { .error($0) } ?? .accepted
        case .ui(let arguments):
            let ui: SimulatorUIDevice?
            do {
                ui = try runningUIDevice()
            } catch {
                return .error(String(describing: error))
            }
            guard let ui else { return notRunning }
            let refs = store.job(for: bundleName ?? name).uiState
            return await whileRunning(reply: reply) { _, _, onOutput in
                await SimulatorUI.run(arguments, device: ui, refs: refs, onOutput: onOutput)
            }
        case .copy: return refusal(.copy)
        case .remove: return refusal(.remove)
        case .provision: return refusal(.provision)
        }
    }

    /// `hobo ui`'s handle on the running device, made the first time; nil while it isn't running.
    private func runningUIDevice() throws -> SimulatorUIDevice? {
        if let uiDevice { return uiDevice }
        guard status.state == .running, let device, let deviceSet else { return nil }
        let made = try SimulatorUIDevice(udid: device.udid, deviceSet: deviceSet)
        uiDevice = made
        return made
    }

    /// Shows the window, making it the first time, and returns why it can't be shown, if it can't.
    private func showWindow(activate: Bool) -> String? {
        if window == nil {
            guard let device, let deviceSet else { return "\(name) hasn't booted yet; try again in a moment" }
            do {
                let kit = try SimulatorKitDevice(developerDirectory: try Simctl.developerDirectory(), deviceSet: deviceSet, udid: device.udid, log: log)
                let window = try SimulatorWindow(device: kit, name: name)
                window.onShutDown = { [weak self] in self?.beginStop() }
                self.window = window
            } catch {
                return "can't show \(name)'s window: \(error)"
            }
        }
        window?.show(activate: activate)
        return nil
    }

    /// The client refuses these before asking; this answers one that asked anyway.
    private func refusal(_ feature: VMOnlyFeature) -> ControlResponse {
        .error(String(describing: GuestKindError.notForSimulator(feature, name: name)))
    }

    /// The answer to a command that needs the simulator running, while it isn't.
    private var notRunning: ControlResponse {
        .error("\(name) is \(status.state.rawValue)\(status.detail.map { " (\($0))" } ?? "")")
    }

    /// Runs a streaming request against the simulator once it is running, sending its output to
    /// the client and ending with its exit status. A client that hangs up cancels it. A `simctl`
    /// failure is the request's own: its message goes to the client's stderr, with status 1.
    private func whileRunning(
        reply: ControlReply,
        _ body: @escaping @Sendable (SimulatorDevice, URL, @escaping @Sendable (GuestStream, Data) -> Void) async throws -> Int32
    ) async -> ControlResponse {
        guard status.state == .running, let device, let deviceSet else { return notRunning }
        let onOutput: @Sendable (GuestStream, Data) -> Void = { stream, data in
            // Split so no message nears the control protocol's size limit once base64-encoded.
            for start in stride(from: data.startIndex, to: data.endIndex, by: VMRunner.outputChunkBytes) {
                let chunk = data[start..<min(start + VMRunner.outputChunkBytes, data.endIndex)]
                // A client that is gone also cancels the request; nothing more to do here.
                try? reply.send(.output(stream, Data(chunk)))
            }
        }
        // Off the main actor, in a task that the client hanging up has to cancel by hand: a
        // detached task isn't cancelled along with the one waiting for it.
        let work = Task.detached { try await body(device, deviceSet, onOutput) }
        do {
            return .exited(try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() })
        } catch let error as SimulatorError {
            onOutput(.stderr, Data("\(error)\n".utf8))
            return .exited(1)
        } catch {
            return .error(String(describing: error))
        }
    }

    /// A repeated stop is ignored.
    private func beginStop() {
        guard status.state != .stopping else { return }
        status.state = .stopping
        status.detail = "shutting down the simulator"
        log("Stop requested")
        Task { await shutDownAndFinish(0) }
    }

    /// Shuts the device down, if the run got as far as having one, and exits: with `code`, or 1
    /// if the device couldn't be shut down. A device the boot found missing has nothing to shut down.
    private func shutDownAndFinish(_ code: Int32) async -> Never {
        status.state = .stopping
        guard let device else { finish(code) }
        if case .failure(let error)? = await booting?.result, case .missingDevice? = error as? SimulatorError { finish(code) }
        do {
            try await onSimctl { simctl, set in try simctl.shutdown(device.udid, in: set) }
            finish(code)
        } catch {
            log("error: \(error)")
            finish(1)
        }
    }

    private func finish(_ code: Int32) -> Never {
        server?.close()
        // config.json is read again here, since `hobo set --keep` may have changed it meanwhile.
        if let bundleName, store.removeIfEphemeral(bundleName, keepLog: code != 0) { log("Deleted the ephemeral simulator \(bundleName)") }
        log("Exiting (\(code))")
        exit(code)
    }
}

/// `hobo app` in a running simulator: each `SimulatorApp` step, through `simctl`.
struct SimulatorApps: Sendable {
    /// How often a waited-for app's output files and process are looked at.
    static let followInterval: Duration = .milliseconds(200)

    let simctl: Simctl
    let device: SimulatorDevice
    let deviceSet: URL

    /// Does `app`, and returns the request's exit status. `simctl` failing throws.
    func run(_ app: SimulatorApp, onOutput: @escaping @Sendable (GuestStream, Data) -> Void) async throws -> Int32 {
        switch app {
        case .install(let path):
            try simctl.install(URL(filePath: path), on: device.udid, in: deviceSet)
        case .uninstall(let bundleID):
            try simctl.uninstall(bundleID, on: device.udid, in: deviceSet)
        case .terminate(let bundleID):
            // An app that wasn't running is as ended as one that was.
            _ = try simctl.terminate(bundleID, on: device.udid, in: deviceSet)
        case .launch(let bundleID, let arguments, let environment, let wait):
            try SimulatorApp.validate(bundleID: bundleID)
            let output = SimulatorApp.Output(bundleID: bundleID, device: device, deviceSet: deviceSet)
            // The last launch's output, which this one's replaces.
            for file in [output.stdout, output.stderr] { try? FileManager.default.removeItem(at: file) }
            let pid = try simctl.launch(
                bundleID, arguments: arguments, environment: environment, stdout: output.stdoutInDevice, stderr: output.stderrInDevice,
                on: device.udid, in: deviceSet
            )
            if wait {
                await follow(output, pid: pid, onOutput: onOutput)
            } else {
                let launch = AppLaunch(bundleID: bundleID, pid: pid, stdout: output.stdout.path, stderr: output.stderr.path)
                onOutput(.stdout, try JSONEncoder().encode(launch))
            }
        }
        return 0
    }

    /// `launch --wait`: passes on what the app writes to its output files until its process is
    /// gone, then what is left in them. A simulator's processes are this Mac's, so the app's is
    /// watched directly. Cancelled (the client hung up), it ends the app.
    private func follow(_ output: SimulatorApp.Output, pid: Int32, onOutput: @Sendable (GuestStream, Data) -> Void) async {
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
        while kill(pid, 0) == 0 {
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
