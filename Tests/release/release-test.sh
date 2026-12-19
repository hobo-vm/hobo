#!/bin/bash
# Test of what scripts/release.sh does before it publishes: that a failed step, a no at the prompt
# and a Ctrl-C take the release back, and that the next run takes back what a killed one left. A
# copy of the script runs in a small repo of its own, with a bare repo as its origin, and
# stand-ins for make (each step a script in the data folder), gh, brew, security (the keychain's
# signing identities), scripts/changelog.sh, scripts/notarize.sh, scripts/stop-test-vms.sh and
# scripts/ci.sh (what the runner that tests main found).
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
    *) echo "stand-in gh: unexpected arguments: $*" >&2; exit 2 ;;
esac
EOF
printf '#!/bin/bash\nexit 0\n' >"$work/bin/brew"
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
chmod +x "$work/bin/make" "$work/bin/gh" "$work/bin/brew" "$work/bin/security"

repo="$work/repo"
origin="$work/origin.git"
mkdir -p "$repo/scripts"
cp "$repo_root/scripts/release.sh" "$repo/scripts/"
cat >"$repo/scripts/changelog.sh" <<'EOF'
#!/bin/bash
case "$1" in
    check) ;;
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
chmod +x "$repo/scripts/changelog.sh" "$repo/scripts/notarize.sh" "$repo/scripts/stop-test-vms.sh" "$repo/scripts/ci.sh"
printf '# Changelog\n\n## Unreleased\n\n- A change (#1)\n' >"$repo/ChangeLog.md"
echo "/.build/" >"$repo/.gitignore"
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
changelog=$(cat "$repo/ChangeLog.md")

export VERSION=1.0.0
# release [ANSWER]: runs the release, ANSWER on its standard input, its output in $work/out.log
release() {
    (cd "$repo" && printf '%s\n' "${1:-}" | scripts/release.sh >"$work/out.log" 2>&1)
}
# start_release: runs it in the background as a terminal would, with SIGINT not ignored, so that
# its trap takes; its process is $release_pid
start_release() {
    (cd "$repo" && exec perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' scripts/release.sh \
        </dev/null >"$work/out.log" 2>&1) &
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
        "$data"/started "$data"/during "$data"/main-tests
    unset HOBO_SIGN_IDENTITY HOBO_RELEASE_UNTESTED
    rm -rf "$repo/.build"
}
# taken_back: on main as it was, the tag gone, nothing on origin but main as it was
taken_back() {
    [ "$(g branch --show-current)" = main ] && [ "$(g rev-parse HEAD)" = "$base" ] &&
        [ -z "$(g tag)" ] && [ -z "$(g status --porcelain)" ] &&
        [ "$(cat "$repo/ChangeLog.md")" = "$changelog" ] &&
        [ -z "$(git -C "$origin" tag)" ] && [ "$(git -C "$origin" rev-parse main)" = "$base" ]
}
said() { grep -qF -- "$1" "$work/out.log" || { cat "$work/out.log"; return 1; }; }

# --- a step that fails ---

reset
cat >"$data/make-test" <<'EOF'
{ echo "branch:$(git branch --show-current)"; git rev-parse main; git tag; git log -1 --format=%s; } >"$RELEASE_TEST_DATA/during"
exit 1
EOF
release
check "a step that fails ends the release with an error" [ $? = 1 ]
check "and it says the release was taken back" said "release: failed; v1.0.0 is deleted"
check "and takes the commit and the tag back, with main and ChangeLog.md as they were" taken_back
during() { [ "$(tr '\n' '|' <"$data/during")" = "branch:|$base|v1.0.0|Release 1.0.0|" ]; }
check "the steps run detached on the tagged Release commit, with main where it was" during

# --- no at the prompt ---

reset
echo 'mkdir -p .build/dist && touch .build/dist/hobo-1.0.0.tar.gz' >"$data/make-release-test"
release n
check "no at the prompt ends the release with an error" [ $? = 1 ]
check "and it says it was cancelled" said "release: cancelled; v1.0.0 is deleted"
check "and takes it back" taken_back

# --- what the runner found on main ---

# untouched: on main's commit with no tag, and no step run
untouched() { [ "$(g rev-parse HEAD)" = "$base" ] && [ -z "$(g tag)" ] && [ ! -e "$data/make.log" ]; }

reset
echo 1 >"$data/main-tests"
release y
check "a test that failed on main's commit stops the release" said "main's tests failed at this commit"
check "after it printed what the runner found there" said "main's tests at ${base:0:8}:"
check "having asked about main's commit" [ "$(cat "$data/ci.log")" = "status $base" ]
check "before anything" untouched

reset
echo 1 >"$data/main-tests"
export HOBO_RELEASE_UNTESTED=1
release n
check "HOBO_RELEASE_UNTESTED releases over a failure on main, with the release's own tests" \
    grep -q "^make integration-test " "$data/make.log"

for code in 2 3; do
    reset
    echo "$code" >"$data/main-tests"
    release n
    check "a commit with no result yet, or one GitHub couldn't give (status $code), is tested here" \
        grep -q "^make integration-test " "$data/make.log"
done

# --- signing and notarization ---

dev_id="Developer ID Application: Someone (BBBBBBBBBB)"
# nothing_done: it stopped before the release's commit, with no step run
nothing_done() { taken_back && [ ! -e "$data/make.log" ]; }
tarball_step() {
    echo 'mkdir -p .build/dist && touch .build/dist/hobo-1.0.0.tar.gz' >"$data/make-release-test"
}

reset
tarball_step
release n
check "every step is signed with the keychain's one Developer ID" \
    [ "$(cat "$data/make.log")" = "$(printf 'make %s HOBO_SIGN_IDENTITY=%s\n' test "$dev_id" integration-test "$dev_id" release-test "$dev_id")" ]
check "the notary credentials are checked first, and the tarball is notarized after the steps" \
    [ "$(cat "$data/notarize.log")" = "$(printf 'notarize check\nnotarize .build/dist/hobo-1.0.0.tar.gz')" ]

reset
tarball_step
touch "$data/notarize-fails-tarball"
release y
check "a notarization Apple doesn't accept ends the release with an error" [ $? = 1 ]
check "before the prompt" sh -c "! grep -q 'Publish 1.0.0' '$work/out.log'"
check "and it says the release was taken back" said "release: failed; v1.0.0 is deleted"
check "and takes it back" taken_back

reset
touch "$data/notarize-fails-check"
release y
check "notary credentials that don't work end the release with an error" [ $? = 1 ]
check "before anything" nothing_done

reset
printf '  1) B214007CA01CD582C5B72276D5DE9981E9C58157 "Apple Development: Someone (AAAAAAAAAA)"\n' >"$data/identities"
release y
check "no Developer ID in the keychain stops the release" said "no Developer ID Application identity in the keychain"
check "before anything" nothing_done

reset
printf '  1) AAAA "Developer ID Application: One (A)"\n  2) BBBB "Developer ID Application: Two (B)"\n' >"$data/identities"
release y
check "two Developer IDs in the keychain stop it, to be named" said "name one in HOBO_SIGN_IDENTITY"
check "before anything" nothing_done

reset
export HOBO_SIGN_IDENTITY=-
release y
check "an ad-hoc HOBO_SIGN_IDENTITY is refused" said "not ad hoc"
check "before anything" nothing_done

reset
export HOBO_SIGN_IDENTITY="Apple Development: Someone (AAAAAAAAAA)"
release y
check "a HOBO_SIGN_IDENTITY that isn't a Developer ID is refused" said "isn't a valid Developer ID Application identity"
check "before anything" nothing_done

reset
tarball_step
export HOBO_SIGN_IDENTITY=0ED052026A99D8D931B6C66768ABA83254070431
release n
check "a HOBO_SIGN_IDENTITY given by its SHA-1 is used as it is" \
    grep -qx "make test HOBO_SIGN_IDENTITY=0ED052026A99D8D931B6C66768ABA83254070431" "$data/make.log"

# --- Ctrl-C during a step ---

reset
cat >"$data/make-test" <<'EOF'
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
check "and the test VMs are stopped" grep -qx "$repo/.build/hobo/bin/hobo" "$data/stop-test-vms.log"
check "and it says it was interrupted" said "release: interrupted; v1.0.0 is deleted"
check "and takes it back" taken_back

# --- a second Ctrl-C, at a step that ignores the first ---

reset
cat >"$data/make-test" <<'EOF'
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
check "and it takes the release back" taken_back
kill -KILL "$step_pid" 2>/dev/null

# --- what a killed release left ---

# leftover: the state a release killed after its commit and tag leaves
leftover() {
    reset
    touch "$data/gh-fails"
    g checkout -q --detach
    printf '\n## 1.0.0\n' >>"$repo/ChangeLog.md"
    g commit -q -m "Release 1.0.0" -- ChangeLog.md
    g tag -a v1.0.0 -m "hobo 1.0.0"
}
still_left() { [ -z "$(g branch --show-current)" ] && [ "$(g tag)" = v1.0.0 ]; }
# restore: takes back by hand what a check left, and puts origin back
restore() {
    g tag -d v1.0.0 >/dev/null 2>&1
    g checkout -q -f main
    g remote set-url origin "$origin"
    git -C "$origin" tag -d v1.0.0 >/dev/null 2>&1
}

leftover
release y
check "the next release takes back an unpublished Release commit and its tag, at a yes" taken_back
check "and says so" said "release: taken back; on main"

leftover
release n
check "a no leaves them" still_left
check "and says so" said "release: left as it is"
restore

leftover
g push -q origin v1.0.0
release y
check "a tag that is on origin is left, as a release published in part" still_left
check "and it says to finish it by hand" said "v1.0.0 is on origin, so 1.0.0 was published in part"
restore

leftover
g remote set-url origin "$work/no-such-origin.git"
release y
check "a tag is left when origin can't be reached to ask whether it has it" still_left
check "and it says so" said "couldn't ask origin whether it has v1.0.0"
restore

leftover
echo more >"$repo/other"
release y
check "a leftover with other changes is left" still_left
check "and it says to check out main by hand" said "and has other changes: check out main by hand"
rm "$repo/other"
restore

echo
if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
