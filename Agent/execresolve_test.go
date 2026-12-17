package main

import (
	"strings"
	"testing"
)

// A guest's files, by lower-cased path, as execResolver's isFile sees them.
func fakeFiles(paths ...string) func(string) bool {
	set := map[string]bool{}
	for _, path := range paths {
		set[strings.ToLower(path)] = true
	}
	return func(path string) bool { return set[strings.ToLower(strings.ReplaceAll(path, "/", `\`))] }
}

func testResolver(files ...string) execResolver {
	return execResolver{
		path:    `C:\Windows\system32;C:\Windows;"C:\Program Files\Git\cmd";;C:\Users\hobo\AppData\Local\Microsoft\WindowsApps;C:\tools\`,
		pathExt: ".COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC;.CPL",
		isFile:  fakeFiles(files...),
		shadows: isPowerShellCommand,
	}
}

func TestResolveStartsProgramsOnPathItself(t *testing.T) {
	r := testResolver(`C:\Windows\system32\cmd.exe`, `C:\Program Files\Git\cmd\git.exe`,
		`C:\Users\hobo\AppData\Local\Microsoft\WindowsApps\winget.exe`, `C:\tools\tool.com`)
	for name, want := range map[string]string{
		"cmd":                         `C:\Windows\system32\cmd.exe`,
		"CMD.EXE":                     `C:\Windows\system32\CMD.EXE`,
		"git":                         `C:\Program Files\Git\cmd\git.exe`, // a quoted PATH entry
		"winget":                      `C:\Users\hobo\AppData\Local\Microsoft\WindowsApps\winget.exe`,
		"tool":                        `C:\tools\tool.com`, // a trailing backslash on the entry
		`C:\Windows\system32\cmd.exe`: `C:\Windows\system32\cmd.exe`,
		`C:/Windows/system32/cmd.exe`: `C:/Windows/system32/cmd.exe`,
	} {
		got, ok := r.resolve([]string{name, "/c", "exit 0"})
		if !ok || got != want {
			t.Errorf("%s: got %q, %v; want %q", name, got, ok, want)
		}
	}
}

func TestResolveLeavesPowerShellsCommandsToIt(t *testing.T) {
	// Every one of these is a program on PATH too, which PowerShell passes over for its own command.
	r := testResolver(`C:\Windows\system32\curl.exe`, `C:\Windows\system32\where.exe`, `C:\Windows\system32\sort.exe`,
		`C:\Windows\system32\sc.exe`, `C:\Windows\system32\fc.exe`, `C:\tools\git-lfs.exe`)
	for _, name := range []string{
		"curl", "where", "sort", "sc", "fc", "Where", // aliases
		"Get-Date", "Write-Output", "git-lfs", // Verb-Noun shaped: a cmdlet, or a program only Get-Command can tell from one
		"mkdir", "more", "help", // functions
		"%", "?", "g*", "[ab]", // wildcards
		"", "$env:x", "a;b", "'quoted'",
	} {
		if got, ok := r.resolve([]string{name}); ok {
			t.Errorf("%q went straight to %q", name, got)
		}
	}
	// With an extension it is the program, as Get-Command curl.exe finds it.
	if got, ok := r.resolve([]string{"curl.exe"}); !ok || got != `C:\Windows\system32\curl.exe` {
		t.Errorf("curl.exe: %q, %v", got, ok)
	}
}

func TestResolveLeavesScriptsAndOtherFilesToPowerShell(t *testing.T) {
	r := testResolver(
		`C:\Windows\system32\build.ps1`, `C:\Windows\build.exe`, // a script earlier on PATH
		`C:\Windows\system32\deploy.exe`, `C:\Windows\system32\deploy.ps1`, // one beside it
		`C:\Windows\system32\npm.cmd`, `C:\tools\npm.exe`, // a batch file earlier on PATH
		`C:\Windows\system32\setup.bat`,
		`C:\Windows\win.ini`,
	)
	for _, name := range []string{
		"build", "deploy", "npm", "setup.bat", `C:\Windows\win.ini`, `C:\Windows\system32\setup.bat`,
		"nosuchprogram", `C:\nosuch.exe`,
		`.\local.exe`, `sub\local.exe`, // relative paths are from PowerShell's directory
	} {
		if got, ok := r.resolve([]string{name}); ok {
			t.Errorf("%q went straight to %q", name, got)
		}
	}
}

// formatArgument must quote as common.ps1's Format-Argument does, which CommandLineToArgvW reads back.
func TestFormatArgumentQuotesAsCommandLineToArgvWReads(t *testing.T) {
	for argument, want := range map[string]string{
		"plain":                `plain`,
		"":                     `""`,
		"two words":            `"two words"`,
		`C:\Program Files\`:    `"C:\Program Files\\"`,
		`C:\path\no-spaces\`:   `C:\path\no-spaces\`,
		`say "hi"`:             `"say \"hi\""`,
		`a\"b`:                 `"a\\\"b"`,
		"tab\there":            "\"tab\there\"",
		"line\nbreak":          "\"line\nbreak\"",
		`it's "quoted"`:        `"it's \"quoted\""`,
		"it\u2019s curly":      "\"it\u2019s curly\"",
		`\\server\share\x y\\`: `"\\server\share\x y\\\\"`,
	} {
		if got := formatArgument(argument); got != want {
			t.Errorf("%q: got %s, want %s", argument, got, want)
		}
	}
}

func TestDirectCommandLineQuotesTheProgramAsDotNetDoes(t *testing.T) {
	if got := directCommandLine(`C:\Windows\system32\cmd.exe`, []string{"/c", "exit 7"}); got != `"C:\Windows\system32\cmd.exe" /c "exit 7"` {
		t.Errorf("got %s", got)
	}
	if got := directCommandLine(`C:\Windows\system32\whoami.exe`, nil); got != `"C:\Windows\system32\whoami.exe"` {
		t.Errorf("got %s", got)
	}
}
