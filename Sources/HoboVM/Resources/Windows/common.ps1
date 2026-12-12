# What exec.ps1 needs. A command arrives as base64 of a JSON array of its arguments, which needs no
# PowerShell quoting.

# Commands inherit this console, whose code page would otherwise turn their non-ASCII output into `?` or
# worse on its way to the host. Only this session's console: the guest's locale stays what a real install's is.
$utf8 = New-Object Text.UTF8Encoding($false)
[Console]::OutputEncoding = $utf8
[Console]::InputEncoding = $utf8

function Read-Command([string]$Encoded) {
    $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Encoded))
    return @($json | ConvertFrom-Json)
}

# What to report when a command was found but wouldn't start, which exits 126. Windows' own words
# for a command line that is too long don't say what the limit is.
function Format-StartFailure([string]$Name, $Failure) {
    $inner = $Failure.Exception.InnerException
    if ($inner.NativeErrorCode -eq 206) {
        return "${Name}: the command is longer than the 32767 characters Windows allows on a command line"
    }
    return "${Name}: $($inner.Message)"
}

# Quotes one argument the way CommandLineToArgvW, and so nearly every Windows program, reads it:
# backslashes only need doubling where they run into a quote.
function Format-Argument([string]$Argument) {
    if ($Argument -ne '' -and $Argument -notmatch '[\s"]') { return $Argument }
    $escaped = [regex]::Replace($Argument, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)\z', '$1$1')
    return '"' + $escaped + '"'
}

# The program to start and its command line. A program or a script runs as itself. Anything else
# PowerShell knows (Get-Process, dir) has no file to start, so PowerShell runs it: the line it runs,
# and a new PowerShell to run it in, unless this one can (Enter-CommandScope).
function Resolve-Command([string[]]$Arguments) {
    $found = Get-Command $Arguments[0] -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $found) { return $null }
    $rest = @($Arguments | Select-Object -Skip 1)
    if ($found.CommandType -eq 'Application') {
        return @{ Program = $found.Source; Arguments = (@($rest | ForEach-Object { Format-Argument $_ }) -join ' ') }
    }
    # Quoted except for what looks like a parameter name, which PowerShell would otherwise take for a value.
    # PowerShell ends a single-quoted string at any of these four quotes as well as at the plain one.
    $words = @($Arguments | ForEach-Object { if ($_ -cmatch '^-[A-Za-z][A-Za-z0-9]*:?$') { $_ } else { "'" + [regex]::Replace($_, "['\u2018\u2019\u201A\u201B]", '$0$0') + "'" } })
    # $? is read straight away, since evaluating the if's condition resets it.
    $line = '$ProgressPreference = ''SilentlyContinue''; & ' + ($words -join ' ') + '; $failed = -not $?; if ($null -ne $LASTEXITCODE) { exit $LASTEXITCODE } elseif ($failed) { exit 1 }'
    # Not -EncodedCommand, which reports errors as CLIXML when its input is redirected.
    return @{
        # Write-Error reports where it was called from, which would be exec.ps1 here and is nowhere in
        # a PowerShell of its own.
        Line = $(if ($found.Name -ne 'Write-Error') { $line })
        Program = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
        Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command " + (Format-Argument $line)
    }
}

# Makes this PowerShell what the new one Resolve-Command describes would be, so that a PowerShell
# command can run here, which saves starting one (a few hundred ms), and says whether it could.
# The new one has -NoProfile, so not where this one ran a profile. -NonInteractive is a field of
# the console host's, which makes a command that reads or prompts fail rather than wait for input
# that will never come; it has no public setter, so this sets the field (Windows PowerShell 5.1
# is no longer changing), and leaves the command to a new PowerShell if it isn't there.
# -ExecutionPolicy Bypass is the process scope's policy, which is this variable.
function Enter-CommandScope {
    $profiles = $PROFILE.AllUsersAllHosts, $PROFILE.AllUsersCurrentHost, $PROFILE.CurrentUserAllHosts, $PROFILE.CurrentUserCurrentHost
    if (@($profiles | Where-Object { $_ -and (Test-Path -LiteralPath $_) }).Count) { return $false }
    $flags = [Reflection.BindingFlags]'Instance, NonPublic'
    $ui = $Host.UI.GetType().GetField('externalUI', $flags)
    if (-not $ui) { return $false }
    $ui = $ui.GetValue($Host.UI)
    $nonInteractive = $ui.GetType().GetField('throwOnReadAndPrompt', $flags)
    if (-not $nonInteractive -or $nonInteractive.FieldType -ne [bool]) { return $false }
    $nonInteractive.SetValue($ui, $true)
    $env:PSExecutionPolicyPreference = 'Bypass'
    # As a new PowerShell's command line would find them.
    $global:ProgressPreference = 'SilentlyContinue'
    Remove-Variable LASTEXITCODE -Scope Global -ErrorAction Ignore
    # The agent's (powerShellRunningFile).
    Remove-Variable hoboLine -Scope Global -ErrorAction Ignore
    $global:Error.Clear()
    return $true
}
