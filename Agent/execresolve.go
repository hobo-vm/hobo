package main

import (
	"strings"
)

// A Windows exec's command resolved without PowerShell (`hobo-agent exec`, exec_windows.go).
// exec.ps1 resolves a command with Get-Command, which takes about a second to start PowerShell
// for; this resolves the commands it would certainly resolve to a program Windows starts as it
// is, and leaves every other to exec.ps1, so that what runs is the same either way. Platform
// neutral, with Windows' path rules spelled out, so that it is tested on the host.

// directExtensions are what CreateProcess starts as itself. A .bat or .cmd goes through cmd.exe,
// and the rest of PATHEXT through their file associations, so those are left to exec.ps1.
var directExtensions = map[string]bool{".exe": true, ".com": true}

// execResolver finds a command's program the way Get-Command would, or says to ask it.
type execResolver struct {
	path    string                 // the user's PATH
	pathExt string                 // the user's PATHEXT
	isFile  func(string) bool      // whether a path is a file (not a directory)
	shadows func(name string) bool // whether PowerShell has a command of that name
}

// resolve gives the program Get-Command would pick for argv[0], when it is certainly an .exe or
// .com that PowerShell has no alias, function or cmdlet in front of; ok is false otherwise.
func (r execResolver) resolve(argv []string) (program string, ok bool) {
	if len(argv) == 0 {
		return "", false
	}
	name := argv[0]
	// Wildcards Get-Command expands; a hyphen as cmdlets' Verb-Noun has; a quote or a dollar sign
	// that would mean something to PowerShell first.
	if name == "" || strings.ContainsAny(name, "*?[]`'\"$-;&|(){}<>,@#") {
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
	lower := strings.ToLower(name)
	if r.shadows(lower) {
		return "", false
	}
	var candidates []string
	if ext := windowsExtension(lower); ext != "" {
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

// isPowerShellCommand says whether Windows PowerShell 5.1, with no profile, has an alias,
// function or cmdlet of this lower-cased name with no hyphen in it: one Get-Command would pick
// before a program on PATH. Listed on Windows 11 build 26200 with
//
//	Get-Command -CommandType Alias,Function,Filter,Cmdlet | ? Name -notmatch '-' | % Name
//
// less the drive functions (C: and the like), which a name without a colon can't be. Windows
// PowerShell 5.1 no longer changes; a module installed later that adds such a name would be
// passed by, which is why a name only ever goes straight to a program that is an .exe or .com.
func isPowerShellCommand(name string) bool { return powerShellCommands[name] }

var powerShellCommands = func() map[string]bool {
	names := []string{
		"%", "?", "ac", "afterall", "aftereach", "algm", "asnp", "beforeall", "beforeeach", "blsmba",
		"blsmbclas", "cat", "cd", "cd..", "cd\\", "cfs", "chdir", "clc", "clear", "clhy", "cli", "clp",
		"cls", "clv", "cmpcfg", "cnsn", "compare", "configuration", "context", "copy", "cp", "cpi", "cpp",
		"cssmbo", "cssmbse", "curl", "cvpa", "dbp", "del", "describe", "diff", "dir", "dlu", "dnsn",
		"dsmbd", "ebp", "echo", "elu", "epal", "epcsv", "epsn", "erase", "esmbd", "etsn", "exsn", "fc",
		"fhx", "fimo", "fl", "foreach", "ft", "fw", "gal", "gbp", "gc", "gcai", "gcb", "gcfg", "gcfgs",
		"gci", "gcim", "gcls", "gcm", "gcms", "gcs", "gdr", "ghy", "gi", "gin", "gip", "gjb", "gl",
		"glcm", "glg", "glgm", "glu", "gm", "gmo", "gp", "gps", "gpv", "group", "grsmba", "grsmbclas",
		"gsmba", "gsmbb", "gsmbc", "gsmbcc", "gsmbccm", "gsmbclas", "gsmbcn", "gsmbd", "gsmbgm", "gsmbm",
		"gsmbmc", "gsmbo", "gsmbs", "gsmbsap", "gsmbsc", "gsmbscm", "gsmbscp", "gsmbse", "gsmbsn",
		"gsmbt", "gsmbw", "gsn", "gsnp", "gsv", "gtz", "gu", "gv", "gwmi", "h", "help", "history", "icim",
		"icm", "iex", "ihy", "ii", "importsystemmodules", "in", "inmo", "inmodulescope", "ipal", "ipcsv",
		"ipmo", "ipsn", "irm", "iru", "ise", "it", "iwmi", "iwr", "kill", "lp", "ls", "man", "md",
		"measure", "mi", "mkdir", "mock", "more", "mount", "move", "mp", "msmbw", "mv", "nal", "ncim",
		"ncms", "ncso", "ndr", "ni", "nlg", "nlu", "nmo", "npssc", "nsmbccm", "nsmbgm", "nsmbm", "nsmbs",
		"nsmbsap", "nsmbscm", "nsmbt", "nsn", "nv", "nwsn", "ogv", "oh", "oss", "pause", "pbcfg", "pfn",
		"popd", "prompt", "ps", "psconsolehostreadline", "pumo", "pushd", "pwd", "r", "rbp", "rcie",
		"rcim", "rcjb", "rcms", "rcsn", "rd", "rdr", "ren", "ri", "rjb", "rksmba", "rksmbclas", "rlg",
		"rlgm", "rlu", "rm", "rmdir", "rmo", "rni", "rnlg", "rnlu", "rnp", "rp", "rsmbb", "rsmbc",
		"rsmbcc", "rsmbccm", "rsmbgm", "rsmbm", "rsmbs", "rsmbsap", "rsmbsc", "rsmbscm", "rsmbt", "rsn",
		"rsnp", "rtcfg", "rujb", "rv", "rvpa", "rwmi", "sacfg", "safegetcommand", "sajb", "sal", "saps",
		"sasv", "sbp", "sc", "scb", "scim", "select", "set", "setup", "shcm", "should", "si", "sl",
		"slcm", "sleep", "slg", "sls", "slu", "sort", "sp", "spjb", "spps", "spsv", "ssmbb", "ssmbcc",
		"ssmbccm", "ssmbp", "ssmbs", "ssmbsap", "ssmbsc", "ssmbscm", "start", "stz", "sujb", "sv", "swmi",
		"tabexpansion2", "tcfg", "tee", "tid", "tnc", "trcm", "type", "udsmbmc", "ulsmba", "ulsmbclas",
		"upcfg", "upmo", "wget", "where", "wjb", "write",
	}
	set := make(map[string]bool, len(names))
	for _, name := range names {
		set[name] = true
	}
	return set
}()
