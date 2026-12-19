#!/usr/bin/env bash
# Waits until every REQUIRED check of the PR's head commit has finished. Exits 0
# when all of them passed, 1 as soon as one failed, when none is reported, or
# when the checks cannot be read (fail closed). "Required" comes from branch
# protection and rulesets, which the PR author cannot change.
#
# This replaces `gh pr checks --required --watch --fail-fast`. gh also reads the
# workflow run of each check, which needs `actions: read`; the decide job has
# only `checks: read` and `statuses: read`, so gh failed with "Resource not
# accessible by integration". This query reads only what those two allow.
#
# Same rules as gh: per check name the latest run counts; SUCCESS, NEUTRAL and
# SKIPPED pass; every other conclusion fails. A required check that has not
# started yet is not reported, so the commit is judged on the checks that are.
# Reads at most the first 100 checks of the commit.
#
# Expects: PR and GH_REPO (or GITHUB_REPOSITORY). Optional: CHECKS_POLL_INTERVAL
# in seconds (default 30). The job's timeout limits the wait.
set -euo pipefail

: "${PR:?PR is required}"
repo="${GH_REPO:-${GITHUB_REPOSITORY:?GH_REPO or GITHUB_REPOSITORY is required}}"
interval="${CHECKS_POLL_INTERVAL:-30}"

# shellcheck disable=SC2016 # GraphQL variables, not shell expansions.
query='query($owner: String!, $repo: String!, $pr: Int!) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $pr) {
      commits(last: 1) { nodes { commit { statusCheckRollup { contexts(first: 100) { nodes {
        __typename
        ... on CheckRun { name status conclusion startedAt isRequired(pullRequestNumber: $pr) }
        ... on StatusContext { context state createdAt isRequired(pullRequestNumber: $pr) }
      } } } } } }
    }
  }
}'

# One line: pass | pending | none | fail <names>
# shellcheck disable=SC2016
summarize='
  [.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts.nodes[]?
   | select(.isRequired == true)
   | if .__typename == "CheckRun" then
       {name: .name, at: (.startedAt // ""),
        s: (if .status != "COMPLETED" then "pending"
            elif ((.conclusion // "") | IN("SUCCESS", "NEUTRAL", "SKIPPED")) then "pass"
            else "fail" end)}
     else
       {name: .context, at: (.createdAt // ""),
        s: (if .state == "SUCCESS" then "pass"
            elif ((.state // "") | IN("PENDING", "EXPECTED")) then "pending"
            else "fail" end)}
     end]
  | group_by(.name) | map(max_by(.at))
  | if length == 0 then "none"
    elif any(.s == "fail") then "fail " + ([.[] | select(.s == "fail") | .name] | join(", "))
    elif any(.s == "pending") then "pending"
    else "pass" end'

err=$(mktemp)
trap 'rm -f "$err"' EXIT
while true; do
  if ! res=$(gh api graphql -F owner="${repo%%/*}" -F repo="${repo#*/}" -F pr="$PR" -f query="$query" 2>"$err"); then
    echo "Could not read the checks: $(head -c 300 "$err")"
    exit 1
  fi
  state=$(jq -r "$summarize" <<<"$res")
  case "$state" in
    pass) echo "All required checks passed."; exit 0 ;;
    none) echo "No required checks are reported for this commit."; exit 1 ;;
    fail*) echo "Required check failed: ${state#fail }."; exit 1 ;;
    *) echo "Required checks are still running."; sleep "$interval" ;;
  esac
done
