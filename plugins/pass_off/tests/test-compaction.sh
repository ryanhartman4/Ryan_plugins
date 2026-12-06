#!/bin/bash
# Tests for scripts/precompact-snapshot.sh, reload-messages.sh, and postcompact-save.sh.
# Run from the plugin folder: bash tests/test-compaction.sh

SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)/scripts"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
pass=0
fail=0
unset CLAUDE_PROJECT_DIR PASS_OFF_MESSAGES_BUDGET_CHARS PASS_OFF_RELOAD_MESSAGES_CHARS

check() { # check <name> <condition exit code>
  if [ "$2" -eq 0 ]; then pass=$((pass + 1)); echo "ok   $1"
  else fail=$((fail + 1)); echo "FAIL $1"; fi
}
has() { printf '%s' "$1" | grep -qF -- "$2"; }
before() { # before <text> <first> <second>: first appears earlier than second
  local a b
  a="$(printf '%s' "$1" | grep -nF -- "$2" | head -n 1 | cut -d: -f1)"
  b="$(printf '%s' "$1" | grep -nF -- "$3" | head -n 1 | cut -d: -f1)"
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
}

u() { # u <timestamp> <json content> [extra fields]: a user entry
  local extra="${3:-}"
  [ -n "$extra" ] || extra='{}'
  jq -nc --arg ts "$1" --argjson c "$2" --argjson x "$extra" '{type:"user", timestamp:$ts, message:{role:"user", content:$c}} + $x'
}
queued() { # queued <timestamp> <kind> <prompt>
  jq -nc --arg ts "$1" --arg k "$2" --arg p "$3" '{type:"attachment", timestamp:$ts, isSidechain:false, attachment:{type:"queued_command", origin:{kind:$k}, prompt:$p}}'
}

P="$TMP/proj"
mkdir -p "$P"
T="$TMP/t.jsonl"
{
  u 2026-12-01T10:00:00Z '"FIRST: always use uv, never pip."'
  u 2026-12-01T10:05:00Z '[{"type":"text","text":"SECOND message"},{"type":"text","text":"<system-reminder>\nHIDDEN-REMINDER\n</system-reminder>"}]'
  u 2026-12-01T10:06:00Z '[{"type":"tool_result","tool_use_id":"x","content":"TOOL-OUTPUT"}]'
  u 2026-12-01T10:07:00Z '"META-SKILL-TEXT"' '{"isMeta":true}'
  u 2026-12-01T10:08:00Z '"SIDECHAIN-PROMPT"' '{"isSidechain":true}'
  queued 2026-12-01T10:09:00Z human "THIRD sent mid-turn"
  queued 2026-12-01T10:09:30Z peer "<agent-message from=\"x\">PEER-REPORT</agent-message>"
  u 2026-12-01T10:10:00Z '"<command-name>/model</command-name>\n<command-message>model</command-message>\n<command-args>claude-opus-5-5</command-args>"'
  u 2026-12-01T10:10:05Z '"<local-command-stdout>LOCAL-STDOUT</local-command-stdout>"'
  u 2026-12-01T10:11:00Z '"<bash-input>ls -la</bash-input><bash-stdout>BASH-STDOUT</bash-stdout>"'
  u 2026-12-01T10:12:00Z '"<task-notification>\n<task-id>1</task-id>TASK-NOTE</task-notification>"'
  u 2026-12-01T10:13:00Z '"COMPACT-SUMMARY-TEXT"' '{"isCompactSummary":true}'
  u 2026-12-01T10:14:00Z '[{"type":"image","source":{}},{"type":"text","text":"FOURTH with a screenshot"}]'
  echo 'this line is not json'
  u 2026-12-01T10:15:00Z '"FIFTH: the newest one"'
} > "$T"

snap() { # snap <session> [transcript]: run the snapshot hook, print its stdout
  jq -n --arg s "$1" --arg t "${2:-$T}" --arg c "$P" '{session_id:$s, transcript_path:$t, cwd:$c, hook_event_name:"PreCompact", trigger:"auto", custom_instructions:null}' |
    bash "$SCRIPTS/precompact-snapshot.sh"
}
MF="$P/.pass_off/sessions/s1/user-messages.md"

# --- Snapshot ------------------------------------------------------------------

out="$(snap s1)"; rc=$?
file="$(cat "$MF" 2>/dev/null)"

# 1. Keeps every message the user typed.
has "$file" "FIRST: always use uv, never pip." && has "$file" "SECOND message" && has "$file" "THIRD sent mid-turn" &&
  has "$file" "FOURTH with a screenshot" && has "$file" "FIFTH: the newest one" && [ $rc -eq 0 ]
check "keeps typed, multi-block, mid-turn, and image messages" $?

# 2. Drops everything the user did not type.
! has "$file" "HIDDEN-REMINDER" && ! has "$file" "TOOL-OUTPUT" && ! has "$file" "META-SKILL-TEXT" &&
  ! has "$file" "SIDECHAIN-PROMPT" && ! has "$file" "PEER-REPORT" && ! has "$file" "LOCAL-STDOUT" &&
  ! has "$file" "BASH-STDOUT" && ! has "$file" "TASK-NOTE" && ! has "$file" "COMPACT-SUMMARY-TEXT"
check "drops reminders, tool output, meta, subagent, peer, stdout, and summaries" $?

# 3. Slash and shell commands become short lines; an image becomes a tag.
has "$file" "/model claude-opus-5-5" && has "$file" "! ls -la" && has "$file" "[image]"
check "commands shortened, images tagged" $?

# 4. Newest first, with times and a count.
before "$file" "FIFTH" "FIRST" && has "$file" "## 2026-12-01 10:15 UTC" && has "$file" "7 messages saved, newest first"
check "newest first, with times and a count" $?

# 5. The header names the session, so reload can match it.
[ "$(head -n 1 "$MF")" = "<!-- pass_off user-messages session=s1 -->" ]; check "header names the session" $?

# 6. .pass_off/ ignores itself in git.
[ "$(cat "$P/.pass_off/.gitignore" 2>/dev/null)" = "*" ]; check ".pass_off/.gitignore created" $?

# 7. Steering: the six rules, the saved file's path, and under the 10,000-character cap.
has "$out" "word for word" && has "$out" "with its reason" && has "$out" "tried and rejected" &&
  has "$out" "in flight" && has "$out" "verified" && has "$out" "scope and its reason" &&
  has "$out" "$MF" && [ "$(printf '%s' "$out" | wc -c)" -lt 10000 ]
check "steering names the rules and the saved file" $?

# 8. Steering names the plan and handoff from their markers.
mkdir -p "$P/docs"
echo "plan" > "$P/docs/plan.md"; echo "handoff" > "$P/docs/HANDOFF_1.md"
echo "docs/plan.md" > "$P/.pass_off/active-plan"; echo "docs/HANDOFF_1.md" > "$P/.pass_off/active-handoff"
out="$(snap s1)"
has "$out" "The active plan is $P/docs/plan.md" && has "$out" "The latest handoff is $P/docs/HANDOFF_1.md, written"
check "steering names the plan and the handoff" $?
rm -f "$P/.pass_off/active-plan" "$P/.pass_off/active-handoff"

# 9. Budget: the newest messages fit, an older one is truncated, the rest are counted.
PASS_OFF_MESSAGES_BUDGET_CHARS=250 snap s9 > /dev/null
f9="$(cat "$P/.pass_off/sessions/s9/user-messages.md")"
has "$f9" "FIFTH" && ! has "$f9" "FIRST:" && has "$f9" "did not fit"
check "budget keeps the newest and counts the dropped" $?

# 10. One long message is cut and marked.
long="$(awk 'BEGIN { for (i = 0; i < 3000; i++) printf "word " }')"
u 2026-12-01T11:00:00Z "$(jq -n --arg s "$long" '$s')" > "$TMP/long.jsonl"
PASS_OFF_MESSAGES_BUDGET_CHARS=2000 snap s10 "$TMP/long.jsonl" > /dev/null
f10="$(cat "$P/.pass_off/sessions/s10/user-messages.md")"
has "$f10" "[Truncated" && [ "$(printf '%s' "$f10" | wc -c)" -lt 2600 ]
check "an oversized message is truncated and marked" $?

# 11. No transcript: still steers, saves nothing, exits 0.
out="$(snap s11 "$TMP/missing.jsonl")"; rc=$?
has "$out" "word for word" && ! has "$out" "saved word for word at" && [ ! -e "$P/.pass_off/sessions/s11" ] && [ $rc -eq 0 ]
check "missing transcript still steers" $?

# 12. Empty or malformed stdin: steers from the shell's folder, exits 0.
out="$(cd "$P" && echo 'nope' | bash "$SCRIPTS/precompact-snapshot.sh")"; rc=$?
has "$out" "word for word" && [ $rc -eq 0 ]; check "malformed stdin still steers" $?

# 13. A session id with path characters stays inside .pass_off/sessions/.
snap '../../evil' > /dev/null
[ ! -e "$P/evil" ] && [ ! -e "$TMP/evil" ] && ls "$P/.pass_off/sessions/" | grep -q '______evil'
check "session id is sanitized" $?

# 14. Folders untouched for 30 days are pruned; current ones stay.
mkdir -p "$P/.pass_off/sessions/old"; touch -t 202001010000 "$P/.pass_off/sessions/old"
snap s1 > /dev/null
[ ! -e "$P/.pass_off/sessions/old" ] && [ -f "$MF" ]; check "old session folders pruned" $?

# 15. CLAUDE_PROJECT_DIR wins over cwd.
Q="$TMP/other"; mkdir -p "$Q"
CLAUDE_PROJECT_DIR="$Q" snap s15 > /dev/null
[ -f "$Q/.pass_off/sessions/s15/user-messages.md" ] && [ ! -e "$P/.pass_off/sessions/s15" ]
check "CLAUDE_PROJECT_DIR wins over cwd" $?

# --- Reload ------------------------------------------------------------------------

reload() { # reload <session> <source>
  jq -n --arg s "$1" --arg src "$2" --arg c "$P" '{session_id:$s, cwd:$c, hook_event_name:"SessionStart", source:$src}' |
    bash "$SCRIPTS/reload-messages.sh"
}

# 16. After compaction: the messages, newest first, with the path.
out="$(reload s1 compact)"
has "$out" "word for word (reloaded after compact)" && has "$out" "FIFTH" && before "$out" "FIFTH" "FIRST" &&
  has "$out" "Full list" && has "$out" "$MF" && ! has "$out" "<!-- pass_off"
check "reload prints the messages and the path" $?

# 17. Only after compaction: startup, resume, and clear print nothing.
[ -z "$(reload s1 startup)$(reload s1 resume)$(reload s1 clear)" ]; check "reload is silent outside compaction" $?

# 18. Another session's file is not printed.
[ -z "$(reload s-unknown compact)" ]; check "reload is silent for a session with no file" $?
cp "$MF" "$P/.pass_off/sessions/s18.md" 2>/dev/null; mkdir -p "$P/.pass_off/sessions/s18"; cp "$MF" "$P/.pass_off/sessions/s18/user-messages.md"
[ -z "$(reload s18 compact)" ]; check "reload ignores a file whose header names another session" $?

# 19. Long files: whole lines up to the limit, a note, and under the 10,000 cap at defaults.
for i in $(seq 1 400); do u "2026-12-02T00:00:00Z" "$(jq -n --arg s "message number $i with some padding text here" '$s')"; done > "$TMP/many.jsonl"
snap s19 "$TMP/many.jsonl" > /dev/null
out="$(reload s19 compact)"
has "$out" "[More messages follow" && has "$out" "message number 400" && ! has "$out" "message number 1 with" &&
  [ "$(printf '%s' "$out" | wc -c)" -lt 10000 ]
check "reload caps long files under 10,000 characters" $?

# --- Saved summaries ---------------------------------------------------------------

save() { # save <session> <summary>
  jq -n --arg s "$1" --arg c "$P" --arg sum "$2" '{session_id:$s, cwd:$c, hook_event_name:"PostCompact", trigger:"manual", compact_summary:$sum}' |
    bash "$SCRIPTS/postcompact-save.sh"
}

# 20. Saves the summary with its trigger.
save s1 "SUMMARY-SENTINEL"; rc=$?
f="$(ls "$P/.pass_off/sessions/s1"/summary-*.md 2>/dev/null | head -n 1)"
[ -n "$f" ] && has "$(cat "$f")" "SUMMARY-SENTINEL" && has "$(cat "$f")" "(manual," && [ $rc -eq 0 ]
check "post-compact summary saved" $?

# 21. Keeps the newest ten.
d="$P/.pass_off/sessions/s21"; mkdir -p "$d"
for i in $(seq 10 25); do echo old > "$d/summary-2026-01-${i}T000000Z.md"; done
save s21 "NEWEST"
[ "$(ls "$d"/summary-*.md | wc -l | tr -d ' ')" -eq 10 ] && [ ! -e "$d/summary-2026-01-10T000000Z.md" ] && grep -q NEWEST "$d"/summary-2*.md
check "keeps the newest ten summaries" $?

# 22. An empty summary writes nothing.
save s22 "" ; [ ! -e "$P/.pass_off/sessions/s22" ]; check "empty summary writes nothing" $?

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
