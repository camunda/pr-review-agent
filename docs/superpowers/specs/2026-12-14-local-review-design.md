# Local review: run the pr-review-agent review before the PR (design)

Status: draft for review, revision 2 (Hub skill instead of plugin).
Pilot repository: camunda/camunda-hub (config `hub`, pin `af6df3e…` = v2.1.0 today).

## Revision history

- **Revision 1** picked a Claude Code plugin from this repository (approach A). Phase 1
  was built on branch `feat/local-review` and tested in Hub with `--plugin-dir`.
- **Revision 2 (this one, decided by the user):** for one pilot repository, a project
  skill in Hub is the better distribution. Hub developers get it with `git pull`, with
  no plugin install and no admin. The review logic stays in this repository and comes
  from the pin, as before. When more repositories want local review, we continue with
  the plugin (or a shared skill, see "Later: more repositories"). The work on
  `feat/local-review` is kept: everything except the plugin folder is reused.

## Intent

A developer wants to find the findings of the review bot **before** they open a PR,
so that the bot has less to complain about on the PR. The local run must therefore
predict the CI review as closely as possible: the same prompt, rubric, review skills,
model and deterministic gate that CI uses for that repository.

When pr-review-agent changes, the local review must change with it, without a manual
step by the developer.

## Goals

- One command in Claude Code, in the developer's Hub checkout, on a feature branch
  with or without an open PR.
- The review uses the pr-review-agent code at the commit Hub's caller workflow pins.
  That is exactly the code CI runs for Hub.
- The output is the same summary as on the PR: findings (❌ ❓ 🔧 💭), the checklist of
  blockers and the predicted verdict. The developer can then ask Claude, in the same
  session, to fix findings.
- No plugin install for Hub developers. They need `bash`, `git`, `gh` (logged in),
  `jq`, `yq` v4, `perl` and `claude` (not checked yet: which of these Hub's setup
  already requires).

## Non-goals

- Posting anything to GitHub, approving, labelling. The local run is advisory only.
- Replacing the CI review or making it skip. CI still reviews every PR.
- Dedup against earlier review rounds (there are none before the PR).
- Measuring whether local runs reduce bot findings (possible follow-up).
- Repositories other than Hub (see "Later: more repositories").

## Anti-goals (a failure even if it works)

- **A false green.** The local run says "clean" for code that CI then escalates,
  because the local run used a different prompt, rubric, skill or model. Any
  deviation from CI must be visible in the output.
- **A second prompt to maintain.** If CI and local prompts drift apart, the local run
  stops predicting CI. There is one prompt file; only the "gather context" step differs.
- **Review logic in Hub.** The Hub skill only starts the review. If review behaviour
  lived in Hub, it would drift from the bot with every pr-review-agent release.
- **A review in the developer's session.** The main session wrote the code and has
  the developer's settings, hooks and MCP servers. The review runs in a fresh,
  isolated `claude -p` session with the gate after it, as in CI.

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
  entry point. Hub must bump its pin (Renovate does this) before the Hub skill works
  without `--agent-dir`.
- camunda/pr-review-agent is public: the pinned code can be downloaded without auth.
  Hub is private: reading Hub's config through the API needs the developer's `gh` login.
- Changes to `prompts/` and `scripts/` reach CI callers. The CI prompt must stay
  byte-identical after the refactor (AGENTS.md: a behaviour change is `fix`/`feat`).
- **Hub skill layout (checked in camunda-hub `main`):** skills live in
  `.agents/skills/<name>/SKILL.md`. `.claude/skills/<name>` is a symlink to
  `../../.agents/skills/<name>`, tracked in git (mode 120000). Repo skills are listed
  in the "Task-triggered skills" table in Hub's `AGENTS.md`.
- **Name clash to avoid:** `.agents/skills/hub-review/` is the review skill that the
  `hub` config loads into the CI policy. The new skill needs a different name, and the
  `hub` config must not load it.

## Approaches considered

| | A: Plugin from pr-review-agent | B: Thin skill in Hub, logic from the pin (picked) | C: Skill in Hub that reviews in the session |
|---|---|---|---|
| Call | `/pr-review-agent:local-review` | `/hub-local-review` | `/hub-local-review` |
| Install | `--plugin-dir` now, a marketplace later | none (`git pull`) | none |
| Follows bot changes | yes (logic from the pin) | yes (logic from the pin) | no: prompt and gate are copies |
| Isolated review, gate, fixed model | yes | yes | no |
| Other repositories | at once | a small copy per repository | a large copy per repository |

**Picked: B** (revision 2). For one repository, B has the easiest distribution and
the same fidelity as A. The Hub part is about 30 lines and holds no review behaviour.
C was dropped: it violates two anti-goals (review logic in Hub, review in the
developer's session).

## Phasing

**Phase 1 — try it locally.** No release, no Hub PR yet.
- The pr-review-agent changes (prompt split, `render-prompt.sh`, `gate.sh`,
  `load-policy.sh`, `local-context.sh`, `local-review.sh`, the bootstrap) stay on a
  branch with their tests. CI stays byte-identical.
- The Hub skill is written on a local Hub branch. The developer tests it with
  `--agent-dir ~/IdeaProjects/pr-review-agent-local-review-skill`, because the logic is
  not released yet and Hub still pins v2.1.0.

**Phase 2 — ship for Hub (only if phase 1 convinces the user).**
1. pr-review-agent PR: `feat: run the review locally before a PR`. Release.
2. Hub PR: bump the pin (or wait for Renovate), set `agent.model` in `hub.yml`, add
   the skill, the symlink and the `AGENTS.md` row.

**Later: more repositories (only on demand; not in this design).** Two options:
the plugin from revision 1 (the folder is kept on `feat/local-review`), or a shared
skill in `camunda/.github/skills/` (Hub's `AGENTS.md` already points to that
registry for shared Camunda skills). Because the logic and the bootstrap live in this
repository, either option is a new thin launcher, not a rewrite.

## Design

Two layers. The Hub skill is a thin launcher that rarely changes. Everything else,
including the bootstrap, comes from the commit Hub's caller workflow pins.

```
/hub-local-review [--base BRANCH] [--description FILE] [--model M] [--agent-dir PATH] [--ref REF]
  │
  ├─ HUB (camunda-hub, checked in)
  │    .agents/skills/hub-local-review/SKILL.md      run the launcher, show the output
  │    .agents/skills/hub-local-review/run.sh        read the pin, get that commit,
  │                                                  exec its bootstrap
  │    .claude/skills/hub-local-review -> ../../.agents/skills/hub-local-review
  │
  └─ LOGIC (pr-review-agent@<pinned SHA>, cached)
       scripts/local-bootstrap.sh   find caller + config, check the ref, run
       scripts/local-review.sh
         load-config.sh → load-policy.sh → local-context.sh → render-prompt.sh (local)
         → claude -p (fresh, isolated session) → gate.sh (local file list)
         → ai-review-compute-verdict.sh → print body.md
```

### 1. The Hub skill (`.agents/skills/hub-local-review/`)

- `SKILL.md`:
  - Description triggers on "review my changes like the bot", "local review",
    "pre-PR review", "check before I open the PR".
  - Runs `run.sh` from the skill folder **in the background** (a review can take
    longer than the 10-minute limit of a Bash call) and passes the user's options
    through unchanged.
  - Acts on the exit codes of the bootstrap (API 1, see section 3). Exit 0: show stdout
    exactly as printed. 11–14: show stderr, it names the fix. 1, 2: show stderr.
    (Exit 10, "several configs", cannot happen in Hub; the skill treats it like 1.)
  - Must not review the code itself and must not add findings.
  - After a review with ❌ or ❓ findings, offers to fix them; after fixes, offers to
    run the review again. Never posts to GitHub.
- `run.sh` (the only code in Hub) chooses the logic; the bootstrap then runs the
  logic it came with:
  0. Parse the options strictly (exit 2); `--agent-dir` and `--ref` stay in `run.sh`,
     the rest goes to the bootstrap. The working directory stays as it is.
  1. If `--agent-dir PATH` is given: use that checkout (label "local checkout PATH (NOT
     the pin)"). If `--ref REF` is given: resolve it (label "(NOT the pin,
     unverified)"), no check.
  2. Else read the pin with the bootstrap's yq query from `.github/workflows/ai-pr-review.yml` **at
     `origin/<default branch>`** (after a fetch, with the same HTTPS fallback through
     `gh` as `local-review.sh`), not from the working tree.
  3. Check the SHA against `main` (see below). Then download `camunda/pr-review-agent`
     at that SHA into `${XDG_CACHE_HOME:-~/.cache}/pr-review-agent/<sha>` once
     (tarball, atomic rename).
  4. If `scripts/local-bootstrap.sh` is missing there: "Hub pins vX.Y.Z; local review
     needs a newer release. Bump the pin or pass --agent-dir." Exit 12 (with a
     matching text for `--agent-dir` and `--ref`).
  5. `LOCAL_REVIEW_LOGIC_LABEL=<label> exec bash <logic>/scripts/local-bootstrap.sh
     <other options>`.
- `run.sh` checks the pinned SHA against `main` of camunda/pr-review-agent **before**
  the download (exit 13 on a mismatch; `--ref` skips the check). The check cannot
  live only in `local-bootstrap.sh`: that script comes from the commit under test,
  and the tarball endpoint also serves fork commits. With `LOCAL_REVIEW_LOGIC_LABEL`
  set, the bootstrap does not check or download again.
- Hub's `.claude/*` and `.agents/*` changes escalate by Hub's own rules. That is
  correct for a skill that runs scripts.

### 2. What moves in pr-review-agent (from revision 1)

- `plugin/scripts/bootstrap.sh` → `scripts/local-bootstrap.sh`. It is now part of the
  pinned logic, at a stable path that the Hub launcher (and a later plugin) call.
  Its options and exit codes stay as built.
- With `LOCAL_REVIEW_LOGIC_LABEL` set (by a launcher), the bootstrap runs the logic it
  belongs to under that label and does not take `--agent-dir` or `--ref` (exit 2).
  Run directly, it still picks and downloads the pin itself.
- `plugin/` (plugin.json, the plugin skill, the plugin README) is not part of the
  phase-2 release. It stays on `feat/local-review` for the "more repositories" case.
- `local-review.sh`, `local-context.sh`, the prompt split, `render-prompt.sh`,
  `gate.sh` and `load-policy.sh` stay as built on `feat/local-review`.

### 3. `local-bootstrap.sh` (logic, stable interface API 1)

As built in revision 1 as `plugin/scripts/bootstrap.sh`:

1. Find the caller at `origin/<default>` (yq: `uses`, `with.config`, the version
   comment). Several matches → exit 10. None → exit 11.
2. Pick the logic: the folder it runs from when the launcher set
   `LOCAL_REVIEW_LOGIC_LABEL` (steps 3 and the download are then the launcher's),
   else `--agent-dir`, `--ref` or the pin.
3. Check the ref: `gh api repos/camunda/pr-review-agent/compare/main...<sha>` must be
   `behind` or `identical`. `--ref` skips the check with "(NOT the pin, unverified)".
4. Run `scripts/local-review.sh` with `LOCAL_REVIEW_API=1`. API 64 → exit 12.

Exit codes: 0 review printed, 1 failed, 2 bad usage, 10 several configs,
11 no caller, 12 no compatible logic, 13 ref not on main, 14 no GitHub origin.

### 4. `local-review.sh` (logic, at the pinned commit)

Unchanged from revision 1 (built and tested):

1. **Repository facts.** `gh repo view`; base = the open PR's base (state OPEN only,
   looked up by branch name in the `gh repo view` repository, fork PRs ignored), else `--base`, else the default branch. `BASE_SHA` = tip of `origin/<base>`;
   `DIFF_BASE` = merge-base with `HEAD`. Fetch falls back to HTTPS through `gh`.
2. **Config** with `load-config.sh`; **policy** with `load-policy.sh`
   (`LOAD_POLICY_SKIP_FETCH=1`, so a full clone does not become shallow).
3. **Context files** in `ai-review/` (marker `.local-review`; refuses a foreign
   `ai-review/` or `.policy/`): `local.diff` (committed, uncommitted and untracked,
   through a temporary index), `local-pr.json`, `changed-files.txt`.
4. **Prompt** with `render-prompt.sh`, `REVIEW_MODE=local`, `PROMPT_FILE`.
5. **Agent.** `claude -p` with `--tools Read,Grep,Glob,Edit,Write`,
   `--allowedTools "Read,Grep,Glob,Edit(ai-review/**)"`, `--restricted` (no settings files),
   `--strict-mcp-config`, `disableAllHooks`, `ANTHROPIC_MODEL`, `GH_TOKEN` and
   `GITHUB_TOKEN` unset. Transcript in
   `ai-review/transcript.jsonl`.
   - **Model (decided by the user).** `--model` > `agent.model` from the config >
     `model` from the developer's Claude settings > the CLI default. Every case that
     can differ from CI shows a ⚠️ line in the header.
6. **Gate** with `CHANGED_FILES_FILE` (a copy the agent cannot edit).
7. **Verdict and body** with `SHADOW_MODE=true` and `FOLD_INLINE=true`.

### 5. Prompt change (one file, two context steps)

Unchanged from revision 1 (built): `prompts/context-pr.md` (today's Step 1,
byte-identical CI prompt, golden test) and `prompts/context-local.md` (reads the
`ai-review/` files; no PR description → criteria that need it become a reminder,
not a finding).

### 6. Output fixes found in the first real run (to build)

The first run on a Hub branch (2026-12-14, Opus, $0.43) worked. It showed three
problems in the output:

1. **Empty fallback notice (bug, also reachable in CI).** With zero inline findings,
   `ai-review-compute-verdict.sh` writes `inline-fallback.md` with one newline.
   `ai-review-build-body.sh` tests only `-s`, so it prints "These line-specific
   findings could not be posted as inline comments…" with nothing under it. Fix: treat
   the file as empty when it has no `- \`` line. Separate `fix:` with a test.
2. **CI wording in the local output.** "Shadow mode: nothing is approved.",
   "findings not shown inline" and the footer "this verdict is applied by a separate
   non-AI job" are wrong locally. In local mode, show "CI would: <verdict>" instead
   of the shadow line, title the folded block "Findings", and use a local footer.
3. **The fetch fallback message prints twice** (bootstrap and `local-review.sh` both
   fetch). Print it once.

### 7. What differs from CI (shown in the output)

| | CI | Local |
|---|---|---|
| Diff | PR merge ref | merge-base with the base branch → working tree (incl. uncommitted) |
| Pin and policy | merge ref / base tip | `origin/<base>` tip |
| PR description | yes | from the open PR if one exists, else `--description`, else none |
| Settings | the action's, plus the repo's project settings | none (`--restricted`); only the model from the user settings |
| Tools | `gh pr view/diff`, Read, Grep, Glob, Edit | Read, Grep, Glob, Edit |
| Model | `agent.model`, else the action default | `--model`, `agent.model`, user settings, CLI default (⚠️ when it can differ) |
| Dedup, masking, posting | yes | no |
| Shadow mode | from config | always on |
| Credentials | Vault-wrapped key | the developer's own Claude login and cost |

### 8. Release and conventions

- pr-review-agent: one PR, `feat: run the review locally before a PR`. Not breaking:
  no input, output or config key changes; the CI prompt stays identical. No plugin
  folder, so no `extra-files` for a plugin version. Docs: a "Local review" section in
  `README.md` that describes `scripts/local-bootstrap.sh` as the entry point for
  callers and API 1 as its contract.
- The output fix 6.1 is a separate `fix:` PR, because it also changes the CI body.
- Hub: one PR after the release, with the pin bump (if Renovate has not done it),
  `agent.model` in `hub.yml`, the skill, the symlink and the `AGENTS.md` row. Hub's
  conventions apply to its title and description.
- Tests: the existing ones from `feat/local-review` move with the files
  (`bootstrap.test.js` tests `scripts/local-bootstrap.sh`), plus a test for the
  cache-copy case. `run.sh` lives in Hub; it gets a short manual test in phase 1.

## Left to the builder

- The skill name, if `hub-local-review` reads badly next to `hub-review`.
- ~~How `local-bootstrap.sh` detects that it runs from the cache copy of the pin.~~
  Decided: the launcher sets `LOCAL_REVIEW_LOGIC_LABEL`.
- Cache clean-up (old SHAs).
- Wording of the skill description so it triggers on the phrases above.
