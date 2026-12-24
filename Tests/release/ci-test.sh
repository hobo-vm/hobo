#!/bin/bash
# Test of scripts/ci.sh, the runner that tests main after merges and every night: what it runs and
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
# reset: a new commit to test, with everything passing, nobody in the way, no todos, at noon. The
# build tests passed on the commit before it, so it needs none.
reset() {
    rm -f "${data:?}"/make-* "$data"/*.log "$data"/slot-holder "$data"/todos-* "$data"/todo-* \
        "$data"/bd-fails "$data"/sync-fails "$data"/on-pull "$ci_home"/todos-unsent "$data"/gh-fails "$data"/post-fails "$ci_home"/config "$ci_home"/nightly-last "$ci_home"/last-vm-result
    at 12
    builds_passed "$(g rev-parse HEAD)"
    merge
}
builds_passed() { echo "$1" >"$ci_home/build-tests-passed"; }
# merge_create: as merge, of a change to what the build tests cover
merge_create() {
    echo x >>"$dev/create.swift"
    g add -A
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

# --- after a merge ---

reset
ci tick
check "a tick at noon succeeds" [ $? = 0 ]
check "it moves the checkout to origin's main" [ "$(git -C "$checkout" rev-parse HEAD)" = "$sha" ]
check "and runs make test, then the VM tests" [ "$(made)" = "$(printf 'make test\nmake integration-test')" ]
check "make test's result is on the commit" [ "$(status_of hobo/test)" = "success: passed" ]
check "and the VM tests'" [ "$(status_of hobo/vm-tests)" = "success: passed" ]
check "each said to be running first" [ "$(cut -f 2,3 "$data/posts.log" | tr '\t\n' ' |')" = "hobo/test pending|hobo/test success|hobo/build-tests success|hobo/vm-tests pending|hobo/vm-tests success|" ]
check "the logs are kept under the commit" [ -f "$ci_home/logs/$sha/test.log" ]
check "the VM tests are told not to wait for the Mac inside the lock" has "$data/make-env.log" "integration-test wait=0 guests=unset"
check "no step sees the variables the runner set for itself, after the update it began with" \
    [ "$(cat "$data/make-ci-env.log")" = "$(printf '%s updated=unset running=unset\n' test integration-test)" ]
rm "$data/make.log" "$data/posts.log"
ci tick
check "a commit that has its results isn't tested again" [ ! -e "$data/make.log" ]
check "nor are its results posted again" [ ! -e "$data/posts.log" ]

reset
first=$sha
merge
ci after-merge
check "of two merges since the last run, the newest is tested" [ "$(status_of hobo/test)" = "success: passed" ]
check "once, and not the older" [ "$(made)" = "$(printf 'make test\nmake integration-test')" ]
check "which gets no result" [ ! -e "$data/statuses/$first" ]

# --- a failure files a todo ---

reset
swift_failure 'guestCopy()' >"$data/make-test"
ci tick
check "a failed test fails hobo/test, by its name" [ "$(status_of hobo/test)" = "failure: failed: guestCopy() (hobo-101)" ]
check "the todo it names is titled after the test" [ "$(cat "$data/todos-open")" = "hobo-101	Test failure on main: guestCopy()" ]
check "and labelled" has "$data/todo-hobo-101" "-l test-failure -p 1 -t bug"
check "in the runner's own copy of the todos" lacks "$data/bd.log" "none: "
check "and sent" has "$data/bd.log" "$ci_home/todos/.beads: dolt push"
check "it says where it failed" has "$data/todo-hobo-101" "\`guestCopy()\` failed on \`main\` at ${sha:0:8}, in make test after a merge."
check "with the test's output, the home folder and the address taken out" has "$data/todo-hobo-101" "recorded an issue at GuestTests.swift:12:5: read ~/Hobo/secret from [private]"
check "and no home folder anywhere" lacks "$data/todo-hobo-101" "$HOME"
check "and where the full log is" has "$data/todo-hobo-101" "\`~/ci/logs/$sha/test.log\`"
check "the VM tests still run" [ "$(status_of hobo/vm-tests)" = "success: passed" ]

merge
ci tick
check "the same test failing on a later commit adds to the open todo" has "$data/todo-hobo-101" "comment:"
check "naming that commit" has "$data/todo-hobo-101" "failed on \`main\` at ${sha:0:8}"
check "and files no second one" [ "$(grep -c . "$data/todos-open")" = 1 ]
check "that commit's status names it" [ "$(status_of hobo/test)" = "failure: failed: guestCopy() (hobo-101)" ]

reset
swift_failure 'guestCopy()' >"$data/make-test"
printf 'hobo-%s\tTest failure on main: %s\n' 90 'guestCopy()' 80 'guestCopy()' 95 'guestCopy() twice' >"$data/todos-closed"
ci tick
check "a test whose todo was closed gets a new one" [ "$(cat "$data/todos-open")" = "hobo-101	Test failure on main: guestCopy()" ]
check "that names the newest closed one with its title" has "$data/todo-hobo-101" "It failed before: hobo-90."

reset
swift_failure 'guestCopy()' >"$data/make-test"
printf 'hobo-90\tTest failure on main: guestCopy()\n' >"$data/todos-open"
echo '[ ! -e todos-open ] || [ -e todos-closed ] || mv todos-open todos-closed' >"$data/on-pull"
ci tick
check "also when it was closed elsewhere since the runner's last sync" [ "$(status_of hobo/test)" = "failure: failed: guestCopy() (hobo-101)" ]
check "and the closed one gets no comment" [ ! -e "$data/todo-hobo-90" ]

reset
printf 'echo "--- FAIL: TestProtocol (0.01s)"\necho "    protocol_test.go:9: got 2"\nexit 1\n' >"$data/make-test"
printf 'echo "FAIL  a step that fails ends the release"\nexit 1\n' >"$data/make-integration-test"
ci tick
check "a failed go test is named" [ "$(status_of hobo/test)" = "failure: failed: TestProtocol (hobo-101)" ]
check "and a failed check of a script's test" [ "$(status_of hobo/vm-tests)" = "failure: failed: a step that fails ends the release (hobo-102)" ]

reset
long="a test whose name says all that it checks, $(printf 'and more, %.0s' 1 2 3 4 5 6 7 8 9 10)to the end"
printf 'echo "FAIL  %s"\nexit 1\n' "$long" >"$data/make-test"
ci tick
check "a long name is cut in the status, which still names the todo" [ "$(status_of hobo/test)" = "failure: failed: ${long:0:89}… (hobo-101)" ]
check "and whole in the todo's title" [ "$(cat "$data/todos-open")" = "hobo-101	Test failure on main: $long" ]

reset
cat >"$data/make-test" <<'EOF'
echo '✘ Test case passing 1 argument path → ["dev:"] to refuses(path:) failed after 0.1 seconds with 1 issue.'
echo '✘ Test refuses(path:) with 6 test cases failed after 0.5 seconds with 1 issue.'
exit 1
EOF
ci tick
check "a failed test with arguments is named once, without its cases" [ "$(cat "$data/todos-open")" = "hobo-101	Test failure on main: refuses(path:)" ]

reset
printf 'echo "README.md is out of date"\necho "make: *** [readme-check] Error 1"\nexit 2\n' >"$data/make-test"
ci tick
check "a step that fails with no test named is filed as the step, with the target that stopped it" \
    [ "$(cat "$data/todos-open")" = "hobo-101	Test failure on main: make test (readme-check)" ]
check "with the end of its log" has "$data/todo-hobo-101" "README.md is out of date"

reset
printf 'echo "error: no such module"\necho "make: *** [Makefile:66: test] Error 1"\nexit 2\n' >"$data/make-test"
{ swift_failure 'first()'; } | sed '$d' >"$data/make-integration-test"
swift_failure 'second()' >>"$data/make-integration-test"
ci tick
check "a step stopped by its own target is filed as the step alone" [ "$(head -1 "$data/todos-open")" = "hobo-101	Test failure on main: make test" ]
check "two failed tests get a todo each" [ "$(grep -c . "$data/todos-open")" = 3 ]
check "and the status counts them" [ "$(status_of hobo/vm-tests)" = "failure: failed: 2 tests, first() first (hobo-102)" ]

# --- giving way ---

reset
echo hobo-7 >"$data/slot-holder"
ci tick
check "while a todo holds the macOS VM slot, the VM tests wait" [ "$(status_of hobo/vm-tests)" = "pending: waiting for hobo-7, which holds the macOS VM slot" ]
check "and only make test runs" [ "$(made)" = "make test" ]
posts=$(grep -c . "$data/posts.log")
ci tick
check "the next tick says so no second time" [ "$(grep -c . "$data/posts.log")" = "$posts" ]
rm "$data/slot-holder"
ci tick
check "once the slot is free, the VM tests run" [ "$(status_of hobo/vm-tests)" = "success: passed" ]
check "and make test doesn't again" [ "$(made)" = "$(printf 'make test\nmake integration-test')" ]

reset
lockf -k "$data/integration.lock" sleep 30 &
holder=$!
sleep 0.3
ci tick
check "while another run holds the integration tests' lock, the VM tests wait" [ "$(status_of hobo/vm-tests)" = "pending: waiting for the integration tests' lock" ]
check "and the tick ends without them" [ "$(made)" = "make test" ]
pkill -P "$holder" sleep
wait "$holder" 2>/dev/null
ci tick
check "once the lock is free, they run" [ "$(status_of hobo/vm-tests)" = "success: passed" ]

reset
lockf -k "$ci_home/run.lock" sleep 30 &
holder=$!
sleep 0.3
ci tick
check "a tick while a run is going succeeds" [ $? = 0 ]
check "and does nothing" [ ! -e "$data/make.log" ]
pkill -P "$holder" sleep
wait "$holder" 2>/dev/null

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
ci tick
check "VM tests that didn't run, the Mac not being ready, are waited for" \
    [ "$(status_of hobo/vm-tests)" = "pending: waiting for the Mac: the screen to be unlocked: a suspended VM can't be resumed while it is locked" ]
check "and no todo is filed" [ ! -e "$data/todos-open" ]
check "nor the time of a VM result kept" [ ! -e "$ci_home/last-vm-result" ]
rm "$data/make-integration-test"
ci tick
check "a later tick runs them" [ "$(status_of hobo/vm-tests)" = "success: passed" ]

reset
printf 'echo "integration-test: can%st run the tests:" >&2\necho "  there is no kept VM macos27: make test-vms builds it" >&2\nexit 2\n' "'" >"$data/make-integration-test"
ci tick
check "nor are VM tests that can't run on this Mac a failure of main" \
    [ "$(status_of hobo/vm-tests)" = "pending: waiting for the Mac: there is no kept VM macos27: make test-vms builds it" ]

reset
printf 'echo "integration-test: can%st run the tests:" >&2\necho "  %s/ci/checkout/.build/hobo/bin/hobo list failed" >&2\nexit 2\n' "'" "$HOME" >"$data/make-integration-test"
ci tick
check "what the Mac lacks goes in the status without the home folder" \
    [ "$(status_of hobo/vm-tests)" = "pending: waiting for the Mac: ~/ci/checkout/.build/hobo/bin/hobo list failed" ]

# --- the build tests ---

reset
ci tick
check "a commit that changes nothing the build tests cover gets their pass without a run" \
    [ "$(status_of hobo/build-tests)" = "success: not needed: nothing they cover changed since $(g rev-parse HEAD^ | cut -c 1-8), where they passed" ]
passed=$(cat "$ci_home/build-tests-passed")
merge_create
rm "$data/make.log"
ci tick
check "one that does runs them, last" [ "$(made)" = "$(printf 'make %s\n' test integration-test build-test)" ]
check "with the result on the commit" [ "$(status_of hobo/build-tests)" = "success: passed" ]
check "and told not to wait for the Mac inside the lock" has "$data/make-env.log" "build-test wait=0"
check "which is then the last they passed on" [ "$(cat "$ci_home/build-tests-passed")" = "$sha" ]
merge
rm "$data/make.log"
ci tick
check "the next merge needs none" [ "$(made)" = "$(printf 'make %s\n' test integration-test)" ]

reset
merge_create
merge
ci tick
check "a change is seen when a later merge is the one tested" has "$data/make.log" "make build-test"

reset
rm "$ci_home/build-tests-passed"
ci tick
check "with no pass on record, they run" [ "$(status_of hobo/build-tests)" = "success: passed" ]

reset
builds_passed 0123456789abcdef0123456789abcdef01234567
ci tick
check "and when the last pass was on a commit that isn't there" [ "$(status_of hobo/build-tests)" = "success: passed" ]

reset
merge_create
swift_failure 'linuxBuild()' >"$data/make-build-test"
ci tick
check "a failed build fails the commit, and is filed" [ "$(status_of hobo/build-tests)" = "failure: failed: linuxBuild() (hobo-101)" ]
check "the VM tests' own result stands" [ "$(status_of hobo/vm-tests)" = "success: passed" ]
(cd "$dev" && scripts/ci.sh status "$sha" >"$work/out.log" 2>&1)
check "and there is no release from it" [ $? = 1 ]
merge
rm "$data/make-build-test"
ci tick
check "after a failure they run on the next merge, whatever it changes" [ "$(status_of hobo/build-tests)" = "success: passed" ]

reset
merge_create
not_ready >"$data/make-build-test"
ci tick
check "builds the Mac isn't ready for are waited for" \
    [ "$(status_of hobo/build-tests)" = "pending: waiting for the Mac: the screen to be unlocked: a suspended VM can't be resumed while it is locked" ]
check "and keep a release waiting" eval '(cd "$dev" && scripts/ci.sh status "$sha" >/dev/null 2>&1); [ $? = 2 ]'
rm "$data/make-build-test" "$data/make.log"
ci tick
check "a later tick runs them alone" [ "$(made)" = "make build-test" ]

reset
merge_create
echo hobo-7 >"$data/slot-holder"
ci tick
check "they wait for the macOS VM slot too" [ "$(status_of hobo/build-tests)" = "pending: waiting for hobo-7, which holds the macOS VM slot" ]

reset
at 2
printf 'NIGHTLY_TEST_RUNS=1\nNIGHTLY_VM_RUNS=1\nNIGHTLY_PAUSE=0\n' >"$ci_home/config"
swift_failure 'linuxBuild()' >"$data/make-build-test"
ci tick
check "a nightly runs them though nothing they cover changed, and fails with them" \
    [ "$(status_of hobo/nightly)" = "failure: failed; passed make test 1/1, fresh builds 1/1, fresh VM tests 1/1, build tests 0/1, VM tests 1/1; no Windows ISO" ]
check "which it files" has "$data/todo-hobo-101" "in 1 of 1 passes of the build tests in the nightly run of"
at 12
merge
rm "$data/make-build-test" "$data/make.log"
ci tick
check "and the next merge isn't given a pass without a run" has "$data/make.log" "make build-test"

# --- GitHub out of reach ---

reset
touch "$data/gh-fails"
ci tick
check "a tick that can't read the commit's statuses fails" [ $? != 0 ]
check "and tests nothing" [ ! -e "$data/make.log" ]

reset
touch "$data/post-fails"
ci tick
check "results GitHub didn't take are not on the commit" [ -z "$(status_of hobo/test)" ]
check "and the build tests that aren't needed don't run for it" [ "$(made)" = "$(printf 'make %s\n' test integration-test)" ]
rm "$data/make.log"
ci tick
check "while GitHub still takes none, a tick runs no tests again" [ ! -e "$data/make.log" ]
rm "$data/post-fails"
ci tick
check "the next tick posts them" [ "$(status_of hobo/test)$(status_of hobo/vm-tests)" = "success: passedsuccess: passed" ]
check "without running the tests again" [ ! -e "$data/make.log" ]

reset
merge_create
for target in test integration-test build-test; do swift_failure 'guestCopy()' >"$data/make-$target"; done
touch "$data/post-fails"
ci tick
rm "$data"/make-test "$data"/make-integration-test "$data"/make-build-test
printf 'NIGHTLY_TEST_RUNS=1\nNIGHTLY_VM_RUNS=1\nNIGHTLY_PAUSE=0\n' >"$ci_home/config"
ci nightly
rm "$data/post-fails" "$ci_home/config"
ci after-merge
for context in hobo/test hobo/vm-tests hobo/build-tests; do
    check "a failure of $context GitHub didn't take isn't replaced by a nightly's pass" [ "$(status_of "$context")" = "failure: failed: guestCopy() (hobo-101)" ]
done

# --- the todos out of reach ---

reset
touch "$data/sync-fails"
ci tick
check "todos that can't be synced leave the VM tests for later, whoever has the slot" [ "$(made)" = "make test" ]
check "with no result" [ -z "$(status_of hobo/vm-tests)" ]
rm "$data/sync-fails"
ci tick
check "the next tick runs them" [ "$(status_of hobo/vm-tests)" = "success: passed" ]

reset
swift_failure 'guestCopy()' >"$data/make-test"
touch "$data/sync-fails"
ci tick
check "a failure is filed in the runner's copy when it can't be sent" [ "$(status_of hobo/test)" = "failure: failed: guestCopy() (hobo-101)" ]
rm "$data/sync-fails" "$data/bd.log"
ci tick
check "and the next run sends it" has "$data/bd.log" "dolt push"
rm "$data/bd.log"
ci tick
check "once" [ ! -e "$data/bd.log" ]

reset
swift_failure 'guestCopy()' >"$data/make-test"
touch "$data/bd-fails"
ci tick
check "a failure that can't be filed still fails the commit" [ "$(status_of hobo/test)" = "failure: failed: guestCopy()" ]
check "and the runner's log says so" said "couldn't file a todo for guestCopy()"

reset
mv "$ci_home/todos" "$ci_home/todos-away"
ci tick
check "a runner with no copy of the todos fails" [ $? != 0 ]
check "and says what makes one" said "run make ci-install"
check "and tests nothing" [ ! -e "$data/make.log" ]
mv "$ci_home/todos-away" "$ci_home/todos"

reset
at 2
printf 'NIGHTLY_TEST_RUNS=1\nNIGHTLY_VM_RUNS=1\nNIGHTLY_PAUSE=0\n' >"$ci_home/config"
touch "$data/sync-fails"
ci tick
check "a nightly that can't sync the todos runs no VM tests, and says why" \
    [ "$(status_of hobo/nightly)" = "success: passed make test 1/1; no VM tests (couldn't sync the todos for the macOS VM slot)" ]

# --- old logs ---

reset
ci tick
other="$ci_home/logs/0123456789abcdef0123456789abcdef01234567"
mkdir -p "$other"
touch -t 202001010000 "$other" "$ci_home/logs/$sha"
rm "$data/make.log"
ci tick
check "a commit's logs older than LOG_DAYS are deleted" [ ! -e "$other" ]
check "but not those of the commit under test, though as old, so a main unchanged that long isn't tested again" \
    [ ! -e "$data/make.log" ]

# --- the nightly ---

fresh="HOBO_MACOS_VM=nightly-macos HOBO_MACOS26_VM=nightly-macos26 HOBO_LINUX_VM=nightly-linux HOBO_WINDOWS_VM="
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
check "and the commit's own results, from the first passes" [ "$(status_of hobo/test)$(status_of hobo/vm-tests)$(status_of hobo/build-tests)" = "success: passedsuccess: passedsuccess: passed" ]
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
check "after the nightly's hours, a tick only tests the merge" [ "$(made)" = "$(printf 'make test\nmake integration-test')" ]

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
check "the commit's own VM result is the first pass's" [ "$(status_of hobo/vm-tests)" = "success: passed" ]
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
check "and the last pass of the build tests as it was" [ "$(cat "$ci_home/build-tests-passed")" = "$(g rev-parse HEAD^)" ]
check "the time of the VM result is kept" [ "$(cat "$ci_home/last-vm-result")" -gt "$day" ]

reset
at 2
printf 'NIGHTLY_TEST_RUNS=1\nNIGHTLY_VM_RUNS=1\nNIGHTLY_PAUSE=0\n' >"$ci_home/config"
echo hobo-7 >"$data/slot-holder"
echo $((day - 30 * 3600)) >"$ci_home/last-vm-result"
swift_failure 'linuxBuild()' >"$data/make-build-test"
ci tick
check "a build that fails without the macOS guest forgets the last pass all the same" [ ! -e "$ci_home/build-tests-passed" ]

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
ci tick
(cd "$dev" && scripts/ci.sh status "$sha" >"$work/out.log" 2>&1)
check "status of a commit whose tests passed succeeds" [ $? = 0 ]
check "and prints each result" said "  hobo/vm-tests: success, passed"
check "the build tests' too" said "  hobo/build-tests: success, not needed"
check "and that no nightly ran on it" said "  hobo/nightly: not run on this commit"
g fetch -q origin
(cd "$dev" && scripts/ci.sh status >"$work/out.log" 2>&1)
check "with no commit named, it is origin/main's" said "main's tests at ${sha:0:8}:"

reset
swift_failure 'guestCopy()' >"$data/make-integration-test"
ci tick
(cd "$dev" && scripts/ci.sh status "$sha" >"$work/out.log" 2>&1)
check "status of a commit with a failed test exits 1" [ $? = 1 ]
check "with the failure and its todo" said "  hobo/vm-tests: failure, failed: guestCopy() (hobo-101)"
check "and the open test failures" said "  hobo-101 Test failure on main: guestCopy()"

reset
(cd "$dev" && scripts/ci.sh status "$sha" >"$work/out.log" 2>&1)
check "status of a commit that isn't tested yet exits 2" [ $? = 2 ]
echo hobo-7 >"$data/slot-holder"
ci tick
(cd "$dev" && scripts/ci.sh status "$sha" >"$work/out.log" 2>&1)
check "and of one whose VM tests are waiting" [ $? = 2 ]
touch "$data/gh-fails"
(cd "$dev" && scripts/ci.sh status "$sha" >"$work/out.log" 2>&1)
check "status exits 3 when GitHub can't be asked" [ $? = 3 ]

# --- uninstall ---

(cd "$dev" && scripts/ci.sh uninstall >"$work/out.log" 2>&1)
check "uninstall unloads the LaunchAgent" has "$data/launchctl.log" "launchctl bootout gui/$(id -u)/com.hobo.ci"
check "and removes it" [ ! -e "$plist" ]
check "the checkout and the logs stay" [ -d "$checkout/.git" ]

echo
if [ "$failures" -gt 0 ]; then
    echo "$failures check(s) failed"
    exit 1
fi
echo "all checks passed"
