#!/usr/bin/env bash
# Decides whether this pull_request event should be reviewed at all. Pure
# function of the event payload and the resolved config, so it is unit-tested
# rather than living in a job-level `if:` expression.
#
# Review when ALL hold:
#   - the event is `pull_request` (never pull_request_target: the review job
#     checks out PR code while holding the Anthropic key);
#   - the PR is ready for review, OR it carries the opt-in label, OR the config
#     sets triggers.review_drafts;
#   - the PR comes from the same repository (fork PRs get no Vault secrets);
#   - the PR author is not in triggers.skip_authors (matched on the PR author,
#     not github.actor, so a human pushing to a bot's PR keeps it skipped);
#   - a `labeled` event is for the opt-in label (any other label is ignored, so
#     adding e.g. the needs-human label does not trigger a second review);
#   - the actor (GITHUB_ACTOR) is a human or is in agent.allowed_bots. This is
#     the check claude-code-action makes before it runs, on the same login, and
#     it fails the job for any other bot. Skipping here instead keeps a bot push
#     to a PR (or a bot adding a label) from turning the run red. An Actions
#     re-run keeps the original actor, so it would fail the same way; adding
#     the opt-in label (a human actor) requests a review. A login is a bot when
#     it ends in `[bot]`, or when the event's sender is that login and its type
#     is not `User` (the action reads the same account type). Logins compare
#     case-insensitively and without the `[bot]` suffix, as in the action;
#   - the PR has not reached triggers.max_auto_reviews (when set). The count is
#     the number of earlier agent reviews of THIS config on the PR, read from the
#     `<!-- ai-review verdict= ... config=NAME -->` marker on github-actions[bot]
#     reviews and on reviews of GitHub Apps (with `approval_app_vault_path` the
#     approving review comes from the App; its login is not known here). Only
#     bot accounts count: a person who quotes the marker never does, and a
#     foreign bot with the marker can only use up the budget, never raise it.
#     Two configs in one repository (two teams) each get their own budget,
#     because a review counts only for the config in its marker. A review
#     whose marker has no `config=` (posted before the marker carried it)
#     counts toward every config, so the cap never loosens on PRs that are
#     already in flight. A manual request (a `labeled` event for the
#     opt-in label) and an Actions re-run (GITHUB_RUN_ATTEMPT > 1) are never
#     capped. If the reviews cannot be listed the cap is not enforced: a broken
#     lookup must not block a review.
#
# Requires (env): GITHUB_EVENT_NAME, GITHUB_EVENT_PATH, GITHUB_REPOSITORY,
# CONFIG_FILE. GITHUB_ACTOR is set by the runner; when it is empty the actor
# check is not made. Needs GH_TOKEN (pull-requests: read) only when a cap is set.
# Optional (env): CONFIG_NAME, the name of the team config (the workflow's
# `config` input). When it is empty every review counts, as before per-config caps.
# Writes run=true|false and skip_reason to $GITHUB_OUTPUT, plus cap_reached=true
# and review_count when the cap is what stopped the run.
set -euo pipefail

: "${CONFIG_FILE:?CONFIG_FILE is required}"

out() {
  echo "run=$1" >> "$GITHUB_OUTPUT"
  echo "skip_reason=$2" >> "$GITHUB_OUTPUT"
  if [ "$1" = true ]; then echo "should-review: yes"; else echo "should-review: skipping ($2)"; fi
  exit 0
}

[ "${GITHUB_EVENT_NAME:-}" = "pull_request" ] || out false "unsupported event '${GITHUB_EVENT_NAME:-}' (only pull_request)"

decision=$(jq -r --slurpfile cfg "$CONFIG_FILE" --arg repo "$GITHUB_REPOSITORY" \
    --arg actor "${GITHUB_ACTOR:-}" '
  def botname: ascii_downcase | sub("\\[bot\\]$"; "");
  ($cfg[0].triggers) as $t
  | ([$cfg[0].agent.allowed_bots[]? | botname]) as $allowed_bots
  | .pull_request as $pr
  | ($actor != ""
     and (($actor | ascii_downcase | endswith("[bot]"))
          or (((.sender.login // "") | ascii_downcase) == ($actor | ascii_downcase)
              and (.sender.type // "User") != "User"))
    ) as $bot_actor
  | ([$pr.labels[]?.name] | index($t.opt_in_label) != null) as $opted_in
  | if (.action == "labeled") and (.label.name != $t.opt_in_label) then
      "false\tlabeled with a label other than \($t.opt_in_label)"
    elif ($pr.head.repo.full_name // "") != $repo then
      "false\tfork pull request"
    elif ($t.skip_authors | index($pr.user.login)) != null then
      "false\tauthor \($pr.user.login) is in skip_authors"
    elif ($pr.draft == true) and ($opted_in | not) and ($t.review_drafts | not) then
      "false\tdraft without the \($t.opt_in_label) label"
    elif $bot_actor and ($allowed_bots | index($actor | botname) | not) then
      "false\tbot actor \($actor) is not in agent.allowed_bots (add the \($t.opt_in_label) label to request a review)"
    else
      "true\t"
    end' "$GITHUB_EVENT_PATH")

run="${decision%%$'\t'*}"
reason="${decision#*$'\t'}"

if [ "$run" = true ]; then
  cap=$(jq -r '.triggers.max_auto_reviews // 0' "$CONFIG_FILE")
  manual=$(jq -r '.action == "labeled"' "$GITHUB_EVENT_PATH")
  if [ "$cap" -gt 0 ] && [ "$manual" != true ] && [ "${GITHUB_RUN_ATTEMPT:-1}" -le 1 ]; then
    pr=$(jq -r '.pull_request.number' "$GITHUB_EVENT_PATH")
    reviews_err=$(mktemp)
    if reviews=$(gh api --paginate --slurp -H 'Accept: application/vnd.github+json' \
        "repos/${GITHUB_REPOSITORY}/pulls/${pr}/reviews?per_page=100" 2>"$reviews_err"); then
      # The config is read from the LAST summary marker in the body (the trusted
      # one is always the last line). No `config=` attribute means a legacy
      # review: it counts for every config. A body that has the marker prefix
      # but no closing `-->` is treated the same way.
      count=$(jq --arg cfg "${CONFIG_NAME:-}" '
        [.[][] | select(.user.login == "github-actions[bot]"
                        or ((.user.type // "") == "Bot" and ((.user.login // "") | endswith("[bot]"))))
         | select((.body // "") | contains("<!-- ai-review verdict="))
         | ([.body | scan("<!-- ai-review verdict=[^>]*-->")] | last // "") as $marker
         | ([$marker | capture(" config=(?<c>[^ >]+)") | .c][0] // "") as $c
         | select($cfg == "" or $c == "" or $c == $cfg)] | length' <<<"$reviews") || count=""
    else
      count=""
    fi
    if [ -z "$count" ]; then
      echo "::warning::pr-review-agent: could not count earlier reviews, so triggers.max_auto_reviews is not enforced for this run: $(head -c 300 "$reviews_err")"
    elif [ "$count" -ge "$cap" ]; then
      {
        echo "cap_reached=true"
        echo "review_count=$count"
      } >> "$GITHUB_OUTPUT"
      out false "auto-review cap reached (${count}/${cap})"
    fi
  fi
fi

out "$run" "$reason"
