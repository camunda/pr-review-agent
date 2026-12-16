#!/usr/bin/env bash
# Runs one pr-review-agent review on the developer's local changes, before a PR
# exists, and prints the summary the bot would post. Advisory only: it never
# posts, labels or approves. Started by scripts/local-bootstrap.sh.
#
# It reuses the CI scripts of this checkout (AGENT_DIR): load-config.sh (team
# config from the default branch), load-policy.sh (rubric and skills at the base
# branch tip), render-prompt.sh (REVIEW_MODE=local), gate.sh (from the local
# file list), ai-review-compute-verdict.sh, ai-review-build-body.sh and
# ai-review-api-error.sh (when the agent call fails). The agent
# runs as a fresh, isolated `claude -p` with no Bash tool: its input is in files.
#
# Interface (LOCAL_REVIEW_API=1). Requires (env):
#   LOCAL_REVIEW_API  must be 1 (exit 64 otherwise)
#   AGENT_DIR         root of the pr-review-agent logic (scripts/, prompts/)
#   CONFIG_NAME       team config name, .github/pr-review-agent/<name>.yml
#   AGENT_REF_LABEL   text for the header, e.g. "af6df3e (pinned v2.1.0)"
# Optional (env):
#   BASE_BRANCH       base branch when the current branch has no open PR
#                     (default: the repository's default branch)
#   DESCRIPTION_FILE  draft PR description to review with when there is no PR
#                     (must be readable)
#   LOCAL_REVIEW_MODEL  model for the agent; wins over agent.model (the header
#                     then says the run differs from CI)
#   CLAUDE_BIN        the Claude Code binary (default: claude)
#   CLAUDE_CONFIG_DIR where the developer's Claude settings live (default:
#                     ~/.claude); their `model` is used when the config sets none
# Needs: git, gh (logged in), jq, yq v4, perl, claude (Claude Code with
# --restricted).
#
# Output: the review body on stdout (also in ai-review/body.md), logs on stderr.
# ai-review/verdict.json and the agent's session (ai-review/transcript.jsonl)
# stay for the next steps and for debugging. Exit 0 when the review is
# printed (or there is nothing to review), 1 on any failure.
set -euo pipefail

if [ "${LOCAL_REVIEW_API:-}" != 1 ]; then
  echo "local-review: unsupported LOCAL_REVIEW_API '${LOCAL_REVIEW_API:-}' (this version supports 1)" >&2
  exit 64
fi
: "${AGENT_DIR:?AGENT_DIR is required}" "${CONFIG_NAME:?CONFIG_NAME is required}" "${AGENT_REF_LABEL:?AGENT_REF_LABEL is required}"
CLAUDE_BIN="${CLAUDE_BIN:-claude}"
S="${AGENT_DIR}/scripts"

die() { echo "local-review: $*" >&2; exit 1; }

[ -z "${DESCRIPTION_FILE:-}" ] || [ -r "$DESCRIPTION_FILE" ] \
  || die "cannot read the description file '${DESCRIPTION_FILE}'"
# The agent runs in restricted mode (see step 6); older Claude Code lacks it.
"$CLAUDE_BIN" --help 2>/dev/null | grep -q -- '--restricted' \
  || die "this Claude Code has no --restricted mode, which local review needs; update Claude Code (claude update)"

# shellcheck source=local-fetch.sh
. "$(dirname "${BASH_SOURCE[0]}")/local-fetch.sh"

top=$(git rev-parse --show-toplevel 2>/dev/null) || die "not inside a git repository"
cd "$top"
REPO_ROOT=$PWD

# One review per checkout: two runs would share ai-review/ and .policy/. The
# lock lives in this worktree's git directory and holds the owner's pid.
LOCK=$(git rev-parse --git-path local-review.lock)
case "$LOCK" in /*) ;; *) LOCK="$REPO_ROOT/$LOCK" ;; esac
take_lock() { mkdir "$LOCK" 2>/dev/null && echo "$$" > "$LOCK/pid"; }
lock_owner() { cat "$LOCK/pid" 2>/dev/null || true; }
running() { die "another local review is running in this checkout${1:+ (pid $1)}; wait for it, or remove $LOCK if none runs"; }
if ! take_lock; then
  lock_pid=$(lock_owner)
  if [ -z "$lock_pid" ] || kill -0 "$lock_pid" 2>/dev/null; then running "$lock_pid"; fi
  # The lock of a run that no longer exists. Only one run may take it over: the
  # guard directory serializes the takeover, and the owner is read again under
  # it, because another run may have taken the lock over in the meantime.
  mkdir "$LOCK.takeover" 2>/dev/null \
    || die "another local review is starting in this checkout; try again, or remove $LOCK.takeover if none runs"
  if [ "$(lock_owner)" != "$lock_pid" ]; then
    rmdir "$LOCK.takeover"
    running "$(lock_owner)"
  fi
  rm -rf "$LOCK"
  take_lock || { rmdir "$LOCK.takeover"; die "could not lock this checkout ($LOCK)"; }
  rmdir "$LOCK.takeover"
fi
WORK="" own_policy=false
cleanup() {
  [ -z "$WORK" ] || rm -rf "$WORK"
  # .policy/ is ours once the check below passed, even when load-policy.sh
  # failed before the marker was written.
  [ "$own_policy" = false ] || rm -rf "${REPO_ROOT}/.policy"
  # Only our own lock: never one that another run holds.
  [ "$(lock_owner)" != "$$" ] || rm -rf "$LOCK"
}
trap cleanup EXIT

# ai-review/ and .policy/ are ours only when they carry our marker (or do not
# exist): a repository may have its own directories with these names.
MARKER=.local-review
ours() { [ ! -e "$1" ] || [ -f "$1/$MARKER" ]; }
ours ai-review || die "ai-review/ exists and was not created by local review; move it away and run again"
ours .policy || die ".policy/ exists and was not created by local review; move it away and run again"
own_policy=true

WORK=$(mktemp -d "${TMPDIR:-/tmp}/local-review.XXXXXX")
export RUNNER_TEMP="$WORK"

# Output of an earlier run must never be mistaken for this one.
rm -rf ai-review
mkdir ai-review
touch "ai-review/$MARKER"

exclude_file=$(git rev-parse --git-path info/exclude)
mkdir -p "$(dirname "$exclude_file")"
touch "$exclude_file"
# A file without a final newline would join our first line to its last one.
[ ! -s "$exclude_file" ] || [ -z "$(tail -c 1 "$exclude_file")" ] || echo >> "$exclude_file"
for line in /ai-review/ /.policy/; do
  grep -qxF "$line" "$exclude_file" || echo "$line" >> "$exclude_file"
done

# --- 1. Repository facts and base branch -------------------------------------
repo_json=$(gh repo view --json nameWithOwner,defaultBranchRef,url) \
  || die "gh repo view failed; is gh installed and logged in (gh auth login)?"
GITHUB_REPOSITORY=$(jq -r '.nameWithOwner' <<<"$repo_json")
DEFAULT_BRANCH=$(jq -r '.defaultBranchRef.name' <<<"$repo_json")
GH_TOKEN=$(gh auth token) || die "gh auth token failed; run gh auth login"
export GITHUB_REPOSITORY DEFAULT_BRANCH GH_TOKEN

pr_view_file=""
# Look the PR up by branch name in the repository that gh repo view resolved.
# A plain `gh pr view` resolves the repository from the git remotes and finds
# no PR when they name it differently (for example origin with an old name,
# the branch remote with the new one). Only an OPEN PR from this repository
# counts: a merged PR of a reused branch name must not lend its base or its
# description (for example a manual-testing confirmation), and neither may a
# fork PR that happens to use the same branch name.
# A failed lookup stops the run: guessing "no PR" would review against the wrong
# base and without the PR description.
branch=$(git symbolic-ref --quiet --short HEAD || true)
if [ -n "$branch" ]; then
  gh pr list --repo "$GITHUB_REPOSITORY" --head "$branch" --state open \
    --json baseRefName,title,body,author,labels,state,isCrossRepository > "$WORK/pr-list.json" 2> "$WORK/pr-list.err" \
    || die "could not look up the open PR of '${branch}' (gh pr list): $(cat "$WORK/pr-list.err")"
fi
if [ -n "$branch" ] \
    && jq -e 'first(.[] | select(.state == "OPEN" and (.isCrossRepository | not)))' \
         "$WORK/pr-list.json" > "$WORK/pr-view.json" 2>/dev/null; then
  pr_view_file="$WORK/pr-view.json"
  base=$(jq -r '.baseRefName' "$pr_view_file")
  echo "local-review: open PR found, reviewing against its base '$base'" >&2
else
  base="${BASE_BRANCH:-$DEFAULT_BRANCH}"
fi
git check-ref-format "refs/heads/$base" || die "invalid base branch '$base'"

fetch_branch "$base" "$(jq -r '.url // ""' <<<"$repo_json")" || die "could not fetch the base branch '${base}'"
BASE_SHA=$(git rev-parse --verify "refs/local-review/${base}^{commit}")
DIFF_BASE=$(git merge-base "$BASE_SHA" HEAD) || die "no merge-base between HEAD and the base branch '${base}'"

# --- 2. Config (default branch, like CI) -------------------------------------
CONFIG_FILE="$WORK/config.json"
RESOLVED_CONFIG="$CONFIG_FILE" GITHUB_OUTPUT="$WORK/config.out" CONFIG_NAME="$CONFIG_NAME" AGENT_DIR="$AGENT_DIR" \
  bash "$S/load-config.sh" >&2 || die "could not load the team config '${CONFIG_NAME}'"
[ -f "$CONFIG_FILE" ] || die "no config '.github/pr-review-agent/${CONFIG_NAME}.yml' on ${GITHUB_REPOSITORY}@${DEFAULT_BRANCH}"
config_model=$(jq -r '.agent.model // ""' "$CONFIG_FILE")
# The agent gets the same time limit as the CI job (agent.timeout_minutes).
# jq, not $(( )): the config allows a fractional number of minutes.
timeout_s=${LOCAL_REVIEW_TIMEOUT_SECONDS:-$(jq -r '(.agent.timeout_minutes // 15) * 60 | floor' "$CONFIG_FILE")}
[[ "$timeout_s" =~ ^[1-9][0-9]*$ ]] || die "invalid agent time limit '${timeout_s}'"

# Model: --model (LOCAL_REVIEW_MODEL) > agent.model > the developer's Claude
# settings > the CLI default. The nested session loads no settings files
# (--restricted) and gets no inherited ANTHROPIC_MODEL, so the user's default
# model is passed explicitly.
user_settings="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json"
user_model=""
[ ! -f "$user_settings" ] || user_model=$(jq -r '.model // "" | strings' "$user_settings" 2>/dev/null || true)
no_config_model="may differ from CI: the config sets no agent.model"
if [ -n "${LOCAL_REVIEW_MODEL:-}" ]; then
  model=$LOCAL_REVIEW_MODEL
  if [ "$model" = "$config_model" ]; then
    model_note=""
  elif [ -n "$config_model" ]; then
    model_note="⚠️ model ${model} (from --model); differs from CI: the config sets ${config_model}"
  else
    model_note="⚠️ model ${model} (from --model); ${no_config_model}"
  fi
elif [ -n "$config_model" ]; then
  model=$config_model model_note=""
elif [ -n "$user_model" ]; then
  model=$user_model model_note="⚠️ model ${model} (from your Claude settings); ${no_config_model}"
else
  model="" model_note="⚠️ model ${no_config_model}"
fi
model_re='^[][A-Za-z0-9._:-]{1,100}$'
[ -z "$model" ] || [[ "$model" =~ $model_re ]] || die "invalid model '${model}'"

# --- 3. Policy (base branch tip, like CI) -------------------------------------
# load-policy.sh falls back to the default branch for a file missing at the base;
# fetch it here (from the repository gh selects), not in load-policy.sh.
fetch_branch "$DEFAULT_BRANCH" "$(jq -r '.url // ""' <<<"$repo_json")" \
  || die "could not fetch the default branch '${DEFAULT_BRANCH}'"
DEFAULT_SHA=$(git rev-parse --verify "refs/local-review/${DEFAULT_BRANCH}^{commit}")
CONFIG_FILE="$CONFIG_FILE" AGENT_DIR="$AGENT_DIR" BASE_SHA="$BASE_SHA" DEFAULT_BRANCH="$DEFAULT_BRANCH" \
  LOAD_POLICY_SKIP_FETCH=1 LOAD_POLICY_DEFAULT_SHA="$DEFAULT_SHA" bash "$S/load-policy.sh" >&2 || die "could not load the review policy"
touch ".policy/$MARKER"

# --- 4. Review input ------------------------------------------------------------
ctx_out=$(DIFF_BASE="$DIFF_BASE" BASE_SHA="$BASE_SHA" PR_VIEW_JSON="$pr_view_file" \
  DESCRIPTION_FILE="${DESCRIPTION_FILE:-}" bash "$S/local-context.sh") || die "could not collect the local changes"
# The gate reads a copy: the agent can edit files below ai-review/.
cp ai-review/changed-files.txt "$WORK/changed-files.txt"
uncommitted=$(sed -n 's/^uncommitted=//p' <<<"$ctx_out")
uncommitted=${uncommitted:-0}
# Read before the agent runs: it can edit files below ai-review/.
# An open PR's description counts also when it is empty: CI checks it as it is.
has_description=$(jq -r 'if .hasPullRequest or (.body // "") != "" then "true" else "false" end' ai-review/local-pr.json)
if [ -n "$pr_view_file" ] && [ -n "${DESCRIPTION_FILE:-}" ]; then
  echo "local-review: the open PR's description is reviewed; --description is ignored" >&2
fi
if [ "$(tail -n1 <<<"$ctx_out")" = "changed=0" ]; then
  echo "Nothing to review: no changes against ${base}."
  exit 0
fi

# --- 5. Prompt --------------------------------------------------------------------
REVIEW_MODE=local PR_NUMBER=local PROMPT_FILE="$WORK/prompt.md" CONFIG_FILE="$CONFIG_FILE" AGENT_DIR="$AGENT_DIR" \
  bash "$S/render-prompt.sh" >&2 || die "could not render the prompt"

# --- 6. Agent: fresh session, restricted, no Bash, no hooks -------------------
# --tools removes every other built-in tool. --restricted loads no user, project
# or local settings file, so the reviewed branch's .claude/settings.json can
# neither allow more writes nor add hooks or an apiKeyHelper; it also keeps the
# file tools inside the repository and refuses writes to settings and git files.
# User settings (for example auth through `env` or apiKeyHelper) do not apply
# either; only the model is taken over (above). The agent gets no GitHub token.
claude_args=(
  -p "$(cat "$WORK/prompt.md")"
  --tools "Read,Grep,Glob,Edit,Write"
  --allowedTools "Read,Grep,Glob,Edit(ai-review/**)"
  --disallowedTools "Read(//proc/**)"
  --permission-mode default
  --restricted
  --strict-mcp-config
  --settings '{"disableAllHooks":true}'
  --output-format stream-json --verbose
)
[ -z "$model" ] || claude_args+=(--model "$model")
echo "local-review: running the review agent (this can take several minutes; agent time limit ${timeout_s}s)" >&2
set +e
# perl's alarm survives the exec: the agent gets SIGALRM (exit 142) at the limit.
perl -e '$t = shift; alarm $t; exec @ARGV or die "exec: $!\n"' "$timeout_s" \
  env -u ANTHROPIC_MODEL -u GH_TOKEN -u GITHUB_TOKEN "$CLAUDE_BIN" "${claude_args[@]}" > ai-review/transcript.jsonl
rc=$?
set -e
[ "$rc" -ne 142 ] || die "the review agent hit the time limit of ${timeout_s}s (agent.timeout_minutes); see ai-review/transcript.jsonl"
# Like the CI step "Report an Anthropic API error from the session transcript":
# the status code, the error type and a fixed hint, when the session failed.
api_error() {
  local line
  line=$(EXECUTION_FILE="$REPO_ROOT/ai-review/transcript.jsonl" LOCAL_REVIEW=true bash "$S/ai-review-api-error.sh" 2>/dev/null || true)
  [ -z "$line" ] || echo "local-review: $line" >&2
}
[ "$rc" -eq 0 ] || { api_error; die "claude exited with $rc; see ai-review/transcript.jsonl"; }
[ -s ai-review/verdict.json ] || { api_error; die "the agent wrote no ai-review/verdict.json; see ai-review/transcript.jsonl"; }

EXECUTION_FILE="$REPO_ROOT/ai-review/transcript.jsonl" GITHUB_OUTPUT="$WORK/run-info.out" bash "$S/ai-review-run-info.sh" >&2 || true
run_info() { sed -n "s/^$1=//p" "$WORK/run-info.out" 2>/dev/null | head -n1; }

# --- 7. Deterministic gate -------------------------------------------------------
CONFIG_FILE="$CONFIG_FILE" CHANGED_FILES_FILE="$WORK/changed-files.txt" GITHUB_OUTPUT="$WORK/gate.out" \
  bash "$S/gate.sh" >&2 || die "the escalation gate failed"
gate() { sed -n "s/^$1=//p" "$WORK/gate.out" | head -n1; }

# --- 8. Verdict and body ------------------------------------------------------------
mkdir -p "$WORK/decide/ai-review"
cp ai-review/verdict.json "$WORK/decide/ai-review/verdict.json"
# `|| die` after the subshell turns off errexit inside it, so each step
# checks its own result.
(
  cd "$WORK/decide" || exit 1
  GATE_ESCALATE=$(gate escalate) GATE_REASON=$(gate reason) GATE_MATCH=$(gate match) GATE_MATCHES=$(gate matches) \
  SHADOW_MODE=true LOCAL_REVIEW=true CONFIG_SHADOW_MODE=$(jq -r '.shadow_mode' "$CONFIG_FILE") \
  LOCAL_HAS_DESCRIPTION="$has_description" \
  RUBRIC_FILE="$REPO_ROOT/.policy/rubric.md" CONFIG_NAME="$CONFIG_NAME" \
  GITHUB_OUTPUT="$WORK/final.out" bash "$S/ai-review-compute-verdict.sh" >&2 || exit 1
  # No calibration marker: nothing is posted.
  : > summary-marker.md
  FOLD_INLINE=true WITH_EXTRAS=true SHOW_TIP=false LOCAL_REVIEW=true \
  CONFIG_MODEL="$config_model" AGENT_MODEL=$(run_info model) AGENT_CLAUDE_CODE_VERSION=$(run_info claude_code_version) \
  AGENT_COST_USD=$(run_info cost_usd) bash "$S/ai-review-build-body.sh" > "$WORK/body.md" || exit 1
) || die "could not build the review summary"

{
  echo "Local review · config ${CONFIG_NAME} · pr-review-agent ${AGENT_REF_LABEL} · base ${base}"
  [ -z "$model_note" ] || echo "$model_note"
  [ "$uncommitted" -eq 0 ] || echo "📝 includes ${uncommitted} uncommitted or untracked file$([ "$uncommitted" -eq 1 ] || echo s); CI reviews only pushed commits"
  echo
  cat "$WORK/body.md"
} > ai-review/body.md
cat ai-review/body.md
