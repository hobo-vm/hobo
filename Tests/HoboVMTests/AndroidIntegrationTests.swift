import Foundation
import HoboControl
@testable import HoboCore
import Testing

/// A real Android emulator through the built `hobo`: made from a recipe, started and stopped under
/// launchd, files copied in and out, an app installed and launched, the screen read and driven, an
/// ephemeral clone with what its source holds, a hobo process killed outright, and the verbs an
/// emulator refuses. It needs the Android SDK's emulator, platform-tools and a system image,
/// and no entitlement. `HOBO_ANDROID_EMULATOR=` set empty leaves it out; a Mac with no system
/// image fails it rather than skip it. Emulators go to a temp `HOBO_VMS`, as in
/// `HoboVMIntegrationTests`, run headless, and are never on the user's own adb.
@Suite(.enabled(if: integrationEnabled && environment["HOBO_ANDROID_EMULATOR"] != ""), .serialized, .oneGuestAtATime)
struct AndroidIntegrationTests {
    @Test(.timeLimit(.minutes(20)))
    func androidEmulator() throws {
        let hobo = try #require(environment["HOBO_BIN"], "run via make integration-test")
        let work = FileManager.default.temporaryDirectory.appending(path: "hobo-android-\(UUID().uuidString.prefix(8))")
        let vms = work.appending(path: "vms")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let session = WindowsSession(hobo: hobo, directory: work, vms: vms)
        // Never leave an emulator running: delete ends whatever the bundle's device has.
        defer {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: vms.path)) ?? [] where name.hasSuffix(".hobovm") {
                _ = try? session.run(["delete", String(name.dropLast(".hobovm".count)), "--force"])
            }
        }
        func succeed(_ arguments: String...) throws -> String {
            let result = try session.run(arguments)
            try #require(result.status == 0, "hobo \(arguments.joined(separator: " ")): \(result)")
            return result.text
        }
        func sh(_ name: String, _ script: String) throws -> String { try succeed("exec", name, "--", "sh", "-c", script) }

        // A recipe from init, naming an image the SDK has.
        #expect(try succeed("images", "--os", "android").contains(#/\n\d+\S*\s+\d+\s+\w+/#))
        try #require(try session.run(["init", "--os", "android"]).status == 0, "init needs an installed Android system image")
        _ = try succeed("validate")
        _ = try succeed("create", "droid")
        let config = try VMConfig.load(from: vms.appending(path: "droid.hobovm/config.json"))
        #expect(config.os == .android && config.android?.device == "Pixel 9", "\(config)")
        let source = try #require(AndroidAVD(in: vms.appending(path: "droid.hobovm")))
        #expect(AndroidProcess.running(source.id).isEmpty, "create shuts down what it boots")
        #expect(try succeed("list").contains(#/droid\s+stopped\s+Android /#))
        #expect(try session.run(["exec", "droid", "--", "true"]).status == 125, "stopped")

        #expect(try succeed("start", "droid").contains(#/droid is running \(adb connect 127\.0\.0\.1:\d+\)/#))
        #expect(try succeed("start", "droid").contains("already running"))

        // exec: arguments as given, the exit status, and a time limit that ends what it ran.
        #expect(try succeed("exec", "droid", "--", "echo", "a  b", "c'd", "$HOME") == "a  b c'd $HOME\n")
        #expect(try session.run(["exec", "droid", "--", "sh", "-c", "exit 7"]).status == 7)
        #expect(try session.run(["exec", "droid", "--timeout", "1s", "--", "sh", "-c", "sleep 987; true"]).status == 124)
        Thread.sleep(forTimeInterval: 1)
        #expect(try !sh("droid", "ps -A -o ARGS").contains("sleep 987"))

        // Files, to the home and to shared storage, which is ready as soon as start returns.
        try FileManager.default.createDirectory(at: work.appending(path: "tree/in ner"), withIntermediateDirectories: true)
        try Data("it's here\n".utf8).write(to: work.appending(path: "tree/in ner/file"))
        for home in ["/sdcard", "~"] {
            _ = try succeed("cp", "tree", "droid:\(home)/")
            _ = try succeed("cp", "droid:\(home)/tree", "back")
            #expect(try String(contentsOf: work.appending(path: "back/in ner/file"), encoding: .utf8) == "it's here\n")
            try FileManager.default.removeItem(at: work.appending(path: "back"))
            _ = try succeed("rm", "droid:\(home)/tree")
            #expect(try session.run(["rm", "droid:\(home)/tree"]).status != 0, "already gone")
        }

        // An app: one the image has, its APK copied out and installed again. It is the clock, which is
        // Google's in a google_apis image and Android's own in a default one.
        let packages = try sh("droid", "pm list packages deskclock").split(separator: "\n").map { $0.dropFirst("package:".count) }
        let clock = try #require(
            ["com.google.android.deskclock", "com.android.deskclock"].first { packages.contains($0[...]) },
            "the image has no clock app: \(packages)")
        let apk = try sh("droid", "pm path \(clock)").split(separator: "\n")[0].dropFirst("package:".count)
        _ = try succeed("cp", "droid:\(apk)", "clock.apk")
        #expect(try succeed("app", "install", "droid", "clock.apk") == "Installed clock.apk in droid\n")
        #expect(try session.run(["app", "install", "droid", "tree"]).status != 0, "not an APK")
        #expect(try session.run(["app", "launch", "droid", "com.example.none"]).status != 0)
        let launch = try JSONDecoder().decode(AppLaunch.self, from: Data(try succeed("app", "launch", "droid", clock, "--json").utf8))
        #expect(try sh("droid", "pidof \(clock)") == "\(launch.pid)\n" && launch.stdout == nil)
        _ = try succeed("app", "terminate", "droid", clock)
        #expect(try session.run(["exec", "droid", "--", "pidof", clock]).status == 1)

        try driveTheUI(succeed, work: work)

        for refused in [
            ["ssh", "droid"], ["ip", "droid"], ["suspend", "droid"], ["view", "droid"], ["ui", "droid", "hover", "10,10"],
            ["snapshot", "save", "droid", "a"], ["set", "droid", "--disk", "20GB"], ["exec", "droid", "--gui", "--", "true"],
            ["provision", "droid"], ["clone", "droid", "copy"], ["app", "launch", "droid", clock, "--env", "A=1"],
        ] {
            #expect(try session.run(refused).status != 0, "\(refused)")
        }
        #expect(try succeed("list").contains(#/droid\s+running\s/#), "none of them stopped it")

        // What was written last is kept by a stop straight after it.
        _ = try sh("droid", "echo kept > /sdcard/note; settings put global hobo_mark 41")
        #expect(try succeed("stop", "droid").contains("Stopped droid"))
        #expect(AndroidProcess.running(source.id).isEmpty)
        func expectKept(_ name: String) throws {
            #expect(try sh(name, "cat /sdcard/note; settings get global hobo_mark") == "kept\n41\n", "\(name)")
        }

        // An ephemeral clone has what its source held, changes none of it, and goes when it stops.
        let run = try succeed("start", "droid", "--ephemeral")
        let clone = String(try #require(run.firstMatch(of: #/(droid-[0-9a-f]{4}) is running/#)?.1, "\(run)"))
        let cloneID = try #require(AndroidAVD(in: vms.appending(path: "\(clone).hobovm"))).id
        #expect(cloneID != source.id)
        try expectKept(clone)
        _ = try sh(clone, "echo changed > /sdcard/note")
        // The source runs beside it, on ports of its own.
        _ = try succeed("start", "droid")
        try expectKept("droid")
        #expect(try succeed("stop", clone).contains("Stopped and deleted \(clone)"))
        #expect(!FileManager.default.fileExists(atPath: vms.appending(path: "\(clone).hobovm").path))
        #expect(AndroidProcess.running(cloneID).isEmpty)

        // hobo's process killed outright leaves the emulator running, and stop still ends it.
        let answer = try ControlClient.send(.status, to: VMStore(directory: vms).job(for: "droid").socket)
        guard case .status(let status) = answer else {
            Issue.record("\(answer)")
            return
        }
        let pid = status.pid
        #expect(kill(pid, SIGKILL) == 0)
        Thread.sleep(forTimeInterval: 1)
        #expect(!AndroidProcess.running(source.id).isEmpty, "the emulator outlives it")
        _ = try session.run(["stop", "droid"])
        #expect(AndroidProcess.running(source.id).isEmpty)

        // A stop during the boot ends it all. adb's client starts a server of its own when it finds
        // none, so one asked of an emulator just gone must not be left on the emulator's port.
        let starting = try session.start(["start", "droid"])
        let deadline = ContinuousClock.now + .seconds(30)
        while AndroidProcess.running(source.id).count < 2 {
            try #require(ContinuousClock.now < deadline, "the emulator's processes start")
            Thread.sleep(forTimeInterval: 0.2)
        }
        let ports = try #require(AndroidProcess.running(source.id).compactMap(\.ports).first)
        Thread.sleep(forTimeInterval: 2)
        #expect(try succeed("stop", "droid").contains("Stopped droid"))
        starting.waitUntilExit()
        #expect(starting.terminationStatus != 0 && AndroidProcess.running(source.id).isEmpty)
        Thread.sleep(forTimeInterval: 1)
        #expect(!Adb(executable: URL(filePath: "/usr/bin/false"), ports: ports).serverAnswers(), "an adb server was left running")

        // Renamed, it boots from where it now is; deleted while running, it leaves nothing.
        _ = try succeed("rename", "droid", "phone")
        _ = try succeed("start", "phone")
        try expectKept("phone")
        #expect(try session.run(["delete", "phone", "--yes"]).status != 0, "running")
        _ = try succeed("delete", "phone", "--force")
        #expect(AndroidProcess.running(source.id).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: vms.path).filter { $0.hasSuffix(".hobovm") }.isEmpty)
    }

    /// `hobo ui` on the running emulator `droid`, through Settings, which every image has: the tree,
    /// taps, typing as keys and pasted, the keyboard, turning, a scroll, buttons and screenshots.
    private func driveTheUI(_ succeed: (String...) throws -> String, work: URL) throws {
        _ = try succeed("app", "launch", "droid", "com.android.settings")
        // Straight after a launch: the app is in front by the time hobo ui looks.
        #expect(try succeed("ui", "droid", "snapshot").hasPrefix("app Settings (com.android.settings) pid"))
        _ = try succeed("ui", "droid", "wait", "--text", "Network & internet")
        #expect(try succeed("ui", "droid", "click", "--text", "Network & internet").hasPrefix("tapped text"))
        _ = try succeed("ui", "droid", "wait", "--text", "Internet")
        #expect(try succeed("ui", "droid", "button", "back") == "pressed back\n")
        _ = try succeed("ui", "droid", "wait", "--text", "Search Settings")
        _ = try succeed("ui", "droid", "click", "--text", "Search Settings")
        // "Search settings" in a google_apis image, "Search…" in a default one. Google's is an app of
        // its own, slow to open the first time.
        _ = try succeed("ui", "droid", "wait", "--text", "Search", "--role", "textbox", "--timeout", "60")
        _ = try succeed("ui", "droid", "type", "wifi it's")
        _ = try succeed("ui", "droid", "wait", "--text", "wifi it's", "--role", "textbox")
        _ = try succeed("ui", "droid", "type", "--replace", "東京 Tokyo")
        _ = try succeed("ui", "droid", "wait", "--text", "東京 Tokyo", "--role", "textbox")
        #expect(try succeed("ui", "droid", "keyboard", "show").contains("now shows"))
        #expect(try succeed("ui", "droid", "keyboard", "hide").contains("hidden"))

        _ = try succeed("app", "launch", "droid", "com.android.settings")
        _ = try succeed("ui", "droid", "wait", "--text", "Network & internet")
        _ = try succeed("ui", "droid", "scroll", "500,1500", "down", "6")
        _ = try succeed("ui", "droid", "wait", "--gone", "--text", "Network & internet")

        func size(of file: URL) throws -> (width: Int, height: Int) {
            let png = try Data(contentsOf: file)
            try #require(png.starts(with: GuestScreenshot.pngSignature) && png.count > 24)
            func number(at offset: Int) -> Int { png[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) } }
            return (number(at: 16), number(at: 20))
        }
        let shot = work.appending(path: "shot.png")
        for (orientation, isWide) in [("landscape-left", true), ("portrait", false)] {
            #expect(try succeed("ui", "droid", "rotate", orientation) == "turned to \(orientation)\n")
            _ = try succeed("screenshot", "droid", "-o", shot.path)
            let size = try size(of: shot)
            #expect((size.width > size.height) == isWide, "\(orientation): \(size)")
        }
        #expect(try succeed("ui", "droid", "button", "home") == "pressed home\n")
    }
}
