#!/bin/bash
# Test of scripts/guest-check.sh: which guests it boots and checks, with which hobo, and that their
# clones are deleted whatever happens. hobo is a stand-in that records what it is asked.
#
# Usage: guest-check-test.sh

set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$(cd "$here/../.." && pwd)/scripts/guest-check.sh"
work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT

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

# The stand-in: the command $GUEST_TEST_FAILS names fails, and the one $GUEST_TEST_HANGS names
# doesn't return. exec prints $GUEST_TEST_SAYS, or else the system the clone's name ends in, which
# is what its guest should say it runs.
cat >"$work/hobo" <<'EOF'
#!/bin/bash
echo "$*" >>"$GUEST_TEST/log"
[ "$1" != "${GUEST_TEST_FAILS:-}" ] || exit 1
[ "$1" != "${GUEST_TEST_HANGS:-}" ] || { touch "$GUEST_TEST/started"; exec sleep 20; }
[ "$1" != exec ] || echo "${GUEST_TEST_SAYS:-${2##*-}}"
EOF
chmod +x "$work/hobo"
export GUEST_TEST="$work"
unset HOBO_MACOS_VM HOBO_LINUX_VM

# run [NAME=VALUE...]: the check, with these in its environment
run() {
    : >"$work/log"
    env "$@" "$script" "$work/hobo" >"$work/out.log" 2>&1
}
# asked: the commands hobo was given, with the process ID in the clones' names taken out
asked() { sed -E 's/check-[0-9]+-/check-/g' "$work/log" | cut -d ' ' -f 1,2 | paste -sd , -; }
said() { grep -qF -- "$1" "$work/out.log" || { cat "$work/out.log"; return 1; }; }
deleted() { tail -1 "$work/log" | grep -qE '^delete release-check-[0-9]+-Darwin --force$'; }

run
check "it passes when each guest runs a command" [ $? = 0 ]
mac=release-check-Darwin linux=release-check-Linux
check "having cloned, started, asked and deleted a macOS one, then a Linux one" [ "$(asked)" = \
    "clone macos27,start $mac,exec $mac,delete $mac,clone ubuntu26,start $linux,exec $linux,delete $linux" ]
check "each clone ephemeral" [ "$(grep -c '^clone .* --ephemeral$' "$work/log")" = 2 ]
check "and waiting for a macOS VM slot" [ "$(grep -c '^start .* --wait-timeout ' "$work/log")" = 2 ]

run HOBO_MACOS_VM= HOBO_LINUX_VM=mine
check "a guest whose kept VM is set empty is left out, and another can be named" \
    [ "$(asked)" = "clone mine,start $linux,exec $linux,delete $linux" ]

run GUEST_TEST_FAILS=start
check "a guest that doesn't start fails the check" [ $? = 1 ]
check "and it says which" said "the clone of macos27 didn't start"
check "and its clone is deleted" deleted

run GUEST_TEST_FAILS=exec
check "a guest no command runs in fails it" said "couldn't run a command in the clone of macos27"
check "and its clone is deleted" deleted

run GUEST_TEST_SAYS=Plan9
check "a command that doesn't print what it should fails it" said "printed 'Plan9', not Darwin"

# As release.sh stops it: a SIGINT to its process group.
: >"$work/log"
GUEST_TEST_HANGS=start perl -e '$SIG{INT} = "DEFAULT"; setpgrp(0, 0); exec @ARGV' \
    "$script" "$work/hobo" >"$work/out.log" 2>&1 &
pid=$!
for _ in $(seq 100); do [ ! -e "$work/started" ] || break; sleep 0.1; done
kill -INT -- "-$pid"
wait "$pid"
check "a Ctrl-C ends it with an error" [ $? != 0 ]
check "and the clone is deleted" deleted

echo
if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
