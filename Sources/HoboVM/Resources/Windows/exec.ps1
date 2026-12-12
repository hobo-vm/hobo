# hobo exec: runs a command with this process's own stdin, stdout and stderr, so its output stays
# byte for byte what it wrote, and exits with its status. A program runs as a child; anything else
# PowerShell knows runs in this PowerShell when it can, or a new one (Resolve-Command).
param([string]$Encoded)
$ProgressPreference = 'SilentlyContinue'
. "$PSScriptRoot\common.ps1"

$arguments = Read-Command $Encoded
$command = Resolve-Command $arguments
if (-not $command) {
    [Console]::Error.WriteLine("$($arguments[0]): not found")
    exit 127
}
if ($command.Line -and (Enter-CommandScope)) {
    # In a module of its own, whose scope's parent is the global one, where a new PowerShell runs its
    # command line: nothing of this script's is in sight. An exit in the line ends this script with
    # the status the line gives. Out-Default here, as a new PowerShell has it at the end of its
    # command line, ends the output as that one would.
    & (New-Module {}) ([ScriptBlock]::Create($command.Line)) | Out-Default
    exit 0
}
$start = New-Object Diagnostics.ProcessStartInfo
$start.FileName = $command.Program
$start.Arguments = $command.Arguments
$start.UseShellExecute = $false
try {
    $process = [Diagnostics.Process]::Start($start)
} catch {
    [Console]::Error.WriteLine((Format-StartFailure $arguments[0] $_))
    exit 126
}
$process.WaitForExit()
exit $process.ExitCode
