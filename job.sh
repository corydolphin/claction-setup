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
#           CLACTION_STARTUP_MIN (5), CLACTION_KEEP_MAX_MIN (60; 0 turns claction-keep-awake
#           off), CLAUDE_BIN (claude)
# Extra arguments are passed to `claude self-hosted-runner`.
#
# Phases (CLACTION_PHASE): the action runs `claim` and `run` as separate steps, so that steps
# which need to know the session (restoring its snapshot from the cache) can run between them;
# unset, one process does both (e2e, and anyone running the script directly).
#   claim  trade the OIDC token for the work order; leave it and the session's details in
#          CLACTION_STATE_DIR; report the session to the action ($GITHUB_OUTPUT)
#   run    read them back and run the runner (never returns)
#
# Session snapshots (snapshot.sh): CLACTION_STORAGE (off by default here; the action sets it),
# CLACTION_SNAPSHOT_FOLDER (storage "folder"), CLACTION_SNAPSHOT_DIR (the folder the snapshot
# lives in, once storage has mounted it), CLACTION_SNAPSHOT_MAX_MB, CLACTION_SNAPSHOT_EXCLUDE,
# CLACTION_SNAPSHOT_INCLUDE.
set -euo pipefail

phase="${CLACTION_PHASE:-all}"
case "$phase" in claim | run | all) ;; *) echo "[claction] unknown CLACTION_PHASE $phase" >&2; exit 2 ;; esac
: "${CLACTION_API_URL:?CLACTION_API_URL is required}"

log() { echo "[claction] $*" >&2; }
mask() { if [[ -n "${GITHUB_ACTIONS:-}" ]]; then echo "::add-mask::$1"; fi; }
# Step outputs for the action; a no-op outside Actions.
output() { if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1=$2" >> "$GITHUB_OUTPUT"; fi; }

# Holds the work order, which is single-use and expires within minutes. Under `all` the exec
# below drops any EXIT trap, so the folder is left for the machine's own cleanup; under
# `claim` and `run` it is the action's state folder, and the action's last step removes the order.
umask 077
if [[ "$phase" == all ]]; then
  work=$(mktemp -d)
else
  work="${CLACTION_STATE_DIR:?CLACTION_STATE_DIR is required for the claim and run phases}"
  mkdir -p "$work"
fi
action_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

claim_phase() {
  # Before claiming: a work order is single-use, so a setup mistake must not cost one.
  case "${CLACTION_STORAGE:-off}" in
    off | actions-cache | runs-on | blacksmith) ;;
    folder) [[ -n "${CLACTION_SNAPSHOT_FOLDER:-}" ]] || { log "storage: folder needs snapshot-folder"; exit 1; } ;;
    *) log "unknown storage '${CLACTION_STORAGE}' (off, actions-cache, runs-on, blacksmith or folder)"; exit 1 ;;
  esac
  : "${CLACTION_ORDER_ID:?CLACTION_ORDER_ID is required}"
  : "${ACTIONS_ID_TOKEN_REQUEST_URL:?no OIDC request URL: the job needs permissions: id-token: write}"
  : "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:?no OIDC request token: the job needs permissions: id-token: write}"

  log "requesting OIDC token"
  local oidc
  oidc=$(curl -fsS -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
    "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=${CLACTION_OIDC_AUDIENCE:-claction}" | jq -r .value)
  [[ -n "$oidc" && "$oidc" != null ]] || { log "no OIDC token in response"; exit 1; }
  mask "$oidc"

  # The published action carries a VERSION file (scripts/publish-action.sh); a copy in a repo doesn't.
  local setup_version
  setup_version=$(head -c 40 "$action_dir/VERSION" 2>/dev/null | tr -cd 'A-Za-z0-9._+-' || true)

  log "claiming work order $CLACTION_ORDER_ID"
  local response
  response=$(curl -sS --fail-with-body -X POST "$CLACTION_API_URL/runner/work-order" \
    -H "Authorization: Bearer $oidc" -H "Content-Type: application/json" \
    -d "$(jq -nc --arg o "$CLACTION_ORDER_ID" --arg v "${setup_version:-dev}" '{order_id: $o, setup_version: $v}')") || { log "claim refused: $response"; exit 1; }
  local work_order
  work_order=$(jq -r .work_order_jwt <<<"$response")
  mask "$work_order"
  printf '%s' "$work_order" > "$work/work-order"
  # Everything else in the reply (preview token, earlier previews, the session): the run phase's.
  # The preview token is readable by the session on purpose (it lets it open previews for this job only).
  jq 'del(.work_order_jwt)' <<<"$response" > "$work/claim.json"
  local preview_token
  preview_token=$(jq -r '.preview_token // empty' <<<"$response")
  [[ -n "$preview_token" ]] && mask "$preview_token"

  # The session: where its saved workspace belongs (spec §5, "Session branch"). base_sha is the
  # commit every run of it starts from; without one (pinning off, or an older Claction) there is
  # nothing to say a snapshot applies, so snapshots stay off.
  local session_id base_sha resumed snapshot_dir=""
  session_id=$(jq -r '.session.id // empty' <<<"$response" | tr -cd 'A-Za-z0-9_-')
  base_sha=$(jq -r '.session.base_sha // empty' <<<"$response" | tr -cd 'a-f0-9')
  resumed=$(jq -r '.session.resumed // false' <<<"$response")
  if [[ -n "$session_id" && -n "$base_sha" ]]; then
    case "${CLACTION_STORAGE:-off}" in
      off) ;;
      folder) snapshot_dir="${CLACTION_SNAPSHOT_FOLDER:?storage: folder needs snapshot-folder}/$session_id" ;;
      *) snapshot_dir="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/claction-snapshot" ;;
    esac
  elif [[ "${CLACTION_STORAGE:-off}" != off ]]; then
    log "snapshots off: the session has no pinned commit (is the Claction control plane up to date?)"
  fi
  output session-id "$session_id"
  output base-sha "$base_sha"
  output resumed "$resumed"
  output snapshot-dir "$snapshot_dir"
  # For the run phase, and for the save step after it.
  {
    printf 'CLACTION_SESSION_ID=%q\n' "$session_id"
    printf 'CLACTION_BASE_SHA=%q\n' "$base_sha"
    printf 'CLACTION_RESUMED=%q\n' "$resumed"
    printf 'CLACTION_SNAPSHOT_DIR=%q\n' "$snapshot_dir"
  } > "$work/claim.env"
}

if [[ "$phase" != run ]]; then claim_phase; fi
[[ "$phase" == claim ]] && exit 0

# The claim's reply (minus the work order, which stays in its own file): the preview token, the
# previews this session opened in earlier runs ([{port, url}]: their URLs work again once
# reopened), and the session's snapshot settings.
preview_token=$(jq -r '.preview_token // empty' "$work/claim.json")
earlier_previews=$(jq -r '(.previews // [])[] | "- port \(.port): \(.url)"' "$work/claim.json")
# shellcheck disable=SC1091
source "$work/claim.env"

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
hooks_dir="$work/hooks"
mkdir -p "$hooks_dir"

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
shared_workspace=""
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
    shared_workspace="$workspace"
    log "sharing the job's checkout with the session ($GITHUB_REPOSITORY at $workspace)"
  else
    log "not sharing the checkout: its origin isn't $GITHUB_REPOSITORY"
  fi
fi
unset workspace origin

# Session snapshots: restore the session's saved workspace in the runner's command hook, save it
# after the runner exits (action.yml). Both only when this checkout is on the commit the session
# is pinned to: a snapshot is a delta on that commit, so it is never applied to another one.
snapshot_on=false
if [[ -n "${CLACTION_SNAPSHOT_DIR:-}" ]]; then
  if [[ -z "$shared_workspace" ]]; then
    log "snapshots off: they need the job's checkout shared with the session (share-checkout)"
  else
    checkout_head=$(git -C "$shared_workspace" rev-parse HEAD 2>/dev/null || true)
    if [[ "$checkout_head" == "$CLACTION_BASE_SHA" ]]; then
      snapshot_on=true
    else
      log "snapshots off: this checkout is at ${checkout_head:0:10}, but the session is pinned to ${CLACTION_BASE_SHA:0:10}. Check out inputs.base_sha in claction.yml (see the template)"
    fi
  fi
fi
if [[ "$snapshot_on" == true ]]; then
  log "snapshots on: ${CLACTION_STORAGE:-?} storage, session $CLACTION_SESSION_ID on ${CLACTION_BASE_SHA:0:10}$([[ "${CLACTION_RESUMED:-false}" == true ]] && echo ", resuming")"
  # Run by the runner in place of starting Claude directly; restores, then starts Claude.
  printf '#!/usr/bin/env bash\nset -a\nsource %q\nset +a\nexec bash %q "$@"\n' "$work/state.env" "$action_dir/command-hook.sh" > "$hooks_dir/command"
  chmod 755 "$hooks_dir/command"
else
  CLACTION_SNAPSHOT_DIR=""
  CLACTION_BASE_SHA=""
fi
# What the command hook and the save step (snapshot-save.sh) need to know.
{
  printf 'CLACTION_STATE_DIR=%q\n' "$work"
  printf 'CLACTION_SESSION_ID=%q\n' "$CLACTION_SESSION_ID"
  printf 'CLACTION_BASE_SHA=%q\n' "$CLACTION_BASE_SHA"
  printf 'CLACTION_SNAPSHOT_DIR=%q\n' "$CLACTION_SNAPSHOT_DIR"
  printf 'CLACTION_SNAPSHOT_REPO=%q\n' "$shared_workspace"
  printf 'CLACTION_SNAPSHOT_HOME=%q\n' "$HOME"
  printf 'CLACTION_SNAPSHOT_MAX_MB=%q\n' "${CLACTION_SNAPSHOT_MAX_MB:-4096}"
  printf 'CLACTION_SNAPSHOT_EXCLUDE=%q\n' "${CLACTION_SNAPSHOT_EXCLUDE:-}"
  printf 'CLACTION_SNAPSHOT_INCLUDE=%q\n' "${CLACTION_SNAPSHOT_INCLUDE:-}"
} > "$work/state.env"
unset shared_workspace checkout_head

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
# No apostrophes in these notes: macOS bash 3.2 misreads one in a heredoc inside $(...).
if [[ "$snapshot_on" == true ]]; then
  note=$(cat <<'NOTE'
## Saving work (Claction runner)

This session runs on a temporary GitHub Actions runner. When the user goes quiet for a while the
runner is released, and their next message resumes the session on a fresh one. Claction then puts
the repository back as you left it: the branch and HEAD, local commits, staged and unstaged
changes, untracked files, stashes, and a merge, rebase or cherry-pick in progress. Your home folder
comes back too.

What does not come back: files git ignores (dependencies, build output) are rebuilt by the setup
steps from the commit this session started on, so after a resume reinstall dependencies if you
changed them; and running processes, such as dev servers, need restarting. A saved workspace can
also be lost (the cache can evict it), so push work worth keeping as usual. Do not commit
work-in-progress just to save it.
NOTE
  )
else
  note=$(cat <<'NOTE'
## Saving work (Claction runner)

This session runs on a temporary GitHub Actions runner. When the user goes quiet for a while the
runner is released, and their next message resumes the session on a fresh one: anything not
pushed to GitHub is gone. So at the end of every turn in which you changed files, commit and push
your branch (`git push -u origin HEAD`), even when the work is not finished.
NOTE
  )
fi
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

After opening a preview, run `claction-preview watch` as a background task. It exits, telling
you what happened, when a viewer could not use the preview: the app was not answering, it
returned a server error, or Claction refused someone without access to the repository. When it
does, fix what you can (start the app again), tell the user, and start the watch again.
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
  printf '#!/usr/bin/env bash\n%q suspend || true\n' "$preview_dir/bin/claction-preview" > "$hooks_dir/post-session"
  chmod 755 "$hooks_dir/post-session"
fi
unset preview_token earlier_previews
# Hooks (the post-session preview hook, the snapshot command hook), if any were written.
if [[ -n "$(ls -A "$hooks_dir" 2>/dev/null)" ]]; then runner_extra+=(--hooks-dir "$hooks_dir"); fi

# Pause the session cleanly before GitHub kills the job at its timeout-minutes: a killed runner
# skips the post-session hook and its session is re-queued as lost. The runner's worker process
# started with the job, so its age is how long the job has run. 10 minutes covers a turn ending,
# the hook (60 s), the release-time push (30 s) and a poll.
if [[ "${CLACTION_JOB_TIMEOUT_MIN:-}" =~ ^[0-9]+$ ]]; then
  job_age=$(ps -o etimes= -p "$PPID" 2>/dev/null | tr -d ' ' || true)
  [[ "$job_age" =~ ^[0-9]+$ ]] || job_age=0
  # Ten minutes: the save step and its upload run after the runner exits, inside the job's time.
  retire_at=$(( $(date +%s) - job_age + CLACTION_JOB_TIMEOUT_MIN * 60 - 10 * 60 ))
  (( retire_at < $(date +%s) + 120 )) && retire_at=$(( $(date +%s) + 120 ))
  runner_extra+=(--retire-at "$retire_at")
  log "pausing the session by $(date -u -d "@$retire_at" +%H:%M:%SZ 2>/dev/null || echo "$retire_at"), before the job's ${CLACTION_JOB_TIMEOUT_MIN}-minute timeout"
fi

# The hold file: the runner doesn't release an idle session while it changed in the last 180 s.
# The preview proxy touches it while someone is using a preview, and the keeper below while
# Claude asked to stay (claction-keep-awake).
hold_file="${preview_dir:+$preview_dir/hold}"
hold_file="${hold_file:-$work/hold}"
hold_on=false
[[ -n "${preview_dir:-}" ]] && hold_on=true

# Keep awake (keep-awake.sh): `claction-keep-awake <minutes>`, on PATH for the session, keeps it
# on this runner that long even if the user goes quiet, up to CLACTION_KEEP_MAX_MIN (0: off).
keep_max="${CLACTION_KEEP_MAX_MIN:-60}"
[[ "$keep_max" =~ ^[0-9]+$ ]] || { log "keep-awake-max-minutes must be a whole number of minutes (got '$keep_max')"; exit 1; }
keep_file=""
if (( keep_max > 0 )); then
  hold_on=true
  keep_file="$work/keep-until"
  rm -f "$keep_file"
  # When this runner stops whatever the hold file says: the session cap, or the pause before
  # the job's timeout, whichever comes first.
  ends_at="${retire_at:-}"
  if [[ "${CLACTION_MAX_MIN:-10}" =~ ^[0-9]+$ ]]; then
    cap_at=$(( $(date +%s) + ${CLACTION_MAX_MIN:-10} * 60 ))
    if [[ -z "$ends_at" ]] || (( cap_at < ends_at )); then ends_at="$cap_at"; fi
  fi
  keep_bin="$work/bin"
  mkdir -p "$keep_bin"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'export CLACTION_KEEP_FILE=%q CLACTION_HOLD_FILE=%q CLACTION_KEEP_MAX_MIN=%q CLACTION_IDLE_MIN=%q CLACTION_RUNNER_ENDS_AT=%q\n' \
      "$keep_file" "$hold_file" "$keep_max" "${CLACTION_IDLE_MIN:-2}" "$ends_at"
    printf 'exec bash %q "$@"\n' "$action_dir/keep-awake.sh"
  } > "$keep_bin/claction-keep-awake"
  chmod 755 "$keep_bin/claction-keep-awake"
  export PATH="$keep_bin:$PATH"
  note=$(cat <<NOTE
## Staying on the runner (Claction keep-awake)

After ${CLACTION_IDLE_MIN:-2} minutes without a message from the user, this session is released
from its runner, and their next message resumes it on a new one. Background tasks you started
with the Bash tool hold it while they run; other processes (nohup, a dev server started inside
a command) do not, and stop when it is released.

If the user wants the session to stay longer (they will be back later, a long job must keep
running, someone is about to look at a preview), run \`claction-keep-awake <minutes>\`, up to
$keep_max minutes from now. \`claction-keep-awake\` says what is in force; \`claction-keep-awake off\`
undoes it. Only do this when the user asks or clearly needs it: a kept runner costs them
GitHub Actions minutes.
NOTE
  )
  add_note "$note"
  unset note
fi
if [[ "$hold_on" == true ]]; then runner_extra+=(--hold-idle-file "$hold_file"); fi

log "starting runner (HOME=$HOME)"
# The save step only saves for a job that got this far: the session was claimed and is about to start here.
: > "$work/started"
# The keeper runs beside the runner and stops when it does. This script's PID is the runner's
# after the exec. env -i: nothing of the job's environment rides along in a long-lived process.
if [[ -n "$keep_file" ]]; then
  env -i PATH="/usr/bin:/bin:/usr/sbin:/sbin" CLACTION_KEEP_FILE="$keep_file" CLACTION_HOLD_FILE="$hold_file" \
    ${CLACTION_KEEP_POLL_SEC:+CLACTION_KEEP_POLL_SEC="$CLACTION_KEEP_POLL_SEC"} \
    "$BASH" "$action_dir/keep-awake.sh" keeper "$$" </dev/null >/dev/null 2>&1 &
  disown
fi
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
