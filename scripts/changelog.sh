#!/bin/bash
# Keeps ChangeLog.md, the list of what each release changed for the people who use it.
#
# An entry is one line, "- What you can now do (ID)", ending in the ID of its todo, under
# "### Added", "### Changed" or "### Fixed". The session that does a todo adds its entry
# under "## Unreleased", in its own branch. A todo that changes nothing anyone would notice
# has no entry: its ID goes in ChangeLog-skip instead. .gitattributes merges both files
# with merge=union, so branches that each add a line never conflict.
#
# Usage: changelog.sh release VERSION [DATE]
#            turn Unreleased into "## VERSION - DATE" (today without DATE) and start an
#            empty Unreleased. A branch started before the last release and merged after
#            it adds its entry to a released section, which is where git puts it: that
#            entry moves to VERSION too.
#        changelog.sh notes VERSION
#            print VERSION's section, without its heading. "Unreleased" is a version here.
#        changelog.sh check
#            list the closed todos that have neither an entry nor a line in ChangeLog-skip,
#            and fail if there is one.
#
# ChangeLog-skip has one todo per line: its ID, then anything, such as why. A line
# "closed-before 2026-01-31" says that todos closed before that day need no entry, for a
# project that had closed todos before it had a changelog. "#" starts a comment.
#
# check reads the todos from Beads (bd), where a closed todo with the label "abandoned"
# needs no entry, or from GitHub Issues (gh) when the repo's git config sets todo.tracker
# to github, where an ID is "#14" and an issue closed as not planned or as a duplicate
# needs no entry. Nothing here is particular to one project: another copies this file.

set -euo pipefail

die() { echo "changelog.sh: $*" >&2; exit 1; }
usage() {
    echo "usage: changelog.sh release VERSION [DATE] | changelog.sh notes VERSION | changelog.sh check" >&2
    exit 64
}

# The repo this script is in, wherever it is run from.
root="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel 2>/dev/null)" || die "not in a git repository"
log="$root/ChangeLog.md"
skip="$root/ChangeLog-skip"

release() {
    local version="$1" date="${2:-$(date +%Y-%m-%d)}" tag old known=0
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "$version is not a version like 0.1.0"
    [[ "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "$date is not a date like 2026-01-31"
    [ -f "$log" ] || die "there is no ChangeLog.md"
    grep -qE '^## Unreleased[[:space:]]*$' "$log" || die "ChangeLog.md has no ## Unreleased heading"
    ! grep -qE "^## ${version//./\\.}( |\$)" "$log" || die "ChangeLog.md already has a section for $version"

    # The last release's changelog. An entry in a released section that was not in it
    # came from a branch merged since, and belongs to this release.
    old="$(mktemp)"
    tag="$(git -C "$root" describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)"
    if [ -n "$tag" ] && git -C "$root" cat-file -e "$tag:ChangeLog.md" 2>/dev/null; then
        git -C "$root" show "$tag:ChangeLog.md" >"$old"
        known=1
    fi

    awk -v version="$version" -v date="$date" -v known="$known" '
        # What says two entries are the same one: the IDs in the parentheses a line ends
        # in, or the whole line when it ends in none.
        function key(line) {
            if (match(line, /\([^()]*\)[ \t]*$/)) return substr(line, RSTART)
            return line
        }
        # An entry of this release, under the category it was found in.
        function take(line) {
            if (!(category in seen)) { seen[category] = 1; order[++categories] = category }
            entries[category, ++count[category]] = line
        }
        # Blank lines print one at a time, and never at the end of the file.
        function emit(line) {
            if (line == "") { blank = 1; return }
            if (blank) print ""
            print line
            blank = 0
        }
        function emitCategory(name,    i) {
            if (!(name in seen) || done[name]) return
            done[name] = 1
            if (name != "") { emit("### " name); emit("") }
            for (i = 1; i <= count[name]; i++) emit(entries[name, i])
            emit("")
        }
        FILENAME == ARGV[1] { if (/^- /) old[key($0)] = 1; next }
        /^## Unreleased[ \t]*$/ { where = "unreleased"; category = ""; next }
        /^## / { where = "released"; category = ""; released[++lines] = $0; next }
        /^### / { category = substr($0, 5); sub(/[ \t]+$/, "", category) }
        where == "" { emit($0); next }
        where == "unreleased" { if ($0 !~ /^### / && $0 !~ /^[ \t]*$/) take($0); next }
        /^- / && known && !(key($0) in old) { take($0); next }
        { released[++lines] = $0 }
        END {
            emit("## Unreleased"); emit("")
            emit("### Added"); emit("")
            emit("### Changed"); emit("")
            emit("### Fixed"); emit("")
            emit("## " version " - " date); emit("")
            if (categories == 0) { emit("No visible changes."); emit("") }
            emitCategory(""); emitCategory("Added"); emitCategory("Changed"); emitCategory("Fixed")
            for (i = 1; i <= categories; i++) emitCategory(order[i])
            # The released sections as they are, less a category whose only entries moved.
            heading = ""
            for (i = 1; i <= lines; i++) {
                line = released[i]
                if (line ~ /^### /) { heading = line; continue }
                if (line ~ /^## /) heading = ""
                if (line ~ /^[ \t]*$/) { if (heading == "") emit(""); continue }
                if (heading != "") { emit(heading); emit(""); heading = "" }
                emit(line)
            }
        }
    ' "$old" "$log" >"$log.new" || { rm -f "$old" "$log.new"; die "could not rewrite ChangeLog.md"; }
    rm -f "$old"
    mv "$log.new" "$log"
}

notes() {
    local version="$1"
    [ -f "$log" ] || die "there is no ChangeLog.md"
    awk -v version="$version" '
        /^## / {
            if (found) exit
            name = substr($0, 4)
            if (name == version || index(name, version " ") == 1) { found = 1 }
            next
        }
        !found { next }
        # A category with no entries, as Unreleased has, is not printed.
        /^### / { heading = $0; next }
        /^[ \t]*$/ { if (heading == "" && printed) blank = 1; next }
        {
            if (heading != "") { if (printed) print ""; print heading; print ""; heading = ""; blank = 0 }
            if (blank) print ""
            blank = 0
            print
            printed = 1
        }
        END { if (!found) exit 3 }
    ' "$log" || die "ChangeLog.md has no section for $version"
}

# Each closed todo that could need an entry, as "ID<tab>day it closed<tab>title".
closed_todos() {
    if [ "$(git -C "$root" config --get todo.tracker || true)" = github ]; then
        command -v gh >/dev/null || die "gh is not installed, and this repo's todos are GitHub issues"
        (cd "$root" && gh issue list --state closed --limit 100000 --json number,title,closedAt,stateReason \
            --jq '.[] | select(.stateReason != "NOT_PLANNED" and .stateReason != "DUPLICATE") | ["#\(.number)", (.closedAt // "")[0:10], .title] | @tsv') ||
            die "could not list the closed issues (gh failed)"
    else
        command -v bd >/dev/null || die "bd is not installed, and this repo's todos are Beads issues"
        command -v jq >/dev/null || die "jq is not installed"
        local json
        json="$(cd "$root" && bd list --status closed --limit 0 --json)" || die "could not list the closed todos (bd failed)"
        jq -r '.[] | select((.labels // []) | index("abandoned") | not) | [.id, (.closed_at // "")[0:10], .title] | @tsv' <<<"$json"
    fi
}

check() {
    [ -f "$log" ] || die "there is no ChangeLog.md"
    local work todos missing
    work="$(mktemp -d)"
    todos="$(closed_todos)" || { rm -rf "$work"; exit 1; }
    # Every ID the changelog names: a word of letters, digits, dots and dashes, or #14.
    grep -oE '#?[A-Za-z0-9][A-Za-z0-9.-]*' "$log" | sed -E 's/[.-]+$//' | sort -u >"$work/named"
    touch "$work/skipped"
    # "#" starts a comment in ChangeLog-skip, but not before a digit: "#14" is an issue.
    [ ! -f "$skip" ] || sed -E 's/#[^0-9].*$//; s/#$//' "$skip" | awk 'NF { print $1, $2 }' >"$work/skipped"
    missing="$(awk -F '\t' -v named="$work/named" -v skipped="$work/skipped" '
        BEGIN {
            while ((getline line < named) > 0) has[line] = 1
            while ((getline line < skipped) > 0) {
                split(line, word, " ")
                if (word[1] == "closed-before") before = word[2]
                else { has[word[1]] = 1; has["#" word[1]] = 1 }
            }
        }
        $1 != "" && !($1 in has) && !(before != "" && $2 != "" && $2 < before) { print "  " $1 "  " $3 }
    ' <<<"$todos")"
    rm -rf "$work"
    if [ -z "$missing" ]; then
        echo "every closed todo has an entry in ChangeLog.md or a line in ChangeLog-skip"
        return
    fi
    echo "closed, with no entry in ChangeLog.md and no line in ChangeLog-skip:"
    echo "$missing"
    return 1
}

case "${1:-}" in
    release) [ $# -eq 2 ] || [ $# -eq 3 ] || usage; shift; release "$@" ;;
    notes) [ $# -eq 2 ] || usage; notes "$2" ;;
    check) [ $# -eq 1 ] || usage; check ;;
    *) usage ;;
esac
