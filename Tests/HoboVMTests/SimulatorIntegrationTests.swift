import Foundation
import HoboControl
import HoboCore
import Testing

/// A real iOS simulator through the built `hobo`: made from a recipe, started and stopped under
/// launchd, an app installed and launched in it, a screenshot, its window, an ephemeral clone, and
/// the verbs a simulator refuses. It needs Xcode with an iOS runtime, and no entitlement, so the signed build
/// `make integration-test` passes is more than it needs. `HOBO_IOS_SIMULATOR=` set empty leaves it
/// out; a Mac with no iOS runtime fails it rather than skip it. Simulators go to a temp `HOBO_VMS`,
/// as in `HoboVMIntegrationTests`, and Simulator.app must never open: hobo draws a simulator's
/// window itself, and opens it here behind every other window without activating.
@Suite(.enabled(if: integrationEnabled && environment["HOBO_IOS_SIMULATOR"] != ""), .serialized)
struct SimulatorIntegrationTests {
    /// A command-line program in an app bundle: all a simulator needs to install and launch it.
    static let probeSource = """
        import Foundation
        setvbuf(stdout, nil, _IONBF, 0)
        print("probe: GREETING=\\(ProcessInfo.processInfo.environment["GREETING"] ?? "unset") args=\\(Array(CommandLine.arguments.dropFirst()))")
        FileHandle.standardError.write(Data("probe on stderr\\n".utf8))
        if CommandLine.arguments.contains("--stay") { sleep(600) }
        """

    static let probeInfo = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>app.hobo.probe</string>
        <key>CFBundleExecutable</key><string>Probe</string>
        <key>CFBundleName</key><string>Probe</string>
        <key>CFBundlePackageType</key><string>APPL</string>
        <key>CFBundleVersion</key><string>1</string>
        <key>CFBundleShortVersionString</key><string>1.0</string>
        <key>MinimumOSVersion</key><string>17.0</string>
        <key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
        <key>CFBundleSupportedPlatforms</key><array><string>iPhoneSimulator</string></array>
        </dict></plist>
        """

    /// Builds the probe app for the simulator in `directory` and returns its bundle.
    private func buildProbe(in directory: URL) throws -> URL {
        let app = directory.appending(path: "Probe.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try Self.probeInfo.write(to: app.appending(path: "Info.plist"), atomically: true, encoding: .utf8)
        let source = directory.appending(path: "main.swift")
        try Self.probeSource.write(to: source, atomically: true, encoding: .utf8)
        let swiftc = Process()
        swiftc.executableURL = URL(filePath: "/usr/bin/xcrun")
        swiftc.arguments = ["-sdk", "iphonesimulator", "swiftc", "-target", "arm64-apple-ios17.0-simulator", source.path, "-o", app.appending(path: "Probe").path]
        try swiftc.run()
        swiftc.waitUntilExit()
        try #require(swiftc.terminationStatus == 0, "building the probe app")
        return app
    }

    private func simulatorAppIsRunning() throws -> Bool {
        let pgrep = Process()
        pgrep.executableURL = URL(filePath: "/usr/bin/pgrep")
        pgrep.arguments = ["-x", "Simulator"]
        pgrep.standardOutput = FileHandle.nullDevice
        try pgrep.run()
        pgrep.waitUntilExit()
        return pgrep.terminationStatus == 0
    }

    @Test(.timeLimit(.minutes(20)))
    func iOSSimulator() throws {
        let hobo = try #require(environment["HOBO_BIN"], "run via make integration-test")
        // Short: a booted simulator's sockets are under its bundle, and socket paths are capped.
        let work = URL(filePath: "/tmp/hobo-sim-\(UUID().uuidString.prefix(8))")
        let vms = work.appending(path: "vms")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let session = WindowsSession(hobo: hobo, directory: work, vms: vms)
        let openBefore = try simulatorAppIsRunning()
        // Never leave a simulator booted: delete shuts down whatever the bundle's device set has.
        defer {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: vms.path)) ?? [] where name.hasSuffix(".hobovm") {
                _ = try? session.run(["delete", String(name.dropLast(".hobovm".count)), "--force"])
            }
        }

        // A recipe from init, naming a runtime Xcode has and its newest plain iPhone.
        #expect(try session.run(["images", "--os", "ios"]).text.contains(/iOS \d+\.\d+\s/))
        try #require(try session.run(["init", "--os", "ios"]).status == 0, "init needs an installed iOS runtime")
        #expect(try session.run(["validate"]).status == 0)
        let recipe = try String(contentsOf: work.appending(path: "Hobo.toml"), encoding: .utf8)
        #expect(recipe.contains(/simulator = "iOS \d+\.\d+"/) && recipe.contains(/device\s+= "iPhone \d+"/), "\(recipe)")
        try #require(try session.run(["create", "sim"]).status == 0)

        let config = try VMConfig.load(from: vms.appending(path: "sim.hobovm/config.json"))
        let device = try #require(config.simulator)
        #expect(config.os == .iOS && config.guestOSVersion.contains(/^\d+\.\d+ \(\w+\)$/), "\(config.guestOSVersion)")
        #expect(FileManager.default.fileExists(atPath: vms.appending(path: "sim.hobovm/devices/\(device.udid)").path))
        #expect(try session.run(["list"]).text.contains(/sim\s+stopped\s+iOS \d+\.\d+ \(\w+\), iPhone/))

        // Everything that needs it running refuses it stopped.
        #expect(try session.run(["exec", "sim", "--", "defaults", "read"]).status != 0)
        #expect(try session.run(["screenshot", "sim"]).status != 0)

        let started = try session.run(["start", "sim"])
        #expect(started.status == 0 && started.text.contains("sim is running"), "\(started.text)")
        #expect(try session.run(["start", "sim"]).text.contains("already running"))
        #expect(try session.run(["list"]).text.contains(/sim\s+running\s/))

        // exec runs one of the runtime's tools, with its output and its exit status.
        #expect(try session.run(["exec", "sim", "--", "defaults", "write", "app.hobo.test", "answer", "-int", "42"]).status == 0)
        #expect(try session.run(["exec", "sim", "--", "defaults", "read", "app.hobo.test", "answer"]).text == "42\n")
        #expect(try session.run(["exec", "sim", "--", "defaults", "read", "app.hobo.missing"]).status == 1)
        let missing = try session.run(["exec", "sim", "--json", "--", "defaults", "read", "app.hobo.missing"])
        #expect(try JSONDecoder().decode(GuestCommandResult.self, from: missing.data) == GuestCommandResult(exitStatus: 1))

        // A screenshot of the device's screen, whole and cropped.
        let shot = work.appending(path: "shot.png")
        #expect(try session.run(["screenshot", "sim", "-o", shot.path]).status == 0)
        let png = try Data(contentsOf: shot)
        #expect(png.starts(with: GuestScreenshot.pngSignature) && png.count > 10_000)
        let cropped = work.appending(path: "crop.png")
        #expect(try session.run(["screenshot", "sim", "--crop", "0,0,100,50", "-o", cropped.path]).status == 0)
        #expect(try Data(contentsOf: cropped).count < png.count)

        // An app: installed, launched with its environment and arguments, its output in files and streamed.
        let app = try buildProbe(in: work)
        #expect(try session.run(["app", "launch", "sim", "app.hobo.probe"]).status != 0, "not installed yet")
        #expect(try session.run(["app", "install", "sim", "Probe.app"]).text == "Installed Probe.app in sim\n")
        #expect(try session.run(["app", "install", "sim", app.path]).status == 0, "over the copy already there")
        let launched = try session.run(["app", "launch", "sim", "app.hobo.probe", "--env", "GREETING=hi there", "--json", "--", "--stay", "x y"])
        let launch = try JSONDecoder().decode(AppLaunch.self, from: launched.data)
        #expect(launch.bundleID == "app.hobo.probe" && launch.pid > 0)
        #expect(launch.stdout.hasPrefix(vms.appending(path: "sim.hobovm/devices/\(device.udid)/data/").path))
        func eventually(_ what: String, _ condition: () throws -> Bool) throws {
            let deadline = ContinuousClock.now + .seconds(30)
            while try !condition() {
                try #require(ContinuousClock.now < deadline, "\(what)")
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
        try eventually("the app's output reaches its files") {
            (try? String(contentsOfFile: launch.stdout, encoding: .utf8)) == "probe: GREETING=hi there args=[\"--stay\", \"x y\"]\n"
                && (try? String(contentsOfFile: launch.stderr, encoding: .utf8)) == "probe on stderr\n"
        }
        #expect(kill(launch.pid, 0) == 0, "--stay keeps it running")
        #expect(try session.run(["app", "terminate", "sim", "app.hobo.probe"]).status == 0)
        try eventually("terminate ends the app") { kill(launch.pid, 0) != 0 }
        #expect(try session.run(["app", "terminate", "sim", "app.hobo.probe"]).status == 0, "one that isn't running is fine")
        let waited = try session.run(["app", "launch", "sim", "app.hobo.probe", "--wait", "--env", "GREETING=again"])
        #expect(waited.status == 0 && waited.text == "probe: GREETING=again args=[]\n", "\(waited.text)")

        // What a simulator has no counterpart for refuses it, running as stopped.
        for refused in [
            ["ssh", "sim"], ["ip", "sim"], ["suspend", "sim"], ["cp", "Hobo.toml", "sim:/tmp/"], ["rm", "sim:/tmp/x"],
            ["ui", "snapshot", "sim"], ["screenshot", "sim", "--app", "Probe"], ["snapshot", "save", "sim", "a"], ["set", "sim", "--cpus", "2"],
            ["exec", "sim", "--gui", "--", "true"], ["provision", "sim"],
        ] {
            #expect(try session.run(refused).status != 0, "\(refused)")
        }
        #expect(try session.run(["list"]).text.contains(/sim\s+running\s/), "none of them stopped it")

        // Its window, drawn by its own process from the device's screen and Xcode's frame for it,
        // as `hobo view` shows it but behind every other window, taking nothing from the person at
        // the Mac. A screenshot is still of the screen alone.
        let socket = VMStore(directory: vms).job(for: "sim").socket
        #expect(try ControlClient.send(.view(activate: false), to: socket) == .accepted)
        #expect(try session.run(["list"]).text.contains(/sim\s+running \(window\)/))
        #expect(try session.run(["screenshot", "sim", "-o", shot.path]).status == 0)
        #expect(try Data(contentsOf: shot).starts(with: GuestScreenshot.pngSignature))

        // A clone can't be made of a running simulator; a stopped one's clone has the app, runs
        // beside it under a UDID of its own, and an ephemeral one is deleted when it stops.
        #expect(try session.run(["clone", "sim", "copy"]).status != 0)
        #expect(try session.run(["stop", "sim"]).text.contains("Stopped sim"))
        #expect(try session.run(["list"]).text.contains(/sim\s+stopped\s/))
        #expect(try session.run(["start", "sim"]).status == 0)
        let ephemeral = try session.run(["start", "sim", "--ephemeral", "--json"])
        #expect(ephemeral.status != 0, "its source is running")
        #expect(try session.run(["stop", "sim"]).status == 0)
        let run = try session.run(["start", "sim", "--ephemeral"])
        let clone = String(try #require(run.text.firstMatch(of: /(sim-[0-9a-f]{4}) is running/)?.1, "\(run.text)"))
        let cloneDevice = try #require(try VMConfig.load(from: vms.appending(path: "\(clone).hobovm/config.json")).simulator)
        #expect(cloneDevice.udid != device.udid && cloneDevice.device == device.device)
        #expect(try session.run(["start", "sim"]).status == 0, "the source runs beside its clone")
        #expect(try session.run(["list"]).text.contains(try Regex("\(clone)\\s+running, ephemeral")))
        #expect(try session.run(["exec", clone, "--", "defaults", "read", "app.hobo.test", "answer"]).text == "42\n", "the clone has what the source was given")
        #expect(try session.run(["app", "launch", clone, "app.hobo.probe", "--wait"]).text.contains("GREETING=unset"), "and its app")
        #expect(try session.run(["stop", clone]).text.contains("Stopped and deleted \(clone)"))
        #expect(!FileManager.default.fileExists(atPath: vms.appending(path: "\(clone).hobovm").path))
        #expect(try session.run(["exec", "sim", "--", "defaults", "read", "app.hobo.test", "answer"]).text == "42\n", "the source is still running")

        // A simulator shut down from outside hobo ends its run.
        let shutdown = Process()
        shutdown.executableURL = URL(filePath: "/usr/bin/xcrun")
        shutdown.arguments = ["simctl", "--set", vms.appending(path: "sim.hobovm/devices").path, "shutdown", device.udid]
        try shutdown.run()
        shutdown.waitUntilExit()
        try eventually("hobo notices the shutdown") { try session.run(["list"]).text.contains(/sim\s+stopped\s/) }

        // A stop while the device is still booting waits for the boot and then shuts it down, so
        // none is left booted with no process. A booted device boots again in about a second, so
        // the stop goes as soon as the simulator's process has its socket, before it boots; `start`
        // failing shows the stop came during the boot.
        let starting = try session.start(["start", "sim"])
        try eventually("the simulator's process opens its socket") { FileManager.default.fileExists(atPath: socket.path) }
        #expect(try session.run(["stop", "sim"]).text.contains("Stopped sim"))
        starting.waitUntilExit()
        #expect(starting.terminationStatus != 0, "the stop came after the boot, so this tested a plain stop")
        #expect(try session.run(["list"]).text.contains(/sim\s+stopped\s/))
        // A `simctl` boot outlives the process that ran it, so the device has to stay off.
        let stillOff = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < stillOff {
            let state = try Simctl.system.state(of: device.udid, in: vms.appending(path: "sim.hobovm/devices"))
            try #require(state == .shutdown, "a device with no process to shut it down is \(String(describing: state))")
            Thread.sleep(forTimeInterval: 0.5)
        }

        // Rename, a kept clone, and delete, which leaves nothing behind.
        #expect(try session.run(["rename", "sim", "phone"]).status == 0)
        #expect(try session.run(["clone", "phone", "copy"]).status == 0)
        #expect(try session.run(["start", "copy"]).status == 0)
        #expect(try session.run(["delete", "copy", "--yes"]).status != 0, "running")
        #expect(try session.run(["delete", "copy", "--force"]).text.contains("Deleted copy"))
        #expect(try session.run(["delete", "phone", "--yes"]).status == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: vms.path).filter { $0.hasSuffix(".hobovm") }.isEmpty)
        #expect(try simulatorAppIsRunning() == openBefore, "Simulator.app was opened")
    }
}
