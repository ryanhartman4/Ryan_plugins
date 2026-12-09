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
# Strict UTF-8 check. macOS iconv rejects some long valid input, so use Python.
valid_utf8() { python3 -c 'import sys; sys.stdin.buffer.read().decode("utf-8")' 2>/dev/null; }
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

# 16. After compaction: the exchanges, oldest first, with the messages file's path.
out="$(reload s1 compact)"
has "$out" "Where the conversation left off (reloaded after compact)" && has "$out" "FIFTH" && before "$out" "FIRST" "FIFTH" &&
  has "$out" "Every user message from this session: $MF" && ! has "$out" "<!-- pass_off"
check "reload prints the exchanges and the path" $?

# 16b. A session saved by 2.2 (messages file only) still reloads, newest first.
rm -f "$P/.pass_off/sessions/s1/reload.md"
out="$(reload s1 compact)"
has "$out" "word for word (reloaded after compact)" && before "$out" "FIFTH" "FIRST" && has "$out" "Full list"
check "2.2 messages-only file still reloads" $?
snap s1 > /dev/null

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
has "$out" "message number 400" && has "$out" "Earlier messages from the user" && ! has "$out" "message number 1 with" &&
  has "$out" "more in the saved messages file" && [ "$(printf '%s' "$out" | wc -c)" -lt 10000 ]
check "reload caps long sessions under 10,000 characters" $?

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

# --- Review findings ---------------------------------------------------------------

# 23. App events, CI events, and artifact context are not user messages; the user's text beside them is.
R="$TMP/review.jsonl"
{
  u 2026-12-03T09:00:00Z '"<system-reminder>\nx\n</system-reminder><side-sessions-event>SIDE-EVENT-BODY</side-sessions-event>"'
  u 2026-12-03T09:01:00Z '"<ci-monitor-event>CI-EVENT-BODY</ci-monitor-event>"'
  u 2026-12-03T09:02:00Z '"<artifact-view-context artifact=\"8f7c\">{\"slug\":\"ART-CONTEXT\"}</artifact-view-context>\nmake the header bigger"'
  u 2026-12-03T09:03:00Z '"<command-name>/pass_off:pass_off</command-name>\n<command-args>fix the <div> layout and keep width < 80</command-args>"'
  u 2026-12-03T09:04:00Z '"<bash-input>sort < names.txt</bash-input><bash-stdout>x</bash-stdout>"'
  u 2026-12-03T09:05:00Z '"<command-message>review</command-message>\n<command-name>/review</command-name>\n<command-args>PR 3</command-args>"'
  u 2026-12-03T09:06:00Z '"I typed <system-reminder> as plain text with no closing tag"'
} > "$R"
snap s23 "$R" > /dev/null
f="$(cat "$P/.pass_off/sessions/s23/user-messages.md")"
! has "$f" "SIDE-EVENT-BODY" && ! has "$f" "CI-EVENT-BODY" && ! has "$f" "ART-CONTEXT" && has "$f" "make the header bigger" &&
  has "$f" "5 messages saved"
check "app events dropped, text beside artifact context kept" $?

# 24. Command arguments and shell input keep a < sign; the older command format is shortened too.
has "$f" "/pass_off:pass_off fix the <div> layout and keep width < 80" && has "$f" "! sort < names.txt" && has "$f" "/review PR 3"
check "commands with < and the older format are kept" $?

# 25. A tag the user typed with no closing tag stays as typed.
has "$f" "I typed <system-reminder> as plain text with no closing tag"; check "unclosed tag text kept" $?

# 26. A 2 MB paste full of unclosed tags and whitespace finishes quickly.
big="$(awk 'BEGIN { for (i = 0; i < 20000; i++) printf "<system-reminder> word "; for (i = 0; i < 120000; i++) printf " " ; printf "end" }')"
u 2026-12-03T10:00:00Z "$(jq -n --arg s "$big" '$s')" > "$TMP/paste.jsonl"
t0=$(date +%s); snap s26 "$TMP/paste.jsonl" > /dev/null; t1=$(date +%s)
[ $((t1 - t0)) -lt 15 ] && [ -f "$P/.pass_off/sessions/s26/user-messages.md" ]; check "odd 2 MB paste takes under 15 s ($((t1 - t0)) s)" $?

# 27. Reload: a first message longer than the limit is cut and shown, not skipped.
long="$(awk 'BEGIN { for (i = 0; i < 2000; i++) printf "LONGWORD " }')"
{ u 2026-12-03T11:00:00Z '"short older message"'; u 2026-12-03T11:01:00Z "$(jq -n --arg s "$long" '$s')"; } > "$TMP/longfirst.jsonl"
snap s27 "$TMP/longfirst.jsonl" > /dev/null
out="$(reload s27 compact)"
has "$out" "LONGWORD LONGWORD" && has "$out" "[cut]" && [ "$(printf '%s' "$out" | wc -c)" -lt 10000 ]
check "reload cuts a long first message instead of skipping it" $?

# 28. A live session folder older than 30 days is not pruned.
mkdir -p "$P/.pass_off/sessions/s28"; echo keep > "$P/.pass_off/sessions/s28/summary-old.md"; touch -t 202001010000 "$P/.pass_off/sessions/s28"
out="$(snap s28)"
[ -f "$P/.pass_off/sessions/s28/summary-old.md" ] && [ -f "$P/.pass_off/sessions/s28/user-messages.md" ] && has "$out" "s28/user-messages.md"
check "aged live session folder survives" $?

# 29. Steering finds the plan marker from a subfolder, like reload-plan.sh.
mkdir -p "$P/src/deep" "$P/docs"; echo plan > "$P/docs/plan.md"; echo "docs/plan.md" > "$P/.pass_off/active-plan"
out="$(jq -n --arg t "$T" --arg c "$P/src/deep" '{session_id:"s29", transcript_path:$t, cwd:$c, trigger:"auto"}' | bash "$SCRIPTS/precompact-snapshot.sh")"
rm -f "$P/.pass_off/active-plan"
has "$out" "The active plan is $P/docs/plan.md"; check "steering finds the plan from a subfolder" $?

# 30. Two compactions in one second keep both summaries.
save s30 "ONE"; save s30 "TWO"
[ "$(ls "$P/.pass_off/sessions/s30"/summary-*.md | wc -l | tr -d ' ')" -eq 2 ]; check "same-second summaries both kept" $?

# 30b. Non-ASCII text before a cut point is not garbled (jq counts index() in bytes).
N="$TMP/nonascii.jsonl"
{
  u 2026-12-04T09:00:00Z '"<system-reminder>Note — don’t reply “yes” … ✓</system-reminder>Never push to main."'
  u 2026-12-04T09:01:00Z '"<command-name>/plan</command-name>\n<command-args>café menu — naïve résumé parser</command-args>"'
  u 2026-12-04T09:02:00Z '"<command-message>review … the auth module</command-message>\n<command-name>/review</command-name>\n<command-args>the auth module</command-args>"'
  u 2026-12-04T09:03:00Z '"<artifact-view-context artifact=\"é\">ünïcode “context”</artifact-view-context>Résumé: keep the “Café” wording"'
  u 2026-12-04T09:04:00Z '"<artifact-content-authored-by-others/>Plain request after a marker"'
} > "$N"
snap s30b "$N" > /dev/null
f="$(cat "$P/.pass_off/sessions/s30b/user-messages.md")"
has "$f" "
Never push to main." && has "$f" "/plan café menu — naïve résumé parser" && has "$f" "/review the auth module" &&
  has "$f" "Résumé: keep the “Café” wording" && has "$f" "
Plain request after a marker" && ! has "$f" "</comm" && ! has "$f" "ünïcode" && ! has "$f" "authored-by-others"
check "non-ASCII text is cut cleanly" $?

# 30c. Exchanges pair each user message with Claude's closing text, skipping thinking, tools, and subagents.
a() { # a <timestamp> <json content array> [extra fields]: an assistant entry
  local extra="${3:-}"; [ -n "$extra" ] || extra='{}'
  jq -nc --arg ts "$1" --argjson c "$2" --argjson x "$extra" '{type:"assistant", timestamp:$ts, message:{role:"assistant", content:$c}} + $x'
}
X="$TMP/exchanges.jsonl"
{
  a 2026-12-05T08:59:00Z '[{"type":"text","text":"ORPHAN reply before any user message"}]'
  u 2026-12-05T09:00:00Z '"Q1: which database?"'
  a 2026-12-05T09:00:10Z '[{"type":"thinking","thinking":"SECRET-THINKING"}]'
  a 2026-12-05T09:00:20Z '[{"type":"text","text":"NARRATION: checking the schema first"}]'
  a 2026-12-05T09:00:30Z '[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"TOOL-INPUT"}}]'
  u 2026-12-05T09:00:40Z '[{"type":"tool_result","tool_use_id":"t1","content":"TOOL-RESULT"}]'
  a 2026-12-05T09:00:45Z '[{"type":"text","text":"SUBAGENT-TEXT"}]' '{"isSidechain":true}'
  a 2026-12-05T09:00:50Z '[{"type":"text","text":"ANSWER1: use Postgres, because you need row locks.\n\nDetails follow here.\n\nShould I set it up?"}]'
  u 2026-12-05T09:01:00Z '"Q2: yes, set it up"'
  u 2026-12-05T09:02:00Z '"Q3: are you there?"'
  a 2026-12-05T09:02:10Z '[{"type":"text","text":"ANSWER3"}]'
} > "$X"
snap s30c "$X" > /dev/null
r="$(cat "$P/.pass_off/sessions/s30c/reload.md")"
has "$r" "## The last 3 exchanges, oldest first" && before "$r" "Q1: which database?" "ANSWER1" &&
  has "$r" "ANSWER1: use Postgres, because you need row locks." && has "$r" "[...]
Should I set it up?" && ! has "$r" "Details follow here" &&
  ! has "$r" "NARRATION" && ! has "$r" "SECRET-THINKING" && ! has "$r" "TOOL-" && ! has "$r" "SUBAGENT-TEXT" && ! has "$r" "ORPHAN" &&
  before "$r" "Q2: yes, set it up" "(no text reply)" && before "$r" "Q3: are you there?" "ANSWER3"
check "exchanges pair messages with Claude's closing text" $?

# 30d. Only the last 10 exchanges; the user's older messages follow, newest first.
{ for i in $(seq 1 14); do u "2026-12-05T10:$(printf %02d $i):00Z" "$(jq -n --arg s "QUESTION-$i" '$s')"; a "2026-12-05T10:$(printf %02d $i):30Z" "$(jq -n --arg s "ANSWER-$i" '[{type:"text", text:$s}]')"; done; } > "$TMP/fourteen.jsonl"
snap s30d "$TMP/fourteen.jsonl" > /dev/null
r="$(cat "$P/.pass_off/sessions/s30d/reload.md")"
has "$r" "## The last 10 exchanges" && has "$r" "QUESTION-5" && has "$r" "ANSWER-14" && ! has "$r" "ANSWER-4" &&
  has "$r" "Earlier messages from the user, newest first" && before "$r" "- QUESTION-4" "- QUESTION-1"
check "last 10 exchanges, then older messages" $?

# 30e. Oversized messages and replies are cut, and the reload stays under the cap.
big="$(awk 'BEGIN { for (i = 0; i < 900; i++) printf "lorem ipsum " }')"
{ for i in $(seq 1 10); do u "2026-12-05T11:$(printf %02d $i):00Z" "$(jq -n --arg s "$big" '$s')"; a "2026-12-05T11:$(printf %02d $i):30Z" "$(jq -n --arg s "$big" '[{type:"text", text:$s}]')"; done; } > "$TMP/huge.jsonl"
snap s30e "$TMP/huge.jsonl" > /dev/null
out="$(reload s30e compact)"
has "$out" "[cut]" && has "$out" "**Claude:**" && [ "$(printf '%s' "$out" | wc -c)" -lt 10000 ]
check "oversized exchanges are cut under the cap" $?

# 30f. The budget keeps the newest unbroken run: no middle exchange vanishes.
mid="$(awk 'BEGIN { for (i = 0; i < 240; i++) printf "word word " }')"
{
  u 2026-12-06T09:00:00Z '"T0 small"'; a 2026-12-06T09:00:30Z '[{"type":"text","text":"R0"}]'
  u 2026-12-06T09:01:00Z '"T1 small"'; a 2026-12-06T09:01:30Z '[{"type":"text","text":"R1"}]'
  for i in 2 3 4; do
    u "2026-12-06T09:0$i:00Z" "$(jq -n --arg s "T$i $mid" '$s')"
    a "2026-12-06T09:0$i:30Z" "$(jq -n --arg s "R$i $mid" '[{type:"text", text:$s}]')"
  done
} > "$TMP/gap.jsonl"
snap s30f "$TMP/gap.jsonl" > /dev/null
r="$(cat "$P/.pass_off/sessions/s30f/reload.md")"
# Whatever is kept must be the newest run: if T2 is dropped, T1 and T0 must be too.
if has "$r" "**User:**
T2 "; then ok=0; else ! has "$r" "**User:**
T1 small" && ! has "$r" "**User:**
T0 small"; ok=$?; fi
[ $ok -eq 0 ] && has "$r" "**User:**
T4 " && has "$r" "- T0 small"; check "budget keeps the newest unbroken run" $?

# 30g. Non-Latin text: the reload keeps the newest exchange and ends in valid UTF-8.
jp="$(awk 'BEGIN { for (i = 0; i < 60; i++) printf "日本語のテキスト、" }')"
{ for i in $(seq 1 10); do
    u "2026-12-06T10:$(printf %02d $i):00Z" "$(jq -n --arg s "質問$i $jp" '$s')"
    a "2026-12-06T10:$(printf %02d $i):30Z" "$(jq -n --arg s "回答$i $jp" '[{type:"text", text:$s}]')"
  done; } > "$TMP/jp.jsonl"
snap s30g "$TMP/jp.jsonl" > /dev/null
out="$(reload s30g compact)"
has "$out" "質問10" && has "$out" "回答10" && printf '%s' "$out" | valid_utf8 &&
  [ "$(printf '%s' "$out" | jq -R -s 'length')" -lt 10000 ]
check "non-Latin reload keeps the newest and stays valid UTF-8" $?

# 30h. Synthetic replies, interrupted-turn markers, and scheduled-task prompts are not exchanges.
{
  u 2026-12-06T11:00:00Z '"REAL question"'
  a 2026-12-06T11:00:10Z '[{"type":"text","text":"REAL answer"}]'
  a 2026-12-06T11:00:20Z '[{"type":"text","text":"No response requested."}]' '{"message":{"role":"assistant","model":"<synthetic>","content":[{"type":"text","text":"No response requested."}]}}'
  u 2026-12-06T11:01:00Z '"[Request interrupted by user]"'
  u 2026-12-06T11:02:00Z '"<scheduled-task name=\"x\">SCHEDULED-PROMPT</scheduled-task>"'
  a 2026-12-06T11:02:10Z '[{"type":"text","text":"Prompt is too long"}]' '{"isApiErrorMessage":true}'
} > "$TMP/synthetic.jsonl"
snap s30h "$TMP/synthetic.jsonl" > /dev/null
r="$(cat "$P/.pass_off/sessions/s30h/reload.md")"
has "$r" "## The last 1 exchanges" && has "$r" "REAL answer" && ! has "$r" "No response requested" &&
  ! has "$r" "Request interrupted" && ! has "$r" "SCHEDULED-PROMPT" && ! has "$r" "Prompt is too long"
check "synthetic replies, interruptions, and scheduled prompts skipped" $?

# 31. With GNU-style stat and date (Linux), the handoff time still appears.
SHIM="$TMP/gnu"; mkdir -p "$SHIM"
cat > "$SHIM/stat" <<'SH'
#!/bin/bash
# GNU stat: -c %Y prints epoch; -f means "file system" and prints text.
if [ "$1" = "-c" ]; then exec /usr/bin/stat -f %m "$3"; fi
if [ "$1" = "-f" ]; then echo "  File: \"$3\""; echo "    ID: 0 Namelen: 255"; exit 0; fi
exec /usr/bin/stat "$@"
SH
cat > "$SHIM/date" <<'SH'
#!/bin/bash
# GNU date: --version works, -d @EPOCH formats, -r takes a file.
case "$1" in
  --version) echo "date (GNU coreutils) 9.4"; exit 0 ;;
  -d) e="${2#@}"; shift 2; exec /bin/date -r "$e" "$@" ;;
  -r) [ -e "$2" ] || { echo "date: $2: No such file" >&2; exit 1; }; f="$2"; shift 2; exec /bin/date -r "$(/usr/bin/stat -f %m "$f")" "$@" ;;
  *) exec /bin/date "$@" ;;
esac
SH
chmod +x "$SHIM/stat" "$SHIM/date"
echo "handoff body" > "$P/docs/HANDOFF_gnu.md"; echo "docs/HANDOFF_gnu.md" > "$P/.pass_off/active-handoff"
want="$(/bin/date -r "$(/usr/bin/stat -f %m "$P/docs/HANDOFF_gnu.md")" '+%Y-%m-%d %H:%M')"
o1="$(PATH="$SHIM:$PATH" snap s31)"
o2="$(jq -n --arg c "$P" '{cwd:$c, source:"compact"}' | PATH="$SHIM:$PATH" bash "$SCRIPTS/reload-plan.sh" handoff 2>&1)"
rm -f "$P/.pass_off/active-handoff"
has "$o1" "written $want" && has "$o2" "Written: $want" && has "$o2" "Handoff file:" && ! has "$o2" "syntax error"
check "GNU stat and date give the handoff time" $?

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
