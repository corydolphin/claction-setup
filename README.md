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
      base_sha:
        description: The commit this session starts from (set on resumes when Claction can't create a session branch)
        required: false
        default: ""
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
          ref: ${{ inputs.base_sha || github.sha }}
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
| `keep-awake-max-minutes` | `60` | The longest a session may ask to stay on its runner while you're quiet: Claude runs `claction-keep-awake <minutes>` when you ask it to keep the session. Never past `max-minutes`. `0` turns it off. See [keeping a session awake](../../docs/how-this-works.md#when-a-session-pauses-and-keeping-it-awake). |
| `job-timeout-minutes` | `80` | The job's `timeout-minutes`: the session is paused cleanly 10 minutes before it, so the snapshot has time to save. Keep them equal. |
| `startup-minutes` | `5` | Release a session that gets no message this soon after starting (opening a paused session wakes it). |
| `share-checkout` | `true` | The session works in the job's checkout, with whatever earlier steps installed there (`node_modules`, virtualenvs, builds). `false`: a fresh clone (and no snapshots). |
| `storage` | `actions-cache` | Where the session's workspace is saved between runs: `actions-cache` (also covers Depot), `runs-on` (Magic Cache), `blacksmith` (sticky disk per session), `folder`, or `off`. See [Session snapshots](#session-snapshots). |
| `snapshot-max-mb` | `4096` | Largest snapshot to keep (what the session changed, plus its home folder). A bigger one is not saved. |
| `snapshot-exclude` | | Paths or patterns, one per line or comma-separated, to leave out of a snapshot: large untracked files, home-folder paths. |
| `snapshot-include` | | Files git ignores to keep anyway, as paths or globs (`.env`, `**/*.db`). Other ignored files are rebuilt by your setup steps. |
| `snapshot-folder` | | With `storage: folder`: a folder on the runner that outlives the job. Each session gets a subfolder. |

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

## Session branches

Every run of one session starts from the same commit. When a session first starts, Claction's GitHub
App creates the branch `claction/session/<session id>` at the default branch's head, records that
commit with the session, and dispatches this workflow on the branch. Every resume dispatches on the
same branch, so the run's ref and SHA, the checkout, the lockfile, the cache keys and your CI setup
steps are the same each time. Sessions almost always start from the default branch.

- Before a resume Claction checks the branch still points at the recorded commit. If someone pushed
  to it, the session is refused with a message saying so: a saved workspace is a delta on that
  commit and is never applied to another one. A deleted branch is recreated at the recorded commit.
- The branch is deleted when no run has resumed the session for 30 days, when the session's first
  dispatch fails, and when the environment is disconnected.
- The workflow file has to exist on the default branch, as before.
- **Keep CI off session branches.** They are real branches. If other workflows run on every push, add
  `branches-ignore: ['claction/session/**']` to their `push` trigger:

  ```yaml
  on:
    push:
      branches-ignore: ['claction/session/**']
  ```

- **Low-permission mode.** Creating the branch needs the App's *Contents: write*. An installation
  without it still works: Claction dispatches on the default branch (Actions permission only) and passes
  the session's commit as the `base_sha` input on each resume, which the checkout step above uses
  (`ref: ${{ inputs.base_sha || github.sha }}`). The checkout, lockfile and caches are still the same
  each time, but the workflow file is the default branch's current one. A workflow without the
  `base_sha` input still runs the session, without snapshots.

## Session snapshots

When a session pauses, what it changed on top of its pinned commit is saved; when it resumes on a fresh
runner, it comes back before Claude starts: the branch and HEAD, local commits, staged and unstaged
changes, untracked files, stashes, a merge or rebase in progress, Git LFS files, submodules' work and the
session's home folder. Files git ignores are rebuilt by your setup steps from the same commit; list any
you need kept in `snapshot-include`.

A snapshot is a git delta (a `git bundle` of the new objects, plus a few small tars), usually kilobytes
to megabytes. [How this works](../../docs/how-this-works.md#session-snapshots-your-work-survives-a-pause)
explains what is saved, the edge cases and the tests that cover each, and the safety rules.

| `storage` | Where it lives | Needs |
|---|---|---|
| `actions-cache` | The Actions cache (GitHub's, or Depot's, which serves the same API), key `claction-snapshot-<session>-<run>-<attempt>` | Nothing. GitHub evicts after 7 days unused. |
| `runs-on` | RunsOn Magic Cache (S3), through the same cache API | The `extras=s3-cache` runner label. The action adds `runs-on/action` itself. |
| `blacksmith` | A [Blacksmith sticky disk](https://docs.blacksmith.sh/blacksmith-caching/stickydisk) per session, mounted inside the action once the session is known | Blacksmith runners. |
| `folder` | `snapshot-folder/<session>` | A self-hosted runner whose folder survives between jobs. |
| `off` | Nowhere | |

A snapshot is not encrypted: it is readable by whoever can read that storage. Think before listing
secrets in `snapshot-include`. Snapshots need `git` and `tar` on the runner, and `git-lfs` for
repositories that use LFS. With snapshots on, the runner withholds its built-in `gh` from the session
(it does so for any command hook).

## Previews

When Claude starts a web app in the session (a dev server, Storybook, docs), it can run
`claction-preview open <port>` to get an HTTPS link for you. Anyone who can read the repository on
GitHub can open it after signing in with GitHub (on a public repository, anyone with write access).
The link goes through a Cloudflare Tunnel that Claction creates for this job and deletes when the job
ends; on the runner, a small proxy accepts only requests Claction signed for this job, for ports
Claude opened. Nothing is exposed until Claude opens a port.

If someone opens the link and it doesn't work (the app stopped, it returned a server error, or
Claction turned them away because they can't access the repository), Claude hears about it:
it runs `claction-preview watch` in the background, which ends with what happened, and Claude tells
you and restarts the app. Only the path is recorded, never the query string.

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
