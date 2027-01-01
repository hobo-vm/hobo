#!/bin/bash
# Test of scripts/release-risk.sh: what it tells Claude, and that only an answer in the form it asked
# for counts. It runs in a small repo of its own, with a stand-in for claude.
#
# Usage: release-risk-test.sh

set -u
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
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
        sed 's/^/        /' "$work/check.log"
        failures=$((failures + 1))
    fi
}

mkdir -p "$work/bin" "$work/repo/scripts"
export RISK_TEST="$work"
# claude keeps its arguments and its question, and runs $work/answer.
cat >"$work/bin/claude" <<'EOF'
#!/bin/bash
echo "$*" >"$RISK_TEST/arguments"
cat >"$RISK_TEST/question"
. "$RISK_TEST/answer"
EOF
chmod +x "$work/bin/claude"
# With limits that the tests of them can lower.
sed -e 's/^LIMIT=.*/LIMIT=${RISK_LIMIT:-60}/' -e 's/^DIFF_LIMIT=.*/DIFF_LIMIT=${RISK_DIFF_LIMIT:-300000}/' "$repo_root/scripts/release-risk.sh" >"$work/repo/scripts/release-risk.sh"
cd "$work/repo" || exit 1
g() { git -c user.name=test -c user.email=test@example.com "$@"; }
g init -q -b main
g add -A
g commit -q -m first
first=$(git rev-parse HEAD)
echo one >one
g add -A
g commit -q -m "adds one"
second=$(git rev-parse HEAD)
echo two >two
g add -A
g commit -q -m "adds two"

risk() { PATH="$work/bin:$PATH" /bin/bash scripts/release-risk.sh "$@" >"$work/out" 2>"$work/err"; }
asked() { grep -qF -- "$1" "$work/question" || { cat "$work/question"; return 1; }; }
why() { grep -qF -- "$1" "$work/err" || { cat "$work/err"; return 1; }; }

echo 'printf "Here it is:\nvm-tests|low|Nothing starts a VM.\nbuild-tests|high|Installs changed.\n"' >"$work/answer"
risk vm-tests="$second" build-tests="$first"
check "an answer is printed a line per set of tests, without what is around it" \
    [ "$(cat "$work/out")" = "$(printf 'vm-tests\tlow\tNothing starts a VM.\nbuild-tests\thigh\tInstalls changed.')" ]
check "Claude gets the commits since each pass" asked "adds one"
check "and what they changed" asked "+two"
check "with the tools to read and no others" grep -qF -- "--tools Read,Grep,Glob" "$work/arguments"
check "and nobody's settings or hooks" grep -qF -- "--safe-mode" "$work/arguments"

risk vm-tests="$first" build-tests="$first"
check "changes that are the same for both are given once" [ "$(grep -c '^+two$' "$work/question")" = 1 ]

RISK_DIFF_LIMIT=20 risk vm-tests="$second" build-tests="$first"
check "diffs too long for the question are both cut, and Claude is told" [ "$(grep -c '^diff --git$' "$work/question")$(grep -c '^(The diff goes on' "$work/question")" = 22 ]

for answer in "vm-tests|low|Fine." "vm-tests|low|Fine.\nbuild-tests|none|Fine." "vm-tests|low|Fine.\nbuild-tests|low|" ""; do
    echo "printf '$answer'" >"$work/answer"
    risk vm-tests="$first" build-tests="$first"
    check "an answer that leaves one out, or its risk or reason, is none ($answer)" [ "$?$(cat "$work/out")" = 1 ]
done
check "and it says why" why "isn't in the form"

echo 'echo "Not signed in"; exit 1' >"$work/answer"
risk vm-tests="$first"
check "nor is one from a claude that fails" [ "$?$(cat "$work/out")" = 1 ]
check "whose message is passed on" why "claude failed: Not signed in"
echo 'exec sleep 20' >"$work/answer"
RISK_LIMIT=1 risk vm-tests="$first"
check "one that takes too long is stopped" [ "$?$(cat "$work/out")" = 1 ]
check "and it says so" why "claude took more than 1 seconds"
risk vm-tests=0123456
check "a commit that isn't here is an error" [ $? = 1 ]
PATH=/usr/bin:/bin /bin/bash scripts/release-risk.sh vm-tests="$first" >"$work/out" 2>"$work/err"
check "and so is a Mac with no claude" why "no claude command here"

echo
if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
