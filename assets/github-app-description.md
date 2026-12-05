<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/corydolphin/claction-setup/v2.0.1/assets/banner-dark.svg">
  <img alt="claction.dev: Claude Code sessions on your own GitHub Actions runners" src="https://raw.githubusercontent.com/corydolphin/claction-setup/v2.0.1/assets/banner-light.svg">
</picture>

**Run Claude Code sessions on your own GitHub Actions runners.** Start a session in Claude Code and it runs as a job in your repository, with everything your CI already sets up: toolchains, caches, private packages and services.

### How it works

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/corydolphin/claction-setup/v2.0.1/assets/how-it-works-dark.svg">
  <img alt="Start a session in Claude Code; Claction dispatches claction.yml; your runner starts with your toolchain and caches; Claude edits, tests and pushes a branch." src="https://raw.githubusercontent.com/corydolphin/claction-setup/v2.0.1/assets/how-it-works-light.svg">
</picture>

### Why your own runners

- **Nothing new to maintain.** Sessions start from your workflow, so Claude works in the same environment as your CI. No separate sandbox image to keep in sync.
- **Warm from the start.** Your Actions caches and setup steps apply, so Claude isn't reinstalling dependencies every session.
- **Your infrastructure.** GitHub-hosted or self-hosted runners, billed as your usual Actions minutes.

### What this app can access

| Permission | Why |
|---|---|
| **Actions:** read and write | Start `claction.yml` when a session needs a runner |
| **Contents:** read and write | Create one branch per session, `claction/session/<id>`, so every run of the session starts from the same commit; it is deleted after 30 days without a run |
| **Members:** read | In an organization, check who is an owner or member, so only they can connect it and members see only repositories they can read |
| **Metadata:** read | Required by GitHub for every app |

Claction uses Contents only for those session branches, with a token limited to that one repository. It doesn't read or copy your files: Claude's own git access goes through Anthropic, as the person who started the session. The runner proves which run it is with GitHub's OIDC token, so no secrets are stored in your repository.

### Get started

1. **Install** this app on the repositories Claude should work in.
2. **Connect** your Claude Code self-hosted environment at [claction.dev](https://claction.dev).
3. **Add** `.github/workflows/claction.yml`. claction.dev gives you a prompt that has Claude Code write it for you, carrying over your CI setup.

[claction.dev](https://claction.dev) · [Setup action](https://github.com/corydolphin/claction-setup) (MIT)
