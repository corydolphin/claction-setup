#!/usr/bin/env bash
# claction-keep-awake: let a session ask to stay on its runner while the user is quiet.
#
# Normally the runner releases a session after idle-minutes without user input (the next
# message resumes it on a fresh runner). Claude runs this, on the user's request, when the
# session should stay put for longer: a long background job, a dev server someone is about to
# look at, a user who said "I'll be back in half an hour".
#
#   claction-keep-awake <minutes>   stay at least this long from now, even with no user input
#   claction-keep-awake off         back to the normal idle release
#   claction-keep-awake             say what is in force
#   keep-awake.sh keeper <pid>      (job.sh) touch the hold file while a deadline is in force,
#                                   until process <pid> (the runner) exits
#
# How: job.sh starts the runner with --hold-idle-file <hold>; the runner does not release an
# idle session while that file changed in the last 180 s. This writes the deadline to
# <keep file>, and job.sh's keeper loop touches <hold> until the deadline passes. Nothing here
# can keep the session past the runner's own end (max-minutes, or the pause before the job's
# timeout): the runner ignores the hold file then.
#
# Env (set by job.sh): CLACTION_KEEP_FILE, CLACTION_HOLD_FILE, CLACTION_KEEP_MAX_MIN,
# CLACTION_IDLE_MIN, CLACTION_RUNNER_ENDS_AT (epoch seconds; empty if unknown),
# CLACTION_KEEP_POLL_SEC (keeper only: how often it looks, 30).
# Exit codes: 0 done, 2 usage or over the limit.
set -euo pipefail

keep_file="${CLACTION_KEEP_FILE:?}"
hold_file="${CLACTION_HOLD_FILE:?}"
max="${CLACTION_KEEP_MAX_MIN:-60}"
idle="${CLACTION_IDLE_MIN:-15}"
ends_at="${CLACTION_RUNNER_ENDS_AT:-}"

now=$(date +%s)
hhmm() { date -u -d "@$1" +%H:%MZ 2>/dev/null || date -u -r "$1" +%H:%MZ; }
runner_end() {
  if [[ "$ends_at" =~ ^[0-9]+$ ]]; then echo "This runner stops at $(hhmm "$ends_at") whatever happens; the next message then resumes the session on a new one."; fi
}

case "${1:-}" in
  keeper)
    # Well inside the runner's 180 s window, so a hold never lapses between touches.
    runner_pid="${2:?keeper needs the runner pid}"
    while kill -0 "$runner_pid" 2>/dev/null; do
      deadline=$(cat "$keep_file" 2>/dev/null || true)
      if [[ "$deadline" =~ ^[0-9]+$ ]] && (( deadline > $(date +%s) )); then touch "$hold_file" 2>/dev/null || true; fi
      sleep "${CLACTION_KEEP_POLL_SEC:-30}"
    done
    ;;
  "" | status)
    deadline=$(cat "$keep_file" 2>/dev/null || true)
    if [[ "$deadline" =~ ^[0-9]+$ ]] && (( deadline > now )); then
      echo "Kept awake until $(hhmm "$deadline") ($(( (deadline - now + 59) / 60 )) more minutes), even if the user is quiet."
    else
      echo "Normal idle release: the session is released after $idle minutes without user input."
    fi
    echo "Up to $max minutes can be asked for: claction-keep-awake <minutes>."
    runner_end
    ;;
  off | 0)
    rm -f "$keep_file"
    echo "Back to the normal idle release: the session is released after $idle minutes without user input."
    ;;
  *)
    if ! [[ "$1" =~ ^[0-9]+$ ]]; then
      echo "usage: claction-keep-awake <minutes> | off | status" >&2
      exit 2
    fi
    minutes=$((10#$1))
    if (( minutes > max )); then
      echo "At most $max minutes (keep-awake-max-minutes in this repository's claction.yml). Nothing changed." >&2
      exit 2
    fi
    deadline=$(( now + minutes * 60 ))
    printf '%s\n' "$deadline" > "$keep_file.tmp" && mv "$keep_file.tmp" "$keep_file"
    : >> "$hold_file" && touch "$hold_file"
    if [[ "$ends_at" =~ ^[0-9]+$ ]] && (( deadline > ends_at )); then
      echo "Kept awake until $(hhmm "$ends_at") only, not $(hhmm "$deadline"): that is when this runner stops."
      echo "The next message after that resumes the session on a new runner."
    else
      echo "Kept awake until $(hhmm "$deadline") ($minutes minutes), even if the user is quiet."
      echo "After that it is released once the user has been quiet for $idle minutes (right away, if they already have)."
    fi
    ;;
esac
