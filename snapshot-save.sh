#!/usr/bin/env bash
# Post-session snapshot hook (`snapshot`) and final save step (encrypt + report digest).
# See specs/backends/github-actions.md#3-inside-the-job-the-setup-action and specs/security-model.md#the-save-step.
# Env (from action.yml): CLACTION_STATE_DIR, CLACTION_ORIGIN, CLACTION_ORDER_ID,
#                        ACTIONS_ID_TOKEN_REQUEST_URL, ACTIONS_ID_TOKEN_REQUEST_TOKEN
set -uo pipefail
# The job's own stdout, for workflow commands: ask's stdout is its reply, read by $(...).
exec 3>&1

mode="${1:-}"
state="${CLACTION_STATE_DIR:?CLACTION_STATE_DIR is required}"
log() { echo "[claction] snapshot: $*" >&2; }
out() { [[ -n "${GITHUB_OUTPUT:-}" ]] && echo "saved=$1" >> "$GITHUB_OUTPUT"; return 0; }
skip() { log "not saving: $1"; out false; exit 0; }

# TODO: specs/security-model.md#the-save-step: when this step takes the snapshot itself, read
# include/exclude from action.yml inputs (not save-state), run snapshot.sh by fixed path under
# `env -i`, and check size against snapshot-max-mb before encrypting.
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

now_ms() { local t; t="$(date +%s%3N 2>/dev/null)"; if [[ "$t" =~ ^[0-9]{13,}$ ]]; then printf '%s' "$t"; else printf '%s000' "$(date +%s)"; fi; }
t_save_start=$(now_ms)
store="$CLACTION_SNAPSHOT_STORE"
oidc_file="$state/.diag-oidc"
cleanup() { rm -rf "${plain:?}" "$state/snapshot.tar" "$state/save.log" "$oidc_file" "$store/snapshot.enc.new"; }
trap cleanup EXIT

# Ask Claction, with this run's OIDC token. <phase> [digest]
ask() {
  local oidc body
  oidc=$(curl -fsS -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=${CLACTION_OIDC_AUDIENCE:-claction}" | jq -r .value) || return 1
  [[ -n "$oidc" && "$oidc" != null ]] || return 1
  [[ -n "${GITHUB_ACTIONS:-}" ]] && echo "::add-mask::$oidc" >&3
  (umask 077; printf '%s' "$oidc" > "$oidc_file") 2>/dev/null || true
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

scrub_diag() {
  LC_ALL=C sed -E \
    -e '/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----/,/-----END [A-Z0-9 ]*PRIVATE KEY-----/s/.*/[REDACTED]/' \
    -e 's/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*/[REDACTED]/g' \
    -e 's/([Aa]uthorization|[Pp]roxy-[Aa]uthorization|[Xx]-[Aa]rchil-[Tt]oken|[Xx]-[Aa][Pp][Ii]-[Kk]ey|[Xx]-[Aa]uth-[Tt]oken|[Cc]ookie|[Ss]et-[Cc]ookie)[[:space:]]*:[[:space:]]*.*/\1: [REDACTED]/g' \
    -e 's#([a-zA-Z][a-zA-Z0-9+.-]{1,15}://[^:/@[:space:]]{1,128}:)[^@/[:space:]]{1,256}@#\1[REDACTED]@#g' \
    -e 's/(cla1|clg1|cld1)\.[A-Za-z0-9._-]{10,}/[REDACTED]/g' \
    -e 's/(cvt|clt|clp)_[A-Za-z0-9._-]{10,}/[REDACTED]/g' \
    -e 's/sk-ant-[A-Za-z0-9._-]{10,}/[REDACTED]/g' \
    -e 's/(^|[^A-Za-z0-9_])key-[A-Za-z0-9_]{24,}/\1[REDACTED]/g' \
    -e 's/(ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9_]{16,}/[REDACTED]/g' \
    -e 's/github_pat_[A-Za-z0-9_]{16,}/[REDACTED]/g' \
    -e 's/ya29\.[A-Za-z0-9._-]{16,}/[REDACTED]/g' \
    -e 's/(AKIA|ASIA)[0-9A-Z]{16}/[REDACTED]/g' \
    -e 's/eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}/[REDACTED]/g' \
    -e 's/([Bb]earer[[:space:]]+)[A-Za-z0-9._~+\/-]{12,}=*/\1[REDACTED]/g' \
    -e 's/("[A-Za-z0-9_-]*([Ss][Ee][Cc][Rr][Ee][Tt]|[Tt][Oo][Kk][Ee][Nn]|[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Pp][Aa][Ss][Ss][Ww][Dd]|[Aa][Pp][Ii]_?[Kk][Ee][Yy]|[Pp][Rr][Ii][Vv][Aa][Tt][Ee]_?[Kk][Ee][Yy]|[Aa][Cc][Cc][Ee][Ss][Ss]_?[Kk][Ee][Yy]|[Aa][Uu][Tt][Hh]_?[Kk][Ee][Yy]|[Cc][Ll][Ii][Ee][Nn][Tt]_?[Ss][Ee][Cc][Rr][Ee][Tt])"[[:space:]]*:[[:space:]]*)"([^"\\]|\\.)*"/\1"[REDACTED]"/g' \
    -e 's/([A-Za-z0-9_]*(SECRET|TOKEN|PASSWORD|PASSWD|API_KEY|PRIVATE_KEY|ACCESS_KEY|AUTH_KEY|CLIENT_SECRET)[[:space:]]*=[[:space:]]*)("[^"]*"|'\''[^'\'']*'\''|[^[:space:]"'\'']+)/\1[REDACTED]/g' 2>/dev/null || true
}

# Best-effort, time-bounded, fail-open upload of snapshot save timings and log tail (specs/observability.md).
send_save_diag() {
  local st="$1" det="${2:-}" oidc dur at logs_json="[]" tail_text body
  oidc=$(cat "$oidc_file" 2>/dev/null || true)
  [[ -n "$oidc" ]] || return 0
  at=$(now_ms)
  dur=$(( at - t_save_start ))
  [[ -n "$det" ]] && det=$(printf '%s' "$det" | scrub_diag)
  if [[ -s "$state/save.log" ]]; then
    tail_text=$(tail -c 12288 "$state/save.log" 2>/dev/null | tr -d '\000' | scrub_diag || true)
    [[ -n "$tail_text" ]] && logs_json=$(jq -nc --arg t "$tail_text" '[{stream:"snapshot",text:$t,replace:true}]' 2>/dev/null) || logs_json="[]"
  fi
  body=$(jq -nc --arg o "$CLACTION_ORDER_ID" --argjson at "$at" --argjson dur "$dur" --arg st "$st" --arg det "$det" --argjson l "$logs_json" \
    '{order_id:$o,milestones:[{name:"snapshot_save",at:$at,durationMs:$dur,status:$st} + (if $det != "" then {detail:$det} else {} end)],logs:$l}' 2>/dev/null) || return 0
  printf '%s' "$body" | curl -sS -m 3 -X POST "$CLACTION_ORIGIN/runner/diagnostics" -H "Authorization: Bearer $oidc" -H "Content-Type: application/json" -d @- >/dev/null 2>&1 || true
  return 0
}

# Not saved, and this run's work is lost: tell Claction why (best effort), then skip. <reason>
fail() {
  ask snapshot-failed "$1" >/dev/null 2>&1 || log "could not tell Claction that this run's save failed"
  send_save_diag error "${1:0:200}"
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
send_save_diag ok "run $run_id"
out true
exit 0
