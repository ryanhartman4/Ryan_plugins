#!/bin/bash
# PreCompact hook: save the user's own words, then steer the compaction summary.
#
# Claude Code's summary paraphrases everything, the user's instructions
# included. Codex keeps the user's recent messages word for word and
# compresses only the model's work. This hook copies that rule:
#
# 1. It copies every message the user typed in this session from the
#    transcript, newest first, up to a budget, into
#    .pass_off/sessions/<session id>/user-messages.md. It skips tool results,
#    hook output, system reminders, and messages from subagents and other
#    sessions. reload-messages.sh prints the newest part after compaction.
# 2. It prints instructions for the summary. Claude Code adds a PreCompact
#    hook's stdout to the summary prompt.
#
# The model is not taking a turn when this runs, so it cannot write a handoff.
# The Stop hook in handoff-trigger.sh asks for one earlier.
#
# stdin:  the PreCompact hook's JSON (uses .session_id, .transcript_path, .cwd, .trigger)
# stdout: summary instructions, kept under Claude Code's 10,000-character cap
# env:    PASS_OFF_MESSAGES_BUDGET_CHARS  default 240,000 (about 64,000 tokens, Codex's budget)
# tests:  bash tests/test-compaction.sh  (from the plugin folder)
#
# It never blocks compaction and always exits 0.

. "$(dirname "$0")/lib.sh"

budget="${PASS_OFF_MESSAGES_BUDGET_CHARS:-240000}"
case "$budget" in '' | *[!0-9]*) budget=240000 ;; esac

input="$(cat 2>/dev/null)"
session="$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null)"
transcript="$(printf '%s' "$input" | jq -r '.transcript_path // empty' 2>/dev/null)"
cwd="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)"
trigger="$(printf '%s' "$input" | jq -r '.trigger // "unknown"' 2>/dev/null)"

root="$(pass_off_root "$cwd")"
messages_file=""

# --- 1. Save the user's messages -------------------------------------------------

if [ -n "$session" ] && [ -f "$transcript" ]; then
  dir="$(pass_off_session_dir "$root" "$session")"
  if mkdir -p "$dir" 2>/dev/null; then
    pass_off_ignore_self "$root"
    # Prune session folders untouched for 30 days. Touch this session's folder
    # first: a session resumed after a month must not delete its own files.
    touch "$dir" 2>/dev/null
    find "$root/.pass_off/sessions" -mindepth 1 -maxdepth 1 -type d -mtime +30 ! -path "$dir" -exec rm -rf {} + 2>/dev/null

    # One JSON line per message the user typed, oldest first. The helpers use
    # string splits, not regexes, so a huge or odd paste stays fast.
    extracted="$(jq -c -R '
      def textof:
        if type == "string" then .
        elif type == "array" then
          [ .[] | if .type == "text" then .text elif .type == "image" then "[image]" else empty end ] | join("\n")
        else "" end;
      # These helpers cut with split and join only. jq 1.7.1, the macOS system
      # jq, counts index() in bytes but slices in characters, so cutting at an
      # index() offset garbles any text with a non-ASCII character before it.
      #
      # Remove every <tag ...>...</tag> block, with or without attributes. An
      # opener with no closer, or a longer tag name, stays as typed.
      def strip_tag($t):
        ("<" + $t) as $o | ("</" + $t + ">") as $c
        | split($o)
        | .[0] + (.[1:] | map(
            split($c) as $parts
            | if (startswith(">") or startswith(" ")) and ($parts | length) > 1 then ($parts[1:] | join($c))
              else $o + . end) | join(""));
      # Trim whitespace at both ends.
      def trimws:
        explode as $e
        | [ $e | to_entries[] | select(.value | IN(32, 9, 10, 13) | not) | .key ] as $k
        | if ($k | length) == 0 then "" else ($e[$k[0]:($k[-1] + 1)] | implode) end;
      # Text between the first $o and the next $c, or "" when $o is missing.
      def between($o; $c):
        split($o) as $p | if ($p | length) > 1 then ($p[1:] | join($o) | split($c) | .[0]) else "" end;
      # Blocks the app or harness adds to a user turn; none of them is typed by the user.
      def clean:
        .[0:300000]
        | strip_tag("system-reminder") | strip_tag("side-sessions-event")
        | strip_tag("ci-monitor-event") | strip_tag("artifact-view-context")
        | split("<artifact-content-authored-by-others/>") | join("")
        | trimws;
      def shorten:
        if startswith("<command-") then
          ("/" + (between("<command-name>"; "</command-name>") | ltrimstr("/"))
           + " " + between("<command-args>"; "</command-args>")) | trimws
        elif startswith("<bash-input>") then
          "! " + between("<bash-input>"; "</bash-input>")
        else . end;
      fromjson?
      | if .type == "user"
           and ((.isMeta // false) | not) and ((.isSidechain // false) | not)
           and ((.isCompactSummary // false) | not)
           and ((.message.content | type) == "string"
                or ((.message.content | type) == "array" and ([.message.content[]?.type] | any(. == "text"))))
        then {ts: (.timestamp // ""), t: (.message.content | textof | clean)}
        elif .type == "attachment" and .attachment.type? == "queued_command"
           and (.attachment.origin.kind? // "") == "human" and ((.isSidechain // false) | not)
        then {ts: (.attachment.timestamp // .timestamp // ""), t: (.attachment.prompt | textof | clean)}
        else empty end
      | select(.t != "")
      | select(.t | test("^<(task-notification|local-command-stdout|local-command-caveat|agent-message|cross-session-message)") | not)
      | .t |= shorten
      | select(.t != "/" and .t != "! ")
    ' "$transcript" 2>/dev/null)"

    now="$(date -u '+%Y-%m-%d %H:%M UTC')"
    body="$(printf '%s\n' "$extracted" | jq -r -s --argjson budget "$budget" '
      map(select(type == "object")) | reverse
      | reduce .[] as $m ({out: [], used: 0, kept: 0, cut: 0, dropped: 0, full: false};
          if .full then .dropped += 1
          else
            ("## " + (($m.ts // "")[0:16] | sub("T"; " ")) + " UTC\n\n") as $head
            | ($head | length) as $hl
            | ($m.t | length) as $tl
            | if .used + $hl + $tl + 2 <= $budget then
                .out += [$head + $m.t + "\n"] | .used += $hl + $tl + 2 | .kept += 1
              elif $budget - .used - $hl > 500 then
                .out += [$head + $m.t[0:($budget - .used - $hl - 80)] + "\n\n[Truncated: the rest of this message did not fit the budget.]\n"]
                | .kept += 1 | .cut += 1 | .full = true
              else .dropped += 1 | .full = true end
          end)
      | def n($k; $w): "\($k) \($w)\(if $k == 1 then "" else "s" end)";
        "\(n(.kept; "message")) saved, newest first\(if .cut > 0 then ", the oldest one truncated" else "" end)\(if .dropped > 0 then "; \(n(.dropped; "older message")) did not fit" else "" end).\n\n" + (.out | join("\n"))
    ' 2>/dev/null)"

    if [ -n "$body" ]; then
      tmp="$dir/.user-messages.tmp"
      {
        echo "<!-- pass_off user-messages session=$session -->"
        echo "# The user's messages, word for word"
        echo
        echo "Saved by the pass_off plugin before a compaction ($trigger) on $now. $body"
      } > "$tmp" 2>/dev/null && mv -f "$tmp" "$dir/user-messages.md" 2>/dev/null && messages_file="$dir/user-messages.md"
    fi
  fi
fi

# --- 2. Steer the summary ------------------------------------------------------------

start="$cwd"; [ -d "$start" ] || start="$root"
plan="$(pass_off_marker_target "$start" plan)"
handoff="$(pass_off_marker_target "$start" handoff)"

echo "Instructions from the pass_off plugin for this summary. Follow them along with the usual rules."
echo
echo "1. Quote the user's standing instructions, constraints, and preferences word for word, in quotation marks, each with what it applies to. Do not paraphrase them."
if [ -n "$messages_file" ]; then
  echo "   The user's messages are saved word for word at $messages_file, and the newest of them are reloaded after compaction. Keep the quotes short and exact, and do not restate whole messages."
fi
echo "2. List every decision made in this session, with its reason and who made it: the user or Claude."
echo "3. List the approaches tried and rejected, and why each one failed, so they are not tried again."
echo "4. State exactly what was in flight when compaction began: the file, the step, the command that was running, and the next action."
echo "5. Separate what was verified, and how, from what is assumed."
echo "6. Drop cautions and warnings whose reason no longer holds. For each rule you keep, give its scope and its reason."
n=7
if [ -n "$plan" ]; then
  echo "$n. The active plan is $plan. Name it in the summary as the record of the goal, the steps, and the decisions."
  n=$((n + 1))
fi
if [ -n "$handoff" ] && [ -f "$handoff" ]; then
  written=""
  mt="$(pass_off_mtime "$handoff")" && written="$(pass_off_date "$mt" '%Y-%m-%d %H:%M')"
  echo "$n. The latest handoff is $handoff${written:+, written $written}. Name it in the summary, and say that work after that time is not in it."
fi

exit 0
