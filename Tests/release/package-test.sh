#!/bin/bash
# Test of scripts/package.sh --test: that the local tap it installs from, hobo-vm/release-test, is
# gone afterwards unless the hobo installed from it stays, also when the test fails, and that no
# other tap is touched. With a hobo in two taps `brew upgrade hobo` refuses. brew is a stand-in
# with a prefix of its own that records what it is asked and installs the formula's tarball; the
# staged tree, xcrun and scripts/guest-check.sh are stand-ins too, in a folder the script runs in.
#
# Usage: package-test.sh

set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
script="$repo/scripts/package.sh"
work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT

failures=0
check() { # check NAME COMMAND...
    local name="$1"
    shift
    # A subshell with set -e, and not as the if's condition, where bash ignores set -e: otherwise
    # only a function's last assertion counts. A failed `! command` or `a && b` still needs || return 1.
    (set -e; "$@") >"$work/check.log" 2>&1
    if [ $? = 0 ]; then
        echo "ok    $name"
    else
        echo "FAIL  $name"
        sed 's/^/        /' "$work/check.log"
        failures=$((failures + 1))
    fi
}

data="$work/data"
mkdir -p "$work/bin"
export PACKAGE_TEST_DATA="$data"
# brew: its prefix is $data/brew, its taps the lines of $data/taps, and a tap's checkout
# $data/taps.d/<tap>. install unpacks the tarball the tap's formula names, recorded as from that
# tap. The command $data/fails names fails. Every call is logged in $data/brew.log.
cat >"$work/bin/brew" <<'EOF'
#!/bin/bash
d="$PACKAGE_TEST_DATA"
echo "$*" >>"$d/brew.log"
[ "$1" != "$(cat "$d/fails" 2>/dev/null)" ] || { echo "Error: $1 failed" >&2; exit 1; }
case "$1" in
    --prefix) [ $# = 1 ] && echo "$d/brew" || echo "$d/brew/opt/hobo" ;;
    --repository) echo "$d/taps.d/$2" ;;
    list) [ -e "$d/brew/opt/hobo" ] ;;
    tap) [ $# = 1 ] || { echo "stand-in brew: unexpected arguments: $*" >&2; exit 2; }
        cat "$d/taps" 2>/dev/null || true ;;
    tap-new)
        mkdir -p "$d/taps.d/$3/Formula"
        echo "$3" >>"$d/taps" ;;
    untap)
        grep -vx "$2" "$d/taps" >"$d/taps.new" || true
        mv "$d/taps.new" "$d/taps"
        rm -rf "$d/taps.d/$2" ;;
    install)
        f="${*: -1}"
        tap="${f%/hobo}"
        tarball="$(sed -n 's|^ *url "file://\(.*\)"$|\1|p' "$d/taps.d/$tap/Formula/hobo.rb")"
        mkdir -p "$d/brew/opt/hobo"
        tar -xzf "$tarball" -C "$d/brew/opt/hobo" --strip-components 1 || exit 1
        printf '{"source":{"tap":"%s"}}\n' "$tap" >"$d/brew/opt/hobo/INSTALL_RECEIPT.json" ;;
    uninstall) rm -rf "$d/brew/opt/hobo" ;;
    test) ;;
    *) echo "stand-in brew: unexpected arguments: $*" >&2; exit 2 ;;
esac
EOF
printf '#!/bin/bash\necho "      minos 15.0"\n' >"$work/bin/xcrun"
chmod +x "$work/bin/brew" "$work/bin/xcrun"

# Where the script runs: a staged tree whose hobo says VERSION, the formula's template, and a
# guest check that passes.
tree="$work/tree"
mkdir -p "$tree/.build/hobo/bin" "$tree/.build/hobo/share/hobo" "$tree/packaging" "$tree/scripts"
printf '#!/bin/bash\necho 1.2.3\n' >"$tree/.build/hobo/bin/hobo"
touch "$tree/.build/hobo/share/hobo/hobo-ui" "$tree/.build/hobo/share/hobo/hobo-agent-darwin" "$tree/LICENSE"
cp "$repo/packaging/hobo.rb.in" "$tree/packaging/"
printf '#!/bin/bash\necho "$*" >>"$PACKAGE_TEST_DATA/guest-check.log"\n' >"$tree/scripts/guest-check.sh"
chmod +x "$tree/.build/hobo/bin/hobo" "$tree/scripts/guest-check.sh"

# A fresh Mac for each case: Homebrew has hobo-vm/tap and another tap, and no hobo.
fresh() {
    rm -rf "$data"
    mkdir -p "$data"
    printf '%s\n' other/tap hobo-vm/tap >"$data/taps"
}
run() { # run [ARGUMENT]: the script in the tree; output in $data/out
    (cd "$tree" && PATH="$work/bin:/usr/bin:/bin" "$script" "$@") >"$data/out" 2>&1
}
only_the_other_taps() {
    [ "$(cat "$data/taps")" = "other/tap"$'\n'"hobo-vm/tap" ] || { echo "the taps are now:"; cat "$data/taps"; return 1; }
}
installed_from() { plutil -extract source.tap raw -o - "$data/brew/opt/hobo/INSTALL_RECEIPT.json" 2>/dev/null; }

no_hobo_before() {
    fresh
    run --test || { cat "$data/out"; return 1; }
    grep -q "brew installed and tested hobo 1.2.3" "$data/out" || { cat "$data/out"; return 1; }
    grep -qx 'install --formula hobo-vm/release-test/hobo' "$data/brew.log"
    grep -qx "$data/brew/opt/hobo/bin/hobo" "$data/guest-check.log"
    [ ! -e "$data/brew/opt/hobo" ] || { echo "its hobo is still installed"; return 1; }
    only_the_other_taps
}
check "uninstalls its hobo and removes its tap when no hobo was installed" no_hobo_before

leftover_tap() {
    fresh
    "$work/bin/brew" tap-new --no-git hobo-vm/release-test
    : >"$data/brew.log"
    run --test || { cat "$data/out"; return 1; }
    ! grep -q '^tap-new' "$data/brew.log" || { echo "it made a tap that was there"; return 1; }
    only_the_other_taps
}
check "removes a tap an earlier run left" leftover_tap

failed_test() {
    fresh
    echo test >"$data/fails"
    ! run --test || { echo "it succeeded"; return 1; }
    [ ! -e "$data/brew/opt/hobo" ] || { echo "its hobo is still installed"; return 1; }
    only_the_other_taps
}
check "a failed brew test leaves neither its hobo nor its tap" failed_test

hobo_before() {
    fresh
    mkdir -p "$data/brew/opt/hobo"
    printf '{"source":{"tap":"hobo-vm/tap"}}\n' >"$data/brew/opt/hobo/INSTALL_RECEIPT.json"
    run --test || { cat "$data/out"; return 1; }
    [ "$(installed_from)" = hobo-vm/release-test ] || { echo "the installed hobo is not this build"; return 1; }
    grep -qx hobo-vm/release-test "$data/taps" || { echo "the tap of the installed hobo is gone"; return 1; }
    ! grep -q '^untap' "$data/brew.log" || { echo "it removed the tap of the installed hobo"; return 1; }
    grep -q "is now this build, from the tap hobo-vm/release-test; make install-release" "$data/out" || { cat "$data/out"; return 1; }
}
check "a hobo that was installed is replaced, and the tap stays with it" hobo_before

hobo_before_failed_install() {
    fresh
    mkdir -p "$data/brew/opt/hobo"
    printf '{"source":{"tap":"hobo-vm/tap"}}\n' >"$data/brew/opt/hobo/INSTALL_RECEIPT.json"
    echo install >"$data/fails"
    ! run --test || { echo "it succeeded"; return 1; }
    only_the_other_taps
}
check "a failed install over a hobo that was installed removes the tap" hobo_before_failed_install

hobo_before_failed_early() {
    fresh
    mkdir -p "$data/brew/opt/hobo"
    printf '{"source":{"tap":"hobo-vm/tap"}}\n' >"$data/brew/opt/hobo/INSTALL_RECEIPT.json"
    echo uninstall >"$data/fails"
    ! run --test || { echo "it succeeded"; return 1; }
    [ "$(installed_from)" = hobo-vm/tap ] || { echo "the hobo that was installed is gone"; return 1; }
    only_the_other_taps
}
check "a failure before the installed hobo is replaced leaves it, and removes the tap" hobo_before_failed_early

tap_stays() {
    fresh
    echo untap >"$data/fails"
    run --test || { echo "it failed"; cat "$data/out"; return 1; }
    grep -q "could not remove the tap hobo-vm/release-test.*run brew untap hobo-vm/release-test" "$data/out" || { cat "$data/out"; return 1; }
}
check "a tap that can't be removed is a warning" tap_stays

hobo_stays() {
    fresh
    echo uninstall >"$data/fails"
    run --test || { echo "it failed"; cat "$data/out"; return 1; }
    [ "$(installed_from)" = hobo-vm/release-test ] || { echo "its hobo is gone"; return 1; }
    ! grep -q '^untap' "$data/brew.log" || { echo "it removed the tap of the installed hobo"; return 1; }
    grep -q "could not uninstall the test's hobo.*tap hobo-vm/release-test stay" "$data/out" || { cat "$data/out"; return 1; }
}
check "a test hobo that can't be uninstalled is a warning, and keeps its tap" hobo_stays

without_test() {
    fresh
    run || { cat "$data/out"; return 1; }
    [ -f "$tree/.build/dist/hobo-1.2.3.tar.gz" ] && [ -f "$tree/.build/dist/hobo.rb" ] || { echo "no tarball or formula"; return 1; }
    [ ! -e "$data/brew.log" ] || { echo "it ran brew:"; cat "$data/brew.log"; return 1; }
}
check "without --test, writes the tarball and the formula and leaves Homebrew alone" without_test

[ "$failures" = 0 ] || { echo "$failures failed"; exit 1; }
