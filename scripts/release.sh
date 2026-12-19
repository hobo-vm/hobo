#!/bin/bash
# Cut a release. Run via `make release [VERSION=x.y.z]`; VERSION defaults to the next minor after
# the latest v* tag, or 0.1.0 when there is none.
#
# Refuses while a closed issue has neither an entry in ChangeLog.md nor a line in ChangeLog-skip
# (scripts/changelog.sh check). Then ChangeLog.md's Unreleased section becomes the version's, in a
# commit of its own, and that commit is tagged v<version>, which is what gives the build its
# version (scripts/version.sh). The commit is made on a detached HEAD, so `main` doesn't move until
# the release is published, and a worktree made from `main` during the tests isn't based on it.
# Then it runs the unit tests, the integration tests, and a Homebrew install of the formula from
# the local tarball (`make release-test`), all on builds signed with hobo's Developer ID, and has
# Apple notarize the tarball's binaries (scripts/notarize.sh). Before those tests it reads what the
# runner that tests main found on this commit (scripts/ci.sh status), and refuses when one of its
# tests failed there, unless HOBO_RELEASE_UNTESTED is set; a commit the runner hasn't finished
# with is released on the strength of the tests here. The identity is HOBO_SIGN_IDENTITY,
# or else the one Developer ID Application identity in the keychain; the notary service is signed
# in to with the App Store Connect API key that ASC_ENV describes (scripts/notarize.sh says where
# it lives). Both are checked before the tests. If any of that fails, or you answer no at the
# prompt, the tag and the commit are deleted, `main` is checked out again with ChangeLog.md as it
# was, and nothing has left this machine.
#
# Ctrl-C does the same at any point before publishing: it says so at once, stops the step that is
# running (SIGINT, then SIGKILL after 30 seconds or at a second Ctrl-C), stops the VMs a killed
# test run left (scripts/stop-test-vms.sh), and takes the tag and the commit back. A run killed
# outright (SIGKILL) can't do that, so the next `make release` finds what it left, a detached HEAD
# on an unpublished `Release x.y.z` commit and its tag, and offers to take them back.
#
# After you confirm, it publishes, in this order: the v<version> tag, a GitHub release with the
# tarball and the version's section of ChangeLog.md as its notes, the formula in the tap, and last `main`, so that docs on main that tell people to
# `brew install` go live only once that works. It then installs the release as a user would
# (`brew install hobo-vm/tap/hobo`, replacing any hobo Homebrew had) and checks that its
# `hobo --version` prints the version. Between the two, it publishes the docs site,
# hobo.gsquared.app, from the release's commit (scripts/site.sh deploy), so the site describes the
# hobo people install; the release stands whether or not that works. The install is
# scripts/install-release.sh, so it also takes out a `make install` build under PREFIX, and this
# Mac runs what was just published.
set -euo pipefail

REPO="hobo-vm/hobo"
TAP="hobo-vm/homebrew-tap"
# The tap as brew names it.
TAP_NAME="hobo-vm/tap"
DIST=".build/dist"

die() { echo "release: $*" >&2; exit 1; }

# What a release that was killed before it could take itself back leaves: this checkout detached
# at main's commit or at a `Release x.y.z` commit on main's history, with ChangeLog.md possibly
# changed and nothing else, and the commit's tag, if it got that far, only on this machine. Offers
# to take that back; no answer leaves it and stops.
take_back_leftover() {
    [ -z "$(git branch --show-current)" ] || return 0
    local head subject version="" tag="" what on_origin=0
    head=$(git rev-parse HEAD)
    subject=$(git log -1 --format=%s HEAD)
    if [ "$head" = "$(git rev-parse main)" ]; then
        what="this checkout is detached at main's commit"
    elif [[ "$subject" =~ ^Release\ ([0-9]+\.[0-9]+\.[0-9]+)$ ]] \
        && git merge-base --is-ancestor HEAD^ main; then
        version=${BASH_REMATCH[1]}
        what="this checkout is detached at an unpublished commit 'Release ${version}'"
        if [ "$(git rev-parse -q --verify "refs/tags/v${version}^{commit}" || true)" = "$head" ]; then
            tag="v${version}"
            # 2 is "no such ref"; any other failure (offline) says nothing about origin.
            git ls-remote --exit-code origin "refs/tags/${tag}" > /dev/null || on_origin=$?
            case "$on_origin" in
                0) die "${tag} is on origin, so ${version} was published in part: finish it by hand" ;;
                2) ;;
                *) die "couldn't ask origin whether it has ${tag}" ;;
            esac
            what+=", tagged ${tag} on this machine only"
        fi
    else
        return 0
    fi
    [ -z "$(git status --porcelain | grep -vE '^.. ChangeLog\.md(\.new)?$')" ] \
        || die "${what}, and has other changes: check out main by hand"
    echo "release: ${what}: an interrupted release left it." >&2
    read -r -p "Take it back (${tag:+delete ${tag}, }check out main as it was)? [y/N] " answer
    [ "$answer" = "y" ] || [ "$answer" = "Y" ] || die "left as it is"
    [ -z "$tag" ] || git tag -d "$tag" > /dev/null
    rm -f ChangeLog.md.new
    git checkout -q -f main
    echo "release: taken back; on main at $(git rev-parse --short HEAD)" >&2
}
take_back_leftover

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
[ -n "$(git branch --show-current)" ] || die "this checkout is detached at $(git rev-parse --short HEAD): check out main"
[ "$(git branch --show-current)" = "main" ] || die "release from main, not $(git branch --show-current)"
! git rev-parse -q --verify "refs/tags/${TAG}" > /dev/null || die "${TAG} already exists"
[ -z "$PREV_TAG" ] || [ -n "$(git rev-list "${PREV_TAG}..HEAD")" ] || die "nothing to release since ${PREV_TAG}"
[ -z "$(git status --porcelain)" ] || die "working tree isn't clean"

# What publishing needs, checked before the tests rather than after them.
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
git fetch -q origin main
[ -z "$(git rev-list HEAD..origin/main)" ] || die "origin/main has commits this checkout doesn't: pull first"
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
# What the runner that tests main found on this commit: a failure it already knows of would fail
# here too, an hour from now. Its other answers (not tested yet, GitHub not reached) leave it to
# the tests below.
main_tests=0
scripts/ci.sh status "$(git rev-parse HEAD)" >&2 || main_tests=$?
if [ "$main_tests" -eq 1 ] && [ -z "${HOBO_RELEASE_UNTESTED:-}" ]; then
    die "main's tests failed at this commit: fix what the lines above name, or set HOBO_RELEASE_UNTESTED=1 to release anyway"
fi

echo "Releasing ${VERSION}${PREV_TAG:+ (previous: ${PREV_TAG#v})}, signed by ${HOBO_SIGN_IDENTITY}…"

scripts/changelog.sh check >&2 \
    || die "give each of those an entry under Unreleased in ChangeLog.md, or a line in ChangeLog-skip if it changed nothing a user would notice"

# The step that is running (run_step), a process group of its own, so that an interrupt can stop
# it, and what it is called in messages.
STEP_PID=""
STEP_NAME=""
# Set by an interrupt that arrives while a step runs: run_step then stops the step and takes the
# release back, outside the trap's handler. /bin/bash (3.2) runs no INT trap while it is in one,
# so a step stopped from the handler couldn't be killed with a second Ctrl-C.
INTERRUPTED=""

# Runs a long step (make test, make integration-test, make release-test) in a process group of its
# own and waits for it. Bash runs a trap only once a foreground command has exited, so a step that
# doesn't stop at Ctrl-C would hold the trap back with nothing said; a `wait` is interrupted at
# once. The step gets back the default SIGINT that an asynchronous command starts without; in a
# group of its own, the terminal's Ctrl-C doesn't reach it, and stop_step sends it one instead.
run_step() {
    STEP_NAME="$*"
    perl -e '$SIG{INT} = $SIG{QUIT} = "DEFAULT"; setpgrp(0, 0); exec @ARGV or die "release: $ARGV[0]: $!\n"' "$@" &
    STEP_PID=$!
    local status=0
    wait "$STEP_PID" || status=$?
    [ -z "$INTERRUPTED" ] || undo_release "interrupted"
    STEP_PID=""
    # Again, for an interrupt that came after the check above and before the step was forgotten.
    [ -z "$INTERRUPTED" ] || undo_release "interrupted"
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
    # killed with SIGKILL, since it inherits the TERM that undo_release ignores.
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

# Takes back the changelog's commit and the tag, whichever of them were made, and checks main out
# again. Runs to the end whatever fails, and further Ctrl-Cs don't cut it short: one more stops
# the step at once (stop_step).
undo_release() {
    trap - ERR
    trap '' INT HUP TERM
    set +e
    stop_step
    local head
    head=$(git rev-parse HEAD)
    if [ "$(git rev-parse -q --verify "refs/tags/${TAG}^{commit}")" = "$head" ] && [ "$head" != "$BASE" ]; then
        git tag -d "$TAG" > /dev/null
    fi
    rm -f ChangeLog.md.new
    if [ -z "$(git branch --show-current)" ]; then
        git restore --source=main --staged --worktree ChangeLog.md
        git checkout -q main
    fi
    echo "release: $1; ${TAG} is deleted, main and ChangeLog.md are as they were, and nothing was published" >&2
    exit 1
}
interrupted() {
    trap '' INT HUP TERM
    # After a HUP, writing to the closed terminal fails, and under -e that would end the script here.
    set +e
    echo >&2
    echo "release: interrupted; taking back ${TAG}" >&2
    if [ -n "$STEP_PID" ]; then
        INTERRUPTED=1
        return 0
    fi
    undo_release "interrupted"
}
BASE=$(git rev-parse HEAD)
trap 'undo_release "failed"' ERR
# Ctrl-C too, and a closed terminal, so an interrupted run doesn't leave the commit or the tag
# behind.
trap interrupted INT HUP TERM

# Unreleased becomes this version's section, in a commit off main: main moves only when the
# release is published. The tag is on that commit, so the release's own checkout has its
# changelog.
git checkout -q --detach
scripts/changelog.sh release "$VERSION"
git commit -q -m "Release ${VERSION}" -- ChangeLog.md
# Local until the push below. The builds that follow take their version from it.
git tag -a "$TAG" -m "hobo ${VERSION}"

run_step make test
run_step make integration-test
run_step make release-test
# package.sh names the tarball after the version the binary reports, so this is also the check
# that the build took its version from the tag.
[ -f "$TARBALL" ] || undo_release "no ${TARBALL}"
run_step scripts/notarize.sh "$TARBALL"
# Checked again: the tests run long enough for someone to push, and the push of main comes last,
# after the tag and the release are public.
git fetch -q origin main
[ -z "$(git rev-list HEAD..origin/main)" ] || undo_release "origin/main got new commits during the tests"

NOTES="${DIST}/notes.md"
scripts/changelog.sh notes "$VERSION" > "$NOTES"

echo
echo "hobo ${VERSION}"
sed 's/^/  /' "$NOTES"
echo "  tarball  ${TARBALL}"
echo "  sha256   $(shasum -a 256 "$TARBALL" | cut -d ' ' -f 1)"
echo "  commits that go to origin/main:"
git log --format='    %h %s' origin/main..HEAD
read -r -p "Publish ${VERSION}? [y/N] " answer
if [ "$answer" != "y" ] && [ "$answer" != "Y" ]; then
    undo_release "cancelled"
fi

# From here each step is public and isn't undone: a failure says what is left to do by hand.
trap - ERR INT HUP TERM
# The last of it: main on origin, then this checkout's main, move to the release's commit.
left_main="git push origin ${TAG}^{}:main; git checkout main; git merge --ff-only ${TAG}"
left="git push origin ${TAG}; gh release create; ${TAP}'s Formula/hobo.rb; ${left_main}"
trap 'echo "release: failed while publishing. Still to do: ${left}" >&2' ERR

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

git push -q origin HEAD:main
left="git checkout main; git merge --ff-only ${TAG}"
# main catches up with the release's commit, which it is now on origin too.
git checkout -q main
git merge -q --ff-only "$TAG"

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
