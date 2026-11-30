#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "${repo_root}/update.sh"
test_root=$(mktemp -d)
trap 'rm -rf "${test_root}"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "expected '$1', got '$2'"; }

# Real clones and pushes stay in disposable local repos.
export GIT_CONFIG_GLOBAL="${test_root}/gitconfig"
git config --global user.name 'Updater tests'
git config --global user.email tests@wodby.invalid
git config --global commit.gpgsign false
git config --global tag.gpgsign false
git config --global init.defaultBranch master
export IMAGES_UPDATE_PUSH=1

origin="${test_root}/origin.git"
git init -q --bare "${origin}"
git clone -q "${origin}" "${test_root}/seed"
(
  cd "${test_root}/seed"
  printf 'version 1\n' > version
  printf 'digest 1\n' > digest
  git add version digest
  git commit -qm 'Initial'
  git push -q origin master
)

# Clone the origin, as each job does at its start.
clone() {
  git clone -q "${origin}" "${test_root}/$1"
}

# Commit one file change in a clone.
commit_change() {
  local checkout="$1" file="$2" content="$3"

  printf '%s\n' "${content}" > "${test_root}/${checkout}/${file}"
  git -C "${test_root}/${checkout}" commit -qam "Update ${file} to ${content}"
}

origin_log() {
  git --git-dir="${origin}" log --format=%s master | paste -sd '|' -
}

# Another job pushes after this job cloned: the push replays this job's commit
# on top of it.
clone job
clone other
commit_change other digest 'digest 2'
git -C "${test_root}/other" push -q origin master
commit_change job version 'version 2'
(cd "${test_root}/job" && _git_push origin 2>/dev/null) || fail "branch push after a concurrent push failed"
assert_eq 'Update version to version 2|Update digest to digest 2|Initial' "$(origin_log)"
assert_eq "$(git --git-dir="${origin}" rev-parse master)" "$(git -C "${test_root}/job" rev-parse HEAD)"

# The explicit branch form is retried the same way.
rm -rf "${test_root}/job" "${test_root}/other"
clone job
clone other
commit_change other digest 'digest 3'
git -C "${test_root}/other" push -q origin master
commit_change job version 'version 3'
(cd "${test_root}/job" && _git_push origin HEAD:refs/heads/master 2>/dev/null) ||
  fail "explicit branch push after a concurrent push failed"
assert_eq 'Update version to version 3|Update digest to digest 3' "$(origin_log | cut -d'|' -f1-2)"

# A conflicting remote change still fails, and the clone is left as it was.
rm -rf "${test_root}/job" "${test_root}/other"
clone job
clone other
commit_change other version 'version 4'
git -C "${test_root}/other" push -q origin master
commit_change job version 'version 5'
local_head=$(git -C "${test_root}/job" rev-parse HEAD)
if (cd "${test_root}/job" && _git_push origin 2>/dev/null); then
  fail "conflicting push succeeded"
fi
assert_eq "${local_head}" "$(git -C "${test_root}/job" rev-parse HEAD)"
[[ ! -d "$(git -C "${test_root}/job" rev-parse --git-path rebase-merge)" ]] || fail "rebase left in progress"
assert_eq 'Update version to version 4' "$(origin_log | cut -d'|' -f1)"

# A push that also sends a tag is not rebased: the tag must stay on the commit
# it was made for.
rm -rf "${test_root}/job" "${test_root}/other"
clone job
clone other
commit_change other digest 'digest 6'
git -C "${test_root}/other" push -q origin master
commit_change job version 'version 6'
git -C "${test_root}/job" tag -m 'Release' 9.9.9
local_head=$(git -C "${test_root}/job" rev-parse HEAD)
if (cd "${test_root}/job" && _git_push --atomic origin HEAD:refs/heads/master refs/tags/9.9.9 2>/dev/null); then
  fail "tagged push to a moved branch succeeded"
fi
assert_eq "${local_head}" "$(git -C "${test_root}/job" rev-parse HEAD)"
[[ -z "$(git --git-dir="${origin}" tag --list 9.9.9)" ]] || fail "tag was pushed"

# A failure without new remote commits is not retried.
rm -rf "${test_root}/job"
clone job
commit_change job version 'version 7'
git -C "${test_root}/job" remote set-url --push origin "${test_root}/missing.git"
local_head=$(git -C "${test_root}/job" rev-parse HEAD)
if (cd "${test_root}/job" && _git_push origin 2>/dev/null); then
  fail "push to a missing remote succeeded"
fi
assert_eq "${local_head}" "$(git -C "${test_root}/job" rev-parse HEAD)"

echo "Push retry tests passed"
