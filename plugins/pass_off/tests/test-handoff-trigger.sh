#!/bin/bash
# Tests for scripts/handoff-trigger.sh. Run from the plugin folder: bash tests/test-handoff-trigger.sh
# Each case writes a fake transcript, feeds the Stop hook's stdin JSON, and checks stdout.

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/scripts/handoff-trigger.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
pass=0
fail=0

# Keep the real plugin data, settings, and environment out of the tests.
export CLAUDE_PLUGIN_DATA="$TMP/data"
export CLAUDE_CONFIG_DIR="$TMP/config"
mkdir -p "$CLAUDE_CONFIG_DIR"
unset CLAUDE_PLUGIN_OPTION_THRESHOLD_PERCENT CLAUDE_PLUGIN_OPTION_COMPACT_WINDOW_TOKENS \
  CLAUDE_CODE_AUTO_COMPACT_WINDOW CLAUDE_CODE_DISABLE_1M_CONTEXT DISABLE_AUTO_COMPACT

check() { # check <name> <condition exit code>
  if [ "$2" -eq 0 ]; then pass=$((pass + 1)); echo "ok   $1"
  else fail=$((fail + 1)); echo "FAIL $1"; fi
}

has() { printf '%s' "$1" | grep -qF -- "$2"; }

reply() { # reply <tokens> [sidechain] [model]: one assistant line with that context size
  jq -nc --argjson t "$1" --argjson s "${2:-false}" --arg m "${3:-claude-opus-5-5}" \
    '{type:"assistant", isSidechain:$s, message:{role:"assistant", model:$m, usage:{input_tokens:10, cache_creation_input_tokens:($t - 1010), cache_read_input_tokens:1000, output_tokens:50}}}'
}

boundary() { # boundary <trigger> <preTokens>
  jq -nc --arg t "$1" --argjson p "$2" '{type:"system", subtype:"compact_boundary", compactMetadata:{trigger:$t, preTokens:$p}}'
}

transcript() { # transcript <file> <tokens> [sidechain tokens]
  {
    echo '{"type":"user","message":{"role":"user","content":"hi"}}'
    reply "$2"
    [ -n "${3:-}" ] && reply "$3" true
  } > "$1"
}

run() { # run <session id> <transcript> [stop_hook_active]
  jq -n --arg s "$1" --arg t "$2" --argjson a "${3:-false}" \
    '{session_id:$s, transcript_path:$t, cwd:"/tmp", hook_event_name:"Stop", stop_hook_active:$a}' |
    bash "$SCRIPT"
}

# --- Firing ------------------------------------------------------------------

# 1. Below 60% of the default 400,000 compaction window: silent.
transcript "$TMP/t1.jsonl" 200000
out="$(run s1 "$TMP/t1.jsonl")"; rc=$?
[ -z "$out" ] && [ $rc -eq 0 ]; check "50% of 400K is silent" $?

# 2. At 62% of 400,000: asks for a handoff, as valid JSON, with the numbers.
transcript "$TMP/t2.jsonl" 248000
out="$(run s2 "$TMP/t2.jsonl")"
ctx="$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null)"
[ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.hookEventName' 2>/dev/null)" = "Stop" ] &&
  has "$ctx" "62%" && has "$ctx" "248,000 of about 400,000 tokens" && has "$ctx" "pass_off:pass_off"
check "62% of 400K asks for a handoff" $?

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
transcript "$TMP/t7.jsonl" 180000
out="$(CLAUDE_PLUGIN_OPTION_THRESHOLD_PERCENT=40 run s7 "$TMP/t7.jsonl")"
has "$out" "45%"; check "custom threshold of 40 fires at 45%" $?

# --- Which compaction window ---------------------------------------------------

# 8. Saved plugin setting wins: 650,000 of 1,000,000 is 65%.
transcript "$TMP/t8.jsonl" 650000
out="$(CLAUDE_PLUGIN_OPTION_COMPACT_WINDOW_TOKENS=1000000 CLAUDE_CODE_AUTO_COMPACT_WINDOW=200000 run s8 "$TMP/t8.jsonl")"
has "$out" "65%" && has "$out" "about 1,000,000"; check "saved setting wins over everything" $?

# 9. CLAUDE_CODE_AUTO_COMPACT_WINDOW, in plain, k, and M forms.
out1="$(CLAUDE_CODE_AUTO_COMPACT_WINDOW=1000000 run s9a "$TMP/t8.jsonl")"
out2="$(CLAUDE_CODE_AUTO_COMPACT_WINDOW=1M run s9b "$TMP/t8.jsonl")"
transcript "$TMP/t9.jsonl" 325000
out3="$(CLAUDE_CODE_AUTO_COMPACT_WINDOW=500k run s9c "$TMP/t9.jsonl")"
has "$out1" "65%" && has "$out2" "65%" && has "$out3" "65%"; check "env window in plain, M, and k forms" $?

# 10. The session's last auto-compaction point is used when nothing is set.
{ boundary manual 900000; boundary auto 967000; reply 30000; reply 640000; } > "$TMP/t10.jsonl"
out="$(run s10 "$TMP/t10.jsonl")"
has "$out" "66%" && has "$out" "about 967,000"; check "learns the window from a past auto-compaction" $?

# 11. A manual compaction, or an implausibly tiny auto one, is not learned.
{ boundary manual 900000; boundary auto 30000; reply 248000; } > "$TMP/t11.jsonl"
out="$(run s11 "$TMP/t11.jsonl")"
has "$out" "about 400,000"; check "ignores manual and tiny compaction points" $?

# 11a. A learned point under 100,000 is ignored: idle compaction, not the window.
{ boundary auto 60000; reply 40000; } > "$TMP/t11a.jsonl"
out="$(run s11a "$TMP/t11a.jsonl")"
[ -z "$out" ]; check "learned point under 100K ignored" $?

# 11b. A small real auto-compaction point, such as 120,000, is learned.
{ boundary auto 120000; reply 30000; reply 80000; } > "$TMP/t11b.jsonl"
out="$(run s11b "$TMP/t11b.jsonl")"
has "$out" "66%" && has "$out" "about 120,000"; check "learns a small compaction point" $?

# 12. Auto-compaction switched off in settings: uses the 1M model window.
echo '{"autoCompactEnabled": false}' > "$CLAUDE_CONFIG_DIR/settings.json"
out="$(run s12 "$TMP/t2.jsonl")"
transcript "$TMP/t12.jsonl" 620000
out2="$(run s12b "$TMP/t12.jsonl")"
rm -f "$CLAUDE_CONFIG_DIR/settings.json"
[ -z "$out" ] && has "$out2" "62%" && has "$out2" "about 1,000,000"
check "autoCompactEnabled false uses the 1M window" $?

# 13. DISABLE_AUTO_COMPACT does the same; with 1M also off, the window is 200K.
out="$(DISABLE_AUTO_COMPACT=1 run s13 "$TMP/t12.jsonl")"
out2="$(CLAUDE_CODE_DISABLE_1M_CONTEXT=1 run s13b "$TMP/t7.jsonl")"
has "$out" "62%" && has "$out2" "90%" && has "$out2" "about 200,000"
check "DISABLE_AUTO_COMPACT and the 200K model window" $?

# 13b. autoCompactWindow in the user settings file.
echo '{"autoCompactWindow": 200000}' > "$CLAUDE_CONFIG_DIR/settings.json"
transcript "$TMP/t13c.jsonl" 190000
out="$(run s13c "$TMP/t13c.jsonl")"
has "$out" "95%" && has "$out" "about 200,000"; check "settings autoCompactWindow is read" $?

# 13c. The model's /autocompact value in modelSettings wins over autoCompactWindow.
echo '{"autoCompactWindow": 200000, "modelSettings": {"claude-opus-5-5": {"autoCompactWindow": 1000000}}}' > "$CLAUDE_CONFIG_DIR/settings.json"
out="$(run s13d "$TMP/t8.jsonl")"
rm -f "$CLAUDE_CONFIG_DIR/settings.json"
has "$out" "65%" && has "$out" "about 1,000,000"; check "modelSettings autoCompactWindow wins" $?

# 13d. An older 200K model, by its name in the transcript, defaults to 200K.
{ echo '{"type":"user","message":{"role":"user","content":"hi"}}'; reply 130000 false claude-sonnet-4-6; } > "$TMP/t13e.jsonl"
out="$(run s13e "$TMP/t13e.jsonl")"
has "$out" "65%" && has "$out" "about 200,000"; check "200K model defaults to a 200K window" $?

# 13e. Mythos is a 1M model: it defaults to the 400K auto window.
{ echo '{"type":"user","message":{"role":"user","content":"hi"}}'; reply 260000 false claude-mythos-5-2; } > "$TMP/t13f.jsonl"
out="$(run s13f "$TMP/t13f.jsonl")"
has "$out" "65%" && has "$out" "about 400,000"; check "Mythos defaults to the 1M model's auto window" $?

# --- Bad input ---------------------------------------------------------------

# 14. A later sidechain reply does not count; the main reply does.
transcript "$TMP/t14.jsonl" 100000 900000
out="$(run s14 "$TMP/t14.jsonl")"
[ -z "$out" ]; check "sidechain usage ignored" $?

# 15. Missing transcript, empty stdin, malformed stdin, and garbage settings: silent, exit 0.
out="$(run s15 "$TMP/nope.jsonl")"; rc1=$?
out2="$(bash "$SCRIPT" < /dev/null)"; rc2=$?
out3="$(echo 'not json' | bash "$SCRIPT")"; rc3=$?
out4="$(CLAUDE_PLUGIN_OPTION_THRESHOLD_PERCENT=abc CLAUDE_PLUGIN_OPTION_COMPACT_WINDOW_TOKENS=0 CLAUDE_CODE_AUTO_COMPACT_WINDOW=lots run s15 "$TMP/t1.jsonl")"; rc4=$?
[ -z "$out$out2$out3$out4" ] && [ $((rc1 + rc2 + rc3 + rc4)) -eq 0 ]
check "bad input is silent and exits 0" $?

# 16. Garbage threshold falls back to 60 instead of firing at 0%.
out="$(CLAUDE_PLUGIN_OPTION_THRESHOLD_PERCENT=abc run s16 "$TMP/t2.jsonl")"
has "$out" "62%"; check "bad threshold falls back to 60" $?

# 17. A transcript with no usage yet: silent.
echo '{"type":"user","message":{"role":"user","content":"hi"}}' > "$TMP/t17.jsonl"
out="$(run s17 "$TMP/t17.jsonl")"
[ -z "$out" ]; check "no usage yet is silent" $?

# 17b. Unwritable plugin data folder: falls back to a temp folder, fires once, not every stop.
mkdir -p "$TMP/ro" "$TMP/tmpdir"; chmod 500 "$TMP/ro"
o1="$(TMPDIR="$TMP/tmpdir" CLAUDE_PLUGIN_DATA="$TMP/ro/sub" run s17b "$TMP/t2.jsonl")"
o2="$(TMPDIR="$TMP/tmpdir" CLAUDE_PLUGIN_DATA="$TMP/ro/sub" run s17b "$TMP/t2.jsonl")"
# Both folders unwritable: silent.
mkdir -p "$TMP/ro2"; chmod 500 "$TMP/ro2"
o3="$(TMPDIR="$TMP/ro2" CLAUDE_PLUGIN_DATA="$TMP/ro/sub" run s17c "$TMP/t2.jsonl")"
chmod 700 "$TMP/ro" "$TMP/ro2"
# After compaction (a turn below the threshold) it re-arms and fires again.
chmod 500 "$TMP/ro"
TMPDIR="$TMP/tmpdir" CLAUDE_PLUGIN_DATA="$TMP/ro/sub" run s17b "$TMP/t4.jsonl" > /dev/null
o4="$(TMPDIR="$TMP/tmpdir" CLAUDE_PLUGIN_DATA="$TMP/ro/sub" run s17b "$TMP/t2.jsonl")"
chmod 700 "$TMP/ro"
has "$o1" "pass_off:pass_off" && [ -z "$o2" ] && [ -z "$o3" ] && has "$o4" "pass_off:pass_off"
check "unwritable data folder falls back, fires once, re-arms" $?

# 18. A session id with path characters cannot escape the data folder.
out="$(run '../../evil' "$TMP/t2.jsonl")"
[ ! -e "$TMP/evil" ] && has "$out" "pass_off:pass_off"; check "session id is sanitized" $?

# 19. A long transcript: only the tail is read for usage, and the last main reply wins.
{
  for i in $(seq 1 3000); do echo '{"type":"user","message":{"role":"user","content":"filler"}}'; done
  reply 280000
} > "$TMP/t19.jsonl"
out="$(run s19 "$TMP/t19.jsonl")"
has "$out" "70%"; check "long transcript reads the last reply" $?

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
