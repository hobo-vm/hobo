#!/bin/bash
# Tests `main` every night on the Mac that does hobo's testing. Each result is a commit status on the
# commit it ran on (hobo/test, hobo/vm-tests, hobo/build-tests, hobo/nightly), which `make release`
# compares a release with, and a failure files a todo, or adds to the open one for that test.
# Nothing runs because of a merge or a push. docs/design.md decision 30 says why it works this way.
#
#   ci.sh install        Clone the repo to ~/.hobo/ci/checkout and load a LaunchAgent that runs
#                        `tick` every five minutes (make ci-install)
#   ci.sh uninstall      Unload the LaunchAgent; the checkout, todos and logs stay (make ci-uninstall)
#   ci.sh tick           What the LaunchAgent runs: `nightly` once a night, between NIGHTLY_START
#                        and NIGHTLY_END. Otherwise it only sends what an earlier run couldn't
#   ci.sh nightly        `make test` several times, the kept VMs' recipes built from scratch and
#                        tested, `make build-test`, then `make integration-test` several times
#   ci.sh running        Say which commit a run on this Mac is testing; exits 1 when there is no run
#   ci.sh stop           Stop that run and delete its VMs. Tonight's nightly can then start again
#   ci.sh status [SHA]   Print the results of a commit (default: origin/main here), and the open
#                        test failures. Exits 3 when GitHub couldn't be asked
#   ci.sh last-pass CONTEXT [SHA]
#                        Print the newest commit in SHA's history that passed CONTEXT's tests, or
#                        "none", then a line for each commit after it that failed them. Exits 3
#                        when GitHub couldn't be asked
#
# Runs happen in a checkout of the runner's own, which each run moves to origin/main first, and
# the run then goes on in that commit's copy of this script. A second run while one is going does
# nothing.
#
# Giving way. No run starts while `make release` runs on this Mac, which offers to stop one that is
# going. A run never waits in line for the integration tests' lock: it asks again every
# NIGHTLY_PAUSE seconds until NIGHTLY_END, and takes the lock anew for each pass, so a worktree's own
# `make integration-test` waits for one pass at most. While a todo labelled slot:macos-vm is
# in progress, no VM test runs; a nightly that finds no VM result in the last
# SLOT_WAIT_HOURS then runs them without the macOS guests. And when make integration-test finds the
# Mac not ready for its tests (the screen locked, no macOS VM slot, a kept VM in use), the run
# doesn't wait inside the lock: it asks again later, as for a taken lock, and files nothing.
#
# Results. A commit passed a set of tests when one of the night's passes did: some VM tests fail now
# and then, and the status names those. The last night a commit was tested counts.
#
# Todos. Failures are filed in the project's Beads database, and the macOS VM slot is read there.
# The runner has a copy of its own in ~/.hobo/ci/todos, which install makes from the Beads remote
# of the checkout it is run from. It is synced before the slot is read and around each failure
# filed; one that couldn't be sent then goes with the next run.
#
# ~/.hobo/ci/config, a shell file, may set:
#   HOBO_WINDOWS_ISO    a Windows on Arm installer: without it no run builds a Windows VM
#   NIGHTLY_TEST_RUNS   passes of make test in a nightly (5)
#   NIGHTLY_VM_RUNS     passes of make integration-test in a nightly (3)
#   NIGHTLY_START, NIGHTLY_END   the hours a nightly may start in and must stop by (1, 7)
#   NIGHTLY_PAUSE       seconds between passes, and between looks at a taken lock (60)
#   SLOT_WAIT_HOURS     see above (20: the nightly before last night's had the last result)
#   LOG_DAYS            days a commit's logs are kept (30)
set -u

REPO="hobo-vm/hobo"
CI_HOME=${HOBO_CI_HOME:-${HOBO_HOME:-$HOME/.hobo}/ci}
CHECKOUT="$CI_HOME/checkout"
TODOS="$CI_HOME/todos"
# The run that is going: its process and the commit it tests. Only good while run.lock is held.
RUN_PID="$CI_HOME/run.pid"
# Results GitHub didn't take: commit, context, state and description, tab-separated.
UNSENT="$CI_HOME/results-unsent"
LABEL="com.hobo.ci"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
TODO_PREFIX="Test failure on main: "
# The VMs a nightly builds from the kept VMs' recipes and deletes again. delete_fresh deletes
# these names and no others.
FRESH_MACOS="nightly-macos"
FRESH_MACOS26="nightly-macos26"
FRESH_LINUX="nightly-linux"
FRESH_WINDOWS="nightly-windows"
# lockf's status when the lock is taken (EX_TEMPFAIL).
BUSY=75
# vm_pass's status when its make target ran no test, the Mac not being ready for them.
NOT_RUN=76
TAB=$'\t'

say() { echo "$(date '+%Y-%m-%d %H:%M:%S') ci: $*"; }
die() { echo "ci: $*" >&2; exit 1; }

load_config() {
    HOBO_WINDOWS_ISO=${HOBO_WINDOWS_ISO:-}
    NIGHTLY_TEST_RUNS=5
    NIGHTLY_VM_RUNS=3
    NIGHTLY_START=1
    NIGHTLY_END=7
    NIGHTLY_PAUSE=60
    SLOT_WAIT_HOURS=20
    LOG_DAYS=30
    # shellcheck disable=SC1091
    [ ! -f "$CI_HOME/config" ] || . "$CI_HOME/config"
}

# --- results: commit statuses -------------------------------------------------------------------

final() { case "$1" in success | failure | error) return 0 ;; *) return 1 ;; esac; }

# statuses SHA: a line per context with a status, newest of each: context, state and description,
# tab-separated. Fails when GitHub can't be asked.
statuses() {
    gh api "repos/${REPO}/commits/$1/status" \
        --jq '.statuses[] | [.context, .state, (.description // "")] | @tsv'
}

# field N: the Nth tab-separated field of standard input's first line. (`read` would drop an
# empty field between two tabs.)
field() { awk -F '\t' -v n="$1" 'NR == 1 { print $n }'; }

# post_status SHA CONTEXT STATE DESCRIPTION
post_status() {
    gh api -X POST "repos/${REPO}/statuses/$1" -f "state=$3" -f "context=$2" -f "description=$4" > /dev/null
}

# set_status CONTEXT STATE DESCRIPTION: posts it on $SHA. A final result that GitHub doesn't take is
# kept for a later tick.
set_status() {
    local context=$1 state=$2 description=${3:0:140}
    say "${context} on ${SHA:0:8}: ${state}, ${description}"
    post_status "$SHA" "$context" "$state" "$description" && return 0
    say "couldn't post ${context} on ${SHA:0:8}"
    ! final "$state" || printf '%s\t%s\t%s\t%s\n' "$SHA" "$context" "$state" "$description" >> "$UNSENT"
}

# Sends what an earlier run couldn't: results to GitHub, and todos.
send_unsent() {
    local sha context state description
    if [ -e "$UNSENT" ]; then
        mv "$UNSENT" "$UNSENT.now"
        while IFS="$TAB" read -r sha context state description; do
            post_status "$sha" "$context" "$state" "$description" ||
                printf '%s\t%s\t%s\t%s\n' "$sha" "$context" "$state" "$description" >> "$UNSENT"
        done < "$UNSENT.now"
        rm -f "$UNSENT.now"
    fi
    [ ! -e "$CI_HOME/todos-unsent" ] || send_todos
}

# --- giving way ---------------------------------------------------------------------------------

# Whether a run is going on this Mac.
is_running() { [ -d "$CI_HOME" ] && ! lockf -k -s -t 0 "$CI_HOME/run.lock" true; }

# Whether make release runs on this Mac: by its process's command too, as scripts/release.sh checks.
release_running() {
    local pid
    pid=$(cat "${HOBO_HOME:-$HOME/.hobo}/release/pid" 2> /dev/null) && [ -n "$pid" ] &&
        ps -o command= -p "$pid" 2> /dev/null | grep -F release.sh > /dev/null
}

# The ID of the todo that holds the macOS VM slot: one labelled slot:macos-vm that is in progress.
# Nothing when the slot is free; fails when the todos can't be synced or read, since an old copy
# may miss a todo that has the slot now.
slot_holder() {
    local held
    todos dolt pull > /dev/null || return 1
    held=$(todos list --label slot:macos-vm --status in_progress --limit 0 --json) || return 1
    jq -r '.[0].id // empty' <<< "$held"
}

# Whether no run of the integration tests holds their lock right now. make integration-test takes
# the lock itself, so this only looks: a worktree that takes it in the moment between this and
# the run puts the run behind that one worktree.
lock_free() { lockf -k -s -t 0 "$INTEGRATION_LOCK" true; }

past_cutoff() { [ -n "${CI_CUTOFF:-}" ] && [ "$(date +%s)" -ge "$CI_CUTOFF" ]; }

# Waits for the integration lock to be free, looking every NIGHTLY_PAUSE seconds. Fails at the
# nightly's cut-off.
wait_for_lock() {
    until lock_free; do
        ! past_cutoff || return 1
        sleep "$NIGHTLY_PAUSE"
    done
}

# --- running a step -----------------------------------------------------------------------------

# step LOG COMMAND...: runs it in the checkout with its output in $LOGS/LOG.
step() {
    local log="$LOGS/$1"
    shift
    mkdir -p "$LOGS"
    say "running: $* (${log})"
    (cd "$CHECKOUT" && "$@") > "$log" 2>&1
}

# One pass of the VM tests: TARGET is integration-test, on the kept VMs unless the arguments name
# others, or build-test, which builds Windows when there is an ISO. Without the macOS guests
# ($MACOS empty) both kept macOS VMs or the macOS build are left out. Its status is the tests', or
# $NOT_RUN when the Mac wasn't ready for them (scripts/integration-test.sh's check, which is told
# not to wait: it would wait inside the lock); $NOT_READY then says what for.
vm_pass() { # vm_pass LOG TARGET [MAKE ARGUMENT...]
    local log=$1 target=$2 command=(env HOBO_INTEGRATION_WAIT=0) status=0
    shift 2
    if [ "$target" = build-test ]; then
        [ -z "$HOBO_WINDOWS_ISO" ] || command+=(HOBO_WINDOWS_ISO="$HOBO_WINDOWS_ISO")
        command+=(make build-test)
        [ -n "$MACOS" ] || command+=("HOBO_OS_BUILDS=linux windows")
    else
        [ -n "$MACOS" ] || command+=("HOBO_TEST_GUESTS=linux windows ios android")
        command+=(make "$target")
        [ -n "$MACOS" ] || command+=(HOBO_MACOS_VM= HOBO_MACOS26_VM=)
    fi
    step "$log" "${command[@]}" "$@" || status=$?
    # The two ways integration-test.sh says it ran no test, each followed by what it lacked.
    NOT_READY=$(grep -A 1 -E "^integration-test: (no tests were run|can't run the tests)" "$LOGS/$log" |
        sed -n -E '2s/^ +//p')
    # It goes in a public status, and can name a path (`<hobo> list failed`).
    NOT_READY=${NOT_READY//"$HOME"/\~}
    if [ "$status" -ne 0 ] && [ -n "$NOT_READY" ]; then
        say "the Mac isn't ready for the VM tests: ${NOT_READY}"
        return "$NOT_RUN"
    fi
    [ "$target" = build-test ] || date +%s > "$CI_HOME/last-vm-result"
    return "$status"
}

# vm_pass for the nightly: when the Mac isn't ready, asks again every NIGHTLY_PAUSE seconds until
# the cut-off, as for a taken lock. A nightly started by hand has no cut-off, and doesn't wait.
# Giving up sets $GAVE_UP, for the nightly's result to say.
vm_pass_at_night() {
    local status
    while :; do
        status=0
        vm_pass "$@" || status=$?
        [ "$status" -eq "$NOT_RUN" ] || return "$status"
        if [ -z "${CI_CUTOFF:-}" ] || past_cutoff || ! { sleep "$NIGHTLY_PAUSE"; wait_for_lock; }; then
            GAVE_UP=1
            return "$NOT_RUN"
        fi
    done
}

# --- failures: todos ----------------------------------------------------------------------------

# todos ARGUMENT...: bd on the runner's own copy of the project's todos.
todos() { (cd "$TODOS" && BEADS_DIR="$TODOS/.beads" bd --actor ci "$@"); }

# Takes in what others changed in the todos, before a failure is filed: in an old copy, a todo that
# was closed since looks unfinished, and the failure would only add a comment to it. When it can't,
# the failure is filed by the copy as it is.
refresh_todos() {
    todos dolt pull > /dev/null 2>&1 || say "couldn't sync the todos; filing by the copy here"
}

# Sends the runner's todos, with what others changed taken in first. Says so when it can't: they
# stay in its copy, and the next run sends them.
send_todos() {
    if todos dolt pull > /dev/null 2>&1 && todos dolt push > /dev/null 2>&1; then
        rm -f "$CI_HOME/todos-unsent"
    else
        touch "$CI_HOME/todos-unsent"
        say "couldn't sync the todos; the next run does"
    fi
}

# failed_in LOG STEP: what failed in a step's log, a name per line: each failed test (Swift
# Testing's, go test's, and the checks of the scripts' own tests), or, when the log names none,
# the step itself with the make target that stopped it.
failed_in() {
    local log=$1 name=$2 found target
    found=$(
        {
            # A test with arguments fails as `Test name(x:) with 6 test cases failed after`.
            sed -n -E 's/^.*Test (.+) failed after .*$/\1/p' "$log" | grep -v -E '^(run with|case passing) ' |
                sed -E 's/ with [0-9]+ test cases?$//'
            sed -n -E 's/^[[:space:]]*--- FAIL: ([^ /]+).*$/\1/p' "$log"
            sed -n -E 's/^FAIL  (.+)$/\1/p' "$log"
        } | sort -u
    )
    if [ -n "$found" ]; then
        echo "$found"
        return
    fi
    # GNU make 3.81 says `[target]`, later ones `[Makefile:12: target]`.
    target=$(sed -n -E 's/^make(\[[0-9]+\])?: \*\*\* \[(.*: )?([^]:]+)\] Error.*$/\3/p' "$log" | head -1)
    if [ -n "$target" ] && [ "make $target" != "$name" ]; then
        echo "$name ($target)"
    else
        echo "$name"
    fi
}

# excerpt LOG NAME: the lines of a log about a failure, 200 at most: those that name the test and
# what follows each, or the log's end for a step.
excerpt() {
    local lines
    lines=$(grep -F -A 5 -- "$2" "$1" | head -200)
    [ -n "$lines" ] || lines=$(tail -60 "$1")
    echo "$lines"
}

# Standard input without what must not go on a public page, for a todo's text, which may be quoted
# in public: scripts/ci-scrub.mjs, which shares the docs site's list. Nothing comes out when it
# can't run.
scrub() { node "$CHECKOUT/scripts/ci-scrub.mjs" "$HOME" "$(hostname -s)"; }

# todo_titled STATUSES TITLE: the newest todo in one of those statuses with exactly that title, if
# any. Fails when the todos can't be read.
todo_titled() {
    local found
    found=$(todos list --label test-failure --status "$1" --limit 0 --json) || return 1
    jq -r --arg title "$2" \
        '[.[] | select(.title == $title)] | sort_by(.created_at) | last | .id // empty' <<< "$found"
}

# report_failure NAME LOG WHAT: files a todo for a failed test or step, or comments on the
# unfinished one with that title, and prints the todo's ID. WHAT says which run and how often it
# failed. Prints nothing when it couldn't be filed.
report_failure() {
    local name=$1 log=$2 what=$3 title="${TODO_PREFIX}$1" body id earlier text
    body=$(mktemp)
    text=$(excerpt "$log" "$name" | scrub)
    {
        echo "\`${name}\` failed on \`main\` at ${SHA:0:8}, ${what}."
        echo
        if [ -n "$text" ]; then
            printf '```\n%s\n```\n\n' "$text"
        fi
        echo "The full log is on the Mac that ran it: \`${log/#$HOME/~}\`."
    } > "$body"
    if id=$(todo_titled open,in_progress,blocked,deferred "$title"); then
        if [ -n "$id" ]; then
            todos comment "$id" --file "$body" > /dev/null || id=""
        else
            earlier=$(todo_titled closed "$title")
            [ -z "$earlier" ] || printf '\nIt failed before: %s.\n' "$earlier" >> "$body"
            id=$(todos create "$title" --body-file "$body" -l test-failure -p 1 -t bug --silent) || id=""
        fi
    fi
    rm -f "$body"
    if [ -n "$id" ]; then echo "$id"; else say "couldn't file a todo for ${name}" >&2; fi
}

# --- the nightly --------------------------------------------------------------------------------

# Deletes the VMs a nightly builds, whether this one built them or a killed one left them.
delete_fresh() {
    local hobo="$CHECKOUT/.build/hobo/bin/hobo" name
    [ -x "$hobo" ] || return 0
    for name in "$FRESH_MACOS" "$FRESH_MACOS26" "$FRESH_LINUX" "$FRESH_WINDOWS"; do
        "$hobo" delete "$name" --force > /dev/null 2>&1 && say "deleted ${name}"
    done
    return 0
}

# pass KIND LOG NAME STATUS: notes a pass of the nightly in $PASSES, and each thing that failed in
# it in $FAILURES.
pass() {
    local kind=$1 log=$2 name=$3 status=$4
    echo "${kind}${TAB}${status}" >> "$PASSES"
    [ "$status" -eq 0 ] && return 0
    failed_in "$LOGS/$log" "$name" | while IFS= read -r test; do
        echo "${kind}${TAB}${test}${TAB}${LOGS}/${log}" >> "$FAILURES"
    done
}

# counts KIND: how many passes of a kind ran, and how many passed, as "3 2".
counts() { awk -F '\t' -v k="$1" '$1 == k { ran++; if ($2 == 0) passed++ } END { print ran + 0, passed + 0 }' "$PASSES"; }

# record CONTEXT KIND: the commit's result for a set of tests, from the nightly's passes of KIND.
record() {
    local context=$1 kind=$2 ran passed names
    read -r ran passed <<< "$(counts "$kind")"
    [ "$ran" -gt 0 ] || return 0
    names=$(awk -F '\t' -v k="$kind" '$1 == k { print $2 }' "$FAILURES" | sort -u | awk '{ printf "%s%s", sep, $0; sep = ", " }')
    if [ "$passed" -eq "$ran" ]; then
        set_status "$context" success "passed"
    elif [ "$passed" -gt 0 ]; then
        set_status "$context" success "passed ${passed} of ${ran} times; failed now and then: ${names}"
    else
        set_status "$context" failure "failed: ${names}"
    fi
}

# The kept VMs' recipes built from scratch under the nightly's own names, inside the integration
# lock, and one pass of the tests on them. The VMs are deleted whatever happens. Fails when the lock
# stayed taken until the cut-off.
fresh_vms() {
    local windows="" status names build=(env)
    if [ -n "$HOBO_WINDOWS_ISO" ]; then
        windows=$FRESH_WINDOWS
        build+=(HOBO_WINDOWS_ISO="$HOBO_WINDOWS_ISO")
    fi
    names=(HOBO_MACOS_VM="${MACOS:+$FRESH_MACOS}" HOBO_MACOS26_VM="${MACOS:+$FRESH_MACOS26}"
        HOBO_LINUX_VM="$FRESH_LINUX" HOBO_WINDOWS_VM="$windows")
    delete_fresh
    while :; do
        status=0
        step nightly-build.log "${build[@]}" \
            lockf -k -s -t 0 "$INTEGRATION_LOCK" make test-vms "${names[@]}" || status=$?
        [ "$status" -eq "$BUSY" ] || break
        if past_cutoff; then return 1; fi
        sleep "$NIGHTLY_PAUSE"
    done
    pass build nightly-build.log "make test-vms" "$status"
    if [ "$status" -eq 0 ] && ! past_cutoff && wait_for_lock; then
        status=0
        vm_pass_at_night nightly-fresh.log integration-test "${names[@]}" || status=$?
        [ "$status" -eq "$NOT_RUN" ] || pass fresh nightly-fresh.log "make integration-test" "$status"
    fi
    delete_fresh
}

nightly() {
    local i status holder waiting="" notes="" ran passed
    date +%Y-%m-%d > "$CI_HOME/nightly-last"
    PASSES=$(mktemp)
    FAILURES=$(mktemp)
    set_status hobo/nightly pending "running"

    for ((i = 1; i <= NIGHTLY_TEST_RUNS; i++)); do
        if past_cutoff; then break; fi
        status=0
        step "nightly-test-$i.log" make test || status=$?
        pass test "nightly-test-$i.log" "make test" "$status"
    done
    record hobo/test test

    MACOS=1
    GAVE_UP=""
    if ! holder=$(slot_holder); then
        waiting="couldn't sync the todos for the macOS VM slot"
    elif [ -n "$holder" ]; then
        if [ "$(($(date +%s) - $(cat "$CI_HOME/last-vm-result" 2> /dev/null || echo 0)))" -gt "$((SLOT_WAIT_HOURS * 3600))" ]; then
            MACOS=""
            notes="; no macOS (${holder} has its slot)"
        else
            waiting="${holder} has the macOS VM slot"
        fi
    fi
    if [ -z "$waiting" ]; then
        [ -n "$HOBO_WINDOWS_ISO" ] || notes+="; no Windows ISO"
        past_cutoff || fresh_vms || true
        if ! past_cutoff && wait_for_lock; then
            status=0
            vm_pass_at_night nightly-builds.log build-test || status=$?
            if [ "$status" -ne "$NOT_RUN" ]; then
                pass builds nightly-builds.log "make build-test" "$status"
                # Without macOS a result would say too little.
                [ -z "$MACOS" ] || record hobo/build-tests builds
            fi
        fi
        for ((i = 1; i <= NIGHTLY_VM_RUNS; i++)); do
            if past_cutoff || ! wait_for_lock; then break; fi
            status=0
            vm_pass_at_night "nightly-vm-$i.log" integration-test || status=$?
            [ "$status" -ne "$NOT_RUN" ] || break
            pass vm "nightly-vm-$i.log" "make integration-test" "$status"
            [ "$i" -eq "$NIGHTLY_VM_RUNS" ] || sleep "$NIGHTLY_PAUSE"
        done
        [ -z "$MACOS" ] || record hobo/vm-tests vm
    else
        notes+="; no VM tests (${waiting})"
    fi
    [ -z "$GAVE_UP" ] || notes+="; Mac not ready for VM tests"
    ! past_cutoff || notes+="; stopped at ${NIGHTLY_END}:00"

    # A todo per test that failed, saying in how many of its kind's passes.
    local kind test log times failures=0 summary
    [ ! -s "$FAILURES" ] || refresh_todos
    while IFS="$TAB" read -r kind test; do
        [ -n "$test" ] || continue
        failures=$((failures + 1))
        log=$(awk -F '\t' -v k="$kind" -v t="$test" '$1 == k && $2 == t { print $3; exit }' "$FAILURES")
        times=$(awk -F '\t' -v k="$kind" -v t="$test" '$1 == k && $2 == t' "$FAILURES" | grep -c .)
        read -r ran passed <<< "$(counts "$kind")"
        report_failure "$test" "$log" "in ${times} of ${ran} $(kind_name "$kind") in the nightly run of $(cat "$CI_HOME/nightly-last")" > /dev/null
    done <<< "$(cut -f 1,2 "$FAILURES" | sort -u)"

    [ "$failures" -eq 0 ] || send_todos

    summary=""
    for kind in test build fresh builds vm; do
        read -r ran passed <<< "$(counts "$kind")"
        [ "$ran" -gt 0 ] || continue
        summary+="${summary:+, }$(kind_name "$kind" short) ${passed}/${ran}"
    done
    # Short, to fit a status's 140 characters with every note: passed of run, for each kind.
    if [ "$failures" -gt 0 ]; then
        set_status hobo/nightly failure "failed; passed ${summary:-nothing}${notes}"
    else
        set_status hobo/nightly success "passed ${summary:-nothing}${notes}"
    fi
    rm -f "$PASSES" "$FAILURES"
}

# kind_name KIND [short]: what a kind of pass is called in a todo, or in a status.
kind_name() {
    case "$1${2:+ short}" in
        test) echo "passes of make test" ;;
        build) echo "builds of the kept VMs from scratch" ;;
        fresh) echo "passes of the VM tests on fresh VMs" ;;
        builds) echo "passes of the build tests" ;;
        vm) echo "passes of the VM tests" ;;
        "test short") echo "make test" ;;
        "build short") echo "fresh builds" ;;
        "fresh short") echo "fresh VM tests" ;;
        "builds short") echo "build tests" ;;
        "vm short") echo "VM tests" ;;
    esac
}

# --- a run --------------------------------------------------------------------------------------

# run tick|nightly: everything a run needs before it tests (one run at a time and none beside a
# release, the checkout at origin/main, that commit's copy of this script), then the nightly.
run() {
    mkdir -p "$CI_HOME"
    [ -d "$CHECKOUT/.git" ] || die "no checkout in ${CHECKOUT}: run make ci-install"
    # Before anything is tested: a failure is reported once, and would have nowhere to go.
    [ -d "$TODOS/.beads" ] || die "no todos in ${TODOS}: run make ci-install"
    if [ -z "${CI_RUNNING:-}" ]; then
        local status=0
        CI_RUNNING=1 lockf -s -t 0 "$CI_HOME/run.lock" "$0" "$@" || status=$?
        # Another run has the lock: nothing to do, and nothing wrong.
        [ "$status" -ne "$BUSY" ] || status=0
        exit "$status"
    fi
    # With the lock held, and a release looks for a run only once its own process is on record: of
    # two that start together, one sees the other.
    if release_running; then
        say "make release is running on this Mac; no tests meanwhile"
        exit 0
    fi
    if [ -z "${CI_UPDATED:-}" ]; then
        git -C "$CHECKOUT" fetch -q --tags origin main || die "couldn't fetch origin"
        git -C "$CHECKOUT" checkout -q -f --detach origin/main || die "couldn't check out origin/main"
        export CI_UPDATED=1
        # A main from before this script goes on with the copy that was started.
        [ ! -x "$CHECKOUT/scripts/ci.sh" ] || exec "$CHECKOUT/scripts/ci.sh" "$@"
    fi
    # They are for the two starts above alone. Left set, they would reach every step this run starts,
    # and the runs of this script that make test makes would skip their own lock and update.
    unset CI_RUNNING CI_UPDATED
    SHA=$(git -C "$CHECKOUT" rev-parse HEAD)
    LOGS="$CI_HOME/logs/$SHA"
    mkdir -p "$LOGS"
    echo "$$ $SHA" > "$RUN_PID"
    INTEGRATION_LOCK=$(cd "$CHECKOUT" && make -s integration-lock) && [ -n "$INTEGRATION_LOCK" ] ||
        die "make integration-lock didn't name the integration tests' lock"
    mkdir -p "$(dirname "$INTEGRATION_LOCK")"
    # Awake until the run ends, as far as a Mac on battery allows, and the display too: the VM
    # tests need the screen unlocked, and it locks for want of use.
    caffeinate -d -i -s -w $$ &
    send_unsent
    # Not this commit's: a run writes over its logs, which leaves the folder's date as it was.
    find "$CI_HOME/logs" -mindepth 1 -maxdepth 1 -type d -mtime "+$LOG_DAYS" ! -name "$SHA" -exec rm -rf {} +
    nightly
}

# Whether tonight's nightly is due, and then when it must stop ($CI_CUTOFF).
nightly_due() {
    local hour minute second now
    read -r hour minute second now <<< "$(date '+%H %M %S %s')"
    hour=$((10#$hour))
    [ "$hour" -ge "$NIGHTLY_START" ] && [ "$hour" -lt "$NIGHTLY_END" ] &&
        [ "$(cat "$CI_HOME/nightly-last" 2> /dev/null)" != "$(date +%Y-%m-%d)" ] || return 1
    CI_CUTOFF=$((now + (NIGHTLY_END - hour) * 3600 - 10#$minute * 60 - 10#$second))
}

tick() {
    if nightly_due; then
        run tick
    elif ! is_running; then
        send_unsent
    fi
}

# --- a run that is going ------------------------------------------------------------------------

running() {
    local pid sha
    is_running || return 1
    read -r pid sha 2> /dev/null < "$RUN_PID"
    echo "the nightly tests of ${sha:0:8}, since $(stat -f %Sm -t %H:%M "$RUN_PID" 2> /dev/null)"
}

# Ends the run with everything it started, and deletes the VMs it left. launchd gives a run a
# process group of its own, as a terminal does.
stop() {
    local pid group tries=0
    is_running || { echo "ci: no run is going"; return 0; }
    read -r pid SHA 2> /dev/null < "$RUN_PID"
    ps -o command= -p "${pid:-0}" 2> /dev/null | grep -F ci.sh > /dev/null || die "couldn't tell which process the run is"
    group=$(ps -o pgid= -p "$pid" | tr -d ' ')
    [ "$group" != "$(ps -o pgid= -p $$ | tr -d ' ')" ] || die "the run is in this command's own process group"
    echo "ci: stopping the tests of ${SHA:0:8}…"
    kill -TERM -- "-$group"
    while kill -0 -- "-$group" 2> /dev/null; do
        tries=$((tries + 1))
        [ "$tries" -ne 60 ] || kill -KILL -- "-$group" 2> /dev/null
        [ "$tries" -lt 70 ] || die "the run didn't stop"
        sleep 1
    done
    "$CHECKOUT/scripts/stop-test-vms.sh" "$CHECKOUT/.build/hobo/bin/hobo"
    delete_fresh
    rm -f "$CI_HOME/nightly-last"
    set_status hobo/nightly error "stopped before it finished"
}

# --- status -------------------------------------------------------------------------------------

status() {
    local sha=${1:-} lines context line state open
    [ -n "$sha" ] || sha=$(git rev-parse origin/main) || die "no origin/main here: name a commit"
    lines=$(statuses "$sha") || { echo "ci: couldn't read ${sha:0:8}'s test results from GitHub" >&2; exit 3; }
    echo "main's tests at ${sha:0:8}:"
    for context in hobo/test hobo/vm-tests hobo/build-tests hobo/nightly; do
        line=$(awk -F '\t' -v c="$context" '$1 == c' <<< "$lines")
        state=$(field 2 <<< "$line")
        case "$state" in
            "") echo "  ${context}: not run on this commit" ;;
            # A run that was killed leaves its "running" behind.
            pending)
                if is_running && [ "$(cut -d ' ' -f 2 "$RUN_PID" 2> /dev/null)" = "$sha" ]; then
                    echo "  ${context}: running on this Mac"
                else
                    echo "  ${context}: started and never finished, unless it is running on another Mac"
                fi
                ;;
            *) echo "  ${context}: ${state}, $(field 3 <<< "$line")" ;;
        esac
    done
    # From this checkout's own todos, when it has any.
    open=$(bd list --label test-failure --status open,in_progress,blocked,deferred --limit 0 --json 2> /dev/null |
        jq -r '.[] | "  \(.id) \(.title)"' 2> /dev/null)
    [ -z "$open" ] || printf 'Open test failures:\n%s\n' "$open"
}

# One question to GitHub per 100 commits, and 500 commits at most.
last_pass() {
    local context=${1:?usage: ci.sh last-pass CONTEXT [SHA]} sha=${2:-} page lines cursor="" failed="" commit state description
    [ -n "$sha" ] || sha=$(git rev-parse origin/main) || die "no origin/main here: name a commit"
    local query='query($oid: GitObjectID!, $after: String) { repository(owner: "hobo-vm", name: "hobo") {
        object(oid: $oid) { ... on Commit { history(first: 100, after: $after) {
            pageInfo { endCursor hasNextPage }
            nodes { oid status { contexts { context state description } } } } } } } }'
    for page in 1 2 3 4 5; do
        page=$(gh api graphql -f query="$query" -f oid="$sha" ${cursor:+-f after="$cursor"}) &&
            lines=$(jq -er --arg c "$context" '.data.repository.object.history.nodes | map(.oid as $oid |
                .status.contexts[]? | select(.context == $c) | [$oid, .state, .description // ""] | @tsv) | join("\n")' <<< "$page") ||
            { echo "ci: couldn't read main's test results from GitHub" >&2; exit 3; }
        while IFS="$TAB" read -r commit state description; do
            case "$state" in
                SUCCESS)
                    printf '%s\n%s' "$commit" "$failed"
                    return
                    ;;
                FAILURE | ERROR) failed+="${commit:0:8}: ${description}"$'\n' ;;
            esac
        done <<< "$lines"
        cursor=$(jq -r '.data.repository.object.history.pageInfo | select(.hasNextPage) | .endCursor' <<< "$page")
        [ -n "$cursor" ] || break
    done
    printf 'none\n%s' "$failed"
}

# --- the LaunchAgent ----------------------------------------------------------------------------

install() {
    local origin uid remote tool
    for tool in gh bd jq; do command -v "$tool" > /dev/null || die "$tool not found"; done
    origin=$(git remote get-url origin) || die "no origin here to clone"
    mkdir -p "$CI_HOME" "$(dirname "$PLIST")"
    [ -d "$CHECKOUT/.git" ] || git clone -q "$origin" "$CHECKOUT" || die "couldn't clone ${origin}"
    if [ ! -d "$TODOS/.beads" ]; then
        remote=$(bd dolt remote list 2> /dev/null | awk '$1 == "origin" { print $2 }')
        [ -n "$remote" ] || die "no Beads remote here to copy the todos from: set up Beads in this checkout first"
        # Made beside its place and moved there whole: bd makes .beads before it has the todos, so an
        # install stopped meanwhile would leave a copy that looks complete.
        rm -rf "$TODOS.new"
        mkdir -p "$TODOS.new"
        git -C "$TODOS.new" init -q
        (cd "$TODOS.new" && bd init --remote "$remote" --setup-exclude --skip-agents --skip-hooks --non-interactive) \
            > /dev/null || { rm -rf "$TODOS.new"; die "couldn't copy the todos from ${remote}"; }
        rm -rf "$TODOS"
        mv "$TODOS.new" "$TODOS" || die "couldn't move the todos to ${TODOS}"
    fi
    # The PATH of the shell that installs it: launchd's own has no Homebrew, so no gh, bd, go or node.
    # Standard, not Background, whose limits on CPU and disk everything the runner starts inherits:
    # the unit tests took three times as long under it, and those with time limits failed (hobo-yy7).
    cat > "$PLIST" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${CHECKOUT}/scripts/ci.sh</string>
        <string>tick</string>
    </array>
    <key>StartInterval</key>
    <integer>300</integer>
    <key>ProcessType</key>
    <string>Standard</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>${PATH}</string>
        <key>HOBO_CI_HOME</key>
        <string>${CI_HOME}</string>
    </dict>
    <key>StandardOutPath</key>
    <string>${CI_HOME}/ci.log</string>
    <key>StandardErrorPath</key>
    <string>${CI_HOME}/ci.log</string>
</dict>
</plist>
EOF
    uid=$(id -u)
    launchctl bootout "gui/${uid}/${LABEL}" 2> /dev/null
    launchctl bootstrap "gui/${uid}" "$PLIST" || die "launchctl couldn't load ${PLIST}"
    echo "ci: installed. It tests main every night, from ${NIGHTLY_START}:00, and never because of a merge."
    echo "ci: its log is ${CI_HOME}/ci.log, and its settings go in ${CI_HOME}/config (scripts/ci.sh says which)."
    [ -x "$CHECKOUT/scripts/ci.sh" ] || echo "ci: origin's main has no scripts/ci.sh yet: it starts once that is merged."
}

uninstall() {
    # In a subshell, whose failure doesn't end this one: launchd ends the run it can't stop.
    ! is_running || (stop)
    launchctl bootout "gui/$(id -u)/${LABEL}" 2> /dev/null
    rm -f "$PLIST"
    echo "ci: uninstalled. ${CI_HOME} stays, with its checkout, todos and logs."
}

load_config
case "${1:-}" in
    install) install ;;
    uninstall) uninstall ;;
    status) status "${2:-}" ;;
    last-pass) last_pass "${2:-}" "${3:-}" ;;
    running) running ;;
    stop) stop ;;
    tick) tick ;;
    nightly) run nightly ;;
    *) die "usage: ci.sh install | uninstall | tick | nightly | running | stop | status [SHA] | last-pass CONTEXT [SHA]" ;;
esac
