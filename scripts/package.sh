#!/bin/bash
# Package the staged, signed tree (.build/hobo, from `make sign`) for a release. Writes, in
# .build/dist:
#   hobo-<version>.tar.gz   bin/hobo, share (hobo's, and its plugin for Aizy) and LICENSE in
#                           hobo-<version>/, signed as make sign signed them (with hobo's
#                           Developer ID in a release, and notarized then by scripts/notarize.sh)
#   hobo.rb                 the Homebrew formula (packaging/hobo.rb.in) for that tarball as a
#                           GitHub release asset
# The version is the one the staged binary reports: x.y.z built at a release tag, and
# x.y.z-<commits>-g<hash> past one, which is good only for --test.
#
# With --test, also installs the formula with Homebrew from the local tarball (a file:// URL, in
# a local tap, hobo-vm/release-test) and runs its test: the path a user's `brew install` takes,
# with nothing published. It also checks that the binaries Homebrew installed are the staged ones,
# byte for byte, so that their signature (a Developer ID's, in a release) is the one that ships, and
# that the installed hobo boots a macOS and a Linux guest (scripts/guest-check.sh, on the kept VMs).
# Run as `make release-test`. A hobo that Homebrew had installed already is replaced by this one,
# which stays with its tap until `make install-release`; otherwise the test uninstalls its own
# afterwards, so that it doesn't shadow a `make install` build on PATH, and removes the tap, also
# when it fails. scripts/install-release.sh names the same tap, to remove it.
set -euo pipefail

REPO="hobo-vm/hobo"
TEST_TAP="hobo-vm/release-test"
STAGE=".build/hobo"
DIST=".build/dist"

die() { echo "package: $*" >&2; exit 1; }

[ -x "$STAGE/bin/hobo" ] || die "no $STAGE/bin/hobo: run make sign"
version=$("$STAGE/bin/hobo" --version)
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9]+-g[0-9a-f]+)?$ ]] \
    || die "hobo --version printed '$version', not x.y.z or x.y.z-<commits>-g<hash>"

# hobo-ui runs in macOS guests back to 15, whose dyld refuses one built for a newer macOS.
ui_minimum=$(xcrun vtool -show-build "$STAGE/share/hobo/hobo-ui" | awk '$1 == "minos" { print $2 }')
[ "$ui_minimum" = 15.0 ] || die "share/hobo/hobo-ui is built for macOS '$ui_minimum', not 15.0: a macOS 15 guest can't load it (HoboUI/Package.swift)"

name="hobo-$version"
tarball="$DIST/$name.tar.gz"

rm -rf .build/dist
mkdir -p "$DIST/$name"
cp -R "$STAGE/bin" "$STAGE/share" "$DIST/$name/"
cp LICENSE "$DIST/$name/"
# COPYFILE_DISABLE keeps macOS's tar from adding ._ files for extended attributes.
COPYFILE_DISABLE=1 tar -czf "$tarball" -C "$DIST" "$name"
rm -rf "$DIST/$name"
sha256=$(shasum -a 256 "$tarball" | cut -d ' ' -f 1)

# formula <url> <file>
formula() {
    sed -e "s|@URL@|$1|" -e "s|@SHA256@|$sha256|" packaging/hobo.rb.in > "$2"
}

formula "https://github.com/$REPO/releases/download/v$version/$name.tar.gz" "$DIST/hobo.rb"
echo "package: $tarball"
echo "package: sha256 $sha256"
echo "package: $DIST/hobo.rb"

[ "${1:-}" = "--test" ] || exit 0

command -v brew > /dev/null || die "brew not found"
had_hobo=0
! brew list --formula hobo > /dev/null 2>&1 || had_hobo=1
# On exit, so a failed brew test doesn't leave its hobo installed either, nor the tap: two taps
# with a hobo make `brew upgrade hobo` refuse ("Formulae found in multiple taps"). The tap stays
# only with a hobo installed from it, which `make install-release` replaces, and removes the tap.
remove_test_copy() {
    [ $had_hobo = 1 ] || brew uninstall --formula --force hobo > /dev/null 2>&1 || true
    local from
    from="$(plutil -extract source.tap raw -o - "$(brew --prefix)/opt/hobo/INSTALL_RECEIPT.json" 2> /dev/null || true)"
    if [ "$from" = "$TEST_TAP" ]; then
        [ $had_hobo = 1 ] ||
            echo "package: could not uninstall the test's hobo, so it and the tap $TEST_TAP stay: run brew uninstall --formula --force hobo && brew untap $TEST_TAP, or make install-release" >&2
        return 0
    fi
    if brew tap | grep -x "$TEST_TAP" > /dev/null; then
        brew untap "$TEST_TAP" > /dev/null 2>&1 ||
            echo "package: could not remove the tap $TEST_TAP, and brew upgrade hobo fails while it is there: run brew untap $TEST_TAP" >&2
    fi
}
trap remove_test_copy EXIT
# Homebrew installs formulae only from taps, so the test formula goes in a local one.
# Not grep -q: it exits at the first match, and under pipefail a brew still writing then fails
# the pipeline, which would run tap-new on a tap that exists.
brew tap | grep -x "$TEST_TAP" > /dev/null || brew tap-new --no-git "$TEST_TAP" > /dev/null
tap_formula="$(brew --repository "$TEST_TAP")/Formula/hobo.rb"
formula "file://$PWD/$tarball" "$tap_formula"
# Homebrew reads the version from the url, and of a build past a release tag reads it wrong (the
# hash's digits), so that formula states it. A release's is tested as it ships.
if [[ "$version" == *-* ]]; then
    sed -i '' -e "s|^  sha256 .*|&\\
  version \"$version\"|" "$tap_formula"
fi
# Uninstalled first, so the install is from this tarball whatever was there before.
[ $had_hobo = 0 ] || brew uninstall --formula --force hobo > /dev/null
HOMEBREW_NO_AUTO_UPDATE=1 brew install --formula "$TEST_TAP/hobo"
brew test "$TEST_TAP/hobo"
cellar="$(brew --prefix "$TEST_TAP/hobo")"
for f in bin/hobo share/hobo/hobo-ui share/hobo/hobo-agent-darwin; do
    cmp -s "$STAGE/$f" "$cellar/$f" || die "Homebrew's $f isn't the one packaged: it changed it, or its signature"
done
scripts/guest-check.sh "$cellar/bin/hobo"
echo "package: brew installed and tested hobo $version from $tarball"
[ $had_hobo = 0 ] || echo "package: the hobo Homebrew had installed is now this build, from the tap $TEST_TAP; make install-release goes back to the release and removes that tap"
