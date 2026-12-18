#!/bin/bash
# Test of how `make sign` signs the staged tree, from its commands (make -n, so nothing is built or
# signed): bin/hobo and the macOS guests' binaries with the hardened runtime, bin/hobo with the
# virtualization entitlement, and a secure timestamp under an identity, which notarization needs,
# but not ad hoc, where codesign can't make one.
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

# signs IDENTITY: the codesign commands make sign runs with HOBO_SIGN_IDENTITY=IDENTITY
signs() { make -s -n -C "$root" sign HOBO_SIGN_IDENTITY="$1" | grep '^codesign ' | tr -s ' '; }

dev_id="Developer ID Application: Someone - Else (BBBBBBBBBB)"
check "under an identity, with a \"-\" word in its name, every file has the runtime and a timestamp" \
    [ "$(signs "$dev_id")" = "$(printf '%s\n' \
        "codesign --force --sign \"$dev_id\" --options runtime --timestamp .build/hobo/share/hobo/hobo-ui .build/hobo/share/hobo/hobo-agent-darwin" \
        "codesign --force --sign \"$dev_id\" --options runtime --timestamp --entitlements entitlements.plist .build/hobo/bin/hobo")" ]
check "ad hoc, every file has the runtime and no timestamp" \
    [ "$(signs -)" = "$(printf '%s\n' \
        'codesign --force --sign "-" --options runtime .build/hobo/share/hobo/hobo-ui .build/hobo/share/hobo/hobo-agent-darwin' \
        'codesign --force --sign "-" --options runtime --entitlements entitlements.plist .build/hobo/bin/hobo')" ]

echo
if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
