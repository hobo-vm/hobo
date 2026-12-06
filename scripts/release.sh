#!/bin/bash
# Cut a release. Run via `make release [VERSION=x.y.z]`; VERSION defaults to the next minor after
# the latest v* tag, or 0.1.0 when there is none.
#
# Refuses while a closed issue has neither an entry in ChangeLog.md nor a line in ChangeLog-skip
# (scripts/changelog.sh check). Then ChangeLog.md's Unreleased section becomes the version's, in a
# commit of its own, and that commit is tagged v<version>, which is what gives the build its
# version (scripts/version.sh). Then it runs the unit tests, the integration tests, and a Homebrew
# install of the formula from the local tarball (`make release-test`). If any of that fails, or you
# answer no at the prompt, the tag and the commit are deleted, ChangeLog.md is as it was, and
# nothing has left this machine.
#
# After you confirm, it publishes, in this order: the v<version> tag, a GitHub release with the
# tarball and the version's section of ChangeLog.md as its notes, the formula in the tap, and last `main`, so that docs on main that tell people to
# `brew install` go live only once that works. It then installs the release as a user would
# (`brew install hobo-vm/tap/hobo`, replacing any hobo Homebrew had) and checks that its
# `hobo --version` prints the version. Between the two, it publishes the docs site,
# hobo.gsquared.app, from the release's commit (scripts/site.sh deploy), so the site describes the
# hobo people install; the release stands whether or not that works.
set -euo pipefail

REPO="hobo-vm/hobo"
TAP="hobo-vm/homebrew-tap"
# The tap as brew names it.
TAP_NAME="hobo-vm/tap"
DIST=".build/dist"

die() { echo "release: $*" >&2; exit 1; }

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

echo "Releasing ${VERSION}${PREV_TAG:+ (previous: ${PREV_TAG#v})}…"

scripts/changelog.sh check >&2 \
    || die "give each of those an entry under Unreleased in ChangeLog.md, or a line in ChangeLog-skip if it changed nothing a user would notice"

# Takes back the changelog's commit and the tag, whichever of them were made.
BASE=$(git rev-parse HEAD)
undo_release() {
    trap - ERR INT TERM
    git tag -d "$TAG" > /dev/null 2>&1 || true
    git reset -q --soft "$BASE"
    git restore --staged --worktree ChangeLog.md
    rm -f ChangeLog.md.new
    echo "release: $1; ${TAG} is deleted, ChangeLog.md is as it was, and nothing was published" >&2
    exit 1
}
# Ctrl-C too, so an interrupted run doesn't leave the commit or the tag behind.
trap 'undo_release "failed"' ERR INT TERM

# Unreleased becomes this version's section. The tag is on that commit, so the release's own
# checkout has its changelog.
scripts/changelog.sh release "$VERSION"
git commit -q -m "Release ${VERSION}" -- ChangeLog.md
# Local until the push below. The builds that follow take their version from it.
git tag -a "$TAG" -m "hobo ${VERSION}"

make test
make integration-test
make release-test
# package.sh names the tarball after the version the binary reports, so this is also the check
# that the build took its version from the tag.
[ -f "$TARBALL" ] || undo_release "no ${TARBALL}"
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
trap - ERR INT TERM
left="git push origin ${TAG}; gh release create; ${TAP}'s Formula/hobo.rb; git push origin main"
trap 'echo "release: failed while publishing. Still to do: ${left}" >&2' ERR

git push -q origin "$TAG"
left="gh release create; ${TAP}'s Formula/hobo.rb; git push origin main"

gh release create "$TAG" "$TARBALL" --repo "$REPO" --verify-tag --title "hobo ${VERSION}" --notes-file "$NOTES"
left="${TAP}'s Formula/hobo.rb (from ${DIST}/hobo.rb); git push origin main"

rm -rf .build/dist/tap
gh repo clone "$TAP" "$DIST/tap" -- -q
mkdir -p "$DIST/tap/Formula"
cp "$DIST/hobo.rb" "$DIST/tap/Formula/hobo.rb"
git -C "$DIST/tap" add Formula/hobo.rb
git -C "$DIST/tap" commit -q -m "hobo ${VERSION}"
# gh cloned it over HTTPS, so the push uses gh's credentials: git has none of its own for
# github.com when the checkout it runs from pushes over SSH, and would stop to ask for a username.
git -C "$DIST/tap" -c credential.helper= -c credential.helper='!gh auth git-credential' push -q origin HEAD
left="git push origin main"

git push -q origin main

# The docs site follows the release, so it describes the hobo people install. The release is out
# whether or not this works.
scripts/site.sh deploy ||
    echo "release: ${VERSION} is published, but the docs site was not; run: make site-deploy" >&2
left="brew uninstall hobo; brew install ${TAP_NAME}/hobo; check that hobo --version prints ${VERSION}"

# The install a user gets, from the published tap and the release's tarball. Uninstalled first:
# `make release-test` may have left its build installed from its local tap, and Homebrew won't
# install the same name from a second tap over it.
trap 'echo "release: ${VERSION} is published, but checking its install failed. Still to do: ${left}" >&2' ERR
if brew list --formula hobo > /dev/null 2>&1; then
    brew uninstall --formula --force hobo > /dev/null
fi
# So that the tap's checkout has the formula just pushed.
brew update --quiet
HOMEBREW_NO_AUTO_UPDATE=1 brew install --formula "${TAP_NAME}/hobo"
# Homebrew's hobo by path: a `make install` build may come first on PATH.
installed=$("$(brew --prefix)/bin/hobo" --version)
if [ "$installed" != "$VERSION" ]; then
    trap - ERR
    die "${VERSION} is published, but the hobo that brew install ${TAP_NAME}/hobo installed reports '${installed}'"
fi

echo "Released ${VERSION}: https://github.com/${REPO}/releases/tag/${TAG}"
echo "brew install ${TAP_NAME}/hobo installs it: hobo --version prints ${installed}"
