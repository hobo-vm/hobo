#!/bin/bash
# Tests `main` on the Mac that does hobo's testing, with nobody asking: after merges and every
# night. Each result is a commit status on the commit it ran on (hobo/test, hobo/vm-tests,
# hobo/build-tests, hobo/nightly), which `make release` goes by instead of testing, and a failure
# files a todo, or adds to the open one for that test. docs/design.md decision 30 says why it works this way.
#
#   ci.sh install        Clone the repo to ~/.hobo/ci/checkout and load a LaunchAgent that runs
#                        `tick` every five minutes (make ci-install)
#   ci.sh uninstall      Unload the LaunchAgent; the checkout, todos and logs stay (make ci-uninstall)
#   ci.sh tick           What the LaunchAgent runs: `nightly` once a night, between NIGHTLY_START
#                        and NIGHTLY_END, and `after-merge` otherwise
#   ci.sh after-merge    `make test` and `make integration-test` on the newest main, each unless
#                        that commit already has its result, and `make build-test` when it needs it
#   ci.sh nightly        `make test` several times, the kept VMs' recipes built from scratch and
#                        tested, `make build-test`, then `make integration-test` several times
#   ci.sh status [SHA]   Print the results of a commit (default: origin/main here), and the open
#                        test failures. Exits 0 when its tests passed, 1 when one failed, 2 when
#                        one hasn't run yet or is running, 3 when GitHub couldn't be asked
#
# Runs happen in a checkout of the runner's own, which each run moves to origin/main first, and
# the run then goes on in that commit's copy of this script. A second run while one is going does
# nothing.
#
# Giving way. A run never waits in line for the integration tests' lock: when the lock is taken it
# leaves the VM tests for a later tick, and the nightly asks again every NIGHTLY_PAUSE seconds
# until NIGHTLY_END. The nightly takes the lock anew for each pass, so a worktree's own
# `make integration-test` waits for one pass at most. While a todo labelled slot:macos-vm is
# in progress, no VM test runs; a nightly that finds no VM result in the last
# SLOT_WAIT_HOURS then runs them without the macOS guests. And when make integration-test finds the
# Mac not ready for its tests (the screen locked, no macOS VM slot, a kept VM in use), the run
# doesn't wait inside the lock: it asks again later, as for a taken lock, and files nothing.
#
# The build tests. `make build-test` builds each guest OS from scratch, which takes long and tests
# only what few changes touch. So a commit is given a pass without a run when nothing they cover
# (scripts/build-test-needed.sh) changed since the last commit they passed on, which
# ~/.hobo/ci/build-tests-passed names. A failure, a nightly's too, deletes that file, so they
# then run on each new main until they pass. The nightly always runs them, for what breaks from
# outside.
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
LABEL="com.hobo.ci"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
# The last commit the build tests passed on, while they haven't failed since.
BUILDS_PASSED="$CI_HOME/build-tests-passed"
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

# status_line CONTEXT: its line of $SHA's statuses, as read at the start of the run and kept up
# by set_status; nothing when it has none.
status_line() { awk -F '\t' -v c="$1" '$1 == c' "$STATUSES"; }
state_of() { status_line "$1" | field 2; }

# set_status CONTEXT STATE DESCRIPTION: posts it on $SHA, unless that is what the context
# says already (a tick that is still waiting says so once). A final result is also kept in the
# commit's log folder, so that one GitHub didn't take is posted by the next run, not run again.
set_status() {
    local context=$1 state=$2 description=${3:0:140}
    local line="${context}${TAB}${state}${TAB}${description}"
    if final "$state"; then
        mkdir -p "$LOGS"
        echo "$line" > "$LOGS/result-${context#hobo/}"
    fi
    [ "$(status_line "$context")" != "$line" ] || return 0
    say "${context} on ${SHA:0:8}: ${state}, ${description}"
    local arguments=(-f "state=$state" -f "context=$context" -f "description=$description")
    if gh api -X POST "repos/${REPO}/statuses/${SHA}" "${arguments[@]}" > /dev/null; then
        awk -F '\t' -v c="$context" '$1 != c' "$STATUSES" > "$STATUSES.new"
        echo "$line" >> "$STATUSES.new"
        mv "$STATUSES.new" "$STATUSES"
    else
        say "couldn't post ${context} on ${SHA:0:8}; the next run posts it"
    fi
}

# has_result CONTEXT: whether the commit has its final result, one GitHub didn't take included.
has_result() { final "$(state_of "$1")" || [ -f "$LOGS/result-${1#hobo/}" ]; }

# Posts the results an earlier run reached on this commit and GitHub doesn't have.
post_kept_results() {
    local kept context
    for kept in "$LOGS"/result-*; do
        [ -f "$kept" ] || continue
        context=$(field 1 < "$kept")
        final "$(state_of "$context")" ||
            set_status "$context" "$(field 2 < "$kept")" "$(field 3 < "$kept")"
    done
}

# --- giving way ---------------------------------------------------------------------------------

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
    if [ "$target" = build-test ]; then
        # Without macOS a pass says too little to go by, and a failure still counts.
        if [ "$status" -ne 0 ]; then
            rm -f "$BUILDS_PASSED"
        elif [ -n "$MACOS" ]; then
            echo "$SHA" > "$BUILDS_PASSED"
        fi
    else
        date +%s > "$CI_HOME/last-vm-result"
    fi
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

# --- after a merge ------------------------------------------------------------------------------

# single CONTEXT NAME LOG STATUS [REPORTED]: the result of a step that ran once: the status, and
# a todo for each thing that failed in it, unless the caller reports those itself (the nightly).
single() {
    local context=$1 name=$2 log=$3 status=$4 reported=${5:-} failed count first="" id test
    if [ "$status" -eq 0 ]; then
        set_status "$context" success "passed"
        return
    fi
    failed=$(failed_in "$LOGS/$log" "$name")
    count=$(grep -c . <<< "$failed")
    if [ -z "$reported" ]; then
        refresh_todos
        while IFS= read -r test; do
            id=$(report_failure "$test" "$LOGS/$log" "in ${name} after a merge")
            [ -n "$first" ] || first=$id
        done <<< "$failed"
        send_todos
    fi
    # A long name is cut, so that the todo's ID after it fits in a status's 140 characters.
    test=$(head -1 <<< "$failed")
    [ "${#test}" -le 90 ] || test="${test:0:89}…"
    if [ "$count" -eq 1 ]; then
        set_status "$context" failure "failed: ${test}${first:+ ($first)}"
    else
        set_status "$context" failure "failed: ${count} tests, ${test} first${first:+ ($first)}"
    fi
}

# Gives the commit its build tests' result without a run when nothing they cover changed since they
# last passed.
skip_build_tests() {
    local passed needed=0
    passed=$(cat "$BUILDS_PASSED" 2> /dev/null)
    if [ -z "$passed" ] || has_result hobo/build-tests; then return 0; fi
    "$CHECKOUT/scripts/build-test-needed.sh" "$passed" > /dev/null || needed=$?
    # Any other status than 1, "not needed", is a need or a doubt.
    [ "$needed" -ne 1 ] ||
        set_status hobo/build-tests success "not needed: nothing they cover changed since ${passed:0:8}, where they passed"
}

# vm_tests_wait WHAT_FOR: says what the VM tests and the build tests, those with no result, wait for.
vm_tests_wait() {
    local context
    for context in hobo/vm-tests hobo/build-tests; do
        has_result "$context" || set_status "$context" pending "waiting for $1"
    done
}

# vm_tests CONTEXT TARGET LOG: one of the two on this commit, unless it has its result. Fails when
# they have to wait.
vm_tests() {
    local context=$1 target=$2 log=$3 status=0
    ! has_result "$context" || return 0
    if ! lock_free; then
        vm_tests_wait "the integration tests' lock"
        return 1
    fi
    set_status "$context" pending "running"
    MACOS=1
    vm_pass "$log" "$target" || status=$?
    if [ "$status" -eq "$NOT_RUN" ]; then
        vm_tests_wait "the Mac: ${NOT_READY}"
        return 1
    fi
    single "$context" "make $target" "$log" "$status"
}

after_merge() {
    local status holder
    if ! has_result hobo/test; then
        set_status hobo/test pending "running"
        status=0
        step test.log make test || status=$?
        single hobo/test "make test" test.log "$status"
    fi
    skip_build_tests
    has_result hobo/vm-tests && has_result hobo/build-tests && return 0
    holder=$(slot_holder) || { say "couldn't sync the todos to see who holds the macOS VM slot; no VM tests this time"; return 0; }
    if [ -n "$holder" ]; then
        vm_tests_wait "${holder}, which holds the macOS VM slot"
        return 0
    fi
    vm_tests hobo/vm-tests integration-test vm-tests.log &&
        vm_tests hobo/build-tests build-test build-tests.log
    return 0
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
        # The commit's own result too, when no run after a merge got to it.
        if [ "$i" -eq 1 ] && ! has_result hobo/test; then
            single hobo/test "make test" "nightly-test-$i.log" "$status" reported
        fi
    done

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
                if [ -n "$MACOS" ] && ! has_result hobo/build-tests; then
                    single hobo/build-tests "make build-test" nightly-builds.log "$status" reported
                fi
            fi
        fi
        for ((i = 1; i <= NIGHTLY_VM_RUNS; i++)); do
            if past_cutoff || ! wait_for_lock; then break; fi
            status=0
            vm_pass_at_night "nightly-vm-$i.log" integration-test || status=$?
            [ "$status" -ne "$NOT_RUN" ] || break
            pass vm "nightly-vm-$i.log" "make integration-test" "$status"
            if [ "$i" -eq 1 ] && [ -n "$MACOS" ] && ! has_result hobo/vm-tests; then
                single hobo/vm-tests "make integration-test" "nightly-vm-$i.log" "$status" reported
            fi
            [ "$i" -eq "$NIGHTLY_VM_RUNS" ] || sleep "$NIGHTLY_PAUSE"
        done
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

# run tick|after-merge|nightly: everything a run needs before it tests (one run at a time, the
# checkout at origin/main, that commit's copy of this script, the commit's statuses), then the run.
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
    load_config
    SHA=$(git -C "$CHECKOUT" rev-parse HEAD)
    LOGS="$CI_HOME/logs/$SHA"
    mkdir -p "$LOGS"
    STATUSES="$LOGS/statuses"
    statuses "$SHA" > "$STATUSES" || die "couldn't read ${SHA:0:8}'s statuses from GitHub"
    INTEGRATION_LOCK=$(cd "$CHECKOUT" && make -s integration-lock) && [ -n "$INTEGRATION_LOCK" ] ||
        die "make integration-lock didn't name the integration tests' lock"
    mkdir -p "$(dirname "$INTEGRATION_LOCK")"
    # Awake until the run ends, as far as a Mac on battery allows, and the display too: the VM
    # tests need the screen unlocked, and it locks for want of use.
    caffeinate -d -i -s -w $$ &
    post_kept_results
    # What an earlier run filed and couldn't send.
    [ ! -e "$CI_HOME/todos-unsent" ] || send_todos
    # Not this commit's: a main unchanged for LOG_DAYS would lose its results and be tested again.
    find "$CI_HOME/logs" -mindepth 1 -maxdepth 1 -type d -mtime "+$LOG_DAYS" ! -name "$SHA" -exec rm -rf {} +
    case "$1" in
        tick) tick ;;
        after-merge) after_merge ;;
        nightly) nightly ;;
    esac
}

tick() {
    local hour minute second now
    read -r hour minute second now <<< "$(date '+%H %M %S %s')"
    hour=$((10#$hour))
    if [ "$hour" -ge "$NIGHTLY_START" ] && [ "$hour" -lt "$NIGHTLY_END" ] &&
        [ "$(cat "$CI_HOME/nightly-last" 2> /dev/null)" != "$(date +%Y-%m-%d)" ]; then
        CI_CUTOFF=$((now + (NIGHTLY_END - hour) * 3600 - 10#$minute * 60 - 10#$second))
        nightly
    else
        after_merge
    fi
}

# --- status -------------------------------------------------------------------------------------

status() {
    local sha=${1:-} lines context line state result=0 open
    [ -n "$sha" ] || sha=$(git rev-parse origin/main) || die "no origin/main here: name a commit"
    lines=$(statuses "$sha") || { echo "ci: couldn't read ${sha:0:8}'s test results from GitHub" >&2; exit 3; }
    echo "main's tests at ${sha:0:8}:"
    for context in hobo/test hobo/vm-tests hobo/build-tests hobo/nightly; do
        line=$(awk -F '\t' -v c="$context" '$1 == c' <<< "$lines")
        state=$(field 2 <<< "$line")
        case "$state" in
            success) ;;
            failure | error) result=1 ;;
            *) [ "$context" = hobo/nightly ] || [ "$result" -eq 1 ] || result=2 ;;
        esac
        if [ -z "$state" ]; then
            echo "  ${context}: not run on this commit"
        else
            echo "  ${context}: ${state}, $(field 3 <<< "$line")"
        fi
    done
    # From this checkout's own todos, when it has any.
    open=$(bd list --label test-failure --status open,in_progress,blocked,deferred --limit 0 --json 2> /dev/null |
        jq -r '.[] | "  \(.id) \(.title)"' 2> /dev/null)
    [ -z "$open" ] || printf 'Open test failures:\n%s\n' "$open"
    exit "$result"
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
    echo "ci: installed. It tests main every five minutes when there is something new, and every night."
    echo "ci: its log is ${CI_HOME}/ci.log, and its settings go in ${CI_HOME}/config (scripts/ci.sh says which)."
    [ -x "$CHECKOUT/scripts/ci.sh" ] || echo "ci: origin's main has no scripts/ci.sh yet: it starts once that is merged."
}

uninstall() {
    launchctl bootout "gui/$(id -u)/${LABEL}" 2> /dev/null
    rm -f "$PLIST"
    echo "ci: uninstalled. ${CI_HOME} stays, with its checkout, todos and logs."
}

case "${1:-}" in
    install) install ;;
    uninstall) uninstall ;;
    status) status "${2:-}" ;;
    tick | after-merge | nightly) run "$1" ;;
    *) die "usage: ci.sh install | uninstall | tick | after-merge | nightly | status [SHA]" ;;
esac
