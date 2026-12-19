#!/bin/bash
# Notarize a release's tarball with Apple, for scripts/release.sh. Usage:
#   notarize.sh check          check that the notary credentials work, before a release's tests
#   notarize.sh <tarball>      notarize the Mach-O files in the tarball (scripts/package.sh's)
#
# It signs in with the App Store Connect API key the developer's apps share, never a keychain
# profile, which can't be read while the Mac's screen is locked: ASC_ENV names a file that sets
# ASC_KEY_ID and ASC_ISSUER_ID (~/.config/gsquared-beta/app-store-connect.env by default), and the
# key is app-store-connect/AuthKey_<ASC_KEY_ID>.p8 beside it. Neither is in the repo.
#
# The files notarized are the ones the tarball holds, so what Apple accepts is what ships. Each
# must be signed with a Developer ID, the hardened runtime and a secure timestamp (`make sign`
# with HOBO_SIGN_IDENTITY), which is checked here before anything is sent. A bare binary can't be
# stapled, so Gatekeeper looks the notarization up online when a downloaded hobo first runs.
# Exits non-zero, saying why, when Apple doesn't accept them, with the notary log when there is one.
set -euo pipefail

ASC_ENV="${ASC_ENV:-$HOME/.config/gsquared-beta/app-store-connect.env}"

die() { echo "notarize: $*" >&2; exit 1; }

[ $# = 1 ] || die "usage: notarize.sh check | notarize.sh <tarball>"

# Sets `key`, the arguments that sign notarytool in.
credentials() {
    [ -r "$ASC_ENV" ] || die "$ASC_ENV is missing: it sets ASC_KEY_ID and ASC_ISSUER_ID, for the App Store Connect API key that notarizes a release"
    ASC_KEY_ID="" ASC_ISSUER_ID=""
    # shellcheck disable=SC1090
    . "$ASC_ENV"
    [ -n "$ASC_KEY_ID" ] && [ -n "$ASC_ISSUER_ID" ] || die "$ASC_ENV must set ASC_KEY_ID and ASC_ISSUER_ID"
    local file
    file="$(dirname "$ASC_ENV")/app-store-connect/AuthKey_${ASC_KEY_ID}.p8"
    [ -r "$file" ] || die "$file is missing: the App Store Connect API key that notarizes a release"
    key=(--key "$file" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID")
}
credentials

if [ "$1" = check ]; then
    xcrun notarytool history "${key[@]}" > /dev/null \
        || die "couldn't sign in to Apple's notary service with the App Store Connect API key ${ASC_KEY_ID}"
    exit 0
fi

tarball=$1
[ -f "$tarball" ] || die "no $tarball"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/tree" "$work/submit"
tar -xzf "$tarball" -C "$work/tree"

# Every Mach-O file in the tarball, by path inside it.
machos=()
while IFS= read -r -d '' f; do
    if file -b "$f" | grep -q '^Mach-O'; then machos+=("${f#"$work/tree/"}"); fi
done < <(find "$work/tree" -type f -print0)
[ ${#machos[@]} -gt 0 ] || die "$tarball has no Mach-O files"
printf '%s\n' "${machos[@]}" | grep -q '/bin/hobo$' || die "$tarball has no bin/hobo"

for f in "${machos[@]}"; do
    path="$work/tree/$f"
    codesign --verify --strict "$path" 2> /dev/null || die "$f isn't validly signed"
    info=$(codesign -dvv "$path" 2>&1)
    grep -q '^Authority=Developer ID Application:' <<< "$info" \
        || die "$f isn't signed with a Developer ID Application identity: run make sign with HOBO_SIGN_IDENTITY"
    grep -q '^CodeDirectory .*flags=.*runtime' <<< "$info" || die "$f isn't signed with the hardened runtime"
    grep -q '^Timestamp=' <<< "$info" || die "$f has no secure timestamp"
    mkdir -p "$work/submit/$(dirname "$f")"
    cp -p "$path" "$work/submit/$f"
done

zip="$work/hobo.zip"
# --norsrc --noextattr keep ditto from adding ._ files for extended attributes, which macOS can put
# on every file a session makes (com.apple.provenance). A Mach-O file's signature is inside it.
ditto -c -k --norsrc --noextattr "$work/submit" "$zip"
echo "notarize: sending ${machos[*]} to Apple's notary service (key ${ASC_KEY_ID}); this takes a few minutes"
# notarytool exits non-zero for an Invalid or Rejected submission too; its status says which.
xcrun notarytool submit "$zip" "${key[@]}" --wait --output-format json \
    > "$work/result.json" || true
status=$(plutil -extract status raw -o - "$work/result.json" 2> /dev/null || true)
id=$(plutil -extract id raw -o - "$work/result.json" 2> /dev/null || true)
if [ "$status" != Accepted ]; then
    cat "$work/result.json" >&2
    [ -z "$id" ] || xcrun notarytool log "$id" "${key[@]}" >&2 || true
    die "Apple didn't accept the submission${id:+ ${id}}: ${status:-no status}"
fi
echo "notarize: accepted (${id})"
