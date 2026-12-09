#!/bin/bash
# SessionStart hook (startup): show a new session how the previous session in
# the same project ended.
#
# Claude Code keeps one transcript folder per project folder, so the newest
# other transcript beside this session's is the previous session here. If it
# ended within the window (12 hours by default), this prints its last
# exchanges, labeled as context from an earlier session. Past the window it
# prints nothing, so an unrelated new task does not inherit old work.
#
# stdin:  the SessionStart hook's JSON (uses .session_id, .transcript_path, .source)
# stdout: nothing, or the previous session's last exchanges, under the 10,000-character cap
# env:    CLAUDE_PLUGIN_OPTION_PREVIOUS_SESSION_HOURS  default 12; 0 turns this off
# tests:  bash tests/test-previous-session.sh  (from the plugin folder)
#
# It only reads, and it always exits 0.

. "$(dirname "$0")/lib.sh"

hours="${CLAUDE_PLUGIN_OPTION_PREVIOUS_SESSION_HOURS:-12}"
case "$hours" in '' | *[!0-9]*) hours=12 ;; esac
[ "$hours" -gt 0 ] || exit 0

input="$(cat 2>/dev/null)"
session="$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null)"
transcript="$(printf '%s' "$input" | jq -r '.transcript_path // empty' 2>/dev/null)"
source_event="$(printf '%s' "$input" | jq -r '.source // empty' 2>/dev/null)"

[ "$source_event" = "startup" ] && [ -n "$transcript" ] || exit 0
folder="$(dirname "$transcript")"
[ -d "$folder" ] || exit 0

# The newest other transcript in this project's folder, if recent enough.
now="$(date +%s)"
previous=""; newest=0
for f in "$folder"/*.jsonl; do
  [ -f "$f" ] || continue
  [ "$(basename "$f" .jsonl)" = "$session" ] && continue
  [ "$f" = "$transcript" ] && continue
  mt="$(pass_off_mtime "$f")" || continue
  if [ "$mt" -gt "$newest" ]; then newest="$mt"; previous="$f"; fi
done
[ -n "$previous" ] || exit 0
age=$(( (now - newest) / 60 ))
[ "$age" -le $((hours * 60)) ] || exit 0

recent="$(jq -c -R -L "$(dirname "$0")" 'include "pass_off"; event' "$previous" 2>/dev/null |
  jq -r -s -L "$(dirname "$0")" 'include "pass_off"; map(select(type == "object")) | exchanges_md(10; 7500; 0)' 2>/dev/null)"
[ -n "$recent" ] || exit 0

if [ "$age" -lt 60 ]; then ago="$age minutes ago"; else ago="$((age / 60)) hours ago"; fi
ended="$(pass_off_date "$newest" '%Y-%m-%d %H:%M')"

echo "# The previous session in this project (last active ${ended:+$ended, }$ago)"
echo
echo "Context only: these are the last exchanges from an earlier, separate session in this folder. The user may be starting something new, so do not resume that work unless the user asks for it or the active plan or handoff points to it. Each user message is word for word; each Claude reply is shortened."
echo
printf '%s\n' "$recent" | awk -v max=8800 '{
  if (n + length($0) + 1 > max) { if (max - n > 200) print substr($0, 1, max - n - 40) " [cut]"; exit }
  n += length($0) + 1; print }'
exit 0
