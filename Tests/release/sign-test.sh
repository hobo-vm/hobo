#!/bin/bash
# Test of how `make sign` signs the staged tree, from its commands (make -n, so nothing is built or
# signed): bin/hobo and the macOS guests' binaries with the hardened runtime, bin/hobo with the
# virtualization entitlement, and a secure timestamp under a named identity, which notarization needs,
# but not ad hoc, where codesign can't make one. With none named, the keychain's Developer ID signs,
# without a timestamp, and ad hoc is what is left when there is none. A stand-in for security has the
# keychain's identities.
#
# Usage: sign-test.sh

set -u
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

failures=0
check() { # check NAME COMMAND...
    local name="$1"
    shift
    if "$@"; then
        echo "ok    $name"
    else
        echo "FAIL  $name"
        failures=$((failures + 1))
    fi
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
cat >"$work/bin/security" <<'EOF'
#!/bin/bash
[ "$*" = "find-identity -v -p codesigning" ] && cat "$SIGN_TEST_IDENTITIES"
EOF
chmod +x "$work/bin/security"
export PATH="$work/bin:$PATH" SIGN_TEST_IDENTITIES="$work/identities"
unset HOBO_SIGN_IDENTITY MAKEFLAGS MFLAGS MAKEOVERRIDES

# signs [VARIABLE=VALUE]: the codesign commands make sign runs, given that
signs() { make -s -n -C "$root" sign "$@" | grep '^codesign ' | tr -s ' '; }

# signed_as ARGUMENTS: the commands expected, with these for the identity
signed_as() {
    printf '%s\n' \
        "codesign --force --options runtime --sign $1 .build/hobo/share/hobo/hobo-ui .build/hobo/share/hobo/hobo-agent-darwin" \
        "codesign --force --options runtime --sign $1 --entitlements entitlements.plist .build/hobo/bin/hobo"
}

dev_id="Developer ID Application: Someone - Else (BBBBBBBBBB)"
first=1111111111111111111111111111111111111111
second=2222222222222222222222222222222222222222
cat >"$SIGN_TEST_IDENTITIES" <<EOF
  1) 0000000000000000000000000000000000000000 "Apple Development: Someone (AAAAAAAAAA)"
  2) $first "$dev_id"
  3) $second "$dev_id"
     3 valid identities found
EOF
check "a named identity, with a \"-\" word in its name, signs every file with the runtime and a timestamp" \
    [ "$(signs HOBO_SIGN_IDENTITY="$dev_id")" = "$(signed_as "\"$dev_id\" --timestamp")" ]
check "one named in the environment does too" \
    [ "$(HOBO_SIGN_IDENTITY="$dev_id" signs)" = "$(signed_as "\"$dev_id\" --timestamp")" ]
check "with none named, the keychain's first Developer ID signs, with no timestamp" \
    [ "$(signs)" = "$(signed_as "\"$first\" --timestamp=none")" ]
check "an empty name is none" [ "$(HOBO_SIGN_IDENTITY='' signs)" = "$(signed_as "\"$first\" --timestamp=none")" ]
check "\"-\" signs ad hoc, whatever the keychain has, with no timestamp" \
    [ "$(signs HOBO_SIGN_IDENTITY=-)" = "$(signed_as '"-"')" ]
cat >"$SIGN_TEST_IDENTITIES" <<EOF
  1) 0000000000000000000000000000000000000000 "Apple Development: Someone (AAAAAAAAAA)"
     1 valid identities found
EOF
check "with no Developer ID in the keychain, it signs ad hoc" [ "$(signs)" = "$(signed_as '"-" --timestamp=none')" ]

echo
if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
