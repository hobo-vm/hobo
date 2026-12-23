#!/bin/bash
# Whether a change needs `make build-test`, the from-scratch OS builds, which the normal run of the
# VM tests leaves out: whether anything they cover differs between the commit SINCE and this
# checkout, uncommitted edits and new files included. What they cover is the list in CONTRIBUTING.md
# ("The build tests"), between its build-test-paths markers: git pathspecs in backquotes, on lines
# that start with "- ". That list is the only copy.
#
# Prints the changed files, and exits 0 when the tests are needed, 1 when they aren't, and 2 when it
# can't tell (a commit that isn't here, no list), which scripts/ci.sh takes as needed.
#
# Usage: build-test-needed.sh [SINCE]     (default: where this branch left origin/main)
#        build-test-needed.sh --paths     print the list
set -u
cd "$(dirname "$0")/.." || exit 2

die() { echo "build-test-needed: $*" >&2; exit 2; }

paths=()
while IFS= read -r path; do paths+=("$path"); done < <(
    sed -n '/<!-- build-test-paths:start -->/,/<!-- build-test-paths:end -->/p' CONTRIBUTING.md |
        awk '/^- / { item = 1 } /^[^ -]/ { item = 0 } item' | grep -oE '`[^`]+`' | tr -d '`'
)
[ "${#paths[@]}" -gt 0 ] || die "no list of paths in CONTRIBUTING.md"
if [ "${1:-}" = --paths ]; then
    printf '%s\n' "${paths[@]}"
    exit
fi

since=${1:-$(git merge-base origin/main HEAD)}
[ -n "$since" ] || die "no origin/main to compare with: name a commit"
changed=$(git diff --name-only --no-renames "$since" -- "${paths[@]}") || die "couldn't compare with ${since}"
# git diff leaves out a new file until it is added.
new=$(git ls-files --others --exclude-standard -- "${paths[@]}") || die "couldn't list the new files"
changed+=${new:+${changed:+$'\n'}$new}
[ -n "$changed" ] || exit 1
echo "$changed"
