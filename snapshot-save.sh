#!/usr/bin/env bash
# With `snapshot`: the runner's post-session hook (job.sh installs it) takes the snapshot. The runner
# deletes the session's branch, pushed or not, right after that hook (Claude Code 2.1.332), so this is
# the last moment the workspace is whole. It is left in CLACTION_SNAPSHOT_DIR for the save step.
#
# Save step: after the runner exits, take the hook's snapshot, or make one now if the hook didn't run
# or finish (a runner that was killed deletes no branch). Then, if saving is safe, encrypt it with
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
# A failed save never fails the job (the session itself already ran). When this run started the
# session but its save failed (too big, a broken restore, encryption), it tells Claction why
# (phase "snapshot-failed"), so the next run tells Claude this run's local work is not in what it
# restores (job.sh).
#
# The plaintext is saved into CLACTION_SNAPSHOT_DIR (private to the job) and removed once
# encrypted; only CLACTION_SNAPSHOT_STORE/snapshot.enc is left for storage (specs/06-security-model.md).
#
# Environment, from the action and never from a file the session could have rewritten:
# CLACTION_STATE_DIR (job.sh's state; holds save-state, started, restore-result), CLACTION_ORIGIN and
# CLACTION_ORDER_ID (where the job's OIDC token goes, and for which order), and the job's OIDC request
# (ACTIONS_ID_TOKEN_REQUEST_URL, ACTIONS_ID_TOKEN_REQUEST_TOKEN).
set -uo pipefail
# The job's own stdout, for workflow commands: ask's stdout is its reply, read by $(...).
exec 3>&1

mode="${1:-}"
state="${CLACTION_STATE_DIR:?CLACTION_STATE_DIR is required}"
log() { echo "[claction] snapshot: $*" >&2; }
out() { [[ -n "${GITHUB_OUTPUT:-}" ]] && echo "saved=$1" >> "$GITHUB_OUTPUT"; return 0; }
skip() { log "not saving: $1"; out false; exit 0; }

[[ -f "$state/save-state" ]] || skip "this job did not get as far as claiming the session"
[[ -f "$state/started" ]] || skip "this job did not start the session"
# Read as data, never evaluated: the session ran as this user and could have written anything here.
# Only the names snapshot.sh and this script use; exported because snapshot.sh reads its environment.
while IFS= read -r -d '' pair; do
  case "${pair%%=*}" in
    CLACTION_SESSION_ID | CLACTION_BASE_SHA | CLACTION_SNAPSHOT_DIR | CLACTION_SNAPSHOT_STORE | CLACTION_SNAPSHOT_REPO | \
      CLACTION_SNAPSHOT_BASE_DIR | CLACTION_SNAPSHOT_HOME | CLACTION_SNAPSHOT_MAX_MB | CLACTION_SNAPSHOT_EXCLUDE | CLACTION_SNAPSHOT_INCLUDE)
      export "${pair%%=*}=${pair#*=}"
      ;;
  esac
done < "$state/save-state"
[[ -n "${CLACTION_SNAPSHOT_DIR:-}" && -n "${CLACTION_SNAPSHOT_STORE:-}" ]] || skip "snapshots are off for this session"
[[ -n "${CLACTION_BASE_SHA:-}" ]] || skip "the session has no base commit, or the checkout is not on it"

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
plain="$CLACTION_SNAPSHOT_DIR"
restore=$(cat "$state/restore-result" 2>/dev/null || echo unknown)
take() {
  rm -rf "${plain:?}"
  bash "${CLACTION_SNAPSHOT_SCRIPT:-$script_dir/snapshot.sh}" save "$plain"
}
if [[ "$mode" == snapshot ]]; then
  case "$restore" in restored | none) ;; *) exit 0 ;; esac
  # The mark comes last: without it the save step makes its own.
  rm -f "$state/hook-saved"
  take 2>"$state/save.log" && : > "$state/hook-saved"
  exit
fi

: "${CLACTION_ORIGIN:?CLACTION_ORIGIN is required}" "${CLACTION_ORDER_ID:?CLACTION_ORDER_ID is required}"
[[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" && -n "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]] || skip "no OIDC request to ask Claction for the session's key with (permissions: id-token: write)"

store="$CLACTION_SNAPSHOT_STORE"
cleanup() { rm -rf "${plain:?}" "$state/snapshot.tar" "$state/save.log" "$store/snapshot.enc.new"; }
trap cleanup EXIT

# Ask Claction, with this run's OIDC token. <phase> [digest]
ask() {
  local oidc body
  oidc=$(curl -fsS -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=${CLACTION_OIDC_AUDIENCE:-claction}" | jq -r .value) || return 1
  [[ -n "$oidc" && "$oidc" != null ]] || return 1
  [[ -n "${GITHUB_ACTIONS:-}" ]] && echo "::add-mask::$oidc" >&3
  body=$(jq -nc --arg o "$CLACTION_ORDER_ID" --arg p "$1" --arg d "${2:-}" '{order_id: $o, phase: $p} + (if $d == "" then {} elif $p == "snapshot-failed" then {reason: $d} else {digest: $d} end)')
  # Told to slow down (429), or with Claction unreachable or failing, wait and ask again: this
  # run's snapshot is only restored next time if Claction hears that it was saved.
  local reply status try
  reply=$(mktemp)
  for try in 1 2 3 4 5; do
    status=$(curl -sS -m 30 -o "$reply" -w '%{http_code}' -X POST "$CLACTION_ORIGIN/runner/work-order" -H "Authorization: Bearer $oidc" -H "Content-Type: application/json" -d "$body" 2>/dev/null) || status=000
    case "$status" in
      2??) cat "$reply"; rm -f "$reply"; return 0 ;;
      429) (( try == 5 )) || sleep "${CLACTION_SLOW_DOWN_SEC:-20}" ;;
      000 | 5??) (( try == 5 )) || sleep "${CLACTION_RETRY_SEC:-3}" ;;
      *) break ;;
    esac
  done
  cat "$reply"
  rm -f "$reply"
  return 1
}

# Not saved, and this run's work is lost: tell Claction why (best effort), then skip. <reason>
fail() {
  ask snapshot-failed "$1" >/dev/null 2>&1 || log "could not tell Claction that this run's save failed"
  skip "$1"
}

case "$restore" in
  restored | none) ;;
  *) fail "the earlier snapshot did not come back ($restore)" ;;
esac

rc=0
if [[ -f "$state/hook-saved" ]]; then
  log "using the snapshot taken when the session ended"
else
  take 2>"$state/save.log" || rc=$?
fi
# Its log goes to the job's log now, and its last line is the reason a failed save gives.
cat "$state/save.log" >&2
if [[ $rc -ne 0 ]]; then
  why=$(grep -v '^\[claction\] snapshot: sizes:' "$state/save.log" 2>/dev/null | tail -n1 | sed 's/^\[claction\] snapshot: //')
  fail "save failed (exit $rc)${why:+: $why}"
fi

key_reply=$(ask snapshot-key) || skip "Claction did not give this run the session's key (a newer run may hold the session)"
run_id=$(jq -r '.run_id // empty' <<<"$key_reply" | tr -cd '0-9')
[[ -n "$run_id" ]] || skip "Claction's reply did not name this run"
tar -cf "$state/snapshot.tar" -C "$plain" . || fail "could not pack the snapshot"
mkdir -p "$store"
digest=$(CLACTION_SNAPSHOT_KEY=$(jq -r .key <<<"$key_reply") CLACTION_SNAPSHOT_RUN_ID="$run_id" \
  node "$script_dir/seal.mjs" encrypt "$state/snapshot.tar" "$store/snapshot.enc.new") || fail "encrypting failed"
unset key_reply

ask snapshot-saved "$digest" >/dev/null || skip "Claction did not accept the snapshot (a newer run may hold the session)"
# Only now replace what was in storage: everything else there goes, including any snapshot from
# before encryption, which would otherwise stay readable.
find "$store" -mindepth 1 -maxdepth 1 ! -name snapshot.enc.new -exec rm -rf {} +
mv "$store/snapshot.enc.new" "$store/snapshot.enc"
log "saved and encrypted for run $run_id"
out true
exit 0
