#!/usr/bin/env bash
# Assert layout-mode.sh reads the detector as its callers expect. check.sh
# test runs it, and it runs alone too:
#
#     git/hooks/layout-mode-selftest.sh
#
# Exits 0 when every case holds, and 1 otherwise. Each case puts a stub
# detector under a throwaway HOME.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=layout-mode.sh
. "$here/layout-mode.sh"

pass=0
fail=0
root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT

# detector BODY installs a detector that runs BODY, or removes it when BODY
# is empty.
detector() {
    local d="$HOME/.claude/bin"
    rm -rf "$d"
    mkdir -p "$d"
    if [ -n "$1" ]; then
        printf '#!/bin/sh\n%s\n' "$1" > "$d/layout-mode"
        chmod +x "$d/layout-mode"
    fi
}

# expect DESCRIPTION WANT-MODE WANT-TOOL
#   WANT-TOOL is the path layout_tool must print, or `fails'.
expect() {
    local desc="$1" mode tool
    mode="$(layout_mode)"
    if tool="$(layout_tool x.py 2>/dev/null)"; then :; else tool=fails; fi
    if [ "$mode" = "$2" ] && [ "$tool" = "$3" ]; then
        echo "ok    $desc"
        pass=$((pass + 1))
    else
        echo "FAIL  $desc: want $2 and $3, got $mode and $tool"
        fail=$((fail + 1))
    fi
}

export HOME="$root/home"
old_tool="$HOME/.claude/skills-personal/bin/x.py"
new_tool="$HOME/.claude/bin/x.py"

detector ""
expect "no detector reads as the old layout" old "$old_tool"

detector "echo old"
expect "old is the old layout" old "$old_tool"

detector "echo new"
expect "new is the new layout" new "$new_tool"

detector "echo broken"
expect "broken runs no tool" broken fails

detector "echo newer"
expect "an unknown answer is broken" broken fails

detector "printf 'new\nold\n'"
expect "two answers are broken" broken fails

detector "echo new; exit 3"
expect "a failing detector is broken even when it says new" broken fails

detector "exit 0"
expect "a silent detector is broken" broken fails

detector "echo new"
chmod -x "$HOME/.claude/bin/layout-mode"
expect "a detector that cannot run is broken" broken fails

detector ""
ln -s "$root/nowhere" "$HOME/.claude/bin/layout-mode"
expect "a dangling detector link is broken, not absent" broken fails

echo "layout-mode-selftest: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
