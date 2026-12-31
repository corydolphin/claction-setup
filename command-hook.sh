#!/usr/bin/env bash
# Runner command hook: restore staged snapshot, run sandbox setup script, export at-start vault
# variables, then exec Claude Code with "$@" untouched.
# See specs/backends/github-actions.md#run-phase-preparation-order.
set -uo pipefail

hook_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
snapshot="${CLACTION_SNAPSHOT_SCRIPT:-$hook_dir/snapshot.sh}"
result_file="${CLACTION_STATE_DIR:-}/restore-result"

_claction_now_ms() { local t; t="$(date +%s%3N 2>/dev/null)"; if [[ "$t" =~ ^[0-9]{13,}$ ]]; then printf '%s' "$t"; else printf '%s000' "$(date +%s)"; fi; }
_claction_ms_file="${CLACTION_STATE_DIR:-}/milestones.jsonl"
_claction_record_ms() {
  local name="$1" dur="${2:-}" st="${3:-ok}" det="${4:-}" at="${5:-$(_claction_now_ms)}"
  [[ -n "${CLACTION_STATE_DIR:-}" ]] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  jq -nc --arg n "$name" --argjson at "$at" --arg d "$dur" --arg s "$st" --arg det "$det" \
    '{name:$n,at:$at} + (if $d != "" then {durationMs:($d|tonumber)} else {} end) + (if $s != "" then {status:$s} else {} end) + (if $det != "" then {detail:$det} else {} end)' \
    >> "$_claction_ms_file" 2>/dev/null || true
}
_claction_scrub_diag() {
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
_claction_flush_diag() {
  local diag_oidc_file="${CLACTION_STATE_DIR:-}/private/diag-oidc" token="" body="" logs_json="[]" tail_text=""
  if [[ -n "${CLACTION_SANDBOX_TOKEN_FILE:-}" && -s "${CLACTION_SANDBOX_TOKEN_FILE}" ]]; then
    token=$(cat "$CLACTION_SANDBOX_TOKEN_FILE" 2>/dev/null || true)
  elif [[ -s "$diag_oidc_file" ]]; then
    token=$(cat "$diag_oidc_file" 2>/dev/null || true)
  fi
  rm -f "$diag_oidc_file" 2>/dev/null || true
  [[ -n "$token" && -n "${CLACTION_ORIGIN:-}" && -n "${CLACTION_ORDER_ID:-}" && -s "$_claction_ms_file" ]] || { rm -f "$_claction_ms_file" 2>/dev/null || true; return 0; }
  command -v jq >/dev/null 2>&1 || { rm -f "$_claction_ms_file" 2>/dev/null || true; return 0; }
  # Include the setup log tail when setup_script ran on this start.
  if [[ -n "${_claction_setup_state:-}" && "${_claction_setup_state}" != "skipped" && -n "${CLACTION_SETUP_DIR:-}" && -s "${CLACTION_SETUP_DIR}/log" ]]; then
    tail_text=$(tail -c 12288 "${CLACTION_SETUP_DIR}/log" 2>/dev/null | tr -d '\000' | _claction_scrub_diag || true)
    [[ -n "$tail_text" ]] && logs_json=$(jq -nc --arg t "$tail_text" '[{stream:"setup",text:$t,replace:true}]' 2>/dev/null) || logs_json="[]"
  fi
  if [[ -n "${CLACTION_SANDBOX_TOKEN_FILE:-}" ]]; then
    if [[ "$CLACTION_ORDER_ID" =~ ^[0-9]+$ ]]; then
      body=$(jq -sc --argjson r "$CLACTION_ORDER_ID" --argjson l "$logs_json" '{run:$r,milestones:.,logs:$l}' "$_claction_ms_file" 2>/dev/null || true)
    fi
  else
    body=$(jq -sc --arg o "$CLACTION_ORDER_ID" --argjson l "$logs_json" '{order_id:$o,milestones:.,logs:$l}' "$_claction_ms_file" 2>/dev/null || true)
  fi
  rm -f "$_claction_ms_file" 2>/dev/null || true
  [[ -n "$body" ]] || return 0
  ( printf '%s' "$body" | curl -sS -m 3 -X POST "$CLACTION_ORIGIN/runner/diagnostics" \
      -H "Authorization: Bearer $token" -H "Content-Type: application/json" \
      -d @- >/dev/null 2>&1 || true ) </dev/null >/dev/null 2>&1 &
}

_claction_record_ms command_hook_start "" ok

if [[ -n "${CLACTION_STATE_DIR:-}" && -n "${CLACTION_SNAPSHOT_DIR:-}" && ! -e "$result_file" ]]; then
  _claction_t_restore=$(_claction_now_ms)
  rc=0
  bash "$snapshot" restore "$CLACTION_SNAPSHOT_DIR" || rc=$?
  case $rc in
    0) result=restored ;;
    5) result=none ;;
    4) result=refused ;;
    *) result=failed ;;
  esac
  printf '%s\n' "$result" > "$result_file"
  _claction_record_ms snapshot_restore "$(( $(_claction_now_ms) - _claction_t_restore ))" "$([[ "$result" == failed ]] && echo error || ([[ "$result" == refused ]] && echo warn || echo ok))" "$result"
  unset _claction_t_restore
  if [[ "$result" == failed ]]; then
    _claction_flush_diag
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
if [[ -n "${_claction_setup_state:-}" ]]; then
  case "$_claction_setup_state" in
    skipped) _claction_record_ms setup_script "${_claction_setup_ms:-}" ok "skipped" ;;
    ok) _claction_record_ms setup_script "${_claction_setup_ms:-}" ok "ran" ;;
    *) _claction_record_ms setup_script "${_claction_setup_ms:-}" warn "exit ${_claction_setup_rc:-1}" ;;
  esac
fi

# Creator's at-start vault variables (specs/vault.md#how-a-secret-is-released), exported after restore.
variables="${CLACTION_STATE_DIR:-}/private/variables"
if [[ -n "${CLACTION_STATE_DIR:-}" && -f "$variables" ]]; then
  while IFS= read -r -d '' _claction_entry; do
    if [[ "${_claction_entry%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then export "${_claction_entry?}"; fi
  done < "$variables"
  unset _claction_entry
fi

_claction_record_ms claude_exec "" ok
_claction_flush_diag
unset -f _claction_now_ms _claction_record_ms _claction_scrub_diag _claction_flush_diag
unset _claction_ms_file _claction_setup_state _claction_setup_ms _claction_setup_rc hook_dir snapshot result_file variables

exec "${CLAUDE_RUNNER_CLAUDE_BIN:-claude}" "$@"
