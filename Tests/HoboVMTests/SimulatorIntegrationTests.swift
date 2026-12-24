import Foundation
import HoboControl
import HoboCore
import Testing

/// A real iOS simulator through the built `hobo`: made from a recipe, started and stopped under
/// launchd, an app installed and launched in it, a screenshot, its window, an ephemeral clone (a new
/// device of its kind), a rename that leaves its old path alone, and
/// the verbs a simulator refuses. It needs Xcode with an iOS runtime, and no entitlement, so the signed build
/// `make integration-test` passes is more than it needs. `HOBO_IOS_SIMULATOR=` set empty leaves it
/// out; a Mac with no iOS runtime fails it rather than skip it. Simulators go to a temp `HOBO_VMS`,
/// as in `HoboVMIntegrationTests`, and Simulator.app must never open: hobo draws a simulator's
/// window itself, and opens it here behind every other window without activating.
@Suite(.enabled(if: integrationEnabled && environment["HOBO_IOS_SIMULATOR"] != ""), .serialized, .oneGuestAtATime)
struct SimulatorIntegrationTests {
    /// A command-line program in an app bundle: all a simulator needs to install and launch it.
    /// It stays up a moment, since the simulator may start an app that exits at once a second time,
    /// and so print its output twice; with `--quick` it is such an app (#118).
    /// With `--ui` it is a SwiftUI app instead, whose sheet's navigation bar has Cancel and Done,
    /// which VoiceOver's view of the tree leaves out (#77).
    static let probeSource = """
        import SwiftUI

        struct SheetApp: App {
            var body: some Scene { WindowGroup { Opener() } }
        }

        struct Opener: View {
            @State var open = false
            var body: some View {
                Button("Open sheet") { open = true }
                    .sheet(isPresented: $open) {
                        NavigationStack {
                            Text("In the sheet").navigationTitle("Sheet").toolbar {
                                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { open = false } }
                                ToolbarItem(placement: .confirmationAction) { Button("Done") { open = false } }
                            }
                        }
                    }
            }
        }

        @main enum Probe {
            static func main() {
                if CommandLine.arguments.contains("--ui") { return SheetApp.main() }
                setvbuf(stdout, nil, _IONBF, 0)
                print("probe: GREETING=\\(ProcessInfo.processInfo.environment["GREETING"] ?? "unset") args=\\(Array(CommandLine.arguments.dropFirst()))")
                FileHandle.standardError.write(Data("probe on stderr\\n".utf8))
                if CommandLine.arguments.contains("--stay") { sleep(600) }
                if !CommandLine.arguments.contains("--quick") { sleep(2) }
            }
        }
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
        <key>UILaunchScreen</key><dict/>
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
        swiftc.arguments = ["-sdk", "iphonesimulator", "swiftc", "-parse-as-library", "-target", "arm64-apple-ios17.0-simulator", source.path, "-o", app.appending(path: "Probe").path]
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

    /// Suspends the `simctl` that boots the device of the simulator process `owner`, its only child
    /// then, and returns its process ID. The caller resumes it with SIGCONT.
    private func holdBoot(of owner: Int32) throws -> Int32 {
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            var child: pid_t = 0
            if proc_listchildpids(owner, &child, Int32(MemoryLayout<pid_t>.size)) > 0, child > 0, kill(child, SIGSTOP) == 0 {
                // A process that has just exited takes the signal too, but never becomes suspended.
                var info = proc_bsdinfo()
                let size = Int32(MemoryLayout<proc_bsdinfo>.size)
                while proc_pidinfo(child, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_status != UInt32(SZOMB) {
                    if info.pbi_status == UInt32(SSTOP) { return child }
                    usleep(1000)
                }
            }
            usleep(1000)
        }
        throw BootNotHeld()
    }

    private struct BootNotHeld: Error, CustomStringConvertible {
        var description: String { "found no simctl booting the device to suspend: the boot was over first, or never began" }
    }

    /// `hobo ui` on the running simulator `sim` (#61), through the apps every simulator has, each
    /// part of the private frameworks it rests on: the tree, taps, typing (as keys, accents by
    /// Option's dead keys, and pasted), keys, a scroll, the on-screen keyboard, turning, a long press,
    /// the Home and lock buttons, screenshots of an app and an element, and the probe app's sheet.
    private func driveTheUI(_ session: WindowsSession, work: URL) throws {
        // Reported at the step that called it: several wait for the same thing.
        func ui(_ arguments: String..., at step: SourceLocation = #_sourceLocation) throws -> String {
            let result = try session.run(["ui", "sim"] + arguments)
            try #require(result.status == 0, "hobo ui \(arguments.joined(separator: " ")): \(result.text)", sourceLocation: step)
            return result.text
        }
        func generalY() throws -> Int {
            let line = try #require(try ui("snapshot").split(separator: "\n").first { $0.contains("#com.apple.settings.general ") })
            return Int(try #require(line.firstMatch(of: #/\((-?\d+),(-?\d+) /#)?.2))!
        }

        // Seconds for an app just launched to draw: Settings takes 6 to 8 on a Mac with a load of 150 (hobo-3ar).
        let drawn = "30"

        #expect(try session.run(["app", "launch", "sim", "com.apple.Preferences"]).status == 0)
        _ = try ui("wait", "--app", "com.apple.Preferences")
        // In front is not yet drawn: on a busy Mac the list comes after the app's window.
        _ = try ui("wait", "--text", "General", "--role", "button", "--timeout", drawn)
        let snapshot = try ui("snapshot")
        #expect(snapshot.hasPrefix("app Settings (com.apple.Preferences) pid") && snapshot.contains("scale 3"), "\(snapshot)")
        #expect(snapshot.contains(/button "General" \[e\d+\] #com.apple.settings.general/), "\(snapshot)")

        // A tap, by text; back by the button the app shows.
        #expect(try ui("click", "--text", "General").hasPrefix("tapped button \"General\""))
        _ = try ui("wait", "--text", "About")
        _ = try ui("click", "--role", "button", "--text", "Settings")
        _ = try ui("wait", "--text", "General", "--role", "button")

        // Typing: keys, accents as Option's dead keys, and what has no keys pasted whole. Each step
        // waits for the field: going back shows the list before it, and on a new simulator the first
        // search takes the field out of the tree for a moment (#71). Its placeholder is its value.
        _ = try ui("wait", "--text", "Search", "--role", "searchbox")
        let field = String(try #require(try ui("snapshot", "--role", "searchbox").firstMatch(of: /\[(e\d+)\]/)?.1))
        let typed = try ui("type", "--into", field, "Café Zürich")
        #expect(typed.hasPrefix("typed 11 characters into searchbox") && !typed.contains("pasting"), "\(typed)")
        _ = try ui("wait", "--text", "Café Zürich", "--role", "searchbox")
        #expect(try ui("snapshot", "--role", "searchbox").contains("= \"Café Zürich\""))
        #expect(try ui("type", "--replace", "東京 Tokyo").contains("by pasting it, as \"東\", \"京\" have no keys"))
        _ = try ui("wait", "--text", "東京 Tokyo", "--role", "searchbox")
        #expect(try ui("snapshot", "--role", "searchbox").contains("= \"東京 Tokyo\""))
        #expect(try ui("key", "cmd+a").contains("with the focus on searchbox"))
        _ = try ui("key", "delete")
        _ = try ui("wait", "--gone", "--text", "Tokyo", "--role", "searchbox")
        #expect(!(try ui("snapshot", "--role", "searchbox").contains("Tokyo")))
        #expect(try ui("keyboard", "show").contains("now shows"))
        #expect(try ui("keyboard", "hide").contains("hidden"))
        _ = try ui("key", "escape")
        _ = try ui("click", "--role", "button", "--text", "close")

        // A scroll moves the list the way a Mac's does: down shows what's below.
        _ = try ui("wait", "--text", "General", "--role", "button")
        let before = try generalY()
        _ = try ui("scroll", "600,2000", "down", "4")
        let scrolled = ContinuousClock.now + .seconds(10)
        while try generalY() >= before - 200, ContinuousClock.now < scrolled { Thread.sleep(forTimeInterval: 0.2) }
        #expect(try generalY() < before - 200, "the list moved up")

        // Screenshots of the app, and of one element by its ref.
        let row = String(try #require(try ui("snapshot").firstMatch(of: /button "Accessibility" \[(e\d+)\]/)?.1))
        let element = work.appending(path: "element.png")
        #expect(try session.run(["screenshot", "sim", "--ref", row, "-o", element.path]).status == 0)
        let whole = work.appending(path: "app.png")
        #expect(try session.run(["screenshot", "sim", "--app", "Settings", "-o", whole.path]).status == 0)
        #expect(try Data(contentsOf: element).count < (try Data(contentsOf: whole)).count)

        // Turned, Safari shows landscape frames, and a tap lands where they say, both ways round.
        #expect(try session.run(["app", "launch", "sim", "com.apple.mobilesafari"]).status == 0)
        _ = try ui("wait", "--text", "Tabs", "--role", "button", "--timeout", drawn)
        for orientation in ["landscape-right", "landscape-left"] {
            #expect(try ui("rotate", orientation) == "turned to \(orientation)\n")
            _ = try ui("click", "--role", "button", "--text", "Tabs")
            _ = try ui("wait", "--role", "tab", "--text", "Start Page")
            _ = try ui("click", "--role", "tab", "--text", "Start Page")
            _ = try ui("wait", "--text", "Tabs", "--role", "button")
        }
        _ = try ui("rotate", "portrait")

        // A long press on the home screen opens an app's menu.
        for app in ["com.apple.mobilesafari", "com.apple.Preferences"] { _ = try session.run(["app", "terminate", "sim", app]) }
        _ = try ui("wait", "--text", "Photos", "--role", "button")
        #expect(try ui("click", "--hold", "1.5", "--role", "button", "--text", "Photos").hasPrefix("long-pressed button \"Photos\""))
        _ = try ui("wait", "--text", "Small widget")
        _ = try ui("key", "escape")

        // Home leaves an app for the home screen, and twice shows the app switcher with its card;
        // lock locks the device, and Home unlocks it once lock has woken it.
        #expect(try session.run(["app", "launch", "sim", "com.apple.Preferences"]).status == 0)
        _ = try ui("wait", "--text", "General", "--role", "button", "--timeout", drawn)
        #expect(try ui("button", "home") == "pressed home\n")
        _ = try ui("wait", "--text", "Photos", "--role", "button")
        #expect(try ui("button", "home", "--count", "2") == "pressed home twice\n")
        _ = try ui("wait", "--text", "Settings", "--role", "genericelement")
        _ = try ui("button", "home")
        _ = try ui("wait", "--text", "Photos", "--role", "button")
        _ = try ui("button", "lock")
        _ = try ui("wait", "--gone", "--text", "Photos", "--role", "button")
        _ = try ui("button", "lock")
        _ = try ui("button", "home")
        _ = try ui("wait", "--text", "Photos", "--role", "button")
        // Back to back too: iOS ignores a press while it is going to sleep, so button lock waits for that (hobo-3ar).
        _ = try ui("button", "lock")
        _ = try ui("button", "lock")
        _ = try ui("button", "home")
        _ = try ui("wait", "--text", "Photos", "--role", "button")

        // A sheet's navigation bar shows its buttons, which VoiceOver's view of the tree leaves out (#77).
        #expect(try session.run(["app", "launch", "sim", "app.hobo.probe", "--", "--ui"]).status == 0)
        // In front before SwiftUI has drawn its button.
        _ = try ui("wait", "--text", "Open sheet", "--role", "button", "--timeout", drawn)
        _ = try ui("click", "--text", "Open sheet")
        _ = try ui("wait", "--text", "Done", "--role", "button")
        let sheet = try ui("snapshot")
        #expect(sheet.contains(/button "Cancel" \[e\d+\]/) && sheet.contains(/heading "Sheet" \[e\d+\]/), "\(sheet)")
        _ = try ui("click", "--text", "Cancel", "--role", "button")
        _ = try ui("wait", "--gone", "--text", "Done", "--role", "button")
        _ = try session.run(["app", "terminate", "sim", "app.hobo.probe"])
    }

    @Test(.timeLimit(.minutes(20)))
    func iOSSimulator() throws {
        let hobo = try #require(environment["HOBO_BIN"], "run via make integration-test")
        // Short: a booted simulator's sockets are under its bundle, and socket paths are capped.
        // scripts/stop-test-vms.sh knows a killed run's simulator by this folder: /tmp/hobo-*.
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
        // Its device set lives beside the bundles, where it stays for as long as the simulator does.
        let deviceSet = vms.appending(path: "\(VMStore.simulatorSets)/\(device.set)")
        #expect(FileManager.default.fileExists(atPath: deviceSet.appending(path: device.udid).path))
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
        // hobo's own failure has a status of its own, in text and in JSON.
        #expect(try session.run(["exec", "nosuch", "--", "true"]).status == 125)
        let failed = try session.run(["exec", "nosuch", "--json", "--", "true"])
        #expect(failed.status == 125)
        #expect(try JSONDecoder().decode([String: String].self, from: failed.data).keys.contains("error"))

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
        let stdout = try #require(launch.stdout), stderr = try #require(launch.stderr)
        #expect(stdout.hasPrefix(deviceSet.appending(path: "\(device.udid)/data/").path))
        func eventually(_ what: String, _ condition: () throws -> Bool) throws {
            let deadline = ContinuousClock.now + .seconds(30)
            while try !condition() {
                try #require(ContinuousClock.now < deadline, "\(what)")
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
        try eventually("the app's output reaches its files") {
            (try? String(contentsOfFile: stdout, encoding: .utf8)) == "probe: GREETING=hi there args=[\"--stay\", \"x y\"]\n"
                && (try? String(contentsOfFile: stderr, encoding: .utf8)) == "probe on stderr\n"
        }
        #expect(kill(launch.pid, 0) == 0, "--stay keeps it running")
        #expect(try session.run(["app", "terminate", "sim", "app.hobo.probe"]).status == 0)
        try eventually("terminate ends the app") { kill(launch.pid, 0) != 0 }
        #expect(try session.run(["app", "terminate", "sim", "app.hobo.probe"]).status == 0, "one that isn't running is fine")
        let waited = try session.run(["app", "launch", "sim", "app.hobo.probe", "--wait", "--env", "GREETING=again"])
        #expect(waited.status == 0 && waited.text == "probe: GREETING=again args=[]\n", "\(waited.text)")
        // One that exits at once may be gone before the simulator reports its launch: still a run.
        for _ in 1...5 {
            let quick = try session.run(["app", "launch", "sim", "app.hobo.probe", "--wait", "--", "--quick"])
            #expect(quick.status == 0 && quick.text.contains("args=[\"--quick\"]\n"), "\(quick.text)")
        }

        try driveTheUI(session, work: work)

        // What a simulator has no counterpart for refuses it, running as stopped.
        for refused in [
            ["ssh", "sim"], ["ip", "sim"], ["suspend", "sim"], ["cp", "Hobo.toml", "sim:/tmp/"], ["rm", "sim:/tmp/x"],
            ["ui", "sim", "hover", "10,10"], ["ui", "sim", "menu", "File"], ["snapshot", "save", "sim", "a"], ["set", "sim", "--cpus", "2"],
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

        #expect(try session.run(["stop", "sim"]).text.contains("Stopped sim"))
        #expect(try session.run(["list"]).text.contains(/sim\s+stopped\s/))
        #expect(try session.run(["start", "sim"]).status == 0)

        // A simulator's clone is a new device of its type and runtime, made while it runs: a device
        // made from another's files writes into that one's on every boot. It has none of the
        // source's apps or settings, takes the app under test as any simulator does, and, being
        // ephemeral, goes with its device set when it stops.
        let run = try session.run(["start", "sim", "--ephemeral"])
        #expect(run.text.contains("a new sim simulator without its apps or settings"), "\(run.text)")
        let clone = String(try #require(run.text.firstMatch(of: /(sim-[0-9a-f]{4}) is running/)?.1, "\(run.text)"))
        let cloneDevice = try #require(try VMConfig.load(from: vms.appending(path: "\(clone).hobovm/config.json")).simulator)
        #expect(cloneDevice.udid != device.udid && cloneDevice.set != device.set && cloneDevice.device == device.device)
        #expect(try session.run(["list"]).text.contains(try Regex("\(clone)\\s+running, ephemeral")))
        #expect(try session.run(["exec", clone, "--", "defaults", "read", "app.hobo.test", "answer"]).status != 0, "nothing the source was given")
        #expect(try session.run(["app", "launch", clone, "app.hobo.probe"]).status != 0, "nor its app")
        #expect(try session.run(["app", "install", clone, app.path]).status == 0)
        #expect(try session.run(["app", "launch", clone, "app.hobo.probe", "--wait"]).text.contains("GREETING=unset"))
        #expect(try session.run(["stop", clone]).text.contains("Stopped and deleted \(clone)"))
        #expect(!FileManager.default.fileExists(atPath: vms.appending(path: "\(clone).hobovm").path))
        #expect(!FileManager.default.fileExists(atPath: vms.appending(path: "\(VMStore.simulatorSets)/\(cloneDevice.set)").path))
        #expect(try session.run(["exec", "sim", "--", "defaults", "read", "app.hobo.test", "answer"]).text == "42\n", "the source is still running")

        // A simulator shut down from outside hobo ends its run.
        let shutdown = Process()
        shutdown.executableURL = URL(filePath: "/usr/bin/xcrun")
        shutdown.arguments = ["simctl", "--set", deviceSet.path, "shutdown", device.udid]
        try shutdown.run()
        shutdown.waitUntilExit()
        try eventually("hobo notices the shutdown") { try session.run(["list"]).text.contains(/sim\s+stopped\s/) }

        // A stop while the device is still booting waits for the boot and then shuts it down, so
        // none is left booted with no process. A booted device boots again in about a second, so
        // the boot is held: to hobo it lasts until its `simctl` exits, which one suspended can't.
        let starting = try session.start(["start", "sim"])
        try eventually("the simulator's process opens its socket") { FileManager.default.fileExists(atPath: socket.path) }
        let boot = try holdBoot(of: try ControlClient.status(at: socket).pid)
        defer { kill(boot, SIGCONT) }
        let stopping = try session.start(["stop", "sim"])
        try eventually("the stop reaches the simulator's process") { try ControlClient.status(at: socket).state == .stopping }
        Thread.sleep(forTimeInterval: 2)
        #expect(stopping.isRunning, "the stop didn't wait for the boot")
        #expect(try ControlClient.status(at: socket).state == .stopping, "the simulator's process waits for the boot")
        kill(boot, SIGCONT)
        stopping.waitUntilExit()
        #expect(stopping.terminationStatus == 0)
        starting.waitUntilExit()
        #expect(starting.terminationStatus != 0, "a start whose simulator was stopped during the boot fails")
        #expect(try session.run(["list"]).text.contains(/sim\s+stopped\s/))
        // A `simctl` boot outlives the process that ran it, so the device has to stay off.
        let stillOff = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < stillOff {
            let state = try Simctl.system.state(of: device.udid, in: deviceSet)
            try #require(state == .shutdown, "a device with no process to shut it down is \(String(describing: state))")
            Thread.sleep(forTimeInterval: 0.5)
        }

        // Rename, a kept clone, and delete, which leaves nothing behind. A device writes to the path
        // it was first booted at on every boot, so a rename moves only the bundle, and booting the
        // renamed simulator leaves its old name free (#80).
        #expect(try session.run(["rename", "sim", "phone"]).status == 0)
        #expect(try session.run(["start", "phone"]).status == 0)
        #expect(try session.run(["exec", "phone", "--", "defaults", "read", "app.hobo.test", "answer"]).text == "42\n", "the same device")
        #expect(try session.run(["stop", "phone"]).status == 0)
        #expect(!FileManager.default.fileExists(atPath: vms.appending(path: "sim.hobovm").path))
        #expect(try session.run(["clone", "phone", "copy"]).status == 0)
        #expect(try session.run(["start", "copy"]).status == 0)
        #expect(try session.run(["delete", "copy", "--yes"]).status != 0, "running")
        #expect(try session.run(["delete", "copy", "--force"]).text.contains("Deleted copy"))
        #expect(try session.run(["delete", "phone", "--yes"]).status == 0)
        let left = try FileManager.default.contentsOfDirectory(atPath: vms.path).filter { $0.hasSuffix(".hobovm") }
            + ((try? FileManager.default.contentsOfDirectory(atPath: vms.appending(path: VMStore.simulatorSets).path)) ?? [])
        let listed = try session.run(["list"]).text
        #expect(left.isEmpty, "left behind: \(left), \(listed)")
        #expect(try simulatorAppIsRunning() == openBefore, "Simulator.app was opened")
    }
}
