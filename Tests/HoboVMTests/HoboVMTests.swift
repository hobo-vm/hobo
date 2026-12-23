import Foundation
import HoboControl
import HoboCore
import HoboUICore
import Testing

/// Integration tests drive the signed `hobo` binary and only run with HOBO_INTEGRATION=1
/// (`make integration-test`). The test runner can't carry the virtualization entitlement, so VM
/// tests must go through the binary named by HOBO_BIN.
let environment = ProcessInfo.processInfo.environment
let integrationEnabled = environment["HOBO_INTEGRATION"] == "1"

@Suite(.enabled(if: integrationEnabled), .serialized, .oneGuestAtATime) struct HoboVMIntegrationTests {
    /// `hobo init` writes a recipe that `hobo validate` accepts.
    @Test func initWritesAValidRecipe() throws {
        let hobo = try #require(environment["HOBO_BIN"], "run via make integration-test")
        let work = FileManager.default.temporaryDirectory.appending(path: "hobo-init-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        #expect(try run(hobo, ["init"], in: work) == 0)
        #expect(FileManager.default.fileExists(atPath: work.appending(path: "Hobo.toml").path))
        #expect(try run(hobo, ["init"], in: work) != 0, "init must not overwrite without --force")
        #expect(try run(hobo, ["validate"], in: work) == 0)
    }

    /// Creates a macOS VM from the latest IPSW. The recipe's step asserts the guest conventions and a
    /// GUI session from inside the guest, so a VM that builds has them. It enables `[gui_testing]`:
    /// create checks its grants, and the test checks them again on a later boot, and that a capture
    /// then raises no approval dialog. Everything that doesn't depend on the build runs on a clone of the kept VM
    /// (`macOSGuest`). VMs go to a temp `HOBO_VMS`, whose store hash keeps their launchd jobs apart
    /// from real ones; the IPSW goes through the real image index, so it downloads only once.
    @Test(.timeLimit(.minutes(120)))
    func macOSBuild() throws {
        let hobo = try #require(environment["HOBO_BIN"], "run via make integration-test")
        let work = FileManager.default.temporaryDirectory.appending(path: "hobo-create-\(UUID().uuidString)")
        let vms = work.appending(path: "vms")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let env = ["HOBO_VMS": vms.path]

        let recipe = work.appending(path: "Hobo.toml")
        try """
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

    /// A clone of the kept macOS VM (`KeptVM.macOS`) through start and stop under launchd, the guest
    /// channel and `hobo ui`, the window, suspend and resume, snapshots, its hardware and shares
    /// changed with set, a folder shared for one run, steps re-run with provision, then rename and
    /// delete. The clone is in a temp `HOBO_VMS`, as `macOSBuild`'s VM is.
    @Test(.enabled(if: KeptVM.enabled(KeptVM.macOS)), .timeLimit(.minutes(90)))
    func macOSGuest() throws {
        let hobo = try #require(environment["HOBO_BIN"], "run via make integration-test")
        let work = FileManager.default.temporaryDirectory.appending(path: "hobo-macos-\(UUID().uuidString)")
        let vms = work.appending(path: "vms")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let env = ["HOBO_VMS": vms.path]
        let config = try KeptVM.clone(KeptVM.macOS, os: .macOS, to: "itest", vms: vms, work: work)

        // Never leak a running VM: only 2 macOS guests fit on a host.
        defer { _ = try? run(hobo, ["stop", "--force", "itest"], in: work, environment: env) }
        try checkMacOSGuest("itest", kept: KeptVM.macOS, config: config, hobo: hobo, work: work, env: env)
        #expect(try run(hobo, ["rename", "itest", "itest2"], in: work, environment: env) != 0, "running")
        #expect(try run(hobo, ["delete", "itest", "--yes"], in: work, environment: env) != 0, "running")
        #expect(try output(hobo, ["start", "itest"], environment: env).contains("already running"))

        // The window opens on demand, while the VM keeps running.
        let socket = VMStore(directory: vms).job(for: "itest").socket
        func windowShown() throws -> Bool? {
            guard case .status(let status) = try ControlClient.send(.status, to: socket) else { return nil }
            return status.windowShown
        }
        #expect(try windowShown() == false)
        try quietView("itest", env: env)
        #expect(try windowShown() == true)
        #expect(try output(hobo, ["list"], environment: env).contains(/itest\s+running \(window\)/))

        // suspend and resume: the guest carries on where it was (a process started before is still
        // there) and the saved state goes; --cold discards it and boots afresh. Not kern.boottime:
        // macOS derives it from the wall clock, which moves when resume sets it.
        let sleeper = try output(hobo, ["exec", "itest", "--", "sh", "-c", "nohup sleep 86400 >/dev/null 2>&1 & echo $!"], environment: env)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        func sleeperAlive() throws -> Bool {
            try run(hobo, ["exec", "itest", "--", "sh", "-c", "ps -p \(sleeper) -o comm= | grep -qx sleep"], in: work, environment: env) == 0
        }
        #expect(try sleeperAlive())
        let savedState = vms.appending(path: "itest.hobovm/suspended")
        #expect(try output(hobo, ["suspend", "itest"], environment: env).contains("Suspended itest"))
        #expect(try output(hobo, ["list"], environment: env).contains(/itest\s+suspended \(\d/))
        #expect(FileManager.default.fileExists(atPath: savedState.path))
        #expect(try run(hobo, ["stop", "itest"], in: work, environment: env) != 0, "suspended")
        #expect(try run(hobo, ["set", "itest", "--cpus", "4"], in: work, environment: env) != 0, "suspended")
        let resumed = try output(hobo, ["start", "itest"], environment: env)
        #expect(resumed.contains("itest resumed"), "\(resumed)")
        #expect(!FileManager.default.fileExists(atPath: savedState.path))
        #expect(try sleeperAlive())
        // The clock was set on resume.
        try checkGuestClock("itest", hobo: hobo, env: env)
        #expect(try output(hobo, ["suspend", "itest"], environment: env).contains("Suspended itest"))
        #expect(try output(hobo, ["start", "--cold", "itest"], environment: env).contains("itest is running"))
        #expect(!FileManager.default.fileExists(atPath: savedState.path))
        #expect(try !sleeperAlive())

        try checkSnapshots(vm: "itest", dropCaches: "sudo purge", hobo: hobo, work: work, env: env)

        #expect(try output(hobo, ["stop", "itest"], environment: env).contains("Stopped itest"))
        #expect(try output(hobo, ["list"], environment: env).contains(/itest\s+stopped/))
        #expect(try output(hobo, ["stop", "itest"], environment: env).contains("not running"))
        #expect(try run(hobo, ["view", "itest"], in: work, environment: env) != 0, "not running")

        // set: CPUs, memory and a larger disk, whose APFS container the guest grows into at the next start.
        let configFile = vms.appending(path: "itest.hobovm/config.json")
        let diskGB = config.disk >> 30
        #expect(try run(hobo, ["set", "itest", "--cpus", "5", "--memory", "6GB", "--disk", "\(diskGB + 8)GB"], in: work, environment: env) == 0)
        #expect(try run(hobo, ["set", "itest", "--disk", "\(diskGB - 4)GB"], in: work, environment: env) != 0, "the disk only grows")
        let updated = try VMConfig.load(from: configFile)
        #expect(updated.cpus == 5 && updated.memory == 6 << 30 && updated.disk == (diskGB + 8) << 30 && updated.diskGrowPending)

        // Shares: a persistent read-only one (set) and a writable one for this run only (start --share).
        let kept = work.appending(path: "kept")
        let scratch = work.appending(path: "scratch")
        for folder in [kept, scratch] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try "kept\n".write(to: kept.appending(path: "hello.txt"), atomically: true, encoding: .utf8)
        #expect(try run(hobo, ["set", "itest", "--share", "\(kept.path):ro"], in: work, environment: env) == 0)
        #expect(try VMConfig.load(from: configFile).shares == [VMShare(name: "kept", path: kept.path, readOnly: true)])
        #expect(try run(hobo, ["set", "itest", "--share", kept.path], in: work, environment: env) != 0, "already shared")
        #expect(try run(hobo, ["start", "itest", "--share", kept.path], in: work, environment: env) != 0, "name collision")

        #expect(try run(hobo, ["start", "itest", "--share", scratch.path], in: work, environment: env) == 0)
        #expect(try run(hobo, ["set", "itest", "--cpus", "4"], in: work, environment: env) != 0, "running")
        #expect(try run(hobo, ["start", "itest", "--share", scratch.path], in: work, environment: env) != 0, "shares need a stopped VM")
        let shared = "/Volumes/My Shared Files"
        #expect(try output(hobo, ["exec", "itest", "--", "cat", "\(shared)/kept/hello.txt"], environment: env) == "kept\n")
        #expect(try run(hobo, ["exec", "itest", "--", "touch", "\(shared)/kept/new"], in: work, environment: env) != 0, "read-only")
        #expect(try run(hobo, ["exec", "itest", "--", "sh", "-c", "echo out > '\(shared)/scratch/from-guest'"], in: work, environment: env) == 0)
        #expect(try String(contentsOf: scratch.appending(path: "from-guest"), encoding: .utf8) == "out\n")
        #expect(try !VMConfig.load(from: configFile).diskGrowPending)
        #expect(try output(hobo, ["exec", "itest", "--", "sysctl", "-n", "hw.ncpu"], environment: env) == "5\n")

        // A resumed run keeps its run-only share: the saved state fits only the shares it had.
        #expect(try output(hobo, ["suspend", "itest"], environment: env).contains("Suspended itest"))
        #expect(try run(hobo, ["start", "itest", "--share", kept.path], in: work, environment: env) != 0, "shares need --cold")
        #expect(try output(hobo, ["start", "itest"], environment: env).contains("itest resumed"))
        #expect(try String(contentsOf: scratch.appending(path: "from-guest"), encoding: .utf8) == "out\n")
        #expect(try output(hobo, ["exec", "itest", "--", "cat", "\(shared)/scratch/from-guest"], environment: env) == "out\n")
        #expect(try output(hobo, ["exec", "itest", "--", "cat", "\(shared)/kept/hello.txt"], environment: env) == "kept\n")
        // df reports the main container's size for /. Larger than the whole original disk means it
        // grew (the Recovery container keeps about 5 GB of the 8 added).
        let rootKB = try output(hobo, ["exec", "itest", "--", "sh", "-c", "df -k / | awk 'NR == 2 { print $2 }'"], environment: env)
        #expect(UInt64(rootKB.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 > config.disk >> 10, "\(rootKB)")

        // provision: another recipe's steps, run on the running VM.
        let again = work.appending(path: "Again.toml")
        try """
        [source]
        ipsw = "latest"

        [[provision]]
        type = "file"
        source = "payload.txt"
        destination = "/tmp/provisioned.txt"

        [[provision]]
        type = "shell"
        inline = "cp /tmp/provisioned.txt /var/root/provisioned.txt"
        """.write(to: again, atomically: true, encoding: .utf8)
        #expect(try output(hobo, ["provision", "itest", again.path], environment: env).contains("Provisioned itest (2 steps)"))
        #expect(try output(hobo, ["exec", "itest", "--", "sudo", "-n", "cat", "/var/root/provisioned.txt"], environment: env)
            == "over and back\n")

        #expect(try output(hobo, ["stop", "--force", "itest"], environment: env).contains("Stopped itest"))
        #expect(try run(hobo, ["provision", "itest", again.path], in: work, environment: env) != 0, "not running")

        // The run-only share is gone after a restart; the persistent one can be removed. A persistent
        // share whose folder has gone is left out of the run, not fatal, and stays in config.json.
        #expect(try run(hobo, ["set", "itest", "--unshare", "kept"], in: work, environment: env) == 0)
        #expect(try VMConfig.load(from: configFile).shares.isEmpty)
        let gone = work.appending(path: "gone")
        try FileManager.default.createDirectory(at: gone, withIntermediateDirectories: true)
        #expect(try run(hobo, ["set", "itest", "--share", gone.path], in: work, environment: env) == 0)
        try FileManager.default.removeItem(at: gone)
        #expect(try run(hobo, ["start", "itest"], in: work, environment: env) == 0)
        #expect(try run(hobo, ["exec", "itest", "--", "test", "-e", "\(shared)/scratch"], in: work, environment: env) != 0)
        #expect(try VMConfig.load(from: configFile).shares == [VMShare(name: "gone", path: gone.path, readOnly: false)])
        // discard leaves a suspended VM stopped.
        #expect(try output(hobo, ["suspend", "itest"], environment: env).contains("Suspended itest"))
        #expect(try output(hobo, ["discard", "itest"], environment: env).contains("Discarded itest's saved state"))
        #expect(!FileManager.default.fileExists(atPath: savedState.path))
        #expect(try output(hobo, ["list"], environment: env).contains(/itest\s+stopped/))

        #expect(try run(hobo, ["rename", "itest", "itest2"], in: work, environment: env) == 0)
        #expect(try output(hobo, ["list"], environment: env).contains("itest2"))
        #expect(try run(hobo, ["delete", "itest2"], in: work, environment: env) != 0, "no terminal and no --yes")
        #expect(try run(hobo, ["delete", "itest2", "--yes"], in: work, environment: env) == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: vms.path).isEmpty)
    }

    /// hobo-agent and `hobo ui` in a macOS 26 guest (`KeptVM.macOS26`), older than the host: what
    /// `macOSGuest` checks first, then stop and delete. The rest of that test isn't run on 26, to
    /// keep a run short.
    @Test(.enabled(if: KeptVM.enabled(KeptVM.macOS26)), .timeLimit(.minutes(30)))
    func macOS26Guest() throws {
        let hobo = try #require(environment["HOBO_BIN"], "run via make integration-test")
        let work = FileManager.default.temporaryDirectory.appending(path: "hobo-macos26-\(UUID().uuidString)")
        let vms = work.appending(path: "vms")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let env = ["HOBO_VMS": vms.path]
        let config = try KeptVM.clone(KeptVM.macOS26, os: .macOS, to: "itest", vms: vms, work: work)
        try #require(
            config.guestOSVersion.hasPrefix("26."),
            "\(KeptVM.macOS26)'s VM has macOS \(config.guestOSVersion), not 26: delete it and build it with make test-vms"
        )

        // Never leak a running VM: only 2 macOS guests fit on a host.
        defer { _ = try? run(hobo, ["stop", "--force", "itest"], in: work, environment: env) }
        try checkMacOSGuest("itest", kept: KeptVM.macOS26, config: config, hobo: hobo, work: work, env: env)

        #expect(try output(hobo, ["stop", "itest"], environment: env).contains("Stopped itest"))
        #expect(try run(hobo, ["delete", "itest", "--yes"], in: work, environment: env) == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: vms.path).isEmpty)
    }

    /// What has to work in every macOS guest hobo supports, whatever its version: `vm`, a stopped clone
    /// of the kept VM `kept` names, through start, the guest channel, a screenshot, `hobo ui` and
    /// hobo-agent. Leaves it running.
    private func checkMacOSGuest(_ vm: String, kept: String, config: VMConfig, hobo: String, work: URL, env: [String: String]) throws {
        let started = try output(hobo, ["start", vm], environment: env)
        #expect(started.contains(try Regex("\(vm) is running \\(\\d+\\.\\d+\\.\\d+\\.\\d+\\)")), "\(started)")
        #expect(try output(hobo, ["list"], environment: env).contains(try Regex("\(vm)\\s+running")))

        // The guest channel: ip, exec (output and exit status), ssh, and cp both ways.
        let ip = try output(hobo, ["ip", vm], environment: env).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(started.contains("(\(ip))"))
        let major = String(config.guestOSVersion.prefix { $0.isNumber })
        #expect(try output(hobo, ["exec", vm, "--", "sw_vers", "-productVersion"], environment: env).hasPrefix(major + "."))
        #expect(try run(hobo, ["exec", vm, "--", "sh", "-c", "exit 7"], in: work, environment: env) == 7)
        try #require(
            try run(hobo, ["exec", vm, "--", "zsh", "-c", GUITestingGrants.checkCommand], in: work, environment: env) == 0,
            "\(kept)'s VM needs [gui_testing]: build it with make test-vms"
        )
        #expect(try output(hobo, ["ssh", vm, "--", "whoami"], environment: env) == "hobo\n")
        // Both run in hobo's launchd bootstrap, the desktop's once it is logged in, which --gui waits for.
        #expect(try output(hobo, ["exec", vm, "--", "launchctl", "managername"], environment: env) == "Aqua\n")
        #expect(try output(hobo, ["exec", vm, "--gui", "--", "launchctl", "managername"], environment: env) == "Aqua\n")
        #expect(try output(hobo, ["exec", vm, "--gui", "--", "whoami"], environment: env) == "hobo\n")
        #expect(try run(hobo, ["exec", vm, "--gui", "--", "sh", "-c", "exit 7"], in: work, environment: env) == 7)
        // A screenshot is a real PNG of the headless display, and leaves nothing behind in the guest.
        #expect(try run(hobo, ["exec", vm, "--gui", "--", "open", "-a", "TextEdit"], in: work, environment: env) == 0)
        let shot = work.appending(path: "shot.png")
        #expect(try output(hobo, ["screenshot", vm, "-o", shot.path], environment: env) == shot.standardizedFileURL.path + "\n")
        #expect(try output("/usr/bin/sips", ["-g", "pixelWidth", shot.path], environment: env).contains("pixelWidth: 1920"))
        #expect(try run(hobo, ["screenshot", vm], in: work, environment: env) == 0)
        let saved = try FileManager.default.contentsOfDirectory(atPath: work.path).filter { $0.hasPrefix("\(vm)-") && $0.hasSuffix(".png") }
        #expect(saved.count == 1, "\(saved)")
        #expect(try output(hobo, ["exec", vm, "--", "sh", "-c", "ls /tmp | grep -c hobo-screenshot || true"], environment: env) == "0\n")
        try checkUI(vm, hobo: hobo, work: work, env: env)
        let payload = work.appending(path: "payload.txt")
        try "over and back\n".write(to: payload, atomically: true, encoding: .utf8)
        #expect(try run(hobo, ["cp", payload.path, "\(vm):/tmp/payload.txt"], in: work, environment: env) == 0)
        #expect(try run(hobo, ["cp", "\(vm):/tmp/payload.txt", "back.txt"], in: work, environment: env) == 0)
        #expect(try String(contentsOf: work.appending(path: "back.txt"), encoding: .utf8) == "over and back\n")
        try checkAgent(vm, hobo: hobo, work: work, env: env, nicDown: ["sudo", "-n", "ifconfig", "en0", "down"], nicUp: ["sudo", "-n", "ifconfig", "en0", "up"])
    }

    /// Creates an Ubuntu server VM from the recipe `init --os linux --server` pins (the newest LTS),
    /// and checks what create made of it: the conventions cloud-init applied, which the recipe's step
    /// asserts from inside the guest, cloud-init off since, the root filesystem grown to the recipe's
    /// disk, and no desktop. Everything else runs on a clone of the kept VM (`linuxGuest`).
    @Test(.timeLimit(.minutes(30)))
    func linuxBuild() throws {
        let hobo = try #require(environment["HOBO_BIN"], "run via make integration-test")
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
    @Test(.timeLimit(.minutes(40)))
    func linuxDesktopBuild() throws {
        let hobo = try #require(environment["HOBO_BIN"], "run via make integration-test")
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

    /// A clone of the kept Linux VM (`KeptVM.linux`, which has the desktop) through start, the guest
    /// channel, shares, GUI work (decision 21: `exec --gui` in the Wayland session, apps driven with
    /// `hobo ui`, and a screenshot), suspend and resume, snapshots, a grown disk, clone, ephemeral
    /// clones and the idle timeout, then delete.
    @Test(.enabled(if: KeptVM.enabled(KeptVM.linux)), .timeLimit(.minutes(40)))
    func linuxGuest() throws {
        let hobo = try #require(environment["HOBO_BIN"], "run via make integration-test")
        let work = FileManager.default.temporaryDirectory.appending(path: "hobo-linux-\(UUID().uuidString)")
        let vms = work.appending(path: "vms")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let env = ["HOBO_VMS": vms.path]
        let config = try KeptVM.clone(KeptVM.linux, os: .linux, to: "litest", vms: vms, work: work)
        let bundle = vms.appending(path: "litest.hobovm")

        // Shares: a persistent read-only one (set) and a writable one for this run only (start --share).
        let kept = work.appending(path: "kept")
        let scratch = work.appending(path: "scratch")
        for folder in [kept, scratch] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try "kept\n".write(to: kept.appending(path: "hello.txt"), atomically: true, encoding: .utf8)
        #expect(try run(hobo, ["set", "litest", "--share", "\(kept.path):ro"], in: work, environment: env) == 0)

        defer { _ = try? run(hobo, ["stop", "--force", "litest"], in: work, environment: env) }
        let started = try output(hobo, ["start", "litest", "--share", scratch.path], environment: env)
        #expect(started.contains(/litest is running \(\d+\.\d+\.\d+\.\d+\)/), "\(started)")
        let ip = try output(hobo, ["ip", "litest"], environment: env).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(started.contains("(\(ip))"))
        #expect(try output(hobo, ["exec", "litest", "--", "uname", "-m"], environment: env) == "aarch64\n")
        #expect(try output(hobo, ["ssh", "litest", "--", "whoami"], environment: env) == "hobo\n")
        let payload = work.appending(path: "payload.txt")
        try "over and back\n".write(to: payload, atomically: true, encoding: .utf8)
        #expect(try run(hobo, ["cp", payload.path, "litest:/var/tmp/payload.txt"], in: work, environment: env) == 0)
        #expect(try run(hobo, ["cp", "litest:/var/tmp/payload.txt", "back.txt"], in: work, environment: env) == 0)
        #expect(try String(contentsOf: work.appending(path: "back.txt"), encoding: .utf8) == "over and back\n")
        try checkAgent(
            "litest", hobo: hobo, work: work, env: env,
            nicDown: ["sudo", "-n", "ip", "link", "set", "enp0s1", "down"], nicUp: ["sudo", "-n", "ip", "link", "set", "enp0s1", "up"]
        )

        // hobo has the host user's uid, so shared files are its own, and what it writes is the host user's.
        let shared = CloudInit.shareMountPoint
        #expect(try output(hobo, ["exec", "litest", "--", "cat", "\(shared)/kept/hello.txt"], environment: env) == "kept\n")
        #expect(try output(hobo, ["exec", "litest", "--", "stat", "-c", "%U", "\(shared)/kept/hello.txt"], environment: env) == "hobo\n")
        #expect(try run(hobo, ["exec", "litest", "--", "touch", "\(shared)/kept/new"], in: work, environment: env) != 0, "read-only")
        #expect(try run(hobo, ["exec", "litest", "--", "sh", "-c", "echo out > \(shared)/scratch/from-guest"], in: work, environment: env) == 0)
        let fromGuest = scratch.appending(path: "from-guest")
        #expect(try String(contentsOf: fromGuest, encoding: .utf8) == "out\n")
        let owner = try FileManager.default.attributesOfItem(atPath: fromGuest.path)[.ownerAccountID] as? NSNumber
        #expect(owner?.uint32Value == getuid())

        // Plain exec has no display; --gui waits for the session, then has the desktop's.
        #expect(try output(hobo, ["exec", "litest", "--", "sh", "-c", "echo ${WAYLAND_DISPLAY:-none}"], environment: env) == "none\n")
        let session = try output(hobo, ["exec", "litest", "--gui", "--", "sh", "-c", "echo $XDG_SESSION_TYPE $WAYLAND_DISPLAY; whoami"], environment: env)
        try #require(session == "wayland wayland-0\nhobo\n", "\(KeptVM.linux)'s VM needs the desktop: build it with make test-vms (\(session))")
        #expect(try run(hobo, ["exec", "litest", "--gui", "--", "sh", "-c", "exit 7"], in: work, environment: env) == 7)

        // An app started with exec --gui shows up over AT-SPI, which can drive it.
        let calculator = Process()
        calculator.executableURL = URL(filePath: hobo)
        calculator.arguments = ["exec", "litest", "--gui", "--", "gnome-calculator"]
        calculator.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
        calculator.standardOutput = FileHandle.nullDevice
        calculator.standardError = FileHandle.nullDevice
        try calculator.run()
        defer { if calculator.isRunning { calculator.terminate() } }
        #expect(try run(hobo, ["ui", "litest", "wait", "--app", "org.gnome.Calculator", "--timeout", "30"], in: work, environment: env) == 0)
        try checkLinuxUI("litest", hobo: hobo, work: work, env: env)

        // The screenshot is the whole 1920x1200 display, twice (the second shows no permission
        // dialog left by the first), and leaves nothing in ~/Pictures.
        for attempt in 1...2 {
            let shot = work.appending(path: "shot\(attempt).png")
            #expect(try output(hobo, ["screenshot", "litest", "-o", shot.path], environment: env) == shot.standardizedFileURL.path + "\n")
            let size = try output("/usr/bin/sips", ["-g", "pixelWidth", "-g", "pixelHeight", shot.path], environment: env)
            #expect(size.contains("pixelWidth: 1920") && size.contains("pixelHeight: 1200"), "\(size)")
        }
        #expect(try output(hobo, ["exec", "litest", "--", "sh", "-c", "ls ~/Pictures | wc -l"], environment: env) == "0\n")

        // Cancelling exec --gui (the client going away) ends the app too.
        calculator.terminate()
        calculator.waitUntilExit()
        #expect(try run(hobo, ["exec", "litest", "--", "sh", "-c", "sleep 2; ! pgrep -f [g]nome-calculator"], in: work, environment: env) == 0)

        // suspend and resume: the clock is set with Linux's own command (it would be behind by at
        // least the 10 s suspended, against 5 s allowed), and the shares keep working with no
        // remount, both ways.
        #expect(try output(hobo, ["suspend", "litest"], environment: env).contains("Suspended litest"))
        try "added\n".write(to: scratch.appending(path: "while-suspended"), atomically: true, encoding: .utf8)
        Thread.sleep(forTimeInterval: 10)
        let resumed = try output(hobo, ["start", "litest"], environment: env)
        #expect(resumed.contains("litest resumed"), "\(resumed)")
        try checkGuestClock("litest", hobo: hobo, env: env)
        #expect(try output(hobo, ["exec", "litest", "--", "cat", "\(shared)/scratch/while-suspended"], environment: env) == "added\n")
        #expect(try output(hobo, ["exec", "litest", "--", "cat", "\(shared)/kept/hello.txt"], environment: env) == "kept\n")
        #expect(try run(hobo, ["exec", "litest", "--", "sh", "-c", "echo again > \(shared)/scratch/after-resume"], in: work, environment: env) == 0)
        #expect(try String(contentsOf: scratch.appending(path: "after-resume"), encoding: .utf8) == "again\n")

        try checkSnapshots(
            vm: "litest", dropCaches: "sudo sh -c 'sync; echo 3 > /proc/sys/vm/drop_caches'", hobo: hobo, work: work, env: env
        )

        #expect(try output(hobo, ["stop", "litest"], environment: env).contains("Stopped litest"))
        // With no shares the device is still attached, so /mnt/hobo is an empty mount, not the disk.
        // The disk grows too: at the next start the root filesystem outgrows the whole original
        // disk, and the pending flag clears.
        let diskGB = config.disk >> 30
        #expect(try run(hobo, ["set", "litest", "--unshare", "kept", "--disk", "\(diskGB + 8)GB"], in: work, environment: env) == 0)
        #expect(try run(hobo, ["start", "litest"], in: work, environment: env) == 0)
        let grownBytes = try output(hobo, ["exec", "litest", "--", "df", "--output=size", "-B1", "/"], environment: env)
        let grownSize = grownBytes.split(separator: "\n").last.flatMap { UInt64($0.trimmingCharacters(in: .whitespaces)) }
        #expect((grownSize ?? 0) > (diskGB + 4) << 30, "\(grownBytes)")
        #expect(try VMConfig.load(from: bundle.appending(path: "config.json")).diskGrowPending == false)
        #expect(try output(hobo, ["exec", "litest", "--", "findmnt", "-n", "-o", "FSTYPE", shared], environment: env) == "virtiofs\n")
        #expect(try output(hobo, ["exec", "litest", "--", "ls", "-A", shared], environment: env) == "")

        // clone: the source must be stopped; the clone gets its own MAC and identifier, so both
        // run at once, each with its own lease (netplan matches the NIC by driver, not MAC).
        #expect(try run(hobo, ["clone", "litest", "lclone"], in: work, environment: env) != 0, "running")
        #expect(try output(hobo, ["stop", "litest"], environment: env).contains("Stopped litest"))
        #expect(try output(hobo, ["clone", "litest", "lclone"], environment: env).contains("Cloned litest to lclone"))
        let cloneConfig = try VMConfig.load(from: vms.appending(path: "lclone.hobovm/config.json"))
        #expect(cloneConfig.macAddress != config.macAddress && !cloneConfig.ephemeral)
        let identifier = "machine-identifier.bin"
        #expect(try Data(contentsOf: bundle.appending(path: identifier)) != Data(contentsOf: vms.appending(path: "lclone.hobovm/\(identifier)")))
        defer { _ = try? run(hobo, ["stop", "--force", "lclone"], in: work, environment: env) }
        #expect(try run(hobo, ["start", "litest"], in: work, environment: env) == 0)
        #expect(try run(hobo, ["start", "lclone"], in: work, environment: env) == 0)
        let cloneIP = try output(hobo, ["ip", "lclone"], environment: env).trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceIP = try output(hobo, ["ip", "litest"], environment: env).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!cloneIP.isEmpty && cloneIP != sourceIP)
        #expect(try output(hobo, ["exec", "lclone", "--", "whoami"], environment: env) == "hobo\n")
        #expect(try output(hobo, ["exec", "litest", "--", "whoami"], environment: env) == "hobo\n")
        #expect(try run(hobo, ["delete", "lclone", "--yes"], in: work, environment: env) != 0, "running")
        #expect(try output(hobo, ["delete", "lclone", "--force"], environment: env).contains("Deleted lclone"))
        #expect(!FileManager.default.fileExists(atPath: vms.appending(path: "lclone.hobovm").path))

        // start --ephemeral: a new auto-named clone, deleted when it stops unless set --keep.
        #expect(try run(hobo, ["start", "litest", "--ephemeral"], in: work, environment: env) != 0, "running")
        #expect(try output(hobo, ["stop", "litest"], environment: env).contains("Stopped litest"))
        func startEphemeral() throws -> String {
            let started = try output(hobo, ["start", "litest", "--ephemeral"], environment: env)
            let name = try #require(started.firstMatch(of: /(litest-[0-9a-f]{4}) is running/)?.1, "\(started)")
            return String(name)
        }
        let ephemeral = try startEphemeral()
        defer { _ = try? run(hobo, ["stop", "--force", ephemeral], in: work, environment: env) }
        #expect(try output(hobo, ["list"], environment: env).contains(try Regex("\(ephemeral)\\s+running, ephemeral")))
        #expect(try output(hobo, ["exec", ephemeral, "--", "whoami"], environment: env) == "hobo\n")
        #expect(try output(hobo, ["stop", ephemeral], environment: env).contains("Stopped and deleted \(ephemeral)"))
        #expect(!FileManager.default.fileExists(atPath: vms.appending(path: "\(ephemeral).hobovm").path))
        #expect(!FileManager.default.fileExists(atPath: VMStore(directory: vms).job(for: ephemeral).log.path), "a clean run's log goes too")
        // A guest that shuts itself down is deleted too.
        let selfStopping = try startEphemeral()
        defer { _ = try? run(hobo, ["stop", "--force", selfStopping], in: work, environment: env) }
        _ = try run(hobo, ["exec", selfStopping, "--", "sudo", "-n", "shutdown", "-h", "now"], in: work, environment: env)
        let deadline = Date.now.addingTimeInterval(120)
        while FileManager.default.fileExists(atPath: vms.appending(path: "\(selfStopping).hobovm").path), Date.now < deadline {
            Thread.sleep(forTimeInterval: 2)
        }
        #expect(!FileManager.default.fileExists(atPath: vms.appending(path: "\(selfStopping).hobovm").path))
        let keptClone = try startEphemeral()
        defer { _ = try? run(hobo, ["stop", "--force", keptClone], in: work, environment: env) }
        #expect(try run(hobo, ["set", keptClone, "--keep"], in: work, environment: env) == 0)
        #expect(try output(hobo, ["stop", keptClone], environment: env).contains("Stopped \(keptClone)\n"))
        #expect(try output(hobo, ["list"], environment: env).contains(try Regex("\(keptClone)\\s+stopped\\s")))
        #expect(try run(hobo, ["delete", keptClone, "--yes"], in: work, environment: env) == 0)

        try checkIdleTimeout(hobo: hobo, work: work, vms: vms, env: env)

        #expect(try run(hobo, ["delete", "litest", "--yes"], in: work, environment: env) == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: vms.path).isEmpty)
    }

    /// What hobo-agent (decision 15) does beyond plain exec and cp: directories copy both ways as
    /// `scp -r` would, a cancelled exec ends in the guest, `provision` runs in the VM process, and
    /// none of it needs the guest's network.
    func checkAgent(_ vm: String, hobo: String, work: URL, env: [String: String], nicDown: [String], nicUp: [String]) throws {
        let tree = work.appending(path: "tree")
        try FileManager.default.createDirectory(at: tree.appending(path: "sub"), withIntermediateDirectories: true)
        try "deep\n".write(to: tree.appending(path: "sub/deep.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: tree.appending(path: "link").path, withDestinationPath: "sub/deep.txt")
        // A directory is copied whole without -r (e38fdf4), and -r, habit from cp and scp, still works.
        #expect(try output(hobo, ["cp", tree.path, "\(vm):tree"], environment: env) == "Copied \(tree.path) to \(vm):tree\n")
        #expect(try run(hobo, ["cp", "-r", tree.path, "\(vm):tree-r"], in: work, environment: env) == 0)
        #expect(try output(hobo, ["exec", vm, "--", "cat", "tree-r/sub/deep.txt"], environment: env) == "deep\n")
        #expect(try output(hobo, ["exec", vm, "--", "cat", "tree/link"], environment: env) == "deep\n")
        #expect(try run(hobo, ["cp", "-r", "\(vm):tree", "tree-back"], in: work, environment: env) == 0)
        #expect(try String(contentsOf: work.appending(path: "tree-back/sub/deep.txt"), encoding: .utf8) == "deep\n")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: work.appending(path: "tree-back/link").path) == "sub/deep.txt")
        #expect(try run(hobo, ["cp", "\(vm):/nonexistent", "\(vm):tree/sub/deep.txt", "missing-dir/"], in: work, environment: env) != 0)

        // exec returns when its command exits, though a process it left running still holds its
        // output: the subshell here, since only what follows the && is redirected.
        let holder = try output(hobo, ["exec", vm, "--", "sh", "-c", "true && sleep 300 >/dev/null 2>&1 & echo $!"], environment: env)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(try run(hobo, ["exec", vm, "--", "kill", holder], in: work, environment: env) == 0)

        // rm removes a directory whole, fails for a missing path unless -f, and refuses the home.
        #expect(try output(hobo, ["rm", "\(vm):tree", "\(vm):tree-r"], environment: env) == "Removed 2 paths\n")
        #expect(try run(hobo, ["exec", vm, "--", "test", "-e", "tree"], in: work, environment: env) != 0)
        #expect(try run(hobo, ["rm", "\(vm):tree"], in: work, environment: env) != 0)
        #expect(try run(hobo, ["rm", "-f", "\(vm):tree"], in: work, environment: env) == 0)
        #expect(try run(hobo, ["rm", "-rf", "\(vm):."], in: work, environment: env) != 0)
        #expect(try run(hobo, ["exec", vm, "--", "test", "-d", "."], in: work, environment: env) == 0)

        // ^C on the client ends the command in the guest.
        let sleeper = Process()
        sleeper.executableURL = URL(filePath: hobo)
        sleeper.arguments = ["exec", vm, "--", "sleep", "1234"]
        sleeper.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
        try sleeper.run()
        Thread.sleep(forTimeInterval: 3)
        #expect(try run(hobo, ["exec", vm, "--", "pgrep", "-f", "sleep 1234"], in: work, environment: env) == 0)
        sleeper.interrupt()
        sleeper.waitUntilExit()
        Thread.sleep(forTimeInterval: 2)
        #expect(try run(hobo, ["exec", vm, "--", "pgrep", "-f", "sleep 1234"], in: work, environment: env) != 0)

        // A recipe of its own: provision reads only its steps, but it must still be a whole recipe.
        let recipe = work.appending(path: "provision.toml")
        try (String(contentsOf: work.appending(path: "Hobo.toml"), encoding: .utf8) + """

        [[provision]]
        type = "shell"
        privileged = false
        inline = "echo provisioned as $(whoami) > ~/provisioned"
        """).write(to: recipe, atomically: true, encoding: .utf8)
        #expect(try run(hobo, ["provision", vm, recipe.path], in: work, environment: env) == 0)
        #expect(try output(hobo, ["exec", vm, "--", "cat", "provisioned"], environment: env) == "provisioned as hobo\n")

        // With its network down the guest still answers.
        #expect(try run(hobo, ["exec", vm, "--"] + nicDown, in: work, environment: env) == 0)
        #expect(try output(hobo, ["exec", vm, "--", "echo", "still here"], environment: env) == "still here\n")
        #expect(try run(hobo, ["exec", vm, "--"] + nicUp, in: work, environment: env) == 0)
    }

    /// `hobo ui` on a Windows guest (designs/hobo-ui-linux-windows.md), in an ephemeral clone of the
    /// kept Windows VM (`KeptVM.windows`, in the real store), against Notepad and File Explorer,
    /// checked through their files.
    @Test(.enabled(if: KeptVM.enabled(KeptVM.windows)), .timeLimit(.minutes(20)))
    func windowsUI() throws {
        let hobo = try #require(environment["HOBO_BIN"], "run via make integration-test")
        let source = try KeptVM.source(KeptVM.windows)
        let work = FileManager.default.temporaryDirectory.appending(path: "hobo-windows-ui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let started = try output(hobo, ["start", source, "--ephemeral"], environment: [:])
        let vm = String(try #require(started.firstMatch(of: /(\S+-[0-9a-f]{4}) is running/)?.1, "\(started)"))
        defer { _ = try? run(hobo, ["stop", "--force", vm], in: work) }
        func ui(_ arguments: [String]) throws -> Int32 { try run(hobo, ["ui", vm] + arguments, in: work) }
        func snapshot(_ app: String) throws -> [SnapshotNode] { try uiSnapshot(vm, app: app, hobo: hobo, env: [:]) }
        func powershell(_ command: String, gui: Bool = false) throws -> String {
            try output(hobo, ["exec", vm] + (gui ? ["--gui"] : []) + ["--", "powershell.exe", "-NoProfile", "-Command", command], environment: [:])
        }
        let find = Self.find

        // Notepad: type past the keyboard layout, a real menu bar, Save As through choose.
        _ = try powershell("Start-Process notepad", gui: true)
        #expect(try ui(["wait", "--app", "notepad", "--timeout", "30"]) == 0)
        let text = try #require(find(try snapshot("notepad")) { $0.role == "document" })
        let typed = "Hello, café ✓"
        #expect(try ui(["type", typed, "--into", text.ref, "--app", "notepad"]) == 0)
        // On a failure, what Notepad got instead: lost keys and keys sent elsewhere look alike (#74).
        if try ui(["wait", "--text", typed, "--app", "notepad", "--timeout", "5"]) != 0 {
            let holds = find(try snapshot("notepad")) { $0.role == "document" }?.value
            Issue.record("Notepad's document holds \(holds.map { "\"\($0)\"" } ?? "nothing readable"), not \"\(typed)\"")
        }
        #expect(try output(hobo, ["ui", vm, "menu", "File", "--app", "notepad"], environment: [:]).contains(#""Save as" ctrl+shift+s"#))
        #expect(try ui(["key", "escape", "--app", "notepad"]) == 0)
        #expect(try ui(["scroll", text.ref, "down", "3", "--app", "notepad"]) == 0)
        #expect(try ui(["hover", text.ref, "--app", "notepad"]) == 0)
        #expect(try ui(["menu", "File > Save as", "--app", "notepad"]) == 0)
        #expect(try ui(["choose", #"C:\Users\hobo\Documents\hello.txt"#, "--app", "notepad"]) == 0)
        let saved = try powershell(#"Get-Content -Encoding UTF8 C:\Users\hobo\Documents\hello.txt"#)
        #expect(saved == typed + "\r\n", "the saved file holds \"\(saved)\"")
        #expect(try ui(["click", "--text", "Settings", "--role", "button", "--press", "--app", "notepad"]) == 0)

        // File Explorer, whose folder window is a process of its own beside the shell's: drag a file
        // onto a folder, and find it moved on disk.
        _ = try powershell(#"New-Item -ItemType Directory -Force C:\Users\hobo\DragTest\Folder | Out-Null; Set-Content C:\Users\hobo\DragTest\a.txt x"#)
        _ = try powershell(#"Start-Process explorer C:\Users\hobo\DragTest"#, gui: true)
        let pid = try powershell("""
            foreach ($i in 1..30) {
                $id = (Get-Process explorer | Where-Object MainWindowTitle -like 'DragTest*').Id
                if ($id) { $id; break }
                Start-Sleep 1
            }
            """, gui: true)  // In the desktop session: from session 0, MainWindowTitle is empty.
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Once the folder's window is there: hobo ui starts in a tenth of a second now that exec
        // needs no PowerShell, before Explorer has opened it.
        #expect(try ui(["snapshot", "--app", "explorer"]) == 1, "the shell's explorer and the window's: ambiguous")
        let explorer = "pid:\(pid)"
        #expect(try ui(["wait", "--text", "a", "--app", explorer, "--timeout", "15"]) == 0)
        let files = try snapshot(explorer)
        let file = try #require(find(files) { $0.role == "listitem" && $0.name == "a" })
        let folder = try #require(find(files) { $0.role == "listitem" && $0.name == "Folder" })
        #expect(try ui(["drag", file.ref, folder.ref, "--app", explorer]) == 0)
        #expect(try ui(["wait", "--ref", file.ref, "--gone", "--app", explorer]) == 0)
        #expect(try powershell(#"Test-Path C:\Users\hobo\DragTest\Folder\a.txt"#) == "True\r\n")

        // Reading an app while its windows close: Windows' answer then comes back torn, which failed
        // the drag above with a bare IndexOutOfRangeException now and then (#129). The backend is run
        // by hand, since a hobo ui command reads the tree too few times to land on it.
        let backend = URL(filePath: hobo).deletingLastPathComponent().appending(path: "../share/hobo/UI/hobo-ui-windows.exe").standardized
        let script = work.appending(path: "torn-reads.ps1")
        try Self.tornReads.write(to: script, atomically: true, encoding: .utf8)
        #expect(try run(hobo, ["cp", backend.path, script.path, "\(vm):C:/Users/hobo/DragTest/"], in: work) == 0)
        let reads = try output(hobo, [
            "exec", vm, "--gui", "--", "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass",
            "-File", #"C:\Users\hobo\DragTest\torn-reads.ps1"#,
        ], environment: [:])
        #expect(!reads.contains("error"), "\(reads)")
        let closed = Int(try #require(reads.firstMatch(of: /closed (\d+) windows/)?.1, "\(reads)")) ?? 0
        #expect(closed >= 5, "too few windows closed for the reads to land on one: \(reads)")
    }

    /// Reads a folder window's tree over and over in one session of hobo ui's backend while another
    /// thread closes the window, or every other time kills its process, for 30 seconds, and prints
    /// each answer that is an error. Before #129's fix that was 7 or 8 of them from the closing alone;
    /// a process that goes away makes Windows answer with a COM error (#136).
    private static let tornReads = #"""
        $start = New-Object Diagnostics.ProcessStartInfo C:\Users\hobo\DragTest\hobo-ui-windows.exe
        $start.UseShellExecute = $false; $start.RedirectStandardInput = $true; $start.RedirectStandardOutput = $true
        $ui = [Diagnostics.Process]::Start($start)
        $close = { param($id, $wait, $kill) Start-Sleep -Milliseconds $wait; if ($kill) { Stop-Process -Id $id -Force } else { (Get-Process -Id $id).CloseMainWindow() } }
        $closed = 0
        $end = (Get-Date).AddSeconds(30)
        while ((Get-Date) -lt $end) {
            $before = (Get-Process explorer).Id
            Start-Process explorer C:\Users\hobo\DragTest\Folder
            foreach ($i in 1..200) {
                $window = Get-Process explorer | Where-Object { $before -notcontains $_.Id -and $_.MainWindowHandle -ne 0 } | Select-Object -First 1
                if ($window) { break }
                Start-Sleep -Milliseconds 50
            }
            if (-not $window) { continue }
            $thread = [PowerShell]::Create().AddScript($close).AddArgument($window.Id).AddArgument((Get-Random -Maximum 1500)).AddArgument($closed % 2 -eq 1)
            [void]$thread.BeginInvoke()
            $stop = (Get-Date).AddSeconds(3)
            while ((Get-Date) -lt $stop -and -not $window.HasExited) {
                $ui.StandardInput.WriteLine('{"op":"tree","pid":' + $window.Id + '}')
                $answer = $ui.StandardOutput.ReadLine()
                if ($answer -notlike '{"ok"*') { "error: $answer" }
            }
            if (-not $window.HasExited) { $window.Kill() }
            $closed++
        }
        $ui.StandardInput.Close()
        "closed $closed windows"
        """#

    /// Decision 18 on a real clone of the stopped VM `litest`: a renewal restarts the timeout, a request
    /// outlasting it holds it, `list` shows the countdown without renewing it, and expiry stops and
    /// deletes the clone. `set --keep`, an unreadable `config.json` and `off` each spare a clone past a
    /// timeout that has passed. A maximum life ends a clone that is kept busy (#57).
    private func checkIdleTimeout(hobo: String, work: URL, vms: URL, env: [String: String]) throws {
        func start(_ timeout: String, _ more: [String] = []) throws -> (name: String, text: String) {
            let started = try output(hobo, ["start", "litest", "--ephemeral", "--idle-timeout", timeout] + more, environment: env)
            let name = try #require(started.firstMatch(of: /(litest-[0-9a-f]{4}) is running/)?.1, "\(started)")
            return (String(name), started)
        }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: vms.appending(path: "\(name).hobovm").path) }
        func list() throws -> String { try output(hobo, ["list"], environment: env) }

        #expect(try run(hobo, ["start", "litest", "--idle-timeout", "5m"], in: work, environment: env) != 0, "not ephemeral")

        let (expiring, text) = try start("20s")
        defer { _ = try? run(hobo, ["stop", "--force", expiring], in: work, environment: env) }
        #expect(text.contains("deleted after 20s idle"), "\(text)")
        #expect(try list().contains(try Regex("\(expiring)\\s+running, ephemeral, \\d+s left")))
        Thread.sleep(forTimeInterval: 3)
        let renewed = try output(hobo, ["start", expiring, "--json"], environment: env)
        #expect(renewed.contains(/"idleSecondsRemaining":\s*20\b/), "a renewal restarts the full timeout: \(renewed)")
        #expect(try output(hobo, ["exec", expiring, "--", "sh", "-c", "sleep 30; echo held"], environment: env) == "held\n")
        #expect(exists(expiring), "the exec outlasted the timeout")
        // Polling `list` doesn't keep it alive: the full stop sequence fits well inside this.
        let deadline = Date.now.addingTimeInterval(180)
        while exists(expiring), Date.now < deadline {
            _ = try? list()
            Thread.sleep(forTimeInterval: 2)
        }
        #expect(!exists(expiring), "expired and deleted")

        // A watcher's `exec` every few seconds renews the idle timeout but not the maximum life.
        let (watched, watchedText) = try start("30m", ["--max-life", "40s"])
        defer { _ = try? run(hobo, ["stop", "--force", watched], in: work, environment: env) }
        #expect(watchedText.contains("deleted after 30m idle or 40s running"), "\(watchedText)")
        let lifeDeadline = Date.now.addingTimeInterval(180)
        while exists(watched), Date.now < lifeDeadline {
            _ = try? run(hobo, ["exec", watched, "--", "true"], in: work, environment: env)
            Thread.sleep(forTimeInterval: 3)
        }
        #expect(!exists(watched), "its maximum life ended it however busy")

        let (kept, _) = try start("20s")
        defer { _ = try? run(hobo, ["stop", "--force", kept], in: work, environment: env) }
        #expect(try run(hobo, ["set", kept, "--keep"], in: work, environment: env) == 0)
        Thread.sleep(forTimeInterval: 25)
        #expect(try list().contains(try Regex("\(kept)\\s+running\\s")), "kept: no timeout, and no longer ephemeral")
        #expect(try run(hobo, ["delete", kept, "--force"], in: work, environment: env) == 0)

        // An unreadable config.json can't say the clone wasn't kept, so its expiry deletes nothing.
        let (unreadable, _) = try start("20s")
        defer { _ = try? run(hobo, ["stop", "--force", unreadable], in: work, environment: env) }
        let configFile = vms.appending(path: "\(unreadable).hobovm/config.json")
        let config = try Data(contentsOf: configFile)
        try Data("not json".utf8).write(to: configFile)
        Thread.sleep(forTimeInterval: 25)
        try config.write(to: configFile)
        #expect(try list().contains(try Regex("\(unreadable)\\s+running, ephemeral, \\d+s left")), "still up, and counting again")
        #expect(try output(hobo, ["stop", unreadable], environment: env).contains("Stopped and deleted \(unreadable)"))

        // Without an idle timeout the maximum life still counts; only both off leave no timeout.
        let (untimed, _) = try start("off", ["--max-life", "off"])
        defer { _ = try? run(hobo, ["stop", "--force", untimed], in: work, environment: env) }
        #expect(try list().contains(try Regex("\(untimed)\\s+running, ephemeral, no timeout")))
        #expect(try output(hobo, ["stop", untimed], environment: env).contains("Stopped and deleted \(untimed)"))
    }

    /// The guest's clock reads the host's time, within 5 s. The host is read both sides of the
    /// `exec`, so a slow command isn't taken for a clock that's behind.
    private func checkGuestClock(_ vm: String, hobo: String, env: [String: String]) throws {
        let before = Date.now.timeIntervalSince1970
        let text = try output(hobo, ["exec", vm, "--", "date", "+%s"], environment: env).trimmingCharacters(in: .whitespacesAndNewlines)
        let after = Date.now.timeIntervalSince1970
        let guest = Double(text) ?? 0
        #expect(guest > before - 5 && guest < after + 5, "guest \(text), \(guest - before) s from the host before exec, which took \(after - before) s")
    }

    /// Decision 13 on a running VM, which it leaves running with no snapshots. A live snapshot's VM
    /// runs on past the save, and restoring returns to that moment: the same process, the disk as it
    /// was (read back with the guest's caches dropped, since memory alone would pass), the clock
    /// right. A stopped VM's snapshot brings back only the disk, and stays stopped.
    private func checkSnapshots(vm: String, dropCaches: String, hobo: String, work: URL, env: [String: String]) throws {
        func guest(_ script: String) throws -> String {
            try output(hobo, ["exec", vm, "--", "sh", "-c", script], environment: env).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Not synced, so it is only as safe as a disk cloned at the moment the state was saved.
        let sum = try guest("dd if=/dev/urandom of=$HOME/unsynced bs=1048576 count=20 2>/dev/null; echo before > $HOME/marker; cksum < $HOME/unsynced")
        let sleeper = try guest("nohup sleep 86400 >/dev/null 2>&1 & echo $!")
        func sleeperAlive() throws -> Bool {
            try run(hobo, ["exec", vm, "--", "sh", "-c", "ps -p \(sleeper) -o comm= | grep -qx sleep"], in: work, environment: env) == 0
        }

        let saved = try output(hobo, ["snapshot", "save", vm, "live"], environment: env)
        #expect(saved.contains("Saved snapshot live"), "\(saved)")
        #expect(try sleeperAlive())
        try checkGuestClock(vm, hobo: hobo, env: env)
        #expect(try run(hobo, ["snapshot", "save", vm, "live"], in: work, environment: env) != 0, "tag taken")
        #expect(try output(hobo, ["snapshot", "list", vm], environment: env).contains(/live\s+live/))
        #expect(try output(hobo, ["snapshot", "list", vm, "--json"], environment: env).contains(/^\{\s*"snapshots"/))

        _ = try guest("echo after > $HOME/marker; rm $HOME/unsynced; kill \(sleeper); sync")
        #expect(try run(hobo, ["snapshot", "restore", vm, "live"], in: work, environment: env) != 0, "running, without --force")
        #expect(try guest("cat $HOME/marker") == "after")

        let restored = try output(hobo, ["snapshot", "restore", "--force", vm, "live"], environment: env)
        #expect(restored.contains("\(vm) is running"), "\(restored)")
        #expect(try sleeperAlive())
        try checkGuestClock(vm, hobo: hobo, env: env)
        _ = try guest(dropCaches)
        #expect(try guest("cat $HOME/marker") == "before")
        #expect(try guest("cksum < $HOME/unsynced") == sum)

        // A restore opens no window of its own, but one that was showing comes back with the VM. It
        // opens just after the guest answers SSH, so it may be a moment behind the restore.
        func windowShown() throws -> Bool {
            try output(hobo, ["list"], environment: env).contains(Regex("\(vm)\\s+running \\(window\\)"))
        }
        #expect(try !windowShown())
        try quietView(vm, env: env)
        #expect(try output(hobo, ["snapshot", "restore", "--force", vm, "live"], environment: env).contains("\(vm) is running"))
        let deadline = Date.now.addingTimeInterval(30)
        while try !windowShown(), Date.now < deadline {
            Thread.sleep(forTimeInterval: 1)
        }
        #expect(try windowShown())

        // Restored once, the snapshot is still there to restore again, and suspended it takes --force.
        _ = try guest("echo again > $HOME/marker; sync")
        #expect(try output(hobo, ["suspend", vm], environment: env).contains("Suspended \(vm)"))
        #expect(try output(hobo, ["snapshot", "save", vm, "suspended"], environment: env).contains("Saved snapshot suspended"))
        #expect(try output(hobo, ["list"], environment: env).contains(Regex("\(vm)\\s+suspended")))
        #expect(try run(hobo, ["snapshot", "restore", vm, "live"], in: work, environment: env) != 0, "suspended, without --force")
        #expect(try output(hobo, ["snapshot", "restore", "--force", vm, "live"], environment: env).contains("\(vm) is running"))
        #expect(try guest("cat $HOME/marker") == "before")
        #expect(try output(hobo, ["snapshot", "restore", "--force", vm, "suspended"], environment: env).contains("\(vm) is running"))
        #expect(try guest("cat $HOME/marker") == "again")

        #expect(try output(hobo, ["stop", vm], environment: env).contains("Stopped \(vm)"))
        #expect(try output(hobo, ["snapshot", "save", vm, "cold"], environment: env).contains("disk only"))
        #expect(try run(hobo, ["start", vm], in: work, environment: env) == 0)
        _ = try guest("echo later > $HOME/marker; sync")
        #expect(try output(hobo, ["stop", vm], environment: env).contains("Stopped \(vm)"))
        #expect(try output(hobo, ["snapshot", "restore", vm, "cold"], environment: env).contains("is stopped"))
        #expect(try output(hobo, ["list"], environment: env).contains(Regex("\(vm)\\s+stopped")))
        #expect(try run(hobo, ["start", vm], in: work, environment: env) == 0)
        #expect(try guest("cat $HOME/marker") == "again")

        for tag in ["live", "suspended", "cold"] {
            #expect(try run(hobo, ["snapshot", "delete", vm, tag], in: work, environment: env) == 0)
        }
        #expect(try output(hobo, ["snapshot", "list", vm], environment: env).contains("no snapshots"))
    }

    /// `hobo ui` against TextEdit (left open by the screenshot check) and Finder, whose results are
    /// checked through the apps' own state: the text area's value, a checkbox's, and a file a drag moved.
    private func checkUI(_ vm: String, hobo: String, work: URL, env: [String: String]) throws {
        func ui(_ arguments: [String]) throws -> Int32 { try run(hobo, ["ui", vm] + arguments, in: work, environment: env) }
        func snapshot(_ app: String) throws -> [SnapshotNode] { try uiSnapshot(vm, app: app, hobo: hobo, env: env) }
        let find = Self.find

        #expect(try ui(["wait", "--app", "TextEdit"]) == 0)
        let text = try #require(find(try snapshot("TextEdit")) { $0.role == "textbox" })
        #expect(try ui(["type", "Hello from hobo ui", "--into", text.ref, "--app", "TextEdit"]) == 0)
        #expect(try ui(["wait", "--text", "Hello from hobo ui", "--app", "TextEdit", "--timeout", "5"]) == 0)
        // Refs keep their numbers across snapshots.
        let typed = try #require(find(try snapshot("TextEdit")) { $0.role == "textbox" })
        #expect(typed.ref == text.ref)
        #expect(typed.value == "Hello from hobo ui")

        let bold = try #require(find(try snapshot("TextEdit")) { $0.name == "bold" })
        #expect(bold.checked == false)
        #expect(try ui(["key", "cmd+a"]) == 0)
        #expect(try ui(["click", bold.ref, "--app", "TextEdit"]) == 0)
        #expect(find(try snapshot("TextEdit")) { $0.ref == bold.ref }?.checked == true)
        // A hover moves the pointer and clicks nothing: the pointer is where the guest says the
        // element's centre is, in screenshot pixels, and the checkbox is as it was.
        #expect(try ui(["hover", "100,100"]) == 0)
        #expect(try ui(["hover", bold.ref, "--app", "TextEdit"]) == 0)
        let pointer = try output(hobo, ["exec", vm, "--gui", "--", "osascript", "-l", "JavaScript", "-e", """
            ObjC.import('AppKit'); var p = $.NSEvent.mouseLocation, s = $.NSScreen.mainScreen, k = s.backingScaleFactor;
            Math.round(p.x * k) + ',' + Math.round((s.frame.size.height - p.y) * k)
            """], environment: env).trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",").compactMap { Int($0) }
        let boldFrame = try #require(bold.frame)
        #expect(pointer.count == 2, "\(pointer)")
        if pointer.count == 2 {
            #expect(abs(pointer[0] - (boldFrame.x + boldFrame.width / 2)) <= 2 && abs(pointer[1] - (boldFrame.y + boldFrame.height / 2)) <= 2, "\(pointer) for \(boldFrame)")
        }
        #expect(find(try snapshot("TextEdit")) { $0.ref == bold.ref }?.checked == true)
        // A title TextEdit gives the item only as its menu opens: closed, it still reads "Undo".
        #expect(try output(hobo, ["ui", vm, "menu", "Edit", "--app", "TextEdit"], environment: env).contains(#""Undo Set Font" cmd+z"#))
        #expect(try ui(["scroll", text.ref, "down", "3", "--app", "TextEdit"]) == 0)
        #expect(try ui(["menu", "Format > Font > Show Fonts", "--app", "TextEdit"]) == 0)
        #expect(try output(hobo, ["ui", vm, "menu", "Format", "--app", "TextEdit"], environment: env).contains(#""Make Plain Text" cmd+shift+t"#))
        #expect(try ui(["click", "e99999", "--app", "TextEdit"]) == 1, "an unknown ref fails")
        #expect(try ui(["wait", "--text", "never there", "--app", "TextEdit", "--timeout", "0.5"]) == 1)

        // An app that launches after the wait for it has begun: the wait once went on reading the
        // list of apps it began with, and timed out with the app on screen.
        #expect(try run(hobo, ["exec", vm, "--", "sh", "-c", "(sleep 3; open -a Calculator) >/dev/null 2>&1 &"], in: work, environment: env) == 0)
        #expect(try ui(["wait", "--app", "Calculator", "--timeout", "20"]) == 0)
        #expect(try run(hobo, ["exec", vm, "--", "osascript", "-e", "quit app \"Calculator\""], in: work, environment: env) == 0)

        // Finder's icon view: drag a file onto a folder, and find it moved on disk.
        #expect(try run(hobo, ["exec", vm, "--", "sh", "-c", "mkdir -p ~/DragTest/Folder && touch ~/DragTest/a.txt && open ~/DragTest"], in: work, environment: env) == 0)
        #expect(try ui(["wait", "--text", "a.txt", "--app", "Finder"]) == 0)
        let finder = try snapshot("Finder")
        let file = try #require(find(finder) { $0.role == "img" && $0.name == "a.txt" })
        let folder = try #require(find(finder) { $0.role == "img" && $0.name == "Folder" })
        #expect(try ui(["drag", file.ref, folder.ref, "--app", "Finder"]) == 0)
        #expect(try ui(["wait", "--ref", file.ref, "--gone", "--app", "Finder"]) == 0)
        #expect(try run(hobo, ["exec", vm, "--", "test", "-f", "DragTest/Folder/a.txt"], in: work, environment: env) == 0)
    }

    /// `hobo ui` on a Linux guest (designs/hobo-ui-linux-windows.md) against GNOME Text Editor and
    /// Files, checked through their files: typing past the US layout, a header-bar menu, scrolling,
    /// `choose` through the portal's save dialog, and a drag onto a folder.
    private func checkLinuxUI(_ vm: String, hobo: String, work: URL, env: [String: String]) throws {
        func ui(_ arguments: [String]) throws -> Int32 { try run(hobo, ["ui", vm] + arguments, in: work, environment: env) }
        func snapshot(_ app: String) throws -> [SnapshotNode] { try uiSnapshot(vm, app: app, hobo: hobo, env: env) }
        func gui(_ command: String) throws -> Int32 {
            try run(hobo, ["exec", vm, "--gui", "--", "sh", "-c", "\(command) >/dev/null 2>&1 &"], in: work, environment: env)
        }
        let find = Self.find
        let editor = "org.gnome.TextEditor"

        #expect(try gui("gnome-text-editor") == 0)
        #expect(try ui(["wait", "--app", editor, "--timeout", "30"]) == 0)
        let text = try #require(find(try snapshot(editor)) { $0.role == "textbox" })
        let typed = "Hello, café ✓"
        #expect(try ui(["type", typed, "--into", text.ref, "--app", editor]) == 0)
        #expect(try ui(["wait", "--text", typed, "--app", editor, "--timeout", "5"]) == 0)
        let edited = find(try snapshot(editor)) { $0.ref == text.ref }
        #expect(edited?.value == typed, "\(String(describing: edited))")
        #expect(try ui(["scroll", text.ref, "down", "3", "--app", editor]) == 0)
        #expect(try ui(["hover", text.ref, "--app", editor]) == 0)
        #expect(try ui(["menu", "File > Save", "--app", editor]) == 1, "GNOME apps have no menu bar")
        #expect(try ui(["click", "--text", "Main Menu", "--role", "button", "--app", editor]) == 0)
        #expect(try ui(["click", "--text", "Save As…", "--role", "menuitem", "--app", editor]) == 0)
        #expect(try ui(["wait", "--text", "Save a File", "--app", "org.gnome.Nautilus", "--timeout", "10"]) == 0)
        #expect(try ui(["choose", "~/Documents/hello.txt", "--app", editor]) == 0)
        #expect(try output(hobo, ["exec", vm, "--", "cat", "Documents/hello.txt"], environment: env) == typed + "\n")

        // Files' grid, whose cells are named with their kind: drag a file onto a folder, and find it moved on disk.
        #expect(try run(hobo, ["exec", vm, "--", "sh", "-c", "mkdir -p ~/DragTest/Folder && touch ~/DragTest/a.txt"], in: work, environment: env) == 0)
        #expect(try gui("nautilus ~/DragTest") == 0)
        #expect(try ui(["wait", "--text", "a.txt. File", "--app", "org.gnome.Nautilus", "--timeout", "10"]) == 0)
        let files = try snapshot("org.gnome.Nautilus")
        let file = try #require(find(files) { $0.name == "a.txt. File" })
        let folder = try #require(find(files) { $0.name == "Folder. Folder" })
        #expect(try ui(["drag", file.ref, folder.ref, "--app", "org.gnome.Nautilus"]) == 0)
        #expect(try ui(["wait", "--ref", file.ref, "--gone", "--app", "org.gnome.Nautilus"]) == 0)
        #expect(try run(hobo, ["exec", vm, "--", "test", "-f", "DragTest/Folder/a.txt"], in: work, environment: env) == 0)
    }

    /// What `hobo view` does, but behind every other window and without activating hobo: these
    /// tests run while someone works at the Mac, and must take nothing from them.
    private func quietView(_ vm: String, env: [String: String]) throws {
        let vms = URL(filePath: try #require(env["HOBO_VMS"]))
        let reply = try ControlClient.send(.view(activate: false), to: VMStore(directory: vms).job(for: vm).socket)
        #expect(reply == .accepted, "\(reply)")
    }

    private func uiSnapshot(_ vm: String, app: String, hobo: String, env: [String: String]) throws -> [SnapshotNode] {
        let json = try output(hobo, ["ui", vm, "snapshot", "--app", app, "--all", "--json"], environment: env)
        struct Reply: Decodable { var snapshot: AppSnapshot }
        return try JSONDecoder().decode(Reply.self, from: Data(json.utf8)).snapshot.elements
    }

    private static func find(_ nodes: [SnapshotNode], _ match: (SnapshotNode) -> Bool) -> SnapshotNode? {
        for node in nodes {
            if match(node) { return node }
            if let found = find(node.children, match) { return found }
        }
        return nil
    }

    private func run(_ executable: String, _ arguments: [String], in directory: URL, environment extra: [String: String] = [:]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment.merging(extra) { $1 }
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func output(_ executable: String, _ arguments: [String], environment extra: [String: String]) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.environment = environment.merging(extra) { $1 }
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
