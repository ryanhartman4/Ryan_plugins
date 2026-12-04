#!/bin/bash
# Stop hook: ask Claude for a handoff once the context window passes a threshold.
#
# Claude Code gives hooks no context-usage figure, so this script estimates it
# from the session transcript: the last main-thread reply's input_tokens +
# cache_creation_input_tokens + cache_read_input_tokens, the same sum the
# status line uses, divided by the window size. The transcript's usage fields
# are not a documented interface. If they are missing, the script stays silent.
#
# It fires once per stretch of work. Firing records the session in the plugin
# data folder. A later turn below the threshold, such as the first one after a
# compaction, clears the record, so the next crossing fires again.
#
# stdin:  the Stop hook's JSON (uses .session_id, .transcript_path, .stop_hook_active)
# stdout: nothing, or JSON with hookSpecificOutput.additionalContext
# env:    CLAUDE_PLUGIN_OPTION_THRESHOLD_PERCENT      default 60
#         CLAUDE_PLUGIN_OPTION_CONTEXT_WINDOW_TOKENS  default 1,000,000, or 200,000
#                                                     when CLAUDE_CODE_DISABLE_1M_CONTEXT is set
#         CLAUDE_PLUGIN_DATA                          where the fired-once records live
# tests:  bash tests/test-handoff-trigger.sh  (from the plugin folder)
#
# It only reads the transcript, and it always exits 0 so it can never block a session.

is_int() { case "$1" in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac; }

threshold="${CLAUDE_PLUGIN_OPTION_THRESHOLD_PERCENT:-}"
is_int "$threshold" && [ "$threshold" -ge 1 ] && [ "$threshold" -le 99 ] || threshold=60

window="${CLAUDE_PLUGIN_OPTION_CONTEXT_WINDOW_TOKENS:-}"
if ! is_int "$window" || [ "$window" -lt 1000 ]; then
  if [ -n "${CLAUDE_CODE_DISABLE_1M_CONTEXT:-}" ] && [ "$CLAUDE_CODE_DISABLE_1M_CONTEXT" != "0" ]; then
    window=200000
  else
    window=1000000
  fi
fi

input="$(cat 2>/dev/null)"
active="$(printf '%s' "$input" | jq -r '.stop_hook_active // false' 2>/dev/null)"
[ "$active" = "true" ] && exit 0

session="$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null)"
transcript="$(printf '%s' "$input" | jq -r '.transcript_path // empty' 2>/dev/null)"
[ -n "$session" ] && [ -f "$transcript" ] || exit 0

# Only the tail of the transcript, which can grow to many megabytes. The last
# main-thread reply with a usage block holds the current context size.
tokens="$(tail -n 400 "$transcript" 2>/dev/null |
  jq -r 'select(.type == "assistant" and (.isSidechain // false) == false and .message.usage != null)
         | .message.usage
         | ((.input_tokens // 0) + (.cache_creation_input_tokens // 0) + (.cache_read_input_tokens // 0))' 2>/dev/null |
  grep -E '^[0-9]+$' | tail -n 1)"
is_int "$tokens" && [ "$tokens" -gt 0 ] || exit 0

percent=$((tokens * 100 / window))

state_dir="${CLAUDE_PLUGIN_DATA:-${TMPDIR:-/tmp}/pass_off}"
state="$state_dir/handoff-fired-$(printf '%s' "$session" | tr -c 'A-Za-z0-9_-' '_')"

if [ "$percent" -lt "$threshold" ]; then
  rm -f "$state" 2>/dev/null
  exit 0
fi

[ -e "$state" ] && exit 0
mkdir -p "$state_dir" 2>/dev/null && : > "$state" 2>/dev/null

# Thousands separators, portable across BSD and GNU tools.
commas() { awk -v n="$1" 'BEGIN { s = ""; while (length(n) > 3) { s = "," substr(n, length(n) - 2) s; n = substr(n, 1, length(n) - 3) } print n s }'; }
tokens_fmt="$(commas "$tokens")"
window_fmt="$(commas "$window")"

message="The context window is about ${percent}% full (${tokens_fmt} of ${window_fmt} tokens), past the ${threshold}% handoff point set by the pass_off plugin. Before you stop, run the pass_off:pass_off skill now to write a handoff, so this work survives the next compaction. Then tell the user in one or two plain sentences that you saved a handoff and where, and end your turn. Do not start new work."

jq -nc --arg m "$message" '{hookSpecificOutput: {hookEventName: "Stop", additionalContext: $m}}'
exit 0
