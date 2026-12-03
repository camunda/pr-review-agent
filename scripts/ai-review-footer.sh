#!/usr/bin/env bash
# Prints the trusted footer line of the review comment: the model that reviewed
# the PR and the estimated cost of the review. ai-review-post-summary.sh and
# ai-review-approve.sh append it to the body BEFORE the calibration marker, so
# the marker stays the last line.
#
# Inputs (env, all optional):
#   CONFIG_MODEL               `agent.model` from the team config (trusted; ""
#                              when not set)
#   AGENT_MODEL                `model` of the transcript's init entry
#   AGENT_CLAUDE_CODE_VERSION  `claude_code_version` of the init entry
#   AGENT_COST_USD             `total_cost_usd` of the transcript's result entry
# The AGENT_* values come from the review job, so they are untrusted
# (docs/security-model.md): a value that does not match its pattern is dropped
# without an error. CONFIG_MODEL is checked too, as a second line of defence.
#
# Output (stdout): an empty line and one `<sub>` line, for example
#   <sub>Model: `claude-opus-5-5` (from config) · Cost: $0.91 (est., list price)</sub>
#   <sub>Model: not set in config, Claude Code 2.1.329 used `claude-opus-5-5` · Cost: $0.91 (est., list price)</sub>
# The cost is the transcript's estimate at public list prices, not the billed
# amount. A part whose value is missing or invalid is left out.
set -euo pipefail

# The pattern load-config.sh uses for agent.model, with a length limit.
model_re='^[A-Za-z0-9._:-]{1,100}$'

config_model="${CONFIG_MODEL:-}"
[[ "$config_model" =~ $model_re ]] || config_model=""
agent_model="${AGENT_MODEL:-}"
[[ "$agent_model" =~ $model_re ]] || agent_model=""
version="${AGENT_CLAUDE_CODE_VERSION:-}"
[[ "$version" =~ ^[0-9A-Za-z.+-]{1,40}$ ]] || version=""
cost="${AGENT_COST_USD:-}"
# Up to 20 decimals: a float such as 0.18508780000000002 has 17.
[[ "$cost" =~ ^[0-9]{1,6}(\.[0-9]{1,20})?$ ]] || cost=""

used=""
if [ -n "$agent_model" ]; then
  used="Claude Code${version:+ ${version}} used \`${agent_model}\`"
fi

if [ -n "$config_model" ]; then
  model_part="Model: \`${config_model}\` (from config)"
  if [ -n "$used" ] && [ "$agent_model" != "$config_model" ]; then
    model_part="${model_part}, ${used}"
  fi
elif [ -n "$used" ]; then
  model_part="Model: not set in config, ${used}"
else
  model_part="Model: not set in config"
fi

line="$model_part"
if [ -n "$cost" ]; then
  line="${line} · Cost: \$$(LC_ALL=C printf '%.2f' "$cost") (est., list price)"
fi

echo ""
echo "<sub>${line}</sub>"
