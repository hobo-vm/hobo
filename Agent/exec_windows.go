package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"syscall"
)

// execJob is what serve hands `hobo-agent exec` in a file: the command's arguments, and the same
// command as a PowerShell line (WindowsGuest.execCommand's, which runs exec.ps1) for when only
// PowerShell can say what it is.
type execJob struct {
	Argv []string `json:"argv"`
	Line string   `json:"line"`
}

var (
	procSetConsoleOutputCP = kernel32.NewProc("SetConsoleOutputCP")
	procSetConsoleCP       = kernel32.NewProc("SetConsoleCP")
)

const (
	codePageUTF8 = 65001
	// ERROR_FILENAME_EXCED_RANGE, CreateProcess's answer to a command line that is too long.
	errorFilenameExcedRange = syscall.Errno(206)
	windowsPowerShell       = `C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe`
)

// runExecLauncher is `hobo-agent exec <file>`, which serve starts as the user in place of a
// PowerShell, and which exits with the command's status. A command that is certainly a program
// (execResolver) it starts itself, as exec.ps1 would have; any other goes to PowerShell and
// exec.ps1 as before. That saves the second or so PowerShell takes to start on every exec.
func runExecLauncher(path string) {
	data, err := os.ReadFile(path)
	var job execJob
	if err == nil {
		err = json.Unmarshal(data, &job)
	}
	if err != nil {
		os.Remove(path)
		fmt.Fprintf(os.Stderr, "hobo-agent exec: %v\n", err)
		os.Exit(126)
	}
	// The console the command inherits, as exec.ps1 sets it (common.ps1): UTF-8, or its non-ASCII
	// output turns into `?` on its way to the host.
	procSetConsoleOutputCP.Call(codePageUTF8)
	procSetConsoleCP.Call(codePageUTF8)

	pathExt := os.Getenv("PATHEXT")
	if pathExt == "" {
		pathExt = ".COM;.EXE;.BAT;.CMD"
	}
	// Windows PowerShell adds .CPL to PATHEXT, so its Get-Command finds a control panel item of
	// the name too, which only it can run.
	if !strings.Contains(strings.ToUpper(";"+pathExt+";"), ";.CPL;") {
		pathExt += ";.CPL"
	}
	resolver := execResolver{path: os.Getenv("PATH"), pathExt: pathExt, isFile: isRegularFile}
	if program, ok := resolver.resolve(job.Argv); ok {
		os.Remove(path)
		os.Exit(runDirect(job.Argv[0], program, directCommandLine(program, job.Argv[1:])))
	}
	os.Exit(runPowerShellLine(path, job.Line))
}

// runDirect starts program with commandLine, its input and output this process's own, and gives
// its exit status, or exec.ps1's 126 with Format-StartFailure's words if it wouldn't start.
func runDirect(name, program, commandLine string) int {
	cmd := exec.Command(program)
	cmd.SysProcAttr = &syscall.SysProcAttr{CmdLine: commandLine}
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	if err := cmd.Start(); err != nil {
		var errno syscall.Errno
		if errors.As(err, &errno) && errno == errorFilenameExcedRange {
			fmt.Fprintf(os.Stderr, "%s: the command is longer than the 32767 characters Windows allows on a command line\n", name)
		} else if errors.As(err, &errno) {
			fmt.Fprintf(os.Stderr, "%s: %v\n", name, errno)
		} else {
			fmt.Fprintf(os.Stderr, "%s: %v\n", name, err)
		}
		return 126
	}
	return waitStatus(cmd, name)
}

// waitStatus waits for a started command and gives its exit status, or 126 with Wait's error when
// there is none to give.
func waitStatus(cmd *exec.Cmd, name string) int {
	err := cmd.Wait()
	if cmd.ProcessState == nil {
		fmt.Fprintf(os.Stderr, "%s: %v\n", name, err)
		return 126
	}
	return cmd.ProcessState.ExitCode()
}

// runPowerShellLine runs line as serve ran every command before `hobo-agent exec`: in a
// PowerShell that reads it from a file, since it may be longer than a command line. The file is
// serve's job file, written over, which serve removes when this exits, so that a cancel that ends
// PowerShell before it has read and removed the file doesn't leave the command in the user's Temp.
func runPowerShellLine(file, line string) int {
	defer os.Remove(file)
	if err := os.WriteFile(file, []byte(line), 0o600); err != nil {
		fmt.Fprintf(os.Stderr, "hobo-agent exec: writing the command to a file: %v\n", err)
		return 126
	}
	cmd := exec.Command(windowsPowerShell)
	cmd.SysProcAttr = &syscall.SysProcAttr{CmdLine: powerShellRunningFile(file)}
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	if err := cmd.Start(); err != nil {
		fmt.Fprintf(os.Stderr, "hobo-agent exec: starting PowerShell: %v\n", err)
		return 126
	}
	return waitStatus(cmd, "hobo-agent exec")
}

// isRegularFile: there, and not a directory. An app execution alias (WindowsApps\winget.exe) is a
// reparse point that Lstat sees and CreateProcess starts.
func isRegularFile(path string) bool {
	info, err := os.Lstat(path)
	return err == nil && !info.IsDir()
}
