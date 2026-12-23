#!/bin/bash
# Test of scripts/changelog.sh, and of the merge that keeps ChangeLog.md from conflicting:
# a copy of the script and of .gitattributes in a small repo of its own, merged as a
# worktree's branch is (fast-forward, or else a merge commit), with stand-ins for `bd` and
# `gh` that answer from JSON files.
#
# Usage: changelog-test.sh

set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$here/../.." && pwd)"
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

mkdir "$work/bin" "$work/data"
export CHANGELOG_TEST_DATA="$work/data"
export PATH="$work/bin:$PATH"
cat >"$work/bin/bd" <<'EOF'
#!/bin/bash
[ "$*" = "list --status closed --limit 0 --json" ] && exec cat "$CHANGELOG_TEST_DATA/closed.json"
echo "stand-in bd: unexpected arguments: $*" >&2
exit 2
EOF
# gh answers `gh issue list ... --jq FILTER` with FILTER applied to issues.json.
cat >"$work/bin/gh" <<'EOF'
#!/bin/bash
filter=""
while [ $# -gt 0 ]; do
    [ "$1" = --jq ] && filter="$2"
    shift
done
exec jq -r "$filter" "$CHANGELOG_TEST_DATA/issues.json"
EOF
chmod +x "$work/bin/bd" "$work/bin/gh"

repo="$work/repo"
mkdir -p "$repo/scripts"
cp "$repo_root/scripts/changelog.sh" "$repo/scripts/"
cp "$repo_root/.gitattributes" "$repo/"
changelog="$repo/scripts/changelog.sh"
g() { git -C "$repo" -c user.name=test -c user.email=test@example.com "$@"; }
cat >"$repo/ChangeLog.md" <<'EOF'
# Changelog

About this file.

## Unreleased

### Added

- An old thing (t-1)

### Changed

### Fixed

- An old fix (t-2)
EOF
echo "t-3  tests" >"$repo/ChangeLog-skip"
g init --quiet -b main
g add -A
g commit --quiet -m first

# add_entry CATEGORY TEXT: TEXT at the end of CATEGORY's list under Unreleased, as a session adds it
add_entry() {
    awk -v category="### $1" -v entry="$2" '
        (/^## / || /^### /) && inside && !added { print entry; print ""; added = 1 }
        /^## / { unreleased = ($0 == "## Unreleased"); inside = 0 }
        /^### / { inside = unreleased && ($0 == category) }
        inside && /^$/ && last ~ /^- / { next }
        { print; last = $0 }
        END { if (inside && !added) print entry }
    ' "$repo/ChangeLog.md" >"$work/log.new" && cp "$work/log.new" "$repo/ChangeLog.md"
}
# branch_with NAME CATEGORY TEXT: a branch from main whose one commit adds that entry
branch_with() {
    g checkout --quiet -b "$1" main && add_entry "$2" "$3" && g commit --quiet -am "$1" && g checkout --quiet main
}
# merge NAME: as a worktree's branch is merged
merge() { g merge -q --ff-only "$1" 2>/dev/null || g merge -q --no-ff --no-edit "$1"; }
count() { grep -cF -- "$1" "$repo/ChangeLog.md"; }
section() { "$changelog" notes "$1"; }

# --- three branches, one entry each ---

three_merge() {
    branch_with a Added "- From a (t-10)" && branch_with b Added "- From b (t-11)" && branch_with c Added "- From c (t-12)" &&
        echo "t-13  from main" >>"$repo/ChangeLog-skip" && g commit --quiet -am skip-main &&
        g checkout --quiet b && echo "t-14  from b" >>"$repo/ChangeLog-skip" && g commit --quiet -am skip-b && g checkout --quiet main &&
        merge a && merge b && merge c &&
        [ "$(count "(t-10)")" = 1 ] && [ "$(count "(t-11)")" = 1 ] && [ "$(count "(t-12)")" = 1 ] &&
        [ "$(count "- An old thing (t-1)")" = 1 ] &&
        [ "$(grep -c . "$repo/ChangeLog-skip")" = 3 ] && [ -z "$(g status --porcelain)" ]
}
check "three branches that each add an entry merge with all three there, none twice, and no conflict" three_merge
all_added() { [ "$(section Unreleased | grep -c '^- From')" = 3 ] && section Unreleased | sed -n 1p | grep -qx '### Added'; }
check "and all three are under Unreleased's Added" all_added

# --- release ---

unreleased_empty() {
    [ "$(sed -n '/^## Unreleased$/,/^## 1.0.0/p' "$repo/ChangeLog.md" | grep -v '^$' | tr '\n' '|')" = \
        "## Unreleased|### Added|### Changed|### Fixed|## 1.0.0 - 2026-02-03|" ] && [ -z "$(section Unreleased)" ]
}
released() {
    "$changelog" release 1.0.0 2026-02-03 &&
        [ "$(section 1.0.0 | grep -v '^$' | tr '\n' '|')" = \
            "### Added|- An old thing (t-1)|- From a (t-10)|- From b (t-11)|- From c (t-12)|### Fixed|- An old fix (t-2)|" ] &&
        unreleased_empty && sed -n 3p "$repo/ChangeLog.md" | grep -qx "About this file."
}
check "release makes Unreleased the version's section, without the empty Changed, and starts an empty Unreleased" released
check "a second release of the same version is refused" sh -c "'$changelog' release 1.0.0 2>&1 | grep -qF 'already has a section for 1.0.0'"
check "and so is a version that is not one" sh -c "! '$changelog' release 1.0 2>/dev/null"
check "notes of a version that has no section fails" sh -c "! '$changelog' notes 3.0.0 2>/dev/null"
g commit --quiet -am "release 1.0.0"

# --- an entry from a branch started before a release, merged after it ---

g checkout --quiet -b late main~1
add_entry Added "- Came late (t-20)"
g commit --quiet -am late
g checkout --quiet main
g tag v1.0.0
merge late >/dev/null
check "a branch from before the release merges its entry into the released section, which is where git puts it" \
    sh -c "'$changelog' notes 1.0.0 | grep -qF '(t-20)'"
sed -i '' 's/^- An old fix (t-2)$/- An old fix, reworded (t-2)/' "$repo/ChangeLog.md"
add_entry Fixed "- A new fix (t-21)"
g commit --quiet -am more
late_moves() {
    "$changelog" release 1.1.0 2026-03-04 &&
        [ "$(section 1.1.0 | grep -v '^$' | tr '\n' '|')" = "### Added|- Came late (t-20)|### Fixed|- A new fix (t-21)|" ] &&
        [ "$(section 1.0.0 | grep -v '^$' | tr '\n' '|')" = \
            "### Added|- An old thing (t-1)|- From a (t-10)|- From b (t-11)|- From c (t-12)|### Fixed|- An old fix, reworded (t-2)|" ]
}
check "the next release takes it, and leaves the released section as it was, reworded entry and all" late_moves
g commit --quiet -am "release 1.1.0"
g tag v1.1.0
today() { "$changelog" release 1.0.1 && grep -qx "## 1.0.1 - $(date +%Y-%m-%d)" "$repo/ChangeLog.md" && [ "$(section 1.0.1)" = "No visible changes." ]; }
check "a release with no entries says so, dated today" today
# A category of the project's own under Unreleased, and an entry merged late into a released
# section as the only one of its category there.
awk '/^## 1\.0\.1 / { print "### Removed\n\n- A thing is gone (t-41)\n" }
     /^## 1\.0\.0 / { print "### Changed\n\n- Changed late (t-40)\n" }
     { print }' "$repo/ChangeLog.md" >"$work/log.new" && cp "$work/log.new" "$repo/ChangeLog.md"
other_categories() {
    "$changelog" release 1.2.0 2026-04-05 &&
        [ "$(section 1.2.0 | grep -v '^$' | tr '\n' '|')" = "### Changed|- Changed late (t-40)|### Removed|- A thing is gone (t-41)|" ] &&
        [ "$(section 1.1.0 | grep -v '^$' | tr '\n' '|')" = "### Added|- Came late (t-20)|### Fixed|- A new fix (t-21)|" ] &&
        [ "$(section 1.0.1)" = "No visible changes." ]
}
check "a release keeps a category of the project's own, after the usual three, and drops the heading a late entry leaves empty" other_categories

# --- check ---

echo "[]" >"$work/data/closed.json"
check "check passes when no todo is closed" "$changelog" check
cat >"$work/data/closed.json" <<'EOF'
[{"id": "t-1", "title": "Has an entry", "closed_at": "2026-02-01T10:00:00Z"},
 {"id": "t-3", "title": "Skipped", "closed_at": "2026-02-01T10:00:00Z"},
 {"id": "t-20", "title": "Came late", "closed_at": "2026-02-01T10:00:00Z"}]
EOF
check "check passes when every closed todo has an entry or a line in ChangeLog-skip" "$changelog" check
cat >"$work/data/closed.json" <<'EOF'
[{"id": "t-1", "title": "Has an entry", "closed_at": "2026-02-01T10:00:00Z"},
 {"id": "t-2000", "title": "Only part of its ID is named", "closed_at": "2026-02-01T10:00:00Z"},
 {"id": "t-30", "title": "Forgotten", "closed_at": "2026-02-02T10:00:00Z"},
 {"id": "t-31", "title": "From before the changelog", "closed_at": "2026-01-01T10:00:00Z"}]
EOF
names() { # names EXPECTED: check fails and lists exactly the todos EXPECTED, "ID|ID|"
    local out
    out="$("$changelog" check)" && return 1
    [ "$(sed 1d <<<"$out" | awk '{ print $1 }' | tr '\n' '|')" = "$1" ] || { echo "$out"; return 1; }
}
check "check fails and names a closed todo with neither" names "t-2000|t-30|t-31|"
echo "closed-before 2026-01-15" >>"$repo/ChangeLog-skip"
echo "t-2000  # a comment" >>"$repo/ChangeLog-skip"
check "closed-before in ChangeLog-skip excuses the todos closed before that day" names "t-30|"
cat >"$work/data/closed.json" <<'EOF'
[{"id": "t-50", "title": "Abandoned", "closed_at": "2026-02-02T10:00:00Z", "labels": ["abandoned"]},
 {"id": "t-51", "title": "Abandoned, with another label", "closed_at": "2026-02-02T10:00:00Z", "labels": ["test-failure", "abandoned"]},
 {"id": "t-52", "title": "Another label only", "closed_at": "2026-02-02T10:00:00Z", "labels": ["not-abandoned"]},
 {"id": "t-53", "title": "No label", "closed_at": "2026-02-02T10:00:00Z", "close_reason": "abandoned: but not labelled"}]
EOF
check "check names no todo labelled abandoned, and still names those without that label" names "t-52|t-53|"
rm "$work/data/closed.json"
check "check fails when bd does" sh -c "! '$changelog' check 2>/dev/null"

g config todo.tracker github
cat >"$work/data/issues.json" <<'EOF'
[{"number": 1, "title": "Has an entry", "closedAt": "2026-02-01T10:00:00Z", "stateReason": "COMPLETED"},
 {"number": 12, "title": "Forgotten", "closedAt": "2026-02-01T10:00:00Z", "stateReason": "COMPLETED"},
 {"number": 13, "title": "Not planned", "closedAt": "2026-02-01T10:00:00Z", "stateReason": "NOT_PLANNED"},
 {"number": 16, "title": "A duplicate", "closedAt": "2026-02-01T10:00:00Z", "stateReason": "DUPLICATE"},
 {"number": 14, "title": "Skipped by number", "closedAt": "2026-02-01T10:00:00Z", "stateReason": "COMPLETED"},
 {"number": 15, "title": "Skipped by #number", "closedAt": "2026-02-01T10:00:00Z", "stateReason": "COMPLETED"}]
EOF
add_entry Added "- A thing from an issue (#1)"
printf '14  tests\n#15  tests\n' >>"$repo/ChangeLog-skip"
check "with GitHub issues, check names the issue with neither, and none closed as not planned or as a duplicate" names "#12|"

echo
if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
