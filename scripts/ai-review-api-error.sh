#!/usr/bin/env bash
# Reports why the agent's session failed at the Anthropic API (for example an
# invalid key), so the job log says it without a download of the transcript.
#
# Input (env): EXECUTION_FILE, the session transcript (the workflow passes the
# masked copy). It is a JSON array of transcript entries (a stream of JSON
# values is accepted too, as in local review). It reads the last `result`
# entry. When that entry has `is_error: true`, it reads `api_error_status` and
# `api_error_type`.
# LOCAL_REVIEW=true (env, optional): local review wording, plain text without
# a workflow command and no job summary.
# GITHUB_STEP_SUMMARY (env, optional): the job summary gets the same line.
#
# Output (stdout), only when the session ended with an error, for example
#   ::error::Anthropic API call failed: 401 authentication_error. Check the ...
# The line holds only the status code, the error type and a fixed hint per
# type. It never echoes free text from the transcript (`result` can hold model
# output, and `::` in it could start a workflow command). A status or type that
# does not match its strict pattern is left out. These patterns cannot match
# an Anthropic key or a GitHub token, so the values need no second mask.
#
# Never fails: a missing or broken transcript, or no error, prints nothing
# about an error and exits 0. It only adds information to a failed run.
set -uo pipefail

local_review=false
[ "${LOCAL_REVIEW:-}" != true ] || local_review=true

file="${EXECUTION_FILE:-}"
if [ -z "$file" ] || [ ! -f "$file" ] || [ -L "$file" ]; then
  [ "$local_review" = true ] || echo "No session transcript; nothing to report about the API call."
  exit 0
fi

# One line of three `|`-separated fields: is_error, status, type. jq keeps
# only values that match the patterns below, so no field can hold a `|` or a
# newline. bash checks them again.
fields=$(jq -rn '
  [inputs | if type == "array" then .[] else . end | objects] as $e
  | ([$e[] | select(.type == "result")] | last // {}) as $r
  | def str: if type == "string" or type == "number" then tostring else "" end;
    def only(re): str | if test(re) then . else "" end;
    [($r.is_error == true | tostring),
     ($r.api_error_status | only("^[1-5][0-9]{2}$")),
     ($r.api_error_type | only("^[a-z][a-z_]{0,63}$"))]
  | join("|")' "$file" 2>/dev/null) || fields=""
IFS='|' read -r is_error status type <<<"$fields" || true

if [ "${is_error:-}" != true ]; then
  [ "$local_review" = true ] || echo "The session transcript shows no API error."
  exit 0
fi

[[ "${status:-}" =~ ^[1-5][0-9]{2}$ ]] || status=""
[[ "${type:-}" =~ ^[a-z][a-z_]{0,63}$ ]] || type=""

if [ "$local_review" = true ]; then
  details="see ai-review/transcript.jsonl"
  retry="Run the local review again later."
  key="Check the API key or the login that Claude Code uses (ANTHROPIC_API_KEY, or claude /login)."
else
  details="see the session transcript artifact (ai-review-session)"
  retry='Retry later with "Re-run all jobs".'
  key="Check the API key at the configured Vault path (vault.anthropic_api_key.path in the team config), and replace it if it is invalid or revoked."
fi

case "$type" in
  authentication_error) hint="$key" ;;
  permission_error) hint="The API key has no access to this workspace or model. Check the key's workspace and the model (agent.model)." ;;
  not_found_error) hint="Check the model name (agent.model)." ;;
  invalid_request_error) hint="The API rejected the request (for example an unknown model or no credit left); ${details}." ;;
  rate_limit_error) hint="The API key hit a rate limit. ${retry}" ;;
  overloaded_error) hint="The Anthropic API is overloaded. ${retry}" ;;
  api_error) hint="The Anthropic API had an internal error. ${retry}" ;;
  *) hint="For details, ${details}." ;;
esac

if [ -n "$status" ] || [ -n "$type" ]; then
  code="${status}${status:+${type:+ }}${type}"
  message="Anthropic API call failed: ${code}. ${hint}"
else
  message="The agent session ended with an error, with no API error status in the transcript. For details, ${details}."
fi

if [ "$local_review" = true ]; then
  echo "$message"
  exit 0
fi

echo "::error::${message}"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  printf '### AI review: agent call failed\n\n%s\n' "$message" >> "$GITHUB_STEP_SUMMARY" || true
fi
exit 0
