# pr-review-agent local review (phase 1)

Runs the pr-review-agent review on your local changes before you open a PR, and
prints the summary the bot would post. Phase 1: try it out, not distributed.
There is no marketplace entry yet.

## Prerequisites

`gh` (logged in), `jq`, `yq` v4, `perl`, `git`, Claude Code 2.1.346 or later.

## Use it

In the repository you want to review (for example camunda-hub), on your branch:

```bash
claude --plugin-dir ~/IdeaProjects/pr-review-agent/plugin
```

Then, in Claude Code:

```text
/pr-review-agent:local-review --agent-dir ~/IdeaProjects/pr-review-agent
```

`--agent-dir` uses your pr-review-agent checkout as the review logic. Use it while
the logic is unreleased: without it, the review uses the commit the repository's
caller workflow pins, and that pin must be a release that contains
`scripts/local-review.sh`.

Options: `--agent-dir PATH`, `--ref REF` (a pr-review-agent branch, tag or SHA,
not checked against main), `--config NAME` (when the repository has several
configs), `--base BRANCH` (when there is no PR yet and the base is not the default
branch), `--description FILE` (a draft PR description), `--model MODEL` (wins
over the config's `agent.model`).

The script also runs without Claude Code: `bash plugin/scripts/bootstrap.sh …`.

## What differs from CI

| | CI | Local |
|---|---|---|
| Diff | PR merge ref | merge-base with the base branch → working tree (incl. uncommitted and untracked) |
| Pin and policy | merge ref / base tip | `origin/<base>` tip |
| PR description | yes | from the open PR if one exists, else `--description`, else none |
| Tools | `gh pr view/diff`, Read, Grep, Glob, Edit | Read, Grep, Glob, Edit |
| Settings | the action's, plus the repo's project settings | project settings only; no hooks, no MCP servers, only the tools Read, Grep, Glob, Edit, Write |
| Dedup, masking, posting | yes | no |
| Shadow mode | from config | always on |
| Model | `agent.model`, else the action's default | `--model`, else `agent.model`, else `model` from your `~/.claude/settings.json`, else the CLI default (the header warns when it may differ from CI) |
| Credentials | Vault-wrapped key | your own Claude login, at your cost |

Output files stay in `ai-review/` (`body.md`, `verdict.json`, and the agent's
session `transcript.jsonl` for debugging). The script adds `/ai-review/` and
`/.policy/` to `.git/info/exclude` and leaves those lines there. It refuses to run
when an `ai-review/` or `.policy/` exists that it did not create.
