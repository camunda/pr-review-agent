#!/usr/bin/env bash
# Hands the agent's verdict and dedup files from the `review` job to the
# `decide` job as job outputs, not as an artifact. The reviewed repository can
# be public, and artifacts of a public repository can be downloaded by any
# signed-in user, so no agent output is stored as an artifact.
#
# HANDOFF=export (review job, after ai-review-mask-session.sh FILE...)
#   Reads ai-review/verdict.json (required) and ai-review/dedup.json (optional)
#   and writes them as compact, single-line JSON to $GITHUB_OUTPUT as
#   `verdict` and `dedup`. Fails closed: a missing verdict, a symlink or any
#   other non-regular file, content that is not exactly one JSON value, or a
#   file larger than HANDOFF_MAX_BYTES writes no output and exits non-zero, so
#   `decide` does not run.
#
# HANDOFF=import (decide job)
#   Writes VERDICT_JSON (required) and DEDUP_JSON (optional, from env) to
#   ai-review/verdict.json and ai-review/dedup.json. Fails closed when
#   VERDICT_JSON is empty (for example when the runner dropped the output) or
#   when a value is not exactly one JSON value.
#
# A single-line value cannot break out of `name=value` in $GITHUB_OUTPUT, so
# agent text cannot set other outputs. Each value must also fit in one
# environment variable of the import step (Linux limit: 128 KiB per variable),
# which HANDOFF_MAX_BYTES keeps below.
set -uo pipefail

MAX="${HANDOFF_MAX_BYTES:-120000}"

# one_json FILE — print FILE as compact JSON if it holds exactly one JSON value.
one_json() {
  jq -cn '[inputs] | if length == 1 then .[0] else error("expected exactly one JSON value, got \(length)") end' "$1"
}

case "${HANDOFF:-}" in
  export)
    out=""
    for name in verdict dedup; do
      f="ai-review/${name}.json"
      if [ -L "$f" ]; then
        echo "::error::$f is a symlink; refusing to hand it over"
        exit 1
      fi
      if [ ! -e "$f" ]; then
        [ "$name" = dedup ] && continue
        echo "::error::$f is missing"
        exit 1
      fi
      if [ ! -f "$f" ]; then
        echo "::error::$f is not a regular file; refusing to hand it over"
        exit 1
      fi
      if ! json="$(one_json "$f")"; then
        echo "::error::$f is not exactly one JSON value; refusing to hand it over"
        exit 1
      fi
      size="$(printf '%s' "$json" | wc -c | tr -d ' ')"
      if [ "$size" -gt "$MAX" ]; then
        echo "::error::$f is ${size} bytes as compact JSON, more than the limit of ${MAX} bytes for a job output"
        exit 1
      fi
      out+="${name}=${json}"$'\n'
    done
    # Written only after every check passed: all outputs or none.
    printf '%s' "$out" >> "$GITHUB_OUTPUT"
    ;;
  import)
    mkdir -p ai-review
    if [ -z "${VERDICT_JSON:-}" ]; then
      echo "::error::No verdict from the review job. The runner drops a job output that contains a secret value."
      exit 1
    fi
    tmp="$(mktemp "${RUNNER_TEMP:-/tmp}/ai-review-handoff.XXXXXX")" || exit 1
    printf '%s' "$VERDICT_JSON" > "$tmp"
    one_json "$tmp" > ai-review/verdict.json || {
      rm -f "$tmp" ai-review/verdict.json
      echo "::error::The verdict from the review job is not exactly one JSON value"
      exit 1
    }
    rm -f ai-review/dedup.json
    if [ -n "${DEDUP_JSON:-}" ]; then
      printf '%s' "$DEDUP_JSON" > "$tmp"
      one_json "$tmp" > ai-review/dedup.json || {
        rm -f "$tmp" ai-review/verdict.json ai-review/dedup.json
        echo "::error::The dedup result from the review job is not exactly one JSON value"
        exit 1
      }
    fi
    rm -f "$tmp"
    ;;
  *)
    echo "::error::HANDOFF must be export or import"
    exit 2
    ;;
esac
