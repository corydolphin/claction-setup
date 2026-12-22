#!/usr/bin/env bash
# claction-vault: the user's own secrets, from inside their session (specs/07-user-secrets.md).
#
#   claction-vault ls                          the secrets that work in this repository: names only
#   claction-vault run NAME [NAME..] -- CMD..  run CMD with those secrets, only there
#   claction-vault request NAME                a link for the user to allow, or add, a secret here
#   claction-vault save login/NAME FILE        a link for the user to keep a tool's login
#   claction-vault wait NAME                   return once NAME works here (run it in the background)
#
# NAME is a variable (NPM_TOKEN), which CMD gets in its environment, or a login (login/codex): the
# file a tool keeps its sign-in in. `run` puts that file in the home folder, takes it out again after
# the command, and saves it back if the tool changed it. One command at a time uses a login, across
# all the user's sessions: a refresh token often works once.
#
# There is no command that prints a value: it would land in the conversation. Claction checks every
# call again (src/vault.ts): this run is still the session's, and its creator can still push here.
#
# Env (job.sh writes it to the file the command sources): CLACTION_ORIGIN; CLACTION_VAULT_TOKEN_FILE,
# which holds the token for this run (temporary files go beside it, in the job's private folder, and are
# deleted after use); CLACTION_VAULT_KEY_FILE, which holds the user's key when the workflow has a
# vault-key (vault-seal.mjs); CLACTION_VAULT_FILES, the list of logins' files that snapshots leave out
# (snapshot.sh).
# Exit codes: 2 usage, 1 refused, 3 unreachable or busy (worth trying again), otherwise the command's own.
set -euo pipefail

usage() {
  echo "usage: claction-vault ls | run NAME [NAME..] -- COMMAND [ARG..] | request NAME | save login/NAME FILE | wait NAME" >&2
  exit 2
}
say() { echo "claction-vault: $*" >&2; }
fail() { say "$2"; exit "$1"; }
is_login() { [[ "$1" =~ ^login/[a-z0-9][a-z0-9_-]*$ ]]; }
is_name() { [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || is_login "$1"; }
seal() { node "$(dirname "${BASH_SOURCE[0]}")/vault-seal.mjs" "$@"; }

# What went wrong, from an error reply. <reply> <status>
message() { jq -er '.error | strings' <<<"$1" 2>/dev/null || echo "Claction answered HTTP $2"; }

# Print Claction's reply to <action> [name] [lock] [path] [file with the value], or say why not and
# fail (4: something else holds the login). Neither the token nor a value is in an argument, where
# any process list would show it.
ask() {
  local reply status
  reply=$(printf 'header = "Authorization: Bearer %s"\n' "$(cat "${CLACTION_VAULT_TOKEN_FILE:?}")" |
    curl -sS -m 30 -K - -w '\n%{http_code}' -X POST "${CLACTION_ORIGIN:?}/runner/vault" -H "Content-Type: application/json" \
      --data-binary @<(jq -Rsc --arg a "$1" --arg n "${2:-}" --arg l "${3:-}" --arg p "${4:-}" \
        '{action: $a, name: $n, lock: $l, path: $p, value: .} | with_entries(select(.value != ""))' < "${5:-/dev/null}")) || fail 3 "could not reach Claction"
  status="${reply##*$'\n'}"
  reply="${reply%$'\n'*}"
  case "$status" in
    200) ;;
    409) fail 4 "$(message "$reply" "$status")" ;;
    429 | 5??) fail 3 "$(message "$reply" "$status")" ;;
    *) fail 1 "$(message "$reply" "$status")" ;;
  esac
  printf '%s' "$reply"
}

# Logins

# A folder for this command's copies, in the job's private folder.
make_tmp() { umask 077; tmp=$(mktemp -d "$(dirname "${CLACTION_VAULT_TOKEN_FILE:?}")/vault-run.XXXXXX"); }
drop_tmp() { rm -rf "${tmp:?}"; }

# Leave a login's file out of this session's snapshots, however a run ends. <path>
not_in_snapshots() {
  grep -qxF -- "$1" "${CLACTION_VAULT_FILES:?}" 2>/dev/null || printf '%s\n' "$1" >> "$CLACTION_VAULT_FILES"
}

# Get a login for this command, waiting for another that is using it. Prints Claction's reply. <name>
take_login() {
  local rc told=0 deadline
  deadline=$(( $(date +%s) + ${CLACTION_VAULT_LOCK_WAIT_SEC:-100} ))
  while :; do
    rc=0
    (ask get "$1" "$lock") 2>"$tmp/why" || rc=$?
    [[ $rc -eq 4 ]] || break
    if (( $(date +%s) >= deadline )); then fail 3 "$1 is still in use by another command, here or in another session; try again later"; fi
    if [[ $told -eq 0 ]]; then say "waiting for another command that is using $1"; told=1; fi
    sleep "${CLACTION_VAULT_LOCK_POLL_SEC:-5}"
  done
  cat "$tmp/why" >&2
  return "$rc"
}

# Run the command with each of $logins in place. They are sorted, so that two commands which need the
# same ones can't each wait for the other.
run_with_logins() {
  local name path i rc=0 child mask
  mask=$(umask)
  make_tmp
  lock=$(node -p 'crypto.randomUUID()')
  held=()
  paths=()
  heartbeat=""
  trap give_back EXIT
  for name in "${logins[@]}"; do
    take_login "$name" > "$tmp/reply" || exit $?
    i=${#held[@]}
    held+=("$name")
    paths+=("")
    path=$(jq -er '.path | strings' "$tmp/reply") || fail 1 "Claction sent no path for $name"
    [[ "/$path/" != */../* && "$path" != /* ]] || fail 1 "$name has a path outside the home folder"
    if [[ -e "$HOME/$path" ]] && ! grep -qxF -- "$path" "${CLACTION_VAULT_FILES:?}" 2>/dev/null; then
      fail 1 "~/$path already exists: this session is signed in on its own. Use the tool directly, or save that login to the vault: claction-vault save $name ~/$path"
    fi
    jq -j '.value | strings' "$tmp/reply" > "$tmp/value"
    seal unpack "$name" "$path" < "$tmp/value" > "$tmp/was.$i" || exit 1
    not_in_snapshots "$path"
    mkdir -p "$(dirname "$HOME/$path")"
    cp "$tmp/was.$i" "$tmp/new.$i"
    paths[i]="$path"
    mv -f "$tmp/new.$i" "$HOME/$path"
  done
  # Claction frees a login 90 seconds after the last word from the command that holds it.
  (
    while sleep "${CLACTION_VAULT_RENEW_SEC:-30}"; do
      for name in "${held[@]}"; do (ask renew "$name" "$lock") || true; done
    done
  ) </dev/null >/dev/null 2>&1 &
  heartbeat=$!
  # A child, not exec: there is something to do after it. It has our input, and gets our signals.
  umask "$mask"
  "$@" <&0 &
  child=$!
  trap 'kill -TERM "$child" 2>/dev/null || true' TERM INT HUP
  while :; do
    rc=0
    wait "$child" || rc=$?
    kill -0 "$child" 2>/dev/null || break
  done
  # Saving a login back comes first now, whatever arrives.
  trap '' TERM INT HUP
  exit "$rc"
}

# However run_with_logins ends: take each login's file away, save it if the tool changed it, free it.
give_back() {
  local i name path value lost rc try
  set +eu
  umask 077
  if [[ -n "$heartbeat" ]]; then kill "$heartbeat" 2>/dev/null; fi
  for i in "${!held[@]}"; do
    name="${held[$i]}"
    path="${paths[$i]}"
    value=""
    lost=0
    if [[ -n "$path" && -f "$HOME/$path" ]]; then
      mv -f "$HOME/$path" "$tmp/now.$i"
      if [[ -s "$tmp/now.$i" ]] && ! cmp -s "$tmp/now.$i" "$tmp/was.$i"; then
        value="$tmp/value"
        if ! seal pack "$name" "$path" < "$tmp/now.$i" > "$value"; then value=""; lost=1; fi
      fi
    fi
    for try in 1 2 3 4 5; do
      (ask "done" "$name" "$lock" "" "$value") >/dev/null 2>"$tmp/why"
      rc=$?
      [[ $rc -ne 3 || $try -eq 5 ]] && break
      sleep "${CLACTION_VAULT_RETRY_SEC:-3}"
    done
    if [[ $lost -eq 1 || ( $rc -ne 0 && -n "$value" ) ]]; then
      cat "$tmp/why" >&2
      say "the tool refreshed $name, and that could not be saved: the saved one may no longer work. If it doesn't, the user has to sign in again"
    fi
  done
  drop_tmp
}

case "${1:-}" in
  ls)
    [[ $# -eq 1 ]] || usage
    reply=$(ask ls)
    jq -r 'if (.secrets | length) == 0 then "No secret works in this repository. Ask the user for one with: claction-vault request NAME"
      else .secrets[] | "\(.name)\t\(if .load == "start" then "at start: in the environment if it was there when this run began" else "on demand: claction-vault run \(.name) -- COMMAND" end)" end' <<<"$reply"
    ;;
  request)
    [[ $# -eq 2 ]] && is_name "$2" || usage
    reply=$(ask request "$2")
    if [[ $(jq -r '.available // false' <<<"$reply") == true ]]; then
      echo "$2 already works in this repository: claction-vault run $2 -- COMMAND"
    else
      echo "Give the user this link (only they can use it, once, for 30 minutes):"
      jq -r .url <<<"$reply"
      echo "Then run 'claction-vault wait $2' as a background task: it returns when they have approved it."
    fi
    ;;
  save)
    [[ $# -eq 3 ]] && is_login "$2" || usage
    [[ -f "$3" && ! -L "$3" && -s "$3" ]] || fail 1 "$3 is not a file with something in it"
    home=$(cd "$HOME" && pwd -P)
    path="$(cd "$(dirname "$3")" && pwd -P)/$(basename "$3")"
    [[ "$path" == "$home"/* ]] || fail 1 "a login's file has to be in the home folder, where its tool looks for it"
    path="${path#"$home"/}"
    make_tmp
    trap drop_tmp EXIT
    seal pack "$2" "$path" < "$3" > "$tmp/value"
    reply=$(ask save "$2" "" "$path" "$tmp/value")
    # From here the vault's copy is the only one. A second, used by itself, would refresh the login and
    # leave the vault with one that no longer works.
    not_in_snapshots "$path"
    mv -f "$3" "$tmp/saved"
    echo "Give the user this link to approve saving it (only they can use it, once, for 30 minutes):"
    jq -r .url <<<"$reply"
    echo "Then run 'claction-vault wait $2' as a background task: it returns when they have approved it."
    echo "~/$path is no longer in this session. If the user does not approve, they have to sign in again."
    ;;
  wait)
    [[ $# -eq 2 ]] && is_name "$2" || usage
    # A little longer than the link works. A brief outage doesn't end the wait; a refusal does.
    deadline=$(( $(date +%s) + ${CLACTION_VAULT_WAIT_SEC:-1860} ))
    while :; do
      rc=0
      reply=$(ask ls) || rc=$?
      # Not while a link for it is open: a login being replaced already works, as the old one.
      if [[ $rc -eq 0 ]] && jq -e --arg n "$2" 'any(.secrets[]; .name == $n) and all((.waiting // [])[]; . != $n)' <<<"$reply" >/dev/null; then
        echo "$2 works in this repository now: claction-vault run $2 -- COMMAND"
        exit 0
      fi
      [[ $rc -eq 0 || $rc -eq 3 ]] || exit "$rc"
      if (( $(date +%s) >= deadline )); then fail 1 "$2 was not approved in time; ask the user before requesting it again"; fi
      sleep "${CLACTION_VAULT_POLL_SEC:-20}"
    done
    ;;
  run)
    shift
    _claction_names=()
    logins=()
    while [[ $# -gt 0 && "$1" != -- ]]; do
      if is_login "$1"; then logins+=("$1"); elif is_name "$1"; then _claction_names+=("$1"); else usage; fi
      shift
    done
    [[ $(( ${#_claction_names[@]} + ${#logins[@]} )) -gt 0 && $# -ge 2 ]] || usage
    shift
    _claction_values=()
    for _claction_name in ${_claction_names[@]+"${_claction_names[@]}"}; do
      _claction_reply=$(ask get "$_claction_name")
      # The x keeps a value's own line breaks at the end, which $(...) would drop.
      jq -e '.value | strings' <<<"$_claction_reply" >/dev/null || fail 1 "Claction sent no value for $_claction_name"
      _claction_value=$(jq -j .value <<<"$_claction_reply"; printf x)
      _claction_values+=("${_claction_value%x}")
    done
    # Become the command, with the variables set. Names with this prefix are refused by Claction, so no
    # secret overwrites the loop's own.
    become() {
      for _claction_i in ${_claction_names[@]+"${!_claction_names[@]}"}; do export "${_claction_names[$_claction_i]}=${_claction_values[$_claction_i]}"; done
      exec "$@"
    }
    if [[ ${#logins[@]} -eq 0 ]]; then become "$@"; fi
    sorted=$(printf '%s\n' "${logins[@]}" | sort -u)
    logins=()
    while IFS= read -r _claction_name; do logins+=("$_claction_name"); done <<<"$sorted"
    run_with_logins become "$@"
    ;;
  *) usage ;;
esac
