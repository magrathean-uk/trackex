#!/usr/bin/env bash
# Checks that GitHub holds trackex as private storage only (DEC-001, A1):
# the repository is PRIVATE, Actions are disabled, there are no webhooks and no
# deploy keys, and the commit (default: local `main`) is on GitHub's `main`.
# Every answer comes from the GitHub API through `gh`, never from local
# tracking refs. Every check runs; the exit code is 1 if any failed, 2 on usage.
#
# Usage: tools/release/check-remote.sh [--commit <sha>]
set -uo pipefail

usage() { echo "usage: $0 [--commit <sha>]" >&2; exit 2; }

commit=""
while [ $# -gt 0 ]; do
  case "$1" in
    --commit)
      [ $# -ge 2 ] || usage
      commit="$2"; shift 2 ;;
    *) usage ;;
  esac
done

failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
pass() { echo "ok: $*"; }

url="$(git remote get-url origin 2>/dev/null)" || { echo "FAIL: no origin remote" >&2; exit 1; }
case "$url" in
  https://github.com/*) repo="${url#https://github.com/}" ;;
  git@github.com:*) repo="${url#git@github.com:}" ;;
  ssh://git@github.com/*) repo="${url#ssh://git@github.com/}" ;;
  *) echo "FAIL: origin is not a GitHub repository: $url" >&2; exit 1 ;;
esac
repo="${repo%.git}"
repo="${repo%/}"
if ! [[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
  echo "FAIL: cannot parse owner/name from origin: $url" >&2; exit 1
fi

if [ -z "$commit" ]; then
  commit="$(git rev-parse --verify --quiet 'refs/heads/main^{commit}')" \
    || { echo "FAIL: no local main branch to check" >&2; exit 1; }
fi
if ! [[ "$commit" =~ ^[0-9a-f]{7,40}$ ]]; then
  echo "FAIL: commit must be a hex sha: $commit" >&2; exit 1
fi

echo "repository: $repo"
echo "commit: $commit"

# ask <description> <expected> <gh args...>: runs gh and compares its trimmed output.
ask() {
  local what="$1" want="$2" got
  shift 2
  if ! got="$(gh "$@" 2>&1)"; then
    fail "$what: gh failed: $got"
    return
  fi
  got="$(printf '%s' "$got" | tr -d '[:space:]')"
  if [ "$got" = "$want" ]; then
    pass "$what is $got"
  else
    fail "$what is '$got', expected '$want'"
  fi
}

ask "visibility" PRIVATE repo view "$repo" --json visibility --jq .visibility
ask "actions enabled" false api "repos/$repo/actions/permissions" --jq .enabled
ask "webhook count" 0 api "repos/$repo/hooks" --jq length
ask "deploy key count" 0 api "repos/$repo/keys" --jq length

# compare main...<sha>: "identical" or "behind" means the commit is main or an
# ancestor of it on GitHub; an unknown commit makes gh fail.
if ! status="$(gh api "repos/$repo/compare/main...$commit" --jq .status 2>&1)"; then
  fail "commit $commit is not on GitHub's main: gh failed: $status"
else
  status="$(printf '%s' "$status" | tr -d '[:space:]')"
  case "$status" in
    identical|behind) pass "commit $commit is on GitHub's main ($status)" ;;
    *) fail "commit $commit is not on GitHub's main (compare status '$status')" ;;
  esac
fi

if [ "$failures" -gt 0 ]; then
  echo "check-remote: $failures check(s) failed" >&2
  exit 1
fi
echo "check-remote: all checks passed"
