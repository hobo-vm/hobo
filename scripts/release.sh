#!/bin/bash
# Cut a release of main. Run via `make release`, which takes no options: what there is to choose, it
# asks before it builds anything, and Enter takes the answer in capitals or in brackets.
#
#   - The nightly tests (scripts/ci.sh), when they are running on this Mac: stop them or not.
#   - Commits on this repo's main that origin's lacks: push and release them, release them but keep
#     them private until the release's tag makes them public, or leave them out. When origin's main
#     has commits that this repo's lacks too, and they are all earlier releases' own: merge them
#     into main here first, or not.
#   - The version: the next minor after the latest v* tag, or 0.1.0 when there is none.
#   - The VM tests and the OS builds, each unless the nightly saw them pass on this very commit:
#     run them here first or not. Beside each question is the last commit that passed them, what
#     failed since, and the risk of skipping them as Claude judges it from what changed since
#     (scripts/release-risk.sh). Enter skips them when the risk is low, and otherwise runs them, as
#     it does when the risk couldn't be assessed.
#
# `make test` and `make release-test` always run.
#
# Everything happens in a clone of its own, ~/.hobo/release/checkout, deleted at the end. The
# checkout this is run from, its branches and its tags are left alone, but for main as below, so
# it may be on any branch, and worktrees can be made and branches merged meanwhile. This script is
# run from that checkout, and so are the two that help it ask; the others it calls are the released
# commit's.
#
# This repo's main changes at two points alone, and only by a merge of origin's main into it
# (sync_main): at the start, if you say so, and once the release is out, so that the next release
# finds its commit here. Without that, the two mains would part at every release: the release's
# commit on origin's, and what is merged next on this one.
#
# Refuses while a closed todo has neither an entry in ChangeLog.md nor a line in ChangeLog-skip
# (scripts/changelog.sh check). Then ChangeLog.md's Unreleased section becomes the version's, in a
# commit of its own, and that commit is tagged v<version>, which is what gives the build its
# version (scripts/version.sh). `make release-test` then builds it signed with hobo's Developer ID,
# packages it, installs the formula with Homebrew from the local tarball, and boots a macOS and a
# Linux guest with the hobo that installed (scripts/guest-check.sh): the nightly tests run on a
# development build, not signed as a release is. Last, Apple notarizes the tarball's binaries
# (scripts/notarize.sh). The identity is HOBO_SIGN_IDENTITY, or else the one Developer ID
# Application identity in the keychain; the notary service is signed in to with the App Store
# Connect API key that ASC_ENV describes (scripts/notarize.sh says where it lives). Both are checked
# before the build.
#
# If any of that fails, or you answer no at the prompt, the clone is deleted, and nothing has left
# this machine but the commits you chose to push. Ctrl-C does the same at any point before publishing: it says so at once, stops the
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
# a `make install` build under PREFIX, and this Mac runs what was just published. Last, it merges
# origin's main, which has the release's commit, into main here. When it can't (main isn't checked
# out, its checkout has uncommitted changes, or the two don't merge by themselves), it changes
# nothing and prints the command that does it; the release is out either way.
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
# What to say of the commits pushed for this release, once they are.
PUSHED=""
# What to say of origin's main, once it is merged into main here before a release.
MERGED=""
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
    echo "release: $1; nothing was published, and this checkout is as it was${MERGED:+, but for ${MERGED}}${PUSHED:+. ${PUSHED}}" >&2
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

# ask QUESTION: reads $ANSWER. An input that ends gives no answer, which must not pass for Enter.
# What was typed before the question, during the long wait that some follow, is dropped.
ask() {
    [ ! -t 0 ] || perl -MPOSIX -e 'tcflush(0, TCIFLUSH)' || true
    printf '%s ' "$1"
    read -r ANSWER || { echo; give_up "no answer"; }
}
# yes QUESTION DEFAULT: whether the answer is yes; Enter is DEFAULT, y or n.
yes() {
    local choices="[y/N]"
    [ "$2" = n ] || choices="[Y/n]"
    while :; do
        ask "$1 $choices"
        case "${ANSWER:-$2}" in
            y | Y | yes) return 0 ;;
            n | N | no) return 1 ;;
        esac
    done
}

# What brings origin's main to main here by hand. Never a plain `git pull`: where pull is set to
# rebase, it would rewrite the commits merged here that aren't pushed yet.
PULL="git pull --no-rebase origin main"
# sync_main COMMIT: merges origin's main, as far as COMMIT, into this repo's main, in the checkout
# that has main checked out. It changes nothing when it can't, and fails with the reason in
# $SYNC_WHY, and in $SYNC_HOW what to do by hand. Nothing in it ends the release.
sync_main() {
    local commit=$1 checkout
    SYNC_HOW="with main checked out: ${PULL}"
    # By the repo and not the checkout this was run from, which may have been removed meanwhile.
    checkout=$(git --git-dir="$GIT_COMMON" worktree list --porcelain 2> /dev/null |
        awk '/^worktree / { path = substr($0, 10) } $0 == "branch refs/heads/main" && !found++ { print path }') || checkout=""
    if [ -z "$checkout" ] || [ ! -d "$checkout" ]; then
        SYNC_WHY="main isn't checked out"
        return 1
    fi
    SYNC_HOW="in ${checkout}: ${PULL}"
    # A merge of its own there would be ended by the `merge --abort` below.
    if [ -n "$(git -C "$checkout" status --porcelain --untracked-files=no 2>&1)" ] ||
        git -C "$checkout" rev-parse -q --verify MERGE_HEAD > /dev/null 2>&1; then
        SYNC_WHY="${checkout} has uncommitted changes"
        return 1
    fi
    if ! git -C "$checkout" fetch -q origin main 2> /dev/null ||
        ! git -C "$checkout" cat-file -e "${commit}^{commit}" 2> /dev/null; then
        SYNC_WHY="couldn't fetch origin's main"
        return 1
    fi
    # --ff whatever merge.ff says: "only" would refuse two mains that have parted, and "false" would
    # give main here a commit of its own after every release.
    if ! git -C "$checkout" merge -q --ff --no-edit -m "Merge origin's main into main" "$commit" > /dev/null 2>&1; then
        git -C "$checkout" merge --abort 2> /dev/null || true
        SYNC_WHY="it doesn't merge into main by itself"
        return 1
    fi
}

SOURCE=$(git rev-parse --show-toplevel)
GIT_COMMON=$(git rev-parse --path-format=absolute --git-common-dir)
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
git clone -q --branch main --reference "$GIT_COMMON" "$origin" "$CHECKOUT"
# The settings a commit and scripts/changelog.sh go by, when this repo has its own.
for key in user.name user.email todo.tracker; do
    value=$(git config --get "$key" || true)
    [ -z "$value" ] || git -C "$CHECKOUT" config "$key" "$value"
done
# The clone has no todos of its own: scripts/changelog.sh and ci.sh read those of the main checkout
# this is run from, or from a worktree of, synced first. (bd goes by BEADS_DIR.)
if [ "$(git config --get todo.tracker || true)" != github ]; then
    BEADS_DIR="$(dirname "$GIT_COMMON")/.beads"
    [ -d "$BEADS_DIR" ] || die "no todos in ${BEADS_DIR}: set up Beads in the main checkout first (CONTRIBUTING.md, Issues and todos)"
    export BEADS_DIR
    # With no remote, bd's pull succeeds having synced nothing.
    [ -n "$(bd dolt remote list | awk '$1 == "origin"')" ] ||
        die "the todos in ${BEADS_DIR} have no remote to sync with: set one up first (CONTRIBUTING.md, Issues and todos)"
    bd dolt pull > /dev/null || die "couldn't sync the todos, to see that each closed one is in the changelog"
fi
cd "$CHECKOUT"
BASE=$(git rev-parse HEAD)
# This release's process is on record by now, and no run of the tests starts while it is.
if running=$("$SOURCE/scripts/ci.sh" running); then
    echo "This Mac is running ${running}."
    echo "They compete with the release for the Mac. Stopped, they start again after it if the night isn't over."
    if yes "Stop them?" y; then
        "$SOURCE/scripts/ci.sh" stop || die "couldn't stop them: make ci-uninstall does too"
    fi
    echo
fi

# Counted in the clone: it has the commits of both, and this repo may not have origin's newest.
here=$(git -C "$SOURCE" rev-parse -q --verify refs/heads/main || echo "$BASE")
# The newest commit that is on origin, which is as far as the nightly's results go.
ON_ORIGIN=$BASE
PUSH=""
FROM="origin's main"
unpushed=$(git rev-list --count "${BASE}..${here}")
# own_to_releases COMMIT...: whether each is an earlier release's own: its tagged "Release" commit,
# or the merge of that with what origin's main got while the release ran.
own_to_releases() {
    local commit first
    for commit in "$@"; do
        first=$(git rev-parse -q --verify "${commit}^2^{commit}" > /dev/null && git rev-parse "${commit}^1" || echo "$commit")
        [ -n "$(git tag --points-at "$first" --list 'v[0-9]*')" ] || return 1
    done
}
# After a release whose commit never reached main here, origin's main has it and this one has what
# was merged since. Nothing but the merge lets those be released.
if [ "$unpushed" != 0 ] && ! git merge-base --is-ancestor "$BASE" "$here"; then
    lacking=$(git rev-list "${here}..${BASE}")
    # shellcheck disable=SC2086
    if own_to_releases $lacking; then
        echo "origin's main has $(grep -c . <<< "$lacking") commit(s) that main here doesn't, all of them earlier releases' own:"
        git log --format='  %h %s' "${here}..${BASE}"
        if yes "Merge them into main here? Its commits can't be released without them." y; then
            if sync_main "$BASE"; then
                MERGED="origin's main, merged into main here as you chose"
                here=$(git -C "$SOURCE" rev-parse refs/heads/main)
                unpushed=$(git rev-list --count "${BASE}..${here}")
            else
                echo "They were not merged: ${SYNC_WHY}. To do it by hand, ${SYNC_HOW}"
            fi
        fi
        echo
    fi
fi
if [ "$unpushed" != 0 ]; then
    echo "main here has ${unpushed} commit(s) that origin's main doesn't:"
    git log --format='  %h %s' "${BASE}..${here}"
    if git merge-base --is-ancestor "$BASE" "$here"; then
        echo "  1  Push them and release them"
        echo "  2  Release them, and keep them private until the release is published"
        echo "  3  Leave them out of this release"
        while :; do
            ask "Which? [1]"
            case "${ANSWER:-1}" in 1 | 2 | 3) break ;; esac
        done
        if [ "${ANSWER:-1}" != 3 ]; then
            git merge -q --ff-only "$here"
            BASE=$here
            FROM="main here"
            [ "${ANSWER:-1}" = 2 ] || PUSH=1
        fi
    else
        echo "origin's main also has commits that main here doesn't: to release these, merge them in first: ${PULL}"
        yes "Release origin's main without them?" n || give_up "cancelled"
    fi
    echo
fi

PREV_TAG=$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)
[ -z "$PREV_TAG" ] || [ -n "$(git rev-list "${PREV_TAG}..HEAD")" ] || die "nothing to release since ${PREV_TAG}"
if [ -z "$PREV_TAG" ]; then
    next="0.1.0"
else
    IFS=. read -r major minor _ <<< "${PREV_TAG#v}"
    next="${major}.$((minor + 1)).0"
fi
while :; do
    ask "Version${PREV_TAG:+ (the last is ${PREV_TAG#v})}? [${next}]"
    VERSION=${ANSWER:-$next}
    TAG="v${VERSION}"
    if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "A version is x.y.z, not '${VERSION}'."
    elif git rev-parse -q --verify "refs/tags/${TAG}" > /dev/null; then
        echo "${TAG} already exists."
    else
        break
    fi
done
TARBALL="${DIST}/hobo-${VERSION}.tar.gz"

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
scripts/changelog.sh check >&2 \
    || die "give each of those an entry under Unreleased in ChangeLog.md, or a line in ChangeLog-skip if it changed nothing a user would notice"

# The slow tests.
# tests_name TESTS, tests_target TESTS: what they are called, and the make target that runs them.
tests_name() { case "$1" in vm-tests) echo "VM tests (35 min)" ;; *) echo "OS builds (40 min)" ;; esac; }
tests_target() { case "$1" in vm-tests) echo integration-test ;; *) echo build-test ;; esac; }
RUN_TESTS=()
TESTS_SUMMARY=""
ask_tests=()
to_assess=()
echo
# What ci.sh last-pass says of each goes in $RELEASE_DIR/TESTS: the commit that passed them last, "none",
# or "unknown" when GitHub couldn't be asked, then a line per commit that failed them since.
for tests in vm-tests build-tests; do
    found=$("$SOURCE/scripts/ci.sh" last-pass "hobo/$tests" "$ON_ORIGIN") || found="unknown"
    last_pass=$(head -1 <<< "$found")
    if [ "$last_pass" = "$BASE" ]; then
        echo "$(tests_name "$tests"): passed on this commit in the nightly run"
        TESTS_SUMMARY+="  $(tests_name "$tests"): passed on this commit in the nightly run"$'\n'
        continue
    fi
    ask_tests+=("$tests")
    case "$last_pass" in none | unknown) ;; *) to_assess+=("$tests=$last_pass") ;; esac
    printf '%s\n' "$found" > "$RELEASE_DIR/$tests"
done
risks=""
if [ "${#to_assess[@]}" -gt 0 ]; then
    echo "Claude is reading what changed since these tests last passed…"
    risks=$("$SOURCE/scripts/release-risk.sh" "${to_assess[@]}") || risks=""
fi
for tests in ${ask_tests[@]+"${ask_tests[@]}"}; do
    name=$(tests_name "$tests")
    last_pass=$(head -1 "$RELEASE_DIR/$tests")
    risk=$(awk -F '\t' -v t="$tests" '$1 == t { print $2 }' <<< "$risks")
    reason=$(awk -F '\t' -v t="$tests" '$1 == t { print $3 }' <<< "$risks")
    echo
    case "$last_pass" in
        none) passed="no pass on record" ;;
        unknown) passed="couldn't find out when they last passed" ;;
        *) passed="last passed at ${last_pass:0:8}, $(git rev-list --count "${last_pass}..${BASE}") commit(s) ago" ;;
    esac
    echo "${name}: ${passed}"
    sed -n '2,$s/^/  failed since, at /p' "$RELEASE_DIR/$tests"
    echo "  Risk of skipping them: ${risk:-not assessed}${reason:+. ${reason}}"
    default=y
    [ "$risk" != low ] || default=n
    if yes "Run them here first?" "$default"; then
        RUN_TESTS+=("$(tests_target "$tests")")
        TESTS_SUMMARY+="  ${name}: passed here"$'\n'
    else
        TESTS_SUMMARY+="  ${name}: skipped, ${passed}; risk: ${risk:-not assessed}"$'\n'
    fi
done
echo

# Last of all that is settled before the build, so that a release refused above has pushed nothing.
if [ -n "$PUSH" ]; then
    git -C "$SOURCE" push -q origin "${here}:refs/heads/main" || die "couldn't push main"
    PUSHED="main's ${unpushed} commit(s) are on origin, as you chose"
fi

echo "Releasing ${VERSION}${PREV_TAG:+ (previous: ${PREV_TAG#v})} from ${FROM} at ${BASE:0:8}, signed by ${HOBO_SIGN_IDENTITY}…"

# Unreleased becomes this version's section, in a commit that is tagged, so the release's own
# checkout has its changelog. The builds that follow take their version from the tag.
scripts/changelog.sh release "$VERSION"
git commit -q -m "Release ${VERSION}" -- ChangeLog.md
git tag -a "$TAG" -m "hobo ${VERSION}"

run_step make test
# The nightly's Windows installer, when this shell names none. What the config's last command returns
# says nothing of it: a `[ … ] && …` may end it.
ci_config="${HOBO_HOME:-$HOME/.hobo}/ci/config"
if [ -z "${HOBO_WINDOWS_ISO:-}" ] && [ -f "$ci_config" ]; then
    # shellcheck disable=SC1090
    HOBO_WINDOWS_ISO=$(. "$ci_config" || true; echo "${HOBO_WINDOWS_ISO:-}")
    export HOBO_WINDOWS_ISO
fi
for target in ${RUN_TESTS[@]+"${RUN_TESTS[@]}"}; do
    run_step make "$target"
done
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
printf '%s' "$TESTS_SUMMARY"
yes "Publish ${VERSION}?" n || give_up "cancelled"

# From here each step is public and isn't undone: a failure says what is left to do by hand, in
# the clone, which stays for it.
trap - ERR INT HUP TERM
KEEP_CHECKOUT=1
echo "$VERSION" > "$RELEASE_DIR/publishing"
left_main="${PULL}; git push origin HEAD:main"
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
RELEASED=$(git rev-parse HEAD)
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
# Last, and whatever comes of it the release is out: the next release needs its commit on main here.
if sync_main "$RELEASED"; then
    echo "It is on origin's main, and merged into main here"
else
    echo "It is on origin's main, but not on main here: ${SYNC_WHY}. To bring it there, ${SYNC_HOW}"
fi
