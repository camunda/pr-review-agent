#!/usr/bin/env bash
# Writes the input of a local review (local-review.sh) to ai-review/, from git:
#   local.diff         the diff from DIFF_BASE to the working tree: committed,
#                      staged, unstaged and untracked changes (.gitignore applies)
#   changed-files.txt  one line per changed file, "<path>\t<previous path or
#                      empty>", the shape gate.sh reads from CHANGED_FILES_FILE
#   local-pr.json      what `gh pr view` would give (title, body, author, labels,
#                      additions, deletions, changedFiles, baseRefOid,
#                      headRefOid), plus branch, commits, dirty, hasPullRequest
# ai-review/ and .policy/ (the review's own files) are never part of the input.
#
# The user's index is not touched: untracked files are added to a temporary copy
# of the index. External diff and textconv drivers are disabled.
#
# Requires (env): DIFF_BASE (the commit the diff starts from, usually the
# merge-base with the base branch), BASE_SHA (the base branch tip). Run from the
# repository root; ai-review/ must exist.
# Optional (env): PR_VIEW_JSON (a file with `gh pr view --json
# title,body,author,labels` output, when a PR exists), DESCRIPTION_FILE (the
# description to use when there is no PR).
# Prints "uncommitted=<n>" (files with uncommitted or untracked changes) and,
# as the last line on stdout, "changed=<n>"; 0 means nothing to review.
set -euo pipefail

: "${DIFF_BASE:?DIFF_BASE is required}" "${BASE_SHA:?BASE_SHA is required}"
[ -d ai-review ] || { echo "local-context: ai-review/ does not exist" >&2; exit 1; }

EXCLUDE=(-- . ':(exclude)ai-review' ':(exclude).policy')
DIFF_OPTS=(--no-color --no-ext-diff --no-textconv -M)

tmp_index=$(mktemp "${TMPDIR:-/tmp}/local-review-index.XXXXXX")
trap 'rm -f "$tmp_index"' EXIT
real_index=$(git rev-parse --git-path index)
if [ -f "$real_index" ]; then cp "$real_index" "$tmp_index"; else rm -f "$tmp_index"; fi

# Add everything, then drop the review's own files. (Exclude pathspecs on
# `git add` fail when those directories are git-ignored.)
GIT_INDEX_FILE="$tmp_index" git add -A .
GIT_INDEX_FILE="$tmp_index" git rm -r -q --cached --ignore-unmatch -- ai-review .policy >/dev/null
idiff() { GIT_INDEX_FILE="$tmp_index" git diff --cached "${DIFF_OPTS[@]}" "$@" "$DIFF_BASE" "${EXCLUDE[@]}"; }

idiff > ai-review/local.diff

# --name-status -z: "<status>\0<path>\0" or, for renames and copies,
# "<status>\0<old path>\0<new path>\0".
# Escaped like jq's @tsv (the gate's API input), so a path with a tab or a
# newline stays one record.
esc() { local s=${1//\\/\\\\}; s=${s//$'\t'/\\t}; s=${s//$'\n'/\\n}; s=${s//$'\r'/\\r}; printf '%s' "$s"; }
: > ai-review/changed-files.txt
while IFS= read -r -d '' status; do
  IFS= read -r -d '' first
  case "$status" in
    R*|C*) IFS= read -r -d '' second
           printf '%s\t%s\n' "$(esc "$second")" "$(esc "$first")" >> ai-review/changed-files.txt ;;
    *)     printf '%s\t\n' "$(esc "$first")" >> ai-review/changed-files.txt ;;
  esac
done < <(idiff --name-status -z)

changed=$(grep -c . ai-review/changed-files.txt || true)
read -r additions deletions < <(idiff --numstat | awk -F'\t' '
  { a += ($1 == "-" ? 0 : $1); d += ($2 == "-" ? 0 : $2) } END { print a + 0, d + 0 }')

uncommitted=$(git status --porcelain --untracked-files=all "${EXCLUDE[@]}" | grep -c . || true)
dirty=false
[ "$uncommitted" -eq 0 ] || dirty=true

pr_view='{}'
has_pr=false
if [ -n "${PR_VIEW_JSON:-}" ]; then
  pr_view=$(jq -c '{title, body, author, labels}' "$PR_VIEW_JSON")
  has_pr=true
fi
description=""
[ -z "${DESCRIPTION_FILE:-}" ] || description=$(cat "$DESCRIPTION_FILE"; printf x)
description=${description%x}

jq -n \
  --argjson view "$pr_view" \
  --argjson hasPullRequest "$has_pr" \
  --arg description "$description" \
  --arg user "$(git config user.name || true)" \
  --arg branch "$(git rev-parse --abbrev-ref HEAD)" \
  --argjson commits "$(git log --reverse --format=%s "${DIFF_BASE}..HEAD" | jq -Rn '[inputs]')" \
  --argjson dirty "$dirty" \
  --argjson additions "$additions" --argjson deletions "$deletions" \
  --argjson changedFiles "$changed" \
  --arg baseRefOid "$BASE_SHA" \
  --arg headRefOid "$(git rev-parse HEAD)" '
  {
    hasPullRequest: $hasPullRequest,
    title: ($view.title // ""),
    body: (if $hasPullRequest then ($view.body // "") else $description end),
    author: ($view.author // {login: $user}),
    labels: ($view.labels // []),
    additions: $additions, deletions: $deletions, changedFiles: $changedFiles,
    baseRefOid: $baseRefOid, headRefOid: $headRefOid,
    branch: $branch, commits: $commits, dirty: $dirty
  }' > ai-review/local-pr.json

echo "uncommitted=$uncommitted"
echo "changed=$changed"
