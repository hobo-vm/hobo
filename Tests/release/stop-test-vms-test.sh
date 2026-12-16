#!/bin/bash
# Test of scripts/stop-test-vms.sh: which of the launchd jobs in a HOBO_HOME it takes for a test's
# VM, and so boots out and removes with their files, and which it leaves. launchctl is a stand-in
# that records what it is asked.
#
# Usage: stop-test-vms-test.sh

set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$(cd "$here/../.." && pwd)/scripts/stop-test-vms.sh"
# Under /var/folders, which is /private/var/folders: the stores below are named the other way.
work="$(mktemp -d)"
# A test's folder in /tmp itself, as the iOS simulator test makes its own.
short="/tmp/hobo-stop-test-$$"
trap 'rm -rf "$work" "$short"' EXIT

failures=0
check() { # check NAME COMMAND...
    local name="$1"
    shift
    if "$@" >"$work/check.log" 2>&1; then
        echo "ok    $name"
    else
        echo "FAIL  $name"
        sed 's/^/        /' "$work/check.log"
        failures=$((failures + 1))
    fi
}

mkdir -p "$work/bin" "$work/home/launchd" "$work/tmp"
cat >"$work/bin/launchctl" <<'EOF'
#!/bin/bash
echo "$*" >>"$STOP_TEST_LOG"
[ "$1" = print ] && printf '\tstate = running\n\tpid = 4242\n'
exit 0
EOF
chmod +x "$work/bin/launchctl"
export STOP_TEST_LOG="$work/launchctl.log"
export PATH="$work/bin:$PATH"
export HOBO_HOME="$work/home"
# With a trailing slash, as macOS sets it.
export TMPDIR="$work/tmp/"
bin=/opt/hobo/bin/hobo

# job KEY PROGRAM [STORE]: a VM's launchd job, its files in HOBO_HOME, and its store's folder
job() {
    local plist="$HOBO_HOME/launchd/com.hobo.vm.$1.plist"
    /usr/libexec/PlistBuddy -c "Add :Label string com.hobo.vm.$1" \
        -c "Add :ProgramArguments array" -c "Add :ProgramArguments:0 string $2" "$plist" >/dev/null
    if [ -n "${3:-}" ]; then
        /usr/libexec/PlistBuddy -c "Add :EnvironmentVariables dict" \
            -c "Add :EnvironmentVariables:HOBO_VMS string $3" "$plist" >/dev/null
        mkdir -p "$3"
    fi
    touch "$HOBO_HOME/$1.sock" "$HOBO_HOME/$1.log" "$HOBO_HOME/$1.ui"
}
job test "$bin" "/private$work/tmp/hobo-a1/vms"
job short "$bin" "$short/vms"
job real "$bin" "$HOBO_HOME/vms"
job other-bin /usr/local/bin/hobo "$work/tmp/hobo-b2/vms"
job not-hobo "$bin" "$work/tmp/other/vms"
job no-store "$bin"

# Emulators that have outlived their hobo process: a test's, and the one of a VM that isn't.
emulator() { # emulator STORE ID: starts one, and leaves its pid in $!
    mkdir -p "$1/droid.hobovm/avd"
    touch "$1/droid.hobovm/avd/$2.ini"
    /bin/sh -c 'while :; do sleep 0.2; done' emulator -avd "$2" -no-window &
}
emulator "$work/tmp/hobo-a1/vms" "hobo-stoptest$$a"
orphan=$!
emulator "$HOBO_HOME/vms" "hobo-stoptest$$b"
real_emulator=$!
disown "$orphan" "$real_emulator"
trap 'kill "$real_emulator" "$orphan" 2>/dev/null; rm -rf "$work" "$short"' EXIT

"$script" "$bin" >"$work/out.log" 2>&1
status=$?

gone() { [ ! -e "$HOBO_HOME/launchd/com.hobo.vm.$1.plist" ] && [ ! -e "$HOBO_HOME/$1.sock" ] && [ ! -e "$HOBO_HOME/$1.log" ] && [ ! -e "$HOBO_HOME/$1.ui" ]; }
kept() { [ -e "$HOBO_HOME/launchd/com.hobo.vm.$1.plist" ] && [ -e "$HOBO_HOME/$1.sock" ] && ! grep -q "com.hobo.vm.$1\$" "$STOP_TEST_LOG"; }

check "it succeeds" [ "$status" = 0 ]
check "a test's VM, its store under TMPDIR/hobo-* named through /private, is booted out" \
    grep -qx "bootout gui/$(id -u)/com.hobo.vm.test" "$STOP_TEST_LOG"
check "and its launchd job and files in HOBO_HOME are removed" gone test
check "and so is its test's folder" [ ! -e "$work/tmp/hobo-a1" ]
check "and it says so, with the pid" grep -qF "stopped test (pid 4242), a test's VM in $work/tmp/hobo-a1" "$work/out.log"
check "a test's VM whose store is in /tmp/hobo-*, not under TMPDIR, is booted out" \
    grep -qx "bootout gui/$(id -u)/com.hobo.vm.short" "$STOP_TEST_LOG"
check "and its launchd job and files in HOBO_HOME are removed" gone short
check "and so is its test's folder" [ ! -e "$short" ]
ended() { ! kill -0 "$1" 2>/dev/null; }
check "an Android emulator left running from the test's bundle is ended" ended "$orphan"
check "and one from a bundle that isn't a test's is left" kill -0 "$real_emulator"
check "a VM in a store of HOBO_HOME is left" kept real
check "and its store" [ -d "$HOBO_HOME/vms" ]
check "a VM another hobo binary runs is left" kept other-bin
check "and its folder" [ -d "$work/tmp/hobo-b2" ]
check "a VM whose store is under TMPDIR but not in a hobo-* folder is left" kept not-hobo
check "a VM with no HOBO_VMS is left" kept no-store
rm -rf "$HOBO_HOME/launchd"
check "with no launchd folder at all, it succeeds" "$script" "$bin"

echo
if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
