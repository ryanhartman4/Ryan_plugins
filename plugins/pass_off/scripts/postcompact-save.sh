#!/bin/bash
# PostCompact hook: keep each compaction summary, so what compaction kept and
# what it dropped can be checked later.
#
# Writes .pass_off/sessions/<session id>/summary-<UTC time>.md and keeps the
# newest ten per session.
#
# stdin:  the PostCompact hook's JSON (uses .session_id, .cwd, .trigger, .compact_summary)
# tests:  bash tests/test-compaction.sh  (from the plugin folder)
#
# It always exits 0.

. "$(dirname "$0")/lib.sh"

input="$(cat 2>/dev/null)"
session="$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null)"
cwd="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)"
trigger="$(printf '%s' "$input" | jq -r '.trigger // "unknown"' 2>/dev/null)"
summary="$(printf '%s' "$input" | jq -r '.compact_summary // empty' 2>/dev/null)"

[ -n "$session" ] && [ -n "$summary" ] || exit 0

root="$(pass_off_root "$cwd")"
dir="$(pass_off_session_dir "$root" "$session")"
mkdir -p "$dir" 2>/dev/null || exit 0
pass_off_ignore_self "$root"

stamp="$(date -u '+%Y-%m-%dT%H%M%SZ')"
[ -e "$dir/summary-$stamp.md" ] && stamp="$stamp-$$"
{
  echo "# Compaction summary ($trigger, $stamp)"
  echo
  printf '%s\n' "$summary"
} > "$dir/summary-$stamp.md" 2>/dev/null

# Keep the newest ten.
ls -1 "$dir"/summary-*.md 2>/dev/null | sort -r | tail -n +11 | while IFS= read -r old; do rm -f "$old"; done
exit 0
