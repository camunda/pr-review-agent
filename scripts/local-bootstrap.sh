#!/usr/bin/env bash
# Starts a local pr-review-agent review in the current repository. A launcher
# (for example a repository skill such as Hub's hub-local-review) runs this from
# the pinned commit. The review logic comes from the pr-review-agent commit that
# this repository's caller workflow pins, which is exactly what CI runs for it,
# or from a local checkout (--agent-dir).
#
#   1. Find the caller on the default branch of the repository that gh selects
#      (fetched into refs/local-review/<default>; not the working tree: CI runs
#      the caller from the merge ref, so a pin bumped there applies here too).
#   2. Pick the logic: --agent-dir, --ref, or the pin.
#   3. Check that the pinned commit is on main of camunda/pr-review-agent (the
#      tarball endpoint also serves fork commits). --ref skips the check.
#   4. Download the commit once to ${XDG_CACHE_HOME:-~/.cache}/pr-review-agent/<sha>.
#   5. Run its scripts/local-review.sh (interface LOCAL_REVIEW_API=1).
#
# A launcher that already chose, checked and downloaded the logic (Hub's run.sh)
# sets LOCAL_REVIEW_LOGIC_LABEL (the header text, e.g. "af6df3e (pinned v2.1.0)").
# Steps 2–4 are then skipped: this script runs the logic it belongs to (its own
# folder's parent) and does not take --agent-dir or --ref.
#
# usage: local-bootstrap.sh [--agent-dir PATH] [--ref REF] [--config NAME]
#                           [--base BRANCH] [--description FILE] [--model MODEL]
#
# Exit codes (interface API 1; launchers rely on them):
#   0   review printed (or nothing to review)
#   1   the review failed
#   2   bad usage
#   10  several configs; stdout lists "config=<name> workflow=<file>"
#   11  no caller workflow (or none with --config)
#   12  the logic has no compatible scripts/local-review.sh (pin too old)
#   13  the pinned commit is not on main of camunda/pr-review-agent
#   14  not in a git repository with a GitHub remote 'origin'
set -euo pipefail

AGENT_REPO=camunda/pr-review-agent
USES_RE='^camunda/pr-review-agent/\.github/workflows/pr-review\.yml@'

usage() {
  echo "usage: local-bootstrap.sh [--agent-dir PATH] [--ref REF] [--config NAME] [--base BRANCH] [--description FILE] [--model MODEL]" >&2
  exit 2
}
fail() { local code=$1; shift; echo "local-review: $*" >&2; exit "$code"; }

# shellcheck source=local-fetch.sh
. "$(dirname "${BASH_SOURCE[0]}")/local-fetch.sh"

agent_dir="" ref="" config="" base="" description="" model=""
while [ $# -gt 0 ]; do
  case "$1" in
    --agent-dir|--ref|--config|--base|--description|--model)
      [ $# -ge 2 ] || usage
      case "$1" in
        --agent-dir) agent_dir=$2 ;; --ref) ref=$2 ;; --config) config=$2 ;;
        --base) base=$2 ;; --description) description=$2 ;; --model) model=$2 ;;
      esac
      shift 2 ;;
    -h|--help) usage ;;
    *) echo "local-review: unknown option '$1'" >&2; usage ;;
  esac
done

# Paths the user gave are relative to where they started.
[ -z "$description" ] || [ -r "$description" ] || fail 2 "cannot read the --description file '${description}'"
[ -z "$description" ] || description=$(cd "$(dirname "$description")" && echo "$PWD/$(basename "$description")")
[ -z "$agent_dir" ] || agent_dir=$(cd "$agent_dir" 2>/dev/null && pwd) || fail 1 "--agent-dir does not exist"

top=$(git rev-parse --show-toplevel 2>/dev/null) \
  || fail 14 "local review needs a git repository with a GitHub remote 'origin'"
cd "$top"
origin_url=$(git remote get-url origin 2>/dev/null) \
  || fail 14 "local review needs a git repository with a GitHub remote 'origin'"
case "$origin_url" in
  *github.com*|/*|file://*) ;; # Local paths only occur in tests.
  *) fail 14 "local review needs a git repository with a GitHub remote 'origin' (origin is $origin_url)" ;;
esac

repo_json=$(gh repo view --json defaultBranchRef,url) \
  || fail 1 "gh repo view failed; is gh installed and logged in (gh auth login)?"
default=$(jq -r '.defaultBranchRef.name' <<<"$repo_json")
fetch_branch "$default" "$(jq -r '.url // ""' <<<"$repo_json")" || fail 1 "could not fetch the default branch '${default}'"

# --- 1. Callers: "<workflow>\t<ref>\t<config>\t<version comment>" -------------
callers=""
while IFS= read -r wf; do
  case "$wf" in *.yml|*.yaml) ;; *) continue ;; esac
  rows=$(git show "refs/local-review/${default}:${wf}" | yq -r "
    .jobs[] | select((.uses // \"\") | test(\"${USES_RE}\"))
    | [.uses, (.with.config // \"\"), (.uses | line_comment)] | @tsv" 2>/dev/null) || continue
  while IFS=$'\t' read -r uses cfg comment; do
    [ -n "$uses" ] || continue
    callers+="${wf}"$'\t'"${uses#*@}"$'\t'"${cfg}"$'\t'"${comment}"$'\n'
  done <<<"$rows"
done < <(git ls-tree --name-only "refs/local-review/${default}" .github/workflows/)

[ -z "$config" ] || callers=$(awk -F'\t' -v c="$config" '$3 == c' <<<"$callers")
callers=$(grep . <<<"$callers" || true)
if [ -z "$callers" ]; then
  fail 11 "no workflow on the default branch '${default}' calls ${AGENT_REPO}${config:+ with config '$config'}"
fi
# Several workflows (or jobs) can run one config, for example on pull_request and
# on merge_group. With the same pin they are one caller. The pin does not count
# when --ref, --agent-dir or a launcher chooses the logic.
if [ -n "$ref$agent_dir${LOCAL_REVIEW_LOGIC_LABEL:-}" ]; then
  callers=$(awk -F'\t' '!seen[$3]++' <<<"$callers")
else
  callers=$(awk -F'\t' '!seen[$2 FS $3]++' <<<"$callers")
fi
if [ "$(cut -f3 <<<"$callers" | sort -u | wc -l)" -gt 1 ]; then
  awk -F'\t' '!seen[$3]++ { print "config=" $3 " workflow=" $1 }' <<<"$callers"
  echo "local-review: several pr-review-agent configs; pick one with --config" >&2
  exit 10
fi
if [ "$(wc -l <<<"$callers")" -gt 1 ]; then
  wfs=$(cut -f1 <<<"$callers" | awk '!seen[$0]++' | paste -sd, - | sed 's/,/, /g')
  fail 1 "config '$(head -n1 <<<"$callers" | cut -f3)' is pinned to different commits in ${wfs}; align the pins, or choose the logic with --ref or --agent-dir"
fi
IFS=$'\t' read -r _ pin config version <<<"$callers"
[ -n "$config" ] || fail 11 "the caller workflow passes no 'config' input"

# --- 2.–4. The logic ------------------------------------------------------------
resolve_sha() {
  if [[ "$1" =~ ^[0-9a-f]{40}$ ]]; then echo "$1"; return; fi
  gh api "repos/${AGENT_REPO}/commits/$1" --jq .sha
}

if [ -n "${LOCAL_REVIEW_LOGIC_LABEL:-}" ]; then
  [ -z "$agent_dir$ref" ] || fail 2 "the launcher already chose the review logic; --agent-dir and --ref go to the launcher"
  logic=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
  label=$LOCAL_REVIEW_LOGIC_LABEL
elif [ -n "$agent_dir" ]; then
  logic=$agent_dir
  label="local checkout ${agent_dir} (NOT the pin)"
else
  if [ -n "$ref" ]; then
    sha=$(resolve_sha "$ref") || fail 1 "could not resolve --ref '$ref' in ${AGENT_REPO}"
    label="${sha:0:7} (NOT the pin, unverified)"
  else
    sha=$(resolve_sha "$pin") || fail 1 "could not resolve the pin '$pin' in ${AGENT_REPO}"
    [ -n "$version" ] || { [[ "$pin" =~ ^[0-9a-f]{40}$ ]] || version=$pin; }
    status=$(gh api "repos/${AGENT_REPO}/compare/main...${sha}" --jq .status) \
      || fail 1 "could not check the pin ${sha} against main of ${AGENT_REPO}"
    case "$status" in
      behind|identical) ;;
      *) fail 13 "the pinned commit ${sha} is not on main of ${AGENT_REPO}; use --ref to run it anyway" ;;
    esac
    label="${sha:0:7} (pinned${version:+ $version})"
  fi
  cache="${XDG_CACHE_HOME:-$HOME/.cache}/pr-review-agent"
  logic="${cache}/${sha}"
  if [ ! -d "$logic" ]; then
    mkdir -p "$cache"
    tmp=$(mktemp -d "${cache}/.${sha}.XXXXXX")
    if ! gh api "repos/${AGENT_REPO}/tarball/${sha}" > "${tmp}.tgz" \
        || ! tar -xzf "${tmp}.tgz" --strip-components=1 -C "$tmp"; then
      rm -rf "$tmp" "${tmp}.tgz"
      fail 1 "could not download ${AGENT_REPO}@${sha}"
    fi
    rm -f "${tmp}.tgz"
    # When a parallel run created $logic first, mv puts tmp inside it; drop that.
    mv "$tmp" "$logic" 2>/dev/null || true
    rm -rf "$tmp" "${logic:?}/$(basename "$tmp")"
  fi
fi

if [ ! -f "${logic}/scripts/local-review.sh" ]; then
  fail 12 "this repository pins ${version:-${pin}}; local review needs a newer release of ${AGENT_REPO}. Bump the pin, or use --agent-dir or --ref"
fi

# --- 5. Run -------------------------------------------------------------------------
set +e
LOCAL_REVIEW_API=1 AGENT_DIR="$logic" CONFIG_NAME="$config" AGENT_REF_LABEL="$label" \
  BASE_BRANCH="$base" DESCRIPTION_FILE="$description" LOCAL_REVIEW_MODEL="$model" bash "${logic}/scripts/local-review.sh"
rc=$?
set -e
case "$rc" in
  0) exit 0 ;;
  64) fail 12 "the review logic at ${label} does not support this launcher (LOCAL_REVIEW_API=1)" ;;
  *) exit 1 ;;
esac
