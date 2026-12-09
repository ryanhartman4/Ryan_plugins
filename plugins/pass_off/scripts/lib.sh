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

# A file's modification time in epoch seconds. GNU stat first: on Linux,
# BSD's "stat -f" means something else and prints text.
pass_off_mtime() { # pass_off_mtime <file>
  local t
  t="$(stat -c %Y "$1" 2>/dev/null)" || t=""
  case "$t" in '' | *[!0-9]*) t="$(stat -f %m "$1" 2>/dev/null)" ;; esac
  case "$t" in '' | *[!0-9]*) return 1 ;; esac
  printf '%s' "$t"
}

# Format epoch seconds with GNU date or BSD date.
pass_off_date() { # pass_off_date <epoch> <format without +>
  if date --version >/dev/null 2>&1; then date -d "@$1" "+$2" 2>/dev/null
  else date -r "$1" "+$2" 2>/dev/null; fi
}

# Walk up from a folder to the nearest plan or handoff marker and print the
# file it names. .pass_off/ wins over the older .claude/ spot. The home folder
# and the filesystem root count only when the walk starts there.
pass_off_marker_target() { # pass_off_marker_target <start folder> <plan|handoff>
  local dir="$1" kind="$2" m parent target
  while :; do
    for m in "$dir/.pass_off/active-$kind" "$dir/.claude/active-$kind"; do
      [ -f "$m" ] || continue
      target="$(grep -m1 '[^[:space:]]' "$m" 2>/dev/null | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
      [ -n "$target" ] || return 1
      case "$target" in /*) printf '%s' "$target" ;; *) printf '%s' "$dir/$target" ;; esac
      return 0
    done
    parent="$(dirname "$dir")"
    if [ "$parent" = "$dir" ] || [ "$parent" = "$HOME" ] || [ "$parent" = "/" ]; then return 1; fi
    dir="$parent"
  done
}

# Print stdin cut to at most $1 characters, counted by jq, which counts
# characters where macOS awk counts bytes. A cut is marked.
pass_off_cap_chars() { # pass_off_cap_chars <max characters> < text
  jq -j -R -s --argjson m "$1" 'if length > $m then .[0:$m] + " [cut]\n" else . end' 2>/dev/null
}
