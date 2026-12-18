#!/usr/bin/env bash
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "${repo_root}/update.sh"
test_root=$(mktemp -d)
trap 'rm -rf "${test_root}"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "expected '$1', got '$2'"; }

# Legacy repositories, including software tools, retain their SemVer sequence.
git init -q -b master "${test_root}/repo"
cd "${test_root}/repo"
git config user.name 'Release test'
git config user.email test@example.invalid
git config commit.gpgsign false
git config tag.gpgsign false
git commit --allow-empty -qm initial
git tag -am 'Initial legacy release' 4.83.3
assert_eq 4.83.4 "$(_next_release_tag '')"
assert_eq 4.84.0 "$(_next_release_tag 1)"
printf 'revision\n' > .image-release-format
assert_eq r0 "$(_next_release_tag '')"
assert_eq r0 "$(_next_release_tag 1)"
assert_eq 4.83.3 "$(_latest_release_tag)"
git tag -am 'First image revision' r0
assert_eq r0 "$(_latest_release_tag)"
assert_eq r1 "$(_next_release_tag '')"
assert_eq r1 "$(_next_release_tag 1)"
git branch maintenance
git checkout -q maintenance
git commit --allow-empty -qm maintenance
git tag -am 'Later maintenance revision' r10
git checkout -q master
git tag -am 'Another revision' r2
git tag -am 'Unrelated prerelease' r99-rc1
git tag -am 'Invalid leading zero' r099
git tag -am 'Invalid zero padding' r00
git tag -am 'Major version alias' 8-r999
git tag -am 'Minor version alias' 8.5-r999
git tag -am 'Full version alias' 8.5.10-r999
assert_eq r10 "$(_latest_release_tag)"
assert_eq r11 "$(_next_release_tag '')"
assert_eq r11 "$(_next_release_tag 1)"
# Publication still uses annotated tags and never mutates earlier tags.
_git_push() { assert_eq 'origin r11' "$*"; }
export IMAGES_UPDATE_PUSH=1
_release_tag 'Adopt compatible dependency fixes' ''
assert_eq tag "$(git cat-file -t r11)"
assert_eq 'Adopt compatible dependency fixes' "$(git for-each-ref --format='%(contents:subject)' refs/tags/r11)"

_image_release_is_newer r1 99.9.9 || fail 'legacy transition rejected'
_image_release_is_newer r0 99.9.9 || fail 'full-version legacy transition rejected'
_image_release_is_newer r1 r0 || fail 'full-version revision increment rejected'
_image_release_is_newer r10 r2 || fail 'revisions not ordered numerically'
for pair in 'r2 r10' 'r1 r1' 'r0 r1' 'r0 r0' '99.9.9 r1' 'r00 4.0.0' 'r01 4.0.0' 'r1-rc1 4.0.0'; do
 read -r candidate current <<<"$pair"
 if _image_release_is_newer "$candidate" "$current"; then fail "invalid transition: $pair"; fi
done

# Unless a test says otherwise, every revision on Docker Hub has its release.
eval "real$(declare -f _image_repo_revisions)"
_image_repo_revisions() { for n in $(seq 0 1000); do echo "r${n}"; done; }

# Registry lookup filters the exact runtime and variant, scans every page, and
# prefers revisions even when a legacy release was pushed more recently.
curl() {
 case "${*: -1}" in
  *'page=1&'*) printf '%s\n' '{"next":"page2","results":[{"name":"8.5-99.9.9"},{"name":"8.5-r2"},{"name":"8.5-dev-r100"},{"name":"8.5-r100-amd64"}]}' ;;
  *'page=2&'*) printf '%s\n' '{"next":null,"results":[{"name":"8.5-r10"},{"name":"8.5-r01"},{"name":"8.5-r99-rc1"},{"name":"8.4-r999"}]}' ;;
  *) fail "unexpected registry request: $*" ;;
 esac
}
assert_eq r10 "$(_get_image_release wodby/php 8.5-)"
assert_eq r100 "$(_get_image_release wodby/php 8.5-dev-)"
curl() { echo '{"next":null,"results":[{"name":"8.5.10-r0"},{"name":"8.5.10-r01"},{"name":"8.5-r23"}]}'; }
assert_eq r0 "$(_get_image_release wodby/php 8.5.10-)"
curl() { echo '{"next":null,"results":[{"name":"8.5-4.71.5"},{"name":"8.5-4.71.12"}]}'; }
assert_eq 4.71.12 "$(_get_image_release wodby/php 8.5-)"
# Revision lookup must avoid broad legacy pagination (Docker Hub rejects
# anonymous offsets beyond 1,000). Search and exhaust revision pages first.
curl() {
 case "${*: -1}" in
  *'page=1&'*'name=10-r') echo '{"next":"page2","results":[{"name":"10-r2"},{"name":"10-r01"}]}' ;;
  *'page=2&'*'name=10-r') echo '{"next":null,"results":[{"name":"10-r12"}]}' ;;
  *) fail "unnecessary broad legacy query: $*" ;;
 esac
}
assert_eq r12 "$(_get_image_release wodby/drupal 10-)"
# Only an empty revision result falls back to the legacy search.
curl() {
 case "${*: -1}" in
  *'name=8.5-r') echo '{"next":null,"results":[]}' ;;
  *'name=8.5-') echo '{"next":null,"results":[{"name":"8.5-4.71.12"}]}' ;;
  *) fail "unexpected fallback query: $*" ;;
 esac
}
assert_eq 4.71.12 "$(_get_image_release wodby/php 8.5-)"
# A later revision page failing must not return a partial maximum.
curl() {
 case "${*: -1}" in
  *'page=1&'*) echo '{"next":"page2","results":[{"name":"10-r2"}]}' ;;
  *) return 22 ;;
 esac
}
if _get_image_release wodby/drupal 10-; then fail 'partial revision result accepted'; fi
curl() { return 22; }
if _get_image_release wodby/php 8.5-; then fail 'registry error ignored'; fi

# A revision tag on Docker Hub without a release in the image repository, such
# as one added by hand, is skipped; the newest real release wins.
curl() { echo '{"next":null,"results":[{"name":"12.3-r99"},{"name":"12.3-r29"},{"name":"12.3-r28"}]}'; }
_image_repo_revisions() { assert_eq wodby/mariadb "$1"; printf '%s\n' r27 r28 r29; }
assert_eq r29 "$(_get_image_release wodby/mariadb 12.3- 2>/dev/null)"
assert_eq 'Ignoring wodby/mariadb:12.3-r99: wodby/mariadb has no r99 release' "$(_get_image_release wodby/mariadb 12.3- 2>&1 >/dev/null)"
# Variants carry the repository's release number as well.
curl() { echo '{"next":null,"results":[{"name":"8.5-dev-r99"},{"name":"8.5-dev-r24"}]}'; }
_image_repo_revisions() { printf '%s\n' r24; }
assert_eq r24 "$(_get_image_release wodby/php 8.5-dev- 2>/dev/null)"
# Full-version aliases count their own builds and are not checked.
curl() { echo '{"next":null,"results":[{"name":"8.5.14-r3"},{"name":"8.5.14-r0"}]}'; }
_image_repo_revisions() { fail 'full-version alias checked against release tags'; }
assert_eq r3 "$(_get_image_release wodby/php 8.5.14-)"
# Legacy releases are not revisions and are not checked either.
curl() {
 case "${*: -1}" in
  *'name=8.5-r') echo '{"next":null,"results":[]}' ;;
  *) echo '{"next":null,"results":[{"name":"8.5-4.71.12"}]}' ;;
 esac
}
assert_eq 4.71.12 "$(_get_image_release wodby/php 8.5-)"
# With no release behind any revision, nothing is returned rather than a guess.
curl() {
 case "${*: -1}" in
  *'name=12.3-r') echo '{"next":null,"results":[{"name":"12.3-r99"}]}' ;;
  *) echo '{"next":null,"results":[]}' ;;
 esac
}
_image_repo_revisions() { printf '%s\n' r1; }
if _get_image_release wodby/mariadb 12.3- 2>/dev/null; then fail 'revision without a release accepted'; fi
# Failing to read the release tags fails the lookup instead of skipping the check.
curl() { echo '{"next":null,"results":[{"name":"12.3-r29"}]}'; }
_image_repo_revisions() { return 1; }
if _get_image_release wodby/mariadb 12.3- 2>/dev/null; then fail 'release tag lookup failure ignored'; fi
# The release tags are read from the image's GitHub repository; other tags,
# including full-version aliases and leading zeros, are ignored.
git() {
 assert_eq 'ls-remote --tags --refs https://github.com/wodby/mariadb.git refs/tags/r*' "$*"
 printf '%s\trefs/tags/%s\n' a1 r29 b2 r3 c3 r03 d4 r29-rc1 e5 rx
}
assert_eq $'r29\nr3' "$(real_image_repo_revisions wodby/mariadb)"
git() { return 128; }
if real_image_repo_revisions wodby/mariadb 2>/dev/null; then fail 'git ls-remote failure ignored'; fi
unset -f git
_image_repo_revisions() { for n in $(seq 0 1000); do echo "r${n}"; done; }

# A descendant keeps its current pin until an actual published parent release
# is available. Both workflow variable names remain usable during rollout.
mkdir -p .github/workflows
_git_commit() { :; }
_git_push() { :; }
_get_image_release() { echo r0; }
_release_tag() { echo "$1" > revision-notes; }
for key in BASE_IMAGE_STABILITY_TAG BASE_IMAGE_REVISION; do
 echo "  ${key}: 4.71.5" > .github/workflows/workflow.yml
 _update_image_revision 8.5 wodby/php ''
 assert_eq r0 "$(_base_image_release)"
 (
   _base_image_pins() { assert_eq 'ref --line 8.5 --stability r0' "$*"; }
   _base_image_ref_for_line 8.5
 )
 grep -Fq "${key}: r0" .github/workflows/workflow.yml
 grep -Fq '8.5-4.71.5 -> 8.5-r0' revision-notes
 rm revision-notes
 _update_image_revision 8.5 wodby/php ''
 [[ ! -f revision-notes ]] || fail 'unchanged parent released again'
done

# Docker4X updates preserve runtime/variant prefixes and existing test fixtures.
mkdir -p tests/php
printf 'services:\n  php:\n    image: wodby/php:$PHP_TAG\n  xhprof:\n    image: wodby/xhprof:$XHPROF_TAG\n  postgres:\n    image: wodby/postgres:$POSTGRES_TAG\n' > compose.yml
printf 'PHP_TAG=8.5-dev-4.71.5\nXHPROF_TAG=2.0.0\nPOSTGRES_TAG=17.11-r0\n' > .env
printf 'PHP_TAG=8.4-dev-macos-4.71.5\nPHP_STABILITY_TAG=4.71.5\nPHP_IMAGE_REVISION=4.71.5\nXHPROF_TAG=2.0.0\n' > tests/php/.env
_git_clone() { :; }
_get_image_release() {
 case "$1:$2" in
  wodby/php:8.5-dev-|wodby/xhprof:) echo r12 ;;
  wodby/php:8.4-dev-macos-) echo r11 ;;
  wodby/postgres:17.11-) echo r1 ;;
  *) fail "wrong runtime or variant prefix: $*" ;;
 esac
}
update_docker4x wodby/docker4php ''
grep -Fxq 'PHP_TAG=8.5-dev-r12' .env
grep -Fxq 'XHPROF_TAG=r12' .env
grep -Fxq 'POSTGRES_TAG=17.11-r1' .env
grep -Fxq 'PHP_TAG=8.4-dev-macos-r11' tests/php/.env
grep -Fxq 'PHP_STABILITY_TAG=r12' tests/php/.env
grep -Fxq 'PHP_IMAGE_REVISION=r12' tests/php/.env

# Stale comments must catch up independently of the already-current active tag.
# Keep formatting, floating tags, newer pins and unrelated variables intact.
cat >> .env <<'ENV'
#PHP_TAG=8.4-dev-4.70.0
  # PHP_TAG=8.3-dev-macos-r1 # alternate platform
#PHP_TAG=8.2-dev-r99
#PHP_TAG=latest
#XHPROF_TAG=2.0.0
UNRELATED_PHP_TAG=8.4-dev-4.70.0
ENV
cat >> tests/php/.env <<'ENV'
#PHP_TAG=8.4-dev-4.71.5
  # PHP_TAG=8.3-dev-macos-r0
ENV
_get_image_release() {
 case "$1:$2" in
  wodby/php:8.5-dev-|wodby/xhprof:) echo r12 ;;
  wodby/php:8.4-dev-) echo r10 ;;
  wodby/php:8.4-dev-macos-) echo r11 ;;
  wodby/php:8.3-dev-macos-) echo r3 ;;
  wodby/php:8.2-dev-) echo r9 ;;
  wodby/postgres:17.11-) echo r1 ;;
  *) fail "wrong runtime or variant prefix: $*" ;;
 esac
}
update_docker4x wodby/docker4php ''
grep -Fxq 'PHP_TAG=8.5-dev-r12' .env
grep -Fxq '#PHP_TAG=8.4-dev-r10' .env
grep -Fxq '  # PHP_TAG=8.3-dev-macos-r3 # alternate platform' .env
grep -Fxq '#PHP_TAG=8.2-dev-r99' .env
grep -Fxq '#PHP_TAG=latest' .env
grep -Fxq '#XHPROF_TAG=r12' .env
grep -Fxq 'UNRELATED_PHP_TAG=8.4-dev-4.70.0' .env
grep -Fxq '#PHP_TAG=8.4-dev-r10' tests/php/.env
grep -Fxq '  # PHP_TAG=8.3-dev-macos-r3' tests/php/.env
_git_commit() { fail 'unchanged Docker4X project committed again'; }
_git_push() { fail 'unchanged Docker4X project pushed again'; }
update_docker4x wodby/docker4php ''

# A failed registry lookup must not become a fabricated revision or a push.
_get_image_release() { return 1; }
if update_docker4x wodby/docker4php ''; then fail 'registry lookup failure ignored'; fi

echo 'image revision tests passed'
