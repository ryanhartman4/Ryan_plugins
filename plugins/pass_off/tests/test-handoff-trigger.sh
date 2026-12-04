#!/bin/bash
# Tests for scripts/handoff-trigger.sh. Run from the plugin folder: bash tests/test-handoff-trigger.sh
# Each case writes a fake transcript, feeds the Stop hook's stdin JSON, and checks stdout.

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/scripts/handoff-trigger.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
pass=0
fail=0

# Keep the real plugin data folder and settings out of the tests.
export CLAUDE_PLUGIN_DATA="$TMP/data"
unset CLAUDE_PLUGIN_OPTION_THRESHOLD_PERCENT CLAUDE_PLUGIN_OPTION_CONTEXT_WINDOW_TOKENS CLAUDE_CODE_DISABLE_1M_CONTEXT

check() { # check <name> <condition exit code>
  if [ "$2" -eq 0 ]; then pass=$((pass + 1)); echo "ok   $1"
  else fail=$((fail + 1)); echo "FAIL $1"; fi
}

has() { printf '%s' "$1" | grep -qF -- "$2"; }

# transcript <file> <context tokens> [sidechain tokens]: one main reply, then
# optionally a later sidechain reply with a different count.
transcript() {
  local f="$1" tokens="$2"
  {
    echo '{"type":"user","message":{"role":"user","content":"hi"}}'
    jq -nc --argjson t "$tokens" \
      '{type:"assistant", isSidechain:false, message:{role:"assistant", usage:{input_tokens:10, cache_creation_input_tokens:($t - 1010), cache_read_input_tokens:1000, output_tokens:50}}}'
    if [ -n "${3:-}" ]; then
      jq -nc --argjson t "$3" \
        '{type:"assistant", isSidechain:true, message:{role:"assistant", usage:{input_tokens:$t, cache_creation_input_tokens:0, cache_read_input_tokens:0, output_tokens:5}}}'
    fi
  } > "$f"
}

run() { # run <session id> <transcript> [stop_hook_active]
  jq -n --arg s "$1" --arg t "$2" --argjson a "${3:-false}" \
    '{session_id:$s, transcript_path:$t, cwd:"/tmp", hook_event_name:"Stop", stop_hook_active:$a}' |
    bash "$SCRIPT"
}

# 1. Below the threshold: silent.
transcript "$TMP/t1.jsonl" 500000
out="$(run s1 "$TMP/t1.jsonl")"; rc=$?
[ -z "$out" ] && [ $rc -eq 0 ]; check "below 60% is silent" $?

# 2. At 62% of the default 1,000,000 window: asks for a handoff, as valid JSON.
transcript "$TMP/t2.jsonl" 620000
out="$(run s2 "$TMP/t2.jsonl")"
ctx="$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null)"
[ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.hookEventName' 2>/dev/null)" = "Stop" ] &&
  has "$ctx" "62%" && has "$ctx" "pass_off:pass_off" && has "$ctx" "620,000 of 1,000,000 tokens"
check "at 62% asks for a handoff" $?

# 3. Fires once: the next turn in the same session, still above, is silent.
out="$(run s2 "$TMP/t2.jsonl")"
[ -z "$out" ]; check "fires once per session stretch" $?

# 4. Re-arms after compaction: below the threshold clears it, above fires again.
transcript "$TMP/t4.jsonl" 40000
run s2 "$TMP/t4.jsonl" > /dev/null
out="$(run s2 "$TMP/t2.jsonl")"
has "$out" "pass_off:pass_off"; check "re-arms after context drops" $?

# 5. Sessions are independent.
out="$(run s5 "$TMP/t2.jsonl")"
has "$out" "pass_off:pass_off"; check "another session fires on its own" $?

# 6. stop_hook_active: never fires, so it cannot loop.
out="$(run s6 "$TMP/t2.jsonl" true)"
[ -z "$out" ]; check "silent while a stop hook is already continuing" $?

# 7. Threshold setting.
transcript "$TMP/t7.jsonl" 450000
out="$(CLAUDE_PLUGIN_OPTION_THRESHOLD_PERCENT=40 run s7 "$TMP/t7.jsonl")"
has "$out" "45%"; check "custom threshold of 40 fires at 45%" $?

# 8. Window setting: 130,000 of 200,000 is 65%.
transcript "$TMP/t8.jsonl" 130000
out="$(CLAUDE_PLUGIN_OPTION_CONTEXT_WINDOW_TOKENS=200000 run s8 "$TMP/t8.jsonl")"
has "$out" "65%"; check "custom 200,000 window" $?

# 9. 1M turned off and no window setting: assumes 200,000.
out="$(CLAUDE_CODE_DISABLE_1M_CONTEXT=1 run s9 "$TMP/t8.jsonl")"
has "$out" "65%"; check "CLAUDE_CODE_DISABLE_1M_CONTEXT assumes 200,000" $?

# 10. A later sidechain reply does not count; the main reply does.
transcript "$TMP/t10.jsonl" 100000 900000
out="$(run s10 "$TMP/t10.jsonl")"
[ -z "$out" ]; check "sidechain usage ignored" $?

# 11. Missing transcript, empty stdin, malformed stdin, and garbage settings: silent, exit 0.
out="$(run s11 "$TMP/nope.jsonl")"; rc1=$?
out2="$(bash "$SCRIPT" < /dev/null)"; rc2=$?
out3="$(echo 'not json' | bash "$SCRIPT")"; rc3=$?
out4="$(CLAUDE_PLUGIN_OPTION_THRESHOLD_PERCENT=abc CLAUDE_PLUGIN_OPTION_CONTEXT_WINDOW_TOKENS=0 run s11 "$TMP/t1.jsonl")"; rc4=$?
[ -z "$out$out2$out3$out4" ] && [ $((rc1 + rc2 + rc3 + rc4)) -eq 0 ]
check "bad input is silent and exits 0" $?

# 12. Garbage settings fall back to the defaults instead of firing at 0%.
out="$(CLAUDE_PLUGIN_OPTION_THRESHOLD_PERCENT=abc run s12 "$TMP/t2.jsonl")"
has "$out" "62%"; check "bad threshold falls back to 60" $?

# 13. A transcript with no usage yet: silent.
echo '{"type":"user","message":{"role":"user","content":"hi"}}' > "$TMP/t13.jsonl"
out="$(run s13 "$TMP/t13.jsonl")"
[ -z "$out" ]; check "no usage yet is silent" $?

# 14. A session id with path characters cannot escape the data folder.
out="$(run '../../evil' "$TMP/t2.jsonl")"
[ ! -e "$TMP/evil" ] && [ ! -e "$TMP/data/../../evil" ] && has "$out" "pass_off:pass_off"
check "session id is sanitized" $?

# 15. A long transcript: only the tail is read, and the last main reply wins.
{
  for i in $(seq 1 3000); do echo '{"type":"user","message":{"role":"user","content":"filler"}}'; done
  jq -nc '{type:"assistant", message:{usage:{input_tokens:700000, cache_creation_input_tokens:0, cache_read_input_tokens:0}}}'
} > "$TMP/t15.jsonl"
out="$(run s15 "$TMP/t15.jsonl")"
has "$out" "70%"; check "long transcript reads the last reply" $?

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
