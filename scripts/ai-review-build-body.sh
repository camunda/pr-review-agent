#!/usr/bin/env bash
# Builds the review body on stdout, in the order a reader needs it:
#   1. headline and checklist of blockers        (body-head.md)
#   2. 💬 findings that are not shown inline     (findings-other.md, and the
#      line findings of inline-fallback.md when FOLD_INLINE=true)
#   3. ♻️ findings already raised in an earlier round (dropped-duplicates.md)
#   4. the collapsed details                     (body-details.md)
#   5. the tip about the opt-in label            (SHOW_TIP=true)
#   6. the model and cost footer, and the trusted marker LAST
# Each list is its own collapsed section with a count in its title, so a reader
# sees what is there without opening it.
#
# Used by ai-review-compute-verdict.sh (WITH_EXTRAS=false: parts 1, 2 and 4 only,
# for body.md) and by ai-review-post-summary.sh and ai-review-approve.sh
# (WITH_EXTRAS=true).
#
# Inputs (files in the working directory; a missing file counts as empty):
#   body-head.md, findings-other.md, findings-other-count, inline-fallback.md,
#   dropped-duplicates.md, body-details.md, summary-marker.md.
#   Without body-details.md, body.md is used as the details (older callers and
#   tests that write only body.md).
# Env: FOLD_INLINE (true/false), WITH_EXTRAS (true/false), SHOW_TIP
# (true/false), OPT_IN_LABEL (default ai-review). The footer reads its own env
# (see ai-review-footer.sh).
set -euo pipefail

fold="${FOLD_INLINE:-false}"
extras="${WITH_EXTRAS:-true}"
opt_in_label="${OPT_IN_LABEL:-ai-review}"
# A local review posts no inline comments: every finding is in this body.
local_review="${LOCAL_REVIEW:-false}"

# "1 finding" / "3 findings"
findings_word() { if [ "$1" = "1" ]; then echo "1 finding"; else echo "$1 findings"; fi; }

# 1. Headline and checklist.
if [ -s body-head.md ]; then
  cat body-head.md
  echo ""
fi

# 2. Findings that are not shown inline: not tied to one line, or on a line that
# GitHub did not accept for an inline comment.
other=false
[ -s findings-other.md ] && grep -q '[^[:space:]]' findings-other.md && other=true
fb=false
[ "$fold" = "true" ] && [ -s inline-fallback.md ] && grep -q '^- ' inline-fallback.md && fb=true
if [ "$other" = "true" ] || [ "$fb" = "true" ]; then
  n_other=0
  [ -s findings-other-count ] && n_other=$(tr -dc '0-9' < findings-other-count)
  n_other=${n_other:-0}
  n_fb=0
  [ "$fb" = "true" ] && n_fb=$(grep -c '^- `' inline-fallback.md || true)
  suffix=" not shown inline"
  [ "$local_review" = "true" ] && suffix=""
  if [ "$other" = "true" ] && [ "$n_other" -eq 0 ]; then
    title="💬 Findings${suffix:+ that are${suffix}}"
  else
    title="💬 $(findings_word $(( n_other + n_fb )))${suffix}"
  fi
  echo "<details>"
  echo "<summary>${title}</summary>"
  echo ""
  if [ "$other" = "true" ]; then
    cat findings-other.md
    echo ""
  fi
  if [ "$fb" = "true" ]; then
    if [ "$local_review" != "true" ]; then
      echo "> These line-specific findings could not be posted as inline comments (for example, a line outside the diff), so they are listed here:"
      echo ""
    fi
    cat inline-fallback.md
    echo ""
  fi
  echo "</details>"
  echo ""
fi

# 3. Findings already raised in an earlier round. dropped-duplicates.md is
# pre-escaped and count-bounded by compute-verdict: one "- " line per finding,
# and maybe a last "- …and N more" line.
if [ "$extras" = "true" ] && [ -s dropped-duplicates.md ]; then
  n_dup=$(grep -c '^- ' dropped-duplicates.md || true)
  more=$(grep -o '^- …and [0-9]*' dropped-duplicates.md | grep -o '[0-9]*$' || true)
  [ -n "$more" ] && n_dup=$(( n_dup - 1 + more ))
  echo "<details>"
  echo "<summary>♻️ $(findings_word "$n_dup") already raised in an earlier review round</summary>"
  echo ""
  echo "> These findings duplicate comments already posted on this PR, so they were not re-posted inline. The emoji is **this round's** severity; the linked earlier comment may have been raised at a different one (the bot matches on the underlying problem, not severity). Full suppressed content is in this run's logs:"
  echo ""
  cat dropped-duplicates.md
  echo ""
  echo "</details>"
  echo ""
fi

# 4. The collapsed details.
if [ -f body-details.md ]; then
  cat body-details.md
elif [ -f body.md ]; then
  cat body.md
fi

[ "$extras" = "true" ] || exit 0

# 5. Tip for authors who did NOT request a review with the label.
if [ "${SHOW_TIP:-false}" = "true" ]; then
  echo ""
  echo "---"
  echo ""
  echo "<details>"
  echo "<summary>ℹ️ Tip: request an AI review yourself with the \`${opt_in_label}\` label</summary>"
  echo ""
  echo "> [!TIP]"
  echo "> You can request this AI review yourself with the \`${opt_in_label}\` label. It is especially useful on a **draft** PR — the bot reviews it (and re-reviews on every push) so you can address its findings **before** marking the PR ready and requesting human review."
  echo ""
  echo "</details>"
fi

# 6. Trusted footer, then the trusted marker as the LAST line. A footer problem
# must never stop the review from being posted.
bash "$(dirname "${BASH_SOURCE[0]}")/ai-review-footer.sh" \
  || echo "::warning::Could not add the model and cost footer." >&2
cat summary-marker.md
