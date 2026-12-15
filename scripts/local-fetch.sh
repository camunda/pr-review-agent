#!/usr/bin/env bash
# Sourced by local-bootstrap.sh and local-review.sh; defines fetch_branch.
#
# fetch_branch BRANCH [GITHUB_URL] fetches BRANCH into refs/local-review/BRANCH.
# GITHUB_URL is the repository that gh selects (gh repo view), which is the one
# CI reviews. When origin is that repository, the fetch goes to origin. When git
# cannot reach origin (for example an SSH remote without a loaded key, or an old
# repository name), it fetches from GITHUB_URL over HTTPS with the developer's
# gh login instead. When origin is another repository (a fork, or gh set-default
# points elsewhere), it fetches from GITHUB_URL directly. The refs live outside
# refs/remotes/origin so that a fetch from GITHUB_URL never moves origin's refs.
# LOCAL_REVIEW_FETCHED lists the branches that this run fetched already (an outer
# launcher sets it too); they are not fetched again.

# Prints "owner/repo" for a GitHub URL (lower case), or the URL as it is.
local_review_repo_id() {
  local u="${1%/}"
  u="${u%.git}"
  case "$u" in
    git@github.com:*) u="${u#git@github.com:}" ;;
    ssh://git@github.com/*) u="${u#ssh://git@github.com/}" ;;
    https://github.com/*) u="${u#https://github.com/}" ;;
    http://github.com/*) u="${u#http://github.com/}" ;;
    *) printf '%s\n' "$u"; return 0 ;;
  esac
  printf '%s\n' "$u" | tr '[:upper:]' '[:lower:]'
}

fetch_branch() {
  local ref="+refs/heads/$1:refs/local-review/$1" url="${2:-}" origin_url err
  case " ${LOCAL_REVIEW_FETCHED:-} " in *" $1 "*) return 0 ;; esac
  # The configured URL, before url.<base>.insteadOf rewrites it.
  origin_url=$(git config --get remote.origin.url 2>/dev/null) || origin_url=""
  if [ -n "$url" ] && [ "$(local_review_repo_id "$origin_url")" != "$(local_review_repo_id "$url")" ]; then
    if ! err=$(GIT_TERMINAL_PROMPT=0 git -c credential.helper= \
        -c 'credential.helper=!gh auth git-credential' fetch --quiet "$url" "$ref" 2>&1 >/dev/null); then
      echo "$err" >&2
      return 1
    fi
    echo "local-review: origin is not $(local_review_repo_id "$url"); fetched $1 from $url with your gh login" >&2
  elif err=$(GIT_TERMINAL_PROMPT=0 git fetch --quiet origin "$ref" 2>&1 >/dev/null); then
    :
  elif [ -n "$url" ] && GIT_TERMINAL_PROMPT=0 git -c credential.helper= \
      -c 'credential.helper=!gh auth git-credential' fetch --quiet "$url" "$ref" 2>/dev/null; then
    echo "local-review: git fetch origin failed; fetched $1 from $url with your gh login instead" >&2
  else
    echo "$err" >&2
    return 1
  fi
  export LOCAL_REVIEW_FETCHED="${LOCAL_REVIEW_FETCHED:+$LOCAL_REVIEW_FETCHED }$1"
}
