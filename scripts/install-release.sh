#!/bin/bash
# Goes back from a local build to the release: installs the tap's newest hobo with Homebrew, then
# takes out the copy `make install` put under PREFIX, which would otherwise stay on PATH and
# shadow it or not depending on PATH's order. Run as `make install-release`; `make release` ends
# with it, so the maintainer's Mac runs what was just published. `make install` is the way back.
#
# Homebrew's hobo is installed first and the local copy removed after, so a failed install leaves
# the local build in place. A hobo Homebrew installed from another tap (make release-test's local
# one) is uninstalled first: Homebrew won't install the same name from a second tap over it.
# That tap (hobo-vm/release-test, as scripts/package.sh names it) is then removed: with a hobo in
# two taps, `brew upgrade hobo` refuses ("Formulae found in multiple taps").
#
# PREFIX is where `make install` put its copy (default /usr/local); with sudo if it needs it, as
# `make install` copied it. HOBO_TAP names another tap than hobo-vm/tap, for a test.
#
# Usage: install-release.sh

set -euo pipefail
tap="${HOBO_TAP:-hobo-vm/tap}"
formula="$tap/hobo"
test_tap="hobo-vm/release-test"
prefix="${PREFIX:-/usr/local}"

die() { echo "install-release: $*" >&2; exit 1; }

command -v brew > /dev/null || die "Homebrew is not installed, and the release is installed with it"
brew_prefix="$(brew --prefix)"
[ "$prefix" != "$brew_prefix" ] || die "PREFIX is Homebrew's own prefix ($prefix), where its hobo goes"

# The tap's newest formula: one published a moment ago is not in this Mac's copy of the tap yet.
# A pull of the tap alone, which is what brew update does for it, without updating Homebrew too.
tap_repo="$(brew --repository "$tap")"
[ -d "$tap_repo" ] || brew tap "$tap" >&2 || die "could not tap $tap, which holds the releases"
git -C "$tap_repo" pull --quiet >&2 || die "could not update the tap $tap, so its newest release is not known"
newest="$(sed -n 's|^ *url ".*/hobo-\([0-9][0-9.]*\)\.tar\.gz"$|\1|p' "$tap_repo/Formula/hobo.rb" 2>/dev/null | head -1 || true)"
[ -n "$newest" ] || die "the tap $tap has no hobo formula with a release's version"
# Homebrew loads a formula from a tap that is not its own only once it is trusted. The releases
# are this project's own, so trust it here rather than have brew install stop to ask.
brew trust --formula "$formula" > /dev/null || die "could not trust $formula (brew update gives a Homebrew that can); nothing was changed"

# The tap the installed hobo came from, from its install receipt; empty when Homebrew has none.
keg="$brew_prefix/opt/hobo"
from_tap=""
if brew list --formula hobo > /dev/null 2>&1; then
    from_tap="$(plutil -extract source.tap raw -o - "$keg/INSTALL_RECEIPT.json" 2>/dev/null || echo unknown)"
fi
export HOMEBREW_NO_AUTO_UPDATE=1
if [ "$from_tap" = "$tap" ]; then
    if [ "$("$keg/bin/hobo" --version 2>/dev/null || true)" != "$newest" ]; then
        brew upgrade --formula "$formula" >&2 || die "brew upgrade $formula failed; nothing else was changed"
    fi
else
    if [ -n "$from_tap" ]; then
        echo "install-release: uninstalling the hobo Homebrew installed from $from_tap" >&2
        brew uninstall --formula --force hobo >&2
    fi
    brew install --formula "$formula" >&2 ||
        die "brew install $formula failed${from_tap:+, and the hobo from $from_tap was uninstalled for it}; the local build, if any, is still in place"
fi

# Homebrew's hobo has to be there, linked and the newest, before the local build goes: brew can
# succeed and leave it unlinked (a file in its way) or not upgraded (pinned).
brew_hobo="$brew_prefix/bin/hobo"
got="$("$brew_hobo" --version 2>/dev/null || true)"
[ "$got" = "$newest" ] ||
    die "Homebrew's $brew_hobo is ${got:-not there}, not hobo $newest (brew link hobo, or brew unpin hobo); the local build, if any, is still in place"

# make release-test's tap goes now that no hobo is installed from it. The release is installed
# already, so a tap that stays is only said. Not grep -q: it exits at the first match, and under
# pipefail a brew still writing then fails the pipeline.
if [ "$tap" != "$test_tap" ] && brew tap | grep -x "$test_tap" > /dev/null; then
    brew untap "$test_tap" >&2 ||
        echo "install-release: could not remove the tap $test_tap, and brew upgrade hobo fails while it is there: run brew untap $test_tap" >&2
fi

# What make install put in, and the binary older builds put in ~/.local/bin.
removed=""
if [ -e "$prefix/bin/hobo" ] || [ -e "$prefix/share/hobo" ]; then
    remove="rm -f '$prefix/bin/hobo' && rm -rf '$prefix/share/hobo'"
    sh -c "$remove" 2>/dev/null || sudo sh -c "$remove" || die "could not remove $prefix/bin/hobo and $prefix/share/hobo, which shadow Homebrew's hobo or not depending on PATH"
    removed="$prefix/bin/hobo"
fi
if [ -e "$HOME/.local/bin/hobo" ]; then
    rm -f "$HOME/.local/bin/hobo"
    removed="${removed:+$removed and }$HOME/.local/bin/hobo"
fi

# As make install does, so hobo's global skill matches the hobo now installed. A release from
# before hobo skill has only hobo claude install, which a later one keeps and which says what is wrong.
if grep -qs '^hobo-version:' "$HOME/.claude/skills/hobo/SKILL.md" "$HOME/.agents/skills/hobo/SKILL.md"; then
    "$brew_hobo" skill install 2>/dev/null || "$brew_hobo" claude install || echo "install-release: could not refresh hobo's skill; run: hobo skill install" >&2
fi

on_path="$(command -v hobo || true)"
[ -n "$on_path" ] || die "Homebrew installed hobo $newest in $brew_prefix/bin, which is not on PATH"
echo "hobo on PATH is now $on_path, version $("$on_path" --version), from Homebrew's $formula${removed:+, in place of the local build at $removed}"
[ "$on_path" = "$brew_prefix/bin/hobo" ] || echo "install-release: $on_path comes before Homebrew's $brew_prefix/bin/hobo on PATH" >&2
echo "A shell that already ran hobo remembers its old path: run hash -r there, or open a new shell"
