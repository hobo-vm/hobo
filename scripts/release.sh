#!/bin/bash
# Cut a release of the newest commit of origin's main. Run via `make release [VERSION=x.y.z]`;
# VERSION defaults to the next minor after the latest v* tag, or 0.1.0 when there is none.
#
# It runs no tests of its own: the runner that tests main (scripts/ci.sh) recorded what it found on
# that commit, and the release refuses unless its tests passed there. The release's own commit, on
# top of it, changes only ChangeLog.md. FULL_TEST=1 doesn't ask for the recorded result, and runs
# `make test`, `make integration-test` and `make build-test` here instead, on the build signed for
# the release.
#
# UNPUSHED=1 releases the newest commit of this repo's own main instead, for a fix that mustn't be
# public before the version that has it. Nothing is recorded for a commit that isn't on origin, so
# the tests run here, as with FULL_TEST=1. It refuses when origin's main has a commit that main here
# lacks, and when main here has none of its own. The commits become public with the release's tag,
# the first thing published.
#
# Everything happens in a clone of its own, ~/.hobo/release/checkout, deleted at the end. The
# checkout this is run from, its branches and its tags are left alone, so it may be on any branch,
# and worktrees can be made and branches merged meanwhile. Only this script itself is run from that
# checkout; the others it calls are the released commit's.
#
# Refuses while a closed todo has neither an entry in ChangeLog.md nor a line in ChangeLog-skip
# (scripts/changelog.sh check). Then ChangeLog.md's Unreleased section becomes the version's, in a
# commit of its own, and that commit is tagged v<version>, which is what gives the build its
# version (scripts/version.sh). `make release-test` then builds it signed with hobo's Developer ID,
# packages it, installs the formula with Homebrew from the local tarball, and boots a macOS and a
# Linux guest with the hobo that installed (scripts/guest-check.sh): the recorded tests ran on a
# development build, not signed as a release is. Last, Apple notarizes the tarball's binaries
# (scripts/notarize.sh). The identity is HOBO_SIGN_IDENTITY, or else the one Developer ID
# Application identity in the keychain; the notary service is signed in to with the App Store
# Connect API key that ASC_ENV describes (scripts/notarize.sh says where it lives). Both are checked
# before the build.
#
# If any of that fails, or you answer no at the prompt, the clone is deleted, and nothing has left
# this machine. Ctrl-C does the same at any point before publishing: it says so at once, stops the
# step that is running (SIGINT, then SIGKILL after 30 seconds or at a second Ctrl-C) and stops the
# VMs a killed test run left (scripts/stop-test-vms.sh). A run killed outright (SIGKILL) leaves its
# clone, which the next `make release` deletes.
#
# After you confirm, it publishes, in this order: the v<version> tag, a GitHub release with the
# tarball and the version's section of ChangeLog.md as its notes, the formula in the tap, and last
# the release's commit to `main`, merged with whatever main got meanwhile. If one fails or you press
# Ctrl-C, it says what is left to do by hand, and keeps the clone for that; the next release refuses
# until the clone is deleted. It then installs the release as a user would (`brew install
# hobo-vm/tap/hobo`, replacing any hobo Homebrew had) and checks that its `hobo --version` prints
# the version. Between the two, it publishes the docs site, hobo.gsquared.app, from the release's
# commit (scripts/site.sh deploy), so the site describes the hobo people install; the release
# stands whether or not that works. The install is scripts/install-release.sh, so it also takes out
# a `make install` build under PREFIX, and this Mac runs what was just published.
set -euo pipefail

REPO="hobo-vm/hobo"
TAP="hobo-vm/homebrew-tap"
# The tap as brew names it.
TAP_NAME="hobo-vm/tap"
DIST=".build/dist"
RELEASE_DIR="${HOBO_HOME:-$HOME/.hobo}/release"
CHECKOUT="$RELEASE_DIR/checkout"

die() { echo "release: $*" >&2; exit 1; }

# The step that is running (run_step), a process group of its own, so that an interrupt can stop
# it, and what it is called in messages.
STEP_PID=""
STEP_NAME=""
# Set by an interrupt that arrives while a step runs: run_step then stops the step and ends
# the release, outside the trap's handler. /bin/bash (3.2) runs no INT trap while it is in one,
# so a step stopped from the handler couldn't be killed with a second Ctrl-C.
INTERRUPTED=""

# Runs a long step (make test, make integration-test, make build-test, make release-test) in a
# process group of its own and waits for it. Bash runs a trap only once a foreground command has exited, so a step that
# doesn't stop at Ctrl-C would hold the trap back with nothing said; a `wait` is interrupted at
# once. The step gets back the default SIGINT that an asynchronous command starts without; in a
# group of its own, the terminal's Ctrl-C doesn't reach it, and stop_step sends it one instead.
run_step() {
    STEP_NAME="$*"
    perl -e '$SIG{INT} = $SIG{QUIT} = "DEFAULT"; setpgrp(0, 0); exec @ARGV or die "release: $ARGV[0]: $!\n"' "$@" &
    STEP_PID=$!
    local status=0
    wait "$STEP_PID" || status=$?
    [ -z "$INTERRUPTED" ] || give_up "interrupted"
    STEP_PID=""
    # Again, for an interrupt that came after the check above and before the step was forgotten.
    [ -z "$INTERRUPTED" ] || give_up "interrupted"
    return "$status"
}

# Stops the running step, if any: SIGINT to its group, then SIGKILL after 30 seconds or at a second
# Ctrl-C, then SIGKILL to whatever of the group is left. A test run killed that way can't stop its
# VMs, so they are stopped here.
stop_step() {
    [ -n "$STEP_PID" ] || return 0
    echo "release: stopping ${STEP_NAME} (Ctrl-C again kills it)…" >&2
    kill -INT -- "-${STEP_PID}" 2> /dev/null
    # One process, so that killing it leaves nothing that could signal the group's ID later;
    # killed with SIGKILL, since it inherits the TERM that give_up ignores.
    perl -e 'sleep 30; kill "KILL", -$ARGV[0]' "$STEP_PID" &
    local timer=$!
    trap 'kill -KILL -- "-${STEP_PID}" 2> /dev/null' INT
    # A `wait` that a signal interrupts returns before the step has ended; one that reaps it ends
    # the loop.
    while kill -0 "$STEP_PID" 2> /dev/null; do
        wait "$STEP_PID" 2> /dev/null
    done
    trap '' INT
    kill -KILL "$timer" 2> /dev/null
    # Reaped here, with nowhere to say so: the shell would report the kill on the terminal.
    wait "$timer" 2> /dev/null
    kill -KILL -- "-${STEP_PID}" 2> /dev/null
    scripts/stop-test-vms.sh "$PWD/.build/hobo/bin/hobo"
}

# Deletes the clone, unless a release got as far as publishing from it.
KEEP_CHECKOUT=""
remove_checkout() {
    trap '' INT HUP TERM
    [ -z "$KEEP_CHECKOUT" ] || return 0
    # By its path alone: the worktree this was run from may have been removed meanwhile.
    rm -rf "$RELEASE_DIR"
}

# Ends a release that has published nothing: stops the running step, and leaves the clone to
# remove_checkout. Runs to the end whatever fails, and further Ctrl-Cs don't cut it short: one more
# stops the step at once (stop_step).
give_up() {
    trap - ERR
    trap '' INT HUP TERM
    set +e
    stop_step
    echo "release: $1; nothing was published, and this checkout is as it was" >&2
    exit 1
}
interrupted() {
    trap '' INT HUP TERM
    # After a HUP, writing to the closed terminal fails, and under -e that would end the script here.
    set +e
    echo >&2
    echo "release: interrupted" >&2
    if [ -n "$STEP_PID" ]; then
        INTERRUPTED=1
        return 0
    fi
    give_up "interrupted"
}

SOURCE=$(git rev-parse --show-toplevel)
origin=$(git remote get-url origin) || die "no origin here to release from"

# One release at a time, and what an earlier one left: a clone from a run that was killed goes, and
# one that a release was published from in part stays until someone has finished that by hand.
mkdir -p "$(dirname "$RELEASE_DIR")"
if ! mkdir "$RELEASE_DIR" 2> /dev/null; then
    [ ! -e "$RELEASE_DIR/publishing" ] ||
        die "$(cat "$RELEASE_DIR/publishing") was published in part, from ${CHECKOUT}: finish it by hand, then delete ${RELEASE_DIR}"
    pid=$(cat "$RELEASE_DIR/pid" 2> /dev/null || true)
    # By its command too: after a restart, another process may have the ID of the release that died.
    [ -z "$pid" ] || ! ps -o command= -p "$pid" 2> /dev/null | grep -F release.sh > /dev/null ||
        die "another release is running (process ${pid}, in ${RELEASE_DIR})"
    rm -rf "$RELEASE_DIR"
    mkdir "$RELEASE_DIR"
fi
trap remove_checkout EXIT
trap 'give_up "failed"' ERR
trap interrupted INT HUP TERM
echo $$ > "$RELEASE_DIR/pid"

# From origin, so it has main and the tags as published and none of this repo's own; the objects
# this repo has are borrowed rather than downloaded again.
git clone -q --branch main --reference "$(git rev-parse --path-format=absolute --git-common-dir)" "$origin" "$CHECKOUT"
# The settings a commit and scripts/changelog.sh go by, when this repo has its own.
for key in user.name user.email todo.tracker; do
    value=$(git config --get "$key" || true)
    [ -z "$value" ] || git -C "$CHECKOUT" config "$key" "$value"
done
# The clone has no todos of its own: scripts/changelog.sh and ci.sh read those of the main checkout
# this is run from, or from a worktree of, synced first. (bd goes by BEADS_DIR.)
if [ "$(git config --get todo.tracker || true)" != github ]; then
    BEADS_DIR="$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")/.beads"
    [ -d "$BEADS_DIR" ] || die "no todos in ${BEADS_DIR}: set up Beads in the main checkout first (CONTRIBUTING.md, Issues and todos)"
    export BEADS_DIR
    # With no remote, bd's pull succeeds having synced nothing.
    [ -n "$(bd dolt remote list | awk '$1 == "origin"')" ] ||
        die "the todos in ${BEADS_DIR} have no remote to sync with: set one up first (CONTRIBUTING.md, Issues and todos)"
    bd dolt pull > /dev/null || die "couldn't sync the todos, to see that each closed one is in the changelog"
fi
cd "$CHECKOUT"
BASE=$(git rev-parse HEAD)
# Counted in the clone: it has the commits of both, and this repo may not have origin's newest.
here=$(git -C "$SOURCE" rev-parse -q --verify refs/heads/main || echo "$BASE")
unpushed=$(git rev-list --count "${BASE}..${here}")
FROM="origin's main"
if [ -n "${UNPUSHED:-}" ]; then
    git merge-base --is-ancestor "$BASE" "$here" ||
        die "origin's main has commits that main here doesn't: pull them into it, then try again"
    # Also when there is no main here. The fix is then somewhere else, and wouldn't be released.
    [ "$unpushed" != 0 ] ||
        die "there is no main here with commits that origin's main doesn't have: commit the fix to main, or release origin's main without UNPUSHED"
    git merge -q --ff-only "$here"
    BASE=$here
    FROM="main here (${unpushed} commit(s) ahead of origin's)"
    FULL_TEST=1
elif [ "$unpushed" != 0 ]; then
    echo "release: main here has ${unpushed} commit(s) that origin's main doesn't: they won't be in this release (UNPUSHED=1 releases them)" >&2
fi

PREV_TAG=$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)
if [ -z "${VERSION:-}" ]; then
    if [ -z "$PREV_TAG" ]; then
        VERSION="0.1.0"
    else
        IFS=. read -r major minor _ <<< "${PREV_TAG#v}"
        VERSION="${major}.$((minor + 1)).0"
    fi
fi
TAG="v${VERSION}"
TARBALL="${DIST}/hobo-${VERSION}.tar.gz"

[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "VERSION must be x.y.z, got '$VERSION'"
! git rev-parse -q --verify "refs/tags/${TAG}" > /dev/null || die "${TAG} already exists"
[ -z "$PREV_TAG" ] || [ -n "$(git rev-list "${PREV_TAG}..HEAD")" ] || die "nothing to release since ${PREV_TAG}"

# What publishing needs, checked before the build rather than after it.
command -v gh > /dev/null || die "gh not found"
command -v brew > /dev/null || die "brew not found"
[ "$(gh repo view "$REPO" --json visibility --jq .visibility)" = "PUBLIC" ] \
    || die "${REPO} isn't public, so Homebrew couldn't download the release"
# The permissions that can push are named, so that a gh that fails (no tap, not signed in) and
# prints nothing doesn't pass.
case "$(gh repo view "$TAP" --json viewerPermission --jq .viewerPermission)" in
    ADMIN | MAINTAIN | WRITE) ;;
    *) die "no push access to ${TAP}" ;;
esac
# A release is signed with a Developer ID, never ad hoc, and notarized: the identity is this Mac's
# keychain's, the notary credentials are ASC_ENV's key, and every make below signs with the identity.
identities=$(security find-identity -v -p codesigning)
if [ -z "${HOBO_SIGN_IDENTITY:-}" ]; then
    developer_ids=$(sed -n 's/^ *[0-9]*) [0-9A-F]* "\(Developer ID Application: .*\)"$/\1/p' <<< "$identities")
    case $(grep -c . <<< "$developer_ids") in
        0) die "no Developer ID Application identity in the keychain to sign the release with" ;;
        1) HOBO_SIGN_IDENTITY=$developer_ids ;;
        *) die "several Developer ID Application identities in the keychain: name one in HOBO_SIGN_IDENTITY" ;;
    esac
fi
[ "$HOBO_SIGN_IDENTITY" != "-" ] || die "a release is signed with a Developer ID, not ad hoc"
# By its name or its SHA-1, as codesign takes it.
grep -F -e "\"${HOBO_SIGN_IDENTITY}\"" -e " ${HOBO_SIGN_IDENTITY} " <<< "$identities" | grep -qF '"Developer ID Application: ' \
    || die "HOBO_SIGN_IDENTITY '${HOBO_SIGN_IDENTITY}' isn't a valid Developer ID Application identity in the keychain"
export HOBO_SIGN_IDENTITY
scripts/notarize.sh check
# What the runner that tests main found on this commit.
if [ -z "${FULL_TEST:-}" ]; then
    main_tests=0
    scripts/ci.sh status "$BASE" >&2 || main_tests=$?
    case "$main_tests" in
        0) ;;
        1) die "main's tests failed at ${BASE:0:8}: fix what the lines above name, or run the tests here with make release FULL_TEST=1" ;;
        2) die "main's tests haven't passed at ${BASE:0:8} yet: try again once the Mac that tests main has run them (make ci-install sets one up), or run them here with make release FULL_TEST=1" ;;
        *) die "couldn't find out whether main's tests passed at ${BASE:0:8}: try again, or run them here with make release FULL_TEST=1" ;;
    esac
fi

scripts/changelog.sh check >&2 \
    || die "give each of those an entry under Unreleased in ChangeLog.md, or a line in ChangeLog-skip if it changed nothing a user would notice"

echo "Releasing ${VERSION}${PREV_TAG:+ (previous: ${PREV_TAG#v})} from ${FROM} at ${BASE:0:8}, signed by ${HOBO_SIGN_IDENTITY}…"

# Unreleased becomes this version's section, in a commit that is tagged, so the release's own
# checkout has its changelog. The builds that follow take their version from the tag.
scripts/changelog.sh release "$VERSION"
git commit -q -m "Release ${VERSION}" -- ChangeLog.md
git tag -a "$TAG" -m "hobo ${VERSION}"

if [ -n "${FULL_TEST:-}" ]; then
    run_step make test
    run_step make integration-test
    run_step make build-test
fi
run_step make release-test
# package.sh names the tarball after the version the binary reports, so this is also the check
# that the build took its version from the tag.
[ -f "$TARBALL" ] || give_up "no ${TARBALL}"
run_step scripts/notarize.sh "$TARBALL"

NOTES="${DIST}/notes.md"
scripts/changelog.sh notes "$VERSION" > "$NOTES"

echo
echo "hobo ${VERSION}"
sed 's/^/  /' "$NOTES"
echo "  tarball  ${TARBALL}"
echo "  sha256   $(shasum -a 256 "$TARBALL" | cut -d ' ' -f 1)"
echo "  commit   $(git log -1 --format='%h %s' "$BASE")"
read -r -p "Publish ${VERSION}? [y/N] " answer || true
if [ "$answer" != "y" ] && [ "$answer" != "Y" ]; then
    give_up "cancelled"
fi

# From here each step is public and isn't undone: a failure says what is left to do by hand, in
# the clone, which stays for it.
trap - ERR INT HUP TERM
KEEP_CHECKOUT=1
echo "$VERSION" > "$RELEASE_DIR/publishing"
left_main="git pull --no-rebase origin main; git push origin HEAD:main"
left="git push origin ${TAG}; gh release create; ${TAP}'s Formula/hobo.rb; ${left_main}"
still_to_do() { echo "release: $1 while publishing. Still to do, in ${CHECKOUT}: ${left}. Then delete ${RELEASE_DIR}" >&2; }
trap 'still_to_do failed' ERR
# A Ctrl-C too says what is left, the step it cut short included: that one may have gone through.
trap 'trap "" INT HUP TERM; trap - ERR; still_to_do interrupted; exit 1' INT HUP TERM

git push -q origin "$TAG"
left="gh release create; ${TAP}'s Formula/hobo.rb; ${left_main}"

gh release create "$TAG" "$TARBALL" --repo "$REPO" --verify-tag --title "hobo ${VERSION}" --notes-file "$NOTES"
left="${TAP}'s Formula/hobo.rb (from ${DIST}/hobo.rb); ${left_main}"

rm -rf .build/dist/tap
gh repo clone "$TAP" "$DIST/tap" -- -q
mkdir -p "$DIST/tap/Formula"
cp "$DIST/hobo.rb" "$DIST/tap/Formula/hobo.rb"
git -C "$DIST/tap" add Formula/hobo.rb
git -C "$DIST/tap" commit -q -m "hobo ${VERSION}"
# gh cloned it over HTTPS, so the push uses gh's credentials: git has none of its own for
# github.com when the checkout it runs from pushes over SSH, and would stop to ask for a username.
git -C "$DIST/tap" -c credential.helper= -c credential.helper='!gh auth git-credential' push -q origin HEAD
left="${left_main}"

# main may have moved since the clone: the release's commit is merged with what it got. Both change
# ChangeLog.md at most, which merges by itself (.gitattributes). Again if it moves in between.
for attempt in 1 2 3; do
    git fetch -q origin main
    git merge -q --no-edit -m "Merge main into Release ${VERSION}" origin/main
    if git push -q origin HEAD:main; then break; fi
    [ "$attempt" -lt 3 ] || false
done
# Out: nothing is left that needs the clone.
trap - INT HUP TERM
KEEP_CHECKOUT=""
rm -f "$RELEASE_DIR/publishing"
# The site and the install are the release's, not the merge's.
git checkout -q --detach "$TAG"

# The docs site follows the release, so it describes the hobo people install. The release is out
# whether or not this works.
scripts/site.sh deploy ||
    echo "release: ${VERSION} is published, but the docs site was not; run: make site-deploy" >&2
left="make install-release; check that hobo --version prints ${VERSION}"

# The install a user gets, from the published tap and the release's tarball, in place of the hobo
# that was here: a make install build, or the one make release-test installed from its local tap.
trap 'echo "release: ${VERSION} is published, but installing it here failed. Still to do: ${left}" >&2' ERR
scripts/install-release.sh
# Homebrew's hobo by path: another hobo may come first on PATH.
installed=$("$(brew --prefix)/bin/hobo" --version)
if [ "$installed" != "$VERSION" ]; then
    trap - ERR
    die "${VERSION} is published, but the hobo that brew install ${TAP_NAME}/hobo installed reports '${installed}'"
fi

echo "Released ${VERSION}: https://github.com/${REPO}/releases/tag/${TAG}"
echo "brew install ${TAP_NAME}/hobo installs it: hobo --version prints ${installed}"
echo "It is on origin's main: git pull brings its commit to yours"
