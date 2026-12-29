#!/usr/bin/env bash
# Usage: swift-scan-needed.sh EVENT, in a checkout of at least two commits. .github/workflows/codeql.yml runs the base
# branch's copy of this file, so a change here takes effect only once it is on that branch.
# Prints skip=true only for a pull request whose every changed path is one the app build never reads. Anything else,
# and anything that cannot be worked out, prints skip=false. When unsure about a path, leave it off the list.
set -u
export LC_ALL=C

skip=false
list=''
trap '[ -z "$list" ] || rm -f "$list"' EXIT

# Only the merge commit that GitHub checks out for a pull request has the base branch as its first parent.
# --no-renames lists both sides of a move, so a file moved out of Sources/ still counts. -z keeps each name as it is.
if [ "${1:-}" = pull_request ] && git rev-parse -q --verify 'HEAD^2' >/dev/null && list=$(mktemp) &&
  git diff --no-renames --ignore-submodules=none --name-only -z HEAD^1 HEAD >"$list" && [ -s "$list" ]; then
  skip=true
  while IFS= read -r -d '' path; do
    case $path in
      # A change to this check is tried with the scan it controls.
      scripts/swift-scan-needed.sh) skip=false ;;
      docs/* | hub/* | fixtures/* | tools/* | scripts/* | .github/ISSUE_TEMPLATE/*) ;;
      .github/PULL_REQUEST_TEMPLATE.md | .github/CODEOWNERS | .github/release.yml) ;;
      CITATION.cff | .clean-development.json) ;;
      */*) skip=false ;;
      *.md) ;;
      *) skip=false ;;
    esac
  done <"$list" || skip=false
fi

echo "skip=$skip"
