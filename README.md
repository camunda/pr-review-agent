# pr-review-agent

A reusable GitHub Actions workflow for AI pull-request review.

A Claude agent reviews each PR with read-only access and writes a verdict
(`AUTO_APPROVE` / `NEEDS_HUMAN`) along with findings. A separate job with no AI then
applies team-defined escalation rules and posts the review as inline comments plus a
summary. When the team enables live mode, that job can also approve the PR.

## Quick start

1. Add a team config to your repo: `.github/pr-review-agent/<name>.yml`. Start from
   [`examples/config/my-team.yml`](examples/config/my-team.yml); all keys are in the
   [configuration reference](docs/configuration.md).
2. Add the caller workflow to your repo:

   ```yaml
   # .github/workflows/ai-pr-review.yml
   on:
     pull_request:
       types: [opened, synchronize, reopened, ready_for_review, labeled]
   concurrency:
     # Other labels get their own group, so they never cancel a running review.
     group: >-
       ${{ github.event.action == 'labeled' && github.event.label.name != 'ai-review'
           && format('ai-pr-review-ignored-{0}', github.run_id)
           || format('ai-pr-review-{0}-{1}', github.workflow, github.event.pull_request.number) }}
     cancel-in-progress: true
   permissions: {}
   jobs:
     review:
       if: github.event.action != 'labeled' || github.event.label.name == 'ai-review'
       permissions: { contents: read, pull-requests: write, checks: read, statuses: read, id-token: write }
       uses: camunda/pr-review-agent/.github/workflows/pr-review.yml@<commit-sha> # vX.Y.Z
       with:
         config: <name>
         vault_auth_method: jwt
       secrets:
         VAULT_ADDR: ${{ secrets.VAULT_ADDR }}
         VAULT_JWT_PATH: ${{ secrets.VAULT_JWT_PATH }}
         VAULT_JWT_ROLE: ${{ secrets.VAULT_JWT_ROLE }}
         VAULT_JWT_AUDIENCE: ${{ secrets.VAULT_JWT_AUDIENCE }}
   ```

   The full example is in [`examples/caller-workflow.yml`](examples/caller-workflow.yml).
   For a repository shared by several teams, see
   [`examples/monorepo-caller.yml`](examples/monorepo-caller.yml).
3. Merge. Reviews start once the config is on the default branch.

## Local review

A developer can run the same review on local changes before they open a PR. A
launcher in the calling repository (for example a Claude Code skill) runs
`scripts/local-bootstrap.sh` from the root of a checkout:

```bash
bash scripts/local-bootstrap.sh [--agent-dir PATH] [--ref REF] [--config NAME] \
  [--base BRANCH] [--description FILE] [--model MODEL]
```

The bootstrap reads the caller workflow on the default branch and runs
`scripts/local-review.sh` from the commit it pins, so the local review changes with
every pin bump. A launcher that already chose, checked and downloaded the commit (as
Hub's skill does) starts that commit's bootstrap with `LOCAL_REVIEW_LOGIC_LABEL` set
to the header text; the bootstrap then runs the logic it came with and skips its own
pin lookup and download. The review runs in a separate, isolated `claude -p` session
with the same prompt, rubric, skills and gate as CI. It posts nothing. It needs
`bash`, `git`, `gh` (logged in), `jq`, `yq` v4, `perl` and a Claude Code that has
`--restricted`.

Exit codes (interface API 1): 0 review printed, 1 failed, 2 bad usage, 10 several
configs (stdout lists `config=<name> workflow=<file>`; pick one with `--config`),
11 no caller workflow, 12 the pinned release has no local review, 13 the pinned
commit is not on `main`, 14 no git repository with a GitHub remote `origin`.

| | CI | Local |
| --- | --- | --- |
| Diff | PR merge ref | merge-base with the base branch to the working tree, uncommitted and untracked (not ignored) files included; the header names their number |
| Pin and policy | merge ref / base tip | tip of `<base>` in the repository that `gh` selects (also when `origin` is a fork); kept in `refs/local-review/` |
| PR description | yes | from the open PR of the branch in this repository (forks ignored), else the draft from `--description`, else none; the status line then says the description was not checked |
| Settings | the action's, plus the repository's project settings | none: `--restricted` loads no user, project or local settings file; only the model is taken from the user settings |
| Tools | `gh pr view/diff`, Read, Grep, Glob, Edit | Read, Grep, Glob, Edit |
| Model | `agent.model`, else the action default | `--model`, `agent.model`, the developer's Claude settings, the CLI default (a warning when it can differ) |
| Dedup, masking, posting | yes | no |
| Shadow mode | from the config | always on |
| Time limit | `agent.timeout_minutes` for the job | `agent.timeout_minutes` for the agent |
| Parallel runs | one job per PR | one run per checkout (a lock in the git directory) |
| Credentials | Vault-wrapped key | the developer's own Claude login and cost |

### Questions about the local review

**What leaves the machine?** The same as in any Claude Code session: the prompt,
rubric and skills, the diff (with uncommitted and untracked files that git does not
ignore), the PR description, and every file the agent reads, go to the model through
the developer's own Claude login. GitHub gets only read calls through `gh`. Nothing is
posted.

**What does a run cost, and how long does it take?** In our Hub tests with Opus, one
run took one to two minutes and cost $0.30 to $0.70 (list price). The developer's
Claude subscription or API key pays for it.

**Where is the downloaded code, and who cleans it up?** In
`${XDG_CACHE_HOME:-~/.cache}/pr-review-agent/<sha>`, one folder per commit. Nothing
removes old folders; `rm -rf ~/.cache/pr-review-agent` is always safe.

**Why is the pin read from the default branch?** That is the pin every PR gets
once it is up to date with the base branch. On a branch that bumps the pin, CI uses
the new pin but the local review does not; run it with `--ref <new sha>` there.

**Why `--restricted`?** The reviewed branch controls its own `.claude/settings.json`.
Restricted mode ignores it, so it cannot allow more writes, add hooks or set an
`apiKeyHelper`. It also keeps the file tools inside the repository and refuses writes
to settings and git files. Authentication that only lives in the user settings (for
example `env` or `apiKeyHelper`) does not apply either.

## Repository layout

| Path | Contents |
| --- | --- |
| `.github/workflows/pr-review.yml` | The reusable workflow (`workflow_call`) |
| `scripts/` | Bash scripts the workflow runs, plus tests in `scripts/__tests__/` |
| `prompts/review-prompt.md` | The agent prompt (generic, with placeholders for each repo) |
| `prompts/rubric-default.md` | Default rubric for teams without their own |
| `docs/` | [Configuration](docs/configuration.md), [security model](docs/security-model.md) |
| `examples/` | Caller workflows and a team config |

### Scripts

| Script | Job | Purpose |
| --- | --- | --- |
| `load-config.sh` | config | Reads `.github/pr-review-agent/<name>.yml` from the calling repo's default branch, validates it, and applies defaults and built-in escalation rules |
| `should-review.sh` | config | Trigger filter: drafts, forks, skipped authors, label events, bot actors not in `agent.allowed_bots` |
| `load-policy.sh` | review | Copies the rubric and skills into `.policy/` from this repo or the PR base commit (default branch if missing there) |
| `render-prompt.sh` | review | Fills in the prompt placeholders |
| `ai-review-dedup-findings.sh` | review | LLM pass that drops findings already raised in earlier rounds (fail-open) |
| `ai-review-mask-session.sh` | review | Removes secrets from the agent transcript, verdict and dedup files before upload |
| `ai-review-api-error.sh` | review | When the agent's API call failed, writes its status code and error type with a fixed hint (for example "check the key in Vault") to the job log and summary |
| `gate.sh` | decide | Deterministic escalation from the changed-file list |
| `ai-review-compute-verdict.sh` | decide | Combines the agent verdict, gate result and confidence floor, and builds the review payloads |
| `ai-review-build-body.sh` | decide | Puts the review body together: checklist, findings that are not shown inline, already-raised findings, details, footer, marker |
| `ai-review-post-summary.sh` | decide | Posts a single COMMENT review (summary + inline comments, with a 422 fallback) |
| `ai-review-approve.sh` / `ai-review-post-inline.sh` | decide | Live-mode approval after required checks pass |
| `local-bootstrap.sh` / `local-review.sh` | local | Local review: finds the pin, gets that commit and runs the review on local changes (see [Local review](#local-review)) |
| `local-context.sh` | local | Writes the local diff, the changed-file list and the PR facts for a local review |
| `local-fetch.sh` | local | Sourced by the two scripts above: fetches a branch, with an HTTPS fallback through the `gh` login |

## Development

```bash
npm test     # node --test; needs bash, jq, yq (v4), perl, git
npm run lint # shellcheck + actionlint
```

## Releasing

Releases are automated with [release-please](https://github.com/googleapis/release-please).
The conventions for commits, PR titles and breaking changes are in [`AGENTS.md`](AGENTS.md).

1. PRs are squash-merged. The PR title must be a Conventional Commit: `fix:` → patch,
   `feat:` → minor, `!` → major. `refactor`, `docs`, `test`, `ci` and `chore` do not
   create a release.
2. After each merge to `main`, release-please updates one open release PR with the next
   version and the `CHANGELOG.md` entry.
3. A maintainer merges the release PR when a release is wanted. release-please then creates
   the tag `vX.Y.Z` and a GitHub release. A major release has a **⚠ BREAKING CHANGES**
   section with the migration notes from the PR descriptions.

`main` only accepts squash-merged PRs, and these checks are required: `Script tests`,
`Lint`, `Conventional PR title` and `Breaking change marked consistently`. Releases are
immutable: once published, a release and its tag cannot change.

### How to publish a release

1. Open the release PR. It is the open PR titled `chore(main): release X.Y.Z`
   ([search](https://github.com/camunda/pr-review-agent/pulls?q=is%3Apr+is%3Aopen+%22chore%28main%29%3A+release%22)).
   release-please creates and updates it; you never open it yourself.
2. Read the version and the `CHANGELOG.md` diff. For a major version, check that the
   **⚠ BREAKING CHANGES** section tells callers what to change. If a PR was merged with
   the wrong type (for example `feat:` instead of `feat!:`), edit the description of that
   merged PR and add a `BEGIN_COMMIT_OVERRIDE` … `END_COMMIT_OVERRIDE` block with the
   corrected commit message. release-please uses it on its next run (see
   [How can I fix release notes?](https://github.com/googleapis/release-please#how-can-i-fix-release-notes)).
   Do not edit the release PR itself.
3. Click **Approve workflows to run** on the release PR. GitHub does not start CI on its
   own for PRs opened by `GITHUB_TOKEN`. Wait until the required checks pass.
4. Squash-merge the release PR. release-please creates the tag and the GitHub release a
   few seconds later (see the `release-please` workflow run on `main`).
5. Check the [release page](https://github.com/camunda/pr-review-agent/releases). Callers
   get a Renovate PR for the new version.

There is no floating major tag. Callers pin the commit SHA of a release tag and keep the
version as a comment, so Renovate can tell major, minor and patch updates apart:

```yaml
uses: camunda/pr-review-agent/.github/workflows/pr-review.yml@<commit-sha> # vX.Y.Z
```

We recommend [`infra-renovate-config`](https://github.com/camunda/infra-renovate-config) for
callers. It does not auto-merge major updates.
