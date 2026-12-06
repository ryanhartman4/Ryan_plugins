#!/bin/bash
# SessionStart hook (compact): put the user's own words back after compaction.
#
# precompact-snapshot.sh saved the user's messages, newest first, just before
# compaction. This prints the newest part of that file, so the user's exact
# instructions outrank the summary's paraphrase of them, and gives the path to
# the rest.
#
# stdin:  the SessionStart hook's JSON (uses .session_id, .cwd, .source)
# stdout: nothing, or the newest messages, under Claude Code's 10,000-character cap
# env:    PASS_OFF_RELOAD_MESSAGES_CHARS  default 8,000
# tests:  bash tests/test-compaction.sh  (from the plugin folder)
#
# It only reads, and it always exits 0.

. "$(dirname "$0")/lib.sh"

max="${PASS_OFF_RELOAD_MESSAGES_CHARS:-8000}"
case "$max" in '' | *[!0-9]*) max=8000 ;; esac

input="$(cat 2>/dev/null)"
session="$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null)"
cwd="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)"
source_event="$(printf '%s' "$input" | jq -r '.source // empty' 2>/dev/null)"

[ "$source_event" = "compact" ] && [ -n "$session" ] || exit 0

file="$(pass_off_session_dir "$(pass_off_root "$cwd")" "$session")/user-messages.md"
[ -f "$file" ] || exit 0
# A file left by another session with the same folder name would not match.
head -n 1 "$file" | grep -qF "session=$session -->" || exit 0

size="$(wc -c < "$file" | tr -d ' ')"

echo "# The user's own messages, word for word (reloaded after compact)"
echo
echo "The pass_off plugin saved these just before compaction. They are the user's exact words, newest first. Where the summary paraphrases them or conflicts with them, these words win."
echo
# Skip the file's own two header lines; whole lines only, up to the limit.
tail -n +3 "$file" | awk -v max="$max" '{
  if (n + length($0) + 1 > max) { if (max - n > 200) print substr($0, 1, max - n - 40) " [cut]"; cut = 1; exit }
  n += length($0) + 1; print
} END { if (cut) print "\n[More messages follow in the file below.]" }'
echo
echo "Full list ($size characters): $file"
exit 0
