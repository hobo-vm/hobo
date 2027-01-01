#!/bin/bash
# Test of scripts/install-release.sh: that it installs the tap's newest hobo with Homebrew in place
# of what is there (nothing, an older release, the same release, one from another tap) and then
# takes out a make install copy under PREFIX, that a failed, unlinked or pinned install leaves
# that copy, and that make release-test's tap goes once the release is installed, and only then.
# brew is a stand-in with a prefix of its own that records what it is asked; the tap is a git clone
# of a bare repo, so the script's pull of it is real.
#
# Usage: install-release-test.sh

set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$(cd "$here/../.." && pwd)/scripts/install-release.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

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
mkdir -p "$work/bin" "$data"
export INSTALL_TEST_DATA="$data"
# brew: its prefix is $data/brew and the tap's checkout $data/tap. install and upgrade put a hobo
# of the tap formula's version in (one from before hobo skill, if $data/hobo-has-no-skill is
# there), recorded as from the formula's tap, unless $data/brew-fails is there (they fail) or
# $data/brew-pinned (they succeed and change nothing). Its taps are the lines of $data/taps, and
# untap takes one out unless $data/untap-fails is there. Every call is logged in $data/brew.log.
cat >"$work/bin/brew" <<'EOF'
#!/bin/bash
d="$INSTALL_TEST_DATA"
echo "$*" >>"$d/brew.log"
put_in() { # put_in TAP VERSION
    mkdir -p "$d/brew/opt/hobo/bin" "$d/brew/bin"
    printf '#!/bin/bash\necho "$*" >>"$INSTALL_TEST_DATA/hobo.log"\n[ "$1" = skill ] && [ -e "$INSTALL_TEST_DATA/hobo-has-no-skill" ] && exit 64\necho %s\n' "$2" >"$d/brew/opt/hobo/bin/hobo"
    chmod +x "$d/brew/opt/hobo/bin/hobo"
    ln -sf "$d/brew/opt/hobo/bin/hobo" "$d/brew/bin/hobo"
    printf '{"source":{"tap":"%s"}}\n' "$1" >"$d/brew/opt/hobo/INSTALL_RECEIPT.json"
}
newest() { sed -n 's|.*/hobo-\(.*\)\.tar\.gz"$|\1|p' "$d/tap/Formula/hobo.rb"; }
case "$1" in
    --prefix) echo "$d/brew" ;;
    --repository) echo "$d/tap" ;;
    trust) ;;
    list) [ -e "$d/brew/opt/hobo" ] ;;
    install | upgrade)
        [ ! -e "$d/brew-fails" ] || exit 1
        [ ! -e "$d/brew-pinned" ] || exit 0
        f="${*: -1}"
        put_in "${f%/hobo}" "$(newest)"
        [ ! -e "$d/brew-unlinked" ] || rm "$d/brew/bin/hobo" ;;
    uninstall) rm -rf "$d/brew/opt/hobo" "$d/brew/bin/hobo" ;;
    tap) [ $# = 1 ] || { echo "stand-in brew: unexpected arguments: $*" >&2; exit 2; }
        cat "$d/taps" 2>/dev/null || true ;;
    untap)
        [ ! -e "$d/untap-fails" ] || { echo "Error: untap failed" >&2; exit 1; }
        grep -vx "$2" "$d/taps" >"$d/taps.new" || true
        mv "$d/taps.new" "$d/taps" ;;
    *) echo "stand-in brew: unexpected arguments: $*" >&2; exit 2 ;;
esac
EOF
printf '#!/bin/bash\necho "$*" >>"$INSTALL_TEST_DATA/sudo.log"\nexec "$@"\n' >"$work/bin/sudo"
chmod +x "$work/bin/brew" "$work/bin/sudo"

# The tap's origin, and a commit that publishes VERSION to it.
origin="$work/tap.git"
publish() { # publish VERSION
    local c="$work/publish"
    rm -rf "$c"
    git clone -q "$origin" "$c" 2>/dev/null
    mkdir -p "$c/Formula"
    printf 'class Hobo < Formula\n  url "https://example.com/v%s/hobo-%s.tar.gz"\nend\n' "$1" "$1" >"$c/Formula/hobo.rb"
    git -C "$c" add -A
    git -C "$c" -c user.name=test -c user.email=test@example.com commit -q -m "hobo $1"
    git -C "$c" push -q origin HEAD:main 2>/dev/null
}

prefix="$work/prefix"
home="$work/home"
# A fresh Mac for each case: the tap cloned before VERSION was published, Homebrew's prefix
# empty, and a make install copy under PREFIX.
fresh() {
    rm -rf "$data" "$prefix" "$home" "$origin"
    mkdir -p "$data" "$prefix/bin" "$prefix/share/hobo" "$home"
    git init -q --bare -b main "$origin"
    publish 1.0.0
    git clone -q -b main "$origin" "$data/tap" 2>/dev/null
    printf '#!/bin/bash\necho 0.0.0\n' >"$prefix/bin/hobo"
    chmod +x "$prefix/bin/hobo"
    touch "$prefix/share/hobo/agent"
}
run() { # run: the script, with Homebrew's bin then PREFIX's on PATH; output in $data/out
    HOME="$home" PREFIX="$prefix" PATH="$data/brew/bin:$prefix/bin:$work/bin:/usr/bin:/bin" \
        "$script" >"$data/out" 2>&1
}
expect_release() { # expect_release VERSION
    [ "$("$data/brew/bin/hobo" --version)" = "$1" ] || { echo "Homebrew's hobo is not $1"; cat "$data/out"; return 1; }
    [ ! -e "$prefix/bin/hobo" ] && [ ! -e "$prefix/share/hobo" ] || { echo "the make install copy is still there"; return 1; }
    grep -q "hobo on PATH is now $data/brew/bin/hobo, version $1" "$data/out" || { cat "$data/out"; return 1; }
    grep -q "hash -r" "$data/out" || { echo "no word of hash -r"; return 1; }
}

no_hobo_from_homebrew() {
    fresh
    publish 1.1.0
    run || { cat "$data/out"; return 1; }
    # The pull brought the release published after the tap was cloned.
    expect_release 1.1.0
    grep -qx 'install --formula hobo-vm/tap/hobo' "$data/brew.log"
    grep -q "in place of the local build at $prefix/bin/hobo" "$data/out"
    ! grep -q '^untap' "$data/brew.log" || { echo "it removed a tap, and the test tap is not there"; return 1; }
}
check "installs the tap's newest release and removes the make install copy" no_hobo_from_homebrew

older_release() {
    fresh
    "$work/bin/brew" install --formula hobo-vm/tap/hobo
    publish 1.1.0
    run || { cat "$data/out"; return 1; }
    expect_release 1.1.0
    grep -qx 'upgrade --formula hobo-vm/tap/hobo' "$data/brew.log"
    ! grep -q '^uninstall' "$data/brew.log"
}
check "upgrades an older release from the tap" older_release

same_release() {
    fresh
    "$work/bin/brew" install --formula hobo-vm/tap/hobo
    : >"$data/brew.log"
    rm -rf "$prefix/bin/hobo" "$prefix/share/hobo"
    run || { cat "$data/out"; return 1; }
    expect_release 1.0.0
    ! grep -qE '^(install|upgrade|uninstall)' "$data/brew.log" || { cat "$data/brew.log"; return 1; }
    ! grep -q "in place of" "$data/out"
}
check "leaves the newest release as it is" same_release

other_tap() {
    fresh
    "$work/bin/brew" install --formula hobo-vm/release-test/hobo
    printf '%s\n' other/tap hobo-vm/release-test hobo-vm/tap >"$data/taps"
    run || { cat "$data/out"; return 1; }
    expect_release 1.0.0
    grep -q 'uninstalling the hobo Homebrew installed from hobo-vm/release-test' "$data/out"
    grep -qx 'uninstall --formula --force hobo' "$data/brew.log"
    [ "$(plutil -extract source.tap raw -o - "$data/brew/opt/hobo/INSTALL_RECEIPT.json")" = hobo-vm/tap ]
    # The test tap goes, after the release is in, and no other tap does.
    [ "$(grep -E '^(install|untap)' "$data/brew.log" | tail -1)" = 'untap hobo-vm/release-test' ] || { cat "$data/brew.log"; return 1; }
    [ "$(cat "$data/taps")" = "other/tap"$'\n'"hobo-vm/tap" ] || { cat "$data/taps"; return 1; }
}
check "replaces a hobo Homebrew installed from make release-test's tap, and removes that tap" other_tap

leftover_tap() { # leftover_tap NEWEST: the release is installed already, and the test tap was left
    fresh
    "$work/bin/brew" install --formula hobo-vm/tap/hobo
    [ "$1" = 1.0.0 ] || publish "$1"
    printf '%s\n' hobo-vm/release-test hobo-vm/tap >"$data/taps"
    run || { cat "$data/out"; return 1; }
    expect_release "$1"
    [ "$(cat "$data/taps")" = hobo-vm/tap ] || { cat "$data/taps"; return 1; }
    [ "$(grep -c '^untap' "$data/brew.log")" = 1 ] && grep -qx 'untap hobo-vm/release-test' "$data/brew.log"
}
check "removes a test tap left behind when the release is up to date" leftover_tap 1.0.0
check "removes a test tap left behind when the release is upgraded" leftover_tap 1.1.0

tap_stays() {
    fresh
    "$work/bin/brew" install --formula hobo-vm/release-test/hobo
    printf '%s\n' hobo-vm/release-test hobo-vm/tap >"$data/taps"
    touch "$data/untap-fails"
    run || { echo "it failed"; cat "$data/out"; return 1; }
    expect_release 1.0.0
    grep -q "could not remove the tap hobo-vm/release-test.*run brew untap hobo-vm/release-test" "$data/out" || { cat "$data/out"; return 1; }
}
check "a test tap that can't be removed is a warning, and the release is installed" tap_stays

test_tap_is_the_tap() {
    fresh
    printf '%s\n' hobo-vm/release-test >"$data/taps"
    HOBO_TAP=hobo-vm/release-test run || { cat "$data/out"; return 1; }
    ! grep -q '^untap' "$data/brew.log"
}
check "leaves the tap it installs from" test_tap_is_the_tap

failed_install() {
    fresh
    printf '%s\n' hobo-vm/release-test hobo-vm/tap >"$data/taps"
    touch "$data/brew-fails"
    ! run || { echo "it succeeded"; return 1; }
    grep -q "brew install hobo-vm/tap/hobo failed" "$data/out" || { cat "$data/out"; return 1; }
    [ -e "$prefix/bin/hobo" ] && [ -e "$prefix/share/hobo/agent" ] || { echo "the make install copy is gone"; return 1; }
    ! grep -q '^untap' "$data/brew.log" || { echo "it removed the test tap with no release installed"; return 1; }
}
check "a failed install leaves the make install copy" failed_install

unlinked_install() {
    fresh
    touch "$data/brew-unlinked"
    ! run || { echo "it succeeded"; return 1; }
    grep -q "Homebrew's $data/brew/bin/hobo is not there, not hobo 1.0.0" "$data/out" || { cat "$data/out"; return 1; }
    [ -e "$prefix/bin/hobo" ] && [ -e "$prefix/share/hobo/agent" ]
}
check "an install brew didn't link leaves the make install copy" unlinked_install

pinned_release() {
    fresh
    "$work/bin/brew" install --formula hobo-vm/tap/hobo
    publish 1.1.0
    touch "$data/brew-pinned"
    ! run || { echo "it succeeded"; return 1; }
    grep -q "Homebrew's $data/brew/bin/hobo is 1.0.0, not hobo 1.1.0" "$data/out" || { cat "$data/out"; return 1; }
    [ -e "$prefix/bin/hobo" ] && [ -e "$prefix/share/hobo/agent" ]
}
check "an upgrade that leaves an older release (pinned) leaves the make install copy" pinned_release

needs_sudo() {
    fresh
    chmod 555 "$prefix/bin"
    # The stand-in sudo runs as this user, so it makes the folder writable as root would find it.
    printf '#!/bin/bash\necho "$*" >>"$INSTALL_TEST_DATA/sudo.log"\nchmod 755 %q\nexec "$@"\n' "$prefix/bin" >"$work/bin/sudo"
    run || { cat "$data/out"; return 1; }
    expect_release 1.0.0
    grep -q "^sh -c rm -f '$prefix/bin/hobo'" "$data/sudo.log"
}
check "removes a copy it can't write to with sudo" needs_sudo

old_local_bin() {
    fresh
    mkdir -p "$home/.local/bin"
    touch "$home/.local/bin/hobo"
    run || { cat "$data/out"; return 1; }
    [ ! -e "$home/.local/bin/hobo" ]
}
check "removes the hobo older builds put in ~/.local/bin" old_local_bin

# $1: the folder of skills that has hobo's, .claude or .agents.
refreshes_skill() {
    fresh
    mkdir -p "$home/$1/skills/hobo"
    printf -- '---\nhobo-version: 0.0.0\n---\n' >"$home/$1/skills/hobo/SKILL.md"
    run || { cat "$data/out"; return 1; }
    grep -qx 'skill install' "$data/hobo.log"
}
check "refreshes hobo's skill when Claude Code's is installed" refreshes_skill .claude
check "refreshes hobo's skill when Codex's and Antigravity's is installed" refreshes_skill .agents

older_release() {
    fresh
    touch "$data/hobo-has-no-skill"
    mkdir -p "$home/.claude/skills/hobo"
    printf -- '---\nhobo-version: 0.0.0\n---\n' >"$home/.claude/skills/hobo/SKILL.md"
    run || { cat "$data/out"; return 1; }
    grep -qx 'claude install' "$data/hobo.log" && ! grep -q 'could not refresh' "$data/out"
}
check "refreshes the skill with a release from before hobo skill" older_release

no_skill() {
    fresh
    run || { cat "$data/out"; return 1; }
    ! grep -q 'skill' "$data/hobo.log"
}
check "leaves the skill alone when none is installed" no_skill

others_skill() {
    fresh
    mkdir -p "$home/.agents/skills/hobo"
    printf -- '---\nname: hobo\n---\n' >"$home/.agents/skills/hobo/SKILL.md"
    run || { cat "$data/out"; return 1; }
    ! grep -q 'skill' "$data/hobo.log"
}
check "leaves a hobo skill alone that hobo didn't write" others_skill

prefix_is_homebrews() {
    fresh
    ! HOME="$home" PREFIX="$data/brew" PATH="$work/bin:/usr/bin:/bin" "$script" >"$data/out" 2>&1 || return 1
    grep -q "PREFIX is Homebrew's own prefix" "$data/out"
}
check "refuses a PREFIX that is Homebrew's own" prefix_is_homebrews

[ "$failures" = 0 ] || { echo "$failures failed"; exit 1; }
