import Foundation

/// The commands Hobo sends a Windows guest, which hobo-agent runs with PowerShell, as Windows' sshd
/// does with Hobo's `DefaultShell`. The agent hands PowerShell each one in a file, not on its
/// command line, so a command may be long and needs no escaping. The scripts it names
/// were installed by create (`Sources/HoboVM/Resources/Windows`).
public enum WindowsGuest {
    public static let scriptsDirectory = #"C:\ProgramData\Hobo"#
    /// hobo-agent's stub, in `scriptsDirectory`.
    public static let agentFile = "hobo-agent.exe"
    /// A guest path for files a create or provision step uploads.
    public static let temporaryDirectory = "C:/Windows/Temp"

    public static let shutdownCommand = "shutdown.exe /s /t 0"
    /// e.g. `Windows 11 Pro on Arm (26300)`. Virtualization runs only arm64 guests, so the
    /// architecture is written in rather than read: it tells an agent to pick arm64 downloads.
    public static let versionCommand =
        "$o = Get-CimInstance Win32_OperatingSystem; ($o.Caption -replace '^Microsoft ', '') + ' on Arm (' + $o.BuildNumber + ')'"
    /// `Update-HostStorageCache` first: Windows may not have noticed the disk grew. A partition
    /// already filling the disk is left alone, so that repeating this is safe.
    public static let growDiskCommand = """
        $ErrorActionPreference = 'Stop'; Update-HostStorageCache; $max = (Get-PartitionSupportedSize -DriveLetter C).SizeMax; \
        if ((Get-Partition -DriveLetter C).Size -lt $max) { Resize-Partition -DriveLetter C -Size $max }
        """
    /// Drops what the build left, then hands the freed blocks back to the ASIF.
    public static let cleanupCommand = """
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue C:\\Windows\\Temp\\*, $env:TEMP\\*; \
        Optimize-Volume -DriveLetter C -ReTrim
        """

    /// `precompile.ps1`, which create runs before the recipe's steps: the .NET Framework assemblies
    /// PowerShell and Hobo's scripts load, compiled to native code, so a PowerShell starts in about
    /// 150 ms rather than 500. It fails, saying why, if any of them couldn't be compiled.
    public static let precompileCommand = script("precompile.ps1")

    /// `hobo exec` of `command`, through `exec.ps1`, in the desktop session or not as the agent
    /// starts it.
    public static func execCommand(_ command: [String]) -> String {
        script("exec.ps1", encoded(command))
    }

    /// Sets the clock to `date`. PowerShell turns the UTC time into local time itself.
    public static func setClockCommand(_ date: Date) -> String {
        "Set-Date -Date ([DateTime]::new(\(ticks(date)), [DateTimeKind]::Utc).ToLocalTime()) | Out-Null"
    }

    /// `display-follower.ps1 -Once`, run in the desktop session by create: sets the desktop to the
    /// display's size, which Windows remembers.
    public static let setDisplayCommand = ["powershell.exe", "-NoProfile", "-File", "\(scriptsDirectory)\\display-follower.ps1", "-Once"]
    /// Registers the logon task that runs `display-follower.ps1` in `hobo`'s desktop session from
    /// then on. `conhost --headless` keeps a console window off the desktop.
    public static let followDisplayCommand = """
        $ErrorActionPreference = 'Stop'; \
        $action = New-ScheduledTaskAction -Execute conhost.exe -Argument '--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File \(scriptsDirectory)\\display-follower.ps1'; \
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User hobo; \
        $principal = New-ScheduledTaskPrincipal -UserId hobo -LogonType Interactive -RunLevel Highest; \
        $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit 0 -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries; \
        Register-ScheduledTask -TaskName hobo-display-follower -Action $action -Trigger $trigger -Principal $principal -Settings $settings | Out-Null
        """

    public static let screenshotCommand = ["powershell.exe", "-NoProfile", "-File", "\(scriptsDirectory)\\screenshot.ps1"]

    /// A guest computer name for the VM: Windows allows 15 characters, of letters, digits and
    /// hyphens, and not all of them digits. Its host-side name stays what it was.
    public static func computerName(for vmName: String) -> String {
        let mapped = String(vmName.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }).prefix(15)
        let trimmed = mapped.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if trimmed.isEmpty { return "hobo" }
        return trimmed.allSatisfy(\.isNumber) ? "hobo-\(trimmed.prefix(10))" : trimmed
    }

    /// A shell step's script as Windows PowerShell must receive it, or nil to send the file as it is.
    /// PowerShell reads a script with no byte order mark in the system's code page, which mangles
    /// UTF-8, so one that is valid UTF-8 gets a mark. One marked UTF-16, or in some other encoding, is
    /// what its author chose and goes unchanged.
    public static func powerShellScript(_ file: Data) -> String? {
        if file.starts(with: [0xFF, 0xFE]) || file.starts(with: [0xFE, 0xFF]) { return nil }
        let mark: [UInt8] = [0xEF, 0xBB, 0xBF]
        let body = file.starts(with: mark) ? file.dropFirst(mark.count) : file
        return String(data: Data(body), encoding: .utf8).map(powerShellScript)
    }

    /// `powerShellScript(_:)` for text Hobo already has as a string.
    public static func powerShellScript(_ text: String) -> String { "\u{FEFF}" + text }

    /// A command as `common.ps1` reads it: base64 of a JSON array, needing no PowerShell quoting.
    static func encoded(_ command: [String]) -> String {
        // An array of strings always encodes.
        (try! JSONEncoder().encode(command)).base64EncodedString()
    }

    /// `exit`, since `powershell -c` otherwise turns the script's exit status into 0 or 1.
    private static func script(_ name: String, _ arguments: String...) -> String {
        (["& '\(scriptsDirectory)\\\(name)'"] + arguments.map { "'\($0)'" }).joined(separator: " ") + "; exit $LASTEXITCODE"
    }

    /// .NET ticks: 100 ns since 0001-01-01 UTC, which is 62135596800 seconds before the Unix epoch.
    private static func ticks(_ date: Date) -> Int64 {
        (Int64(date.timeIntervalSince1970) + 62_135_596_800) * 10_000_000
    }
}
