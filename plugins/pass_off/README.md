# Pass Off

Keep a plan and a handoff alive across compaction and across sessions.

Compaction replaces a conversation with a summary. The summary drops the sentence that said which plan file the work follows, so the new context starts cold while the plan sits on disk, unread. This plugin stores that pointer in a file and reloads the plan from it.

## What it does

- **Reloads the plan.** After every compaction and every resume, a hook prints the active plan into the new context.
- **Reloads the latest handoff.** The same hook prints the most recent handoff, with its age.
- **Writes handoffs.** `/pass_off:pass_off` writes a tactical handoff from the conversation and tests it with a reader that has no context.
- **Writes one on its own at 60%.** When the session is 60% of the way to its next auto-compaction, a hook has Claude write a handoff before it next stops. It fires once, then re-arms after the next compaction.
- **Keeps where the conversation left off.** Just before every compaction, a hook saves the user's own messages word for word and steers the summary. After compaction, the last 10 exchanges come back: each user message word for word, paired with Claude's closing reply.
- **Tells a new session how the last one ended.** A session started within 12 hours of the previous one in the same project sees that session's last exchanges, labeled as context, not as work to resume.
- **Keeps each summary.** After every compaction, a hook saves the summary Claude Code wrote, so you can check what it kept.
- **States the rules.** At every session start, a hook tells Claude to keep the plan and its marker current.

## Two files, two jobs

| | Plan | Handoff |
|---|---|---|
| Holds | Strategy: goal, steps, decisions that shape them | Tactical state of one moment |
| Lifespan | The whole project | Until the next handoff replaces it |
| Marker | `.pass_off/active-plan` | `.pass_off/active-handoff` |
| Written by | Claude, as work proceeds | `/pass_off:pass_off` |

Each marker sits in `.pass_off/` in the project root and holds one line: the file's path, relative to that root. Everything the plugin writes lives in `.pass_off/`. The hooks put a `.gitignore` inside it, so git ignores the folder with no setup.

## Installation

```
/plugin marketplace add ryanhartman4/Ryan_plugins
/plugin install pass_off@Ryan_plugins
```

The hook needs `bash` and `jq`.

## The command

`/pass_off:pass_off` runs six steps:

1. Finds the active plan.
2. Marks finished steps and strategy-level decisions in the plan.
3. Rereads the conversation for what git cannot record: decisions with reasons, rejected approaches, the user's corrections and exact requirements, what was in flight, what is verified and what is assumed.
4. Writes `docs/HANDOFF_<date_time>.md` (or the project root when there is no `docs/`), with a "Where we are" block first, and points `.pass_off/active-handoff` at it.
5. Gives a fresh subagent only the plan and the handoff, then asks it for the goal, the next action, the reasoning, what to avoid redoing, and what it would ask the user. Wrong answers mark gaps, and the command fixes them.
6. Reports the file's location, what the reader got wrong, and any open questions.

The automatic trigger runs it at 60%. Run it by hand too before you compact by hand or close a session, since a handoff written at 60% misses whatever happens after it.

## The automatic trigger

`scripts/handoff-trigger.sh` runs on the `Stop` event, when Claude finishes a turn.

- Claude Code gives hooks no context-usage figure. The script estimates it from the session transcript: the last main-thread reply's `input_tokens` + `cache_creation_input_tokens` + `cache_read_input_tokens`, the sum the status line uses, divided by the auto-compaction point. Those transcript fields are not a documented interface. If they disappear, the trigger goes silent and everything else keeps working.
- Past the threshold it hands Claude a note: write a handoff with `pass_off:pass_off`, tell the user where it is, and stop.
- It fires once per stretch of work. A later turn below the threshold, such as the first one after a compaction, re-arms it.
- It checks only at the end of a turn. One very long turn can cross the threshold and reach compaction before it checks.

A hook cannot read where auto-compaction will run, so the script picks the point in this order:

1. the plugin's **Auto-compaction point** setting, if saved
2. `CLAUDE_CODE_AUTO_COMPACT_WINDOW`
3. in `~/.claude/settings.json`: the value `/autocompact` saved for the session's model, then `autoCompactWindow`
4. where this session last auto-compacted, from the transcript
5. the model's full window when auto-compaction is switched off
6. the default: 400K, the documented `auto` window, for models with a 1M window (Fable, Mythos, Opus 4.7 and later, Sonnet 5 and later, Haiku 5.5 and later); 200K for older models and with `CLAUDE_CODE_DISABLE_1M_CONTEXT`

A guess that is too small makes the handoff come early, which is harmless. A window set in a project's settings files is not read; save the plugin setting if the handoff comes late.

Two settings, in `/config` or when the plugin is enabled:

| Setting | Default | Notes |
|---|---|---|
| Handoff threshold (%) | 60 | 10 to 95 |
| Auto-compaction point (tokens) | detected | Leave empty unless the handoff comes too early or too late |

## At compaction

Three hooks run around each compaction. None needs the model, and none blocks compaction.

- **Before** (`scripts/precompact-snapshot.sh`, `PreCompact`): copies every message the user typed, newest first, up to about 240,000 characters (Codex keeps 64,000 tokens), into `.pass_off/sessions/<session id>/user-messages.md`. It skips tool results, hook output, system reminders, app events, and messages from subagents and other sessions. Then it prints instructions for the summary: quote the user's standing instructions word for word, list decisions with reasons, list rejected approaches, state what was in flight, separate verified from assumed, drop stale cautions, and name the plan and handoff files. Claude Code adds that output to the summary prompt.
- **After** (`scripts/reload-messages.sh`, `SessionStart` on `compact`): prints `reload.md`, which the snapshot built from the full transcript: the last 10 exchanges, oldest first, then the user's earlier messages, newest first, all under the hook cap. Each user message is kept word for word up to 1,500 characters. Claude's side is its closing text for that turn, the last text before the user's next message, cut to its first paragraph, where the answer usually sits, and its last line, where it usually asks something. Thinking, tool calls, and narration between tool calls are skipped. A session saved by 2.2 falls back to the newest user messages.
- **Saved summary** (`scripts/postcompact-save.sh`, `PostCompact`): writes the summary to `.pass_off/sessions/<session id>/summary-<time>.md` and keeps the newest ten.

Session folders untouched for 30 days are deleted.

Blocking compaction until a handoff exists is left out on purpose. The hook cannot tell an early compaction from one recovering after the context limit, and blocking the second kind fails the request.

## A new session

`scripts/reload-previous.sh` runs on `SessionStart` for the `startup` source. Claude Code keeps one transcript folder per project, so the newest other transcript beside the new session's is the previous session in that project. If it was active within the last 12 hours, the hook prints its last 10 exchanges, built the same way as after compaction, under a label saying they are context from an earlier session and not work to resume. Past the window it prints nothing.

| Setting | Default | Notes |
|---|---|---|
| Show the previous session (hours) | 12 | 0 turns it off |

The previous session can be one still open in another window in the same folder. The label says when it was last active.

The extraction and pairing live in `scripts/pass_off.jq`, shared by the snapshot and this hook. It cuts text with `split` and `join` only, because the macOS system jq counts `index()` in bytes and slices in characters.

## The plan and handoff reload

`scripts/reload-plan.sh` runs on the `SessionStart` event for the `compact` and `resume` sources, once for the plan and once for the handoff.

- It walks up from the session's folder to the nearest marker. A marker in the home folder counts only for sessions started in the home folder.
- No marker: it prints nothing.
- A marker that names a missing file: it prints a one-line warning.
- Claude Code caps each hook's output at 10,000 characters and silently truncates past that. So the script prints files up to 9,000 characters in full. For a longer file it prints the path, an instruction to read the whole file, and the first 6,000 characters. Put current state at the top of long plans.
- A handoff arrives with its age and a note to trust the newer record where it conflicts with the plan or the code.
- It only reads, and it always exits 0.

## Tests

```bash
bash tests/test-reload-plan.sh
bash tests/test-handoff-trigger.sh
bash tests/test-compaction.sh
bash tests/test-previous-session.sh
```

Run from the plugin folder. Twenty-three cases cover the plan and handoff reload, twenty-six the trigger, forty the compaction hooks (including GNU `stat` and `date` stand-ins for Linux and non-Latin text), and twelve the new-session hook.

## Limits

- One active plan per project folder. Two sessions in the same folder share the marker, and the last one to write it wins. Git worktrees each get their own.
- The reload fires on compaction and resume. A brand-new session gets the rules and reads the marker when it starts plan work.
