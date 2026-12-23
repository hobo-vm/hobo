#!/bin/bash
# Test of scripts/build-test-needed.sh, which says whether a change needs the from-scratch OS builds,
# and of the list of paths in CONTRIBUTING.md that it reads. The script runs in a small repo.
#
# Usage: build-test-needed-test.sh

set -u
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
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

# --- the list ---

paths=$("$repo_root/scripts/build-test-needed.sh" --paths)
unmatched=$(while IFS= read -r path; do
    [ -n "$(git -C "$repo_root" ls-files -- "$path")" ] || echo "$path"
done <<<"$paths")
check "every path in CONTRIBUTING.md's list matches a file (not: ${unmatched:-none})" [ -z "$unmatched" ]
check "the list is read past the first line of an entry" grep -qx 'Plugins/HoboAgentPlugin' <<<"$paths"
check "to its last entry" grep -qx 'Tests/HoboVMTests/OSBuildTests.swift' <<<"$paths"

# --- the script ---

repo="$work/repo"
mkdir -p "$repo/scripts" "$repo/setup"
cp "$repo_root/scripts/build-test-needed.sh" "$repo/scripts/"
cat >"$repo/CONTRIBUTING.md" <<'MD'
Not in the list: `other.txt`
<!-- build-test-paths:start -->
- Creating: `create.swift`,
  `*Bundle.swift`
- Setup: `setup`
<!-- build-test-paths:end -->
- Nor is this: `other.txt`
MD
touch "$repo/create.swift" "$repo/MacBundle.swift" "$repo/setup/a.sh" "$repo/other.txt"
g() { git -C "$repo" "$@"; }
g init -q -b main
g config user.name test
g config user.email test@example.com
g add -A
g commit -q -m first
first=$(g rev-parse HEAD)
g update-ref refs/remotes/origin/main "$first"
# needed STATUS OUTPUT [SINCE]
needed() {
    local out status=0
    out=$("$repo/scripts/build-test-needed.sh" ${3:+"$3"} 2>"$work/err.log") || status=$?
    echo "exit $status: $out"
    [ "$status" = "$1" ] && [ "$out" = "$2" ]
}

check "no change needs no build tests" needed 1 ""
echo x >>"$repo/other.txt"
g commit -q -a -m other
check "nor does one to a file that isn't listed" needed 1 ""
touch "$repo/NewBundle.swift" "$repo/new.txt"
check "a new file that is listed does, before it is added" needed 0 "NewBundle.swift"
rm "$repo/NewBundle.swift" "$repo/new.txt"
echo x >>"$repo/setup/a.sh"
check "an uncommitted change to a listed folder's file does" needed 0 "setup/a.sh"
g commit -q -a -m setup
check "and a committed one" needed 0 "setup/a.sh"
check "since the commit named" needed 1 "" "$(g rev-parse HEAD)"
g mv MacBundle.swift elsewhere.swift
g commit -q -m move
check "a listed file that is moved away counts, by its old name" needed 0 "$(printf 'MacBundle.swift\nsetup/a.sh')"
check "a commit that isn't here is a doubt, not a no" needed 2 "" 0123456789abcdef0123456789abcdef01234567
g update-ref -d refs/remotes/origin/main
check "so is no origin/main to compare with" needed 2 ""
echo "no list" >"$repo/CONTRIBUTING.md"
check "and a CONTRIBUTING.md without the list" needed 2 "" "$first"

echo
if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
