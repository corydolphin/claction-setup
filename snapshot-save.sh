#!/usr/bin/env bash
# Save step: after the runner exits, snapshot the session's workspace if that is safe, and say so
# (`saved=true|false` in $GITHUB_OUTPUT) so the action can store the snapshot folder.
#
# It saves only when ALL of these hold; each skip says why in the job log:
#   - this job started the session (job.sh left the `started` mark just before the runner), so a
#     job that failed before that never overwrites a good snapshot with an empty checkout;
#   - the session has a pinned commit and the checkout was verified to be on it;
#   - the earlier snapshot, if there was one, came back (restore-result `restored`) or there was
#     none (`none`). A snapshot that was refused or failed to restore is left alone: saving now
#     would replace it with a workspace that lacks what it held.
# A failed save never fails the job (the session itself already ran).
#
# Environment: CLACTION_STATE_DIR (job.sh's state; holds state.env, started, restore-result).
set -uo pipefail

state="${CLACTION_STATE_DIR:?CLACTION_STATE_DIR is required}"
log() { echo "[claction] snapshot: $*" >&2; }
out() { [[ -n "${GITHUB_OUTPUT:-}" ]] && echo "saved=$1" >> "$GITHUB_OUTPUT"; return 0; }
skip() { log "not saving: $1"; out false; exit 0; }

[[ -f "$state/state.env" ]] || skip "this job did not get as far as claiming the session"
[[ -f "$state/started" ]] || skip "this job did not start the session"
set -a # snapshot.sh reads these from its environment
# shellcheck disable=SC1091
source "$state/state.env"
set +a
[[ -n "${CLACTION_SNAPSHOT_DIR:-}" ]] || skip "snapshots are off for this session"
[[ -n "${CLACTION_BASE_SHA:-}" ]] || skip "the session has no pinned commit, or the checkout is not on it"

restore=$(cat "$state/restore-result" 2>/dev/null || echo unknown)
case "$restore" in
  restored | none) ;;
  *) skip "the earlier snapshot did not come back ($restore)" ;;
esac

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
rc=0
bash "${CLACTION_SNAPSHOT_SCRIPT:-$script_dir/snapshot.sh}" save "$CLACTION_SNAPSHOT_DIR" || rc=$?
if [[ $rc -eq 0 ]]; then out true; else log "save failed (exit $rc)"; out false; fi
exit 0
