#!/bin/bash
# SessionStart hook (compact): put the conversation's last exchanges back after
# compaction.
#
# precompact-snapshot.sh wrote reload.md just before compaction: the last 10
# exchanges, each user message word for word with Claude's closing reply
# shortened, then the user's earlier messages. This prints it, so the user's
# exact words and what Claude last told them sit beside the summary. A session
# saved by version 2.2 has only user-messages.md; this prints its newest part.
#
# stdin:  the SessionStart hook's JSON (uses .session_id, .cwd, .source)
# stdout: nothing, or the saved text, under Claude Code's 10,000-character cap
# env:    PASS_OFF_RELOAD_MESSAGES_CHARS  default 8,000 (the 2.2 fallback only)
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

dir="$(pass_off_session_dir "$(pass_off_root "$cwd")" "$session")"
messages="$dir/user-messages.md"
reload="$dir/reload.md"

# A file left by another session with the same folder name would not match.
if [ -f "$reload" ] && head -n 1 "$reload" | grep -qF "session=$session -->"; then
  echo "# Where the conversation left off (reloaded after compact)"
  echo
  echo "The pass_off plugin saved these just before compaction. Each user message is word for word; each Claude reply is shortened to its first paragraph and last line. Where the summary paraphrases the user and these words differ, follow these words."
  echo
  # The snapshot sized the file to fit; cap it again in case it was edited.
  tail -n +2 "$reload" | awk -v max=8800 '{
    if (n + length($0) + 1 > max) { if (max - n > 200) print substr($0, 1, max - n - 40) " [cut]"; exit }
    n += length($0) + 1; print }'
  [ -f "$messages" ] && echo && echo "Every user message from this session: $messages"
  exit 0
fi

[ -f "$messages" ] || exit 0
head -n 1 "$messages" | grep -qF "session=$session -->" || exit 0

size="$(wc -c < "$messages" | tr -d ' ')"

echo "# The user's own messages, word for word (reloaded after compact)"
echo
echo "The pass_off plugin saved these just before compaction. They are the user's exact words, newest first. Where the summary paraphrases them or conflicts with them, these words win."
echo
# Skip the file's own two header lines; whole lines only, up to the limit.
tail -n +3 "$messages" | awk -v max="$max" '{
  if (n + length($0) + 1 > max) { if (max - n > 200) print substr($0, 1, max - n - 40) " [cut]"; cut = 1; exit }
  n += length($0) + 1; print
} END { if (cut) print "\n[More messages follow in the file below.]" }'
echo
echo "Full list ($size characters): $messages"
exit 0
