#!/usr/bin/env bash
# Runner job: trade this run's GitHub OIDC token for the session's work order,
# then run one Claude Code self-hosted runner with it (spec §5, §9).
#
# The core of the claction setup action (action.yml). Runs inside the dispatched
# GitHub Actions job (which needs `id-token: write`) or under the e2e fake GitHub,
# which provides the same OIDC request variables.
#
# On SIGTERM/SIGINT (job cancelled, or e2e teardown) the runner stops taking work and,
# CLACTION_DEFER_SHUTDOWN_MIN later (default 0.05 min = 3 s), parks its session
# server-side, so the user's next message resumes it. (A plain drain would re-queue it
# as if the runner had crashed, and another runner would pick it up.)
#
# Required: CLACTION_ORDER_ID, CLACTION_API_URL,
#           ACTIONS_ID_TOKEN_REQUEST_URL, ACTIONS_ID_TOKEN_REQUEST_TOKEN
# Optional: CLACTION_OIDC_AUDIENCE (claction), CLACTION_RUNNER_HOME, CLACTION_BASE_DIR,
#           CLACTION_IDLE_MIN (2), CLACTION_MAX_MIN (10), CLACTION_DEFER_SHUTDOWN_MIN (0.05),
#           CLAUDE_BIN (claude)
# Extra arguments are passed to `claude self-hosted-runner`.
set -euo pipefail

: "${CLACTION_ORDER_ID:?CLACTION_ORDER_ID is required}"
: "${CLACTION_API_URL:?CLACTION_API_URL is required}"
: "${ACTIONS_ID_TOKEN_REQUEST_URL:?no OIDC request URL: the job needs permissions: id-token: write}"
: "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:?no OIDC request token: the job needs permissions: id-token: write}"

log() { echo "[claction] $*" >&2; }
mask() { if [[ -n "${GITHUB_ACTIONS:-}" ]]; then echo "::add-mask::$1"; fi; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
umask 077

log "requesting OIDC token"
oidc=$(curl -fsS -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
  "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=${CLACTION_OIDC_AUDIENCE:-claction}" | jq -r .value)
[[ -n "$oidc" && "$oidc" != null ]] || { log "no OIDC token in response"; exit 1; }
mask "$oidc"

log "claiming work order $CLACTION_ORDER_ID"
response=$(curl -sS --fail-with-body -X POST "$CLACTION_API_URL/runner/work-order" \
  -H "Authorization: Bearer $oidc" -H "Content-Type: application/json" \
  -d "$(jq -nc --arg o "$CLACTION_ORDER_ID" '{order_id: $o}')") || { log "claim refused: $response"; exit 1; }
work_order=$(jq -r .work_order_jwt <<<"$response")
mask "$work_order"
printf '%s' "$work_order" > "$work/work-order"
unset oidc work_order response

# Claude can use any credential the session can read: clear the job's (spec §5).
unset ACTIONS_ID_TOKEN_REQUEST_TOKEN ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_RUNTIME_TOKEN \
  ACTIONS_CACHE_URL ACTIONS_RESULTS_URL GITHUB_TOKEN GH_TOKEN

# Own HOME and git config, so the runner's git setup can't touch the job's (spec §5).
export HOME="${CLACTION_RUNNER_HOME:-$work/home}"
mkdir -p "$HOME"
export GIT_CONFIG_GLOBAL="$HOME/.gitconfig"
base_dir="${CLACTION_BASE_DIR:-$work/workspace}"
mkdir -p "$base_dir"

log "starting runner (HOME=$HOME)"
"${CLAUDE_BIN:-claude}" self-hosted-runner \
  --environment-secret-file "$work/work-order" \
  --capacity 1 \
  --base-dir "$base_dir" \
  --use-anthropic-git-proxy \
  --push-outcome-on-release \
  --release-idle-session-min "${CLACTION_IDLE_MIN:-2}" \
  --kill-session-after-min "${CLACTION_MAX_MIN:-10}" \
  --defer-shutdown-max-min "${CLACTION_DEFER_SHUTDOWN_MIN:-0.05}" \
  "$@" &
runner=$!

# Forward a stop to the runner (once) and wait for it to drain.
stopping=""
stop() {
  [[ -n "$stopping" ]] && return
  stopping=1
  log "stopping: asking the runner to park its session"
  kill -TERM "$runner" 2>/dev/null || true
}
trap stop TERM INT

# `wait` returns early when a trapped signal arrives; keep waiting until the runner exits.
status=0
while kill -0 "$runner" 2>/dev/null; do
  wait "$runner" || status=$?
done
exit "$status"
