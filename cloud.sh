#!/usr/bin/env bash
# claction-session cloud: org-owned federated cloud roles via OIDC, inside an Archil sandbox
# (specs/cloud-identity.md, "4. Inside the sandbox").
#
#   claction-session cloud ls                                           list available org roles (names, provider, load mode)
#   claction-session cloud run ROLE [--token-env VAR] -- CMD [ARG..]    run CMD with ROLE wired via ADC, registry helpers, and optional token env var
#
# Never prints raw OIDC JWTs or cloud access tokens to stdout.
set -euo pipefail

usage() {
  echo "usage: claction-session cloud ls | run ROLE [--token-env VAR] -- COMMAND [ARG..]" >&2
  exit 2
}
say() { echo "claction-session cloud: $*" >&2; }
fail() { say "$2"; exit "$1"; }
is_role() { [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]]; }
is_token_env() {
  [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
  case "$1" in
    PATH|HOME|SHELL|USER|LOGNAME|TERM|IFS|BASH_ENV|ENV|LD_PRELOAD|LD_LIBRARY_PATH|NODE_OPTIONS|PYTHONPATH|RUBYOPT|PERL5OPT|JAVA_TOOL_OPTIONS|GIT_SSH_COMMAND|GOOGLE_APPLICATION_CREDENTIALS|CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE|GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES|DOCKER_CONFIG|CLACTION_*)
      return 1
      ;;
  esac
  return 0
}

action_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
helper="$action_dir/cloud-gcp.mjs"

ask_ls() {
  local reply status
  reply=$(printf 'header = "Authorization: Bearer %s"\n' "$(cat "${CLACTION_CLOUD_TOKEN_FILE:?}")" |
    curl -sS -m 15 -K - -w '\n%{http_code}' -X POST "${CLACTION_ORIGIN:?}/runner/cloud-identity" \
      -H "Content-Type: application/json" -d '{"action":"ls"}') || fail 3 "could not reach Claction"
  status="${reply##*$'\n'}"
  reply="${reply%$'\n'*}"
  case "$status" in
    200) printf '%s' "$reply" ;;
    429 | 5??) fail 3 "$(jq -er '.error | strings' <<<"$reply" 2>/dev/null || echo "Claction answered HTTP $status")" ;;
    *) fail 1 "$(jq -er '.error | strings' <<<"$reply" 2>/dev/null || echo "Claction answered HTTP $status")" ;;
  esac
}

case "${1:-}" in
  ls)
    [[ $# -eq 1 ]] || usage
    reply=$(ask_ls)
    jq -r 'if (.roles | length) == 0 then "No org cloud role works in this sandbox. An org owner can configure one in Org Settings."
      else (.roles[] | "\(.name)\t\(.provider)\t\(if .load == "start" then "ambient at start" else "on demand: claction-session cloud run \(.name) -- COMMAND" end)") end' <<<"$reply"
    conflict=$(jq -r '(.ambient_conflict // []) | join(", ")' <<<"$reply")
    if [[ -n "$conflict" ]]; then
      say "multiple ambient roles match this session ($conflict); neither is set as default—use: claction-session cloud run ROLE -- COMMAND"
    fi
    ;;
  run)
    [[ $# -ge 4 ]] || usage
    role="$2"
    is_role "$role" || usage
    shift 2
    token_env=""
    while [[ $# -gt 0 && "$1" != -- ]]; do
      case "$1" in
        --token-env)
          [[ $# -ge 2 ]] || usage
          token_env="$2"
          shift 2
          ;;
        --token-env=*)
          token_env="${1#--token-env=}"
          shift
          ;;
        *)
          usage
          ;;
      esac
    done
    [[ "${1:-}" == -- && $# -ge 2 ]] || usage
    shift
    if [[ -n "$token_env" ]] && ! is_token_env "$token_env"; then
      fail 2 "refused --token-env name: $token_env"
    fi
    umask_was=$(umask)
    umask 077
    tmp_parent="${CLACTION_CLOUD_TMP_DIR:-$(dirname "${CLACTION_CLOUD_TOKEN_FILE:?}")}"
    tmp=$(mktemp -d "$tmp_parent/cloud-run.XXXXXX")
    cleanup() { rm -rf "${tmp:?}"; }
    trap cleanup EXIT
    wire_args=(wire-role "$tmp" "$role")
    [[ -n "$token_env" ]] && wire_args+=(--token-env "$token_env")
    node "$helper" "${wire_args[@]}"
    while IFS= read -r -d '' _entry; do
      if [[ "${_entry%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then export "${_entry?}"; fi
    done < "$tmp/env"
    rm -f "$tmp/env"
    export CLACTION_CLOUD_ROLE="$role"
    umask "$umask_was"
    "$@" <&0 &
    child=$!
    trap 'kill -TERM "$child" 2>/dev/null || true' TERM INT HUP
    while :; do
      rc=0
      wait "$child" || rc=$?
      kill -0 "$child" 2>/dev/null || break
    done
    trap cleanup EXIT
    exit "$rc"
    ;;
  *)
    usage
    ;;
esac
