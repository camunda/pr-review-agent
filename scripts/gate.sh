#!/usr/bin/env bash
# Deterministic escalation gate. Re-derives the hard escalation rules from the
# PR's changed-file list, independently of the agent: the agent's verdict can
# only ever be DOWNGRADED to NEEDS_HUMAN here, never upgraded. No LLM involved.
#
# Rules come from the resolved central config (`escalation.effective_rules`:
# built-in rules first, then the team's own). Patterns use bash glob semantics
# matched against the repo-relative path — `*` also matches `/`, so
# `restapi/db/*` covers every file below restapi/db/.
#
# `escalate`/`reason`/`match` name the first match only: the first changed file
# that matches a rule, and the first rule it matches. `matches` lists EVERY
# matched rule, in config order, with up to GATE_FILES_PER_RULE files each, so
# the review summary can show the author all of them at once. It is a one-line
# JSON array: [{"reason": "...", "files": ["..."], "more": N}].
#
# Both the new and the OLD path of a renamed file are checked: moving a file out
# of a protected path (e.g. a review skill or the caller workflow) is a change
# to that path. The PR files API caps at 3000 files, so a PR at that cap fails
# closed instead of being checked against a truncated list.
#
# Requires (env): PR, CONFIG_FILE (resolved config JSON), GH_TOKEN; GH_REPO when
# the working directory is not a checkout of the reviewed repo.
# Optional (env): CHANGED_FILES_FILE, a file with one line per changed file,
# "<path>\t<previous path or empty>" (the shape the API query below gives). When
# it is set, the list is read from it, PR and GH_TOKEN are not needed and gh is
# not called (local review: the files come from git, see local-context.sh).
# Writes escalate/reason/match/matches to $GITHUB_OUTPUT.
set -euo pipefail

[ -n "${CHANGED_FILES_FILE:-}" ] || : "${PR:?PR is required}"
: "${CONFIG_FILE:?CONFIG_FILE is required}"

GATE_FILES_PER_RULE=5

# Fail closed: unreadable rules or an unreadable diff must escalate, not pass.
fail_closed() {
  echo "::warning::gate: $1 — escalating to a human."
  {
    echo "escalate=true"
    echo "reason=gate error"
    echo "match="
    echo 'matches=[{"reason":"gate error","files":[],"more":0}]'
  } >> "$GITHUB_OUTPUT"
  exit 0
}

rules_tsv=$(jq -r '.escalation.effective_rules[] | .reason as $r | .paths[] | [$r, .] | @tsv' "$CONFIG_FILE") \
  || fail_closed "could not read escalation rules"
rule_order=$(jq -c '[.escalation.effective_rules[].reason]' "$CONFIG_FILE") \
  || fail_closed "could not read escalation rules"
# One line per changed file: "<path>\t<previous path or empty>".
if [ -n "${CHANGED_FILES_FILE:-}" ]; then
  pairs=$(cat "$CHANGED_FILES_FILE") || fail_closed "could not read CHANGED_FILES_FILE"
else
  pairs=$(gh api --paginate "repos/{owner}/{repo}/pulls/${PR}/files" \
    --jq '.[] | [.filename, (.previous_filename // "")] | @tsv') \
    || fail_closed "could not list changed files"
  [ "$(grep -c . <<<"$pairs")" -lt 3000 ] || fail_closed "PR has 3000+ changed files (API limit)"
fi
files=$(cut -f1 <<<"$pairs"; cut -f2 <<<"$pairs")

reasons=()
pats=()
while IFS=$'\t' read -r r pat; do
  [ -z "$pat" ] && continue
  reasons+=("$r")
  pats+=("$pat")
done <<<"$rules_tsv"

escalate=false
reason=""
match=""
# One line per (rule, file) hit: "<reason>\t<file>". The file list comes from
# @tsv above, so a filename holds no raw tab or newline.
hits=""
if [ "${#pats[@]}" -gt 0 ]; then
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    i=0
    while [ "$i" -lt "${#pats[@]}" ]; do
      # Unquoted pattern on the right of == is a glob match (intended); $f is data.
      # shellcheck disable=SC2053
      if [[ "$f" == ${pats[$i]} ]]; then
        if [ "$escalate" = false ]; then
          escalate=true; reason="${reasons[$i]}"; match="$f"
        fi
        hits+="${reasons[$i]}"$'\t'"${f}"$'\n'
      fi
      i=$((i + 1))
    done
  done <<<"$files"
fi

# Group the hits by rule reason: rules in config order, files in diff order,
# each list without duplicates and capped. jq -c keeps the JSON on one line, so
# a filename cannot break out of its $GITHUB_OUTPUT entry.
# shellcheck disable=SC2016  # $x/$r/$fs/$hits are jq variables.
matches=$(printf '%s' "$hits" | jq -Rnc \
  --argjson cap "$GATE_FILES_PER_RULE" \
  --argjson order "$rule_order" '
  def ordered_unique: reduce .[] as $x ([]; if any(.[]; . == $x) then . else . + [$x] end);
  [inputs | select(length > 0) | split("\t") | {r: .[0], f: (.[1:] | join("\t"))}] as $hits
  | [ ($order | ordered_unique)[] as $r
      | ([$hits[] | select(.r == $r) | .f] | ordered_unique) as $fs
      | select($fs | length > 0)
      | {reason: $r, files: $fs[0:$cap], more: ([($fs | length) - $cap, 0] | max)} ]
') || fail_closed "could not group the matched rules"

if [ "$escalate" = true ]; then
  echo "gate: escalating on '$match' ($reason)"
  jq -r '.[] | "gate: rule \(.reason | @json) matches \(.files | length) file(s)\(if .more > 0 then " and \(.more) more" else "" end)"' <<<"$matches"
fi
# reason is a trusted label from the central config; match is a PR filename
# (attacker-controlled): strip newlines so it cannot inject into $GITHUB_OUTPUT.
match=$(printf '%s' "$match" | tr -d '\n\r')
{
  echo "escalate=$escalate"
  echo "reason=$reason"
  echo "match=$match"
  echo "matches=$matches"
} >> "$GITHUB_OUTPUT"
