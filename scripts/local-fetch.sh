#!/usr/bin/env bash
# Sourced by local-bootstrap.sh and local-review.sh; defines fetch_branch.
#
# fetch_branch BRANCH [GITHUB_URL] fetches BRANCH into refs/remotes/origin/BRANCH.
# When git cannot reach origin (for example an SSH remote without a loaded key,
# or an old repository name), it fetches from GITHUB_URL over HTTPS with the
# developer's gh login instead. LOCAL_REVIEW_FETCHED lists the branches that this
# run fetched already (an outer launcher sets it too); they are not fetched again.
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
