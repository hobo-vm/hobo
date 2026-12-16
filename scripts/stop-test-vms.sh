#!/bin/bash
# Stops the VMs integration tests left running, and forgets their launchd jobs: stop-test-vms.sh
# <hobo binary>. A test that is killed (a SIGKILL, or a Ctrl-C the test runner didn't get past)
# never reaches its `defer … stop`, and its VM, a launchd job, runs on and holds a macOS VM slot.
#
# A test's VM is one whose launchd job runs the given hobo binary on a store (HOBO_VMS) in a
# `hobo-*` folder of $TMPDIR or of /tmp, where the tests make theirs (/tmp is the iOS simulator
# test's, which needs a short path). Each is booted out (which stops a running VM or simulator),
# its files in ~/.hobo are removed, and so is the test's folder. Run by `make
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

# The test's hobo-* folder a store is in, under $TMPDIR or /tmp; fails for any other store.
test_folder() {
    local store=$1 root rest
    for root in "$tmp" /tmp; do
        case "$store" in
            "$root"/hobo-*/*)
                rest=${store#"$root"/}
                echo "$root/${rest%%/*}"
                return 0
                ;;
        esac
    done
    return 1
}

shopt -s nullglob
for plist in "$home"/launchd/*.plist; do
    program=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$plist" 2> /dev/null) || continue
    store=$(/usr/libexec/PlistBuddy -c 'Print :EnvironmentVariables:HOBO_VMS' "$plist" 2> /dev/null) || continue
    label=$(/usr/libexec/PlistBuddy -c 'Print :Label' "$plist" 2> /dev/null) || continue
    [ "$program" = "$bin" ] || continue
    store=$(plain "$store")
    work=$(test_folder "$store") || continue
    key=${label#com.hobo.vm.}

    pid=$(launchctl print "gui/${uid}/${label}" 2> /dev/null | awk '$1 == "pid" { print $3; exit }')
    launchctl bootout "gui/${uid}/${label}" 2> /dev/null
    [ -z "$pid" ] || echo "stop-test-vms: stopped ${key} (pid ${pid}), a test's VM in ${work}"
    # An Android emulator whose hobo process was killed outright outlives it, with its adb server:
    # both have the ID its bundle gives the device in their arguments.
    for ini in "$work"/vms/*.hobovm/avd/hobo-*.ini; do
        id=$(basename "$ini" .ini)
        pkill -9 -f -- "(-avd|--one-device) $id( |\$)" && echo "stop-test-vms: stopped the emulator of ${key}, left in ${work}"
    done
    rm -f "$plist" "$home/$key.sock" "$home/$key.log" "$home/$key.ui"
    rm -rf "$work"
done
exit 0
