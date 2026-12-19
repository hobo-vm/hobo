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
# xcrun notarytool: history logs its arguments, and fails while $data/no-sign-in is there; submit
# logs how it signed in (--key, --key-id, --issuer) and the zip's files, and prints $data/status as
# the submission's status; log logs its id.
cat >"$work/bin/xcrun" <<'EOF'
#!/bin/bash
[ "$1" = notarytool ] || exit 2
case "$2" in
    history)
        echo "history ${*:3}" >>"$NOTARIZE_TEST_DATA/xcrun.log"
        [ ! -e "$NOTARIZE_TEST_DATA/no-sign-in" ] ;;
    submit)
        echo "key $5 key-id $7 issuer $9" >>"$NOTARIZE_TEST_DATA/xcrun.log"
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

# tarball [WITHOUT]: makes $work/hobo.tar.gz as package.sh lays it out, leaving WITHOUT out. Its
# bin/hobo has an extended attribute, as files can have in some sessions (com.apple.provenance),
# which the zip sent to Apple must not turn into a ._hobo file.
tarball() {
    local t="$work/tree/hobo-1.0.0"
    rm -rf "$work/tree"
    mkdir -p "$t/bin" "$t/share/hobo/Signs"
    cp /usr/bin/true "$t/bin/hobo"
    xattr -w dev.hobo.test value "$t/bin/hobo"
    cp /usr/bin/true "$t/share/hobo/hobo-ui"
    cp /usr/bin/true "$t/share/hobo/hobo-agent-darwin"
    echo linux >"$t/share/hobo/hobo-agent-linux"
    echo svg >"$t/share/hobo/Signs/camp-here.svg"
    echo license >"$t/LICENSE"
    [ -z "${1:-}" ] || rm "$t/$1"
    tar -czf "$work/hobo.tar.gz" -C "$work/tree" hobo-1.0.0
}
# The App Store Connect key's settings and key file, laid out as on the release Mac.
asc="$work/asc"
mkdir -p "$asc/app-store-connect"
export ASC_ENV="$asc/app-store-connect.env"
reset() {
    rm -f "${data:?}"/*
    echo Accepted >"$data/status"
    tarball
    printf 'ASC_KEY_ID=KEY123\nASC_ISSUER_ID=issuer-uuid\n' >"$ASC_ENV"
    echo key >"$asc/app-store-connect/AuthKey_KEY123.p8"
}
run() { "$notarize" "$@" >"$work/out.log" 2>&1; }
said() { grep -qF -- "$1" "$work/out.log" || { cat "$work/out.log"; return 1; }; }
nothing_sent() { ! grep -q '^sent' "$data/xcrun.log" 2>/dev/null; }

reset
run "$work/hobo.tar.gz"
check "a signed tarball that Apple accepts notarizes" [ $? = 0 ]
check "and it says so" said "notarize: accepted (1234-abcd)"
check "it sends the tarball's Mach-O files and nothing else, signed in with ASC_ENV's key" \
    [ "$(cat "$data/xcrun.log")" = "$(printf '%s\n' \
        "key $asc/app-store-connect/AuthKey_KEY123.p8 key-id KEY123 issuer issuer-uuid" \
        'sent hobo-1.0.0/bin/hobo' 'sent hobo-1.0.0/share/hobo/hobo-agent-darwin' \
        'sent hobo-1.0.0/share/hobo/hobo-ui')" ]

reset
rm "$ASC_ENV"
run "$work/hobo.tar.gz"
check "with no ASC_ENV file it fails" said "$ASC_ENV is missing"
check "and nothing is sent" nothing_sent

reset
echo 'ASC_KEY_ID=KEY123' >"$ASC_ENV"
run "$work/hobo.tar.gz"
check "an ASC_ENV without the issuer fails" said "must set ASC_KEY_ID and ASC_ISSUER_ID"
check "and nothing is sent" nothing_sent

reset
rm "$asc/app-store-connect/AuthKey_KEY123.p8"
run "$work/hobo.tar.gz"
check "a missing key file fails, naming it" said "$asc/app-store-connect/AuthKey_KEY123.p8 is missing"
check "and nothing is sent" nothing_sent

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
check "check passes with a key that signs in" [ $? = 0 ]
check "and it signs in with ASC_ENV's key" grep -qxF \
    "history --key $asc/app-store-connect/AuthKey_KEY123.p8 --key-id KEY123 --issuer issuer-uuid" "$data/xcrun.log"
touch "$data/no-sign-in"
run check
check "check fails with one that doesn't" [ $? = 1 ]
check "and names the key" said "with the App Store Connect API key KEY123"

echo
if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
