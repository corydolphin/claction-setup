#!/usr/bin/env bash
# Runner job: trade this run's GitHub OIDC token for the session's work order,
# then run one Claude Code self-hosted runner with it (spec §5, §9).
#
# The core of the claction setup action (action.yml). Runs inside the dispatched
# GitHub Actions job (which needs `id-token: write`) or under the e2e fake GitHub,
# which provides the same OIDC request variables.
#
# The script ends by exec-ing the runner, and action.yml exec-s the script, so the step's
# shell, this script and the runner are one process. Linux shows a process's environment as
# it was at its last exec (/proc/<pid>/environ, readable by any process of the same user), so
# once the runner starts, no process left in the step still holds the job's OIDC request
# token. Hosted runners also give the job passwordless sudo, so a session can always act as
# the job itself; this narrows what leaks by accident, it isn't a sandbox (see README).
#
# Signals reach the runner directly. On SIGTERM/SIGINT (job cancelled, or e2e teardown) it
# stops taking work and, CLACTION_DEFER_SHUTDOWN_MIN later (default 0.05 min = 3 s), parks
# its session server-side, so the user's next message resumes it. (A plain drain would
# re-queue it as if the runner had crashed, and another runner would pick it up.)
#
# Required: CLACTION_ORDER_ID, CLACTION_API_URL,
#           ACTIONS_ID_TOKEN_REQUEST_URL, ACTIONS_ID_TOKEN_REQUEST_TOKEN
# Optional: CLACTION_OIDC_AUDIENCE (claction), CLACTION_RUNNER_HOME, CLACTION_BASE_DIR,
#           CLACTION_IDLE_MIN (2), CLACTION_MAX_MIN (10), CLACTION_DEFER_SHUTDOWN_MIN (0.05),
#           CLACTION_JOB_TIMEOUT_MIN (the job's timeout-minutes; none: no retire time),
#           CLACTION_STARTUP_MIN (5), CLAUDE_BIN (claude)
# Extra arguments are passed to `claude self-hosted-runner`.
set -euo pipefail

: "${CLACTION_ORDER_ID:?CLACTION_ORDER_ID is required}"
: "${CLACTION_API_URL:?CLACTION_API_URL is required}"
: "${ACTIONS_ID_TOKEN_REQUEST_URL:?no OIDC request URL: the job needs permissions: id-token: write}"
: "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:?no OIDC request token: the job needs permissions: id-token: write}"

log() { echo "[claction] $*" >&2; }
mask() { if [[ -n "${GITHUB_ACTIONS:-}" ]]; then echo "::add-mask::$1"; fi; }

# Holds the work order, which is single-use and expires within minutes; the exec below drops
# any EXIT trap, so the folder is left for the machine's own cleanup.
work=$(mktemp -d)
umask 077

log "requesting OIDC token"
oidc=$(curl -fsS -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
  "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=${CLACTION_OIDC_AUDIENCE:-claction}" | jq -r .value)
[[ -n "$oidc" && "$oidc" != null ]] || { log "no OIDC token in response"; exit 1; }
mask "$oidc"

action_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# The published action carries a VERSION file (scripts/publish-action.sh); a copy in a repo doesn't.
setup_version=$(head -c 40 "$action_dir/VERSION" 2>/dev/null | tr -cd 'A-Za-z0-9._+-' || true)

log "claiming work order $CLACTION_ORDER_ID"
response=$(curl -sS --fail-with-body -X POST "$CLACTION_API_URL/runner/work-order" \
  -H "Authorization: Bearer $oidc" -H "Content-Type: application/json" \
  -d "$(jq -nc --arg o "$CLACTION_ORDER_ID" --arg v "${setup_version:-dev}" '{order_id: $o, setup_version: $v}')") || { log "claim refused: $response"; exit 1; }
work_order=$(jq -r .work_order_jwt <<<"$response")
mask "$work_order"
printf '%s' "$work_order" > "$work/work-order"
# Lets the session open previews for this job only (spec §4); readable by the session on purpose.
preview_token=$(jq -r '.preview_token // empty' <<<"$response")
[[ -n "$preview_token" ]] && mask "$preview_token"
# Previews this session opened in earlier runs ([{port, url}]): their URLs work again once reopened.
earlier_previews=$(jq -r '(.previews // [])[] | "- port \(.port): \(.url)"' <<<"$response")
unset oidc work_order response

# Claude can use any credential the session can read: clear the job's (spec §5).
unset ACTIONS_ID_TOKEN_REQUEST_TOKEN ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_RUNTIME_TOKEN \
  ACTIONS_CACHE_URL ACTIONS_RESULTS_URL GITHUB_TOKEN GH_TOKEN

# Shared caches: the job's setup steps (setup-node's npm cache, pip, pnpm, Go, Cargo) restored
# them under the job's HOME. The session clones the repo again, so point its tools at those
# caches before HOME moves: its own install then runs from a warm cache. Values the job already
# set win; only directories that exist are used.
job_home="$HOME"
export npm_config_cache="${npm_config_cache:-$job_home/.npm}"
[[ -d "$job_home/.cache" ]] && export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$job_home/.cache}"
[[ -d "$job_home/.local/share/pnpm/store" ]] && export npm_config_store_dir="${npm_config_store_dir:-$job_home/.local/share/pnpm/store}"
[[ -d "$job_home/go" ]] && export GOPATH="${GOPATH:-$job_home/go}"
[[ -d "$job_home/.cargo" ]] && export CARGO_HOME="${CARGO_HOME:-$job_home/.cargo}"
[[ -d "$job_home/.rustup" ]] && export RUSTUP_HOME="${RUSTUP_HOME:-$job_home/.rustup}"
unset job_home

runner_extra=()

# Own HOME and git config, so the runner's git setup can't touch the job's (spec §5).
export HOME="${CLACTION_RUNNER_HOME:-$work/home}"
mkdir -p "$HOME"
export GIT_CONFIG_GLOBAL="$HOME/.gitconfig"
base_dir="${CLACTION_BASE_DIR:-$work/workspace}"
mkdir -p "$base_dir"

# One checkout for the job and the session (tested live Dec 1): given --repository-folder, the
# runner fetches the session's branch into the job's checkout instead of cloning again, so the
# session starts with everything the job's setup steps built (node_modules, virtualenvs, build
# output), in place. (It refuses a symlink at <base-dir>/owner/repo.) The folder must be a real
# path. Off with CLACTION_SHARE_CHECKOUT=false.
workspace="${GITHUB_WORKSPACE:-}"
if [[ "${CLACTION_SHARE_CHECKOUT:-true}" == true && -n "${GITHUB_REPOSITORY:-}" && -d "$workspace/.git" ]]; then
  workspace=$(cd "$workspace" && pwd -P)
  origin=$(git -C "$workspace" remote get-url origin 2>/dev/null || true)
  if [[ "${origin%.git}" == "${GITHUB_SERVER_URL:-https://github.com}/$GITHUB_REPOSITORY" ]]; then
    # actions/checkout leaves the job's token in the repo config unless persist-credentials is
    # false; the session can read that file, so drop it.
    if git -C "$workspace" config --local --get-regexp '^http\..*\.extraheader$' >/dev/null 2>&1; then
      log "removing the job's GitHub token from the checkout's git config (use persist-credentials: false)"
      git -C "$workspace" config --local --get-regexp '^http\..*\.extraheader$' | cut -d' ' -f1 | sort -u |
        while read -r key; do git -C "$workspace" config --local --unset-all "$key"; done
    fi
    runner_extra+=(--repository-folder "$GITHUB_REPOSITORY=$workspace")
    log "sharing the job's checkout with the session ($GITHUB_REPOSITORY at $workspace)"
  else
    log "not sharing the checkout: its origin isn't $GITHUB_REPOSITORY"
  fi
fi
unset workspace origin

# Notes for Claude: the runner seeds the session's config from $HOME/.claude. Claude Code also
# reads the managed CLAUDE.md whatever the session's config dir; it's only written on
# GitHub-hosted runners, which are thrown away after the job.
add_note() {
  mkdir -p "$HOME/.claude" && printf '%s\n\n' "$1" >> "$HOME/.claude/CLAUDE.md"
  if [[ "${RUNNER_ENVIRONMENT:-}" == github-hosted ]] && sudo -n true 2>/dev/null; then
    # Readable by the runner's user: this script's umask (077) would make it root-only.
    sudo install -d -m 755 /etc/claude-code && printf '%s\n\n' "$1" | sudo tee -a /etc/claude-code/CLAUDE.md >/dev/null &&
      sudo chmod 644 /etc/claude-code/CLAUDE.md
  fi
}
note=$(cat <<'NOTE'
## Saving work (Claction runner)

This session runs on a temporary GitHub Actions runner. When the user goes quiet for a while the
runner is released, and their next message resumes the session on a fresh one: anything not
pushed to GitHub is gone. So at the end of every turn in which you changed files, commit and push
your branch (`git push -u origin HEAD`), even when the work is not finished.
NOTE
)
add_note "$note"

# Previews: `claction-preview open <port>` (preview.mjs), on PATH for the session, and a note
# telling Claude it exists.
if [[ -n "$preview_token" ]]; then
  preview_dir="$HOME/.claction-preview"
  mkdir -p "$preview_dir/bin"
  jq -n --arg api "$CLACTION_API_URL" --arg token "$preview_token" '{api_url: $api, token: $token}' > "$preview_dir/config.json"
  printf '#!/usr/bin/env bash\nexec node %q --state %q "$@"\n' "$action_dir/preview.mjs" "$preview_dir" > "$preview_dir/bin/claction-preview"
  chmod 755 "$preview_dir/bin/claction-preview"
  export PATH="$preview_dir/bin:$PATH"
  note=$(cat <<'NOTE'
## Sharing a running app (Claction previews)

This session runs on a GitHub Actions runner. To let the user open a web app you started here
(a dev server, Storybook, docs), start it, then run:

    claction-preview open <port>

It prints an HTTPS URL: give that to the user. Anyone who can read this repository on GitHub can
open it after signing in with GitHub. The app can listen on localhost; requests reach it with
`Host: localhost:<port>`, so no allowed-hosts setup is needed, and WebSockets (hot reload) work.
`claction-preview status` lists open previews; `claction-preview close` ends them for good.
A preview belongs to this session: if the session pauses and later resumes on a new runner, the
URL stays the same (it shows a "paused" page meanwhile) once you start the app and reopen the port.
NOTE
)
  if [[ -n "$earlier_previews" ]]; then
    note+=$(printf '\n\n%s\n%s\n%s\n' \
      "This session was resumed on a fresh runner. Before the pause it had these previews open, and the" \
      "app isn't running here yet. When the user wants it back, start it again and run \`claction-preview open <port>\`:" \
      "the URLs stay the same.")
    note+=$'\n'"$earlier_previews"
  fi
  add_note "$note"
  unset note
  # When the session ends on this runner, detach its tunnel right away (the URL then shows a
  # "paused" page linking to the session) instead of waiting for the cron sweeper.
  hooks_dir="$work/hooks"
  mkdir -p "$hooks_dir"
  printf '#!/usr/bin/env bash\n%q suspend || true\n' "$preview_dir/bin/claction-preview" > "$hooks_dir/post-session"
  chmod 755 "$hooks_dir/post-session"
  # The preview proxy touches this file while someone is using a preview, so the session isn't
  # released for idleness under them.
  runner_extra+=(--hooks-dir "$hooks_dir" --hold-idle-file "$preview_dir/hold")
fi
unset preview_token earlier_previews

# Pause the session cleanly before GitHub kills the job at its timeout-minutes: a killed runner
# skips the post-session hook and its session is re-queued as lost. The runner's worker process
# started with the job, so its age is how long the job has run. 6 minutes covers a turn ending,
# the hook (60 s), the release-time push (30 s) and a poll.
if [[ "${CLACTION_JOB_TIMEOUT_MIN:-}" =~ ^[0-9]+$ ]]; then
  job_age=$(ps -o etimes= -p "$PPID" 2>/dev/null | tr -d ' ' || true)
  [[ "$job_age" =~ ^[0-9]+$ ]] || job_age=0
  retire_at=$(( $(date +%s) - job_age + CLACTION_JOB_TIMEOUT_MIN * 60 - 6 * 60 ))
  (( retire_at < $(date +%s) + 120 )) && retire_at=$(( $(date +%s) + 120 ))
  runner_extra+=(--retire-at "$retire_at")
  log "pausing the session by $(date -u -d "@$retire_at" +%H:%M:%SZ 2>/dev/null || echo "$retire_at"), before the job's ${CLACTION_JOB_TIMEOUT_MIN}-minute timeout"
fi

log "starting runner (HOME=$HOME)"
exec "${CLAUDE_BIN:-claude}" self-hosted-runner \
  --environment-secret-file "$work/work-order" \
  --capacity 1 \
  --base-dir "$base_dir" \
  --use-anthropic-git-proxy \
  --configure-git \
  --push-outcome-on-release \
  --release-idle-session-min "${CLACTION_IDLE_MIN:-2}" \
  --kill-session-after-min "${CLACTION_MAX_MIN:-10}" \
  --startup-timeout-min "${CLACTION_STARTUP_MIN:-5}" \
  --defer-shutdown-max-min "${CLACTION_DEFER_SHUTDOWN_MIN:-0.05}" \
  ${runner_extra[@]+"${runner_extra[@]}"} \
  "$@"
