package main

import (
	"strings"
)

// A Windows exec's command resolved without PowerShell (`hobo-agent exec`, exec_windows.go).
// exec.ps1 resolves a command with Get-Command, which takes about a second to start PowerShell
// for; this finds the program on PATH that Windows starts as it is, and leaves every other
// command to exec.ps1. A program wins over a PowerShell alias of its name (`curl` is curl.exe,
// not Invoke-WebRequest), as on macOS and Linux, which have no aliases. Platform neutral, with
// Windows' path rules spelled out, so that it is tested on the host.

// directExtensions are what CreateProcess starts as itself. A .bat or .cmd goes through cmd.exe,
// and the rest of PATHEXT through their file associations, so those are left to exec.ps1.
var directExtensions = map[string]bool{".exe": true, ".com": true}

// execResolver finds a command's program the way Get-Command would, or says to ask it.
type execResolver struct {
	path    string            // the user's PATH
	pathExt string            // the user's PATHEXT
	isFile  func(string) bool // whether a path is a file (not a directory)
}

// resolve gives the program on PATH for argv[0], when it is an .exe or .com; ok is false when
// argv[0] is a script, a batch file, a relative path or not on PATH (a cmdlet, say).
func (r execResolver) resolve(argv []string) (program string, ok bool) {
	if len(argv) == 0 {
		return "", false
	}
	name := argv[0]
	// Wildcards Get-Command expands; a quote or a dollar sign that would mean something to
	// PowerShell first. A hyphen is no reason: cmdlets (Get-Date) aren't on PATH anyway.
	if name == "" || strings.ContainsAny(name, "*?[]`'\"$;&|(){}<>,@#") {
		return "", false
	}
	if isWindowsAbsolute(name) {
		if directExtensions[windowsExtension(name)] && r.isFile(name) {
			return name, true
		}
		return "", false
	}
	// A relative path is from PowerShell's working directory: exec.ps1's to resolve.
	if strings.ContainsAny(name, `\/:`) {
		return "", false
	}
	var candidates []string
	if ext := windowsExtension(name); ext != "" {
		candidates = []string{name}
	} else {
		// A script of the name is PowerShell's to run, wherever it is on PATH relative to a program.
		candidates = append(candidates, name+".ps1")
		for _, ext := range strings.Split(r.pathExt, ";") {
			// Lower-case, as programs' names nearly always are on disk, where Get-Command reads them.
			if ext = strings.ToLower(strings.TrimSpace(ext)); ext != "" {
				candidates = append(candidates, name+ext)
			}
		}
	}
	// Directory by directory, as Get-Command searches: the first directory with any candidate
	// decides, and only a program there that starts as itself is taken.
	for _, dir := range strings.Split(r.path, ";") {
		dir = strings.Trim(strings.TrimSpace(dir), `"`)
		if dir == "" {
			continue
		}
		for _, candidate := range candidates {
			full := strings.TrimRight(dir, `\/`) + `\` + candidate
			if !r.isFile(full) {
				continue
			}
			if directExtensions[windowsExtension(candidate)] {
				return full, true
			}
			return "", false
		}
	}
	return "", false
}

// powerShellPathExt is the PATHEXT Get-Command searches with, given the user's: Windows
// PowerShell adds .CPL, so it finds a control panel item of the name too, which only it can run.
func powerShellPathExt(pathExt string) string {
	if pathExt == "" {
		pathExt = ".COM;.EXE;.BAT;.CMD"
	}
	if !strings.Contains(strings.ToUpper(";"+pathExt+";"), ";.CPL;") {
		pathExt += ";.CPL"
	}
	return pathExt
}

// isWindowsAbsolute: C:\x, C:/x or \\server\share\x.
func isWindowsAbsolute(path string) bool {
	if strings.HasPrefix(path, `\\`) || strings.HasPrefix(path, `//`) {
		return true
	}
	return len(path) >= 3 && path[1] == ':' && (path[2] == '\\' || path[2] == '/') &&
		(path[0]|0x20 >= 'a' && path[0]|0x20 <= 'z')
}

// windowsExtension is a file name's last extension, lower-cased, or "" without one.
func windowsExtension(path string) string {
	base := path[strings.LastIndexAny(path, `\/:`)+1:]
	if i := strings.LastIndexByte(base, '.'); i > 0 {
		return strings.ToLower(base[i:])
	}
	return ""
}

// formatArgument quotes one argument as exec.ps1's Format-Argument does (common.ps1): the way
// CommandLineToArgvW, and so nearly every Windows program, reads it back.
func formatArgument(argument string) string {
	if argument != "" && !strings.ContainsAny(argument, " \t\n\v\f\r\"") {
		return argument
	}
	var b strings.Builder
	b.WriteByte('"')
	backslashes := 0
	for _, c := range argument {
		switch c {
		case '\\':
			backslashes++
			continue
		case '"':
			// Backslashes running into a quote are doubled, and the quote escaped.
			b.WriteString(strings.Repeat(`\`, backslashes*2+1))
		default:
			b.WriteString(strings.Repeat(`\`, backslashes))
		}
		backslashes = 0
		b.WriteRune(c)
	}
	// And those before the closing quote.
	b.WriteString(strings.Repeat(`\`, backslashes*2))
	b.WriteByte('"')
	return b.String()
}

// directCommandLine is the command line exec.ps1's Process.Start gives a program: its path
// quoted, as .NET Framework always quotes it, then the arguments.
func directCommandLine(program string, args []string) string {
	line := `"` + program + `"`
	quoted := make([]string, len(args))
	for i, arg := range args {
		quoted[i] = formatArgument(arg)
	}
	if joined := strings.Join(quoted, " "); joined != "" {
		line += " " + joined
	}
	return line
}
