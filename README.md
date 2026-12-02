# Claction session action

Runs a [Claude Code](https://code.claude.com) self-hosted session on a GitHub Actions runner, when
[Claction](https://claction.dev) dispatches your repository's runner workflow.

Claction watches your Claude Code self-hosted environment. When someone starts a session, it
dispatches `.github/workflows/claction.yml` in that repository with a work order ID. This action
installs Claude Code, proves which run it is with a GitHub OIDC token to get the session's work
order, and runs the session on the runner. Your code and conversation go between the runner and
Anthropic, never through Claction. No secrets are stored in your repository.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/how-it-works-dark.svg">
  <img alt="How it works: start a session in Claude Code; Claction dispatches claction.yml; your runner starts with your toolchain and caches; Claude edits, tests and pushes a branch." src="assets/how-it-works-light.svg">
</picture>

## Usage

Claction's onboarding opens a pull request with this workflow; you can also add it yourself:

```yaml
name: claction
run-name: claction ${{ inputs.order_id }}

on:
  workflow_dispatch:
    inputs:
      order_id:
        description: Claction work order ID
        required: true
        type: string

permissions:
  id-token: write # GitHub OIDC token, traded for the session's work order
  contents: read

jobs:
  session:
    runs-on: ubuntu-latest
    timeout-minutes: 80
    steps:
      # Your usual CI setup (toolchains, dependencies, private packages) goes here.
      - uses: actions/checkout@v4
        with:
          persist-credentials: false

      - uses: corydolphin/claction-setup@v1
        with:
          order-id: ${{ inputs.order_id }}
```

## Inputs

| Input | Default | |
|---|---|---|
| `order-id` | (required) | The work order ID Claction dispatched (`inputs.order_id`). |
| `api-url` | `https://claction.dev` | Claction's API. |
| `claude-code-version` | pinned | Claude Code version to install from npm. |
| `idle-minutes` | `15` | Release the session after this long without user input; the next message resumes it. |
| `max-minutes` | `60` | Hard cap on one session's run on this runner. Keep `timeout-minutes` above it. |
| `job-timeout-minutes` | `80` | The job's `timeout-minutes`: the session is paused cleanly 6 minutes before it. Keep them equal. |
| `startup-minutes` | `5` | Release a session that gets no message this soon after starting (opening a paused session wakes it). |
| `share-checkout` | `true` | The session works in the job's checkout, with whatever earlier steps installed there (`node_modules`, virtualenvs, builds). `false`: a fresh clone. |

## Notes

- The job needs `permissions: id-token: write`. The work order is handed out once, only to the run
  Claction dispatched, and never appears in workflow inputs or logs.
- Claude's git access goes through Anthropic-managed git, using the session creator's GitHub
  account; commits are authored as Claude and signed by Anthropic. CI tokens are cleared before
  the session starts, and a job token left in the checkout's git config is removed.
- The session works in the job's checkout (`share-checkout`): the runner fetches the session's
  branch into it, so dependencies installed by earlier steps are already there.
- Runners are released when the user goes idle, so Claude is told to commit and push its branch
  at the end of every turn; unpushed work doesn't survive a release.
- If the job is cancelled, the session is parked, not lost: the user's next message resumes it on a
  new run.

## Previews

When Claude starts a web app in the session (a dev server, Storybook, docs), it can run
`claction-preview open <port>` to get an HTTPS link for you. Anyone who can read the repository on
GitHub can open it after signing in with GitHub. The link goes through a Cloudflare Tunnel that
Claction creates for this job and deletes when the job ends; on the runner, a small proxy accepts
only requests Claction signed for this job, for ports Claude opened. Nothing is exposed until
Claude opens a port.

## Security model

The session runs as the job: same machine, same user. The action clears the job's tokens
(`ACTIONS_ID_TOKEN_REQUEST_*`, `ACTIONS_RUNTIME_TOKEN`, `GITHUB_TOKEN`) and replaces its own process
with the runner, so no process left in the step still carries them. That stops accidental leaks; it
is not a sandbox. GitHub-hosted runners give jobs passwordless `sudo`, so a session can do anything
the job could. Treat this workflow like any workflow that runs a teammate's code:

- Give it only the permissions shown above (`id-token: write`, `contents: read`). Don't add
  repository or environment secrets to this job that you wouldn't hand to the session.
- Put setup steps that need secrets (private registries, for example) before this action, and
  prefer short-lived credentials there.

## License

MIT, see [LICENSE](LICENSE).
