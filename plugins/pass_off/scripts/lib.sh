#!/bin/bash
# Shared helpers for the pass_off compaction hooks. Source it; do not run it.

# The project folder: CLAUDE_PROJECT_DIR when Claude Code sets it, else the
# hook's cwd, else the shell's folder.
pass_off_root() { # pass_off_root <cwd from hook input>
  if [ -n "${CLAUDE_PROJECT_DIR:-}" ] && [ -d "$CLAUDE_PROJECT_DIR" ]; then
    printf '%s' "$CLAUDE_PROJECT_DIR"
  elif [ -n "$1" ] && [ -d "$1" ]; then
    printf '%s' "$1"
  else
    printf '%s' "$PWD"
  fi
}

# Per-session folder under .pass_off/sessions/, safe for any session id.
pass_off_session_dir() { # pass_off_session_dir <root> <session id>
  printf '%s/.pass_off/sessions/%s' "$1" "$(printf '%s' "$2" | tr -c 'A-Za-z0-9_-' '_')"
}

# Make .pass_off/ ignore itself, so a git repo never shows it as new files.
pass_off_ignore_self() { # pass_off_ignore_self <root>
  [ -f "$1/.pass_off/.gitignore" ] || printf '*\n' > "$1/.pass_off/.gitignore" 2>/dev/null
}
