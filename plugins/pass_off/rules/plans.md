# Plan-keeping rules (from the pass_off plugin)

A hook reloads the active plan into context after compaction and on resume. It finds the plan through a marker file, so keep the marker and the plan current.

- When you start work from a plan file, or switch to a different one, write its path to `.pass_off/active-plan` in the project root. One line, relative to the project root.
- If you find a marker at the start of work, read the plan it names before acting.
- As you finish each step, mark it done in the plan file. Do this as you go. Compaction gives no warning.
- When you or the user make a decision that changes the plan, record the decision and its reason in the plan file.
- When the plan is complete or abandoned, delete `.pass_off/active-plan` and `.pass_off/active-handoff`.
- `/pass_off` writes a handoff file with the tactical state and points `.pass_off/active-handoff` at it. The hook reloads that file too. The plan holds strategy. The handoff holds the state of one moment, so check it against the code before trusting it.

These rules apply only when the work follows a plan file. Sessions without one need no marker.

When the session passes the plugin's threshold (60% of the way to its next auto-compaction by default), a hook asks you to run `pass_off:pass_off` before you stop. Do it when asked, even without a plan file: the handoff then carries the session on its own.

Just before any compaction, a hook saves the user's own messages, word for word, to `.pass_off/sessions/<session id>/user-messages.md`. After compaction, the last 10 exchanges are reloaded: each user message word for word, with Claude's closing reply shortened. Where the summary paraphrases the user and those saved words differ, follow the saved words.

A new session may open with the last exchanges of the previous session in the same project. That is context, not a task: resume that work only if the user asks for it, or the active plan or handoff points to it.
