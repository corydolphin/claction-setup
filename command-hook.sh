#!/usr/bin/env bash
# The runner's command hook (job.sh installs a one-line wrapper for it in the hooks dir): it
# starts Claude Code for the session, and before that restores the session's saved workspace and
# exports the session creator's own variables ($CLACTION_STATE_DIR/private/variables, from job.sh).
# The runner has by now cloned or reset the checkout, and Claude has not started, so this is
# the one moment a restore can't race with either (specs/04-inside-the-job.md).
#
# Everything else in the runner's own environment goes through unchanged, and so do the
# arguments: the runner requires that nothing comes before "$@" when this starts Claude Code.
#
# Environment, set by the wrapper from the claim (see job.sh):
#   CLACTION_STATE_DIR  where the restore's result is left for the save step
#   CLACTION_SNAPSHOT_DIR, CLACTION_SNAPSHOT_REPO, CLACTION_SNAPSHOT_HOME, CLACTION_SESSION_ID,
#   CLACTION_BASE_SHA, CLACTION_SNAPSHOT_MAX_MB, CLACTION_SNAPSHOT_EXCLUDE,
#   CLACTION_SNAPSHOT_INCLUDE: see snapshot.sh
# Provided by the runner: CLAUDE_RUNNER_CLAUDE_BIN, the Claude Code binary to start.
#
# What a restore may do to the session:
#   restored, none (nothing saved yet), refused (wrong session or commit): start Claude anyway.
#   failed (the copy broke half-way): exit 1 without starting Claude. A half-restored checkout
#   is worse than none, and a retry gets a fresh runner.
set -uo pipefail

hook_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
snapshot="${CLACTION_SNAPSHOT_SCRIPT:-$hook_dir/snapshot.sh}"
result_file="${CLACTION_STATE_DIR:-}/restore-result"

if [[ -n "${CLACTION_STATE_DIR:-}" && -n "${CLACTION_SNAPSHOT_DIR:-}" && ! -e "$result_file" ]]; then
  rc=0
  bash "$snapshot" restore "$CLACTION_SNAPSHOT_DIR" || rc=$?
  case $rc in
    0) result=restored ;;
    5) result=none ;;
    4) result=refused ;;
    *) result=failed ;;
  esac
  printf '%s\n' "$result" > "$result_file"
  if [[ "$result" == failed ]]; then
    echo "[claction] restoring the saved workspace failed (exit $rc); not starting the session on a half-restored checkout" >&2
    exit 1
  fi
fi

# The repository's setup script for a sandbox (setup-script.sh): the steps a GitHub Actions job has
# between its checkout and the session. Here, because the checkout exists only once the runner has
# cloned it. A script that fails does not stop the session: Claude starts, and is pointed at the log.
# shellcheck source=actions/setup/setup-script.sh
source "$hook_dir/setup-script.sh"

# The variables of the session's creator (specs/07-user-secrets.md): NAME=value entries, each ended by a
# NUL. After the restore, so nothing of theirs is in the restore's environment. Claction has already
# left out names that would steer the session (vault.ts), this loop's own among them.
variables="${CLACTION_STATE_DIR:-}/private/variables"
if [[ -n "${CLACTION_STATE_DIR:-}" && -f "$variables" ]]; then
  while IFS= read -r -d '' _claction_entry; do
    if [[ "${_claction_entry%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then export "${_claction_entry?}"; fi
  done < "$variables"
  unset _claction_entry
fi

exec "${CLAUDE_RUNNER_CLAUDE_BIN:-claude}" "$@"
