#!/bin/bash
# Test of scripts/ci.sh, the runner that tests main every night: what it runs and
# when, the statuses it posts, the todos it files, and how it gives way. The script runs from a
# checkout it clones from a small repo's bare origin, in a home folder of its own, with stand-ins
# for gh (statuses are files in the data folder), bd (so are todos), make (each target a script in the
# data folder), hobo, date (the time in $data/now), launchctl and caffeinate. lockf and node are
# the real ones.
#
# Usage: ci-test.sh

set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$here/../.." && pwd)"
work="$(cd "$(mktemp -d)" && pwd -P)"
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

# Nothing the caller set for a runner or for the tests reaches the runner tested here: this test is
# itself a step of the runner's.
# shellcheck disable=SC2086
unset ${!CI_@} ${!HOBO_@}

data="$work/data"
mkdir -p "$work/bin" "$data/statuses" "$work/home"
export CI_TEST_DATA="$data"
export PATH="$work/bin:$PATH"
export TZ=UTC

# make TARGET logs its arguments and the variables the runner sets for it, then runs
# $data/make-TARGET, if there is one. make -s integration-lock names the lock, as the Makefile does.
cat >"$work/bin/make" <<'EOF'
#!/bin/bash
[ "$*" = "-s integration-lock" ] && { echo "$CI_TEST_DATA/integration.lock"; exit 0; }
echo "make $*${HOBO_WINDOWS_ISO:+ iso=$HOBO_WINDOWS_ISO}" >>"$CI_TEST_DATA/make.log"
echo "$1 wait=${HOBO_INTEGRATION_WAIT-unset} guests=${HOBO_TEST_GUESTS-unset}" >>"$CI_TEST_DATA/make-env.log"
echo "$1 updated=${CI_UPDATED-unset} running=${CI_RUNNING-unset}" >>"$CI_TEST_DATA/make-ci-env.log"
step="$CI_TEST_DATA/make-$1"
[ -f "$step" ] && exec /bin/bash "$step"
exit 0
EOF
# gh keeps a commit's statuses in $data/statuses/SHA (context, state and description,
# tab-separated). It fails while $data/gh-fails is there, and only its posts of statuses fail
# while $data/post-fails is.
cat >"$work/bin/gh" <<'EOF'
#!/bin/bash
d=$CI_TEST_DATA
[ -e "$d/gh-fails" ] && exit 1
case "$1 $2" in
    "api -X")
        [ -e "$d/post-fails" ] && exit 1
        sha=${4##*/}
        for pair in "$@"; do
            case "$pair" in
                state=*) state=${pair#state=} ;;
                context=*) context=${pair#context=} ;;
                description=*) description=${pair#description=} ;;
            esac
        done
        touch "$d/statuses/$sha"
        awk -F '\t' -v c="$context" '$1 != c' "$d/statuses/$sha" >"$d/statuses/$sha.new"
        printf '%s\t%s\t%s\n' "$context" "$state" "$description" >>"$d/statuses/$sha.new"
        mv "$d/statuses/$sha.new" "$d/statuses/$sha"
        printf '%s\t%s\t%s\t%s\n' "${sha:0:8}" "$context" "$state" "$description" >>"$d/posts.log"
        ;;
    # The history last-pass asks for: $data/history, or $data/history-CURSOR for a later page.
    "api graphql")
        page=history
        for pair in "$@"; do case "$pair" in after=*) page=history-${pair#after=} ;; esac; done
        echo "$page" >>"$d/graphql.log"
        cat "$d/$page"
        ;;
    "api repos/"*)
        sha=${2%/status}
        cat "$d/statuses/${sha##*/}" 2>/dev/null
        ;;
    *) echo "stand-in gh: unexpected arguments: $*" >&2; exit 2 ;;
esac
exit 0
EOF
# bd keeps unfinished and closed todos in $data/todos-open and -closed (ID and title), what was
# written to a todo in $data/todo-ID, and the ID of the one that holds the macOS VM slot in
# $data/slot-holder. It logs the database and arguments of each call. A pull runs $data/on-pull,
# if that is there: what others changed. While its file is in $data, there is no remote
# (no-remote), init fails (init-fails) or is killed with the install (init-killed), syncs fail
# (sync-fails), or everything does (bd-fails).
cat >"$work/bin/bd" <<'EOF'
#!/bin/bash
d=$CI_TEST_DATA
[ "$1" = --actor ] && shift 2
echo "${BEADS_DIR:-none}: $*" >>"$d/bd.log"
[ -e "$d/bd-fails" ] && exit 1
argument() { # the argument after the one named $1
    local name=$1; shift
    while [ $# -gt 1 ]; do [ "$1" = "$name" ] && { echo "$2"; return; }; shift; done
}
as_json() { jq -R -s 'split("\n") | map(select(. != "") | split("\t") | {id: .[0], title: .[1], created_at: .[0]})'; }
case "$1 $2" in
    "dolt remote") [ -e "$d/no-remote" ] && echo "No remotes configured." || echo "origin               git+ssh://planning.git" ;;
    "init --remote")
        mkdir .beads
        [ ! -e "$d/init-fails" ] || exit 1
        [ ! -e "$d/init-killed" ] || kill -9 "$PPID" "$(ps -o ppid= -p "$PPID")"
        echo "$3" >.beads/remote
        ;;
    "dolt pull" | "dolt push")
        [ ! -e "$d/sync-fails" ] || exit 1
        [ "$2" = push ] || [ ! -e "$d/on-pull" ] || (cd "$d" && /bin/bash on-pull)
        ;;
    "list --label")
        case "$3 $(argument --status "$@")" in
            "slot:macos-vm in_progress") cat "$d/slot-holder" 2>/dev/null | as_json ;;
            "test-failure closed") cat "$d/todos-closed" 2>/dev/null | as_json ;;
            "test-failure open,in_progress,blocked,deferred") cat "$d/todos-open" 2>/dev/null | as_json ;;
            *) echo "stand-in bd: unexpected list: $*" >&2; exit 2 ;;
        esac
        ;;
    "create "*)
        number=$(($(cat "$d/todo-count" 2>/dev/null || echo 100) + 1))
        echo "$number" >"$d/todo-count"
        printf 'hobo-%s\t%s\n' "$number" "$2" >>"$d/todos-open"
        { echo "created with: $*"; cat "$(argument --body-file "$@")"; } >"$d/todo-hobo-$number"
        echo "hobo-$number"
        ;;
    "comment "*) { echo "comment:"; cat "$(argument --file "$@")"; } >>"$d/todo-$2" ;;
    *) echo "stand-in bd: unexpected arguments: $*" >&2; exit 2 ;;
esac
EOF
# date tells the time in $data/now, seconds since 1970, and moves it on by $data/now-step, if
# that is there, each time it is asked.
cat >"$work/bin/date" <<'EOF'
#!/bin/bash
now=$(cat "$CI_TEST_DATA/now")
[ -f "$CI_TEST_DATA/now-step" ] && echo $((now + $(cat "$CI_TEST_DATA/now-step"))) >"$CI_TEST_DATA/now"
exec /bin/date -r "$now" "$@"
EOF
cat >"$work/bin/launchctl" <<'EOF'
#!/bin/bash
echo "launchctl $*" >>"$CI_TEST_DATA/launchctl.log"
EOF
printf '#!/bin/bash\nexit 0\n' >"$work/bin/caffeinate"
chmod +x "$work/bin/make" "$work/bin/gh" "$work/bin/bd" "$work/bin/date" "$work/bin/launchctl" "$work/bin/caffeinate"

# The repo: the runner and what its scrubber reads, pushed to a bare origin.
dev="$work/dev"
origin="$work/origin.git"
mkdir -p "$dev/scripts" "$dev/site/scripts"
cp "$repo_root/scripts/ci.sh" "$repo_root/scripts/ci-scrub.mjs" "$repo_root/scripts/build-test-needed.sh" "$dev/scripts/"
printf '%s\n' '<!-- build-test-paths:start -->' '- Creating: `create.swift`' '<!-- build-test-paths:end -->' >"$dev/CONTRIBUTING.md"
cp "$repo_root/site/scripts/check.mjs" "$repo_root/site/scripts/features.mjs" "$dev/site/scripts/"
echo "/.build/" >"$dev/.gitignore"
printf '#!/bin/bash\necho "$*" >>"$CI_TEST_DATA/stop-test-vms.log"\n' >"$dev/scripts/stop-test-vms.sh"
chmod +x "$dev/scripts/stop-test-vms.sh"
g() { git -C "$dev" "$@"; }
g init -q -b main
g config user.name test
g config user.email test@example.com
g add -A
g commit -q -m first
git init -q --bare "$origin"
g remote add origin "$origin"
g push -q origin main

export HOME="$work/home"
export HOBO_CI_HOME="$HOME/ci"
ci_home="$HOBO_CI_HOME"
checkout="$ci_home/checkout"
plist="$HOME/Library/LaunchAgents/com.hobo.ci.plist"
# Midnight of a day, UTC; the tests run at noon unless they say otherwise.
day=1799971200
at() { rm -f "$data/now-step"; echo $((day + $1 * 3600)) >"$data/now"; }
at 12

# ci COMMAND...: runs the runner's checkout's script, its output in $work/out.log
ci() { (cd "$dev" && "$checkout/scripts/ci.sh" "$@" >"$work/out.log" 2>&1); }
# merge: a new commit on origin's main, as a merge leaves it; its hash is $sha
merge() {
    g commit -q --allow-empty -m "a merge"
    g push -q origin main
    sha=$(g rev-parse HEAD)
}
# passes TEST VM: how many passes of make test and of the VM tests a nightly makes
passes() { printf 'NIGHTLY_TEST_RUNS=%s\nNIGHTLY_VM_RUNS=%s\nNIGHTLY_PAUSE=0\n' "$1" "$2" >"$ci_home/config"; }
# reset: a new commit to test, with everything passing, nobody in the way, no todos, at noon, and a
# nightly of one pass each
reset() {
    rm -f "${data:?}"/make-* "$data"/*.log "$data"/slot-holder "$data"/todos-* "$data"/todo-* "$data"/history* \
        "$data"/bd-fails "$data"/sync-fails "$data"/on-pull "$ci_home"/todos-unsent "$ci_home"/results-unsent "$data"/gh-fails "$data"/post-fails "$ci_home"/nightly-last "$ci_home"/last-vm-result
    rm -rf "$HOME/.hobo"
    at 12
    passes 1 1
    merge
}
status_of() { awk -F '\t' -v c="$1" '$1 == c { print $2 ": " $3 }' "$data/statuses/$sha" 2>/dev/null; }
made() { cat "$data/make.log" 2>/dev/null; }
said() { grep -qF -- "$1" "$work/out.log" || { cat "$work/out.log"; return 1; }; }
has() { grep -qF -- "$2" "$1" || { cat "$1"; return 1; }; }
lacks() { ! grep -qF -- "$2" "$1" || { cat "$1"; return 1; }; }
# A failed test as Swift Testing prints it, with a private path in what it recorded.
swift_failure() { # swift_failure NAME
    cat <<EOF
echo '◇ Test $1 started.'
echo "✘ Test $1 recorded an issue at GuestTests.swift:12:5: read \$HOME/Hobo/secret from someone@gsquared.app"
echo '✘ Test $1 failed after 0.5 seconds with 1 issue.'
echo '✘ Test run with 40 tests failed after 9.1 seconds with 1 issue.'
exit 1
EOF
}

# --- install ---

touch "$data/no-remote"
(cd "$dev" && scripts/ci.sh install >"$work/out.log" 2>&1)
check "an install from a checkout with no Beads remote fails" [ $? = 1 ]
check "and says what is missing" said "no Beads remote here to copy the todos from"
check "and loads nothing" [ ! -e "$data/launchctl.log" ]
rm "$data/no-remote"
touch "$data/init-fails"
(cd "$dev" && scripts/ci.sh install >"$work/out.log" 2>&1)
check "so does one that can't copy the todos" [ $? = 1 ]
check "which names the remote" said "couldn't copy the todos from git+ssh://planning.git"
check "and leaves no copy" [ ! -e "$ci_home/todos" ]
rm "$data/init-fails"
touch "$data/init-killed"
{ (cd "$dev" && exec scripts/ci.sh install >"$work/out.log" 2>&1); } 2>/dev/null
check "an install killed while it copies the todos leaves no half copy in their place" [ ! -e "$ci_home/todos" ]
check "having begun one" [ -d "$ci_home/todos.new/.beads" ]
rm "$data/init-killed" "$data/bd.log"
(cd "$dev" && scripts/ci.sh install >"$work/out.log" 2>&1)
check "install succeeds" [ $? = 0 ]
check "and clones the repo for the runner" [ "$(git -C "$checkout" rev-parse HEAD)" = "$(g rev-parse HEAD)" ]
check "and writes a LaunchAgent that runs the checkout's tick" has "$plist" "<string>$checkout/scripts/ci.sh</string>"
check "every five minutes" has "$plist" "<integer>300</integer>"
check "not throttled as a background job, which has tests time out" \
    [ "$(/usr/libexec/PlistBuddy -c 'Print :ProcessType' "$plist")" = Standard ]
check "with the installing shell's PATH" has "$plist" "<string>$PATH</string>"
check "and loads it" has "$data/launchctl.log" "launchctl bootstrap gui/$(id -u) $plist"
check "and copies the todos from this checkout's Beads remote" [ "$(cat "$ci_home/todos/.beads/remote")" = git+ssh://planning.git ]
(cd "$dev" && scripts/ci.sh install >"$work/out.log" 2>&1)
check "installing again keeps the copy" [ "$(grep -c ': init' "$data/bd.log")" = 1 ]
mkdir -p "$checkout/.build/hobo/bin"
cat >"$checkout/.build/hobo/bin/hobo" <<'EOF'
#!/bin/bash
echo "hobo $*" >>"$CI_TEST_DATA/hobo.log"
EOF
chmod +x "$checkout/.build/hobo/bin/hobo"

fresh="HOBO_MACOS_VM=nightly-macos HOBO_MACOS26_VM=nightly-macos26 HOBO_LINUX_VM=nightly-linux HOBO_WINDOWS_VM="
# What a nightly of one pass each makes.
one_night="$(printf 'make %s\n' test "test-vms $fresh" "integration-test $fresh" build-test integration-test)"

# --- by day ---

reset
ci tick
check "a tick at noon succeeds" [ $? = 0 ]
check "and tests nothing, though main has a new commit" [ ! -e "$data/make.log" ]
check "and posts nothing" [ ! -e "$data/posts.log" ]

# --- a commit's results ---

reset
ci nightly
check "a nightly moves the checkout to origin's main" [ "$(git -C "$checkout" rev-parse HEAD)" = "$sha" ]
check "and runs every kind of test" [ "$(made)" = "$one_night" ]
check "each set's result is on the commit" \
    [ "$(status_of hobo/test)$(status_of hobo/vm-tests)$(status_of hobo/build-tests)" = "success: passedsuccess: passedsuccess: passed" ]
check "only the nightly is said to be running meanwhile" [ "$(cut -f 2,3 "$data/posts.log" | tr '\t\n' ' |')" = "hobo/nightly pending|hobo/test success|hobo/build-tests success|hobo/vm-tests success|hobo/nightly success|" ]
check "the logs are kept under the commit" [ -f "$ci_home/logs/$sha/nightly-test-1.log" ]
check "the VM tests and the builds are told not to wait for the Mac inside the lock" \
    [ "$(grep -c -E '^(integration|build)-test wait=0 guests=unset$' "$data/make-env.log")" = 3 ]
check "no step sees the variables the runner set for itself, after the update it began with" \
    [ "$(sort -u "$data/make-ci-env.log" | grep -c -v 'updated=unset running=unset')" = 0 ]

# first_fails TARGET TEST: the target's first run fails that test, and later ones pass
first_fails() {
    {
        echo "echo x >>\"\$CI_TEST_DATA/$1-runs.log\""
        echo "[ \"\$(grep -c . \"\$CI_TEST_DATA/$1-runs.log\")\" = 1 ] || exit 0"
        swift_failure "$2"
    } >"$data/make-$1"
}

reset
passes 3 1
first_fails test 'guestCopy()'
ci nightly
check "a commit passed when one pass did, and the status names what failed in the others" \
    [ "$(status_of hobo/test)" = "success: passed 2 of 3 times; failed now and then: guestCopy()" ]
check "though the nightly failed" has "$data/statuses/$sha" "hobo/nightly	failure	failed; passed make test 2/3"

reset
swift_failure 'guestCopy()' >"$data/make-test"
ci nightly
check "a test that fails every time fails the commit" [ "$(status_of hobo/test)" = "failure: failed: guestCopy()" ]
rm "$data/make-test"
ci nightly
check "until a later night passes on it" [ "$(status_of hobo/test)" = "success: passed" ]

# --- a failure files a todo ---

reset
swift_failure 'guestCopy()' >"$data/make-test"
ci nightly
check "a failed test files a todo titled after it" [ "$(cat "$data/todos-open")" = "hobo-101	Test failure on main: guestCopy()" ]
check "and labelled" has "$data/todo-hobo-101" "-l test-failure -p 1 -t bug"
check "in the runner's own copy of the todos" lacks "$data/bd.log" "none: "
check "and sent" has "$data/bd.log" "$ci_home/todos/.beads: dolt push"
check "it says where it failed" has "$data/todo-hobo-101" "\`guestCopy()\` failed on \`main\` at ${sha:0:8}, in 1 of 1 passes of make test in the nightly run of 2027-01-15."
check "with the test's output, the home folder and the address taken out" has "$data/todo-hobo-101" "recorded an issue at GuestTests.swift:12:5: read ~/Hobo/secret from [private]"
check "and no home folder anywhere" lacks "$data/todo-hobo-101" "$HOME"
check "and where the full log is" has "$data/todo-hobo-101" "\`~/ci/logs/$sha/nightly-test-1.log\`"
check "the VM tests still run" [ "$(status_of hobo/vm-tests)" = "success: passed" ]

merge
ci nightly
check "the same test failing on a later commit adds to the open todo" has "$data/todo-hobo-101" "comment:"
check "naming that commit" has "$data/todo-hobo-101" "failed on \`main\` at ${sha:0:8}"
check "and files no second one" [ "$(grep -c . "$data/todos-open")" = 1 ]

reset
swift_failure 'guestCopy()' >"$data/make-test"
printf 'hobo-%s\tTest failure on main: %s\n' 90 'guestCopy()' 80 'guestCopy()' 95 'guestCopy() twice' >"$data/todos-closed"
ci nightly
check "a test whose todo was closed gets a new one" [ "$(cat "$data/todos-open")" = "hobo-101	Test failure on main: guestCopy()" ]
check "that names the newest closed one with its title" has "$data/todo-hobo-101" "It failed before: hobo-90."

reset
swift_failure 'guestCopy()' >"$data/make-test"
printf 'hobo-90\tTest failure on main: guestCopy()\n' >"$data/todos-open"
echo '[ ! -e todos-open ] || [ -e todos-closed ] || mv todos-open todos-closed' >"$data/on-pull"
ci nightly
check "also when it was closed elsewhere since the runner's last sync" [ "$(cat "$data/todos-open")" = "hobo-101	Test failure on main: guestCopy()" ]
check "and the closed one gets no comment" [ ! -e "$data/todo-hobo-90" ]

reset
printf 'echo "--- FAIL: TestProtocol (0.01s)"\necho "    protocol_test.go:9: got 2"\nexit 1\n' >"$data/make-test"
printf 'echo "FAIL  a step that fails ends the release"\nexit 1\n' >"$data/make-integration-test"
ci nightly
check "a failed go test is named" [ "$(status_of hobo/test)" = "failure: failed: TestProtocol" ]
check "and a failed check of a script's test" [ "$(status_of hobo/vm-tests)" = "failure: failed: a step that fails ends the release" ]

reset
long="a test whose name says all that it checks, $(printf 'and more, %.0s' 1 2 3 4 5 6 7 8 9 10)to the end"
printf 'echo "FAIL  %s"\nexit 1\n' "$long" >"$data/make-test"
ci nightly
full="failed: $long"
check "a long name is cut in the status, to what GitHub takes" [ "$(status_of hobo/test)" = "failure: ${full:0:140}" ]
check "and whole in the todo's title" [ "$(cat "$data/todos-open")" = "hobo-101	Test failure on main: $long" ]

reset
cat >"$data/make-test" <<'EOF'
echo '✘ Test case passing 1 argument path → ["dev:"] to refuses(path:) failed after 0.1 seconds with 1 issue.'
echo '✘ Test refuses(path:) with 6 test cases failed after 0.5 seconds with 1 issue.'
exit 1
EOF
ci nightly
check "a failed test with arguments is named once, without its cases" [ "$(cat "$data/todos-open")" = "hobo-101	Test failure on main: refuses(path:)" ]

reset
printf 'echo "README.md is out of date"\necho "make: *** [readme-check] Error 1"\nexit 2\n' >"$data/make-test"
ci nightly
check "a step that fails with no test named is filed as the step, with the target that stopped it" \
    [ "$(cat "$data/todos-open")" = "hobo-101	Test failure on main: make test (readme-check)" ]
check "with the end of its log" has "$data/todo-hobo-101" "README.md is out of date"

reset
printf 'echo "error: no such module"\necho "make: *** [Makefile:66: test] Error 1"\nexit 2\n' >"$data/make-test"
{ swift_failure 'first()'; } | sed '$d' >"$data/make-integration-test"
swift_failure 'second()' >>"$data/make-integration-test"
ci nightly
check "a step stopped by its own target is filed as the step alone" has "$data/todos-open" "Test failure on main: make test"
check "two failed tests get a todo each" [ "$(grep -c . "$data/todos-open")" = 3 ]
check "and the status names both" [ "$(status_of hobo/vm-tests)" = "failure: failed: first(), second()" ]

reset
swift_failure 'linuxBuild()' >"$data/make-build-test"
ci nightly
check "a failed build fails the commit's build tests" [ "$(status_of hobo/build-tests)" = "failure: failed: linuxBuild()" ]
check "and the nightly" \
    [ "$(status_of hobo/nightly)" = "failure: failed; passed make test 1/1, fresh builds 1/1, fresh VM tests 1/1, build tests 0/1, VM tests 1/1; no Windows ISO" ]
check "and is filed" has "$data/todo-hobo-101" "in 1 of 1 passes of the build tests in the nightly run of"
check "the VM tests' own result stands" [ "$(status_of hobo/vm-tests)" = "success: passed" ]

# --- giving way ---

reset
lockf -k "$ci_home/run.lock" sleep 30 &
holder=$!
sleep 0.3
at 2
ci tick
check "a tick while a run is going succeeds" [ $? = 0 ]
check "and does nothing" [ ! -e "$data/make.log" ]
pkill -P "$holder" sleep
wait "$holder" 2>/dev/null

reset
at 2
mkdir -p "$HOME/.hobo/release"
(exec -a scripts/release.sh sleep 60) &
release=$!
echo "$release" >"$HOME/.hobo/release/pid"
ci tick
check "no nightly starts while make release runs" [ ! -e "$data/make.log" ]
check "and says why" said "make release is running on this Mac"
kill "$release"
wait "$release" 2>/dev/null
ci tick
check "once it is over, the nightly runs, though the release left its process's ID" [ "$(made)" = "$one_night" ]

# What make integration-test says, and how it ends, when its check of the Mac finds it not ready.
not_ready() {
    cat <<'EOF'
echo "integration-test: no tests were run: gave up after 0s waiting (HOBO_INTEGRATION_WAIT sets how long) for" >&2
echo "  the screen to be unlocked: a suspended VM can't be resumed while it is locked" >&2
echo "make: *** [integration-test] Error 1" >&2
exit 2
EOF
}

reset
not_ready >"$data/make-integration-test"
ci nightly
check "VM tests that didn't run, the Mac not being ready, are no result" [ -z "$(status_of hobo/vm-tests)" ]
check "nor a failure to file" [ ! -e "$data/todos-open" ]
check "nor is the time of a VM result kept" [ ! -e "$ci_home/last-vm-result" ]

reset
printf 'echo "integration-test: can%st run the tests:" >&2\necho "  %s/ci/checkout/.build/hobo/bin/hobo list failed" >&2\nexit 2\n' "'" "$HOME" >"$data/make-integration-test"
ci nightly
check "nor are VM tests that can't run on this Mac" [ -z "$(status_of hobo/vm-tests)" ]
check "and the runner's log says what it lacks" said "the Mac isn't ready for the VM tests: ~/ci/checkout/.build/hobo/bin/hobo list failed"

# --- a run that is going ---

ci running
check "with no run going, running says so by its exit status" [ $? = 1 ]
ci stop
check "and stop has nothing to do" said "no run is going"

reset
at 2
# A step that outlives a SIGTERM to its parent alone, as a test's own processes do.
cat >"$data/make-test" <<'EOF'
sleep 300 &
echo $! >"$CI_TEST_DATA/step.pid"
wait
EOF
rm -f "$data/step.pid"
# In a process group of its own, as launchd starts it.
(cd "$dev" && exec perl -e 'setpgrp(0, 0); exec @ARGV' "$checkout/scripts/ci.sh" tick >"$work/run.log" 2>&1) &
run=$!
tries=0
until [ -s "$data/step.pid" ] || [ "$tries" -ge 100 ]; do tries=$((tries + 1)); sleep 0.1; done
ci running
check "a run that is going is named by its commit" said "the nightly tests of ${sha:0:8}, since "
(cd "$dev" && scripts/ci.sh status "$sha" >"$work/out.log" 2>&1)
check "and status says that it is running here" said "  hobo/nightly: running on this Mac"
ci stop
check "stop succeeds" [ $? = 0 ]
wait "$run" 2>/dev/null
check "and ends what the run had started" sh -c "! kill -0 $(cat "$data/step.pid") 2>/dev/null"
check "and its VMs" has "$data/stop-test-vms.log" "$checkout/.build/hobo/bin/hobo"
check "those built from scratch too" has "$data/hobo.log" "hobo delete nightly-macos --force"
check "and says so on the commit" [ "$(status_of hobo/nightly)" = "error: stopped before it finished" ]
rm "$data/make-test" "$data/make.log"
ci tick
check "the same night's next tick starts it again" [ "$(made)" = "$one_night" ]

# --- GitHub out of reach ---

reset
touch "$data/post-fails"
ci nightly
check "a nightly runs though GitHub takes no results" [ "$(made)" = "$one_night" ]
check "which are then not on the commit" [ -z "$(status_of hobo/test)" ]
tested=$sha
merge
rm "$data/make.log"
ci tick
check "a tick that can't post them either keeps them" [ "$(grep -c "^$tested" "$ci_home/results-unsent")" = 4 ]
rm "$data/post-fails"
ci tick
sha=$tested
check "a later one posts them, on the commit they are of" \
    [ "$(status_of hobo/test)$(status_of hobo/vm-tests)$(status_of hobo/build-tests)" = "success: passedsuccess: passedsuccess: passed" ]
check "once" [ ! -e "$ci_home/results-unsent" ]
check "without running a test" [ ! -e "$data/make.log" ]

# --- the todos out of reach ---

reset
swift_failure 'guestCopy()' >"$data/make-test"
touch "$data/sync-fails"
ci nightly
check "a nightly that can't sync the todos runs no VM tests, and says why" \
    [ "$(status_of hobo/nightly)" = "failure: failed; passed make test 0/1; no VM tests (couldn't sync the todos for the macOS VM slot)" ]
check "a failure is filed in the runner's copy when it can't be sent" [ "$(cat "$data/todos-open")" = "hobo-101	Test failure on main: guestCopy()" ]
rm "$data/sync-fails" "$data/bd.log"
ci tick
check "and the next tick sends it" has "$data/bd.log" "dolt push"
rm "$data/bd.log"
ci tick
check "once" [ ! -e "$data/bd.log" ]

reset
swift_failure 'guestCopy()' >"$data/make-test"
touch "$data/bd-fails"
ci nightly
check "a failure that can't be filed still fails the commit" [ "$(status_of hobo/test)" = "failure: failed: guestCopy()" ]
check "and the runner's log says so" said "couldn't file a todo for guestCopy()"

reset
mv "$ci_home/todos" "$ci_home/todos-away"
ci nightly
check "a runner with no copy of the todos fails" [ $? != 0 ]
check "and says what makes one" said "run make ci-install"
check "and tests nothing" [ ! -e "$data/make.log" ]
mv "$ci_home/todos-away" "$ci_home/todos"

# --- old logs ---

reset
ci nightly
other="$ci_home/logs/0123456789abcdef0123456789abcdef01234567"
mkdir -p "$other"
touch -t 202001010000 "$other" "$ci_home/logs/$sha"
ci nightly
check "a commit's logs older than LOG_DAYS are deleted" [ ! -e "$other" ]
check "but not those of the commit under test, though as old" [ -e "$ci_home/logs/$sha/nightly-test-1.log" ]

# --- the nightly ---

deletes=$(printf 'hobo delete %s --force\n' nightly-macos nightly-macos26 nightly-linux nightly-windows)

reset
at 2
printf 'NIGHTLY_TEST_RUNS=2\nNIGHTLY_VM_RUNS=2\nNIGHTLY_PAUSE=0\n' >"$ci_home/config"
ci tick
check "a tick at two at night runs the nightly" [ $? = 0 ]
check "make test as often as the config says, the kept VMs' recipes from scratch, the tests on them, then the VM tests as often" \
    [ "$(made)" = "$(printf 'make %s\n' test test "test-vms $fresh" "integration-test $fresh" build-test integration-test integration-test)" ]
check "the fresh VMs are deleted before the build, in case a killed run left them, and after the tests" \
    [ "$(cat "$data/hobo.log")" = "$(printf '%s\n%s' "$deletes" "$deletes")" ]
check "the nightly's result is on the commit" \
    [ "$(status_of hobo/nightly)" = "success: passed make test 2/2, fresh builds 1/1, fresh VM tests 1/1, build tests 1/1, VM tests 2/2; no Windows ISO" ]
check "and the commit's own results" [ "$(status_of hobo/test)$(status_of hobo/vm-tests)$(status_of hobo/build-tests)" = "success: passedsuccess: passedsuccess: passed" ]
rm "$data/make.log"
ci tick
check "a later tick the same night runs no second nightly" [ ! -e "$data/make.log" ]
at 26
merge
ci tick
check "the next night's does" has "$data/make.log" "make test-vms"

reset
at 8
ci tick
check "after the nightly's hours, a tick starts none" [ ! -e "$data/make.log" ]

reset
at 2
printf 'NIGHTLY_TEST_RUNS=1\nNIGHTLY_VM_RUNS=1\nNIGHTLY_PAUSE=0\nHOBO_WINDOWS_ISO=/isos/windows.iso\n' >"$ci_home/config"
ci tick
check "with an ISO, Windows is built from scratch too, by the recipe and by the build tests" \
    [ "$(made)" = "$(printf 'make %s\n' test "test-vms ${fresh}nightly-windows iso=/isos/windows.iso" "integration-test ${fresh}nightly-windows" "build-test iso=/isos/windows.iso" integration-test)" ]
check "and the result doesn't say Windows was left out" lacks "$data/statuses/$sha" "no Windows ISO"

reset
at 2
printf 'NIGHTLY_TEST_RUNS=1\nNIGHTLY_VM_RUNS=3\nNIGHTLY_PAUSE=0\n' >"$ci_home/config"
cat >"$data/make-integration-test" <<EOF
echo x >>"\$CI_TEST_DATA/vm-passes.log"
[ "\$(grep -c . "\$CI_TEST_DATA/vm-passes.log")" = 3 ] || exit 0
$(swift_failure 'clipboardSync()')
EOF
ci tick
check "a test that fails in one pass of three fails the nightly" \
    [ "$(status_of hobo/nightly)" = "failure: failed; passed make test 1/1, fresh builds 1/1, fresh VM tests 1/1, build tests 1/1, VM tests 2/3; no Windows ISO" ]
check "and its todo says in how many" has "$data/todo-hobo-101" "in 1 of 3 passes of the VM tests in the nightly run of 2027-01-15."
check "once" [ "$(grep -c 'failed on' "$data/todo-hobo-101")" = 1 ]
check "with the log of the pass that failed" has "$data/todo-hobo-101" "logs/$sha/nightly-vm-2.log"
check "and it is sent" has "$data/bd.log" "$ci_home/todos/.beads: dolt push"
check "the commit's VM tests passed, now and then" [ "$(status_of hobo/vm-tests)" = "success: passed 2 of 3 times; failed now and then: clipboardSync()" ]
rm -f "$data/vm-passes.log"

reset
at 2
printf 'NIGHTLY_TEST_RUNS=1\nNIGHTLY_VM_RUNS=1\nNIGHTLY_PAUSE=0\n' >"$ci_home/config"
printf 'echo "create: the installer failed"\nexit 1\n' >"$data/make-test-vms"
ci tick
check "a from-scratch build that fails is filed as its step" [ "$(cat "$data/todos-open")" = "hobo-101	Test failure on main: make test-vms" ]
check "the tests on the fresh VMs don't run, and those on the kept VMs do" \
    [ "$(made)" = "$(printf 'make %s\n' test "test-vms $fresh" build-test integration-test)" ]
check "and what the build left is deleted" [ "$(cat "$data/hobo.log")" = "$(printf '%s\n%s' "$deletes" "$deletes")" ]

reset
at 2
printf 'NIGHTLY_TEST_RUNS=1\nNIGHTLY_VM_RUNS=1\nNIGHTLY_PAUSE=0\n' >"$ci_home/config"
echo hobo-7 >"$data/slot-holder"
echo $((day - 3600)) >"$ci_home/last-vm-result"
ci tick
check "a nightly while a todo holds the macOS VM slot runs no VM tests" [ "$(made)" = "make test" ]
check "and says why" [ "$(status_of hobo/nightly)" = "success: passed make test 1/1; no VM tests (hobo-7 has the macOS VM slot)" ]

reset
at 2
printf 'NIGHTLY_TEST_RUNS=1\nNIGHTLY_VM_RUNS=1\nNIGHTLY_PAUSE=0\n' >"$ci_home/config"
echo hobo-7 >"$data/slot-holder"
echo $((day - 30 * 3600)) >"$ci_home/last-vm-result"
ci tick
nomac="HOBO_MACOS_VM= HOBO_MACOS26_VM= HOBO_LINUX_VM=nightly-linux HOBO_WINDOWS_VM="
check "but with no VM result since the night before last, it runs them without the macOS guests or the macOS build" \
    [ "$(made)" = "$(printf 'make %s\n' test "test-vms $nomac" "integration-test HOBO_MACOS_VM= HOBO_MACOS26_VM= $nomac" "build-test HOBO_OS_BUILDS=linux windows" "integration-test HOBO_MACOS_VM= HOBO_MACOS26_VM=")" ]
check "and says so" has "$data/statuses/$sha" "VM tests 1/1; no macOS (hobo-7 has its slot); no Windows ISO"
check "and tells the check of the Mac that no macOS guest is tested" has "$data/make-env.log" "integration-test wait=0 guests=linux windows ios android"
check "leaving the commit's own VM results to a run with macOS" [ -z "$(status_of hobo/vm-tests)$(status_of hobo/build-tests)" ]
check "the time of the VM result is kept" [ "$(cat "$ci_home/last-vm-result")" -gt "$day" ]

reset
at 2
printf 'NIGHTLY_TEST_RUNS=1\nNIGHTLY_VM_RUNS=2\nNIGHTLY_PAUSE=0\n' >"$ci_home/config"
# Not ready the first two times it is asked, then ready.
cat >"$data/make-integration-test" <<EOF
echo x >>"\$CI_TEST_DATA/vm-passes.log"
[ "\$(grep -c . "\$CI_TEST_DATA/vm-passes.log")" -le 2 ] || exit 0
$(not_ready)
EOF
ci tick
check "a nightly asks again when the Mac isn't ready for the VM tests, and counts only passes that ran" \
    [ "$(status_of hobo/nightly)" = "success: passed make test 1/1, fresh builds 1/1, fresh VM tests 1/1, build tests 1/1, VM tests 2/2; no Windows ISO" ]
check "having asked five times for three passes" [ "$(grep -c . "$data/vm-passes.log")" = 5 ]
rm -f "$data/vm-passes.log"

reset
at 2
printf 'NIGHTLY_TEST_RUNS=1\nNIGHTLY_VM_RUNS=2\nNIGHTLY_PAUSE=0\n' >"$ci_home/config"
not_ready >"$data/make-integration-test"
echo 300 >"$data/now-step"
ci tick
check "a Mac that isn't ready all night leaves the nightly without VM tests, and says so" \
    has "$data/statuses/$sha" "hobo/nightly	success	passed make test 1/1, fresh builds 1/1; no Windows ISO; Mac not ready for VM tests; stopped at 7:00"
check "and that is no failure to file" [ ! -e "$data/todos-open" ]

reset
at 12
printf 'NIGHTLY_TEST_RUNS=1\nNIGHTLY_VM_RUNS=2\nNIGHTLY_PAUSE=0\n' >"$ci_home/config"
not_ready >"$data/make-integration-test"
ci nightly
check "a nightly started by hand has no cut-off, and doesn't wait for the Mac" \
    has "$data/statuses/$sha" "hobo/nightly	success	passed make test 1/1, fresh builds 1/1, build tests 1/1; no Windows ISO; Mac not ready for VM tests"

reset
at 2
printf 'NIGHTLY_TEST_RUNS=50\nNIGHTLY_VM_RUNS=1\nNIGHTLY_PAUSE=0\n' >"$ci_home/config"
# Each look at the clock is ten minutes on, so seven o'clock comes during the passes of make test.
echo 600 >"$data/now-step"
ci tick
check "a nightly stops at its cut-off" has "$data/statuses/$sha" "; stopped at 7:00"
some_passes() { local passes; passes=$(grep -c '^make test$' "$data/make.log") && [ "$passes" -gt 0 ] && [ "$passes" -lt 50 ]; }
check "having run some passes of make test and not all" some_passes
check "and no VM tests after it" lacks "$data/make.log" "integration-test"
at 12

# --- status ---

reset
swift_failure 'guestCopy()' >"$data/make-integration-test"
ci nightly
(cd "$dev" && scripts/ci.sh status "$sha" >"$work/out.log" 2>&1)
check "status of a commit succeeds, whatever its results" [ $? = 0 ]
check "and prints each" said "  hobo/test: success, passed"
check "the failures too" said "  hobo/vm-tests: failure, failed: guestCopy()"
check "and the open test failures" said "  hobo-101 Test failure on main: guestCopy()"
g fetch -q origin
(cd "$dev" && scripts/ci.sh status >"$work/out.log" 2>&1)
check "with no commit named, it is origin/main's" said "main's tests at ${sha:0:8}:"

reset
printf 'hobo/vm-tests\tpending\trunning\n' >"$data/statuses/$sha"
(cd "$dev" && scripts/ci.sh status "$sha" >"$work/out.log" 2>&1)
check "a commit that isn't tested yet is said to be so" said "  hobo/nightly: not run on this commit"
check "and a run that was killed isn't said to be running" said "  hobo/vm-tests: started and never finished, unless it is running on another Mac"
touch "$data/gh-fails"
(cd "$dev" && scripts/ci.sh status "$sha" >"$work/out.log" 2>&1)
check "status exits 3 when GitHub can't be asked" [ $? = 3 ]

# --- last-pass ---

# history NEXT COMMIT=STATE...: a page of GitHub's answer, each commit with that result of the VM tests
# (none when it is empty), and the cursor of the next page, if any
history() {
    local next=$1
    shift
    printf '%s\n' "$@" | jq -R -s --arg next "$next" '{data: {repository: {object: {history: {
        pageInfo: {endCursor: $next, hasNextPage: ($next != "")},
        nodes: [split("\n")[] | select(. != "") | split("=") | {oid: .[0], status: (if .[1] == "" then null else
            {contexts: [{context: "hobo/vm-tests", state: .[1], description: "said"}, {context: "hobo/test", state: "SUCCESS", description: "passed"}]} end)}]
    }}}}}'
}
last_pass() { (cd "$dev" && scripts/ci.sh last-pass "$@" >"$work/out.log" 2>&1); }

reset
history "" 1111111111= 2222222222=FAILURE 3333333333=PENDING 4444444444=SUCCESS 5555555555=FAILURE >"$data/history"
last_pass hobo/vm-tests "$sha"
check "last-pass prints the newest commit that passed, then what failed after it" \
    [ "$(cat "$work/out.log")" = "$(printf '4444444444\n22222222: said')" ]
history p2 1111111111=FAILURE >"$data/history"
history "" 2222222222=SUCCESS >"$data/history-p2"
last_pass hobo/vm-tests "$sha"
check "also when it is further back than GitHub answers at once" [ "$(cat "$work/out.log")" = "$(printf '2222222222\n11111111: said')" ]
history "" 1111111111=FAILURE 2222222222= >"$data/history"
last_pass hobo/vm-tests "$sha"
check "and none when no commit passed" [ "$(cat "$work/out.log")" = "$(printf 'none\n11111111: said')" ]
# A history with no end: its second page names itself as the next.
history again 1111111111=FAILURE >"$data/history"
history again 2222222222= >"$data/history-again"
rm "$data/graphql.log"
last_pass hobo/vm-tests "$sha"
check "nor when none of the newest 500 did, as far back as it looks" \
    [ "$(cat "$work/out.log") $(grep -c . "$data/graphql.log")" = "$(printf 'none\n11111111: said') 5" ]
echo '{"data": {"repository": {"object": null}}}' >"$data/history"
last_pass hobo/vm-tests "$sha"
check "a commit GitHub doesn't have exits 3" [ $? = 3 ]
touch "$data/gh-fails"
last_pass hobo/vm-tests "$sha"
check "as does a GitHub that can't be asked" [ $? = 3 ]

# --- uninstall ---

# While a run is going whose process isn't on record.
rm -f "$ci_home/run.pid" "$data/launchctl.log"
lockf -k "$ci_home/run.lock" sleep 30 &
holder=$!
sleep 0.3
(cd "$dev" && scripts/ci.sh uninstall >"$work/out.log" 2>&1)
check "uninstall says when it can't stop a run itself" said "couldn't tell which process the run is"
pkill -P "$holder" sleep
wait "$holder" 2>/dev/null
check "and unloads the LaunchAgent" has "$data/launchctl.log" "launchctl bootout gui/$(id -u)/com.hobo.ci"
check "and removes it" [ ! -e "$plist" ]
check "the checkout and the logs stay" [ -d "$checkout/.git" ]

echo
if [ "$failures" -gt 0 ]; then
    echo "$failures check(s) failed"
    exit 1
fi
echo "all checks passed"
