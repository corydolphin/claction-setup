#!/usr/bin/env bash
# Sourced by job.sh and command-hook.sh. The caller defines log().
#
# A repository's own hooks folder: the job's setup steps point core.hooksPath at it in the
# checkout's config (AGENTS.md-style `git config core.hooksPath .githooks`). The runner's git setup
# (--configure-git) installs its own hooks through a global core.hooksPath; they add the
# Co-authored-by trailer and then run only .git/hooks/<name>. So the repo's hooks (a pre-commit
# formatter) are linked there, each a two-line script that runs the one in the folder, and the
# local core.hooksPath is dropped: both run, the runner's first. A .git/hooks file already there wins.
use_repo_hooks() { # <checkout>
  local r="$1" hp gd h name n=0
  hp=$(git -C "$r" config --local --get core.hooksPath 2>/dev/null) || return 0
  hp="${hp%/}"
  if [[ ! "$hp" =~ ^[A-Za-z0-9._/-]+$ || "$hp" == /* || "/$hp/" == */../* ]]; then log "$r: core.hooksPath $hp is not a folder in the checkout; leaving it"; return 0; fi
  [[ -d "$r/$hp" ]] || return 0
  gd=$(git -C "$r" rev-parse --absolute-git-dir)
  mkdir -p "$gd/hooks"
  for h in "$r/$hp"/*; do
    name="${h##*/}"
    [[ -f "$h" && -x "$h" && "$name" =~ ^[a-z][a-z-]*$ ]] || continue
    [[ -e "$gd/hooks/$name" ]] && continue
    # shellcheck disable=SC2016 # the hook expands it, not this script
    printf '#!/bin/sh\n# Claction: runs this repository'"'"'s own %s hook (core.hooksPath %s).\nexec "$(git rev-parse --show-toplevel)/%s/%s" "$@"\n' "$name" "$hp" "$hp" "$name" > "$gd/hooks/$name"
    chmod 755 "$gd/hooks/$name"
    n=$((n + 1))
  done
  git -C "$r" config --local --unset-all core.hooksPath
  log "$r: the repository's own hooks in $hp run from .git/hooks ($n linked), after the runner's"
}
