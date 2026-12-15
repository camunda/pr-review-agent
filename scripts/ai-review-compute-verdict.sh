#!/usr/bin/env bash
# Computes the final verdict (merging the agent's verdict.json with the
# deterministic gate result and the confidence floor) and writes four files the
# workflow's post step consumes — all four are required; a missing one aborts
# posting:
#   - body.md            the review body without the post-step extras, built by
#                        ai-review-build-body.sh from the parts below
#   - body-head.md, findings-other.md, findings-other-count, body-details.md
#                        the parts: checklist, findings that are not tied to one
#                        line (and their count), collapsed details
#   - review.json        the GitHub Reviews API payload with the agent's
#                        line-anchored findings as inline comments
#   - inline-fallback.md the same inline findings rendered as markdown, used by
#                        the post step only if GitHub rejects the inline review
#                        (a finding on a line outside the diff 422s the whole
#                        review) so no finding is ever silently dropped
#   - summary-marker.md  the trusted calibration marker, appended by the post
#                        step as the LAST line of the review body
#
# Requires: ai-review/verdict.json (downloaded agent artifact);
# GATE_ESCALATE / GATE_REASON / GATE_MATCH (from the gate step);
# SHADOW_MODE (job env). Optional: GATE_MATCHES (every matched gate rule, JSON,
# from the gate step); RUBRIC_FILE (the rubric the agent was given, used only
# to group the checklist items); RUBRIC_REF (trusted footer text naming the
# rubric, from the central config); CONFIG_NAME (the team config's name, written
# to the marker as `config=NAME` so each config can count its own reviews). OPT_IN_LABEL
# (the opt-in label from the config, default `ai-review`) is named in the
# checklist when only the author can fix the blockers. LOCAL_REVIEW=true (set by
# scripts/local-review.sh) switches to the wording of a local run, which posts
# nothing; with it, CONFIG_SHADOW_MODE (the config's shadow_mode) and
# LOCAL_HAS_DESCRIPTION (false when there is neither an open PR nor a draft
# description, so the description was not checked) adjust the status line.
# Writes verdict/escalation_type to $GITHUB_OUTPUT.
#
# The checklist of blockers above the collapsed details is display only. It is
# built after the verdict is final and never changes it.
set -euo pipefail

verdict=$(jq -r '.verdict // ""' ai-review/verdict.json)
esc=$(jq -r '.escalation_type // "NONE"' ai-review/verdict.json)
confidence=$(jq -r '.confidence // ""' ai-review/verdict.json)
reason=$(jq -r '.reason // ""' ai-review/verdict.json)
tcov=$(jq -r '.test_coverage // ""' ai-review/verdict.json)
tnote=$(jq -r '.test_coverage_note // ""' ai-review/verdict.json)
findings=$(jq -r '.findings_markdown // ""' ai-review/verdict.json)

escalation_paths=$(jq -r '
  if (.escalation_paths | type) == "array" then
    ([.escalation_paths[] | select(type == "string" and (test("\\S")))]) as $all
    | ($all[0:20][]),
      (if ($all | length) > 20
       then "\u2026(\(($all | length) - 20) more truncated)"
       else empty end)
  else
    empty
  end
' ai-review/verdict.json | paste -sd ';' -)

# Allowlist confidence to a bounded 0-1 value (max 4 decimals); anything else
# (injected text, out-of-range, huge digit string) collapses to "0", which also
# fails the 0.85 floor below so a malformed confidence can never approve.
confidence=$(printf '%s' "$confidence" | tr -d '\r\n')
printf '%s' "$confidence" | grep -Eq '^(0(\.[0-9]{1,4})?|1(\.0{1,4})?)$' || confidence="0"

case "$tcov" in PASS|NEEDS_IMPROVEMENT|MISSING) ;; *) tcov="UNKNOWN";; esac

# Agent free-text is posted verbatim by the privileged job. Insert a zero-width
# space after each @ (breaks GitHub mention parsing, renders invisibly) so
# injected "@org/team" can't fire mass notifications.
zwsp=$(printf '\342\200\213')
reason=${reason//@/@$zwsp}
tnote=${tnote//@/@$zwsp}
findings=${findings//@/@$zwsp}
escalation_paths=${escalation_paths//@/@$zwsp}

# Split "<!--" the same way: the body ends with a trusted machine-readable
# marker (<!-- ai-review verdict=... -->) that a scraper reads, so a counterfeit
# marker in agent text must not survive.
reason=${reason//<!--/<!-$zwsp-}
tnote=${tnote//<!--/<!-$zwsp-}
findings=${findings//<!--/<!-$zwsp-}
escalation_paths=${escalation_paths//<!--/<!-$zwsp-}

[ "${#reason}"   -gt 1000  ] && reason="${reason:0:1000} …(truncated)"
[ "${#tnote}"    -gt 1000  ] && tnote="${tnote:0:1000} …(truncated)"
[ "${#findings}" -gt 20000 ] && findings="${findings:0:20000}"$'\n\n'"…(findings truncated)"
[ "${#escalation_paths}" -gt 1000 ] && escalation_paths="${escalation_paths:0:1000} …(truncated)"

# findings_markdown holds the findings that are not tied to one line, and maybe a
# "### Verification not performed" part. The findings get their own section above
# the details (ai-review-build-body.sh); the verification part stays in the
# details. findings-other-count counts the findings, for the section title. A
# finding starts after a blank line, or at a line (or list item) that starts with
# a severity code: the prompt does not ask for blank lines between findings.
nl_findings=$(printf '%s\n' "$findings" \
  | awk '/^#+[ \t]*Verification not performed/ { v = 1 } !v' | awk 'NF { p = 1 } p')
verification=$(printf '%s\n' "$findings" \
  | awk '/^#+[ \t]*Verification not performed/ { v = 1 } v')
printf '%s' "$nl_findings" > findings-other.md
[ -n "$nl_findings" ] && echo "" >> findings-other.md
printf '%s' "$nl_findings" | jq -Rrs '
  [gsub("\n(?=[ \t]*(?:(?:[-*+]|[0-9]+[.)])[ \t]+)?(?:\\*\\*|__)?(?:👍|:\\+1:|❌|:x:|❓|:question:|🔧|:wrench:|💭|🙃))"; "\n\n") | splits("\n[ \t]*\n") | select(test("\\S"))
   | select(test("^\\s*(?:(?:[-*+]|[0-9]+[.)])\\s+)?[^A-Za-z0-9]*?(👍|:\\+1:|❌|:x:|❓|:question:|🔧|:wrench:|💭|🙃)"))]
  | length' > findings-other-count 2>/dev/null || echo 0 > findings-other-count

case "$verdict" in AUTO_APPROVE|NEEDS_HUMAN) ;; *) verdict="NEEDS_HUMAN";; esac
case "$esc"     in NONE|POLICY|FINDINGS|BOTH) ;; *) esc="POLICY";;        esac

approve_contradiction_note=""
if [ "$verdict" = "AUTO_APPROVE" ] && [ -n "$escalation_paths" ]; then
  verdict="NEEDS_HUMAN"
  approve_contradiction_note="> ⚠️ Overridden to NEEDS_HUMAN: verdict was AUTO_APPROVE but carried a non-empty escalation path, which is inconsistent — failing closed to human review."
fi

# Rubric confidence floor: an AUTO_APPROVE below 0.85 (or non-numeric) fails
# closed to NEEDS_HUMAN.
conf_note=""
if [ "$verdict" = "AUTO_APPROVE" ]; then
  if printf '%s' "$confidence" | grep -Eq '^[0-9]+(\.[0-9]+)?$' \
     && awk -v c="$confidence" 'BEGIN{exit !(c>=0.85)}'; then
    :
  else
    verdict="NEEDS_HUMAN"
    esc="POLICY"
    conf_note="> ⚠️ Overridden to NEEDS_HUMAN: confidence \`${confidence}\` is below the 0.85 approval threshold (or not a valid number)."
    escalation_paths="${escalation_paths:+${escalation_paths};}confidence below approval threshold"
  fi
fi

# Deterministic gate can only escalate, never approve. It is a POLICY escalation
# (changed-file path rule); a pre-existing FINDINGS objection becomes BOTH.
gate_note=""
gate_matches='[]'
if [ "$GATE_ESCALATE" = "true" ]; then
  # GATE_MATCH is an attacker-controlled filename, so @-/<!-- neutralise it;
  # GATE_REASON is a trusted fixed label from the gate script, used raw.
  gmatch=${GATE_MATCH//@/@$zwsp}
  gmatch=${gmatch//<!--/<!-$zwsp-}
  if [ "$verdict" = "AUTO_APPROVE" ]; then
    gate_note="> ⚠️ Overridden to NEEDS_HUMAN by the deterministic gate: ${GATE_REASON} (\`${gmatch}\`)."
  fi
  verdict="NEEDS_HUMAN"
  case "$esc" in
    FINDINGS|BOTH) esc="BOTH";;
    *)             esc="POLICY";;
  esac
  # Every matched rule (GATE_MATCHES). Without a valid list, fall back to the
  # first match only, as before.
  gate_matches=$(printf '%s' "${GATE_MATCHES:-}" | jq -c '
    if type == "array" then . else [] end
    | def cut: if length > 200 then .[0:200] + "…" else . end;
      map(select(type == "object" and (.reason | type) == "string")
          # Bounded like the agent blockers: file names come from the PR.
          | ((if (.files | type) == "array" then .files else [] end) | map(select(type == "string"))) as $f
          | { reason: (.reason | cut),
              files: ($f[0:5] | map(cut)),
              more: ((if (.more | type) == "number" then (.more | floor) else 0 end) + ([($f | length) - 5, 0] | max)) })
  ' 2>/dev/null) || gate_matches='[]'
  if [ -z "$gate_matches" ] || [ "$gate_matches" = "[]" ]; then
    gate_matches=$(jq -cn --arg r "$GATE_REASON" --arg m "$GATE_MATCH" \
      '[{reason: $r, files: (if $m == "" then [] else [$m] end), more: 0}]')
  fi
  # One escalation path per matched rule. With one file this is the previous
  # format: "gate: <reason> (<file>)".
  while IFS= read -r gate_path; do
    gate_path=${gate_path//@/@$zwsp}
    gate_path=${gate_path//<!--/<!-$zwsp-}
    # the needle is quoted so a glob metachar in the filename compares literally.
    gate_needle=";${gate_path};"
    if [[ ";${escalation_paths};" != *"$gate_needle"* ]]; then
      escalation_paths="${escalation_paths:+${escalation_paths};}${gate_path}"
    fi
  done < <(jq -r '.[] | "gate: \(.reason) (\(.files | join(", "))\(if .more > 0 then ", and \(.more) more" else "" end))" | gsub("[\r\n]"; "")' <<<"$gate_matches")
fi
[ "$verdict" = "AUTO_APPROVE" ] && esc="NONE"
[ "$verdict" = "AUTO_APPROVE" ] && escalation_paths=""
[ "$verdict" = "NEEDS_HUMAN" ] && [ "$esc" = "NONE" ] && esc="POLICY"
# Agent said FINDINGS but also named a rubric path: the two untrusted fields
# disagree. Promote to BOTH rather than discard — it can only add human signal.
[ "$esc" = "FINDINGS" ] && [ -n "$escalation_paths" ] && esc="BOTH"

# The inline set feeds both review.json and the fallback markdown. Cap at
# INLINE_CAP so a hijacked agent cannot spray unbounded comments, and truncate
# each body/note/reachability to the MAX_* limits so one oversized finding cannot
# exceed GitHub's 65,536-char comment limit and 422 the whole review. Overflow
# past the cap is counted (inline_dropped) and reported in the summary, not lost.
INLINE_CAP=50
MAX_BODY=1500
MAX_NOTE=600  # room for the four Given/When/Actual/Expected bullets
MAX_REACH=300
DROPPED_DUPLICATES_RECAP_CAP=50
IMPACT_CLASSES='["api-contract","persisted-state","outbound-system","in-app-behaviour","ci-pipeline","trust-boundary","other","none","undetermined"]'
jq --argjson maxbody "$MAX_BODY" --argjson maxnote "$MAX_NOTE" \
   --argjson maxreach "$MAX_REACH" --argjson classes "$IMPACT_CLASSES" '
  def scrub($n):
    tostring | gsub("<!--"; "<!-\u200b-")
    | if length > $n then (.[0:$n] + " \u2026(truncated)") else . end;
  def norm:
    ((.side // "RIGHT") | tostring | ascii_upcase) as $s
    | ((.start_side // .side // "RIGHT") | tostring | ascii_upcase) as $ss
    | (.line | floor) as $ln
    | (if (.start_line | type) == "number" then (.start_line | floor) else null end) as $sl
    | ((if (.impact | type) == "array" then .impact
        elif (.impact | type) == "string" then [.impact]
        else [] end)
       | map(. as $c
             | if ($c | type) == "string" and ($classes | index($c | ascii_downcase))
               then ($c | ascii_downcase) else "other" end)
       | unique) as $raw
    # none/undetermined are sentinels that cannot co-exist with an observable
    # class: any observable class wins; else contradictory none+undetermined
    # collapses to undetermined (the weaker "could not establish" claim).
    | ([$raw[] | select(. != "none" and . != "undetermined")]) as $observable
    | (if ($raw | length) == 0 then []
       elif ($observable | length) > 0 then $observable
       elif ($raw | index("undetermined")) then ["undetermined"]
       else ["none"] end) as $imp
    | ((if (.impact_note  | type) == "string" and (.impact_note  | test("\\S")) then .impact_note  else "" end) | scrub($maxnote))  as $note
    | ((if (.reachability | type) == "string" and (.reachability | test("\\S")) then .reachability else "" end) | scrub($maxreach)) as $reach
    | (["high","medium","low"]) as $ratingscale
    | (.likelihood)        as $likeraw
    | (.end_user_severity) as $sevraw
    | (if ($likeraw | type) == "string" and ($ratingscale | index($likeraw | ascii_downcase)) then ($likeraw | ascii_downcase) else "" end) as $like
    | (if ($sevraw | type) == "string" and ($ratingscale | index($sevraw | ascii_downcase)) then ($sevraw | ascii_downcase) else "" end) as $sev
    | ((if (.body | type) == "string" then .body else "" end) | scrub($maxbody)) as $b
    # $needs/$wrench: the leading severity code must be the first substantive
    # token. [^A-Za-z0-9]* skips markdown wrappers (**❌**, > ❌, - ❌) but not
    # prose, so a code buried after text ("see ❌ …") does not qualify.
    | ($b | sub("^\\s+"; "")) as $bt
    | ($bt | test("^[^A-Za-z0-9]*(❓|❌|:question:|:x:)")) as $needs
    | ($bt | test("^[^A-Za-z0-9]*(🔧|:wrench:)")) as $wrench
    | (if ($note != "" and ($note | contains("\n"))) then "\n\n" else "\n" end) as $rbrk
    | { path: (.path | tostring),
        line: $ln,
        body: $b,
        impact_md: (
          ($imp | length) as $nimp
          | (if $needs then
              "\n\n**Impact**: "
              + (if $nimp > 0 then ($imp | map("`" + . + "`") | join(", "))
                 else "_class not supplied_" end)
              + (if $note == "" then "\n**Effect**: _not supplied_"
                 elif ($note | contains("\n")) then "\n" + $note
                 else " \u2014 " + $note end)
              + (if $reach != "" then $rbrk + "**Reachability**: " + $reach
                 else $rbrk + "**Reachability**: _not supplied_" end)
             elif ($wrench and $imp == ["none"]) then
              "\n\n**Impact**: "
              + ($imp | map("`" + . + "`") | join(", "))
              + (if $note == "" then ""
                 elif ($note | contains("\n")) then "\n" + $note
                 else " \u2014 " + $note end)
              + (if $reach != "" then $rbrk + "**Reachability**: " + $reach else "" end)
             else "" end)),
        ratings_md: (
          if ($needs or $wrench) then
            "\n\n**Likelihood**: "
            + (if $like != "" then "`" + $like + "`" else "_not supplied_" end)
            + " \u00b7 **End-user severity**: "
            + (if $sev != "" then "`" + $sev + "`" else "_not supplied_" end)
          else "" end),
        side: (if $s == "LEFT" then "LEFT" else "RIGHT" end),
        start_line: (if ($sl != null and $sl < $ln) then $sl else null end),
        start_side: (if $ss == "LEFT" then "LEFT" else "RIGHT" end) };
  (if (.inline_findings | type) == "array" then .inline_findings else [] end)
  | map(select(type == "object"))
  | map(select((.path | type) == "string" and (.line | type) == "number"))
  | to_entries
  | map((.value | norm) + { dedup_index: .key })
' ai-review/verdict.json > inline-norm.json

# Drop praise-only (👍) findings from the inline set: an automated 👍 is
# weightless noise. Classify by the FIRST severity code so a mis-coded "❌👍"
# binds ❌ and stays. findings_markdown (the summary channel) is deliberately NOT
# filtered — the prompt is its only guard; a leaked summary 👍 is cosmetic, so it
# does not earn a fragile free-text parser.
lead_code='def lead: (.body | capture("^[^A-Za-z0-9]*?(?<c>👍|:\\+1:|❌|:x:|❓|:question:|🔧|:wrench:|💭|🙃)").c) // "";'
praise_sel='(lead == "👍" or lead == ":+1:")'
jq "$lead_code map(select($praise_sel | not))" inline-norm.json > inline-nonpraise.json
jq -r "$lead_code .[] | select($praise_sel) | \"ai-review: dropped praise-only (👍) inline finding at \(.path|@json):\(.line)\"" inline-norm.json
mv inline-nonpraise.json inline-norm.json
# The checklist lists every open ❌ finding (and ❓ only as described there), including one that the dedup
# pass below drops because it was raised in an earlier round: it is still open.
cp inline-norm.json inline-open.json

# --- LLM FILTER PASS: drop already-raised duplicates -------------------------
# ai-review/dedup.json (from the review job) flags which new findings duplicate
# an inline comment the bot posted in an earlier round. Drop those from the
# inline set, regardless of severity. Dropping a blocker inline never weakens
# the gate: the AUTO_APPROVE/NEEDS_HUMAN verdict is computed from the agent's
# assessment (ai-review/verdict.json) above, independent of the inline set, so
# a re-raised blocker still routes the PR to human review even when its inline
# re-post is collapsed. Each dropped duplicate is recapped in
# dropped-duplicates.md as a link to the original and logged in full for audit.
# dedup.json is fail-open, so a dedup error drops nothing.
#
# `dropped-duplicates.md` is ALWAYS (re)created — empty when there is nothing to
# drop — so the post step can test it unconditionally.
: > dropped-duplicates.md
if [ -f ai-review/dedup.json ]; then
  dedup_dups=$(jq -c '[ (.duplicates // [])[]
    | select(type == "object" and (.path | type == "string") and (.line | type == "number"))
    | { dedup_index: ((.dedup_index // -1) | floor),
        path: (.path | tostring),
        line: (.line | floor),
        side: ((.side // "RIGHT") | tostring | ascii_upcase),
        url: (if (.url | type) == "string" then .url else "" end) }
    | select(.url | test("^https?://[^[:space:]<>]+$")) ]' \
    ai-review/dedup.json 2>/dev/null || echo '[]')
else
  dedup_dups='[]'
fi

n_dups=$(printf '%s' "$dedup_dups" | jq 'length' 2>/dev/null || echo 0)
if [ "$n_dups" -gt 0 ]; then
  # Match on the finding's INDEX (unique per finding, carried through dedup.json)
  # AND {path,line,side} as a location guard — so two distinct findings on the
  # same path:line:side are distinguished (only the flagged one is dropped)
  # instead of dropped together. If the two sides' indexing ever diverged, the
  # guard makes the worst case a missed drop (fail-open), never an over-drop.
  # shellcheck disable=SC2016  # $f/$dups are jq variables, not shell expansions.
  dup_match='(. as $f | (first($dups[]? | select(.dedup_index == $f.dedup_index and .path == $f.path and .line == $f.line and .side == $f.side)) // null))'
  jq --argjson dups "$dedup_dups" \
    "map(. as \$f | ($dup_match) as \$dup | select(\$dup == null))" \
    inline-norm.json > inline-deduped.json
  jq --argjson dups "$dedup_dups" \
    "map(. as \$f | ($dup_match) as \$dup | select(\$dup != null) | . + {dedup_url: \$dup.url})" \
    inline-norm.json > dropped-dups.json
  mv inline-deduped.json inline-norm.json

  n_dropped=$(jq 'length' dropped-dups.json)
  if [ "$n_dropped" -gt 0 ]; then
    echo "ai-review dedup: full content of dropped duplicate(s) follows:"
    jq -r '
      to_entries[]
      | . as $entry
      | ($entry.value.body + $entry.value.ratings_md + $entry.value.impact_md) as $full
      | "ai-review dedup audit [\($entry.key + 1)]: \($entry.value.path|@json):\($entry.value.line)"
        + "\n"
        + ($full | split("\n") | map("ai-review dedup audit: " + .) | join("\n"))
    ' dropped-dups.json

    # Render compact links to the original comments. The full suppressed
    # finding text is in the run log above; the PR summary only needs to point
    # reviewers back to the earlier inline thread and is bounded by count.
    dropped_md=$(jq -r --argjson cap "$DROPPED_DUPLICATES_RECAP_CAP" '
      def esc: gsub("@"; "@\u200b") | gsub("<!--"; "<!-\u200b-");
      def lead: (.body | capture("^[^A-Za-z0-9]*?(?<c>👍|:\\+1:|❌|:x:|❓|:question:|🔧|:wrench:|💭|🙃)").c) // "";
      def lead_emoji:
        (lead) as $c
        | if $c == ":+1:" then "👍"
          elif $c == ":x:" then "❌"
          elif $c == ":question:" then "❓"
          elif $c == ":wrench:" then "🔧"
          else $c end;
      def url: (.dedup_url | esc);
      . as $all
      | ($all[0:$cap]
         | map((lead_emoji) as $e | "- " + (if $e == "" then "" else "\($e) " end) + "[already raised in an earlier round](<\(url)>)")) as $shown
      | (($all | length) - ($shown | length)) as $omitted
      | ($shown + (if $omitted > 0
                   then ["- …and \($omitted) more already-raised finding(s) — see the run logs"]
                   else [] end))
      | join("\n")
    ' dropped-dups.json)
    printf '%s\n' "$dropped_md" > dropped-duplicates.md
    echo "ai-review dedup: dropped ${n_dropped} already-raised duplicate(s) from the inline set."
  fi
fi

inline_total=$(jq 'length' inline-norm.json)
inline_dropped=$(( inline_total > INLINE_CAP ? inline_total - INLINE_CAP : 0 ))

prefix=""
if [ "${SHADOW_MODE}" = "true" ]; then prefix="[SHADOW] "; fi
# A local review (scripts/local-review.sh) posts nothing; its texts say so.
local_review="${LOCAL_REVIEW:-false}"
if [ "$local_review" = "true" ]; then prefix="[LOCAL] "; fi

case "$esc" in
  POLICY)   esc_label="POLICY — a rubric rule requires a human; no quality objection";;
  FINDINGS) esc_label="FINDINGS — the agent objects to the change (would request changes)";;
  BOTH)     esc_label="BOTH — a rubric rule applies AND the agent objects";;
  *)        esc_label="";;
esac

# --- CHECKLIST OF BLOCKERS (display only) -------------------------------------
# Shown above the collapsed details. Each item is in one of two groups, and the
# SOURCE of the item decides the group, never the agent:
#   gate path rule                               -> human
#   rubric heading under "## Escalate to human"  -> human
#   rubric heading under "## Auto-approve criteria" -> fixable
#   open ❌ finding, inline or not tied to a line -> fixable
#   open ❓ finding: not listed, as it does not block; only when the agent
#   escalated for FINDINGS or BOTH and wrote no ❌    -> fixable
#   confidence below 0.85, with an action        -> fixable (else human)
#   unknown kind, or a heading not in the rubric -> human
# Section headings match by their start, so "## Escalate to human (never
# auto-approve)" counts. The rubric is RUBRIC_FILE: without it, every rubric
# item is human. A wrong group gives wrong text, never a wrong verdict.
# Each list shows at most this many items. The rest go into a collapsed
# section, up to OVERFLOW_CHARS characters, so a long list cannot push the
# review body over GitHub's 65,536-character limit.
LIST_SHOWN_CAP=10
OVERFLOW_CHARS=6000
rubric_headings='[]'
if [ -n "${RUBRIC_FILE:-}" ] && [ -f "$RUBRIC_FILE" ]; then
  # One "<section>\t<heading text>" line per heading outside code fences.
  # <section> is the group of the "##" section the heading is in.
  rubric_headings=$(awk '
    function classify(t) {
      t = tolower(t)
      if (index(t, "escalate to human") == 1) return "human"
      if (index(t, "auto-approve criteria") == 1) return "fixable"
      return "other"
    }
    /^ ? ? ?(```|~~~)/ { fence = !fence; next }
    fence { next }
    /^#+[ \t]/ {
      match($0, /^#+/); lvl = RLENGTH
      t = substr($0, lvl + 1)
      sub(/[ \t#]+$/, "", t); sub(/^[ \t]+/, "", t)
      if (lvl == 1) sec = "other"
      if (lvl == 2) sec = classify(t)
      print sec "\t" t
    }
  ' "$RUBRIC_FILE" | jq -Rnc '[inputs | split("\t") | {s: .[0], h: (.[1:] | join("\t"))}]') \
    || rubric_headings='[]'
fi

conf_override=false
[ -n "$conf_note" ] && conf_override=true

# shellcheck disable=SC2016  # $-names below are jq variables.
if jq -c \
  --arg final "$verdict" \
  --argjson conf "$confidence" \
  --argjson conf_override "$conf_override" \
  --arg shadow "${SHADOW_MODE:-false}" \
  --arg local "$local_review" \
  --arg cfg_shadow "${CONFIG_SHADOW_MODE:-false}" \
--arg has_description "${LOCAL_HAS_DESCRIPTION:-true}" \
  --arg opt_in "${OPT_IN_LABEL:-ai-review}" \
  --argjson gate "$gate_matches" \
  --argjson headings "$rubric_headings" \
  --argjson cap "$LIST_SHOWN_CAP" \
  --argjson overflow_chars "$OVERFLOW_CHARS" \
  --arg nlf "$nl_findings" \
  --arg esctype "$esc" \
  --slurpfile findings inline-open.json '
  def s: if type == "string" then . else "" end;
  def one_line: gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "");
  def cut($n): if length > $n then .[0:$n] + "…" else . end;
  def esc: gsub("@"; "@​") | gsub("<!--"; "<!-​-");
  def norm: ascii_downcase | one_line;
  def ordered_unique: reduce .[] as $x ([]; if any(.[]; . == $x) then . else . + [$x] end);
  def code: "`" + (gsub("`"; "") | esc) + "`";
  def filelist($files; $more):
    if ($files | length) == 0 then ""
    else " (" + ($files | map(code) | join(", "))
         + (if $more > 0 then ", and \($more) more" else "" end) + ")" end;
  def section($rule):
    ($rule | norm) as $r
    | [$headings[] | select((.h | norm) == $r) | .s] as $m
    | if ($m | length) > 0 and all($m[]; . == "fixable") then "fixable" else "human" end;
  # True only for a heading in the rubric "## Escalate to human" section.
  def escalate_rule($rule):
    ($rule | norm) as $r
    | [$headings[] | select((.h | norm) == $r) | .s] as $m
    | ($m | length) > 0 and all($m[]; . == "human");
  def sentence_end: if test("[.?!]$") then . else . + "." end;
  # A list with at most $cap items. The rest go into a collapsed section, as
  # many as fit in $overflow_chars, then a count of what is left.
  def capped($prefix):
    . as $items
    | ($items[0:$cap] | map($prefix + .))
      + (if ($items | length) <= $cap then []
         else $items[$cap:] as $rest
           | (reduce $rest[] as $x ({used: 0, list: [], full: false};
                if (.full | not) and .used + ($x | length) <= $overflow_chars
                then .used += ($x | length) | .list += [$x]
                else .full = true end)) as $o
           | ["", "<details>", "<summary>…and \($rest | length) more</summary>", ""]
             + ($o.list | map($prefix + .))
             + (if ($rest | length) > ($o.list | length)
                then ["- …and \(($rest | length) - ($o.list | length)) more."] else [] end)
             + ["", "</details>"]
         end);
  # A finding may be a list item ("- ❌ …" or "1. ❌ …"): skip the list marker.
  def lead: (.body | capture("^\\s*(?:(?:[-*+]|[0-9]+[.)])\\s+)?[^A-Za-z0-9]*?(?<c>👍|:\\+1:|❌|:x:|❓|:question:|🔧|:wrench:|💭|🙃)").c) // "";

  ($final == "NEEDS_HUMAN") as $nh
  | ($conf < 0.85) as $low

  # Structured blockers from the agent, normalised and bounded.
  | ((if (.blockers | type) == "array" then .blockers else [] end)
     | map(select(type == "object")
           | { kind: (.kind | s | one_line | ascii_downcase),
               rule: (.rule | s | one_line | sub("^#+ *"; "") | cut(200)),
               files: ((if (.files | type) == "array" then .files else [] end)
                       | map(select(type == "string") | one_line | select(length > 0) | cut(200))
                       | ordered_unique),
               action: (.action | s | one_line | cut(300)) }
           | select(.kind != "" and (.rule != "" or .action != "")))
     | .[0:50]) as $blockers

  | ($blockers
     | map(. + { group: (
         if .kind == "rubric" then (if .rule == "" then "human" else section(.rule) end)
         elif .kind == "confidence" then (if $low and .action != "" then "fixable" else "human" end)
         else "human" end) })) as $grouped

  # A gate rule and a rubric heading often name the same reason. Leave out a
  # gate item when a human rubric item lists every one of its files (and the
  # gate list is complete): the rubric heading is the better name.
  | ($grouped | map(select(.group == "human" and .kind == "rubric" and .rule != ""))) as $rubric_human
  | ($gate
     | map(. as $g
           | select(($g.more // 0) > 0 or ($g.files | length) == 0
                    or (any($rubric_human[]; .files as $af | all($g.files[]; . as $f | any($af[]; . == $f))) | not))
           | (.reason | esc) + filelist(.files; .more))) as $gate_items

  | ($grouped | map(select(.group == "human")
       | (if .kind == "confidence" then "Confidence below the 0.85 approval threshold"
          elif .rule != "" then .rule else .action end | esc)
         + filelist(.files[0:5]; (.files | length) - 5))) as $agent_human

  | ($grouped | map(select(.group == "fixable")
       | (if .action != "" then (.action | sub("[.]$"; ""))
          else "Meet the rubric criterion “" + .rule + "”" end | esc)
         + (if .kind == "confidence" then " (confidence below 0.85)"
            elif .rule != "" then " (" + (.rule | esc) + ")" else "" end)
         | sentence_end)) as $agent_fixable

  # Low confidence blocks auto-approval, also when the agent itself said
  # NEEDS_HUMAN: list it when no confidence blocker explains it.
  | (if ($conf_override or ($nh and $low)) and ([$blockers[] | select(.kind == "confidence")] | length) == 0
     then ["Confidence below the 0.85 approval threshold"] else [] end) as $conf_items

  # Open ❌ (and ❓) findings, counted by where they are: inline comments, or
  # findings that are not tied to one line (findings_markdown). There each
  # block that starts with ❌ or ❓ (and has text after it) is one finding. A block
  # ends at a blank line or before a line (or list item) with a severity code.
  # The checklist does not repeat their text: it points to them.
  | def has_text:
      sub("^\\s*(?:(?:[-*+]|[0-9]+[.)])\\s+)?[^A-Za-z0-9`]*?(❌|:x:|❓|:question:)(\\*\\*|__)?\\s*"; "") | test("\\S");
    def emoji($c): if $c == ":x:" then "❌" elif $c == ":question:" then "❓" else $c end;
    def blocker($c): $c == "❌" or $c == ":x:" or $c == "❓" or $c == ":question:";
  ($findings[0]
     | map((lead) as $c
           | select(blocker($c))
           | emoji($c) as $e
           | { rank: (if $e == "❌" then 0 else 1 end), e: $e, src: "inline" })) as $inline_items
  | ([$nlf | gsub("\n(?=[ \t]*(?:(?:[-*+]|[0-9]+[.)])[ \t]+)?(?:\\*\\*|__)?(?:👍|:\\+1:|❌|:x:|❓|:question:|🔧|:wrench:|💭|🙃))"; "\n\n") | splits("\n[ \t]*\n") | select(test("\\S"))]
     | map({body: .} | (lead) as $c
           | select(blocker($c))
           | emoji($c) as $e
           | select(.body | has_text)
           | { rank: (if $e == "❌" then 0 else 1 end), e: $e, src: "other" })) as $nl_items
  # Only what blocks auto-approval: the ❌ findings. A ❓ question does not block,
  # so it is not listed. Exception: the agent escalated for FINDINGS (or BOTH) and
  # wrote no ❌, so its ❓ findings are what blocks.
  | ($inline_items + $nl_items | sort_by(.rank)) as $all_findings
  | (if any($all_findings[]; .rank == 0) then [$all_findings[] | select(.rank == 0)]
     elif $esctype == "FINDINGS" or $esctype == "BOTH" then $all_findings
     else [] end
    ) as $finding_items

  # Fallback: the agent says NEEDS_HUMAN but named no structured blocker.
  # Use its escalation_paths, all as human items.
  | ((if (.escalation_paths | type) == "array" then .escalation_paths else [] end)
     | map(select(type == "string") | one_line | select(length > 0) | cut(200) | esc)
     | .[0:20]) as $paths
  | ($nh and ($blockers | length) == 0
     and (($paths | length) > 0
          or ($gate_items + $conf_items + $finding_items | length) == 0)) as $fallback

  | (if $nh then
       $gate_items + $agent_human + $conf_items + (if $fallback then $paths else [] end)
     else [] end) as $h0
  | (if $nh then $agent_fixable + $finding_items else [] end) as $fixable
  | (if $nh and ($h0 | length) == 0 and ($fixable | length) == 0
     then ["a reason that the review did not name (see the details below)"]
     else $h0 end) as $human
  # Every human item comes from a review rule (an escalation rule or a heading in
  # the rubric "## Escalate to human" section). Then the headline says so, and
  # that there is nothing to fix for these items.
  # A gate error (gate.sh failed closed) is no rule either.
  | (($h0 | length) > 0 and ($conf_items | length) == 0 and ($fallback | not)
     and (any($gate[]; .reason == "gate error") | not)
     and all($grouped[] | select(.group == "human");
             .kind == "rubric" and .rule != "" and escalate_rule(.rule))) as $rules_only

  # The findings get one item that points to them, not one item each: their
  # text is in the inline comments and in the 💬 section already. Rubric
  # criteria keep one item each. The marker still counts every finding.
  | ($finding_items | length) as $nf
  | ($finding_items | map(select(.src == "inline")) | length) as $ni
  | ($nf - $ni) as $no
  | (if $nf == 0 then []
     else (if $finding_items[0].e == "❌"
           then ["Fix the \($nf) ❌ " + (if $nf == 1 then "finding" else "findings" end)]
           else ["Answer the \($nf) ❓ " + (if $nf == 1 then "question" else "questions" end)] end)
          | map(. + (if $local == "true" then " (see “💬 Findings”)."
                     elif $no == 0 then " (see the comments below)."
                     elif $ni == 0 then " (see “💬 findings not shown inline”)."
                     else " (\($ni) in the comments below, \($no) in “💬 findings not shown inline”)." end))
     end) as $finding_line
  | ($finding_line + $agent_fixable) as $shown
  | ($shown | capped("- [ ] ")) as $checklist

  | { human: ($human | length),
      fixable: ($fixable | length),
      md: ((
        (if $local == "true" then " before you open the PR (see “💬 Findings”)."
         else " before the human review (see the comments below)." end) as $also_end
        | if $nh | not then ["🤖 **No blockers found.**"]
        elif ($human | length) > 0 then
          (if $rules_only then
             ["🤖 **Needs a human approval.** The team\u2019s review rules always send changes in "
              + (if ($human | length) == 1
                 then "this area to a human. There is nothing to fix for it:"
                 else "these areas to a human. There is nothing to fix for them:" end), ""]
             + ($human | capped("- "))
           elif ($human | length) == 1
           then ["🤖 **Needs a human approval because of:** " + ($human[0] | sentence_end)]
           else ["🤖 **Needs a human approval because of:**", ""]
                + ($human | capped("- ")) end)
          # A human must approve anyway, so the rubric criteria for auto-approval do not
          # matter here, and the findings are in the comments already. One line points
          # to the blocking findings. The marker still counts every fixable item.
          + (($finding_items | map(select(.e == "❌")) | length) as $nx
             | ($finding_items | map(select(.e == "❓")) | length) as $nq
             | if $nx > 0 then
                 ["", "The review also found "
                      + (if $nx == 1 then "1 ❌ finding. Fix it" else "\($nx) ❌ findings. Fix them" end)
                      + $also_end]
               elif $nq > 0 then
                 ["", "The review also found "
                      + (if $nq == 1 then "1 ❓ question. Answer it" else "\($nq) ❓ questions. Answer them" end)
                      + $also_end]
               else [] end)
        else
          # No promise of an approval: the next review checks the whole PR again.
          ["🤖 **Auto-approval is blocked by:**", ""]
          + $checklist
          + ["", if $local == "true"
                 then "No rule needs a human approval. Run the local review again after your changes. It checks all changes again and can find new items."
                 else "No rule needs a human approval. To get a new review, push a commit or add the "
                      + ($opt_in | code) + " label again. The new review checks the whole PR and can find new items." end]
        end)
        + (if $fallback then ["", "_The reviewer did not list the blockers in detail._"] else [] end)
        # One small status line instead of two paragraphs.
        + ([ (if $local == "true" then
                (if $has_description == "false"
                 then "Local run: nothing is posted or approved. In CI this review would end with \($final) if the PR description meets the rubric. There is no PR description yet, so this run did not check it."
                 else "Local run: nothing is posted or approved. In CI this review would end with \($final)." end),
                (if $cfg_shadow == "true" then "The config runs CI in shadow mode, so CI approves nothing either." else empty end)
              elif $shadow == "true" then "Shadow mode: nothing is approved." else empty end),
             (if $nh then "This review does not check CI." else empty end) ]
           | if length > 0 then ["", "<sub>" + join(" ") + "</sub>"] else [] end)
        | join("\n")) }
' ai-review/verdict.json > checklist.json; then
  checklist_md=$(jq -r '.md' checklist.json)
  n_human=$(jq -r '.human' checklist.json)
  blockers_attr=" blockers=human:${n_human},fixable:$(jq -r '.fixable' checklist.json)"
  # The escalation_type value stays as it is (callers read it). Only its label
  # changes when no item needs a human, so the details agree with the headline.
  if [ "$verdict" = "NEEDS_HUMAN" ] && [ "$n_human" = "0" ]; then
    case "$esc" in
      POLICY) esc_label="POLICY — a rubric criterion is not met; no rule requires a human";;
      BOTH)   esc_label="BOTH — a rubric criterion is not met AND the agent objects";;
    esac
  fi
else
  # Display only: a checklist error must never stop the review from posting.
  echo "::warning::Could not build the checklist of blockers; posting the summary without it."
  checklist_md=""
  blockers_attr=""
fi

: > body-head.md
[ -n "$checklist_md" ] && printf '%s\n' "$checklist_md" > body-head.md

{
  echo "<details>"
  echo "<summary>Details — ${prefix}${verdict} · confidence ${confidence}</summary>"
  echo ""
  [ -n "$esc_label" ] && echo "- **Escalation type:** ${esc_label}"
  # The checklist above already lists the escalation paths. Show them here only
  # when there is no checklist.
  if [ -z "$checklist_md" ]; then
    if [ -n "$escalation_paths" ]; then
      echo "- **Escalation paths:** ${escalation_paths}"
    elif [ "$esc" = "POLICY" ] || [ "$esc" = "BOTH" ]; then
      echo "- **Escalation paths:** _not supplied_"
    fi
  fi
  echo "- **Reason:** ${reason}"
  echo "- **Test coverage:** ${tcov} — ${tnote}"
  [ -n "$gate_note" ] && echo "" && echo "$gate_note"
  [ -n "$conf_note" ] && echo "" && echo "$conf_note"
  [ -n "$approve_contradiction_note" ] && echo "" && echo "$approve_contradiction_note"
  if [ -n "$verification" ]; then
    echo ""
    printf '%s\n' "$verification"
  fi
  if [ "$inline_dropped" -gt 0 ]; then
    echo ""
    echo "> ⚠️ ${inline_dropped} additional line-specific finding(s) exceeded the ${INLINE_CAP}-comment cap and were omitted."
  fi
  echo ""
  if [ "$local_review" = "true" ]; then
    echo "<sub>Local review. The agent ran read-only in a separate Claude session; the gate and this verdict come from the same scripts as in CI. ${RUBRIC_REF:-Powered by \`pr-review-agent\`.}</sub>"
  else
    echo "<sub>Automated review. The agent runs read-only; this verdict is applied by a separate non-AI job, and hard escalation paths are enforced deterministically. ${RUBRIC_REF:-Powered by \`pr-review-agent\`.}</sub>"
  fi
  echo ""
  echo "</details>"
} > body-details.md

# body.md: the body without the extras that the post step adds (folded inline
# findings, already-raised findings, tip, footer, marker). The fallback budget
# below is derived from its size.
FOLD_INLINE=false WITH_EXTRAS=false bash "$(dirname "${BASH_SOURCE[0]}")/ai-review-build-body.sh" > body.md

# Own file (not appended to body.md) so the post step can emit it as the very
# LAST line of the review body, after any folded-in fallback findings — keeping
# the "body ends with the marker" contract and preventing marker-poisoning.
#
# `blockers=human:N,fixable:M` (the checklist counts) follows `shadow=`, and
# `config=` is appended LAST, so parsers that read the earlier attributes by
# name keep working. The name was validated by load-config.sh, and is checked against
# the same pattern here because it lands in a machine-read marker: anything else
# is left out, and a marker without `config=` counts toward every config's cap.
config_attr=""
if [[ "${CONFIG_NAME:-}" =~ ^[a-z0-9][a-z0-9._-]{0,63}$ ]] && [[ "$CONFIG_NAME" != *..* ]]; then
  config_attr=" config=${CONFIG_NAME}"
fi
printf '<!-- ai-review verdict=%s escalation_type=%s confidence=%s shadow=%s%s%s -->\n' \
  "$verdict" "$esc" "$confidence" "$SHADOW_MODE" "$blockers_attr" "$config_attr" > summary-marker.md

# commit_id anchors comments to the exact reviewed commit (HEAD_SHA); without it
# GitHub uses the PR's latest commit, so a push landing meanwhile could attach
# stale findings to unreviewed code. Omitted only if HEAD_SHA is unset.
# The path is posted verbatim: it must byte-match the diff to anchor, so unlike
# the body it is never @-/<!-- escaped.
jq -n --slurpfile n inline-norm.json --arg head "${HEAD_SHA:-}" --argjson cap "$INLINE_CAP" '
  {
    event: "COMMENT",
    comments: (
      $n[0][0:$cap]
      | map(
          {
            path: .path,
            line: .line,
            side: .side,
            body: (((.body + .ratings_md + .impact_md) | gsub("@"; "@\u200b")) + "\n\n<!-- ai-review-inline -->")
          }
          + (if .start_line != null
             then { start_line: .start_line, start_side: .start_side }
             else {} end)
        )
    )
  }
  + (if $head == "" then {} else { commit_id: $head } end)
' > review.json

# Fallback budget is DERIVED from body.md's size so the summary comment (base +
# folded fallback + marker) stays under GitHub's 65,536-char limit, which would
# otherwise 422 the post and lose everything. Reserve covers the framing the
# post step adds around the findings: the fallback and recap <details> blocks,
# the label tip, the model and cost footer (ai-review-footer.sh, up to ~350
# bytes) and the marker. Pinned by a test in ai-review-post-summary-as-review.
COMMENT_LIMIT=65536
FALLBACK_RESERVE=2000
# The dropped-duplicates recap (compact links, count-capped) is appended AFTER
# the fallback in build_body on the SAME body, so — as on the combined path —
# the fallback budget must leave room for it, or a saturated fallback plus the
# recap can push the body-only retry past COMMENT_LIMIT and 422 the review.
# dropped-duplicates.md is already written above (empty when nothing was
# de-duplicated), so subtract its actual size.
FALLBACK_BUDGET=$(( COMMENT_LIMIT - $(wc -c < body.md) - $(wc -c < dropped-duplicates.md) - FALLBACK_RESERVE ))
[ "$FALLBACK_BUDGET" -lt 0 ] && FALLBACK_BUDGET=0
jq -r --argjson cap "$INLINE_CAP" --argjson budget "$FALLBACK_BUDGET" '
  def esc: gsub("@"; "@\u200b") | gsub("<!--"; "<!-\u200b-");
  [ .[0:$cap][]
    | (if .start_line != null then "\(.start_line)-\(.line)" else "\(.line)" end) as $loc
    | ((.body + (.ratings_md | gsub("\n"; " ")) + (.impact_md | gsub("\n"; " "))) | esc) as $txt
    | "- `\(.path | esc):\($loc)` - \($txt)"
  ]
  | reduce .[] as $l ({out: [], used: 0, omitted: 0};
      if .omitted == 0 and (.used + ($l | length) + 1) <= $budget
      then {out: (.out + [$l]), used: (.used + ($l | length) + 1), omitted: 0}
      else {out: .out, used: .used, omitted: (.omitted + 1)} end)
  | (.out | join("\n"))
    + (if .omitted > 0
       then "\n- _(\(.omitted) further finding(s) omitted from this summary to stay within the comment size limit.)_"
       else "" end)
' inline-norm.json > inline-fallback.md

echo "verdict=$verdict" >> "$GITHUB_OUTPUT"
echo "escalation_type=$esc" >> "$GITHUB_OUTPUT"
