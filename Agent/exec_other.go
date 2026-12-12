//go:build !windows

package main

import (
	"fmt"
	"os"
)

// runExecLauncher is Windows' alone: elsewhere serve hands a command line to the user's shell.
func runExecLauncher(string) {
	fmt.Fprintln(os.Stderr, "hobo-agent exec is for Windows")
	os.Exit(2)
}
