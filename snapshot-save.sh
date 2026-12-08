#!/usr/bin/env bash
# Save step: after the runner exits, snapshot the session's workspace if that is safe, encrypt it with
# the session's key, tell Claction which snapshot the next run should restore, and say so
# (`saved=true|false` in $GITHUB_OUTPUT) so the action can store it.
#
# It saves only when ALL of these hold; each skip says why in the job log:
#   - this job started the session (job.sh left the `started` mark just before the runner), so a
#     job that failed before that never overwrites a good snapshot with an empty checkout;
#   - the session has a base commit and the checkout was verified to be on it;
#   - the earlier snapshot, if there was one, came back (restore-result `restored`) or there was
#     none to restore (`none`). A restore that failed half-way is left alone.
#   - Claction gives this run the session's key, and accepts its report. It refuses a run that no
#     longer holds the session (a newer run was dispatched), so a late save never replaces a newer one.
# A failed save never fails the job (the session itself already ran).
#
# The plaintext is saved into CLACTION_SNAPSHOT_DIR (private to the job) and removed once
# encrypted; only CLACTION_SNAPSHOT_STORE/snapshot.enc is left for storage (specs/06-security-model.md).
#
# Environment: CLACTION_STATE_DIR (job.sh's state; holds state.env, started, restore-result), and
# the job's OIDC request (ACTIONS_ID_TOKEN_REQUEST_URL, ACTIONS_ID_TOKEN_REQUEST_TOKEN).
set -uo pipefail
# The job's own stdout, for workflow commands: ask's stdout is its reply, read by $(...).
exec 3>&1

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
[[ -n "${CLACTION_SNAPSHOT_DIR:-}" && -n "${CLACTION_SNAPSHOT_STORE:-}" ]] || skip "snapshots are off for this session"
[[ -n "${CLACTION_BASE_SHA:-}" ]] || skip "the session has no base commit, or the checkout is not on it"

restore=$(cat "$state/restore-result" 2>/dev/null || echo unknown)
case "$restore" in
  restored | none) ;;
  *) skip "the earlier snapshot did not come back ($restore)" ;;
esac
[[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" && -n "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]] || skip "no OIDC request to ask Claction for the session's key with (permissions: id-token: write)"

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
plain="$CLACTION_SNAPSHOT_DIR"
store="$CLACTION_SNAPSHOT_STORE"
cleanup() { rm -rf "${plain:?}" "$state/snapshot.tar" "$store/snapshot.enc.new"; }
trap cleanup EXIT

# Ask Claction, with this run's OIDC token. <phase> [digest]
ask() {
  local oidc body
  oidc=$(curl -fsS -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=${CLACTION_OIDC_AUDIENCE:-claction}" | jq -r .value) || return 1
  [[ -n "$oidc" && "$oidc" != null ]] || return 1
  [[ -n "${GITHUB_ACTIONS:-}" ]] && echo "::add-mask::$oidc" >&3
  body=$(jq -nc --arg o "$CLACTION_ORDER_ID" --arg p "$1" --arg d "${2:-}" '{order_id: $o, phase: $p} + (if $d == "" then {} else {digest: $d} end)')
  curl -sS --fail-with-body -X POST "$CLACTION_ORIGIN/runner/work-order" -H "Authorization: Bearer $oidc" -H "Content-Type: application/json" -d "$body"
}

rc=0
rm -rf "${plain:?}"
bash "${CLACTION_SNAPSHOT_SCRIPT:-$script_dir/snapshot.sh}" save "$plain" || rc=$?
[[ $rc -eq 0 ]] || skip "save failed (exit $rc)"

key_reply=$(ask snapshot-key) || skip "Claction did not give this run the session's key (a newer run may hold the session)"
run_id=$(jq -r '.run_id // empty' <<<"$key_reply" | tr -cd '0-9')
[[ -n "$run_id" ]] || skip "Claction's reply did not name this run"
tar -cf "$state/snapshot.tar" -C "$plain" . || skip "could not pack the snapshot"
mkdir -p "$store"
digest=$(CLACTION_SNAPSHOT_KEY=$(jq -r .key <<<"$key_reply") CLACTION_SNAPSHOT_RUN_ID="$run_id" \
  node "$script_dir/seal.mjs" encrypt "$state/snapshot.tar" "$store/snapshot.enc.new") || skip "encrypting failed"
unset key_reply

ask snapshot-saved "$digest" >/dev/null || skip "Claction did not accept the snapshot (a newer run may hold the session)"
# Only now replace what was in storage: everything else there goes, including any snapshot from
# before encryption, which would otherwise stay readable.
find "$store" -mindepth 1 -maxdepth 1 ! -name snapshot.enc.new -exec rm -rf {} +
mv "$store/snapshot.enc.new" "$store/snapshot.enc"
log "saved and encrypted for run $run_id"
out true
exit 0
