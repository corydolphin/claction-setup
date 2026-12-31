#!/usr/bin/env bash
# Runs a repository's setup script for a sandbox (CLACTION_SETUP_SCRIPT), and puts what it wrote to
# $GITHUB_ENV and $GITHUB_PATH in the environment. Sourced by the command hook before each start
# of Claude; run on its own (bash setup-script.sh) where a golden sandbox is built, which is what
# lets a session forked from one skip the script: it finds it already done, in this checkout.
#
# The script runs in the checkout, once for each version of the script and each clone of the
# repository (the sandbox keeps what it installed through a pause), with the files a workflow step
# writes to: NAME=value lines appended to $GITHUB_ENV and folders appended to $GITHUB_PATH are in
# the environment of every start of Claude. $RUNNER_TEMP is a folder that stays.
#
#   CLACTION_SETUP_SCRIPT       the script; nothing happens without one
#   CLACTION_SETUP_DIR          its state and log (default: <script>.d)
#   CLACTION_SETUP_REPO         the checkout (default: the current folder)
#   CLACTION_SETUP_TIMEOUT_SEC  default 1200
setup_lib=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
setup="${CLACTION_SETUP_SCRIPT:-}"
_claction_setup_state=""
_claction_setup_ms=""
_claction_setup_rc=""
if [[ -n "$setup" && -f "$setup" ]]; then
  _claction_setup_now_ms() { local t; t="$(date +%s%3N 2>/dev/null)"; if [[ "$t" =~ ^[0-9]{13,}$ ]]; then printf '%s' "$t"; else printf '%s000' "$(date +%s)"; fi; }
  _claction_setup_t0=$(_claction_setup_now_ms)
  setup_dir="${CLACTION_SETUP_DIR:-$setup.d}"
  mkdir -p "$setup_dir/tmp"
  setup_sum=$( (sha256sum "$setup" 2>/dev/null || shasum -a 256 "$setup") | cut -d' ' -f1)
  setup_repo="${CLACTION_SETUP_REPO:-}"
  [[ -d "$setup_repo" ]] || setup_repo="$PWD"
  # Done for this script, and in this clone: a checkout cloned again has lost what the script did
  # in it (its git config, its hooks, what it installed there), so the mark is kept in .git too.
  setup_mark="$setup_repo/.git/claction-setup"
  [[ -d "$setup_repo/.git" ]] || setup_mark="$setup_dir/done"
  if [[ "$(cat "$setup_dir/done" 2>/dev/null)" != "$setup_sum" || "$(cat "$setup_mark" 2>/dev/null)" != "$setup_sum" ]]; then
    setup_limit=()
    if command -v timeout > /dev/null; then setup_limit=(timeout "${CLACTION_SETUP_TIMEOUT_SEC:-1200}"); fi
    rm -f "$setup_dir/done"
    : > "$setup_dir/env"
    : > "$setup_dir/path"
    echo "[claction] running the repository's setup script in $setup_repo (output: $setup_dir/log)" >&2
    echo "== $(date -u +%Y-%m-%dT%H:%M:%SZ) $setup in $setup_repo" >> "$setup_dir/log"
    setup_rc=0
    (
      cd "$setup_repo" || exit 1
      export GITHUB_ENV="$setup_dir/env" GITHUB_PATH="$setup_dir/path" RUNNER_TEMP="$setup_dir/tmp" GITHUB_WORKSPACE="$setup_repo"
      exec ${setup_limit[@]+"${setup_limit[@]}"} bash -eo pipefail "$setup"
    ) < /dev/null >> "$setup_dir/log" 2>&1 || setup_rc=$?
    _claction_setup_rc="$setup_rc"
    _claction_setup_ms="$(( $(_claction_setup_now_ms) - _claction_setup_t0 ))"
    if (( setup_rc == 0 )); then
      _claction_setup_state="ok"
      printf '%s\n' "$setup_sum" > "$setup_dir/done"
      printf '%s\n' "$setup_sum" > "$setup_mark"
      echo "== done" >> "$setup_dir/log"
    else
      _claction_setup_state="failed"
      echo "== failed (exit $setup_rc)" >> "$setup_dir/log"
      echo "[claction] the setup script failed (exit $setup_rc); starting the session anyway. It runs again at the next start" >&2
    fi
    # A script that points core.hooksPath at the repository's own hooks, as a workflow step would.
    if [[ -d "$setup_repo/.git" ]]; then
      log() { echo "[claction] $*" >&2; }
      # shellcheck source=actions/setup/repo-hooks.sh
      source "$setup_lib/repo-hooks.sh"
      use_repo_hooks "$(cd "$setup_repo" && pwd -P)" || true
      unset -f log use_repo_hooks
    fi
    unset setup_limit setup_rc
  else
    _claction_setup_state="skipped"
    _claction_setup_ms="$(( $(_claction_setup_now_ms) - _claction_setup_t0 ))"
  fi
  while IFS= read -r _claction_entry || [[ -n "$_claction_entry" ]]; do
    if [[ "$_claction_entry" == *=* && "${_claction_entry%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then export "${_claction_entry?}"; fi
  done < "$setup_dir/env"
  while IFS= read -r _claction_entry || [[ -n "$_claction_entry" ]]; do
    if [[ "$_claction_entry" == /* ]]; then PATH="$_claction_entry:$PATH"; fi
  done < "$setup_dir/path"
  export PATH
  unset -f _claction_setup_now_ms
  unset _claction_entry _claction_setup_t0 setup_dir setup_sum setup_repo setup_mark
fi
unset setup setup_lib
