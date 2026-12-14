#!/usr/bin/env bash
# Starts a local pr-review-agent review in the current repository. A launcher
# (for example a repository skill such as Hub's hub-local-review) runs this from
# the pinned commit. The review logic comes from the pr-review-agent commit that
# this repository's caller workflow pins, which is exactly what CI runs for it,
# or from a local checkout (--agent-dir).
#
#   1. Find the caller on origin/<default branch> (not the working tree: CI runs
#      the caller from the merge ref, so a pin bumped there applies here too).
#   2. Pick the logic: --agent-dir, --ref, or the pin.
#   3. Check that the pinned commit is on main of camunda/pr-review-agent (the
#      tarball endpoint also serves fork commits). --ref skips the check.
#   4. Download the commit once to ${XDG_CACHE_HOME:-~/.cache}/pr-review-agent/<sha>.
#   5. Run its scripts/local-review.sh (interface LOCAL_REVIEW_API=1).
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

# Fetches branch $1 into refs/remotes/origin/$1. When git cannot reach origin
# (for example an SSH remote without a loaded key), it fetches from the GitHub
# URL $2 over HTTPS with the developer's gh login instead.
# LOCAL_REVIEW_FETCHED lists the branches that this run fetched already (an outer
# launcher sets it too); they are not fetched again.
fetch_branch() {
  local ref="+refs/heads/$1:refs/remotes/origin/$1" err
  case " ${LOCAL_REVIEW_FETCHED:-} " in *" $1 "*) return 0 ;; esac
  if err=$(GIT_TERMINAL_PROMPT=0 git fetch --quiet origin "$ref" 2>&1 >/dev/null); then
    :
  elif [ -n "${2:-}" ] && GIT_TERMINAL_PROMPT=0 git -c credential.helper= \
      -c 'credential.helper=!gh auth git-credential' fetch --quiet "$2" "$ref" 2>/dev/null; then
    echo "local-review: git fetch origin failed; fetched $1 from $2 with your gh login instead" >&2
  else
    echo "$err" >&2
    return 1
  fi
  export LOCAL_REVIEW_FETCHED="${LOCAL_REVIEW_FETCHED:+$LOCAL_REVIEW_FETCHED }$1"
}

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
fetch_branch "$default" "$(jq -r '.url // ""' <<<"$repo_json")" || fail 1 "could not fetch origin/${default}"

# --- 1. Callers: "<workflow>\t<ref>\t<config>\t<version comment>" -------------
callers=""
while IFS= read -r wf; do
  case "$wf" in *.yml|*.yaml) ;; *) continue ;; esac
  rows=$(git show "origin/${default}:${wf}" | yq -r "
    .jobs[] | select((.uses // \"\") | test(\"${USES_RE}\"))
    | [.uses, (.with.config // \"\"), (.uses | line_comment)] | @tsv" 2>/dev/null) || continue
  while IFS=$'\t' read -r uses cfg comment; do
    [ -n "$uses" ] || continue
    callers+="${wf}"$'\t'"${uses#*@}"$'\t'"${cfg}"$'\t'"${comment}"$'\n'
  done <<<"$rows"
done < <(git ls-tree --name-only "origin/${default}" .github/workflows/)

[ -z "$config" ] || callers=$(awk -F'\t' -v c="$config" '$3 == c' <<<"$callers")
callers=$(grep . <<<"$callers" || true)
if [ -z "$callers" ]; then
  fail 11 "no workflow on origin/${default} calls ${AGENT_REPO}${config:+ with config '$config'}"
fi
if [ "$(wc -l <<<"$callers")" -gt 1 ]; then
  awk -F'\t' '{ print "config=" $3 " workflow=" $1 }' <<<"$callers"
  echo "local-review: several pr-review-agent configs; pick one with --config" >&2
  exit 10
fi
IFS=$'\t' read -r _ pin config version <<<"$callers"
[ -n "$config" ] || fail 11 "the caller workflow passes no 'config' input"

# --- 2.–4. The logic ------------------------------------------------------------
resolve_sha() {
  if [[ "$1" =~ ^[0-9a-f]{40}$ ]]; then echo "$1"; return; fi
  gh api "repos/${AGENT_REPO}/commits/$1" --jq .sha
}

if [ -n "$agent_dir" ]; then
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
    mv "$tmp" "$logic" 2>/dev/null || rm -rf "$tmp" # A parallel run won the race.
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
