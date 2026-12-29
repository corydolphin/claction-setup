#!/usr/bin/env bash
# Runner command hook: restore staged snapshot, run sandbox setup script, export at-start vault
# variables, then exec Claude Code with "$@" untouched.
# See specs/backends/github-actions.md#run-phase-preparation-order.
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

# Ambient org cloud identity (specs/cloud-identity.md#4-inside-the-sandbox): ADC and Docker config.
cloud_env="${CLACTION_STATE_DIR:-}/private/cloud/env"
if [[ -n "${CLACTION_STATE_DIR:-}" && -f "$cloud_env" ]]; then
  while IFS= read -r -d '' _claction_entry; do
    if [[ "${_claction_entry%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then export "${_claction_entry?}"; fi
  done < "$cloud_env"
  unset _claction_entry
fi
unset cloud_env

# Repository setup script in sandboxes (specs/backends/archil-sandboxes.md#7-the-setup-script).
# shellcheck source=actions/setup/setup-script.sh
source "$hook_dir/setup-script.sh"

# Creator's at-start vault variables (specs/vault.md#how-a-secret-is-released), exported after restore.
variables="${CLACTION_STATE_DIR:-}/private/variables"
if [[ -n "${CLACTION_STATE_DIR:-}" && -f "$variables" ]]; then
  while IFS= read -r -d '' _claction_entry; do
    if [[ "${_claction_entry%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then export "${_claction_entry?}"; fi
  done < "$variables"
  unset _claction_entry
fi

exec "${CLAUDE_RUNNER_CLAUDE_BIN:-claude}" "$@"
