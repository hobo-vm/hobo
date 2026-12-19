import Foundation
import HoboControl
import HoboCore

/// A guest that another program runs, on behalf of its `DeviceRunner`: an iOS simulator, which is
/// CoreSimulator's (`SimulatorHost`), or an Android emulator, which is a process of Google's
/// (`AndroidEmulator`). What a request asks of it is checked first (`GuestFeature`), so a device is
/// never asked for what its kind hasn't got.
protocol HostedDevice: AnyObject, Sendable {
    typealias Output = @Sendable (GuestStream, Data) -> Void

    /// What it is called in a message: `simulator`, `emulator`.
    var kind: String { get }
    /// What `adb connect` takes to reach it, while it runs; nil for anything but an Android emulator.
    var adbAddress: String? { get }

    /// Boots it, returning once it is up. Cancelled, it may give up.
    func boot() async throws
    func health() async throws -> DeviceHealth
    /// Shuts it down, whatever state it is in; with `force`, without asking its system first.
    func shutDown(force: Bool) async throws

    // Each returns the request's exit status. An error of the device's own tool (`GuestToolError`)
    // goes to the client as the request's failure.
    func exec(_ command: [String], onOutput: @escaping Output) async throws -> Int32
    /// Sends the screen as a PNG on stdout.
    func screenshot(onOutput: @escaping Output) async throws -> Int32
    func app(_ app: GuestApp, onOutput: @escaping Output) async throws -> Int32
    func ui(_ arguments: [String], refs: URL, onOutput: @escaping Output) async throws -> Int32
    func copy(_ copy: GuestCopy, onOutput: @escaping Output) async throws -> Int32
    func remove(_ remove: GuestRemove, onOutput: @escaping Output) async throws -> Int32

    /// The window onto it.
    @MainActor func makeWindow(log: @escaping @Sendable (String) -> Void) throws -> SimulatorWindow
}

enum DeviceHealth: Equatable {
    case running
    /// It was shut down by something other than hobo.
    case shutDown
    /// It can't go on, and why.
    case failed(String)
}

/// The process of an iOS simulator (decision 28) or an Android emulator (decision 29): `hobo
/// _vm-run <name>` for a bundle whose `config.json` says so. It is to them what `VMRunner` is to a
/// VM, so everything that looks for a running VM (launchd's job table, the control socket, an
/// ephemeral clone's lease) finds them the same way. It boots the bundle's device headless, shows
/// its window when asked, and exits when the device is shut down, by `hobo stop`, its lease, the
/// window, a signal, or anything else that shuts it down.
/// Another program, not this process, runs the device, so every way out of here shuts it down
/// first: one left booted would run on with nothing to stop it.
@MainActor
public final class DeviceRunner {
    /// How often the device's state is read, to notice a simulator shut down from outside hobo.
    static let watchInterval: Duration = .seconds(3)

    let store: VMStore
    let name: String
    /// Whether to show the window once the device has booted (`start --gui`).
    let gui: Bool
    /// Whether showing it then activates hobo.
    let activateWindow: Bool
    let leaseLimits: LeaseLimits
    let log: @Sendable (String) -> Void

    /// The process's one runner, held here because nothing else keeps it alive between requests.
    private static var current: DeviceRunner?

    private var server: ControlServer?
    private var status = VMRunStatus(state: .starting, pid: getpid(), detail: "booting")
    /// The guest's name as its bundle spells it, once found; `name` may differ in case.
    private var bundleName: String?
    private var os = VMConfig.OS.iOS
    private var device: (any HostedDevice)?
    private var lease: RunLease?
    /// The device's boot, kept once it has finished. A stop waits for it before shutting the device
    /// down: `simctl` goes on booting a simulator whatever this process does, so a shutdown sent
    /// during the boot could leave the device booted with no process.
    private var booting: Task<Void, any Error>?
    private var signals: [any DispatchSourceSignal] = []
    /// Made the first time it is shown, and only hidden after that.
    private var window: SimulatorWindow?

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

    /// Whether `name` is a simulator or an emulator, so that this and not `VMRunner` is its process.
    /// False for anything that can't be read, which `VMRunner` then reports.
    public static func owns(_ name: String, in store: VMStore = .standard()) -> Bool {
        (try? store.find(name))?.config.map { !$0.os.isVM } ?? false
    }

    /// The device of the guest `vm`, with the settings `config` gives it.
    private static func device(of vm: VMStore.VM, config: VMConfig, store: VMStore) throws -> any HostedDevice {
        if config.os == .android { return try AndroidEmulator(bundle: vm.bundle, config: config, name: vm.name) }
        guard let simulator = config.simulator else { throw RunnerError.noDevice(vm.name) }
        return SimulatorHost(device: simulator, deviceSet: store.simulatorSet(simulator.set), simctl: store.simctl, name: vm.name)
    }

    /// Boots the device and returns; the process then lives until it is shut down, and exits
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
        // Only from here may exiting delete an ephemeral guest: a stray `hobo _vm-run` mustn't.
        bundleName = vm.name
        let configFile = vm.bundle.appending(path: VMStore.configFile)
        let config = try VMConfig.load(from: configFile)
        os = config.os
        let device = try Self.device(of: vm, config: config, store: store)
        self.device = device
        // `hobo ui`'s refs are this boot's, as a VM's are: each start begins afresh.
        try? FileManager.default.removeItem(at: job.uiState)
        // From now on, the guest going without a process deletes it.
        if config.ephemeral { try Data().write(to: vm.bundle.appending(path: VMStore.startedMarker)) }
        lease = RunLease(limits: leaseLimits, config: config, configFile: configFile, name: name, log: log)
        server = try ControlServer(path: job.socket) { [weak self] request, reply in
            await self?.handle(request, reply: reply) ?? .error("the \(device.kind)'s process is shutting down")
        }
        watchSignals()

        log("Booting \(vm.name)")
        let booting = Task { try await device.boot() }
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
        log(device.adbAddress.map { "Running, with adb at \($0)" } ?? "Running")
        if gui, let failure = showWindow(activate: activateWindow) { log("error: \(failure)") }
        lease?.startCountdown(
            windowShown: { [weak self] in self?.window?.isShown ?? false },
            isStopping: { [weak self] in self?.status.state == .stopping },
            expire: { [weak self] in self?.beginStop() }
        )
        Task { await watch(device) }
    }

    /// launchd ends a job with SIGTERM (a `bootout`, a logout), and the process's own exit is all
    /// that would otherwise follow: the device would stay booted, and an ephemeral one stay on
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
    /// from a terminal, Android's own power menu, or the program that runs it going away.
    private func watch(_ device: any HostedDevice) async {
        while status.state != .stopping {
            try? await Task.sleep(for: Self.watchInterval)
            // A failed read is no news; only a device that is plainly off, or gone, ends the run.
            guard status.state != .stopping, let health = try? await device.health(), status.state != .stopping else { continue }
            switch health {
            case .running: continue
            case .shutDown:
                log("The \(device.kind) was shut down")
                await shutDownAndFinish(0)
            case .failed(let why):
                log("error: \(why)")
                await shutDownAndFinish(1)
            }
        }
    }

    private func currentStatus() -> VMRunStatus {
        var status = status
        status.windowShown = window?.isShown ?? false
        status.adbAddress = device?.adbAddress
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
        case .stop(let force):
            beginStop(force: force)
            return .accepted
        case .exec(let command, let gui):
            if gui { return refusal(.guiExec) }
            return await whileRunning(reply: reply) { try await $0.exec(command, onOutput: $1) }
        case .screenshot:
            return await whileRunning(reply: reply) { try await $0.screenshot(onOutput: $1) }
        case .app(let app):
            if case .launch(_, _, let environment, _) = app, !environment.isEmpty, !GuestFeature.appEnvironment.isAvailable(on: os) {
                return refusal(.appEnvironment)
            }
            return await whileRunning(reply: reply) { try await $0.app(app, onOutput: $1) }
        case .suspend: return refusal(.suspend)
        case .snapshot: return refusal(.snapshots)
        case .view(let activate):
            guard GuestFeature.window.isAvailable(on: os) else { return refusal(.window) }
            guard status.state == .running else {
                return .error(status.state == .stopping ? "\(name) is shutting down" : "\(name) hasn't booted yet; try again in a moment")
            }
            return showWindow(activate: activate).map { .error($0) } ?? .accepted
        case .ui(let arguments):
            let refs = store.job(for: bundleName ?? name).uiState
            return await whileRunning(reply: reply) { try await $0.ui(arguments, refs: refs, onOutput: $1) }
        case .copy(let copy):
            guard GuestFeature.copy.isAvailable(on: os) else { return refusal(.copy) }
            return await whileRunning(reply: reply) { try await $0.copy(copy, onOutput: $1) }
        case .remove(let remove):
            guard GuestFeature.remove.isAvailable(on: os) else { return refusal(.remove) }
            return await whileRunning(reply: reply) { try await $0.remove(remove, onOutput: $1) }
        case .provision: return refusal(.provision)
        }
    }

    /// Shows the window, making it the first time, and returns why it can't be shown, if it can't.
    private func showWindow(activate: Bool) -> String? {
        if window == nil {
            guard let device else { return "\(name) hasn't booted yet; try again in a moment" }
            do {
                let window = try device.makeWindow(log: log)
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
    private func refusal(_ feature: GuestFeature) -> ControlResponse {
        .error(String(describing: GuestKindError.unavailable(feature, name: name, os: os)))
    }

    /// The answer to a command that needs the device running, while it isn't.
    private var notRunning: ControlResponse {
        .error("\(name) is \(status.state.rawValue)\(status.detail.map { " (\($0))" } ?? "")")
    }

    /// Runs a streaming request against the device once it is running, sending its output to the
    /// client and ending with its exit status. A client that hangs up cancels it. A failure of the
    /// device's own tool is the request's: its message goes to the client's stderr, with status 1.
    private func whileRunning(
        reply: ControlReply,
        _ body: @escaping @Sendable (any HostedDevice, @escaping HostedDevice.Output) async throws -> Int32
    ) async -> ControlResponse {
        guard status.state == .running, let device else { return notRunning }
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
        let work = Task.detached { try await body(device, onOutput) }
        do {
            return .exited(try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() })
        } catch let error as any GuestToolError {
            onOutput(.stderr, Data("\(error)\n".utf8))
            return .exited(1)
        } catch {
            return .error(String(describing: error))
        }
    }

    /// A repeated stop is ignored.
    private func beginStop(force: Bool = false) {
        guard status.state != .stopping else { return }
        status.state = .stopping
        status.detail = "shutting down the \(device?.kind ?? "guest")"
        log("Stop requested")
        // Only an emulator's boot can be given up; a simulator's goes on to its end.
        booting?.cancel()
        Task { await shutDownAndFinish(0, force: force) }
    }

    /// Shuts the device down, if the run got as far as having one, and exits: with `code`, or 1
    /// if the device couldn't be shut down.
    private func shutDownAndFinish(_ code: Int32, force: Bool = false) async -> Never {
        status.state = .stopping
        guard let device else { finish(code) }
        _ = await booting?.result
        do {
            try await device.shutDown(force: force)
            finish(code)
        } catch {
            log("error: \(error)")
            finish(1)
        }
    }

    private func finish(_ code: Int32) -> Never {
        server?.close()
        // config.json is read again here, since `hobo set --keep` may have changed it meanwhile.
        if let bundleName, store.removeIfEphemeral(bundleName, keepLog: code != 0, exiting: true) { log("Deleted the ephemeral \(device?.kind ?? "guest") \(bundleName)") }
        log("Exiting (\(code))")
        exit(code)
    }
}
