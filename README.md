# Claction session action

Runs a [Claude Code](https://code.claude.com) self-hosted session on a GitHub Actions runner, when
[Claction](https://claction.dev) dispatches your repository's runner workflow.

Claction watches your Claude Code self-hosted environment. When someone starts a session, it
dispatches `.github/workflows/claction.yml` in that repository with a work order ID and its own
address. This action
installs Claude Code, proves which run it is with a GitHub OIDC token to get the session's work
order, and runs the session on the runner. Your code and conversation go between the runner and
Anthropic, never through Claction. It needs no secrets stored in your repository.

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
      claction_origin:
        description: The Claction that dispatched this run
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

      - uses: corydolphin/claction-setup@v3
        with:
          order-id: ${{ inputs.order_id }}
          claction-origin: ${{ inputs.claction_origin }}
```

## Inputs

`order-id` and `claction-origin` are required, and both come from the dispatch. Every other input is described, with its default, in
[action.yml](action.yml): how long a session stays on a runner (`idle-minutes`, `max-minutes`,
`keep-awake-max-minutes`), what Claude may do about its own session (`session-control`), and where
and what a snapshot saves (`storage`, `snapshot-*`).

## Notes

- The job needs `permissions: id-token: write`. The work order is handed out once, only to the run
  Claction dispatched, and never appears in workflow inputs or logs.
- Claude's git access goes through Anthropic-managed git, using the session creator's GitHub
  account; commits are authored as Claude and signed by Anthropic. CI tokens are cleared before
  the session starts, and a job token left in the checkout's git config is removed.
- The session works in the job's checkout (`share-checkout`): the runner fetches the session's
  branch into it, so dependencies installed by earlier steps are already there. Other repositories
  of a session are cloned by the runner and saved in snapshots too, but start with nothing installed.
- A repository's own hooks folder, set with `git config core.hooksPath <folder>` in an earlier step,
  is linked into `.git/hooks`, so its hooks run after the runner's (which add the Co-authored-by
  trailer and run only `.git/hooks`).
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

- **The App needs *Contents: read and write*.** That is what creates and deletes the branch. An
  installation without it can't run sessions: the session is refused with a message asking an owner
  to approve the permission in the App's installation settings.

## Session snapshots

When a session pauses, what it changed on top of its base commit is saved; when it resumes on a fresh
runner, it comes back before Claude starts: the branch and HEAD, local commits, staged and unstaged
changes, untracked files, stashes, a merge or rebase in progress, Git LFS files, submodules' work and the
session's home folder. Files git ignores are rebuilt by your setup steps from the same commit; list any
you need kept in `snapshot-include`.

A snapshot is a git delta (a `git bundle` of the new objects, plus a few small tars), usually kilobytes
to megabytes. [How this works](../../docs/how-this-works.md#session-snapshots-your-work-survives-a-pause)
explains what is saved and the safety rules; [GitHub Actions backend](../../specs/backends/github-actions.md#4-the-snapshot)
has the edge cases and the tests that cover each.

<!-- TODO: specs/security-model.md, "The save step": say which OIDC subject a session's job has
(repo:OWNER/REPO:ref:refs/heads/claction/session/ID), and that a cloud role should trust one
named branch, or a workflow at a named ref (job_workflow_ref with its @refs/heads/...), never every
ref of the repository, nor a workflow by its file name alone. -->
The `storage` input picks where snapshots are kept:

| `storage` | Where it lives | Needs |
|---|---|---|
| `actions-cache` (default) | The Actions cache (GitHub's, or Depot's, which serves the same API), key `claction-snapshot-<session>-<run>-<attempt>` | Nothing. GitHub evicts after 7 days unused. |

A snapshot is encrypted with a key only Claction's own runs of that session can get, so whoever can
read the storage reads nothing. It is plaintext on the runner while a session runs, where your
workflow's steps can read it: think before listing secrets in `snapshot-include`. Snapshots need `git` and `tar` on the runner, and `git-lfs` for
repositories that use LFS. With snapshots on, the runner withholds its built-in `gh` from the session
(it does so for any command hook).

## Previews

When Claude starts a web app in the session (a dev server, Storybook, docs), it can run
`claction-session preview open <port>` to get an HTTPS link for you. Anyone who can read the repository on
GitHub can open it after signing in with GitHub (on a public repository, anyone with write access).
The link goes through a Cloudflare Tunnel that Claction creates for this job and deletes when the job
ends; on the runner, a small proxy accepts only requests Claction signed for this job, for ports
Claude opened. Nothing is exposed until Claude opens a port.

If someone opens the link and it doesn't work (the app stopped, it returned a server error, or
Claction turned them away because they can't access the repository), Claude hears about it:
it runs `claction-session preview watch` in the background, which ends with what happened, and Claude tells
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
- A job also gets what the session's user keeps in their Claction vault, where it works in one of the
  session's repositories, even if not in this one. That is for the session: the secrets
  are not set for your setup steps, but code in those steps, or run by the session, could get at them.
- `vault-key` is the one secret meant for this action. The action clears it before Claude starts, but on a
  runner with `sudo` a session could still dig it out of the job's memory. By itself it opens nothing: the
  logins it protects come only from Claction, and only to their owner's sessions.

## Your own key for logins (optional)

Users can save a command-line tool's sign-in to their Claction vault. With a key of your own, the runner
encrypts those logins before Claction gets them, so what Claction stores can't be read without it. Someone
who manages your org's Actions secrets runs this once:

```bash
openssl rand -base64 32 | gh secret set CLACTION_VAULT_KEY --org YOUR_ORG --visibility all
```

For a personal account, or private repositories on GitHub's free plan, set it on each repository with
`--repo OWNER/REPOSITORY` instead. The Claction step passes it on (new setup pull requests include this line):

```yaml
        with:
          vault-key: ${{ secrets.CLACTION_VAULT_KEY }}
```

Without the secret, logins still work, encrypted by Claction alone. If the key is lost or replaced, users sign
in to their tools again.

## License

MIT, see [LICENSE](LICENSE).
