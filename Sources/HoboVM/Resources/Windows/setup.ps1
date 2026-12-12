# The guest conventions for a Windows guest, run once as SYSTEM before the first logon: the host's
# time zone, OpenSSH Server with PowerShell as its shell, the insecure key, no sleep or lock screen,
# shares and the network watchdog. finish-setup.ps1 does the rest, after Windows' own first-run setup
# has finished.
$ErrorActionPreference = 'Stop'
$hobo = 'C:\ProgramData\Hobo'

# Hobo's own scripts run through hobo-agent, and provision steps as scripts, which Windows refuses by default.
Set-ExecutionPolicy Bypass -Scope LocalMachine -Force

# PowerShell's native images (precompile.ps1), under a minute's work, started now to run alongside
# OOBE, which restarts the machine a minute or so after it logs on whatever the guest is doing.
# Create runs it again, which finishes whatever the restart cut short.
try {
    Start-Process powershell.exe -NoNewWindow -RedirectStandardOutput "$hobo\precompile.log" `
        -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File $hobo\precompile.ps1 -Timings"
} catch {
    "Couldn't start precompiling: $_"
}

# The host's time zone, from timezone.txt: its Windows name (or its own, if it has none), then a line
# for each of some moments over the coming year, its Unix time and the zone's offset from UTC then, in
# seconds. A Windows that doesn't know the name takes the first zone it has whose clock agrees at every
# moment, and UTC if none does.
$timeZone = Get-Content "$hobo\timezone.txt"
$zones = Get-TimeZone -ListAvailable
$zone = $zones | Where-Object Id -eq $timeZone[0]
if (-not $zone) {
    $moments = $timeZone | Select-Object -Skip 1 | ForEach-Object {
        $time, $offset = $_ -split ' '
        [pscustomobject]@{ At = [DateTimeOffset]::FromUnixTimeSeconds([long]$time); Offset = [double]$offset }
    }
    $zone = $zones | Where-Object {
        $candidate = $_
        -not ($moments | Where-Object { $candidate.GetUtcOffset($_.At).TotalSeconds -ne $_.Offset })
    } | Select-Object -First 1
}
if (-not $zone) { $zone = Get-TimeZone -Id UTC }
Set-TimeZone -Id $zone.Id
"Time zone: $($zone.Id), for the host's $($timeZone[0])"

function Install-Msi([string]$Pattern, [string[]]$Options = @()) {
    $msi = Get-ChildItem "$hobo\$Pattern" | Select-Object -First 1
    $install = Start-Process msiexec.exe -Wait -PassThru -ArgumentList (@('/i', "`"$($msi.FullName)`"", '/qn', '/norestart') + $Options)
    if ($install.ExitCode -ne 0) { throw "$($msi.Name) exited with $($install.ExitCode)" }
    Remove-Item $msi.FullName
}

Install-Msi 'OpenSSH-*.msi' 'ADDLOCAL=Server,Client'
# Off until finish-setup.ps1, which turns it on with hobo-agent, whose answering says setup has finished.
Stop-Service sshd -ErrorAction SilentlyContinue
Set-Service sshd -StartupType Disabled
New-NetFirewallRule -Name hobo-sshd -DisplayName 'OpenSSH Server (Hobo)' -Direction Inbound `
    -Protocol TCP -LocalPort 22 -Action Allow -Profile Any | Out-Null
New-Item -Force HKLM:\SOFTWARE\OpenSSH | Out-Null
Set-ItemProperty HKLM:\SOFTWARE\OpenSSH DefaultShell 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'

# hobo is an administrator, so sshd reads this file, which only Administrators and SYSTEM may write.
$keys = 'C:\ProgramData\ssh\administrators_authorized_keys'
Copy-Item "$hobo\authorized_keys" $keys -Force
icacls.exe $keys /inheritance:r /grant '*S-1-5-32-544:F' /grant '*S-1-5-18:F' | Out-Null

powercfg /change standby-timeout-ac 0
powercfg /change monitor-timeout-ac 0
powercfg /hibernate off
New-Item -Force HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization | Out-Null
Set-ItemProperty HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization NoLockScreen 1 -Type DWord

# Shares: virtio-win's service mounts the VM's virtio-fs device on Z:, with each share a folder there,
# so ones added later appear with nothing changed here. The device is always attached.
Install-Msi 'winfsp-*.msi'
sc.exe create VirtioFsSvc binPath= "$hobo\virtiofs.exe" start= auto depend= 'WinFsp.Launcher/VirtioFsDrv' DisplayName= 'Virtio FS Service' | Out-Null
if ($LASTEXITCODE -ne 0) { throw "creating the share service exited with $LASTEXITCODE" }
Start-Service VirtioFsSvc

# Restarts the NIC after a resume (network-watchdog.ps1).
$action = New-ScheduledTaskAction -Execute powershell.exe -Argument "-NoProfile -ExecutionPolicy Bypass -File $hobo\network-watchdog.ps1"
$trigger = New-ScheduledTaskTrigger -AtStartup
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit 0 -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName hobo-network-watchdog -Action $action -Trigger $trigger -Settings $settings -User SYSTEM -RunLevel Highest | Out-Null
Start-ScheduledTask -TaskName hobo-network-watchdog

$action = New-ScheduledTaskAction -Execute powershell.exe -Argument "-NoProfile -ExecutionPolicy Bypass -File $hobo\finish-setup.ps1"
Register-ScheduledTask -TaskName hobo-finish-setup -Action $action -Trigger $trigger -Settings $settings -User SYSTEM -RunLevel Highest | Out-Null
# Volatile, so that it's gone after a restart: finish-setup.ps1 tells from it whether one has happened.
[void][Microsoft.Win32.Registry]::LocalMachine.CreateSubKey('SOFTWARE\Hobo\SetupBoot', $true, [Microsoft.Win32.RegistryOptions]::Volatile)
Start-ScheduledTask -TaskName hobo-finish-setup
