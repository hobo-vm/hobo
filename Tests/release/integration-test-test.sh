#!/bin/bash
# Test of scripts/integration-test.sh: what it waits for before the tests, what stops it at once,
# and what it says if the screen locks partway. A copy runs in a folder of its own, with stand-ins
# for hobo, swift, ioreg, pgrep, lsof, caffeinate, sleep and scripts/stop-test-vms.sh, which take the Mac's
# state from files in the data folder.
#
# Usage: integration-test-test.sh

set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

failures=0
check() { # check NAME COMMAND...
    local name="$1"
    shift
    if "$@" >"$work/check.log" 2>&1; then
        echo "ok    $name"
    else
        echo "FAIL  $name"
        sed 's/^/        /' "$work/check.log" "$work/out.log"
        failures=$((failures + 1))
    fi
}

export DATA="$work/data"
mkdir -p "$work/bin" "$work/repo/scripts"
cp "$here/../../scripts/integration-test.sh" "$work/repo/scripts/"
stand_in() { { echo '#!/bin/bash'; cat; } >"$1"; chmod +x "$1"; }
stand_in "$work/repo/scripts/stop-test-vms.sh" <<<'echo "stop $1" >>"$DATA/calls"'
stand_in "$work/bin/hobo" <<<'[ -e "$DATA/vms" ] && cat "$DATA/vms"'
stand_in "$work/bin/caffeinate" <<<'echo "caffeinate $*" >>"$DATA/calls"'
stand_in "$work/bin/ioreg" <<'SH'
echo "<dict><key>IOConsoleUsers</key><array><dict>"
[ -e "$DATA/locked" ] && printf '<key>CGSSessionScreenIsLocked</key>\n\t<true/>\n'
echo "</dict></array></dict>"
SH
# A Linux guest's process, 100, always runs; $DATA/guests lists those of macOS guests.
stand_in "$work/bin/pgrep" <<<'echo 100; [ ! -e "$DATA/guests" ] || cat "$DATA/guests"'
stand_in "$work/bin/lsof" <<'SH'
printf 'p100\nn/usr/lib/dyld\nn/Users/me/Hobo/linux.hobovm/disk.asif\n'
[ ! -e "$DATA/guests" ] || while read -r pid; do
    printf 'p%s\nn/usr/lib/dyld\nn/Users/me/VMs/mac%s/disk.img\n' "$pid" "$pid"
    printf 'n/private/var/folders/zz/zy/T/AVPLocks/%s.AVPLock\n' "$pid"
done <"$DATA/guests"
SH
# Each wait runs $DATA/on-wait, which can change the Mac's state, unless the script that waits has
# ended: the sleep of its screen watch outlives it, into the next check.
stand_in "$work/bin/sleep" <<'SH'
/bin/sleep 0.1
kill -0 "$PPID" 2>/dev/null || exit 0
[ ! -e "$DATA/on-wait" ] || . "$DATA/on-wait"
SH
stand_in "$work/bin/swift" <<'SH'
echo "swift $*" >>"$DATA/calls"
echo "builds: ${HOBO_OS_BUILDS-unset}" >>"$DATA/calls"
echo "iso: ${HOBO_WINDOWS_ISO-unset}" >>"$DATA/calls"
[ ! -e "$DATA/on-test" ] || . "$DATA/on-test"
SH
export PATH="$work/bin:$PATH"
export HOBO_BIN="$work/bin/hobo"

vm() { echo "{\"name\": \"$1\", \"state\": \"$2\", \"config\": {\"os\": \"$3\"}}"; }
ready() { # ready: a Mac the tests can run on
    rm -rf "$DATA"
    mkdir "$DATA"
    kept "$(vm mac stopped macOS)" "$(vm mac26 stopped macOS)" "$(vm lin stopped linux)" "$(vm win crashed windows)"
}
kept() { (IFS=,; echo "{\"vms\": [$*]}") >"$DATA/vms"; }
run() { # run [VARIABLE=VALUE...]: runs the script, its exit status in $status, with the argument $mode
    env -u HOBO_TEST_GUESTS -u HOBO_WINDOWS_ISO HOBO_MACOS_VM=mac HOBO_MACOS26_VM=mac26 HOBO_LINUX_VM=lin HOBO_WINDOWS_VM=win HOBO_INTEGRATION_WAIT=30 "$@" \
        "$work/repo/scripts/integration-test.sh" ${mode:+"$mode"} >"$work/out.log" 2>&1
    status=$?
}
mode=""
tested() { grep -qx 'swift test --filter HoboVMTests' "$DATA/calls"; }
lacks_swift() { ! grep -q '^swift ' "$DATA/calls"; }
passed() { [ "$status" = 0 ] && tested; }
refused() { [ "$status" != 0 ] && ! tested; }
says() { grep -qF -- "$1" "$work/out.log"; }
never_waited() { ! says waiting; }
silent() { [ ! -s "$work/out.log" ]; }

ready
run
check "on a Mac that is ready, the tests run" passed
check "and nothing is said" silent
check "the display is kept awake while the script runs" grep -Eqx 'caffeinate -d -i -w [0-9]+' "$DATA/calls"
check "test VMs are stopped before the tests and after them" [ "$(grep -c '^stop ' "$DATA/calls")" = 2 ]

ready
echo 'exit 3' >"$DATA/on-test"
run
check "the tests' exit status is the script's" [ "$status" = 3 ]

ready
touch "$DATA/locked"
echo 'rm -f "$DATA/locked"' >"$DATA/on-wait"
run
check "a locked screen is waited for, then the tests run" passed
check "and it says so" says "the screen to be unlocked"
ready
touch "$DATA/locked"
run HOBO_INTEGRATION_WAIT=0
check "with no wait allowed, a locked screen stops the run" refused
check "and it says what was missing" says "the screen to be unlocked"
run HOBO_INTEGRATION_WAIT=1
check "a screen that stays locked stops the run at the limit" refused
check "and it says how long it waited" says "gave up after 1s"
run HOBO_MACOS_VM= HOBO_MACOS26_VM= HOBO_LINUX_VM= HOBO_WINDOWS_VM=
check "a locked screen is no matter when no kept VM is used" passed

ready
echo 201 >"$DATA/guests"
run
check "one macOS guest leaves a slot" passed
printf '201\n202\n' >"$DATA/guests"
rm "$DATA/calls"
run HOBO_INTEGRATION_WAIT=0
check "two macOS guests leave none" refused
check "and it says where the first is" says "    /Users/me/VMs/mac201"
check "and the second" says "    /Users/me/VMs/mac202"
echo 'echo 201 >"$DATA/guests"' >"$DATA/on-wait"
run
check "a slot is waited for" passed
check "and it says so" says "a macOS VM slot"

ready
kept "$(vm mac stopped macOS)" "$(vm mac26 stopped macOS)" "$(vm win stopped windows)"
run
check "a missing kept VM stops the run" refused
check "at once" never_waited
check "and it says how to build it" says "there is no kept VM lin: make test-vms builds it"
touch "$DATA/locked"
run
check "at once too when there is something to wait for" never_waited
rm "$DATA/locked"
run HOBO_LINUX_VM=
check "but not when its guest is left out" passed
ready
kept "$(vm mac suspended macOS)" "$(vm mac26 stopped macOS)" "$(vm lin stopped windows)" '{"name": "win", "state": "failed"}'
run
check "kept VMs that can't be cloned stop the run" refused
check "a suspended one" says "mac is suspended"
check "one of another OS" says "lin is a windows VM, not a linux one"
check "a failed one" says "win is failed"
ready
kept "$(vm mac running macOS)" "$(vm mac26 stopped macOS)" "$(vm lin stopped linux)" "$(vm win stopped windows)"
echo 'sed -i "" s/running/stopped/ "$DATA/vms"' >"$DATA/on-wait"
run
check "a running kept VM is waited for" passed
check "and it says so" says "the kept VM mac to stop"
ready
kept "$(vm mac stopped macOS)" "$(vm lin stopped linux)" "$(vm win stopped windows)"
run
check "a missing kept macOS 26 VM stops the run" refused
check "and it says how to build it" says "there is no kept VM mac26: make test-vms builds it"
run HOBO_MACOS26_VM=
check "but not when its name is set empty" passed
rm "$DATA/calls"
run HOBO_TEST_GUESTS="linux windows"
check "nor when macOS isn't tested" passed
ready
touch "$DATA/locked"
run HOBO_MACOS_VM= HOBO_LINUX_VM= HOBO_WINDOWS_VM= HOBO_INTEGRATION_WAIT=0
check "a locked screen is no matter to macOS 26 alone, which is never suspended" passed
ready
rm "$DATA/vms"
run
check "a hobo list that fails stops the run" refused
ready
run HOBO_INTEGRATION_WAIT=10m
check "a wait that isn't a number of seconds is refused" refused
ready
touch "$DATA/locked"
echo 'rm -f "$DATA/locked"' >"$DATA/on-wait"
run HOBO_INTEGRATION_WAIT=08
check "a wait with a leading zero is decimal, not octal" says "waiting, 8s at most"
check "and the run goes on as with any other" passed

ready
echo 'touch "$DATA/locked"; /bin/sleep 1; rm "$DATA/locked"; /bin/sleep 1; exit 1' >"$DATA/on-test"
run
check "a screen that locks during the tests is reported, with when" \
    grep -Eq "during the tests: locked at [0-9:]+, unlocked at [0-9:]+\.$" "$work/out.log"
check "and the exit status is still the tests'" [ "$status" = 1 ]
run HOBO_MACOS_VM= HOBO_MACOS26_VM= HOBO_LINUX_VM= HOBO_WINDOWS_VM=
check "but not when no kept VM is used" silent
run HOBO_TEST_GUESTS="android ios"
check "nor when HOBO_TEST_GUESTS has no guest with a kept VM" silent

ready
kept
touch "$DATA/locked"
printf '201\n202\n' >"$DATA/guests"
run HOBO_TEST_GUESTS="android ios" HOBO_INTEGRATION_WAIT=0
check "guests without kept VMs need no kept VM, unlocked screen or macOS slot" passed
check "and nothing is said" silent
ready
kept "$(vm lin stopped linux)"
printf '201\n202\n' >"$DATA/guests"
run HOBO_TEST_GUESTS="ios linux" HOBO_INTEGRATION_WAIT=0
check "a run of Linux needs only its kept VM, and no macOS slot" passed
touch "$DATA/locked"
rm "$DATA/calls"
run HOBO_TEST_GUESTS=linux HOBO_INTEGRATION_WAIT=0
check "but an unlocked screen" refused
check "and it says so" says "the screen to be unlocked"
run HOBO_TEST_GUESTS=linux HOBO_LINUX_VM= HOBO_INTEGRATION_WAIT=0
check "unless its kept VM's name is empty" passed
ready
kept
run HOBO_TEST_GUESTS="macos windows"
check "the kept VMs of the guests wanted must be there" refused
check "macOS's" says "there is no kept VM mac:"
check "macOS 26's" says "there is no kept VM mac26:"
check "and Windows's" says "there is no kept VM win:"
check "but not those of the others" eval '! says "there is no kept VM lin:"'
ready
printf '201\n202\n' >"$DATA/guests"
run HOBO_MACOS_VM= HOBO_INTEGRATION_WAIT=0
check "macOS 26 alone needs a slot too" refused
check "and it says so" says "a macOS VM slot"
run HOBO_MACOS_VM= HOBO_MACOS26_VM= HOBO_INTEGRATION_WAIT=0
check "without a kept macOS VM, no macOS guest runs, so none of the slots is needed" passed

# --- the from-scratch builds ---

ready
run HOBO_OS_BUILDS=macos
check "a normal run builds no OS, whatever the environment says" grep -qx 'builds: unset' "$DATA/calls"

mode=builds
built() { [ "$status" = 0 ] && grep -qxF 'swift test --filter HoboVMTests\.OSBuildTests' "$DATA/calls" && ! tested; }
ready
kept
touch "$DATA/locked" "$work/repo/windows.iso"
run HOBO_OS_BUILDS="macos linux windows" HOBO_WINDOWS_ISO="$work/repo/windows.iso"
check "the builds run alone, and need no kept VM or unlocked screen" built
check "of the guests named" grep -qx 'builds: macos linux windows' "$DATA/calls"
check "and nothing is said" silent
run HOBO_OS_BUILDS="macos linux windows"
check "without an ISO they run too" built
check "and it says that Windows isn't built" says "no Windows build: HOBO_WINDOWS_ISO names no installer"
printf '201\n202\n' >"$DATA/guests"
rm "$DATA/calls"
run HOBO_OS_BUILDS="linux macos" HOBO_INTEGRATION_WAIT=0
check "building macOS needs a slot" [ "$status" != 0 ]
check "and runs nothing without one" lacks_swift
check "and it says so" says "a macOS VM slot"
run HOBO_OS_BUILDS=linux HOBO_INTEGRATION_WAIT=0
check "building Linux needs none" built
run HOBO_OS_BUILDS=windows HOBO_WINDOWS_ISO=windows.iso
check "a relative path to the ISO is made absolute, since the tests run elsewhere" \
    grep -qx "iso: $(cd "$work/repo" && pwd)/windows.iso" "$DATA/calls"
rm "$DATA/calls"
run HOBO_OS_BUILDS="linux windows" HOBO_WINDOWS_ISO=/nowhere/windows.iso
check "an ISO that isn't there is refused" [ "$status" != 0 ]
check "before anything runs" [ ! -e "$DATA/calls" ]
check "and it says so" says "/nowhere/windows.iso, which isn't a file"
run HOBO_OS_BUILDS=windows
check "Windows alone without an ISO is refused, rather than build nothing and pass" [ "$status" != 0 ]
check "before anything runs" [ ! -e "$DATA/calls" ]
for guests in "" "linux macOS"; do
    rm -f "$DATA/calls"
    run HOBO_OS_BUILDS="$guests"
    check "\"$guests\" as the guests to build is refused, rather than build less than asked" [ "$status" != 0 ]
    check "before anything runs" [ ! -e "$DATA/calls" ]
done
mode=build
run
check "an argument it doesn't know is refused" [ "$status" != 0 ]

echo
if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
