#!/bin/bash
# The integration tests, as `make integration-test` runs them inside its host-wide lock, with the
# environment it sets (HOBO_BIN and the rest). With the argument `builds`, as `make build-test` runs
# it, the from-scratch OS builds instead (Tests/HoboVMTests/OSBuildTests.swift), of the guests
# HOBO_OS_BUILDS names (macos linux windows), which use no kept VM.
#
# It stops what an earlier run that was killed left running, checks that the Mac is in a state the
# tests can pass in, then runs the tests, then stops what this run left (scripts/stop-test-vms.sh):
# a test that the runner kills, or that a Ctrl-C ends, doesn't stop its own VMs.
#
# The check is of what would otherwise fail tests up to half an hour in, whatever the change: a
# locked screen, no free macOS VM slot, or a kept VM that can't be cloned. What may come right by
# itself is waited for, HOBO_INTEGRATION_WAIT seconds at most (600; 0 doesn't wait); what won't
# stops the run at once. The display is kept awake for the length of the run, so that the screen
# doesn't lock for want of use, and the end of the run says if it locked all the same.
set -u
cd "$(dirname "$0")/.."

limit=${HOBO_INTEGRATION_WAIT:-600}
case "$limit" in
    '' | *[!0-9]*)
        echo "integration-test: HOBO_INTEGRATION_WAIT is \"$limit\", which isn't a number of seconds" >&2
        exit 1
        ;;
esac
limit=$((10#$limit)) # 08 is eight, not a bad octal number
poll=5
say() { echo "integration-test: $*" >&2; }

# The guests to build from scratch, separated by spaces; empty in a normal run.
builds=""
case "${1:-}" in
    '') unset HOBO_OS_BUILDS ;;
    builds)
        read -r -a guests <<< "${HOBO_OS_BUILDS:-}"
        # A misspelled guest would otherwise build nothing, and pass.
        [ "${#guests[@]}" -gt 0 ] || { say "HOBO_OS_BUILDS names no guest to build: macos, linux or windows"; exit 1; }
        for guest in "${guests[@]}"; do
            case "$guest" in
                macos | linux | windows) ;;
                *) say "HOBO_OS_BUILDS names \"$guest\", which isn't macos, linux or windows"; exit 1 ;;
            esac
        done
        export HOBO_OS_BUILDS="${guests[*]}"
        # No kept VMs, and the only guests are the ones it builds.
        HOBO_MACOS_VM="" HOBO_MACOS26_VM="" HOBO_LINUX_VM="" HOBO_WINDOWS_VM=""
        builds="$HOBO_OS_BUILDS"
        if [[ " $builds " == *" windows "* ]]; then
            if [ -n "${HOBO_WINDOWS_ISO:-}" ]; then
                # Now, and not after the builds that come before Windows.
                [ -f "$HOBO_WINDOWS_ISO" ] || { say "HOBO_WINDOWS_ISO is $HOBO_WINDOWS_ISO, which isn't a file"; exit 1; }
                # Absolute: the tests run hobo in folders of their own.
                HOBO_WINDOWS_ISO=$(cd "$(dirname "$HOBO_WINDOWS_ISO")" && pwd)/$(basename "$HOBO_WINDOWS_ISO")
                export HOBO_WINDOWS_ISO
            else
                say "no Windows build: HOBO_WINDOWS_ISO names no installer"
                # With no other guest named, the run would build nothing, and pass.
                [[ " $builds " == *" macos "* || " $builds " == *" linux "* ]] || exit 1
            fi
        fi
        ;;
    *) say "unknown argument \"$1\""; exit 1 ;;
esac

# Whether the run tests the guest $1: HOBO_TEST_GUESTS names those it does, separated by spaces, and
# unset means all of them.
wanted() { [[ " ${HOBO_TEST_GUESTS-macos linux windows ios android} " == *" $1 "* ]]; }

# The kept VMs the run clones, each empty when its guest isn't wanted or its name is set empty.
macos_vm="" macos26_vm="" linux_vm="" windows_vm=""
if wanted macos; then macos_vm=${HOBO_MACOS_VM-} macos26_vm=${HOBO_MACOS26_VM-}; fi
if wanted linux; then linux_vm=${HOBO_LINUX_VM-}; fi
if wanted windows; then windows_vm=${HOBO_WINDOWS_VM-}; fi
# Only the tests on kept VMs suspend and resume a guest, which is what a locked screen breaks. The
# macOS 26 one is never suspended.
resumes=$macos_vm$linux_vm$windows_vm

# Virtualization refuses to restore a VM's saved state ("permission denied") while the screen is
# locked (issue #59).
screen_locked() {
    ioreg -n Root -d1 -a | tr -d '[:space:]' | grep -q '<key>CGSSessionScreenIsLocked</key><true/>'
}

# The macOS guests running on this Mac, a line each: the folder its files are in. Apple's limit
# counts every app's, and hobo list shows only one store's, so this looks at the processes that
# run Virtualization's VMs: one with a macOS guest holds a lock in AVPLocks, and no other does.
macos_guests() {
    local pids
    pids=$(pgrep -f com.apple.Virtualization.VirtualMachine.xpc | paste -sd, -)
    [ -n "$pids" ] || return 0
    lsof -w -nP -a -p "$pids" -Fpn 2> /dev/null | awk '
        function flush() { if (macos) print (folder == "" ? "a VM with process ID " pid : folder) }
        /^p/ { flush(); pid = substr($0, 2); macos = 0; folder = "" }
        /^n.*\.AVPLock$/ { macos = 1; next }
        /^n\/./ && !/^n\/(System|Library|usr|dev|private\/var\/db|private\/var\/folders\/zz)\// && folder == "" {
            folder = substr($0, 2); sub(/\/[^\/]*$/, "", folder)
        }
        END { flush() }'
}

# Adds to $waiting or $hopeless if the kept VM $1, for the guest OS $2, can't be cloned now, going
# by check_host's $vms. An empty $1 leaves that guest out.
check_kept_vm() {
    local name=$1 os=$2 found state actual
    [ -n "$name" ] || return 0
    found=$(jq -r --arg name "$name" '.vms[] | select(.name == $name) | "\(.state) \(.config.os // "")"' <<< "$vms")
    state=${found%% *}
    actual=${found#* }
    case "$state" in
        stopped | crashed)
            [ "$actual" = "$os" ] || hopeless+="  the kept VM $name is a $actual VM, not a $os one"$'\n'
            ;;
        running | building) waiting+="  the kept VM $name to stop: it is $state, and only a stopped VM can be cloned"$'\n' ;;
        '') hopeless+="  there is no kept VM $name: make test-vms builds it"$'\n' ;;
        suspended) hopeless+="  the kept VM $name is suspended: hobo start, then hobo stop, or hobo discard"$'\n' ;;
        *) hopeless+="  the kept VM $name is $state: hobo delete $name, then make test-vms builds it again"$'\n' ;;
    esac
}

# Sets $waiting to what the run must wait for, and $hopeless to what waiting won't bring.
check_host() {
    local vms guests
    waiting="" hopeless=""
    if ! vms=$("$HOBO_BIN" list --json); then
        hopeless="  $HOBO_BIN list failed"$'\n'
        return
    fi
    check_kept_vm "$macos_vm" macOS
    check_kept_vm "$macos26_vm" macOS
    check_kept_vm "$linux_vm" linux
    check_kept_vm "$windows_vm" windows
    if [ -n "$resumes" ] && screen_locked; then
        waiting+="  the screen to be unlocked: a suspended VM can't be resumed while it is locked"$'\n'
    fi
    # The tests run one macOS guest at a time: a clone of a kept VM, or the one they build.
    [ -n "$macos_vm$macos26_vm" ] || [[ " $builds " == *" macos "* ]] || return 0
    guests=$(macos_guests)
    if [ "$(grep -c . <<< "$guests")" -ge 2 ]; then
        waiting+="  a macOS VM slot: a Mac runs two macOS VMs at most, and these are running:"$'\n'
        waiting+=$(sed 's/^/    /' <<< "$guests")$'\n'
    fi
}

wait_for_host() {
    local said="" deadline=$((SECONDS + limit))
    while true; do
        check_host
        if [ -n "$hopeless" ]; then
            say "can't run the tests:"
            printf '%s' "$hopeless" >&2
            return 1
        fi
        if [ -z "$waiting" ]; then
            [ -z "$said" ] || say "nothing left to wait for; running the tests"
            return 0
        fi
        if [ "$SECONDS" -ge "$deadline" ]; then
            say "no tests were run: gave up after ${limit}s waiting (HOBO_INTEGRATION_WAIT sets how long) for"
            printf '%s' "$waiting" >&2
            return 1
        fi
        if [ "$waiting" != "$said" ]; then
            say "waiting, ${limit}s at most, for"
            printf '%s' "$waiting" >&2
            said=$waiting
        fi
        sleep "$poll"
    done
}

# Writes when the screen locks and unlocks to $1, a line each, until this script ends.
watch_screen() {
    local was=unlocked now
    while kill -0 $$ 2> /dev/null; do
        if screen_locked; then now=locked; else now=unlocked; fi
        [ "$now" = "$was" ] || echo "$now at $(date +%H:%M:%S)" >> "$1"
        was=$now
        sleep "$poll"
    done
}

scripts/stop-test-vms.sh "$HOBO_BIN"
# -w: it ends with this script, however that ends.
caffeinate -d -i -w $$ > /dev/null 2>&1 &
wait_for_host || exit 1

screen_log=$(mktemp)
trap 'rm -f "$screen_log"' EXIT
watch_screen "$screen_log" > /dev/null 2>&1 &
watcher=$!
# A handler and not '' (ignored), which swift test would inherit: this shell lives past a Ctrl-C
# to clean up, and the tests still get it.
trap : INT TERM HUP
status=0
tests=HoboVMTests
[ -z "$builds" ] || tests='HoboVMTests\.OSBuildTests'
swift test --filter "$tests" || status=$?
kill "$watcher" 2> /dev/null
wait "$watcher" 2> /dev/null
scripts/stop-test-vms.sh "$HOBO_BIN"
if [ -n "$resumes" ] && [ -s "$screen_log" ]; then
    say "the screen didn't stay unlocked during the tests: $(paste -sd, - < "$screen_log" | sed 's/,/, /g')."
    say "A suspended VM can't be resumed while it is locked, so a \"permission denied\" from then isn't the change's doing."
fi
exit "$status"
