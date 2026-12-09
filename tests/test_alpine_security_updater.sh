#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Failed pushes are retried; skip the pause between attempts.
export IMAGES_GIT_PUSH_RETRY_DELAY=0
. "$root/update.sh"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
cd "$scratch"
export GIT_CONFIG_GLOBAL="$scratch/gitconfig"
git config --global user.name Test
git config --global user.email test@example.invalid
git config --global commit.gpgsign false
git config --global tag.gpgsign false
export IMAGES_UPDATE_PUSH=1
export IMAGES_UPDATE_REPORT_FILE="$scratch/events.jsonl"
# Model scanner outcomes while exercising real Git, annotated tags and atomic pushes.
python3() {
  local output="${@: -1}"
  if [[ "$SCAN_RESULT" == failure ]]; then return 2; fi
  if [[ "$SCAN_RESULT" == none ]]; then
    printf '%s\n' '{"reason":"No security fixes"}' > "$output"
  elif [[ "$SCAN_RESULT" == deferred ]]; then
    printf '%s\n' '{"reason":"Deferring security comparison for Alpine 3.24 (amd64): Distribution series differ: 3.24.2 -> 3.25.0; use the upstream-version release path"}' > "$output"
  else
    printf '%s\n' '{"schema":1,"release":"r1","notes":"Alpine package security updates\n\n- Alpine 3.24: openssl 1.0-r0 -> 1.0-r1; fixes CVE-2026-1234"}' > "$output"
  fi
}
for mode in none deferred failure fixed push-failure disabled; do
  origin="$scratch/$mode.git"
  git init -q --bare "$origin"
  git clone -q "$origin" "$scratch/$mode"
  cd "$scratch/$mode"
  printf 'revision\n' > .image-release-format
  printf '1\n' > .image-security-updates
  git add .
  git commit -qm 'Fixture'
  git tag -am 'First release' r0
  git push -q origin HEAD --tags
  initial=$(git rev-parse HEAD)
  SCAN_RESULT="$mode"
  if [[ "$mode" == push-failure ]]; then
    cat > "$origin/hooks/pre-receive" <<'HOOK'
#!/bin/sh
exit 1
HOOK
    chmod +x "$origin/hooks/pre-receive"
  fi
  if [[ "$mode" == disabled ]]; then IMAGES_UPDATE_PUSH=0; fi
  if update_alpine_security; then status=0; else status=$?; fi
  IMAGES_UPDATE_PUSH=1
  case "$mode" in
    fixed)
      [[ "$status" == 0 ]]
      [[ "$(git cat-file -t r1)" == tag ]]
      git for-each-ref --format='%(contents)' refs/tags/r1 | grep -q 'CVE-2026-1234'
      [[ "$(git diff --name-only HEAD^ HEAD)" == .image-security-release.json ]]
      [[ "$(git --git-dir="$origin" rev-parse r1^{commit})" == "$(git rev-parse HEAD)" ]]
      # A retry with no new fixes creates no additional commit or revision.
      released=$(git rev-parse HEAD)
      SCAN_RESULT=none
      update_alpine_security
      [[ "$(git rev-parse HEAD)" == "$released" ]]
      [[ "$(git tag --list 'r*' | wc -l | tr -d ' ')" == 2 ]]
      ;;
    push-failure)
      [[ "$status" != 0 ]]
      [[ "$(git --git-dir="$origin" rev-parse refs/heads/$(git branch --show-current))" == "$initial" ]]
      ! git --git-dir="$origin" show-ref --verify --quiet refs/tags/r1
      ;;
    failure) [[ "$status" != 0 && "$(git rev-parse HEAD)" == "$initial" ]] ;;
    none|deferred|disabled) [[ "$status" == 0 && "$(git rev-parse HEAD)" == "$initial" ]] ;;
  esac
  if [[ "$mode" == none || "$mode" == deferred || "$mode" == failure ]]; then
    (
      # Exercise the real caller: deferral permits normal updates, scanner errors do not.
      _git_clone() { :; }
      _require_base_image_pins() { return 0; }
      _get_base_image() { echo alpine; }
      _update_versions() { echo versions >> "$scratch/update-calls"; }
      _update_digests() { echo digests >> "$scratch/update-calls"; }
      : > "$scratch/update-calls"
      if update_from_base_image wodby/alpine '3.24'; then status=0; else status=$?; fi
      if [[ "$mode" == failure ]]; then
        [[ "$status" != 0 && ! -s "$scratch/update-calls" ]]
      else
        [[ "$status" == 0 && "$(cat "$scratch/update-calls")" == $'versions\ndigests' ]]
      fi
    )
  fi
done
echo 'Alpine security updater atomic-publication and retry tests passed'
