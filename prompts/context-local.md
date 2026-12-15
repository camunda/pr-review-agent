## Step 1 — Gather the local changes

There is no pull request yet. "PR #__PR_NUMBER__" means the developer's local
changes against the base branch: committed, staged, unstaged and untracked.

Read these two files:

- `ai-review/local-pr.json` — the fields `gh pr view` would give (`title`,
  `body`, `author`, `labels`, `additions`, `deletions`, `changedFiles`,
  `baseRefOid`, `headRefOid`), plus `branch`, `commits` (the commit subjects
  since the base), `dirty` (true when there are uncommitted changes) and
  `hasPullRequest`.
- `ai-review/local.diff` — the full diff against the base.

Wherever a later step says `gh pr view` or `gh pr diff`, use these two files
instead. Do not try to run `gh` or `git`. The lines that are valid for
`inline_findings[]` are the lines shown in `ai-review/local.diff`.

When `hasPullRequest` is true, `body` is the PR description, also when it is
empty: check it as you would in CI.
When `hasPullRequest` is false, there is no PR and no title yet:
If `body` is not empty, it is the developer's draft PR description: check it as
you would check a PR description. If `body` is empty, a rubric criterion that
needs the description (for example "the author confirmed manual testing") is
not a finding and not a blocker. Mention it once in `reason` as "confirm in the
PR description".

Read each changed file in full to understand what was there before and what the change means in context.
