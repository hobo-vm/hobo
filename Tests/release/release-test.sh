#!/bin/bash
# Test of scripts/release.sh: that it releases only a commit whose recorded tests passed, that a
# failed step, a no at the prompt and a Ctrl-C leave nothing behind, what it publishes, and what it
# does about the clone another run left. A copy of the script runs in a small repo of its own, with
# a bare repo as its origin, and stand-ins for make (each step a script in the data folder), gh, bd,
# brew, security (the keychain's signing identities) and the other scripts it calls.
#
# Usage: release-test.sh

set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$here/../.." && pwd)"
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

data="$work/data"
mkdir -p "$work/bin" "$data"
export RELEASE_TEST_DATA="$data"
export HOBO_HOME="$work/home"
release_dir="$HOBO_HOME/release"
export PATH="$work/bin:$PATH"
# make STEP runs $data/make-STEP, if there is one.
cat >"$work/bin/make" <<'EOF'
#!/bin/bash
echo "make $1 HOBO_SIGN_IDENTITY=${HOBO_SIGN_IDENTITY:-}" >>"$RELEASE_TEST_DATA/make.log"
step="$RELEASE_TEST_DATA/make-$1"
[ -f "$step" ] && exec /bin/bash "$step"
exit 0
EOF
# gh says the repo is public and the tap writable, unless $data/gh-fails is there.
cat >"$work/bin/gh" <<'EOF'
#!/bin/bash
[ -e "$RELEASE_TEST_DATA/gh-fails" ] && exit 1
case "$*" in
    *visibility*) echo PUBLIC ;;
    *viewerPermission*) echo WRITE ;;
    "release create"*)
        [ -e "$RELEASE_TEST_DATA/gh-release-fails" ] && exit 1
        [ -e "$RELEASE_TEST_DATA/gh-release-hangs" ] && { touch "$RELEASE_TEST_DATA/started"; exec sleep 2; }
        echo "$*" >>"$RELEASE_TEST_DATA/gh.log" ;;
    # The tap, a bare repo here.
    "repo clone"*) git clone -q "$RELEASE_TEST_DATA/../tap.git" "$4" ;;
    *) echo "stand-in gh: unexpected arguments: $*" >&2; exit 2 ;;
esac
EOF
# bd logs the database it is asked to sync, and fails while $data/sync-fails is there. It has a
# remote unless $data/no-remote is there.
cat >"$work/bin/bd" <<'EOF'
#!/bin/bash
if [ "$*" = "dolt remote list" ]; then
    [ -e "$RELEASE_TEST_DATA/no-remote" ] && echo "No remotes configured." || echo "origin               git+ssh://planning.git"
    exit 0
fi
echo "$BEADS_DIR: $*" >>"$RELEASE_TEST_DATA/bd.log"
[ ! -e "$RELEASE_TEST_DATA/sync-fails" ]
EOF
# brew's prefix has a hobo of the version released.
cat >"$work/bin/brew" <<'EOF'
#!/bin/bash
[ "$1" != --prefix ] || echo "$RELEASE_TEST_DATA/../brew"
EOF
mkdir -p "$work/brew/bin"
printf '#!/bin/bash\necho 1.0.0\n' >"$work/brew/bin/hobo"
chmod +x "$work/brew/bin/hobo"
# security find-identity prints $data/identities, or else one Developer ID among other identities.
cat >"$work/bin/security" <<'EOF'
#!/bin/bash
[ -f "$RELEASE_TEST_DATA/identities" ] && exec cat "$RELEASE_TEST_DATA/identities"
cat <<'IDS'
  1) B214007CA01CD582C5B72276D5DE9981E9C58157 "Apple Development: Someone (AAAAAAAAAA)"
  2) 0ED052026A99D8D931B6C66768ABA83254070431 "Developer ID Application: Someone (BBBBBBBBBB)"
     2 valid identities found
IDS
EOF
chmod +x "$work/bin/make" "$work/bin/gh" "$work/bin/bd" "$work/bin/brew" "$work/bin/security"

repo="$work/repo"
origin="$work/origin.git"
mkdir -p "$repo/scripts"
cp "$repo_root/scripts/release.sh" "$repo/scripts/"
# changelog.sh check logs the tracker and the Beads database it would ask, and fails while $data/changelog-fails is there.
cat >"$repo/scripts/changelog.sh" <<'EOF'
#!/bin/bash
case "$1" in
    check)
        echo "$(git config --get todo.tracker) ${BEADS_DIR:-}" >>"$RELEASE_TEST_DATA/changelog.log"
        [ ! -e "$RELEASE_TEST_DATA/changelog-fails" ] ;;
    release) printf '\n## %s\n' "$2" >>ChangeLog.md ;;
    notes) echo "- Notes for $2" ;;
esac
EOF
# notarize.sh logs its argument, and fails while $data/notarize-fails-<check or tarball> is there.
cat >"$repo/scripts/notarize.sh" <<'EOF'
#!/bin/bash
echo "notarize $1" >>"$RELEASE_TEST_DATA/notarize.log"
case "$1" in check) what=check ;; *) what=tarball ;; esac
[ -e "$RELEASE_TEST_DATA/notarize-fails-$what" ] && exit 1
exit 0
EOF
cat >"$repo/scripts/stop-test-vms.sh" <<'EOF'
#!/bin/bash
echo "$*" >>"$RELEASE_TEST_DATA/stop-test-vms.log"
EOF
# ci.sh status logs the commit it was asked about, and exits with $data/main-tests (0: they passed).
cat >"$repo/scripts/ci.sh" <<'EOF'
#!/bin/bash
echo "$*" >>"$RELEASE_TEST_DATA/ci.log"
echo "main's tests at ${2:0:8}:"
exit "$(cat "$RELEASE_TEST_DATA/main-tests" 2>/dev/null || echo 0)"
EOF
for script in site install-release; do
    printf '#!/bin/bash\necho "%s $* $(git log -1 --format=%%s)" >>"$RELEASE_TEST_DATA/published.log"\n' "$script" \
        >"$repo/scripts/$script.sh"
done
chmod +x "$repo"/scripts/*.sh
printf '# Changelog\n\n## Unreleased\n\n- A change (#1)\n' >"$repo/ChangeLog.md"
printf '/.build/\n/.beads/\n' >"$repo/.gitignore"
mkdir "$repo/.beads"
beads="$(cd "$repo" && pwd -P)/.beads"
echo "ChangeLog.md merge=union" >"$repo/.gitattributes"
g() { git -C "$repo" "$@"; }
g init -q -b main
g config user.name test
g config user.email test@example.com
g add -A
g commit -q -m first
git init -q --bare "$origin"
g remote add origin "$origin"
g push -q origin main
base=$(g rev-parse HEAD)
git init -q --bare -b main "$work/tap.git"
git clone -q "$work/tap.git" "$work/tap" 2>/dev/null
git -C "$work/tap" -c user.name=test -c user.email=test@example.com commit -q --allow-empty -m first
git -C "$work/tap" push -q origin HEAD:main
# The tap's clone is made with no config of its own.
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
changelog=$(cat "$repo/ChangeLog.md")

export VERSION=1.0.0
# release [ANSWER]: runs the release, ANSWER on its standard input, its output in $work/out.log
release() {
    (cd "$repo" && printf '%s\n' "${1:-}" | scripts/release.sh >"$work/out.log" 2>&1)
}
# start_release [ANSWER]: runs it in the background as a terminal would, with SIGINT not ignored, so
# that its trap takes; its process is $release_pid
start_release() {
    (cd "$repo" && exec perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' scripts/release.sh \
        <<<"${1:-}" >"$work/out.log" 2>&1) &
    release_pid=$!
}
# wait_for FILE: until FILE is there, for up to 10 seconds
wait_for() {
    local tries=0
    until [ -e "$1" ]; do
        tries=$((tries + 1))
        [ "$tries" -le 100 ] || return 1
        sleep 0.1
    done
}
reset() {
    rm -f "${data:?}"/make-* "$data"/gh-fails "$data"/notarize-fails-* "$data"/identities "$data"/*.log \
        "$data"/started "$data"/during "$data"/main-tests \
        "$data"/gh-release-fails "$data"/gh-release-hangs "$data"/changelog-fails "$data"/refused-pushes "$data"/sync-fails "$data"/no-remote
    unset BEADS_DIR HOBO_SIGN_IDENTITY FULL_TEST UNPUSHED
    rm -rf "$release_dir"
}
# nothing_left: this repo and origin as they were, and the clone gone
nothing_left() {
    [ "$(g branch --show-current)" = main ] && [ "$(g rev-parse HEAD)" = "$base" ] &&
        [ -z "$(g tag)" ] && [ -z "$(g status --porcelain)" ] &&
        [ "$(cat "$repo/ChangeLog.md")" = "$changelog" ] && [ ! -e "$release_dir" ] &&
        [ -z "$(git -C "$origin" tag)" ] && [ "$(git -C "$origin" rev-parse main)" = "$base" ]
}
said() { grep -qF -- "$1" "$work/out.log" || { cat "$work/out.log"; return 1; }; }

tarball_step() {
    cat >"$data/make-release-test" <<'STEP'
mkdir -p .build/dist && touch .build/dist/hobo-1.0.0.tar.gz .build/dist/hobo.rb
STEP
}

# --- a step that fails ---

reset
cat >"$data/make-release-test" <<'EOF'
{ pwd; git rev-parse HEAD^; git tag; git log -1 --format=%s; } >"$RELEASE_TEST_DATA/during"
git -C "$RELEASE_TEST_DATA/../repo" tag >>"$RELEASE_TEST_DATA/during"
exit 1
EOF
release
check "a step that fails ends the release with an error" [ $? = 1 ]
check "and it says nothing was published" said "release: failed; nothing was published"
check "and the clone is deleted, with this repo and origin as they were" nothing_left
during() { [ "$(tr '\n' '|' <"$data/during")" = "$release_dir/checkout|$base|v1.0.0|Release 1.0.0|" ]; }
check "the steps run in the clone, on the tagged Release commit, whose tag this repo never has" during

# --- no at the prompt ---

reset
tarball_step
release n
check "no at the prompt ends the release with an error" [ $? = 1 ]
check "and it says it was cancelled" said "release: cancelled; nothing was published"
check "and leaves nothing" nothing_left

# The worktree it was run from is merged and removed while it runs.
reset
g worktree add -q --detach "$work/worktree"
echo 'git -C "$RELEASE_TEST_DATA/../repo" worktree remove ../worktree; exit 1' >"$data/make-release-test"
(cd "$work/worktree" && scripts/release.sh </dev/null >"$work/out.log" 2>&1)
check "a release whose worktree is removed meanwhile still deletes its clone" \
    sh -c "[ ! -e '$work/worktree' ] && [ ! -e '$release_dir' ]"

# --- what the runner found on main ---

# not_started: it stopped before the release's commit, with no step run
not_started() { nothing_left && [ ! -e "$data/make.log" ]; }

reset
tarball_step
release n
check "a commit whose tests passed is released with no test run here" \
    [ "$(cut -d ' ' -f 2 "$data/make.log")" = release-test ]
check "having asked about origin's main" [ "$(cat "$data/ci.log")" = "status $base" ]

for refusal in "1 main's tests failed at" "2 main's tests haven't passed at" "3 couldn't find out whether main's tests passed at"; do
    reset
    echo "${refusal%% *}" >"$data/main-tests"
    release y
    check "a commit with no recorded pass is refused (status ${refusal%% *})" said "${refusal#* } ${base:0:8}"
    check "after it printed what the runner found there" said "main's tests at ${base:0:8}:"
    check "before anything" not_started
done

reset
tarball_step
echo 1 >"$data/main-tests"
export FULL_TEST=1
release n
check "FULL_TEST runs the tests here, before the package" \
    [ "$(cut -d ' ' -f 2 "$data/make.log" | tr '\n' ' ')" = "test integration-test build-test release-test " ]
check "and doesn't ask for the recorded result" [ ! -e "$data/ci.log" ]

# --- closed todos with no changelog entry ---

reset
touch "$data/changelog-fails"
release y
check "a closed todo with no changelog entry stops the release" said "give each of those an entry under Unreleased"
check "having asked this checkout's todos" [ "$(cat "$data/changelog.log")" = " $beads" ]
check "synced first" [ "$(cat "$data/bd.log")" = "$beads: dolt pull" ]
check "before anything" not_started

reset
touch "$data/changelog-fails"
g worktree add -q --detach "$work/todos-worktree"
(cd "$work/todos-worktree" && scripts/release.sh </dev/null >"$work/out.log" 2>&1)
check "from a worktree, the main checkout's todos are asked" [ "$(cat "$data/changelog.log")" = " $beads" ]
g worktree remove "$work/todos-worktree"

reset
touch "$data/sync-fails"
release y
check "todos that can't be synced stop the release" said "couldn't sync the todos"
check "before anything" not_started

reset
touch "$data/no-remote"
release y
check "todos with no remote to sync with stop the release" said "have no remote to sync with"
check "before anything" not_started

reset
mv "$beads" "$work/beads-away"
release y
check "a checkout with no todos stops the release" said "no todos in $beads"
check "before anything" not_started

reset
touch "$data/changelog-fails"
g config todo.tracker github
release y
check "a repo whose git config names GitHub has GitHub asked, and needs no Beads" \
    [ "$(cat "$data/changelog.log")$(cat "$data/bd.log" 2>/dev/null)" = "github " ]
g config --unset todo.tracker
mv "$work/beads-away" "$beads"

# --- whatever the checkout it runs from has ---

reset
tarball_step
g checkout -q -b topic
echo more >"$repo/other"
g add other
g commit -q -m topic
g branch -q -f main topic
echo dirty >>"$repo/other"
g tag v5.0.0
release n
check "it runs from any branch, with changes, and asks to publish" said "release: cancelled"
check "and releases origin's main" [ "$(cat "$data/ci.log")" = "status $base" ]
check "and says which of main's commits here aren't in it" said "main here has 1 commit(s) that origin's main doesn't"
check "and leaves the branch and the changes" sh -c "cd '$repo' && [ \"\$(git branch --show-current)\" = topic ] && grep -qx dirty other"
g tag -d v5.0.0 >/dev/null

# Origin's main has a commit this repo hasn't fetched.
reset
tarball_step
git clone -q "$origin" "$work/other"
git -C "$work/other" commit -q --allow-empty -m elsewhere
git -C "$work/other" push -q origin main
release n
check "also when origin's main has a commit this repo doesn't" said "main here has 1 commit(s) that origin's main doesn't"
git -C "$origin" update-ref refs/heads/main "$base"
g checkout -q -f -B main "$base"
g branch -q -D topic

# Origin's main is one commit past v1.2.0, and this repo has a newer tag that origin doesn't.
reset
g push -q origin "$base:refs/tags/v1.2.0"
next=$(g commit-tree -p "$base" -m next "$base^{tree}")
g push -q origin "$next:refs/heads/main"
g tag v5.0.0 "$base"
(unset VERSION && release n)
check "the version is the next minor after origin's latest tag, whatever tags this repo has" \
    said "Releasing 1.3.0 (previous: 1.2.0)"
g tag -d v5.0.0 >/dev/null
git -C "$origin" tag -d v1.2.0 >/dev/null
git -C "$origin" update-ref refs/heads/main "$base"

# --- signing and notarization ---

dev_id="Developer ID Application: Someone (BBBBBBBBBB)"
reset
tarball_step
export FULL_TEST=1
release n
check "every step is signed with the keychain's one Developer ID" \
    [ "$(cat "$data/make.log")" = "$(printf 'make %s HOBO_SIGN_IDENTITY=%s\n' test "$dev_id" integration-test "$dev_id" build-test "$dev_id" release-test "$dev_id")" ]
check "the notary credentials are checked first, and the tarball is notarized after the steps" \
    [ "$(cat "$data/notarize.log")" = "$(printf 'notarize check\nnotarize .build/dist/hobo-1.0.0.tar.gz')" ]

reset
tarball_step
touch "$data/notarize-fails-tarball"
release y
check "a notarization Apple doesn't accept ends the release with an error" [ $? = 1 ]
check "before the prompt" sh -c "! grep -q 'Publish 1.0.0' '$work/out.log'"
check "and it says nothing was published" said "release: failed; nothing was published"
check "and leaves nothing" nothing_left

reset
touch "$data/notarize-fails-check"
release y
check "notary credentials that don't work end the release with an error" [ $? = 1 ]
check "before anything" not_started

reset
printf '  1) B214007CA01CD582C5B72276D5DE9981E9C58157 "Apple Development: Someone (AAAAAAAAAA)"\n' >"$data/identities"
release y
check "no Developer ID in the keychain stops the release" said "no Developer ID Application identity in the keychain"
check "before anything" not_started

reset
printf '  1) AAAA "Developer ID Application: One (A)"\n  2) BBBB "Developer ID Application: Two (B)"\n' >"$data/identities"
release y
check "two Developer IDs in the keychain stop it, to be named" said "name one in HOBO_SIGN_IDENTITY"
check "before anything" not_started

reset
export HOBO_SIGN_IDENTITY=-
release y
check "an ad-hoc HOBO_SIGN_IDENTITY is refused" said "not ad hoc"
check "before anything" not_started

reset
export HOBO_SIGN_IDENTITY="Apple Development: Someone (AAAAAAAAAA)"
release y
check "a HOBO_SIGN_IDENTITY that isn't a Developer ID is refused" said "isn't a valid Developer ID Application identity"
check "before anything" not_started

reset
tarball_step
export HOBO_SIGN_IDENTITY=0ED052026A99D8D931B6C66768ABA83254070431
release n
check "a HOBO_SIGN_IDENTITY given by its SHA-1 is used as it is" \
    grep -qx "make release-test HOBO_SIGN_IDENTITY=0ED052026A99D8D931B6C66768ABA83254070431" "$data/make.log"

# --- Ctrl-C during a step ---

reset
cat >"$data/make-release-test" <<'EOF'
trap 'echo stopped >"$RELEASE_TEST_DATA/step.log"; exit 130' INT
touch "$RELEASE_TEST_DATA/started"
while :; do sleep 0.1; done
EOF
start_release
wait_for "$data/started"
kill -INT "$release_pid"
wait "$release_pid"
check "Ctrl-C during a step ends the release with an error" [ $? = 1 ]
check "and the step gets a SIGINT" grep -qx stopped "$data/step.log"
check "and the test VMs are stopped" grep -qx "$release_dir/checkout/.build/hobo/bin/hobo" "$data/stop-test-vms.log"
check "and it says it was interrupted" said "release: interrupted; nothing was published"
check "and leaves nothing" nothing_left

# --- a second Ctrl-C, at a step that ignores the first ---

reset
cat >"$data/make-release-test" <<'EOF'
trap '' INT
echo $$ >"$RELEASE_TEST_DATA/started"
while :; do sleep 0.1; done
EOF
start_release
wait_for "$data/started"
step_pid=$(cat "$data/started")
SECONDS=0
# Again every half second until it ends: the second is lost if it comes before the handler that
# takes it is set.
while kill -INT "$release_pid" 2>/dev/null && [ "$SECONDS" -lt 15 ]; do sleep 0.5; done
wait "$release_pid"
status=$?
check "a second Ctrl-C kills a step that ignores the first, well before the 30 seconds are up" [ "$SECONDS" -lt 15 ]
check "and the release ends with an error" [ "$status" = 1 ]
check "and the step is gone" sh -c "! kill -0 $step_pid 2>/dev/null"
check "and it leaves nothing" nothing_left
kill -KILL "$step_pid" 2>/dev/null

# --- what another run left ---

# leftover PID: the clone of a release that process PID runs or ran
leftover() {
    reset
    tarball_step
    mkdir -p "$release_dir/checkout"
    echo "$1" >"$release_dir/pid"
}
# A process that has ended.
sh -c 'exit 0' &
ended=$!
wait "$ended"

leftover "$ended"
release n
check "the clone a killed release left is replaced" said "release: cancelled"
check "and leaves nothing" nothing_left

leftover $$
release n
check "also when another process has its ID by now" said "release: cancelled"

(exec -a scripts/release.sh sleep 60) &
running=$!
leftover "$running"
release y
check "a release that is running stops a second" said "another release is running (process $running"
check "and its clone stays" [ -d "$release_dir/checkout" ]
kill "$running"
wait "$running" 2>/dev/null

leftover "$ended"
echo 0.9.0 >"$release_dir/publishing"
release y
check "a release published in part stops the next" said "0.9.0 was published in part"
check "and its clone stays, to finish it from" [ -d "$release_dir/checkout" ]

# --- publishing ---

on_origin() { git -C "$origin" "$@"; }
tap_base=$(git -C "$work/tap.git" rev-parse main)
# unpublish: origin and the tap as they were before a release
unpublish() {
    on_origin tag -d v1.0.0 >/dev/null
    on_origin update-ref refs/heads/main "$base"
    git -C "$work/tap.git" update-ref refs/heads/main "$tap_base"
}

reset
tarball_step
touch "$data/gh-release-fails"
release y
check "a step of publishing that fails ends the release with an error" [ $? != 0 ]
check "and says what is left to do, and where" \
    said "failed while publishing. Still to do, in $release_dir/checkout: gh release create;"
check "and keeps the clone, marked as published in part" [ "$(cat "$release_dir/publishing")" = 1.0.0 ]
check "with main on origin as it was" [ "$(on_origin rev-parse main)" = "$base" ]
unpublish

reset
tarball_step
touch "$data/gh-release-hangs"
start_release y
wait_for "$data/started"
kill -INT "$release_pid"
wait "$release_pid"
check "a Ctrl-C while publishing ends the release with an error" [ $? = 1 ]
check "and says what is left to do, and where" \
    said "interrupted while publishing. Still to do, in $release_dir/checkout: gh release create;"
check "and keeps the clone" [ "$(cat "$release_dir/publishing")" = 1.0.0 ]
unpublish

# Origin refuses as many pushes to main as $data/refused-pushes has lines, as it does when main moved
# between the fetch and the push.
cat >"$origin/hooks/update" <<'EOF'
#!/bin/bash
refused="$RELEASE_TEST_DATA/refused-pushes"
[ "$1" = refs/heads/main ] && [ -s "$refused" ] || exit 0
sed -i '' 1d "$refused"
exit 1
EOF
chmod +x "$origin/hooks/update"

reset
tarball_step
printf '1\n2\n3\n' >"$data/refused-pushes"
release y
check "a main that can't be pushed in three tries ends the release with an error" [ $? != 0 ]
check "and says that only that is left to do" \
    said "Still to do, in $release_dir/checkout: git pull --no-rebase origin main; git push origin HEAD:main. Then"
check "and keeps the clone" [ "$(cat "$release_dir/publishing")" = 1.0.0 ]
unpublish

reset
tarball_step
echo 1 >"$data/refused-pushes"
release y
check "a push of main that is refused once is tried again" [ $? = 0 ]
check "and main gets the release's commit" on_origin merge-base --is-ancestor v1.0.0 main
unpublish

# --- this repo's unpushed main ---

# Run from another commit, with main one commit ahead of origin's.
reset
tarball_step
cat >"$data/make-test" <<'EOF'
{ git rev-parse HEAD^; git -C "$RELEASE_TEST_DATA/../origin.git" for-each-ref --format='%(objectname)'; } >"$RELEASE_TEST_DATA/during"
EOF
echo 2 >"$data/main-tests"
unpushed=$(g commit-tree -p "$base" -m unpushed "$base^{tree}")
g checkout -q -f --detach "$base"
g update-ref refs/heads/main "$unpushed"
export UNPUSHED=1
release n
check "UNPUSHED releases this repo's main" said "from main here (1 commit(s) ahead of origin's) at ${unpushed:0:8}"
check "with the tests run here, before the package" \
    [ "$(cut -d ' ' -f 2 "$data/make.log" | tr '\n' ' ')" = "test integration-test build-test release-test " ]
check "and no recorded result asked for" [ ! -e "$data/ci.log" ]
check "on the unpushed commit, with origin having none of it" \
    [ "$(tr '\n' '|' <"$data/during")" = "$unpushed|$base|" ]
check "and a no leaves origin and main here as they were" \
    [ "$(on_origin for-each-ref --format='%(objectname)') $(g rev-parse main)" = "$base $unpushed" ]
check "and no clone" [ ! -e "$release_dir" ]

reset
tarball_step
export UNPUSHED=1
release y
check "a yes publishes it" [ $? = 0 ]
check "with the tag on a Release commit on top of the unpushed one" \
    [ "$(on_origin rev-parse v1.0.0^)" = "$unpushed" ]
check "and that on origin's main" on_origin merge-base --is-ancestor v1.0.0 main
unpublish

# Origin's main has a commit that main here doesn't, whether or not main here has one of its own.
elsewhere=$(git -C "$work/other" rev-parse main)
on_origin update-ref refs/heads/main "$elsewhere"
for main_here in "$unpushed" "$base"; do
    reset
    export UNPUSHED=1
    g update-ref refs/heads/main "$main_here"
    release y
    check "UNPUSHED refuses a main here that lacks a commit of origin's" \
        said "origin's main has commits that main here doesn't"
    check "before anything" [ ! -e "$data/make.log" ]
    check "and leaves origin as it was, and no clone" \
        [ "$(on_origin for-each-ref --format='%(objectname)') $(ls "$HOBO_HOME")" = "$elsewhere " ]
done
on_origin update-ref refs/heads/main "$base"

# The fix isn't on main here: main is the same as origin's, or there is none.
for main_here in same none; do
    reset
    export UNPUSHED=1
    g update-ref refs/heads/main "$base"
    [ "$main_here" = same ] || g update-ref -d refs/heads/main
    release y
    check "UNPUSHED refuses when nothing is unpushed (main here: $main_here)" \
        said "there is no main here with commits that origin's main doesn't have"
    check "before anything" [ ! -e "$data/make.log" ]
    check "and leaves origin as it was, and no clone" \
        [ "$(on_origin for-each-ref --format='%(objectname)') $(ls "$HOBO_HOME")" = "$base " ]
done
g update-ref refs/heads/main "$base"
g checkout -q -f main

# Someone merges into origin's main while the release is being built.
reset
cat >"$data/make-release-test" <<'EOF'
mkdir -p .build/dist && touch .build/dist/hobo-1.0.0.tar.gz
echo "formula" >.build/dist/hobo.rb
other=$(mktemp -d)
git clone -q "$RELEASE_TEST_DATA/../origin.git" "$other"
cd "$other" && echo "- Another (#2)" >>ChangeLog.md && git commit -q -a -m meanwhile && git push -q origin main
rm -rf "$other"
EOF
release y
check "a release that is confirmed succeeds" [ $? = 0 ]
check "with its tag on origin, on the Release commit" [ "$(on_origin log -1 --format=%s v1.0.0)" = "Release 1.0.0" ]
check "whose parent is the commit that was tested" [ "$(on_origin rev-parse v1.0.0^)" = "$base" ]
check "and that commit on main" on_origin merge-base --is-ancestor v1.0.0 main
check "with what main got meanwhile" sh -c "git -C '$origin' show main:ChangeLog.md | grep -qF 'Another (#2)'"
check "and a GitHub release of the tarball" grep -qF "release create v1.0.0 .build/dist/hobo-1.0.0.tar.gz" "$data/gh.log"
check "and the formula in the tap" [ "$(git -C "$work/tap.git" show main:Formula/hobo.rb)" = formula ]
check "and the site and the install, from the Release commit" \
    [ "$(cat "$data/published.log")" = "$(printf 'site deploy Release 1.0.0\ninstall-release  Release 1.0.0')" ]
check "and the clone is deleted" [ ! -e "$release_dir" ]
check "and this repo is as it was" [ "$(g rev-parse main) $(g tag)" = "$base " ]

echo
if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
