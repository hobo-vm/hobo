#!/bin/bash
# Notarize a release's tarball with Apple, for scripts/release.sh. Usage:
#   notarize.sh check          check that the notary credentials work, before a release's tests
#   notarize.sh <tarball>      notarize the Mach-O files in the tarball (scripts/package.sh's)
#
# The credentials are a notarytool keychain profile on the release Mac, never a file in the repo:
# HOBO_NOTARY_PROFILE names it, `notary` by default: nothing in a profile is hobo's, so one serves
# every app the team notarizes. Make it once with
#   xcrun notarytool store-credentials notary --apple-id <Apple ID> --team-id <team ID>
# and an app-specific password from appleid.apple.com.
#
# The files notarized are the ones the tarball holds, so what Apple accepts is what ships. Each
# must be signed with a Developer ID, the hardened runtime and a secure timestamp (`make sign`
# with HOBO_SIGN_IDENTITY), which is checked here before anything is sent. A bare binary can't be
# stapled, so Gatekeeper looks the notarization up online when a downloaded hobo first runs.
# Exits non-zero, saying why, when Apple doesn't accept them, with the notary log when there is one.
set -euo pipefail

PROFILE="${HOBO_NOTARY_PROFILE:-notary}"

die() { echo "notarize: $*" >&2; exit 1; }

[ $# = 1 ] || die "usage: notarize.sh check | notarize.sh <tarball>"

if [ "$1" = check ]; then
    xcrun notarytool history --keychain-profile "$PROFILE" > /dev/null \
        || die "the notarytool keychain profile '${PROFILE}' doesn't work; make it with: xcrun notarytool store-credentials ${PROFILE} --apple-id <Apple ID> --team-id <team ID>"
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
ditto -c -k "$work/submit" "$zip"
echo "notarize: sending ${machos[*]} to Apple's notary service (profile ${PROFILE}); this takes a few minutes"
# notarytool exits non-zero for an Invalid or Rejected submission too; its status says which.
xcrun notarytool submit "$zip" --keychain-profile "$PROFILE" --wait --output-format json \
    > "$work/result.json" || true
status=$(plutil -extract status raw -o - "$work/result.json" 2> /dev/null || true)
id=$(plutil -extract id raw -o - "$work/result.json" 2> /dev/null || true)
if [ "$status" != Accepted ]; then
    cat "$work/result.json" >&2
    [ -z "$id" ] || xcrun notarytool log "$id" --keychain-profile "$PROFILE" >&2 || true
    die "Apple didn't accept the submission${id:+ ${id}}: ${status:-no status}"
fi
echo "notarize: accepted (${id})"
