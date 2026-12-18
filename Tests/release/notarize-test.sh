#!/bin/bash
# Test of scripts/notarize.sh: that it sends Apple every Mach-O file of the tarball and only those,
# that it refuses before sending one that isn't signed as notarization needs (a Developer ID, the
# hardened runtime, a secure timestamp), and that it fails, with the notary log, unless Apple
# accepts the submission. Stand-ins for xcrun (notarytool) and codesign; the tarball's Mach-O files
# are copies of /usr/bin/true.
#
# Usage: notarize-test.sh

set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
notarize="$(cd "$here/../.." && pwd)/scripts/notarize.sh"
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
export NOTARIZE_TEST_DATA="$data"
export PATH="$work/bin:$PATH"
# xcrun notarytool: history fails while $data/no-profile is there; submit logs the profile and
# the zip's files, and prints $data/status as the submission's status; log logs its id.
cat >"$work/bin/xcrun" <<'EOF'
#!/bin/bash
[ "$1" = notarytool ] || exit 2
case "$2" in
    history) [ ! -e "$NOTARIZE_TEST_DATA/no-profile" ] ;;
    submit)
        echo "profile $5" >>"$NOTARIZE_TEST_DATA/xcrun.log"
        unzip -Z1 "$3" | grep -v '/$' | sort | sed 's/^/sent /' >>"$NOTARIZE_TEST_DATA/xcrun.log"
        status=$(cat "$NOTARIZE_TEST_DATA/status")
        printf '{"id":"1234-abcd","status":"%s","message":"done"}\n' "$status"
        [ "$status" = Accepted ] ;;
    log) echo "log $3" >>"$NOTARIZE_TEST_DATA/xcrun.log"; echo "the notary log" ;;
    *) exit 2 ;;
esac
EOF
# codesign: --verify passes, and -dvv prints a Developer ID signature with the hardened runtime and
# a timestamp, for each file but one named in $data/unsigned, $data/adhoc, $data/no-runtime or
# $data/no-timestamp.
cat >"$work/bin/codesign" <<'EOF'
#!/bin/bash
file="${*: -1}"
name=$(basename "$file")
is() { grep -qx "$name" "$NOTARIZE_TEST_DATA/$1" 2>/dev/null; }
case "$1" in
    --verify) ! is unsigned ;;
    -dvv)
        flags="0x10000(runtime)"
        ! is no-runtime || flags="0x0(none)"
        echo "CodeDirectory v=20500 size=100 flags=$flags hashes=1+1 location=embedded"
        if is adhoc; then echo "Signature=adhoc"; else
            echo "Authority=Developer ID Application: Someone (BBBBBBBBBB)"
            echo "Authority=Developer ID Certification Authority"
        fi
        is no-timestamp || echo "Timestamp=Dec 18, 2026 at 9:00:00 AM"
        exit 0 ;;
esac
EOF
chmod +x "$work/bin/xcrun" "$work/bin/codesign"

# tarball [WITHOUT]: makes $work/hobo.tar.gz as package.sh lays it out, leaving WITHOUT out
tarball() {
    local t="$work/tree/hobo-1.0.0"
    rm -rf "$work/tree"
    mkdir -p "$t/bin" "$t/share/hobo/Signs"
    cp /usr/bin/true "$t/bin/hobo"
    cp /usr/bin/true "$t/share/hobo/hobo-ui"
    cp /usr/bin/true "$t/share/hobo/hobo-agent-darwin"
    echo linux >"$t/share/hobo/hobo-agent-linux"
    echo svg >"$t/share/hobo/Signs/camp-here.svg"
    echo license >"$t/LICENSE"
    [ -z "${1:-}" ] || rm "$t/$1"
    tar -czf "$work/hobo.tar.gz" -C "$work/tree" hobo-1.0.0
}
reset() {
    rm -f "${data:?}"/*
    echo Accepted >"$data/status"
    tarball
    unset HOBO_NOTARY_PROFILE
}
run() { "$notarize" "$@" >"$work/out.log" 2>&1; }
said() { grep -qF -- "$1" "$work/out.log" || { cat "$work/out.log"; return 1; }; }
nothing_sent() { ! grep -q '^sent' "$data/xcrun.log" 2>/dev/null; }

reset
run "$work/hobo.tar.gz"
check "a signed tarball that Apple accepts notarizes" [ $? = 0 ]
check "and it says so" said "notarize: accepted (1234-abcd)"
check "it sends the tarball's Mach-O files and nothing else, with the profile notary by default" \
    [ "$(cat "$data/xcrun.log")" = "$(printf '%s\n' 'profile notary' 'sent hobo-1.0.0/bin/hobo' \
        'sent hobo-1.0.0/share/hobo/hobo-agent-darwin' 'sent hobo-1.0.0/share/hobo/hobo-ui')" ]

reset
HOBO_NOTARY_PROFILE=other run "$work/hobo.tar.gz"
check "HOBO_NOTARY_PROFILE names the profile" grep -qx "profile other" "$data/xcrun.log"

reset
echo Invalid >"$data/status"
run "$work/hobo.tar.gz"
check "a submission Apple finds invalid fails" [ $? = 1 ]
check "and it says so" said "Apple didn't accept the submission 1234-abcd: Invalid"
check "and prints the notary log" said "the notary log"

for what in unsigned adhoc no-runtime no-timestamp; do
    reset
    echo hobo-ui >"$data/$what"
    run "$work/hobo.tar.gz"
    check "a binary that is $what fails" [ $? = 1 ]
    check "and names it" said "hobo-1.0.0/share/hobo/hobo-ui"
    check "and nothing is sent" nothing_sent
done

reset
tarball bin/hobo
run "$work/hobo.tar.gz"
check "a tarball with no bin/hobo fails" said "has no bin/hobo"
check "and nothing is sent" nothing_sent

reset
run "$work/missing.tar.gz"
check "a missing tarball fails" said "no $work/missing.tar.gz"

reset
run check
check "check passes with a profile that works" [ $? = 0 ]
touch "$data/no-profile"
run check
check "check fails without one" [ $? = 1 ]
check "and says how to make it" said "xcrun notarytool store-credentials notary"

echo
if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
