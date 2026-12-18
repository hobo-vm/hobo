# Compiles to native code the .NET Framework assemblies that Windows PowerShell and hobo's own scripts
# load, which Windows leaves to idle-time maintenance that a VM seldom reaches: without it, every
# PowerShell compiles its engine as it starts. Arm64's only: hobo runs nothing on x64 or x86 .NET.
# setup.ps1 starts it to run alongside OOBE, and create runs it again for whatever that didn't
# finish. Run it again after an update to .NET Framework to save the guest waiting for maintenance.
# Prints nothing unless it fails, and then what ngen said, or with -Timings what each took.
param([switch]$Timings)
$ngen = "$env:SystemRoot\Microsoft.NET\FrameworkArm64\v4.0.30319\ngen.exe"
# What a PowerShell running exec.ps1 and a command loads: JSON, command lookup, formatting, a module,
# a process. Then screenshot.ps1's and hobo ui's.
'["x"]' | ConvertFrom-Json | Out-Null
Get-Command cmd | Out-Null
Get-ChildItem $env:SystemRoot | Format-Table | Out-String | Out-Null
Get-Date | Out-String | Out-Null
New-Module {} | Out-Null
[Diagnostics.Process]::GetCurrentProcess() | Out-Null
Add-Type -AssemblyName System.Drawing, System.Windows.Forms, UIAutomationClient, UIAutomationTypes
$failed = $false
foreach ($assembly in [AppDomain]::CurrentDomain.GetAssemblies()) {
    if ($assembly.Location -notmatch '\\GAC_(MSIL|Arm64)\\') { continue }
    $started = Get-Date
    # Its dependencies too, so mscorlib and System come with the first.
    $out = & $ngen install $assembly.Location /nologo 2>&1
    if ($Timings) { '{0} {1,6:N0} ms {2}' -f $started.ToString('HH:mm:ss'), ((Get-Date) - $started).TotalMilliseconds, $assembly.GetName().Name }
    if ($LASTEXITCODE -ne 0) {
        $failed = $true
        $out | Select-Object -Last 5
    }
}
if ($failed) { exit 1 }
