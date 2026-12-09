# Shared jq helpers for the pass_off hooks. Load with: jq -L <scripts dir> 'include "pass_off"; ...'
#
# These helpers cut text with split and join only. jq 1.7.1, the macOS system
# jq, counts index() in bytes but slices in characters, so cutting at an
# index() offset garbles any text with a non-ASCII character before it.

def textof:
  if type == "string" then .
  elif type == "array" then
    [ .[] | if .type == "text" then .text elif .type == "image" then "[image]" else empty end ] | join("\n")
  else "" end;

# Remove every <tag ...>...</tag> block, with or without attributes. An opener
# with no closer, or a longer tag name, stays as typed.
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

# One transcript line (raw text) to zero or one event, in transcript order:
#   {k: "u", ts, t}  a message the user typed
#   {k: "a", ts, t}  text Claude wrote in the main thread (thinking and tool calls skipped)
def event:
  fromjson?
  | if .type == "user"
       and ((.isMeta // false) | not) and ((.isSidechain // false) | not)
       and ((.isCompactSummary // false) | not)
       and ((.message.content | type) == "string"
            or ((.message.content | type) == "array" and ([.message.content[]?.type] | any(. == "text"))))
    then {k: "u", ts: (.timestamp // ""), t: (.message.content | textof | clean)}
    elif .type == "attachment" and .attachment.type? == "queued_command"
       and (.attachment.origin.kind? // "") == "human" and ((.isSidechain // false) | not)
    then {k: "u", ts: (.attachment.timestamp // .timestamp // ""), t: (.attachment.prompt | textof | clean)}
    elif .type == "assistant" and ((.isSidechain // false) | not) and ((.message.content | type) == "array")
       and (.message.model // "") != "<synthetic>" and ((.isApiErrorMessage // false) | not)
    then {k: "a", ts: (.timestamp // ""),
          t: ([.message.content[] | select(.type == "text") | .text] | join("\n") | .[0:50000] | trimws)}
    else empty end
  | select(.t != "")
  | if .k == "u" then
      select(.t | test("^<(task-notification|local-command-stdout|local-command-caveat|agent-message|cross-session-message|scheduled-task)") | not)
      | select(.t | startswith("[Request interrupted") | not)
      | .t |= shorten
      | select(.t != "/" and .t != "! ")
    else . end;

def stamp: (. // "")[0:16] | sub("T"; " ") | . + " UTC";

# Cut to $n characters, marking the cut.
def cap($n): if length > $n then .[0:$n] + " [cut]" else . end;

# Claude's closing text, shortened: its first paragraph, where the answer
# usually sits, and its last line, where it usually asks the user something.
def reply_brief:
  [ split("\n\n")[] | trimws | select(. != "") ] as $p
  | if ($p | length) == 0 then "(no text reply)"
    elif ($p | length) == 1 then $p[0] | cap(650)
    else
      ([ $p[-1] | split("\n")[] | trimws | select(. != "") ] | .[-1] // "") as $last
      | ($p[0] | cap(400)) + "\n[...]\n" + ($last | cap(250))
    end;

# Events (array, transcript order) to turns: each user message with the last
# text Claude wrote before the user's next message.
def turns:
  reduce .[] as $e ([];
    if $e.k == "u" then . + [{ts: $e.ts, u: $e.t, a: ""}]
    elif length > 0 then .[-1].a = $e.t
    else . end);

# Markdown for the last $n exchanges, oldest first, dropping the oldest until
# they fit $budget characters. Then, if $older > 0, the user's earlier
# messages, newest first, up to $older characters.
def exchanges_md($n; $budget; $older):
  turns as $all
  | ($all | .[(if length > $n then length - $n else 0 end):]) as $recent
  | [ $recent[] | "### " + (.ts | stamp) + "\n\n**User:**\n" + (.u | cap(1500)) + "\n\n**Claude:**\n" + (.a | reply_brief) + "\n" ] as $blocks
  # Newest first, stopping at the first block that does not fit, so the kept
  # blocks are always the newest unbroken run. The newest is always kept.
  | (reduce range($blocks | length - 1; -1; -1) as $i ({out: [], used: 0, stop: false};
       if .stop then .
       elif .used + ($blocks[$i] | length) + 1 <= $budget or (.out | length) == 0
       then .out = [$blocks[$i]] + .out | .used += ($blocks[$i] | length) + 1
       else .stop = true end)) as $fit
  | (($all | length) - ($fit.out | length)) as $skip
  | ([ $all[:$skip][] | .u ] | reverse) as $earlier
  | (if $older > 0 and ($earlier | length) > 0 then
       reduce range(0; $earlier | length) as $j ({out: [], used: 0, full: false};
         if .full then .
         else ("- " + ($earlier[$j] | cap(600) | gsub("\n"; " "))) as $line
           | if .used + ($line | length) + 1 <= $older then .out += [$line] | .used += ($line | length) + 1
             else .full = true end
         end)
     else {out: []} end) as $old
  | if ($fit.out | length) == 0 then ""
    else
      "## The last \($fit.out | length) exchanges, oldest first\n\n" + ($fit.out | join("\n"))
      + (if ($old.out | length) > 0 then
           "\n## Earlier messages from the user, newest first\n\n" + ($old.out | join("\n")) + "\n"
           + (if ($old.out | length) < ($earlier | length) then "\n(\(($earlier | length) - ($old.out | length)) more in the saved messages file.)\n" else "" end)
         else "" end)
    end;
