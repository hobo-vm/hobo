import Foundation
import HoboControl
import HoboCore
import Testing

/// The guest OSes whose from-scratch builds run: HOBO_OS_BUILDS names them, separated by spaces
/// (`macos linux windows`). Only `make build-test` sets it, so the normal run has none of them.
private let osBuilds = integrationEnabled ? (environment["HOBO_OS_BUILDS"] ?? "").split(separator: " ") : []

/// A real `hobo create` of each guest OS, and what create made of it. These take longer than
/// everything else together and test only create, so they run nightly and for a change to what a
/// build depends on (CONTRIBUTING.md, "The build tests"), with `make build-test`. Everything that
/// doesn't depend on the build runs on clones of the kept VMs. A test that builds an OS from
/// scratch belongs here: the other suites run every time.
@Suite(.enabled(if: integrationEnabled && !osBuilds.isEmpty), .serialized, .oneGuestAtATime)
struct OSBuildTests: DrivesHobo {
    /// Creates a macOS VM from the latest IPSW. The recipe's step asserts the guest conventions and a
    /// GUI session from inside the guest, so a VM that builds has them. It enables `[gui_testing]`:
    /// create checks its grants, and the test checks them again on a later boot, and that a capture
    /// then raises no approval dialog. Everything that doesn't depend on the build runs on a clone of the kept VM
    /// (`macOSGuest`). VMs go to a temp `HOBO_VMS`, whose store hash keeps their launchd jobs apart
    /// from real ones; the IPSW goes through the real image index, so it downloads only once.
    @Test(.enabled(if: osBuilds.contains("macos")), .timeLimit(.minutes(120)))
    func macOSBuild() throws {
        let hobo = try #require(environment["HOBO_BIN"], "run via make build-test")
        let work = FileManager.default.temporaryDirectory.appending(path: "hobo-create-\(UUID().uuidString)")
        let vms = work.appending(path: "vms")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let env = ["HOBO_VMS": vms.path]

        let recipe = work.appending(path: "Hobo.toml")
        try """
        memory = "4GB"
        disk = "64GB"

        [source]
        ipsw = "latest"

        [[provision]]
        type = "shell"
        privileged = false
        inline = '''
        set -eu
        sudo -n true
        grep -q 'hobo insecure public key' ~/.ssh/authorized_keys
        test "$(pmset -g | awk '$1 == "sleep" { print $2 }')" = 0
        # For any host, which a clone keeps: its own identifier would lose a -currentHost one.
        test "$(defaults read com.apple.screensaver idleTime)" = 0
        mdutil -s / | grep -q 'Indexing disabled'
        launchctl print gui/$(id -u) >/dev/null
        '''

        [gui_testing]
        enabled = true
        """.write(to: recipe, atomically: true, encoding: .utf8)

        try #require(try run(hobo, ["create", "itest", recipe.path], in: work, environment: env) == 0)

        let config = try VMConfig.load(from: vms.appending(path: "itest.hobovm/config.json"))
        #expect(config.os == .macOS)
        #expect(config.guestOSVersion.hasPrefix("27."))
        #expect(config.disk == 64 << 30)
        #expect(!config.macAddress.isEmpty)
        #expect(try output(hobo, ["list"], environment: env).contains(/itest\s+stopped\s+macOS 27\./))

        // Never leak a running VM: only 2 macOS guests fit on a host.
        defer { _ = try? run(hobo, ["stop", "--force", "itest"], in: work, environment: env) }
        let started = try output(hobo, ["start", "itest"], environment: env)
        #expect(started.contains(/itest is running \(\d+\.\d+\.\d+\.\d+\)/), "\(started)")
        #expect(try run(hobo, ["exec", "itest", "--", "zsh", "-c", GUITestingGrants.checkCommand], in: work, environment: env) == 0)

        // Create seeded the approval, so a capture raises no dialog. replayd logs its decision at the
        // capture; finding the check it ran means this isn't passing on a log that says nothing.
        #expect(try run(hobo, ["exec", "itest", "--gui", "--", "open", "-a", "TextEdit"], in: work, environment: env) == 0)
        #expect(try run(hobo, ["screenshot", "itest", "-o", work.appending(path: "shot.png").path], in: work, environment: env) == 0)
        let replayd = try output(hobo, ["exec", "itest", "--", "/usr/bin/log", "show", "--last", "10m", "--predicate", #"process == "replayd""#, "--style", "compact"], environment: env)
        #expect(replayd.contains("requireAlertWithCanonicalBundleID"), "replayd's log has changed wording")
        #expect(!replayd.contains("userAcknowledgementAlert"), "the approval dialog was raised")

        #expect(try output(hobo, ["stop", "itest"], environment: env).contains("Stopped itest"))
        #expect(try run(hobo, ["delete", "itest", "--yes"], in: work, environment: env) == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: vms.path).isEmpty)
    }

    /// Creates an Ubuntu server VM from the recipe `init --os linux --server` pins (the newest LTS),
    /// and checks what create made of it: the conventions cloud-init applied, which the recipe's step
    /// asserts from inside the guest, cloud-init off since, the root filesystem grown to the recipe's
    /// disk, and no desktop. Everything else runs on a clone of the kept VM (`linuxGuest`).
    @Test(.enabled(if: osBuilds.contains("linux")), .timeLimit(.minutes(30)))
    func linuxBuild() throws {
        let hobo = try #require(environment["HOBO_BIN"], "run via make build-test")
        let work = FileManager.default.temporaryDirectory.appending(path: "hobo-linux-\(UUID().uuidString)")
        let vms = work.appending(path: "vms")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let env = ["HOBO_VMS": vms.path]

        // --server: installing the desktop takes many minutes, and linuxDesktopBuild does it.
        #expect(try run(hobo, ["init", "--os", "linux", "--server"], in: work) == 0)
        let recipe = work.appending(path: "Hobo.toml")
        let pinned = try String(contentsOf: recipe, encoding: .utf8)
        try (pinned + """

        [[provision]]
        type = "shell"
        privileged = false
        inline = '''
        set -eu
        sudo -n true
        grep -q 'hobo insecure public key' ~/.ssh/authorized_keys
        test "$(hostname)" = litest
        '''
        """).write(to: recipe, atomically: true, encoding: .utf8)
        #expect(try output(hobo, ["validate", recipe.path], environment: env).contains("Linux"))

        try #require(try run(hobo, ["create", "litest", recipe.path], in: work, environment: env) == 0)
        let bundle = vms.appending(path: "litest.hobovm")
        let config = try VMConfig.load(from: bundle.appending(path: "config.json"))
        #expect(config.os == .linux)
        #expect(config.guestOSVersion.hasPrefix("Ubuntu ") && config.guestOSVersion.hasSuffix(" arm64"), "\(config.guestOSVersion)")
        #expect(config.disk == 32 << 30 && config.memory == 4 << 30)
        #expect(!FileManager.default.fileExists(atPath: bundle.appending(path: "cidata.iso").path), "the seed is only for create")
        #expect(try output(hobo, ["list"], environment: env).contains(/litest\s+stopped\s+Ubuntu\s/))

        defer { _ = try? run(hobo, ["stop", "--force", "litest"], in: work, environment: env) }
        let started = try output(hobo, ["start", "litest"], environment: env)
        #expect(started.contains(/litest is running \(\d+\.\d+\.\d+\.\d+\)/), "\(started)")
        #expect(try output(hobo, ["exec", "litest", "--", "uname", "-m"], environment: env) == "aarch64\n")
        // --server left the desktop out, so --gui fails at once rather than waiting for one.
        let noDesktop = Date.now
        #expect(try run(hobo, ["exec", "litest", "--gui", "--", "true"], in: work, environment: env) == 125)
        #expect(try run(hobo, ["screenshot", "litest"], in: work, environment: env) != 0)
        #expect(Date.now.timeIntervalSince(noDesktop) < 30)
        // Cloud-init ran once, at create, and stays off.
        #expect(try run(hobo, ["exec", "litest", "--", "test", "-e", "/etc/cloud/cloud-init.disabled"], in: work, environment: env) == 0)
        // The root filesystem grew to the recipe's disk.
        let rootBytes = try output(hobo, ["exec", "litest", "--", "df", "--output=size", "-B1", "/"], environment: env)
        let rootSize = rootBytes.split(separator: "\n").last.flatMap { UInt64($0.trimmingCharacters(in: .whitespaces)) }
        #expect((rootSize ?? 0) > 28 << 30, "\(rootBytes)")
        // The console's login prompt comes a little after the agent answers.
        try quietView("litest", env: env)
        let console = bundle.appending(path: "console.log")
        let promptBy = Date.now.addingTimeInterval(60)
        while !((try? String(contentsOf: console, encoding: .utf8))?.contains("litest login:") ?? false), Date.now < promptBy {
            Thread.sleep(forTimeInterval: 1)
        }
        #expect(try String(contentsOf: console, encoding: .utf8).contains("litest login:"))

        #expect(try output(hobo, ["stop", "litest"], environment: env).contains("Stopped litest"))
        #expect(try run(hobo, ["delete", "litest", "--yes"], in: work, environment: env) == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: vms.path).isEmpty)
    }

    /// Creates an Ubuntu VM with the desktop `init --os linux` adds by default, and checks what the
    /// recipe's desktop steps made of it (decision 21): auto-login to a Wayland session that
    /// `exec --gui` reaches, accessibility on and hobo's GNOME Shell extension enabled, and apps
    /// reachable over AT-SPI. `linuxGuest` tests GUI work itself, on a clone of the kept VM.
    @Test(.enabled(if: osBuilds.contains("linux")), .timeLimit(.minutes(40)))
    func linuxDesktopBuild() throws {
        let hobo = try #require(environment["HOBO_BIN"], "run via make build-test")
        let work = FileManager.default.temporaryDirectory.appending(path: "hobo-linux-desktop-\(UUID().uuidString)")
        let vms = work.appending(path: "vms")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let env = ["HOBO_VMS": vms.path]

        #expect(try run(hobo, ["init", "--os", "linux"], in: work) == 0)
        try #require(try run(hobo, ["create", "ldesk", work.appending(path: "Hobo.toml").path], in: work, environment: env) == 0)
        defer { _ = try? run(hobo, ["stop", "--force", "ldesk"], in: work, environment: env) }
        #expect(try run(hobo, ["start", "ldesk"], in: work, environment: env) == 0)

        let session = try output(hobo, ["exec", "ldesk", "--gui", "--", "sh", "-c", "echo $XDG_SESSION_TYPE $WAYLAND_DISPLAY; whoami"], environment: env)
        #expect(session == "wayland wayland-0\nhobo\n", "\(session)")
        #expect(try output(hobo, ["exec", "ldesk", "--gui", "--", "gsettings", "get", "org.gnome.desktop.interface", "toolkit-accessibility"], environment: env) == "true\n")
        #expect(try output(hobo, ["exec", "ldesk", "--gui", "--", "gsettings", "get", "org.gnome.shell", "enabled-extensions"], environment: env).contains("hobo@gsquared.app"))
        #expect(try run(hobo, ["exec", "ldesk", "--gui", "--", "sh", "-c", "gnome-calculator >/dev/null 2>&1 &"], in: work, environment: env) == 0)
        #expect(try run(hobo, ["ui", "ldesk", "wait", "--app", "org.gnome.Calculator", "--timeout", "30"], in: work, environment: env) == 0)

        #expect(try output(hobo, ["stop", "ldesk"], environment: env).contains("Stopped ldesk"))
        #expect(try run(hobo, ["delete", "ldesk", "--yes"], in: work, environment: env) == 0)
    }

    /// Whether the Windows builds run: they need the Windows on Arm ISO HOBO_WINDOWS_ISO names, which
    /// hobo can't download.
    private static let buildsWindows = osBuilds.contains("windows") && !(environment["HOBO_WINDOWS_ISO"] ?? "").isEmpty

    /// The recipe `hobo init` writes for `iso`, with 4 GB of memory rather than its 8, for a Mac with
    /// 16 GB, as the kept VMs' recipes have.
    private func windowsRecipe(_ session: WindowsSession, iso: String) throws -> String {
        #expect(try session.run(["init", "--os", "windows", iso]).status == 0)
        let recipe = try String(contentsOf: session.directory.appending(path: "Hobo.toml"), encoding: .utf8)
        let memory = #"memory = "8GB""#
        try #require(recipe.contains(memory), "the template's memory has changed")
        return recipe.replacingOccurrences(of: memory, with: #"memory = "4GB""#)
    }

    /// Creates a Windows VM. The recipe's steps run with their environment and their text intact, and
    /// setup has finished, so hobo stays logged on, after a restart too.
    @Test(.enabled(if: buildsWindows), .timeLimit(.minutes(40)))
    func windowsBuild() throws {
        let hobo = try #require(environment["HOBO_BIN"], "run via make build-test")
        let iso = try #require(environment["HOBO_WINDOWS_ISO"])
        let work = FileManager.default.temporaryDirectory.appending(path: "hobo-windows-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let session = WindowsSession(hobo: hobo, directory: work, vms: work.appending(path: "vms"))
        defer { _ = try? session.run(["stop", "--force", "vm"]) }

        // The recipe, from init, with a step that sees its environment and its own text, and fails the build if it can't.
        let recipe = work.appending(path: "Hobo.toml")
        let provisioned = try windowsRecipe(session, iso: iso) + """

            [[provision]]
            type   = "shell"
            inline = '''
            if ('é'.Length -ne 1) { exit 1 }
            $env:GREETING | Set-Content C:\\Users\\hobo\\provisioned.txt
            '''
            env = { GREETING = "it's here" }

            [[provision]]
            type = "shell"
            path = "bomless.ps1"
            """
        try provisioned.write(to: recipe, atomically: true, encoding: .utf8)
        // UTF-8 with no byte order mark, as Mac editors write it: PowerShell must still read the é as one letter.
        try "if ('é'.Length -ne 1) { exit 3 }\n".write(to: work.appending(path: "bomless.ps1"), atomically: true, encoding: .utf8)
        #expect(try session.run(["validate"]).status == 0)
        try #require(try session.run(["create", "vm"]).status == 0)

        let config = try VMConfig.load(from: work.appending(path: "vms/vm.hobovm/config.json"))
        #expect(config.os == .windows)
        #expect(config.guestOSVersion.contains(/^Windows .+ on Arm \(\d+\)$/), "\(config.guestOSVersion)")
        try #require(try session.run(["start", "vm"]).status == 0)
        func powerShell(_ line: String) throws -> WindowsSession.Result {
            try session.run(["exec", "vm", "--", "powershell.exe", "-NoProfile", "-Command", line])
        }
        #expect(try powerShell(#"Get-Content C:\Users\hobo\provisioned.txt"#).text.contains("it's here"))
        // The guest's clock reads the same as the host's, though its zone may have another name.
        let guestOffset = try powerShell("(Get-TimeZone).GetUtcOffset([DateTimeOffset]::UtcNow).TotalSeconds").text
        #expect(Int(guestOffset.trimmingCharacters(in: .whitespacesAndNewlines)) == TimeZone.current.secondsFromGMT())
        // Past what Windows allows a command line, exec.ps1 says what the limit is. Here, not in
        // WindowsGuestTests, since the kept VM has the exec.ps1 it was built with.
        let tooLong = try powerShell("'\(String(repeating: "x", count: 40000))'.Length")
        #expect(tooLong.status == 126 && String(decoding: tooLong.error, as: UTF8.self).contains("32767"), "\(tooLong)")

        // Create precompiled PowerShell's engine: it loads the native image, rather than compiling as it starts.
        let engine = try powerShell(#"(Get-Process -Id $PID).Modules.ModuleName -contains "System.Management.Automation.ni.dll""#)
        #expect(engine.text.contains("True"), "\(engine)")

        // A PowerShell command runs in exec.ps1's own PowerShell, with the call stack to show it, and
        // otherwise as in a new one: it sees nothing of exec.ps1's, can't wait for input, and a
        // script's exit status is the command's. Here for the same reason as the one above.
        func runsInExecsPowerShell() throws -> Bool {
            try session.run(["exec", "vm", "--", "Get-PSCallStack"]).text.contains("exec.ps1")
        }
        #expect(try runsInExecsPowerShell())
        #expect(try session.run(["exec", "vm", "--", "Test-Path", "variable:command"]).text.contains("False"))
        let prompt = try session.run(["exec", "vm", "--", "Read-Host"])
        #expect(prompt.status == 1 && String(decoding: prompt.error, as: UTF8.self).contains("NonInteractive"), "\(prompt)")
        #expect(try powerShell(#"Set-Content C:\Users\hobo\exits.ps1 'exit 7'"#).status == 0)
        #expect(try session.run(["exec", "vm", "--", #"C:\Users\hobo\exits.ps1"#]).status == 7)
        // Not where there is a profile, which exec.ps1's PowerShell has run and a new one wouldn't.
        #expect(try powerShell("Set-Content $PROFILE.AllUsersAllHosts '# none'").status == 0)
        #expect(try !runsInExecsPowerShell())
        #expect(try powerShell("Remove-Item $PROFILE.AllUsersAllHosts").status == 0)

        // Setup has finished: hobo stays logged on past the point where an unfinished OOBE logs it
        // off (about a minute after logon) and clears the auto-login settings, here and after a restart.
        func staysLoggedOn(_ when: String) throws {
            Thread.sleep(forTimeInterval: 90)
            #expect(try powerShell("cmd.exe /c 'quser 2>nul'").text.contains("hobo"), "hobo has a session \(when)")
            let autoLogon = #"(Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon').AutoAdminLogon"#
            #expect(try powerShell(autoLogon).text.contains("1"), "auto-login is still on \(when)")
        }
        try staysLoggedOn("on the first boot")
        #expect(try session.run(["stop", "vm"]).status == 0)
        try #require(try session.run(["start", "vm"]).status == 0)
        try staysLoggedOn("after a restart")
        #expect(try session.run(["stop", "vm"]).status == 0)
    }

    /// `[windows] resizable_display`: the patched viogpudo, test signing, a 1920×1200 desktop, and one
    /// that follows the window. Whether the window shows it intact can only be seen from the host, by eye.
    @Test(.enabled(if: buildsWindows), .timeLimit(.minutes(30)))
    func resizableDisplay() throws {
        let hobo = try #require(environment["HOBO_BIN"], "run via make build-test")
        let iso = try #require(environment["HOBO_WINDOWS_ISO"])
        let work = FileManager.default.temporaryDirectory.appending(path: "hobo-windows-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let session = WindowsSession(hobo: hobo, directory: work, vms: work.appending(path: "vms"))
        defer { _ = try? session.run(["stop", "--force", "vm"]) }

        let recipe = work.appending(path: "Hobo.toml")
        let resizable = try windowsRecipe(session, iso: iso)
            .replacingOccurrences(of: "# [windows]\n# resizable_display = true", with: "[windows]\nresizable_display = true")
        #expect(resizable.contains("\n[windows]\n"), "the template offers it")
        try resizable.write(to: recipe, atomically: true, encoding: .utf8)
        try #require(try session.run(["create", "vm"]).status == 0)
        #expect(try VMConfig.load(from: work.appending(path: "vms/vm.hobovm/config.json")).resizableDisplay)

        try #require(try session.run(["start", "vm"]).status == 0)
        func powerShell(_ line: String) throws -> String {
            try session.run(["exec", "vm", "--", "powershell.exe", "-NoProfile", "-Command", line]).text
        }
        #expect(try powerShell("bcdedit /enum '{current}' | Select-String testsigning").contains("Yes"))
        let device = try powerShell("$v = Get-CimInstance Win32_VideoController; $v.Status + ' ' + $v.DriverVersion")
        #expect(device.contains("OK"), "the test-signed driver loaded: \(device)")
        #expect(!device.contains("30200"), "not virtio-win's 0.1.302 build: \(device)")

        let shot = work.appending(path: "shot.png")
        func desktopSize() throws -> (width: Int, height: Int) {
            #expect(try session.run(["screenshot", "vm", "--output", shot.path]).status == 0)
            let png = try Data(contentsOf: shot)
            let field = { (offset: Int) in png[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) } }
            return (field(16), field(20))
        }
        let configured = try desktopSize()
        #expect(configured == (1920, 1200))

        // The desktop follows the window, which is sized in points and keeps the display's shape.
        #expect(try session.run(["view", "vm"]).status == 0)
        var followed = configured
        for _ in 0..<15 where followed == configured {
            Thread.sleep(forTimeInterval: 2)
            followed = try desktopSize()
        }
        #expect(followed != configured, "the desktop stayed at the display's configured size")
        let aspect = { (size: (width: Int, height: Int)) in Double(size.width) / Double(size.height) }
        #expect(abs(aspect(followed) - aspect(configured)) < 0.01, "\(followed)")
    }
}
