#!/bin/bash
# Test of scripts/release.sh: what it asks and what each answer does, that a failed step, a no at the
# prompt and a Ctrl-C leave nothing behind, what it publishes, and what it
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
echo "$1 iso=${HOBO_WINDOWS_ISO:-}" >>"$RELEASE_TEST_DATA/iso.log"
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
# ci.sh: last-pass logs the question, and answers $data/last-pass-<tests>, or else the commit itself;
# it fails while $data/github-fails is there. A run is going while $data/nightly is there, and stop
# ends it, unless $data/stop-fails is there.
cat >"$repo/scripts/ci.sh" <<'EOF'
#!/bin/bash
d=$RELEASE_TEST_DATA
case "$1" in
    last-pass)
        echo "$*" >>"$d/ci.log"
        [ ! -e "$d/github-fails" ] || exit 3
        cat "$d/last-pass-${2#hobo/}" 2>/dev/null || echo "$3" ;;
    running) [ -e "$d/nightly" ] && echo "the nightly tests of 12345678, since 01:00" ;;
    stop) [ ! -e "$d/stop-fails" ] && rm "$d/nightly" ;;
    *) exit 2 ;;
esac
EOF
# release-risk.sh logs what it is asked, and answers $data/risks; without it, it fails.
cat >"$repo/scripts/release-risk.sh" <<'EOF'
#!/bin/bash
echo "$* in $(git rev-parse HEAD)" >>"$RELEASE_TEST_DATA/risk.log"
cat "$RELEASE_TEST_DATA/risks" 2>/dev/null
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

# release_with ANSWER...: runs the release with a line of its standard input per answer, and its output
# in $work/out.log
release_with() {
    (cd "$repo" && { [ $# -eq 0 ] || printf '%s\n' "$@"; } | scripts/release.sh >"$work/out.log" 2>&1)
}
# release ANSWER...: of 1.0.0, with the answers to what it asks after the version
release() { release_with 1.0.0 "$@"; }
# start_release [ANSWER]: as release, in the background as a terminal would, with SIGINT not
# ignored, so that its trap takes; its process is $release_pid
start_release() {
    (cd "$repo" && exec perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' scripts/release.sh \
        <<<"1.0.0"$'\n'"${1:-}" >"$work/out.log" 2>&1) &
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
        "$data"/started "$data"/during "$data"/last-pass-* "$data"/risks "$data"/nightly "$data"/stop-fails "$data"/github-fails "$HOBO_HOME/ci/config" \
        "$data"/gh-release-fails "$data"/gh-release-hangs "$data"/changelog-fails "$data"/refused-pushes "$data"/sync-fails "$data"/no-remote
    unset BEADS_DIR HOBO_SIGN_IDENTITY HOBO_WINDOWS_ISO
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

# tarball_step [VERSION]: the check of the package leaves a tarball of VERSION, or else of 1.0.0, and
# a formula that names it: one the tap already has couldn't be committed there
tarball_step() {
    cat >"$data/make-release-test" <<STEP
mkdir -p .build/dist && touch .build/dist/hobo-${1:-1.0.0}.tar.gz && echo "${1:-1.0.0}" >.build/dist/hobo.rb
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

# At a terminal, a y typed while the steps run, then an n at the prompt.
reset
tarball_step
cat >>"$data/make-release-test" <<'EOF'
touch "$RELEASE_TEST_DATA/started"
sleep 2
EOF
: >"$work/out.log"
(
    cd "$repo" || exit 1
    {
        until grep -q "Version" "$work/out.log"; do sleep 0.1; done
        sleep 0.5
        echo 1.0.0
        wait_for "$data/started"
        echo y
        for ((i = 0; i < 100; i++)); do
            ! grep -q "Publish 1.0.0" "$work/out.log" || break
            sleep 0.1
        done
        sleep 0.5
        echo n
        sleep 1
    } | script -q /dev/null scripts/release.sh >"$work/out.log" 2>&1
)
check "what was typed before a question isn't taken for its answer" said "release: cancelled; nothing was published"
check "and nothing is published" nothing_left

# The worktree it was run from is merged and removed while it runs.
reset
g worktree add -q --detach "$work/worktree"
echo 'git -C "$RELEASE_TEST_DATA/../repo" worktree remove ../worktree; exit 1' >"$data/make-release-test"
(cd "$work/worktree" && scripts/release.sh <<<1.0.0 >"$work/out.log" 2>&1)
check "a release whose worktree is removed meanwhile still deletes its clone" \
    sh -c "[ ! -e '$work/worktree' ] && [ ! -e '$release_dir' ]"

# --- which slow tests to run ---

# not_started: it stopped before the release's commit, with no step run
not_started() { nothing_left && [ ! -e "$data/make.log" ]; }
steps() { [ "$(cut -d ' ' -f 2 "$data/make.log" | tr '\n' ' ')" = "$* " ] || { cat "$data/make.log"; return 1; }; }

reset
tarball_step
release n
check "a commit that passed the nightly is released with no question about its tests" said "release: cancelled"
check "after make test and the check of the package" steps test release-test
check "having asked about that commit" [ "$(cat "$data/ci.log")" = "$(printf 'last-pass hobo/%s-tests %s\n' vm "$base" build "$base")" ]
check "and Claude about nothing" [ ! -e "$data/risk.log" ]
check "and says so before publishing" said "VM tests (35 min): passed on this commit in the nightly run"

# A commit on origin after the one that passed.
passed_before() {
    reset
    tarball_step
    later=$(g commit-tree -p "$base" -m later "$base^{tree}")
    g push -q origin "$later:refs/heads/main"
    printf '%s\nabcd1234: failed: windowsUI()\n' "$base" >"$data/last-pass-vm-tests"
    echo "$base" >"$data/last-pass-build-tests"
}
back() { git -C "$origin" update-ref refs/heads/main "$base"; }

passed_before
printf 'vm-tests\tlow\tNothing starts a VM.\nbuild-tests\thigh\tInstalls changed.\n' >"$data/risks"
release "" "" n
back
check "Claude is asked about both, from the commit that passed each, in the commit released" \
    [ "$(cat "$data/risk.log")" = "vm-tests=$base build-tests=$base in $later" ]
check "each question says when they last passed" said "VM tests (35 min): last passed at ${base:0:8}, 1 commit(s) ago"
check "and what failed since" said "  failed since, at abcd1234: failed: windowsUI()"
check "and the risk, with its reason" said "  Risk of skipping them: low. Nothing starts a VM."
check "Enter skips tests at a low risk, and runs those at a high one" steps test build-test release-test
check "and what was skipped is said before publishing" \
    said "VM tests (35 min): skipped, last passed at ${base:0:8}, 1 commit(s) ago; risk: low"
check "and what was run" said "OS builds (40 min): passed here"

passed_before
printf 'vm-tests\tlow\tA.\nbuild-tests\thigh\tB.\n' >"$data/risks"
release y n n
back
check "a y runs tests at a low risk, and an n skips them at a high one" steps test integration-test release-test

passed_before
release "" n n
back
check "a risk Claude couldn't assess is said" said "  Risk of skipping them: not assessed"
check "and Enter then runs the tests" steps test integration-test release-test

passed_before
printf 'vm-tests\tmedium\tA.\nbuild-tests\tmedium\tB.\n' >"$data/risks"
release what "" "" n
back
check "Enter runs tests at a medium risk, and an answer that is neither is asked again" \
    steps test integration-test build-test release-test

reset
tarball_step
echo none >"$data/last-pass-vm-tests"
touch "$work/windows.iso"
mkdir -p "$HOBO_HOME/ci"
echo none >"$data/last-pass-build-tests"
printf '%s\n' "HOBO_WINDOWS_ISO=$work/windows.iso" "[ -e '$work/none' ] && LOG_DAYS=1" >"$HOBO_HOME/ci/config"
release "" "" n
check "tests with no pass on record are run unless told otherwise" steps test integration-test build-test release-test
check "with nothing for Claude to compare" [ ! -e "$data/risk.log" ]
check "the OS builds with the nightly's Windows installer" grep -qx "build-test iso=$work/windows.iso" "$data/iso.log"

reset
tarball_step
touch "$data/github-fails"
release n n n
check "results that can't be read don't stop a release" said "release: cancelled"
check "and are said to be unknown" said "couldn't find out when they last passed"

passed_before
release
back
check "an input that ends isn't taken for an Enter" said "release: no answer; nothing was published"
check "and nothing ran" not_started

# --- the version ---

reset
tarball_step
release_with 1.0 "" n
check "a version that isn't x.y.z is asked again, and Enter takes the next" said "Releasing 0.1.0 from"
check "having said why" said "A version is x.y.z, not '1.0'."

# --- a nightly that is running ---

reset
tarball_step
touch "$data/nightly"
release_with "" 1.0.0 n
check "a run of the tests on this Mac is said" said "This Mac is running the nightly tests of 12345678, since 01:00."
check "and Enter stops it" [ ! -e "$data/nightly" ]
check "and the release goes on" said "release: cancelled"

reset
tarball_step
touch "$data/nightly"
release_with n 1.0.0 n
check "a no leaves it running" [ -e "$data/nightly" ]
check "and the release goes on all the same" steps test release-test

reset
touch "$data/nightly" "$data/stop-fails"
release_with y
check "a run that can't be stopped ends the release" said "couldn't stop them"
check "before anything" not_started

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
(cd "$work/todos-worktree" && scripts/release.sh <<<1.0.0 >"$work/out.log" 2>&1)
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
release_with 3 1.0.0 n
check "it runs from any branch, with changes, and asks to publish" said "release: cancelled"
check "and releases origin's main" said "from origin's main at ${base:0:8}"
check "told to leave out main's commits here, which it lists" said "  $(git -C "$repo" log -1 --format='%h %s' main)"
check "and leaves the branch and the changes" sh -c "cd '$repo' && [ \"\$(git branch --show-current)\" = topic ] && grep -qx dirty other"
g tag -d v5.0.0 >/dev/null

# Origin's main has a commit this repo hasn't fetched.
reset
tarball_step
git clone -q "$origin" "$work/other"
git -C "$work/other" commit -q --allow-empty -m elsewhere
git -C "$work/other" push -q origin main
release_with y 1.0.0 n
check "a main here that lacks a commit of origin's that is no release's can only be left out" \
    said "to release these, merge them in first: git pull --no-rebase origin main"
check "with no offer to merge it" sh -c "! grep -q 'Merge them into main here' '$work/out.log'"
check "which goes on with origin's main on a yes" said "release: cancelled; nothing"
check "and has run its steps" steps test release-test
release_with ""
check "and ends the release on Enter" said "release: cancelled; nothing"
check "before it asks for a version" sh -c "! grep -q 'Version' '$work/out.log'"
git -C "$origin" update-ref refs/heads/main "$base"
g checkout -q -f -B main "$base"
g branch -q -D topic

# Origin's main is one commit past v1.2.0, and this repo has a newer tag that origin doesn't.
reset
g push -q origin "$base:refs/tags/v1.2.0"
next=$(g commit-tree -p "$base" -m next "$base^{tree}")
g push -q origin "$next:refs/heads/main"
g tag v5.0.0 "$base"
release_with "" n
check "the version is the next minor after origin's latest tag, whatever tags this repo has" \
    said "Releasing 1.3.0 (previous: 1.2.0)"
reset
release_with 1.2.0 "" n
check "a version that is released already is asked again" said "v1.2.0 already exists."
check "and Enter then takes the next" said "Releasing 1.3.0 (previous: 1.2.0)"
g tag -d v5.0.0 >/dev/null
git -C "$origin" tag -d v1.2.0 >/dev/null
git -C "$origin" update-ref refs/heads/main "$base"

# --- signing and notarization ---

dev_id="Developer ID Application: Someone (BBBBBBBBBB)"
reset
tarball_step
echo none | tee "$data/last-pass-vm-tests" >"$data/last-pass-build-tests"
release y y n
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
# unpublish: origin and the tap as they were before a release, and this repo's main, which a
# release merges origin's into
unpublish() {
    local tag
    for tag in $(on_origin tag); do
        on_origin tag -d "$tag" >/dev/null
        g tag -d "$tag" >/dev/null 2>&1
    done
    on_origin update-ref refs/heads/main "$base"
    git -C "$work/tap.git" update-ref refs/heads/main "$tap_base"
    [ "$(g branch --show-current)" != main ] || g reset -q --hard "$base"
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

unpushed=$(g commit-tree -p "$base" -m unpushed "$base^{tree}")
# ahead: main here one commit ahead of origin's, run from another commit
ahead() {
    reset
    tarball_step
    cat >"$data/make-test" <<'EOF'
{ git rev-parse HEAD^; git -C "$RELEASE_TEST_DATA/../origin.git" for-each-ref --format='%(objectname)'; } >"$RELEASE_TEST_DATA/during"
EOF
    echo "$base" | tee "$data/last-pass-vm-tests" >"$data/last-pass-build-tests"
    printf 'vm-tests\tlow\tA.\nbuild-tests\tlow\tB.\n' >"$data/risks"
    g checkout -q -f --detach "$base"
    g update-ref refs/heads/main "$unpushed"
}

ahead
release_with 2 1.0.0 "" "" n
check "private commits are released from main here" said "from main here at ${unpushed:0:8}"
check "with origin having none of them while the steps run" [ "$(tr '\n' '|' <"$data/during")" = "$unpushed|$base|" ]
check "and the same questions about the tests, so a small fix is quick too" steps test release-test
check "the results asked for being those of origin's newest" grep -qx "last-pass hobo/vm-tests $base" "$data/ci.log"
check "and Claude reading the private commits" grep -qF "in $unpushed" "$data/risk.log"
check "a no leaves origin and main here as they were" \
    [ "$(on_origin for-each-ref --format='%(objectname)') $(g rev-parse main)" = "$base $unpushed" ]
check "and no clone" [ ! -e "$release_dir" ]

ahead
release_with 2 1.0.0 "" "" y
check "a yes publishes them" [ $? = 0 ]
check "with the tag on a Release commit on top of them" [ "$(on_origin rev-parse v1.0.0^)" = "$unpushed" ]
check "and that on origin's main" on_origin merge-base --is-ancestor v1.0.0 main
unpublish

ahead
release_with 7 "" 1.0.0 "" "" n
check "Enter pushes main's commits before the steps, and another answer is asked again" \
    [ "$(tr '\n' '|' <"$data/during")" = "$unpushed|$unpushed|" ]
check "and a no afterwards says that they stay pushed" said "main's 1 commit(s) are on origin, as you chose"
check "with no tag" [ -z "$(on_origin tag)" ]
back

ahead
touch "$data/changelog-fails"
release_with "" 1.0.0
check "a release refused before the steps has pushed nothing" [ "$(on_origin rev-parse main)" = "$base" ]

ahead
echo 1 >"$data/refused-pushes"
release_with "" 1.0.0 "" ""
check "a push of main's commits that origin refuses ends the release" said "couldn't push main"
check "before the steps" [ ! -e "$data/make.log" ]
check "and leaves no clone" [ ! -e "$release_dir" ]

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
check "and main here has all of origin's, and this repo no tag more" \
    [ "$(g rev-parse main) $(g tag)" = "$(on_origin rev-parse main) " ]
check "which it says" said "It is on origin's main, and merged into main here"
check "with nothing left uncommitted" [ -z "$(g status --porcelain)" ]

# --- this repo's main, after a release and before the next ---

# As git names the checkout.
checkout=$(cd "$repo" && pwd -P)

# released VERSION: what brew installs reports VERSION, and the check of the package leaves its tarball
released() {
    reset
    tarball_step "$1"
    printf '#!/bin/bash\necho %s\n' "$1" >"$work/brew/bin/hobo"
}
# commit_here NAME: a commit on main here that adds the file NAME
commit_here() {
    echo "$1" >"$repo/$1"
    g add "$1"
    g commit -q -m "$1"
}
# push_meanwhile: someone pushes a commit that adds the file clash to origin's main while the release runs
push_meanwhile() {
    cat >>"$data/make-release-test" <<'EOF'
other=$(mktemp -d)
git clone -q "$RELEASE_TEST_DATA/../origin.git" "$other"
cd "$other" && echo theirs >clash && git add clash && git commit -q -m theirs && git push -q origin main
rm -rf "$other"
EOF
}
not_said() { ! grep -qF -- "$1" "$work/out.log" || { cat "$work/out.log"; return 1; }; }

# Work is merged into main here after that release, and then released.
released 1.1.0
commit_here merged-since
release_with "" "" n n y
check "a second release, of what was merged here since the first, succeeds" [ $? = 0 ]
check "with no word of commits that main here lacks" not_said "that main here doesn't"
check "and is the next version" said "Released 1.1.0"
check "and has what was merged" on_origin cat-file -e v1.1.0:merged-since
check "and main here has its commit too" [ "$(g rev-parse main)" = "$(on_origin rev-parse main)" ]
unpublish

# The checkout of main has changes that aren't committed.
released 1.0.0
echo "- Not committed" >>"$repo/ChangeLog.md"
release y
check "a release from a main with uncommitted changes succeeds" [ $? = 0 ]
check "and says that main here lacks it, why, and the command that merges it" \
    said "It is on origin's main, but not on main here: $checkout has uncommitted changes. To bring it there, in $checkout: git pull --no-rebase origin main"
check "and leaves main and the changes as they were" \
    [ "$(g rev-parse main) $(g status --porcelain)" = "$base  M ChangeLog.md" ]
g checkout -q ChangeLog.md

# From there, work is merged into main here, so that each main has a commit the other lacks.
commit_here merged-after
after=$(g rev-parse main)
released 1.1.0
echo "- Not committed" >>"$repo/ChangeLog.md"
release_with ""
check "the next release offers to merge the earlier release's commit into main here" \
    said "origin's main has 1 commit(s) that main here doesn't, all of them earlier releases' own:"
check "which it names" said "  $(on_origin log -1 --format='%h %s' v1.0.0)"
check "and when it can't, says why and the command" \
    said "They were not merged: $checkout has uncommitted changes. To do it by hand, in $checkout: git pull --no-rebase origin main"
check "and asks whether to release origin's main alone" said "Release origin's main without them?"
check "having changed nothing" [ "$(g rev-parse main) $(g status --porcelain)" = "$after  M ChangeLog.md" ]
g checkout -q ChangeLog.md

released 1.1.0
release_with n ""
check "a no to the merge leaves main here as it was" [ "$(g rev-parse main)" = "$after" ]
check "and asks whether to release origin's main alone" said "Release origin's main without them?"

released 1.1.0
g config merge.ff only
release_with "" 2 "" n n n
g config --unset merge.ff
check "a yes merges it, with a merge, even where merge.ff is set to only" \
    [ "$(g rev-parse main^1) $(g rev-parse main^2)" = "$after $(on_origin rev-parse main)" ]
check "and goes on to release what main here has" said "Releasing 1.1.0 (previous: 1.0.0) from main here at $(g rev-parse --short=8 main)"
check "and a no at the prompt says that the merge stays" \
    said "this checkout is as it was, but for origin's main, merged into main here as you chose"

released 1.1.0
release_with "" "" n n y
check "the next release, with main here up to date, succeeds" [ $? = 0 ]
check "with no commits of origin's to ask about" not_said "that main here doesn't, all"
check "with what was merged here in it" on_origin cat-file -e v1.1.0:merged-after
check "and main here has its commit" [ "$(g rev-parse main)" = "$(on_origin rev-parse main)" ]
unpublish

# Another branch is checked out.
released 1.0.0
g checkout -q -b topic
release y
check "a release with main checked out nowhere succeeds" [ $? = 0 ]
check "and says that main here lacks it, why, and the command that merges it" \
    said "It is on origin's main, but not on main here: main isn't checked out. To bring it there, with main checked out: git pull --no-rebase origin main"
check "and leaves main and the branch as they were" [ "$(g rev-parse main) $(g branch --show-current)" = "$base topic" ]
g checkout -q main
g branch -q -D topic
unpublish

# main is checked out in another worktree than the one the release is run from.
released 1.0.0
g checkout -q --detach
g worktree add -q "$work/main-worktree" main
release y
check "a main checked out in another worktree gets the release's commit there" \
    [ "$(git -C "$work/main-worktree" rev-parse HEAD)" = "$(on_origin rev-parse main)" ]
check "with its files" grep -qx "## 1.0.0" "$work/main-worktree/ChangeLog.md"
g worktree remove --force "$work/main-worktree"
g checkout -q main
unpublish

# main here and origin's main each get a file of the same name while the release runs.
released 1.0.0
push_meanwhile
commit_here clash
clash=$(g rev-parse main)
release_with 3 1.0.0 y
check "a release whose commit conflicts with main here succeeds" [ $? = 0 ]
check "and says that main here lacks it, why, and the command that merges it" \
    said "It is on origin's main, but not on main here: it doesn't merge into main by itself. To bring it there, in $checkout: git pull --no-rebase origin main"
check "and leaves main as it was, with no merge begun" \
    sh -c "cd '$repo' && [ \"\$(git rev-parse main)\" = '$clash' ] && [ -z \"\$(git status --porcelain)\" ] && ! git rev-parse -q --verify MERGE_HEAD"
unpublish

# A commit pushed while the release ran is merged with the release's, and neither reaches main here.
released 1.0.0
push_meanwhile
echo "- Not committed" >>"$repo/ChangeLog.md"
release y
g checkout -q ChangeLog.md
commit_here merged-after
released 1.1.0
release_with n
check "the next release offers no merge while someone else's commit is among those main here lacks" \
    not_said "Merge them into main here"
check "but says to merge them in first" said "to release these, merge them in first: git pull --no-rebase origin main"
g fetch -q origin main
g merge -q --no-edit "$(on_origin rev-parse main^2)"
released 1.1.0
release_with n n
check "with that commit here, it offers to merge the release's two: its own, and its merge with that commit" \
    said "origin's main has 2 commit(s) that main here doesn't, all of them earlier releases' own:"
unpublish

# A merge is under way in the checkout of main, with nothing in it that git status shows.
released 1.0.0
g checkout -q -b topic
g commit -q --allow-empty -m empty
empty=$(g rev-parse topic)
g checkout -q main
g merge -q --no-ff --no-commit topic 2>/dev/null
release y
check "a merge under way in the checkout of main is left to be finished" \
    [ "$(g rev-parse main) $(g rev-parse -q --verify MERGE_HEAD)" = "$base $empty" ]
g merge --abort
g branch -q -D topic
unpublish
printf '#!/bin/bash\necho 1.0.0\n' >"$work/brew/bin/hobo"

echo
if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
