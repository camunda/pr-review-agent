#!/usr/bin/env bash
# Reads the model, the Claude Code version and the estimated cost of the review
# from the agent's session transcript, for the footer of the review comment
# (ai-review-footer.sh).
#
# Input (env): EXECUTION_FILE, the session transcript. The workflow passes the
# MASKED copy (ai-review-mask-session.sh), so a token-shaped value is redacted
# and then fails the patterns below. The file is a JSON array of transcript entries (a stream of JSON values is
# accepted too). It reads:
#   - `model` and `claude_code_version` from the first `system`/`init` entry
#   - `total_cost_usd` from the last `result` entry
# Writes `model`, `claude_code_version` and `cost_usd` to $GITHUB_OUTPUT. A
# value that is missing or not plain is written as an empty string.
#
# Never fails: a missing or broken transcript (for example after a timeout)
# gives empty outputs. The values are untrusted (the agent ran on this runner,
# see docs/security-model.md); the decide job validates them again before use.
set -uo pipefail

model=""
version=""
cost=""

if [ -n "${EXECUTION_FILE:-}" ] && [ -f "$EXECUTION_FILE" ] && [ ! -L "$EXECUTION_FILE" ]; then
  if info=$(jq -cn '
      [inputs | if type == "array" then .[] else . end | objects] as $e
      | ([$e[] | select(.type == "system" and .subtype == "init")] | first // {}) as $init
      | ([$e[] | select(.type == "result")] | last // {}) as $result
      | def str: if type == "string" or type == "number" then tostring else "" end;
        {model: ($init.model | str), version: ($init.claude_code_version | str),
         cost: ($result.total_cost_usd | str)}' "$EXECUTION_FILE" 2>/dev/null); then
    model=$(jq -r '.model' <<<"$info")
    version=$(jq -r '.version' <<<"$info")
    cost=$(jq -r '.cost' <<<"$info")
  else
    echo "::warning::Could not read the model and cost from the session transcript."
  fi
fi

# Same patterns as ai-review-footer.sh (which checks the values again).
[[ "$model" =~ ^[A-Za-z0-9._:-]{1,100}$ ]] || model=""
[[ "$version" =~ ^[0-9A-Za-z.+-]{1,40}$ ]] || version=""
[[ "$cost" =~ ^[0-9]{1,6}(\.[0-9]{1,12})?$ ]] || cost=""

echo "Session transcript: model='${model}' claude_code_version='${version}' cost_usd='${cost}'"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "model=${model}"
    echo "claude_code_version=${version}"
    echo "cost_usd=${cost}"
  } >> "$GITHUB_OUTPUT"
fi
exit 0
