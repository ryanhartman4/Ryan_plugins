#!/bin/bash
# Tests for scripts/reload-previous.sh. Run from the plugin folder: bash tests/test-previous-session.sh

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/scripts/reload-previous.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
pass=0
fail=0
unset CLAUDE_PLUGIN_OPTION_PREVIOUS_SESSION_HOURS

check() { # check <name> <condition exit code>
  if [ "$2" -eq 0 ]; then pass=$((pass + 1)); echo "ok   $1"
  else fail=$((fail + 1)); echo "FAIL $1"; fi
}
has() { printf '%s' "$1" | grep -qF -- "$2"; }
# Strict UTF-8 check. macOS iconv rejects some long valid input, so use Python.
valid_utf8() { python3 -c 'import sys; sys.stdin.buffer.read().decode("utf-8")' 2>/dev/null; }

conv() { # conv <file> <tag>: a short conversation whose text carries the tag
  {
    jq -nc --arg t "$2" '{type:"user", timestamp:"2026-12-05T09:00:00Z", message:{role:"user", content:("QUESTION-" + $t)}}'
    jq -nc --arg t "$2" '{type:"assistant", timestamp:"2026-12-05T09:00:30Z", message:{role:"assistant", content:[{type:"text", text:("ANSWER-" + $t)}]}}'
  } > "$1"
}
age() { # age <file> <minutes ago>
  local s=$(( $(date +%s) - $2 * 60 ))
  touch -t "$(date -r "$s" '+%Y%m%d%H%M.%S' 2>/dev/null || date -d "@$s" '+%Y%m%d%H%M.%S')" "$1"
}
run() { # run <project folder> <session id> [source]
  jq -n --arg t "$1/$2.jsonl" --arg s "$2" --arg src "${3:-startup}" '{session_id:$s, transcript_path:$t, cwd:"/tmp", source:$src}' |
    bash "$SCRIPT"
}

F="$TMP/project"; mkdir -p "$F"

# 1. The newest other session, ended 30 minutes ago, is shown with its label.
conv "$F/old.jsonl" OLD; age "$F/old.jsonl" 300
conv "$F/prev.jsonl" PREV; age "$F/prev.jsonl" 30
out="$(run "$F" current)"
has "$out" "# The previous session in this project (last active" && has "$out" "30 minutes ago" &&
  has "$out" "QUESTION-PREV" && has "$out" "ANSWER-PREV" && ! has "$out" "QUESTION-OLD" && has "$out" "do not resume"
check "shows the newest other session, labeled" $?

# 2. This session's own transcript is never the previous one.
conv "$F/current.jsonl" SELF; age "$F/current.jsonl" 1
out="$(run "$F" current)"
has "$out" "QUESTION-PREV" && ! has "$out" "QUESTION-SELF"; check "own transcript excluded" $?

# 3. Past the 12-hour window: nothing.
age "$F/prev.jsonl" 800; age "$F/old.jsonl" 900
[ -z "$(run "$F" current)" ]; check "older than 12 hours prints nothing" $?

# 4. The window is a setting, and 0 turns it off.
out="$(CLAUDE_PLUGIN_OPTION_PREVIOUS_SESSION_HOURS=24 run "$F" current)"
out0="$(CLAUDE_PLUGIN_OPTION_PREVIOUS_SESSION_HOURS=0 run "$F" current)"
has "$out" "QUESTION-PREV" && has "$out" "13 hours ago" && [ -z "$out0" ]; check "window setting, and 0 turns it off" $?

# 5. Only at startup: resume, compact, and clear print nothing.
age "$F/prev.jsonl" 30
[ -z "$(run "$F" current resume)$(run "$F" current compact)$(run "$F" current clear)" ]; check "startup only" $?

# 6. Subagent transcripts in subfolders are not sessions.
mkdir -p "$F/current/subagents"; conv "$F/current/subagents/agent-1.jsonl" AGENT; age "$F/current/subagents/agent-1.jsonl" 0
out="$(run "$F" current)"
has "$out" "QUESTION-PREV" && ! has "$out" "QUESTION-AGENT"; check "subagent transcripts ignored" $?

# 7. A previous session with no user messages prints nothing.
G="$TMP/quiet"; mkdir -p "$G"
echo '{"type":"system","subtype":"init"}' > "$G/empty.jsonl"
[ -z "$(run "$G" current)" ]; check "empty previous session prints nothing" $?

# 8. No other sessions, a missing folder, or bad input: silent, exit 0.
H="$TMP/alone"; mkdir -p "$H"
o1="$(run "$H" current)"; r1=$?
o2="$(run "$TMP/missing" current)"; r2=$?
o3="$(echo 'nope' | bash "$SCRIPT")"; r3=$?
o4="$(CLAUDE_PLUGIN_OPTION_PREVIOUS_SESSION_HOURS=abc run "$F" current)"; r4=$?
[ -z "$o1$o2$o3" ] && has "$o4" "QUESTION-PREV" && [ $((r1 + r2 + r3 + r4)) -eq 0 ]
check "bad input is silent and exits 0; a bad window falls back to 12" $?

# 9. A long previous session stays under the 10,000-character cap.
big="$(awk 'BEGIN { for (i = 0; i < 900; i++) printf "lorem ipsum " }')"
{ for i in $(seq 1 12); do
    jq -nc --arg s "$big" '{type:"user", timestamp:"2026-12-05T09:00:00Z", message:{role:"user", content:$s}}'
    jq -nc --arg s "$big" '{type:"assistant", timestamp:"2026-12-05T09:00:30Z", message:{role:"assistant", content:[{type:"text", text:$s}]}}'
  done; } > "$F/prev.jsonl"; age "$F/prev.jsonl" 30
out="$(run "$F" current)"
[ "$(printf '%s' "$out" | wc -c)" -lt 10000 ] && has "$out" "**Claude:**"; check "long previous session under the cap" $?

# 10. A folder path with spaces works.
K="$TMP/Application Support/my project"; mkdir -p "$K"
conv "$K/prev.jsonl" SPACE; age "$K/prev.jsonl" 10
out="$(run "$K" current)"
has "$out" "QUESTION-SPACE"; check "paths with spaces" $?

# 11. A newer transcript with no exchanges is skipped for the real previous session.
age "$K/prev.jsonl" 20
echo '{"type":"file-history-snapshot"}' > "$K/opened-and-closed.jsonl"; age "$K/opened-and-closed.jsonl" 5
out="$(run "$K" current)"
has "$out" "QUESTION-SPACE" && has "$out" "20 minutes ago"; check "empty newer transcript skipped" $?

# 12. Non-Latin text stays valid UTF-8 and under the cap.
jp="$(awk 'BEGIN { for (i = 0; i < 200; i++) printf "日本語のテキスト、" }')"
J="$TMP/jp"; mkdir -p "$J"
{ for i in $(seq 1 10); do
    jq -nc --arg s "質問$i $jp" '{type:"user", timestamp:"2026-12-05T09:00:00Z", message:{role:"user", content:$s}}'
    jq -nc --arg s "回答$i $jp" '{type:"assistant", timestamp:"2026-12-05T09:00:30Z", message:{role:"assistant", content:[{type:"text", text:$s}]}}'
  done; } > "$J/prev.jsonl"; age "$J/prev.jsonl" 10
out="$(run "$J" current)"
has "$out" "質問10" && printf '%s' "$out" | valid_utf8 &&
  [ "$(printf '%s' "$out" | jq -R -s 'length')" -lt 10000 ]
check "non-Latin previous session valid and under the cap" $?

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
