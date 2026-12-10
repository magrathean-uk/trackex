#!/usr/bin/env bash
# Tests for tools/release/check-remote.sh with a stubbed gh: the passing case
# and each failure the check must catch. Run by tools/release/tests/run.sh.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../check-remote.sh"
work="$(mktemp -d "${TMPDIR:-/tmp}/check-remote-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/bin"
cp "$here/gh-stub" "$work/bin/gh"
chmod +x "$work/bin/gh"

# A throwaway repository: local main is one commit, and a local tracking ref
# claims a second commit is on origin/main although GitHub (the stub) says not.
repo="$work/repo"
git init -q -b main "$repo"
git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m one
git -C "$repo" remote add origin https://github.com/example-owner/trackex.git
main_sha="$(git -C "$repo" rev-parse main)"
git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m two
tracked_sha="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" update-ref refs/remotes/origin/main "$tracked_sha"
git -C "$repo" update-ref refs/heads/main "$main_sha"

passed=0
failed=0
out="$work/out"

# run_case <name> <expected exit> <expected output fragment> [VAR=value ...] -- [args]
run_case() {
  local name="$1" want_rc="$2" want_text="$3" rc
  shift 3
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ $# -gt 0 ] && shift
  : > "$work/log"
  (
    cd "$repo" || exit 99
    export PATH="$work/bin:$PATH" STUB_LOG="$work/log"
    export STUB_VISIBILITY=PUBLIC STUB_ACTIONS=false STUB_HOOKS=0 STUB_KEYS=0 STUB_COMPARE=identical
    for e in "${envs[@]+"${envs[@]}"}"; do export "${e?}"; done
    "$script" "$@"
  ) > "$out" 2>&1
  rc=$?
  if [ "$rc" -eq "$want_rc" ] && grep -qF -- "$want_text" "$out"; then
    passed=$((passed + 1)); echo "PASS $name"
  else
    failed=$((failed + 1))
    echo "FAIL $name: exit $rc (want $want_rc), output lacks '$want_text':"
    sed 's/^/    /' "$out"
  fi
}

# expect_logged <name> <fragment>: the last case asked GitHub with this fragment.
expect_logged() {
  if grep -qF -- "$2" "$work/log"; then
    passed=$((passed + 1)); echo "PASS $1"
  else
    failed=$((failed + 1)); echo "FAIL $1: gh log lacks '$2':"; sed 's/^/    /' "$work/log"
  fi
}

run_case "all checks pass" 0 "all checks passed"
expect_logged "default commit is local main" "compare/main...$main_sha"
expect_logged "repository comes from origin" "repos/example-owner/trackex/hooks"

run_case "ancestor of GitHub main passes" 0 "on GitHub's main (behind)" STUB_COMPARE=behind
run_case "--commit is asked of GitHub" 0 "all checks passed" -- --commit "$tracked_sha"
expect_logged "--commit sha reaches compare" "compare/main...$tracked_sha"

run_case "private repository fails" 1 "visibility is 'PRIVATE'" STUB_VISIBILITY=PRIVATE
run_case "internal repository fails" 1 "visibility is 'INTERNAL'" STUB_VISIBILITY=INTERNAL
run_case "actions enabled fails" 1 "actions enabled is 'true'" STUB_ACTIONS=true
run_case "webhook present fails" 1 "webhook count is '1'" STUB_HOOKS=1
run_case "deploy key present fails" 1 "deploy key count is '2'" STUB_KEYS=2
run_case "commit ahead of main fails" 1 "compare status 'ahead'" STUB_COMPARE=ahead
run_case "diverged commit fails" 1 "compare status 'diverged'" STUB_COMPARE=diverged
run_case "commit unknown to GitHub fails despite tracking ref" 1 "not on GitHub's main: gh failed" \
  STUB_COMPARE=FAIL -- --commit "$tracked_sha"
run_case "gh error on visibility fails" 1 "visibility: gh failed" STUB_VISIBILITY=FAIL
run_case "gh error on actions fails" 1 "actions enabled: gh failed" STUB_ACTIONS=FAIL
run_case "gh error on hooks fails" 1 "webhook count: gh failed" STUB_HOOKS=FAIL
run_case "gh error on keys fails" 1 "deploy key count: gh failed" STUB_KEYS=FAIL
run_case "every failure is reported" 1 "5 check(s) failed" \
  STUB_VISIBILITY=PRIVATE STUB_ACTIONS=true STUB_HOOKS=1 STUB_KEYS=1 STUB_COMPARE=ahead
original="$(git -C "$repo" remote get-url origin)"
for rejected in "unrecognised-origin" "$original/unrecognised-origin"; do
  git -C "$repo" remote set-url origin "$rejected"
  run_case "rejects malformed origin" 1 "FAIL:"
  if grep -qF -- "$rejected" "$out"; then
    failed=$((failed + 1)); echo "FAIL rejected origin appeared in stderr"
  else
    passed=$((passed + 1)); echo "PASS rejected origin omitted from stderr"
  fi
done
git -C "$repo" remote set-url origin "$original"

run_case "non-hex --commit is refused" 1 "commit must be a hex sha" -- --commit 'main;x'
run_case "--commit without value is usage error" 2 "usage:" -- --commit
run_case "unknown argument is usage error" 2 "usage:" -- --bogus

git -C "$repo" remote set-url origin https://gitlab.example.invalid/o/trackex.git
run_case "non-GitHub origin fails" 1 "origin is not a GitHub repository"
git -C "$repo" remote set-url origin git@github.com:example-owner/trackex.git
run_case "ssh origin is parsed" 0 "repository: example-owner/trackex"
git -C "$repo" remote remove origin
run_case "missing origin fails" 1 "no origin remote"
git -C "$repo" remote add origin https://github.com/example-owner/trackex
git -C "$repo" checkout -q --detach && git -C "$repo" branch -q -D main
run_case "missing local main fails" 1 "no local main branch"

echo "passed: $passed, failed: $failed"
[ "$failed" -eq 0 ]
