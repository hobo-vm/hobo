import Foundation
import HoboCore
import Testing

/// A clone of the kept Windows VM (`KeptVM.windows`) through everything that behaves differently on
/// Windows: exec and --gui, the clock, screenshots, SSH, copies and rm, cancelling, suspend and
/// resume, a live snapshot, a grown disk, shares and an ephemeral clone. The clone is in a temp
/// `HOBO_VMS`, as `OSBuildTests`' VMs are.
@Suite(.enabled(if: KeptVM.enabled(KeptVM.windows)), .serialized, .oneGuestAtATime)
struct WindowsGuestTests {
    @Test(.timeLimit(.minutes(40)))
    func windowsGuest() throws {
        let hobo = try #require(environment["HOBO_BIN"], "run via make integration-test")
        let work = FileManager.default.temporaryDirectory.appending(path: "hobo-windows-\(UUID().uuidString)")
        let share = work.appending(path: "share")
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let vms = work.appending(path: "vms")
        let session = WindowsSession(hobo: hobo, directory: work, vms: vms)
        var started: [String] = ["vm"]
        defer { for vm in started { _ = try? session.run(["stop", "--force", vm]) } }
        let config = try KeptVM.clone(KeptVM.windows, os: .windows, to: "vm", vms: vms, work: work)
        try #require(try session.run(["start", "vm"]).status == 0)
        let address = try session.run(["ip", "vm"]).text.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(try session.run(["list"]).text.contains(address), "list shows the address")

        func powerShell(_ line: String, gui: Bool = false) throws -> WindowsSession.Result {
            try session.run(["exec", "vm"] + (gui ? ["--gui"] : []) + ["--", "powershell.exe", "-NoProfile", "-Command", line])
        }

        // Plain exec: output, exit statuses, quoting, PowerShell commands, binary output.
        #expect(try session.run(["exec", "vm", "--", "cmd.exe", "/c", "exit 7"]).status == 7)
        #expect(try session.run(["exec", "vm", "--", "nosuchprogram"]).status == 127)
        // A program on PATH, not PowerShell's alias of its name (Invoke-WebRequest).
        #expect(try session.run(["exec", "vm", "--", "curl", "--version"]).text.contains("libcurl"))
        // Found, but not something Windows can start.
        for gui in [[], ["--gui"]] {
            #expect(try session.run(["exec", "vm"] + gui + ["--", #"C:\Windows\win.ini"#]).status == 126, "\(gui)")
        }
        #expect(try session.run(["exec", "vm", "--", "Write-Output", #"it's "quoted""#]).text.contains(#"it's "quoted""#))
        #expect(try session.run(["exec", "vm", "--", "Write-Output", "it\u{2019}s curly"]).text.contains("it\u{2019}s curly"))
        #expect(try session.run(["exec", "vm", "--gui", "--", "Write-Output", "it\u{2019}s curly"]).text.contains("it\u{2019}s curly"))
        #expect(try session.run(["exec", "vm", "--", "Get-Date", "-Format", "yyyy"]).text.count >= 4)
        #expect(try session.run(["exec", "vm", "--", "Get-Item", #"C:\nosuchfile"#]).status == 1)
        // A command far past the 1024 characters the agent's own start allows on a command line (#62).
        let long = String(repeating: "x", count: 5000)
        for gui in [false, true] {
            #expect(try powerShell("'\(long)'.Length", gui: gui).text.contains("5000"), "gui \(gui)")
        }
        let binary = try powerShell("[Console]::OpenStandardOutput().Write([byte[]](0,1,13,10,255),0,5)")
        #expect(binary.data == Data([0, 1, 13, 10, 255]))

        // The guest's clock and zone agree with the host's.
        let guestSeconds = try powerShell("[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()").text.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(abs((Double(guestSeconds) ?? 0) - Date.now.timeIntervalSince1970) < 60)

        // --gui runs on the desktop, comes back with its status, and can drive an app.
        #expect(try Int(powerShell("(Get-Process -Id $PID).SessionId", gui: true).text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 > 0)
        #expect(try session.run(["exec", "vm", "--gui", "--", "cmd.exe", "/c", "exit 9"]).status == 9)
        let automation = #"""
            Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
            Start-Process notepad.exe; Start-Sleep 5
            $root = [Windows.Automation.AutomationElement]::RootElement
            $window = $root.FindFirst('Children', (New-Object Windows.Automation.PropertyCondition([Windows.Automation.AutomationElement]::ClassNameProperty, 'Notepad')))
            $document = $window.FindFirst('Descendants', (New-Object Windows.Automation.PropertyCondition([Windows.Automation.AutomationElement]::ControlTypeProperty, [Windows.Automation.ControlType]::Document)))
            $value = $document.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
            $value.SetValue('typed by automation')
            $value.Current.Value
            """#
        #expect(try powerShell(automation, gui: true).text.contains("typed by automation"))

        // Screenshot: a PNG of the desktop, at virtio-win's viogpudo's fixed size. This sees Windows'
        // desktop, not the window, so it can't tell whether the window is showing it.
        let shot = work.appending(path: "shot.png")
        #expect(try session.run(["screenshot", "vm", "--output", shot.path]).status == 0)
        let png = try Data(contentsOf: shot)
        #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        #expect(png[16..<24] == Data([0, 0, 0x04, 0x00, 0, 0, 0x03, 0x00]), "1024×768")

        // SSH is still there for people.
        let whoami = try session.run(["ssh", "vm", "--", "whoami"])
        #expect(whoami.status == 0 && whoami.text.lowercased().contains("hobo"), "\(whoami)")

        // Copies, both ways, to a Windows path.
        let copy = work.appending(path: "copy.txt")
        try "copied".write(to: copy, atomically: true, encoding: .utf8)
        #expect(try session.run(["cp", copy.path, "vm:C:/Users/hobo/copy.txt"]).status == 0)
        let back = work.appending(path: "back.txt")
        #expect(try session.run(["cp", "vm:C:/Users/hobo/copy.txt", back.path]).status == 0)
        #expect(try String(contentsOf: back, encoding: .utf8) == "copied")
        // rm takes a path rooted without a drive from the root of the home's drive, not from the home.
        #expect(try session.run(["rm", "vm:/Users/hobo/copy.txt"]).status == 0)
        #expect(try session.run(["rm", "vm:C:/Users/hobo/copy.txt"]).status != 0)

        // Cancelling ends the command in the guest, --gui or not.
        for gui in [false, true] {
            let tag = gui ? 7001 : 7000
            let process = try session.start(["exec", "vm"] + (gui ? ["--gui"] : []) + ["--", "powershell.exe", "-Command", "Start-Sleep \(tag)"])
            Thread.sleep(forTimeInterval: 15)
            process.interrupt()
            process.waitUntilExit()
            Thread.sleep(forTimeInterval: 15)
            let left = #"@(Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -match 'Start-Sleep \#(tag)' -and $_.CommandLine -notmatch 'CimInstance' }).Count"#
            #expect(try powerShell(left).text.trimmingCharacters(in: .whitespacesAndNewlines) == "0", "gui \(gui)")
        }

        // Suspend and resume: the guest's watchdog gets the network back. It restarts the adapter
        // once the gateway has missed two pings, a few seconds after `start` returns, so this waits.
        func networkReturns() throws -> Bool {
            for _ in 0..<15 {
                if try powerShell("(Test-NetConnection 8.8.8.8 -Port 53).TcpTestSucceeded").text.contains("True") { return true }
                Thread.sleep(forTimeInterval: 2)
            }
            return false
        }
        #expect(try session.run(["suspend", "vm"]).status == 0)
        #expect(try session.run(["start", "vm"]).status == 0)
        #expect(try networkReturns(), "after a resume")

        // A live snapshot brings back the disk as it was, with a network.
        #expect(try session.run(["snapshot", "save", "vm", "live"]).status == 0)
        #expect(try powerShell(#"'later' | Set-Content C:\later.txt"#).status == 0)
        #expect(try session.run(["snapshot", "restore", "--force", "vm", "live"]).status == 0)
        #expect(try powerShell(#"Test-Path C:\later.txt"#).text.contains("False"))
        #expect(try networkReturns(), "after a snapshot restore")
        #expect(try session.run(["snapshot", "delete", "vm", "live"]).status == 0)
        #expect(try session.run(["stop", "vm"]).status == 0)

        // Growing the disk and a persistent share: Windows still boots, and takes the new space.
        try "from host".write(to: share.appending(path: "host.txt"), atomically: true, encoding: .utf8)
        let diskGB = config.disk >> 30
        #expect(try session.run(["set", "vm", "--disk", "\(diskGB + 16)GB", "--share", share.path]).status == 0)
        try #require(try session.run(["start", "vm"]).status == 0)
        let size = try powerShell("(Get-Volume -DriveLetter C).Size").text.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect((UInt64(size) ?? 0) > (diskGB + 6) << 30, "\(size)")
        #expect(try powerShell(#"Get-Content Z:\share\host.txt"#).text.contains("from host"))
        #expect(try powerShell(#"'from guest' | Set-Content Z:\share\guest.txt"#).status == 0)
        #expect(FileManager.default.fileExists(atPath: share.appending(path: "guest.txt").path))
        #expect(try session.run(["stop", "vm"]).status == 0)

        // A read-only share for one run.
        let readOnly = work.appending(path: "readonly")
        try FileManager.default.createDirectory(at: readOnly, withIntermediateDirectories: true)
        try "kept".write(to: readOnly.appending(path: "kept.txt"), atomically: true, encoding: .utf8)
        try #require(try session.run(["start", "vm", "--share", "\(readOnly.path):ro"]).status == 0)
        #expect(try powerShell(#"Set-Content Z:\readonly\denied.txt 'x'"#).status != 0)
        #expect(try powerShell(#"Test-Path Z:\readonly\kept.txt"#).text.contains("True"))
        #expect(try session.run(["stop", "vm"]).status == 0)

        // An ephemeral clone goes when it stops.
        let ephemeral = try session.run(["start", "vm", "--ephemeral", "--json"])
        #expect(ephemeral.status == 0)
        let name = try #require(ephemeral.text.firstMatch(of: /"name":"([^"]+)"/)?.1)
        started.append(String(name))
        #expect(try session.run(["stop", String(name)]).status == 0)
        #expect(!(try session.run(["list"]).text.contains(String(name))))
    }
}

/// Runs the signed hobo against a store of the test's own.
struct WindowsSession {
    struct Result: CustomStringConvertible {
        var status: Int32
        var data: Data
        /// What hobo wrote to stderr, for a failed expectation to show.
        var error: Data
        var text: String { String(decoding: data, as: UTF8.self) }
        var description: String {
            "status \(status), stdout \(text.debugDescription), stderr \(String(decoding: error, as: UTF8.self).debugDescription)"
        }
    }

    var hobo: String
    var directory: URL
    var vms: URL

    func start(_ arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = URL(filePath: hobo)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment.merging(["HOBO_VMS": vms.path]) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        return process
    }

    func run(_ arguments: [String]) throws -> Result {
        let process = Process()
        process.executableURL = URL(filePath: hobo)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment.merging(["HOBO_VMS": vms.path]) { $1 }
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        // stderr goes to a file, so it can't fill a pipe while stdout is read.
        let errorFile = FileManager.default.temporaryDirectory.appending(path: "hobo-stderr-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: errorFile.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: errorFile) }
        let errorHandle = try FileHandle(forWritingTo: errorFile)
        defer { try? errorHandle.close() }
        process.standardError = errorHandle
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let error = (try? Data(contentsOf: errorFile)) ?? Data()
        // Still in the test's log, as when hobo wrote there itself.
        FileHandle.standardError.write(error)
        return Result(status: process.terminationStatus, data: data, error: error)
    }
}
