#!/usr/bin/env bash
# Reads the model, the Claude Code version and the estimated cost of the review
# from the agent's session transcript, for the footer of the review comment
# (ai-review-footer.sh).
#
# Input (env): EXECUTION_FILE, the session transcript (the workflow passes the
# masked copy). It is a JSON array of transcript entries (a stream of JSON
# values is accepted too). It reads:
#   - `model` and `claude_code_version` from the first `system`/`init` entry
#   - `total_cost_usd` from the last `result` entry
# ANTHROPIC_API_KEY and GITHUB_TOKEN (env, optional) are the literal secret
# values to mask, as for ai-review-mask-session.sh.
# Writes `model`, `claude_code_version` and `cost_usd` to $GITHUB_OUTPUT. A
# value that is missing or not plain is written as an empty string.
#
# The transcript mask works on plain text, so a `\uXXXX`-escaped secret gets
# through it, and jq decodes it here. So the DECODED values are masked again
# (ai-review-mask-session.sh FILE, which masks decoded JSON) before anything
# is logged or written; a redacted value then fails the patterns below. If that
# masking fails, all values are dropped.
#
# Never fails: a missing or broken transcript (for example after a timeout)
# gives empty outputs. The values are untrusted (the agent ran on this runner,
# see docs/security-model.md); the decide job validates them again before use.
set -uo pipefail

model=""
version=""
cost=""

if [ -n "${EXECUTION_FILE:-}" ] && [ -f "$EXECUTION_FILE" ] && [ ! -L "$EXECUTION_FILE" ]; then
  info="$(mktemp "${RUNNER_TEMP:-/tmp}/ai-review-run-info.XXXXXX")" || info=""
  if [ -z "$info" ]; then
    echo "::warning::Cannot create a temp file; leaving the model and cost out."
  elif ! jq -cn '
      [inputs | if type == "array" then .[] else . end | objects] as $e
      | ([$e[] | select(.type == "system" and .subtype == "init")] | first // {}) as $init
      | ([$e[] | select(.type == "result")] | last // {}) as $result
      | def str: if type == "string" or type == "number" then tostring else "" end;
        {model: ($init.model | str), version: ($init.claude_code_version | str),
         cost: ($result.total_cost_usd | str)}' "$EXECUTION_FILE" >"$info" 2>/dev/null; then
    echo "::warning::Could not read the model and cost from the session transcript."
  elif ! bash "$(dirname "${BASH_SOURCE[0]}")/ai-review-mask-session.sh" "$info" >/dev/null 2>&1; then
    echo "::warning::Could not mask the model and cost; leaving them out."
  else
    model=$(jq -r '.model' "$info")
    version=$(jq -r '.version' "$info")
    cost=$(jq -r '.cost' "$info")
  fi
  [ -z "$info" ] || rm -f "$info"
fi

# Same patterns as ai-review-footer.sh (which checks the values again).
[[ "$model" =~ ^[A-Za-z0-9._:-]{1,100}$ ]] || model=""
[[ "$version" =~ ^[0-9A-Za-z.+-]{1,40}$ ]] || version=""
# Up to 20 decimals: a float such as 0.18508780000000002 has 17.
[[ "$cost" =~ ^[0-9]{1,6}(\.[0-9]{1,20})?$ ]] || cost=""

echo "Session transcript: model='${model}' claude_code_version='${version}' cost_usd='${cost}'"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "model=${model}"
    echo "claude_code_version=${version}"
    echo "cost_usd=${cost}"
  } >> "$GITHUB_OUTPUT"
fi
exit 0
