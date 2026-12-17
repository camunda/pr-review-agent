# Configuration

Each team that uses pr-review-agent keeps **one config file in its own repository**:
`.github/pr-review-agent/<name>.yml`. The caller workflow names it:

```yaml
uses: camunda/pr-review-agent/.github/workflows/pr-review.yml@<commit-sha> # vX.Y.Z
with:
  config: <name>
```

## Where things live, and why

| What | Where | Who can change it |
| --- | --- | --- |
| Workflow, scripts, review prompt | this repo (`.github/workflows/`, `scripts/`, `prompts/`) | pr-review-agent maintainers |
| Team config (escalation paths, labels, Vault path, skills list…) | the team's repo, `.github/pr-review-agent/<name>.yml` | the team; read from the **default branch** |
| Team rubric (optional) | the team's repo (`from: repo`), or the default rubric here | the team; read from the PR **base** commit, else the default branch |
| Review skills (repo conventions) | usually the team's repo, e.g. `.agents/skills/<x>/SKILL.md` | the team; read from the PR **base** commit, else the default branch |

The config decides how a PR is judged, so a PR must not be able to loosen the rules
that apply to itself. The workflow therefore reads the config from the calling
repository's **default branch**, never from the PR. A PR that edits the config is
reviewed with the current version, and it always escalates to a human (built-in rule).
The workflow, scripts and prompt come from this repo at the exact commit of the reusable
workflow you pinned.

Several teams can share one repository: each team adds its own config file and its own
caller workflow, limited with `on.pull_request.paths` to the code the team owns, and owns
both files in CODEOWNERS. See [`examples/monorepo-caller.yml`](../examples/monorepo-caller.yml).

Files the team keeps in its own repo (`from: repo`) are read from the PR's **base**
commit. A PR that edits them is reviewed with the old version. If a file does not
exist at the base commit (the PR was opened before the team added it), it is read from the
repo's **default branch** instead, with a workflow warning. The PR head is never used. These files are also
added to the escalation rules automatically, so such a PR always needs a human.

## Onboarding a repository

1. Add `.github/pr-review-agent/<name>.yml` to your repo. Start from
   [`examples/config/my-team.yml`](../examples/config/my-team.yml); all keys are in the
   reference below.
2. Optional: add a rubric to your repo (copy `prompts/rubric-default.md`) and point
   `policy.rubric` at it with `from: repo`.
3. Add the caller workflow: [`examples/caller-workflow.yml`](../examples/caller-workflow.yml),
   or [`examples/monorepo-caller.yml`](../examples/monorepo-caller.yml) when several
   teams share the repository. Both can go in the same PR.
4. Merge. Reviews start once the config is on the default branch. Until then, the run
   skips the review with a notice. An invalid config fails the `Resolve config` job
   with one error per problem.
5. Start with `shadow_mode: true`. The bot only comments and never approves. Set it to
   `false` after you have calibrated the rubric and
   [filed the InfoSec exception](./security-model.md#before-enabling-live-mode).

## Reference

```yaml
schema_version: 1                      # required, must be 1

# Default true. true: post a COMMENT review, never approve.
# The caller can force shadow mode with `force_shadow_mode: true`. It cannot turn shadow mode off.
shadow_mode: true

vault:
  anthropic_api_key:                   # required
    path: secret/data/products/<team>/ci/common
    field: ANTHROPIC_API_KEY           # default ANTHROPIC_API_KEY

agent:
  model: ""                            # optional; passed as `--model` to Claude Code. Empty: Claude Code's default. The review comment shows the model.
  dedup_model: claude-sonnet-5         # model for the duplicate-finding filter
  allowed_bots: []                     # bot logins allowed to trigger a review (never "*"); runs by other bots are skipped
  timeout_minutes: 15                  # 5-60, review job timeout

triggers:
  opt_in_label: ai-review              # requests a review (also on drafts)
  review_drafts: false                 # true: review drafts without the label
  skip_authors:                        # PR authors that are never reviewed
    - renovate[bot]
    - dependabot[bot]
  max_auto_reviews: 0                  # whole number >= 1 caps automatic reviews per PR and config; 0 or unset = no limit

labels:
  needs_human: ""                      # label added on NEEDS_HUMAN in live mode; "" = none

policy:
  # The rubric the agent applies. Default: prompts/rubric-default.md.
  rubric:
    from: repo                         # repo = your repo at PR base (default branch if missing there); agent = this repo
    path: .github/pr-review-agent/<name>-rubric.md
  # Review skills: your repo's review conventions. Applied in order.
  skills:
    - from: repo                       # default for skills
      path: .agents/skills/<x>/SKILL.md
  # Free text appended to the prompt, e.g. where tests live in your repo.
  instructions: |
    - Java tests live under src/test/ in the same Maven module.

escalation:
  # Changed paths that ALWAYS need a human. Checked without the LLM, after the
  # agent, so a wrong or manipulated verdict cannot auto-approve them.
  rules:
    - reason: db migration             # shown in the review, 1-60 plain characters
      paths: ["db/*", "*/migrations/*"]

notifications:
  # Tagged when the agent's session transcript was not captured.
  capture_alert_mentions: ["@my-user", "@camunda/my-team"]
```

### Runs started by bots

claude-code-action refuses to run when the actor of the event (`github.actor`) is a bot
that is not in `agent.allowed_bots`, for example when a bot pushes to a PR or adds a label.
The config job checks the same login first and skips the review instead, so the run
does not fail. A login counts as a bot when it ends in `[bot]`, or when the event sender
is that login and is not a `User` account. Names in `agent.allowed_bots` match without
the `[bot]` suffix and ignore case: `claude` allows `claude[bot]`.

- `triggers.skip_authors` is about the PR author. This check is about who triggered
  the event. A human who pushes to a PR that a bot opened still gets a review, unless the
  bot is in `triggers.skip_authors`.
- An Actions re-run keeps the original actor, so re-running a skipped run skips again.
  To review the latest commit, a human adds `triggers.opt_in_label` to the PR (removes
  and adds it again if it is already there).

### Model and cost in the review comment

When `agent.model` is empty, the workflow passes no `--model`, so Claude Code uses its
built-in default. A new Claude Code or `claude-code-action` release can change that
default. So every review comment and approval ends with one line that names the model
and the estimated cost of the review, just above the hidden calibration marker:

| `agent.model` | Footer line |
| --- | --- |
| set | ``Model: `<model>` (from config) · Cost: $0.91 (est., list price)`` |
| set, but Claude Code reports another model | ``Model: `<model>` (from config), Claude Code 2.1.329 used `<used model>` · Cost: $0.91 (est., list price)`` |
| not set | ``Model: not set in config, Claude Code 2.1.329 used `<used model>` · Cost: $0.91 (est., list price)`` |

- The used model and the Claude Code version come from the `init` entry of the session
  transcript. The cost is `total_cost_usd` from its `result` entry.
- The cost is an estimate at public list prices, not the amount on your bill.
- A part that is not available is left out, for example the cost when the transcript
  has no `result` entry.
- The values from the transcript are produced on the runner where the agent ran, so they
  are untrusted ([security model](security-model.md)). The `decide` job drops a model
  that does not match the `agent.model` pattern, and a cost that is not a plain number.

### Checklist of blockers and the rubric headings

Every review comment starts with a headline. When the verdict is NEEDS_HUMAN, a
checklist of what blocks auto-approval follows. The details stay collapsed below it.

| Case | Headline |
| --- | --- |
| At least one item needs a human approval, and every such item is a review rule (a rule in `escalation.rules`, a built-in rule, or a heading in `## Escalate to human`) | **Needs a human approval.** The team’s review rules always send changes in these areas to a human. There is nothing to fix for them: …, then the same line about ❌ findings as in the next row |
| At least one item needs a human approval (other cases, for example low confidence) | **Needs a human approval because of:** …, then one line with the number of ❌ findings to fix before the human review. Rubric criteria for auto-approval are not shown: they do not matter when a human must approve. |
| Only items that the author can fix | **Auto-approval is blocked by:** …, then how to get a new review |
| AUTO_APPROVE | **No blockers found.** |

The workflow, not the agent, puts each item in a group. It uses the source of the item:

| Source | Group |
| --- | --- |
| A rule in `escalation.rules` (or a built-in rule) that matched a changed file | Needs a human approval |
| A rubric heading in the `## Escalate to human` section | Needs a human approval |
| A rubric heading in the `## Auto-approve criteria` section | The author can fix it |
| An open ❌ finding, inline or not tied to a line | The author can fix it |
| An open ❓ finding | Not listed: a question does not block auto-approval. Only when the agent escalated for `FINDINGS` and wrote no ❌ finding are its ❓ findings listed as items the author can fix |
| Confidence below 0.85, when the agent says what the author can do | The author can fix it |
| Confidence below 0.85, without such an action | Needs a human approval |
| Anything else, for example a heading that is not in the rubric | Needs a human approval |

To make the groups work, your rubric must have these two `##` section headings. Put
each rule or criterion below them as a `###` (or deeper) heading:

- `## Escalate to human`
- `## Auto-approve criteria`

A section heading matches by its start, so `## Escalate to human (never auto-approve)`
also counts. The default rubric (`prompts/rubric-default.md`) uses both headings. A
rubric without them still works, but the checklist then lists all of its rubric items
under "needs a human approval".

- Items that need a human approval name only the rule and the files. They do not say
  whom to ask: your CODEOWNERS file requests the reviewers.
- Each list shows at most 10 items. The rest are in a collapsed "…and N more" section
  below the list, up to 6,000 characters, so a long list cannot push the review over
  GitHub's 65,536-character limit. What does not fit there is counted.
- Confidence below 0.85 is listed as an item that needs a human approval, also when
  the agent itself returned NEEDS_HUMAN, unless a confidence blocker from the agent
  already explains it.
- The ❌ findings get one item that points to them, for example "Fix the 3 ❌ findings
  (2 in the comments below, 1 in “💬 findings not shown inline”)." The checklist does
  not repeat their text, because the inline comments and the 💬 section show it. Each
  rubric criterion keeps its own item. The marker still counts every finding.
- When only the author can fix the items, the checklist says how to get a new review:
  push a commit or add the opt-in label (`triggers.opt_in_label`) again. Editing the PR
  description does not start a review, because the example callers do not listen to the
  `edited` event. The headline does not promise an approval: the new review checks the
  whole PR and can find new items.
- A gate rule is left out of the checklist when a rubric item that needs a human
  approval lists all of its files, so one reason is not listed twice.
- The review does not check CI. One small line below the checklist says so, together
  with the shadow-mode note.
- Below the checklist, each list of findings is its own collapsed section with a count
  in its title: "💬 N findings not shown inline" (findings that are not tied to a line,
  and line findings that GitHub did not accept as inline comments) and "♻️ N findings
  already raised in an earlier review round". The collapsed details (reason, test
  coverage, checks that were not done) come last.
- The checklist is display only. It never changes the verdict.
- The hidden marker at the end of the review comment counts the items:
  `<!-- ai-review verdict=... shadow=... blockers=human:N,fixable:M config=<name> -->`.

### Capping automatic reviews

A review runs on every push, so a coding agent that fixes each finding and pushes again
can keep a PR in a review and fix loop. Set `triggers.max_auto_reviews` to stop that.
Once a PR has that many agent reviews from this config, further automatic runs of this
config are skipped and the PR gets one comment saying why and how to request a review by
hand.

- The count is every earlier agent review of this config on the PR, whether it ran
  automatically or was requested with the label. It is read from the
  `<!-- ai-review verdict=... config=<name> -->` marker on reviews posted by
  `github-actions[bot]` or by a GitHub App (the approval App of
  `approval_app_vault_path`). Reviews by people never count. `<name>` is the `config` input of the caller workflow. Two
  configs in one repository (for example two teams that share a monorepo) each have their
  own budget, and a review of one never counts toward the other.
- A review posted before the marker carried `config=` counts toward every config. This
  keeps the cap from loosening on PRs that are already in flight. It stops mattering once
  those PRs are merged or closed.
- If you rename a config, reviews posted under the old name stop counting for the new
  one.
- Remove (if present) and re-add `triggers.opt_in_label` to request a review past the cap.
  A `labeled` event for that label is never capped. Each re-add gives one review. The
  count does not reset, so later pushes stay capped.
- Re-running a workflow from the Actions tab is never capped either.
- The comment is posted once per PR and config, not on every later push. Its text names
  the config (for example "… 2 AI review(s) that count toward the cap of config
  `tasklist` …"). It ends with
  `<!-- ai-review-cap-notice -->` followed by `<!-- ai-review-cap-notice-config config=<name> -->`.
  A notice without the second marker (posted before configs were named) counts as the
  notice for every config.
- If GitHub's review list cannot be read, the cap is not enforced for that run and the
  review goes ahead.
- Unset or `0` means no limit. A negative number, a fraction or a non-number fails
  config validation.

Known limitations:

- **A caller pinned to an older version neither writes nor reads `config=`.** Its reviews
  count toward every config's cap, as the legacy rule above says, and it counts every
  review on the PR. Update all callers in a repository to the same version to get a
  separate budget per config.
- **A push during a manual review past the cap can cancel that review without a new
  notice.** The example workflows cancel an in-progress run when a new push arrives. If
  someone re-adds the label after the cap is reached and a push lands while that review
  is still running, the push cancels it, the new run is skipped by the cap, and no new
  notice is posted because the PR already has one. Wait for the manual review to finish
  before pushing.

### Escalation path syntax

Patterns use bash glob matching against the repo-relative path of every changed file:

- `*` matches any characters, **including `/`**, so `restapi/db/*` covers every file
  under `restapi/db/`.
- `*/auth/*` matches an `auth` directory at any depth except the repo root. Add
  `auth/*` as well if you need the root.
- `?` and `[abc]` work as usual. Brace expansion (`{a,b}`) is **not** supported. List
  each pattern separately.
- Every rule is checked. The review summary lists each matched rule by its `reason`,
  with up to 5 matched files per rule.

Every team also gets these **built-in rules**, checked before team rules. They cannot
be removed:

| Reason | Paths | Why |
| --- | --- | --- |
| `reviewer workflow` | `.github/workflows/*` | The caller workflow chooses which config and which agent version run. A PR that changes it must not be approved by the run it just changed. |
| `review policy change` | every `policy.*` path with `from: repo` | A PR must not rewrite the skills it is reviewed against and get approved in the same change. |

### Review skills

A skill is a Markdown file that explains your repository's review conventions:
architecture rules, coding standards, security checks and accessibility. The agent reads
every skill you list. Severity codes (❌ ❓ 🔧 💭 🙃) are defined by the prompt, not by
skills, because the workflow parses them.

- **Keep skills in your repo** (`from: repo`) when the same file serves human
  reviewers and other agents (for example `.agents/skills/<x>/SKILL.md`). Changes go
  through your normal PR flow. The bot uses the version from the base commit, or from the default branch if the file is missing there.
- `from: agent` only refers to files shipped with pr-review-agent, such as
  `prompts/rubric-default.md`. Team-specific files belong in the team's repo.
- Point at the **real file, not a symlink**. `git show <rev>:<path>` does not follow a
  symlinked directory. For example, use `.agents/skills/x/SKILL.md`, not a
  `.claude/skills/x` symlink.
- A missing skill causes a warning, and the review continues without it. This keeps the
  PR that introduces the skill from being blocked. A missing rubric fails the review.

## Caller workflow inputs

| Input | Default | Purpose |
| --- | --- | --- |
| `config` | (required) | Config name, i.e. `.github/pr-review-agent/<config>.yml` in the calling repo. |
| `force_shadow_mode` | `false` | Force comment-only mode. It can never disable shadow mode. |
| `runs_on` | `ubuntu-slim` | Runner label. The runner needs `jq`, `yq` (v4), `perl`, `gh`, `git`, `curl` and `openssl`. On a public repository the review job always runs on `ubuntu-latest`. |
| `egress_policy` | `block` | Deprecated, has no effect. The review job no longer filters network egress. You can remove it from your workflow. |
| `agent_repo_token_vault_secret` | `""` | `"<vault path> <field>"` for a token that can read this repo. Use it when the caller's `GITHUB_TOKEN` cannot check out pr-review-agent (the usual case for an internal repo). Only the `config` job imports it; the agent job never sees it. Prefer a token scoped to `contents: read` on pr-review-agent. |
| `vault_auth_method` | `jwt` | How the `config` job logs in to Vault. Only `jwt` (GitHub OIDC) is supported. |
| `approval_app_vault_path` | `""` | Vault path of a GitHub App that submits the approval instead of `github-actions[bot]`, for example `secret/data/products/<team>/ci/github.com/apps/camunda/<app>`. The path must hold `GITHUB_APP_CLIENT_ID` and `GITHUB_APP_PRIVATE_KEY`, and the App needs `pull-requests: write` on the repository. Only the `decide` job reads the key, and only when an approval is due. See [security model](security-model.md), guarantees 7 and 8. |

Secrets: `VAULT_ADDR`, `VAULT_JWT_PATH`, `VAULT_JWT_ROLE` and `VAULT_JWT_AUDIENCE`.
Infrastructure sets them on repositories that are onboarded to Vault.

The Vault role must be able to read `vault.anthropic_api_key.path`, and its token must
have Vault's `default` policy, which allows response wrapping. The `config` job logs
in for the key (and the `decide` job only for `approval_app_vault_path`). It hands the key to the agent's job as a single-use wrapping token with a TTL
of 5 minutes, through Infrastructure's shared `vault-wrapped-secrets` action (see the
[security model](security-model.md), guarantee 8). The actions come from
`camunda/infra-global-github-actions`, so the calling repository must allow them.

To retry a failed review, use **Re-run all jobs**. "Re-run failed jobs" does not re-run
`config`, so the `review` job gets the already-used token and fails at the unwrap.

Outputs: `selected` (passed the trigger filter), `reviewed` (a verdict was produced),
`verdict` (`AUTO_APPROVE` / `NEEDS_HUMAN`), and `escalation_type`.

The calling job must grant `contents: read`, `pull-requests: write`, `checks: read`,
`statuses: read`, and `id-token: write`. Each job in the called workflow uses only a
subset of these (the config job reads `pull-requests` to count reviews for
`triggers.max_auto_reviews`). Only the `config` job and the `decide` job, which run
no AI, use `id-token: write`. `decide` uses it only with `approval_app_vault_path`.
Keep the calling check **non-required**. In live mode, the approval step waits for
required checks, so it would wait for itself.

Copy the caller's `concurrency` group and the `review` job's `if:` from the examples.
Without them, adding any other label to a PR starts a run that cancels a review in
progress, and the new run is skipped (only `triggers.opt_in_label` requests a review),
so that commit is never reviewed. The label name in the caller must match
`triggers.opt_in_label`.

## Versioning

Pin `uses:` to the commit SHA of a release tag and keep the version as a comment
(`@<commit-sha> # vX.Y.Z`). Renovate reads the comment to classify updates, and a major
version means that callers must change something: read the **⚠ BREAKING CHANGES**
section of the [release](https://github.com/camunda/pr-review-agent/releases) first.
See [Releasing](../README.md#releasing). Scripts and prompt are
always taken from the same commit as the workflow (`job.workflow_sha`), so pinning the
workflow pins them. The team config is independent of the pin: a change takes effect
as soon as it is merged to your default branch.
