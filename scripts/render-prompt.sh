#!/usr/bin/env bash
# Renders prompts/review-prompt.md from the pr-review-agent checkout. Every
# substituted value is trusted (central config, the loaded policy list, the PR
# number from the event), never PR content.
#
# Placeholders: __CONTEXT_STEP__ (replaced first, by prompts/context-pr.md or
# prompts/context-local.md, which may hold the placeholders below),
# __PR_NUMBER__, __REPOSITORY__, __SKILLS_LIST__, __EXTRA_INSTRUCTIONS__.
#
# Requires (env): PR_NUMBER, GITHUB_REPOSITORY, AGENT_DIR, CONFIG_FILE, and
# .policy/skills.txt (from load-policy.sh) in the working directory.
# Optional (env):
#   REVIEW_MODE  `pr` (default, CI: the agent reads the PR with gh) or `local`
#                (the developer's local changes, see local-review.sh). In `pr`
#                mode PR_NUMBER must be numeric; in `local` mode it must be
#                `local`.
#   PROMPT_FILE  write the prompt to this file instead of the "text" step
#                output in $GITHUB_OUTPUT.
set -euo pipefail

: "${PR_NUMBER:?}" "${GITHUB_REPOSITORY:?}" "${AGENT_DIR:?}" "${CONFIG_FILE:?}"
REVIEW_MODE="${REVIEW_MODE:-pr}"
case "$REVIEW_MODE" in
  pr)
    [[ "$PR_NUMBER" =~ ^[0-9]+$ ]] || { echo "::error::PR_NUMBER must be numeric"; exit 1; } ;;
  local)
    [ "$PR_NUMBER" = local ] || { echo "::error::PR_NUMBER must be 'local' in local mode"; exit 1; } ;;
  *)
    echo "::error::REVIEW_MODE must be pr or local, got '$REVIEW_MODE'"; exit 1 ;;
esac

# Step 1 of the prompt exists twice: a change to prompts/context-pr.md (or to
# a PR field it reads) needs the same change in prompts/context-local.md and
# scripts/local-context.sh (AGENTS.md, "Local review").
CONTEXT_FILE="${AGENT_DIR}/prompts/context-${REVIEW_MODE}.md"
SKILLS_LIST=$(cat .policy/skills.txt)
EXTRA_INSTRUCTIONS=$(jq -r '.policy.instructions' "$CONFIG_FILE")
[ -n "$EXTRA_INSTRUCTIONS" ] || EXTRA_INSTRUCTIONS="_(none)_"
export SKILLS_LIST EXTRA_INSTRUCTIONS PR_NUMBER GITHUB_REPOSITORY CONTEXT_FILE

# Values are read from %ENV inside perl, so no quoting of their content applies.
# The context step goes in first, so its own placeholders are substituted too.
rendered=$(perl -e '
  open(my $fh, "<", $ENV{CONTEXT_FILE}) or die "cannot read $ENV{CONTEXT_FILE}: $!\n";
  my $ctx = do { local $/; <$fh> };
  chomp $ctx;
  while (my $line = <STDIN>) {
    $line =~ s/__CONTEXT_STEP__/$ctx/g;
    $line =~ s/__PR_NUMBER__/$ENV{PR_NUMBER}/g;
    $line =~ s/__REPOSITORY__/$ENV{GITHUB_REPOSITORY}/g;
    $line =~ s/__SKILLS_LIST__/$ENV{SKILLS_LIST}/g;
    $line =~ s/__EXTRA_INSTRUCTIONS__/$ENV{EXTRA_INSTRUCTIONS}/g;
    print $line;
  }
' < "${AGENT_DIR}/prompts/review-prompt.md")

if [ -n "${PROMPT_FILE:-}" ]; then
  printf '%s\n' "$rendered" > "$PROMPT_FILE"
  exit 0
fi

# Random per-run delimiter so the prompt can never contain a colliding line.
delimiter="PR_REVIEW_PROMPT_EOF_${RANDOM}${RANDOM}_$$"
while printf '%s' "$rendered" | grep -qF "$delimiter"; do
  delimiter="PR_REVIEW_PROMPT_EOF_${RANDOM}${RANDOM}_$$"
done

{
  echo "text<<${delimiter}"
  printf '%s\n' "$rendered"
  echo "$delimiter"
} >> "$GITHUB_OUTPUT"
