# Local review, phase 1 (try it locally) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A developer runs the pr-review-agent review on their local changes, before a PR exists, from Claude Code with `claude --plugin-dir …/pr-review-agent/plugin`, and gets the same summary the bot would post.

**Architecture:** A thin plugin (`plugin/`: a skill plus `bootstrap.sh`) finds the caller workflow and its pin, chooses the logic (a local checkout via `--agent-dir`, or the pinned commit downloaded to a cache) and runs `scripts/local-review.sh` from that logic. `local-review.sh` reuses the CI scripts (`load-config.sh`, `load-policy.sh`, `render-prompt.sh`, `gate.sh`, `ai-review-compute-verdict.sh`, `ai-review-build-body.sh`) and runs the agent as an isolated `claude -p`. The prompt gets a second context step for local input. The CI-rendered prompt stays byte-identical.

**Tech Stack:** bash, jq, yq v4, perl, git, gh, Claude Code CLI ≥ 2.1.346; tests with `node --test` (`scripts/__tests__/`), lint with shellcheck.

**Spec:** `docs/superpowers/specs/2026-12-14-local-review-plugin-design.md` (phase 1 only; phase 2 is out of scope).

## Global Constraints

- Work on branch `feat/local-review`. Do not merge, tag or release (AGENTS.md; spec "Phasing").
- No `.claude-plugin/marketplace.json`, no release-please change, no README/configuration docs (phase 2).
- The prompt rendered in `pr` mode must be byte-identical to today's (golden test).
- `gate.sh` behaviour with `PR` set must not change (existing `gate.test.js` stays green unchanged).
- The nested agent gets exactly `--allowedTools "Read,Grep,Glob,Edit(ai-review/**)" --disallowedTools "Read(//proc/**)" --permission-mode default --setting-sources project --strict-mcp-config`. No Bash.
- A local run never posts, labels or approves, and always uses `SHADOW_MODE=true`.
- Model: `agent.model` from the config when set; otherwise no `--model` and the header says `model may differ from CI: the config sets no agent.model`.
- Commit subjects are Conventional Commits; scripts and prompts that reach callers use `feat`/`fix` (AGENTS.md). End commit messages with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.
- Every new script: `#!/usr/bin/env bash`, `set -euo pipefail`, header comment listing env inputs and outputs (house style, see `scripts/gate.sh`), shellcheck-clean at `-S warning`.

## Review Focus

1. **No change against the base** (branch equals base, clean tree): print `Nothing to review: no changes against <base>.` and exit 0 without calling `claude`. → test in Task 4.
2. **Agent fails or writes no verdict** (auth missing, timeout, crash): exit non-zero with `claude exited with <code>` or `the agent wrote no ai-review/verdict.json`, and never print a body from an earlier run. → test in Task 4.
3. **File names with spaces, renames, untracked and deleted files** reach the diff, `changed-files.txt` and the gate. → test in Task 3.
4. **Started from a subdirectory** of the repo: everything resolves against `git rev-parse --show-toplevel`. → test in Task 5.
5. **Repo without a GitHub `origin`** or without a caller workflow: a clear one-line error and a documented exit code, not a stack of git errors. → test in Task 5.

---

## File structure

| File | Responsibility |
|---|---|
| `prompts/review-prompt.md` (modify) | Step 1 becomes `__CONTEXT_STEP__` |
| `prompts/context-pr.md` (create) | today's Step 1 text, verbatim |
| `prompts/context-local.md` (create) | Step 1 for local input |
| `scripts/render-prompt.sh` (modify) | `REVIEW_MODE`, `PROMPT_FILE` |
| `scripts/gate.sh` (modify) | `CHANGED_FILES_FILE` instead of the PR files API |
| `scripts/local-context.sh` (create) | writes `local.diff`, `local-pr.json`, `changed-files.txt` |
| `scripts/local-review.sh` (create) | orchestrates one local review, prints the body |
| `plugin/.claude-plugin/plugin.json` (create) | plugin manifest |
| `plugin/scripts/bootstrap.sh` (create) | caller + pin discovery, ref check, download, launch |
| `plugin/skills/local-review/SKILL.md` (create) | the `/pr-review-agent:local-review` skill |
| `plugin/README.md` (create) | how to load it with `--plugin-dir` (phase 1 only) |
| `scripts/__tests__/fixtures/prompt-pr-golden.md` (create) | golden CI prompt |
| `scripts/__tests__/render-prompt-modes.test.js`, `local-context.test.js`, `local-review.test.js`, `bootstrap.test.js` (create); `gate.test.js` (modify) | tests |
| `package.json` (modify) | lint also covers `plugin/scripts/*.sh` |

---

### Task 1: Split the prompt's context step and add the local mode

**Files:**
- Create: `prompts/context-pr.md`, `prompts/context-local.md`, `scripts/__tests__/fixtures/prompt-pr-golden.md`, `scripts/__tests__/render-prompt-modes.test.js`
- Modify: `prompts/review-prompt.md` (lines of `## Step 1 — Gather PR context` up to, not including, `## Step 2`), `scripts/render-prompt.sh`

**Interfaces:**
- Produces: `render-prompt.sh` env `REVIEW_MODE` (`pr` default | `local`), `PROMPT_FILE` (optional; when set, write the rendered prompt there and do not touch `$GITHUB_OUTPUT`). In `local` mode `PR_NUMBER` must be `local` (the numeric check applies only in `pr` mode). Placeholder `__CONTEXT_STEP__` in `review-prompt.md`.

- [ ] **Step 1: Create the golden file from the current code, before any change.** Render with the fixture of the existing test `render-prompt substitutes every placeholder from trusted inputs` (`policy-and-prompt.test.js:238`: config `MINIMAL_CONFIG` + skill `.agents/skills/review/SKILL.md` + the same `instructions`, `PR_NUMBER=123`, `GITHUB_REPOSITORY=acme/widgets`) and save `outputs.text` to `scripts/__tests__/fixtures/prompt-pr-golden.md`. Do it with a throwaway node snippet that reuses `helpers.js`; the snippet is not committed.

- [ ] **Step 2: Write the failing tests** in `render-prompt-modes.test.js` (reuse the `loadPolicy` approach of `policy-and-prompt.test.js`; extract it into `helpers.js` as `loadPolicy(yaml)` if you need it in both files):
  - `pr mode renders byte-identical to the golden prompt` — `assert.strictEqual(outputs.text, fs.readFileSync(golden,'utf8').replace(/\n$/, ''))` (match however Step 1 saved it; the point is exact equality).
  - `local mode writes PROMPT_FILE and leaves GITHUB_OUTPUT empty` — env `REVIEW_MODE=local`, `PR_NUMBER=local`, `PROMPT_FILE=<tmp>/prompt.md`; assert the file contains `ai-review/local.diff` and `ai-review/local-pr.json`, does not contain `gh pr view local`, contains no `__[A-Z_]+__`, and `outputs` is `{}`.
  - `local mode rejects a numeric PR number` and `pr mode rejects PR_NUMBER=local` — both exit non-zero.
  - `unknown REVIEW_MODE fails` — `REVIEW_MODE=foo` exits non-zero with `REVIEW_MODE must be pr or local`.

- [ ] **Step 3: Run** `node --test scripts/__tests__/render-prompt-modes.test.js` — expected: the four new-behaviour tests FAIL, the golden test PASSES (nothing changed yet).

- [ ] **Step 4: Move today's Step 1 block verbatim into `prompts/context-pr.md`** (from `## Step 1 — Gather PR context` through the line `Read each changed file in full …`, plus the blank line before `## Step 2`) and put `__CONTEXT_STEP__` in its place, so that inclusion restores the exact bytes.

- [ ] **Step 5: Write `prompts/context-local.md`.** Heading `## Step 1 — Gather the local changes`. It must say, in this order:
  1. There is no pull request yet. "PR #local" means the developer's local changes against the base branch.
  2. Read `ai-review/local-pr.json` (fields like `gh pr view`: `title`, `body`, `author`, `labels`, `additions`, `deletions`, `changedFiles`, `baseRefOid`, `headRefOid`, plus `branch`, `commits`, `dirty`, `hasPullRequest`) and `ai-review/local.diff`.
  3. Wherever later steps say `gh pr view` or `gh pr diff`, use these two files instead. Lines valid for `inline_findings[]` are the lines shown in `ai-review/local.diff`.
  4. When `hasPullRequest` is false there is no title or description. A rubric criterion that needs the description (for example "the author confirmed manual testing") is not a finding and not a blocker: mention it once in `reason` as "confirm in the PR description".
  5. The same last line as context-pr: read each changed file in full.

- [ ] **Step 6: Change `render-prompt.sh`**: validate `REVIEW_MODE`; pick `context-pr.md` or `context-local.md`; substitute `__CONTEXT_STEP__` with the file content first, then the existing placeholders (so `__PR_NUMBER__` inside context-pr.md is substituted); write to `PROMPT_FILE` when set, else the existing `$GITHUB_OUTPUT` heredoc. Update the header comment.

- [ ] **Step 7: Run** `npm test` — expected: all tests PASS, including `policy-and-prompt.test.js` unchanged.

- [ ] **Step 8: Commit** `feat: render the review prompt for local changes (REVIEW_MODE=local)`.

---

### Task 2: Let the gate read the changed files from a file

**Files:**
- Modify: `scripts/gate.sh:22-26` (header) and the `pairs=$(gh api …)` block; `scripts/__tests__/gate.test.js`

**Interfaces:**
- Produces: `gate.sh` env `CHANGED_FILES_FILE` — one line per changed file, `<path>\t<previous path or empty>` (the same shape the API branch produces). When it is set, `PR` is not required and `gh` is not called. When it is set but unreadable → `fail_closed "could not read CHANGED_FILES_FILE"`. The 3000-file limit stays on the API branch only.

- [ ] **Step 1: Write the failing tests** in `gate.test.js`, with a helper `gateFromFile(files)` that writes the tsv and runs without `PR` and with a `gh` stub that exits 2 on any call:
  - `CHANGED_FILES_FILE gives the same outputs as the API for the same files` — for `['restapi/db/V1.sql', ['src/x.js','.agents/skills/review/SKILL.md'], 'my dir/a b.txt']` assert `deepStrictEqual(gateFromFile(f), gate(f))`.
  - `an unreadable CHANGED_FILES_FILE fails closed` — path `/nonexistent`; assert `escalate: 'true'`, `reason: 'gate error'`.
  - `CHANGED_FILES_FILE does not call gh` — implied by the stub; assert status 0.
- [ ] **Step 2: Run** `node --test scripts/__tests__/gate.test.js` — expected: new tests FAIL (`PR is required`).
- [ ] **Step 3: Implement**: make `PR` required only when `CHANGED_FILES_FILE` is unset; read `pairs` from the file in that case.
- [ ] **Step 4: Run** `npm test` — expected: PASS, old gate tests unchanged.
- [ ] **Step 5: Commit** `feat: let the escalation gate read changed files from a file`.

---

### Task 3: Write the local review input (`local-context.sh`)

**Files:**
- Create: `scripts/local-context.sh`, `scripts/__tests__/local-context.test.js`

**Interfaces:**
- Consumes: env `DIFF_BASE` (commit), `BASE_SHA` (base tip), optional `PR_VIEW_JSON` (file with `gh pr view --json title,body,author,labels` output when a PR exists), optional `DESCRIPTION_FILE`. Runs in the repo root.
- Produces, in `ai-review/` (must exist; the caller creates it): `local.diff`, `local-pr.json`, `changed-files.txt` (format of Task 2). Prints `changed=<n>` on stdout's last line; `n=0` means nothing to review.

- [ ] **Step 1: Write the failing tests** (`git` helper from `helpers.js`; a repo with `main` = base commit, then a feature commit, then working-tree edits):
  - `includes committed, staged, unstaged and untracked changes` — `local.diff` contains each of the four files.
  - `respects .gitignore and never includes ai-review/ or .policy/`.
  - `does not change the user's index` — `git diff --cached --name-only` is the same before and after.
  - `renames carry the old path; names with spaces survive` — `changed-files.txt` has `new name.txt\told name.txt`; a deleted file appears with its path.
  - `local-pr.json without a PR` — `hasPullRequest:false`, `title:""`, `body:""`, `branch`, `commits` = subjects since `DIFF_BASE`, `dirty:true`, `baseRefOid` = `BASE_SHA`, `headRefOid` = `HEAD`, `changedFiles` = line count of `changed-files.txt`, `additions`/`deletions` from `git diff --numstat`.
  - `DESCRIPTION_FILE fills body`; `PR_VIEW_JSON fills title, body, author, labels and sets hasPullRequest:true`.
  - `no changes -> changed=0`.
- [ ] **Step 2: Run** `node --test scripts/__tests__/local-context.test.js` — expected: FAIL (script missing).
- [ ] **Step 3: Implement.** Use a temporary index: copy `$(git rev-parse --git-path index)` to a temp file, then with `GIT_INDEX_FILE=<temp>` run `git add -A` and `git diff --cached -M <DIFF_BASE>` (diff), `--name-status -z` (changed files), `--numstat` (counts). Build JSON with `jq -n`. Delete the temp index on exit.
- [ ] **Step 4: Run** the test file — expected: PASS.
- [ ] **Step 5: Commit** `feat: collect local changes as review input (local-context.sh)`.

---

### Task 4: Orchestrate one local review (`local-review.sh`)

**Files:**
- Create: `scripts/local-review.sh`, `scripts/__tests__/local-review.test.js`

**Interfaces:**
- Consumes: Tasks 1–3; existing `load-config.sh`, `load-policy.sh`, `ai-review-compute-verdict.sh`, `ai-review-build-body.sh`, `ai-review-run-info.sh`, `ai-review-footer.sh`.
- Produces (stable contract with bootstrap, API 1). Env in: `LOCAL_REVIEW_API=1` (else exit 64 `unsupported LOCAL_REVIEW_API`), `AGENT_DIR` (logic root), `CONFIG_NAME`, `AGENT_REF_LABEL` (text for the header), optional `BASE_BRANCH`, `DESCRIPTION_FILE`, `CLAUDE_BIN` (default `claude`). Runs in the repo root. Out: the body on stdout; `ai-review/verdict.json` and `ai-review/body.md` stay. Exit 0 on a finished review, 1 on any failure.

- [ ] **Step 1: Write the failing tests.** Fixture: a git repo with a bare `origin` (`main` + feature branch with a change under `restapi/db/`), a `gh` stub (answers `repo view` with `{"nameWithOwner":"acme/widgets","defaultBranchRef":{"name":"main"}}`, `pr view` with exit 1 = no PR, `auth token` with `x`, and the config fetch like `configEnv`), and a `claude` stub via `CLAUDE_BIN` that logs its argv to a file and writes a fixed `ai-review/verdict.json` (`AUTO_APPROVE`, one ❌ finding) plus prints two stream-json lines (`{"type":"system","subtype":"init","model":"claude-x","claude_code_version":"2.1.346"}`, `{"type":"result","total_cost_usd":0.5}`).
  - `prints the body with the gate escalation and the finding` — stdout contains the header `Local review · config team`, the gate reason `db migration`, the ❌ finding, and the footer cost `$0.50`; it does not contain `<!-- ai-review` (no marker).
  - `passes exactly the isolated tool set` — the logged argv contains each flag of Global Constraints and no `Bash`.
  - `uses agent.model when set, else warns` — two runs; assert `--model claude-y` in argv / the warning line in the header.
  - `nothing to review` — branch equal to base: stdout `Nothing to review: no changes against main.`, exit 0, the claude log file does not exist. (Review Focus 1)
  - `agent failure` — stub exits 3 → exit 1, stderr `claude exited with 3`; stub exits 0 without writing verdict → stderr `the agent wrote no ai-review/verdict.json`; in both cases a `ai-review/body.md` left from an earlier run is gone. (Review Focus 2)
  - `refuses a foreign .policy/` — `.policy/x` without the marker `.policy/.local-review` → exit 1 `.policy/ exists and was not created by local review`.
  - `adds ai-review/ and .policy/ to .git/info/exclude once` — run twice, each line appears once.
  - `uses the PR base when a PR exists` — `gh pr view` stub returns `baseRefName: release-1` → the fetch and diff use `origin/release-1`.
- [ ] **Step 2: Run** `node --test scripts/__tests__/local-review.test.js` — expected: FAIL.
- [ ] **Step 3: Implement** in the order of spec section 4, steps 1–9, with these decisions:
  - `GITHUB_REPOSITORY`/`DEFAULT_BRANCH` from `gh repo view --json nameWithOwner,defaultBranchRef`; `GH_TOKEN=$(gh auth token)`; base = PR `baseRefName` (`gh pr view --json baseRefName,title,body,author,labels`, saved as `PR_VIEW_JSON`) else `BASE_BRANCH` else default.
  - `BASE_SHA=$(git rev-parse origin/<base>)` after `git fetch origin <base>`; `DIFF_BASE=$(git merge-base origin/<base> HEAD)`.
  - `load-config.sh` with `RESOLVED_CONFIG=<tmp>/config.json`, `GITHUB_OUTPUT=<tmp>/out`; read `model` from the resolved JSON (`.agent.model`).
  - `.policy/` guard, then `load-policy.sh`, then `touch .policy/.local-review`. Remove `.policy/` again on exit (trap).
  - `rm -rf ai-review && mkdir ai-review`, then `local-context.sh`; on `changed=0` print the "Nothing to review" line and exit 0.
  - `render-prompt.sh` with `REVIEW_MODE=local PR_NUMBER=local PROMPT_FILE=<tmp>/prompt.md`.
  - `"$CLAUDE_BIN" -p "$(cat prompt)" <flags> --output-format stream-json --verbose > <tmp>/transcript.jsonl`; then `ai-review-run-info.sh` with `EXECUTION_FILE` = the transcript.
  - `gate.sh` with `CHANGED_FILES_FILE=ai-review/changed-files.txt`.
  - In a temp work dir with `ai-review/verdict.json` copied: `ai-review-compute-verdict.sh` (`SHADOW_MODE=true`, `GATE_*`, `RUBRIC_FILE=<repo>/.policy/rubric.md`, `CONFIG_NAME`); delete `summary-marker.md`; then `FOLD_INLINE=true WITH_EXTRAS=true SHOW_TIP=false` `ai-review-build-body.sh` with `CONFIG_MODEL`/`AGENT_*` for the footer.
  - Header line first: `Local review · config <name> · pr-review-agent <AGENT_REF_LABEL> · base <base>` and, when no `agent.model`, the warning line. Write header + body to `ai-review/body.md` and stdout.
- [ ] **Step 4: Run** the test file, then `npm test` and `npm run lint` — expected: PASS.
- [ ] **Step 5: Commit** `feat: run one review on local changes (local-review.sh)`.

---

### Task 5: Find the caller, choose the logic and launch (`bootstrap.sh`)

**Files:**
- Create: `plugin/.claude-plugin/plugin.json`, `plugin/scripts/bootstrap.sh`, `scripts/__tests__/bootstrap.test.js`
- Modify: `package.json` (`lint`: `shellcheck -S warning scripts/*.sh plugin/scripts/*.sh`)

**Interfaces:**
- Consumes: `scripts/local-review.sh` API 1 (Task 4).
- Produces: CLI `bootstrap.sh [--agent-dir PATH] [--ref REF] [--config NAME] [--base BRANCH] [--description FILE]`. Exit codes (the skill relies on them): `0` review printed; `1` review failed; `10` several configs (stdout: one `config=<name> workflow=<file>` line each); `11` no caller workflow; `12` pin too old (no `scripts/local-review.sh` at the ref); `13` ref not on `main` of camunda/pr-review-agent; `14` not in a git repo with a GitHub `origin`.
- `plugin.json`: `{"name":"pr-review-agent","description":"Run the pr-review-agent review on local changes before a PR","version":"0.0.0-local"}`.

- [ ] **Step 1: Write the failing tests** (fixture: repo + bare origin whose `main` has `.github/workflows/ai-pr-review.yml` with `uses: camunda/pr-review-agent/.github/workflows/pr-review.yml@<40×a> # v9.9.9` and `config: team`; `gh` stub for `repo view`, `api repos/camunda/pr-review-agent/compare/<sha>...main` → `{"status":"behind"}` or `"diverged"`, `api repos/camunda/pr-review-agent/tarball/<sha>` → a tar.gz of a fake agent dir whose `scripts/local-review.sh` prints its env; `XDG_CACHE_HOME` = temp dir):
  - `reads the pin and config from origin/main, not the working tree` — the working tree has a different SHA; the launched script sees `CONFIG_NAME=team`, `AGENT_REF_LABEL` starts with `aaaaaaa (pinned v9.9.9)`.
  - `--agent-dir skips download and pin check` — no `tarball`/`compare` call in the gh log; label `local checkout <path> (NOT the pin)`.
  - `several callers → exit 10 with the list`; `--config` picks one → exit 0.
  - `no caller → exit 11`; `a pin without scripts/local-review.sh → exit 12` with `pins v9.9.9; local review needs a newer release`.
  - `a SHA not on main → exit 13`; `--ref <same SHA> → runs, label ends with "(NOT the pin, unverified)"`.
  - `downloads once per SHA` — two runs, one `tarball` call.
  - `works from a subdirectory` (Review Focus 4); `no origin remote → exit 14` (Review Focus 5).
  - `a tag pin (@v9.9.9) is resolved` via `gh api repos/camunda/pr-review-agent/commits/v9.9.9 --jq .sha`.
- [ ] **Step 2: Run** `node --test scripts/__tests__/bootstrap.test.js` — expected: FAIL.
- [ ] **Step 3: Implement.** `cd "$(git rev-parse --show-toplevel)"`; `git fetch origin <default>`; scan `git ls-tree --name-only origin/<default> .github/workflows/` and `git show origin/<default>:<file>` with a regex for the `uses:` line and `yq` for the job's `with.config`; download with `gh api … /tarball/<sha>` into `<cache>/<sha>.tmp`, `tar -xzf --strip-components=1`, then `mv` to `<cache>/<sha>` (atomic); export the API-1 env and `exec bash "<logic>/scripts/local-review.sh"`; map its exit 1 through.
- [ ] **Step 4: Run** the test file, `npm test`, `npm run lint` — expected: PASS.
- [ ] **Step 5: Commit** `feat: add a plugin launcher for local reviews (bootstrap.sh)`.

---

### Task 6: The skill, the phase-1 README and a real run on Hub

**Files:**
- Create: `plugin/skills/local-review/SKILL.md`, `plugin/README.md`

**Interfaces:**
- Consumes: `bootstrap.sh` CLI and exit codes (Task 5).

- [ ] **Step 1: Write `SKILL.md`.** Frontmatter `name: local-review`, a `description` that triggers on "review my changes like the bot", "local review", "pre-PR review", "check before I open a PR". Body rules:
  1. Run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/bootstrap.sh" <user args>` with the Bash tool in the background, then wait for it. Do not review the code yourself.
  2. Exit 0: show the printed body as it is. Then offer to fix the ❌ and ❓ findings.
  3. Exit 10: ask the user which config, then run again with `--config`. Exit 11–14: show the message and the fix it names. Exit 1: show stderr.
  4. Never post to GitHub, never open a PR as part of this skill.
- [ ] **Step 2: Write `plugin/README.md`** (short): prerequisites (`gh` logged in, `jq`, `yq` v4, `perl`, Claude Code ≥ 2.1.346); start with `claude --plugin-dir ~/IdeaProjects/pr-review-agent/plugin`; call `/pr-review-agent:local-review --agent-dir ~/IdeaProjects/pr-review-agent` while the logic is unreleased; options; what differs from CI (the table of spec section 6); "phase 1, not distributed".
- [ ] **Step 3: Check the plugin loads.** Run `claude --plugin-dir plugin plugin details pr-review-agent` (or the equivalent shown by `claude plugin details --help`). Expected: one skill `local-review`.
- [ ] **Step 4: Smoke test on Hub.** In `~/IdeaProjects/camunda-hub`: `git fetch` and check out a recent feature branch with a small change; start `claude --plugin-dir ~/IdeaProjects/pr-review-agent/plugin`; run `/pr-review-agent:local-review --agent-dir ~/IdeaProjects/pr-review-agent`. Expected: header names `config hub` and the model warning (hub.yml sets no `agent.model`), the rubric checklist and findings appear, `git status` in Hub shows no new files and an unchanged index, `.policy/` is gone. Record the result (duration, cost from the footer, anything odd) in the PR description, not in the repo.
- [ ] **Step 5: Commit** `feat: add the local-review skill (phase 1, loaded with --plugin-dir)`.
