#!/usr/bin/env bash
# How a snapshot-include or snapshot-exclude value is read. Sourced by snapshot.sh (which applies
# them) and session.sh (which shows them to Claude and refuses what the owner excludes).

# <value>: its patterns, one per line. The value has one per line or comma-separated; they are
# trimmed, and comments and trailing slashes dropped.
patterns() {
  local p
  while IFS= read -r p; do
    p="${p#"${p%%[![:space:]]*}"}"; p="${p%"${p##*[![:space:]]}"}"; p="${p%/}"
    if [[ -n "$p" && "$p" != \#* ]]; then printf '%s\n' "$p"; fi
  done < <(printf '%s\n' "${1:-}" | tr ',' '\n')
}

# <snapshot-exclude value> <relative path>: does the value leave the path out?
excludes() {
  local e
  while IFS= read -r e; do
    # shellcheck disable=SC2053 # the owner's exclude is a glob
    if [[ "$2" == $e || "$2" == */$e ]]; then return 0; fi
  done < <(patterns "$1")
  return 1
}
