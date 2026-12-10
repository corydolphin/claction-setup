#!/usr/bin/env bash
# claction-session: what a session can do about itself.
#
#   claction-session status           the runner's clock, what holds the session, what is saved
#   claction-session end              release the session from this runner, after Claude's reply
#   claction-session restart          drop this runner and have the session start again on a fresh one
#   claction-session include <path>.. also save these ignored files of the checkout in the snapshot
#                                     (alone: list them)
#   session.sh wait <mode>            (internal) the delayed part, started by end and restart
#
# include appends to CLACTION_INCLUDE_FILE (~/.claction/include, in the home folder, which a
# snapshot saves whole): one path per line, which snapshot.sh adds to the repository's
# snapshot-include. snapshot.sh reads it as untrusted input (the session wrote it, the save step
# has the job's privileges): literal paths only, never evaluated.
#
# Why a delay: Claude runs this inside a turn. Pausing the session at once would cut the reply
# that tells the user what is happening, so the work waits CLACTION_SESSION_DELAY_SEC (15) first.
#
# end:     SIGTERM to the runner. job.sh starts it with --defer-shutdown-max-min, so it parks the
#          session instead of re-queueing it: the runner exits, the job ends, and the user's next
#          message resumes the session on a new runner (the same as an idle release).
# restart: the runner is killed without a park (SIGKILL, after its children, so no second copy of
#          the session is left running here). Anthropic sees no heartbeat for about 60 s and
#          offers the session again (runner_lost); Claction dispatches a fresh run for it. The
#          post-session hook runs first (it detaches the preview tunnel), then the job's save step
#          still stores the workspace, since the runner's step ends and the next steps run.
#
# Env (job.sh writes it to the file the command sources): CLACTION_RUNNER_PID (the runner: job.sh
# execs it), CLACTION_SESSION_DELAY_SEC (15), CLACTION_POST_SESSION_HOOK (optional; run before a
# restart), CLACTION_INCLUDE_FILE, CLACTION_SESSION_REPO (the checkout), CLACTION_SNAPSHOT_ON, and
# for status: CLACTION_RUNNER_STARTED, CLACTION_RUNNER_ENDS_AT (epoch seconds), CLACTION_IDLE_MIN,
# CLACTION_KEEP_FILE (keep-awake's deadline file), CLACTION_RESUMED, and the repository owner's
# CLACTION_SNAPSHOT_INCLUDE and CLACTION_SNAPSHOT_EXCLUDE, shown so Claude knows what is saved
# already, and so include can refuse what the owner leaves out; CLACTION_SNAPSHOT_MAX_MB (the size
# cap) and CLACTION_SNAPSHOT_LAST_MB (the size of the workspace this run started from), if known.
# Exit codes: 0 done, 2 usage, 1 could not do it (no runner, path refused).
set -euo pipefail

runner="${CLACTION_RUNNER_PID:?}"
delay="${CLACTION_SESSION_DELAY_SEC:-15}"
hook="${CLACTION_POST_SESSION_HOOK:-}"
list="${CLACTION_INCLUDE_FILE:-}"
repo="${CLACTION_SESSION_REPO:-}"
[[ "$delay" =~ ^[0-9]+$ ]] || delay=15
# patterns, excludes: how a snapshot-include or snapshot-exclude value is read (shared with snapshot.sh).
# shellcheck source=patterns.sh
source "$(dirname "${BASH_SOURCE[0]}")/patterns.sh"

hhmmss() { date -u -d "@$1" +%H:%M:%SZ 2>/dev/null || date -u -r "$1" +%H:%M:%SZ; }

# A snapshot-include or snapshot-exclude value on one line for a person; "(none)" when empty.
listed() { local l; l=$(patterns "${1:-}" | paste -sd, - | sed 's/,/, /g'); echo "${l:-(none)}"; }

# <path> as a path inside the checkout, relative to it. Refuses what is outside, .git, and what is
# not there. Resolves the folder, not the file: a symlink is kept as a link, not as what it points at.
repo_rel() {
  local p="$1" dir base abs top
  case "$p" in *$'\n'*) echo "no newlines in paths" >&2; return 1 ;; esac
  [[ -n "$repo" && -d "$repo" ]] || { echo "no checkout to include files of" >&2; return 1; }
  [[ "$p" == /* ]] || p="$PWD/$p"
  base=$(basename "$p")
  [[ "$base" != . && "$base" != .. ]] || { echo "name a file or folder, not $base" >&2; return 1; }
  dir=$(cd "$(dirname "$p")" 2>/dev/null && pwd -P) || { echo "not found: $1" >&2; return 1; }
  abs="$dir/$base"
  [[ -e "$abs" || -L "$abs" ]] || { echo "not found: $1" >&2; return 1; }
  top=$(cd "$repo" && pwd -P)
  case "$abs" in "$top"/*) ;; *) echo "outside the checkout: $1 (your home folder is saved whole already)" >&2; return 1 ;; esac
  abs="${abs#"$top"/}"
  case "$abs" in .git | .git/*) echo "not .git: the snapshot already has git's own state" >&2; return 1 ;; esac
  printf '%s\n' "$abs"
}

# Every process below $1 (children, their children, ...), leaving out $2 and what it started.
descendants() {
  ps -axo pid=,ppid= | awk -v root="$1" -v skip="$2" '
    { kids[$2] = kids[$2] " " $1 }
    END {
      n = split(kids[root], q, " "); i = 1
      while (i <= n) {
        c = q[i++]
        if (c == skip) continue
        print c
        m = split(kids[c], t, " ")
        for (j = 1; j <= m; j++) q[++n] = t[j]
      }
    }'
}

case "${1:-}" in
  wait)
    mode="${2:?}"
    sleep "$delay"
    kill -0 "$runner" 2>/dev/null || exit 0
    if [[ "$mode" == restart ]]; then
      # Best effort, and bounded: nothing here may keep the restart from happening.
      if [[ -n "$hook" && -x "$hook" ]]; then
        if command -v timeout >/dev/null 2>&1; then timeout 20 "$hook" >/dev/null 2>&1 || true; else "$hook" >/dev/null 2>&1 || true; fi
      fi
      # The session and everything it started first, then the runner: a runner killed alone would
      # leave its session process behind, talking to Anthropic beside the new run.
      # shellcheck disable=SC2046
      kill -KILL $(descendants "$runner" "$$") 2>/dev/null || true
      kill -KILL "$runner" 2>/dev/null || true
    else
      kill -TERM "$runner" 2>/dev/null || true
    fi
    ;;
  "" | status)
    started="${CLACTION_RUNNER_STARTED:-}"; ends="${CLACTION_RUNNER_ENDS_AT:-}"; nowt=$(date +%s)
    if [[ "$started" =~ ^[0-9]+$ ]]; then echo "Runner: started $(hhmmss "$started") ($(( (nowt - started) / 60 )) min ago)$([[ "${CLACTION_RESUMED:-false}" == true ]] && echo ", resuming an earlier run of this session")."; fi
    if [[ "$ends" =~ ^[0-9]+$ ]]; then echo "It stops at $(hhmmss "$ends") whatever happens ($(( (ends - nowt) / 60 )) min from now); the next message then resumes the session on a new runner."; fi
    echo "Idle release: ${CLACTION_IDLE_MIN:-?} minutes without a message from the user. Preview traffic, background tasks and keep-awake hold it."
    kf="${CLACTION_KEEP_FILE:-}"; kd=$(cat "$kf" 2>/dev/null || true)
    if [[ "$kd" =~ ^[0-9]+$ ]] && (( kd > nowt )); then echo "Keep-awake: until $(hhmmss "$kd")."; else echo "Keep-awake: not asked for."; fi
    if [[ "${CLACTION_SNAPSHOT_ON:-false}" == true ]]; then
      n=0; [[ -f "$list" ]] && n=$(grep -c . "$list" || true)
      echo "Snapshot: on. Git state (this repository and the other repositories of the session) and your home folder are saved; $n ignored file(s) added with claction-session include."
      echo "  The repository always saves these ignored files (snapshot-include): $(listed "${CLACTION_SNAPSHOT_INCLUDE:-}")"
      echo "  and never saves (snapshot-exclude): $(listed "${CLACTION_SNAPSHOT_EXCLUDE:-}")"
      # The cap, what the last save weighed, and the home folder now (package caches are never saved).
      cap="${CLACTION_SNAPSHOT_MAX_MB:-}"; last="${CLACTION_SNAPSHOT_LAST_MB:-}"
      if [[ "$cap" =~ ^[0-9]+$ ]]; then
        home_mb=$(du -sm --exclude="$HOME/.cache" --exclude="$HOME/.claude" --exclude="$HOME/.yarn/berry/cache" --exclude="$HOME/.npm" "$HOME" 2>/dev/null | cut -f1 || true)
        echo "  Size cap: $cap MB.$([[ "$last" =~ ^[0-9]+$ ]] && echo " The workspace this run started from was $last MB.")$([[ "$home_mb" =~ ^[0-9]+$ ]] && echo " Your home folder is about $home_mb MB now.") Over the cap, the largest parts of the home folder are left out first; git state is kept."
      fi
    else
      echo "Snapshot: off. Anything not pushed is gone when the session pauses."
    fi
    ;;
  include)
    shift
    if (( $# == 0 )); then
      echo "Saved without asking: everything git tracks, untracked files it does not ignore, and your home folder."
      echo "Ignored files the repository always saves (snapshot-include): $(listed "${CLACTION_SNAPSHOT_INCLUDE:-}")"
      echo "Never saved (snapshot-exclude): $(listed "${CLACTION_SNAPSHOT_EXCLUDE:-}")"
      if [[ -s "$list" ]]; then echo "Added by you ($list; edit it to take one off):"; sed 's/^/  /' "$list"; else echo "Added by you: (none)"; fi
      exit 0
    fi
    if [[ "${CLACTION_SNAPSHOT_ON:-false}" != true ]]; then
      echo "Snapshots are off for this session, so there is nothing to add files to. Nothing changed." >&2
      exit 1
    fi
    mkdir -p "$(dirname "$list")"; touch "$list"; rc=0
    for f in "$@"; do
      rel=$(repo_rel "$f") || { rc=1; continue; }
      if excludes "${CLACTION_SNAPSHOT_EXCLUDE:-}" "$rel"; then echo "$rel: the repository leaves it out of snapshots (snapshot-exclude); not added." >&2; rc=1; continue; fi
      if ! git -C "$repo" check-ignore -q -- "$rel" 2>/dev/null; then echo "$rel: the snapshot already has it (git does not ignore it); nothing to add."; continue; fi
      if grep -qxF -- "$rel" "$list"; then echo "$rel: already included."; else printf '%s\n' "$rel" >> "$list"; echo "$rel: included."; fi
    done
    echo "A snapshot is stored encrypted, but the repository's workflow runs on this machine and can read it: include a secret only when the user said to."
    exit "$rc"
    ;;
  end | restart)
    mode="$1"
    if ! kill -0 "$runner" 2>/dev/null; then echo "The runner is not running; nothing to $mode." >&2; exit 1; fi
    deadline=$(( $(date +%s) + delay ))
    nohup bash "${BASH_SOURCE[0]}" wait "$mode" </dev/null >/dev/null 2>&1 &
    disown
    if [[ "$mode" == end ]]; then
      echo "Ending in $delay seconds (at $(hhmmss "$deadline")): this runner releases the session. The user's next message resumes it on a fresh runner."
    else
      echo "Restarting in $delay seconds (at $(hhmmss "$deadline")): this runner is dropped and the session starts again on a fresh one, usually within two minutes. It then waits for the user's next message."
    fi
    echo "Finish your reply now and start no other work."
    ;;
  *)
    echo "usage: claction-session status | end | restart | include [path..]" >&2
    exit 2
    ;;
esac
