#!/bin/bash
# Stops the VMs integration tests left running, and forgets their launchd jobs: stop-test-vms.sh
# <hobo binary>. A test that is killed (a SIGKILL, or a Ctrl-C the test runner didn't get past)
# never reaches its `defer … stop`, and its VM, a launchd job, runs on and holds a macOS VM slot.
#
# A test's VM is one whose launchd job runs the given hobo binary on a store (HOBO_VMS) in a
# `$TMPDIR/hobo-*` folder, where the tests make theirs. Each is booted out (which stops a running
# VM), its files in ~/.hobo are removed, and so is the test's folder. Run by `make
# integration-test` before the tests and after them, inside its lock, so no other run's VMs are
# live; and by `make release` after it kills a test run. Real VMs live in ~/.hobo/vms, or the
# HOBO_VMS someone set, and aren't touched.
set -u
bin=${1:?usage: stop-test-vms.sh <hobo binary>}
home=${HOBO_HOME:-$HOME/.hobo}
uid=$(id -u)

# /var/folders is /private/var/folders: compared without the prefix, whichever form each has.
plain() { local path=${1%/}; echo "${path#/private}"; }
tmp=$(plain "${TMPDIR:-/tmp}")

shopt -s nullglob
for plist in "$home"/launchd/*.plist; do
    program=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$plist" 2> /dev/null) || continue
    store=$(/usr/libexec/PlistBuddy -c 'Print :EnvironmentVariables:HOBO_VMS' "$plist" 2> /dev/null) || continue
    label=$(/usr/libexec/PlistBuddy -c 'Print :Label' "$plist" 2> /dev/null) || continue
    [ "$program" = "$bin" ] || continue
    store=$(plain "$store")
    case "$store" in
        "$tmp"/hobo-*/*) ;;
        *) continue ;;
    esac
    rest=${store#"$tmp"/}
    work="$tmp/${rest%%/*}"

    pid=$(launchctl print "gui/${uid}/${label}" 2> /dev/null | awk '$1 == "pid" { print $3; exit }')
    launchctl bootout "gui/${uid}/${label}" 2> /dev/null
    [ -z "$pid" ] || echo "stop-test-vms: stopped ${label#com.hobo.vm.} (pid ${pid}), a test's VM in ${work}"
    key=${label#com.hobo.vm.}
    rm -f "$plist" "$home/$key.sock" "$home/$key.log" "$home/$key.ui"
    rm -rf "$work"
done
exit 0
