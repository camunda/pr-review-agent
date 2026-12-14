# Local review: run the pr-review-agent review before the PR (design)

Status: draft for review. Nothing is built.
Pilot repository: camunda/camunda-hub (config `hub`, pin `af6df3e…` = v2.1.0 today).

## Intent

A developer wants to find the findings of the review bot **before** they open a PR,
so that the bot has less to complain about on the PR. The local run must therefore
predict the CI review as closely as possible: the same prompt, rubric, review skills,
model and deterministic gate that CI uses for that repository.

When pr-review-agent changes, the local review must change with it, without a manual
step by the developer.

## Goals

- One command in Claude Code, in the developer's checkout of a calling repository
  (Hub first), on a feature branch with or without an open PR.
- The review uses the pr-review-agent code at the commit the repository's caller
  workflow pins. That is exactly the code CI runs for that repository.
- The output is the same summary as on the PR: findings (❌ ❓ 🔧 💭), the checklist of
  blockers and the predicted verdict. The developer can then ask Claude, in the same
  session, to fix findings.
- Works for every repository that calls the reusable workflow, not only Hub.

## Non-goals

- Posting anything to GitHub, approving, labelling. The local run is advisory only.
- Replacing the CI review or making it skip. CI still reviews every PR.
- Dedup against earlier review rounds (there are none before the PR).
- Measuring whether local runs reduce bot findings (possible follow-up).
- Distributing the plugin through Camunda managed settings (possible follow-up; the
  `camunda-design-system` marketplace already uses that path).

## Anti-goals (a failure even if it works)

- **A false green.** The local run says "clean" for code that CI then escalates,
  because the local run used a different prompt, rubric, skill or model. Any
  deviation from CI must be visible in the output.
- **A second prompt to maintain.** If CI and local prompts drift apart, the local run
  stops predicting CI. There is one prompt file; only the "gather context" step differs.
- **A plugin that needs frequent updates.** Review behaviour lives in the pinned code,
  not in the plugin.

## Constraints (found in the code)

- `prompts/review-prompt.md` Step 1 reads the PR with `gh pr view` / `gh pr diff`.
  Before a PR exists this does not work.
- `scripts/render-prompt.sh` writes to `$GITHUB_OUTPUT` only.
- `scripts/load-config.sh` reads the team config from the default branch through the
  GitHub API (`GH_TOKEN`, `GITHUB_REPOSITORY`, `DEFAULT_BRANCH`, `CONFIG_NAME`).
- `scripts/load-policy.sh` needs `BASE_SHA` and reads rubric and skills with
  `git show`. Locally the base is the merge-base with the default branch.
- `scripts/gate.sh` gets the changed files from the PR files API (`PR` is required).
  Locally it needs the file list (including old paths of renames) from git.
- `scripts/ai-review-compute-verdict.sh` needs `ai-review/verdict.json`, the
  `GATE_*` values and `SHADOW_MODE`; it writes `body.md` and the other parts.
- Hub pins v2.1.0. A pin from before the release that adds local review has no local
  entry point. Hub must bump its pin (Renovate does this) before Hub developers can use it.
- camunda/pr-review-agent is public: the pinned code can be downloaded without auth.
  Hub is private: reading Hub's config through the API needs the developer's `gh` login.
- Changes to `prompts/` and `scripts/` reach CI callers. The CI prompt must stay
  byte-identical after the refactor (AGENTS.md: a behaviour change is `fix`/`feat`).

## Approaches considered

| | A: Plugin from pr-review-agent (picked) | B: Skill in the Hub repo | C: CLI script only |
|---|---|---|---|
| Call | `/pr-review-agent:local-review` | `/hub-pre-review` | `bash local-review.sh` |
| Install | once, from the marketplace in this repo | none | download a script |
| Follows bot changes | yes (logic from the pin) | only the loaded parts; the skill file itself is a copy | yes |
| Other teams | at once | a copy per team | at once |
| Fix findings in session | yes | yes | no |

**Picked: A.** It works for every calling repository, follows the pin automatically,
and keeps the developer in the session to fix findings. C comes almost for free,
because the plugin calls the same script, which can also run without Claude Code
(for example from a pre-push hook). B was dropped: a copy per team drifts.

## Phasing (decided by the user)

**Phase 1 — try it locally (this plan).** No marketplace, no admin, no release step.
- The plugin folder `plugin/` lives in this repo and is loaded per session with
  `claude --plugin-dir ~/IdeaProjects/pr-review-agent/plugin` (flag checked in Claude
  Code 2.1.346). Nothing is installed or registered.
- `bootstrap.sh` gets `--agent-dir <path>`: use that local pr-review-agent checkout
  as the logic, without download and without the pin. This is the main test path,
  because the logic is not released yet and Hub still pins v2.1.0.
- The pin-download path (section 3) is built too, so phase 2 needs no logic change,
  but it only works once a release contains `local-review.sh`.
- The CI-facing changes (prompt split, `render-prompt.sh`, `gate.sh`) are made with
  their tests, so CI stays byte-identical, but they stay on a branch until the user
  decides to ship.

**Phase 2 — a real plugin (only if phase 1 convinces the user; not in this plan).**
`.claude-plugin/marketplace.json`, release-please `extra-files` for the plugin
version, the README and configuration docs, the Hub rollout (pin bump, `agent.model`,
optional `.claude/settings.json`), and maybe managed settings.

## Design

Two layers. The plugin is a thin launcher that rarely changes. The review logic is
downloaded from the commit the caller workflow pins.

```
/pr-review-agent:local-review [--config NAME] [--ref REF]
  │
  ├─ PLUGIN (marketplace in this repo)
  │    skills/local-review/SKILL.md   tells Claude to run bootstrap, then present
  │    scripts/bootstrap.sh            1. find caller + pin  2. download  3. run
  │
  └─ LOGIC (pr-review-agent@<pinned SHA>)
       scripts/local-review.sh
         load-config.sh → load-policy.sh → render-prompt.sh (local mode)
         → claude -p (fresh session) → gate.sh (local file list)
         → ai-review-compute-verdict.sh → print body.md
```

### 1. Plugin and marketplace (in this repo)

- `.claude-plugin/marketplace.json` at the repo root: marketplace `pr-review-agent`,
  one plugin `pr-review-agent` with source `./plugin`.
- `plugin/.claude-plugin/plugin.json`, `plugin/skills/local-review/SKILL.md`,
  `plugin/scripts/bootstrap.sh`.
- Install: `claude plugin marketplace add camunda/pr-review-agent` and
  `claude plugin install pr-review-agent@pr-review-agent`. A calling repository can
  also declare the marketplace and enable the plugin in its `.claude/settings.json`
  (to verify against the installed Claude Code: `extraKnownMarketplaces`,
  `enabledPlugins`). In Hub that file is under `.claude/*` and escalates by Hub's own
  rule, which is correct.

### 2. The skill (`SKILL.md`)

- Triggers on "review my changes like the bot", "local review", "pre-PR review".
- Runs `${CLAUDE_PLUGIN_ROOT}/scripts/bootstrap.sh` with the user's arguments and
  shows its output (the review body) to the user.
- Must not review the code itself in the main session: the review runs in the fresh
  `claude -p` session, so it is not biased by the session that wrote the code.
- When bootstrap reports more than one config, asks the user which one.
- After the output: offers to fix ❌ and ❓ findings. Fixing is normal Claude Code work.

### 3. `bootstrap.sh` (plugin, stable interface)

1. Find the caller: grep `.github/workflows/*.y*ml` **at `origin/<default>`** (after
   a fetch), not in the working tree, for
   `uses: camunda/pr-review-agent/.github/workflows/pr-review.yml@<40-hex or vX.Y.Z>`
   and the `config:` input of the same job. CI runs the caller from the merge ref, so a
   pin that Renovate bumped on the default branch applies to an older feature branch
   too. (Builder's call: if the branch itself changes the caller workflow, say so; CI
   escalates that change anyway.) Several matches → list them and exit with a
   code the skill handles (`--config` picks one). None → explain and exit.
2. Pick the ref: the pinned SHA, or `--ref` (a branch, tag or SHA, for testing
   unreleased pr-review-agent changes against real code). The output always names
   the ref used and says when it is not the pin.
3. Check the ref (designer's call): the SHA must be reachable from `main` or a
   release tag of camunda/pr-review-agent (`gh api repos/camunda/pr-review-agent/compare/<sha>...main`
   or the tag list). Codeload also serves commits from forks, so without this check a
   checked-out branch could make the developer run foreign code with their `gh` and
   Claude login. `--ref` skips the check only with an explicit warning in the output.
4. Download `camunda/pr-review-agent` at that ref to
   `${XDG_CACHE_HOME:-~/.cache}/pr-review-agent/<sha>` (codeload tarball; once per
   SHA; a branch ref is resolved to a SHA first and not cached by name).
5. If `scripts/local-review.sh` does not exist there: say "this repository pins
   vX.Y.Z; local review needs vA.B.C or later; bump the pin or use --ref".
6. Run `<cache>/scripts/local-review.sh` with a versioned interface
   (`LOCAL_REVIEW_API=1`, plus `CONFIG_NAME`, the repo root, the ref). A newer plugin
   must keep working with older logic that supports API 1.

### 4. `local-review.sh` (logic, at the pinned commit)

Runs from the repo root. Requires `bash`, `jq`, `yq` v4, `perl`, `git`, `gh` (logged in)
and `claude`.

1. **Repository facts.** `GITHUB_REPOSITORY` and `DEFAULT_BRANCH` from `gh repo view`.
   `GH_TOKEN` = `gh auth token`. **Base branch** (designer's call): if an open PR exists
   for the current branch (`gh pr view`), its base branch; else `--base`; else the
   default branch. `git fetch origin <base>`.
   - `BASE_SHA` for the policy = the tip of `origin/<base>`. That is what CI uses
     (`pull_request.base.sha` is the base tip, not the merge-base).
   - `DIFF_BASE` for the diff = merge-base of `origin/<base>` and `HEAD`.
2. **Config.** `load-config.sh` unchanged (reads from the default branch, like CI).
3. **Policy.** `load-policy.sh` unchanged with `BASE_SHA` from step 1. Writes
   `.policy/`. (Builder's call: refuse to run if a `.policy/` exists that a local run
   did not create, because `load-policy.sh` deletes it.)
4. **Context files.** Write the review input to `ai-review/` (cleaned first, added
   to `.git/info/exclude`):
   - `local.diff`: `git diff <DIFF_BASE>` — committed **and** uncommitted changes,
     so the developer can check before a commit. Untracked files are included
     (`git add -N` on a temporary index, or an equivalent that does not touch the
     user's index).
   - `local-pr.json`: what is known instead of `gh pr view`. If a PR exists: its
     title, description, author and labels from `gh pr view` (designer's call), so
     description-based rubric criteria can be checked. Else: branch name, commit
     subjects since `DIFF_BASE`, the author (`git config user.name`), and no title
     or description unless the user passes `--description <file>`. Always:
     additions, deletions, changed files, base and head SHA of the local diff.
   - `changed-files.txt`: new and old paths of every change (for the gate).
5. **Prompt.** `render-prompt.sh` with `REVIEW_MODE=local` and output to a file.
6. **Agent.** `claude -p "<prompt>" --model <see "Model" below>
   --allowedTools "Read,Grep,Glob,Edit(ai-review/**)" --disallowedTools "Read(//proc/**)"
   --permission-mode default --output-format json`. No Bash at all: the context is in
   files, so the agent needs neither `gh` nor `git`. Read the cost from the JSON
   result for the footer.
   - **Isolation (designer's call: CI fidelity wins).** The nested run must not load
     the developer's user settings, user CLAUDE.md, hooks, plugins or MCP servers: a
     user `permissions.allow` rule merges with `--allowedTools`, and user CLAUDE.md
     rules change the findings. Use `--setting-sources project` and
     `--strict-mcp-config` with no MCP config (both exist in Claude Code 2.1.346;
     verify `--bare` as an alternative). Project settings and the repo's CLAUDE.md
     stay, as in CI, where the agent runs in the reviewed checkout. Auth that the
     developer configured only in the user settings `env` block is then lost: the
     script says so and tells them to export it in the shell.
   - **Duration.** A review can take longer than the 10-minute limit of a Bash tool
     call. The skill runs bootstrap in the background and waits for it.
   - **Model (decided by the user).** Use `agent.model` from the config when it is
     set. When it is not set, use the developer's default model and print a warning
     in the header: "model may differ from CI: the config sets no agent.model". The
     Hub rollout sets `agent.model` in `hub.yml`, so CI and local use the same model.
7. **Gate.** `gate.sh` with a new optional `CHANGED_FILES_FILE` input that replaces
   the PR files API. Same rules, same output.
8. **Verdict and body.** `ai-review-compute-verdict.sh` with the gate values,
   `SHADOW_MODE=true` (a local run never says "approved") and the rubric. Print the
   body built by `ai-review-build-body.sh` with `FOLD_INLINE=true`, so line findings
   (`file:line`) appear in the output too, with a header line:
   `Local review · config hub · pr-review-agent <ref> (pinned | NOT the pin) · model …`.
9. **Clean up** `.policy/` and the temporary files. Keep `ai-review/verdict.json` and
   `body.md` until the next run, so the skill and the user can read them.

### 5. Prompt change (one file, two context steps)

- Move Step 1 ("Gather PR context") out of `review-prompt.md` into
  `prompts/context-pr.md` (today's text, unchanged) and `prompts/context-local.md`
  (read `ai-review/local-pr.json` and `ai-review/local.diff`; there is no PR yet).
  `review-prompt.md` gets a `__CONTEXT_STEP__` placeholder.
- `render-prompt.sh` picks the file by `REVIEW_MODE` (`pr` default, `local`) and
  writes to `$GITHUB_OUTPUT` or, when set, to `PROMPT_FILE`. In local mode
  `__PR_NUMBER__` becomes "local".
- `context-local.md` says: there is no PR description yet. Rubric criteria that need
  it (in Hub: criterion B, "the author confirmed manual testing") are a reminder in
  the output ("confirm in the PR description"), not a finding and not a blocker.
- Test: the prompt rendered in `pr` mode is byte-identical to the prompt before the
  refactor (golden file), so CI behaviour does not change.

### 6. What differs from CI (shown in the output)

| | CI | Local |
|---|---|---|
| Diff | PR merge ref | merge-base with the base branch → working tree (incl. uncommitted) |
| Pin and policy | merge ref / base tip | `origin/<base>` tip |
| PR description | yes | from the open PR if one exists, else `--description`, else none |
| Settings | the action's, plus the repo's project settings | project settings only (user settings isolated) |
| Tools | `gh pr view/diff`, Read, Grep, Glob, Edit | Read, Grep, Glob, Edit |
| Dedup, masking, posting | yes | no |
| Shadow mode | from config | always on |
| Credentials | Vault-wrapped key | the developer's own Claude login and cost |

### 7. Release and conventions

- One PR, `feat: run the review locally before a PR (Claude Code plugin)`. Not
  breaking: no input, output or config key changes; the CI prompt stays identical.
- release-please also bumps `plugin/.claude-plugin/plugin.json` `version`
  (`extra-files`), so the plugin version matches the release.
- Docs: a "Local review" section in `README.md` and `docs/configuration.md`; the
  Hub rollout note: bump the pin, set `agent.model` in `hub.yml`, optionally add the
  plugin to `.claude/settings.json`.
- Tests (node --test, like the existing ones): bootstrap finds caller and config
  (single, several, none, old pin without the script); gate with
  `CHANGED_FILES_FILE` matches the API path for the same files incl. renames;
  render-prompt golden test for `pr` mode and a test for `local` mode; local-review
  end to end with a stub `claude` that writes a fixed `verdict.json`.

## Left to the builder

- Exact names of flags and environment variables, and the exit codes between
  bootstrap and the skill.
- How untracked files get into the diff without touching the user's index.
- Cache clean-up (old SHAs).
- Whether `--description` also accepts stdin.
- Wording of the skill description so it triggers on the phrases above.

