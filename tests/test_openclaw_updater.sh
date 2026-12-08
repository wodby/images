#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
. "$root/upstream/openclaw.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
mkdir -p .github/workflows

_git_commit() { printf 'commit %s\n' "$2" >> events; }
_git_push() { [[ "$*" == origin ]]; printf 'push\n' >> events; }
_release_tag() { printf 'release\n' >> events; printf '%s\n' "$1" > release-notes; }
_openclaw_latest() {
  [[ "${latest_fixture}" != error ]] || return 1
  echo "${latest_fixture}"
}

reset_fixture() {
  latest_fixture='2026.12.5'
  cat > .github/workflows/workflow.yml <<'EOF'
env:
  OPENCLAW_VER: '2026.12.5'
EOF
  cat > Makefile <<'EOF'
OPENCLAW_VER ?= 2026.12.5
EOF
  cat > README.md <<'EOF'
Supported tags and respective `Dockerfile` links:

- `2026`, `latest` [_(Dockerfile)_]
EOF
  cp .github/workflows/workflow.yml workflow.expected
  cp Makefile Makefile.expected
  cp README.md README.expected
  : > events
  rm -f release-notes
}

unchanged() {
  [[ ! -s events ]]
  cmp .github/workflows/workflow.yml workflow.expected
  cmp Makefile Makefile.expected
  cmp README.md README.expected
}

# Nothing new: no commit, no release.
reset_fixture
_update_openclaw
unchanged

# Patch release within the same calendar year updates workflow and Makefile only.
reset_fixture
latest_fixture='2026.12.9'
_update_openclaw
grep -qx "  OPENCLAW_VER: '2026.12.9'" .github/workflows/workflow.yml
grep -qxF 'OPENCLAW_VER ?= 2026.12.9' Makefile
cmp README.md README.expected
[[ $(cat release-notes) == 'openclaw updates: 2026.12.5 -> 2026.12.9' ]]
[[ $(cat events) == $'commit Update openclaw to 2026.12.9\npush\nrelease' ]]

# Crossing into the next calendar year rolls seamlessly and updates README tag row.
reset_fixture
latest_fixture='2027.1.2'
_update_openclaw
grep -qx "  OPENCLAW_VER: '2027.1.2'" .github/workflows/workflow.yml
grep -qxF 'OPENCLAW_VER ?= 2027.1.2' Makefile
grep -qxF -- '- `2027`, `latest` [_(Dockerfile)_]' README.md
[[ $(cat release-notes) == 'openclaw updates: 2026.12.5 -> 2027.1.2' ]]
[[ $(cat events) == $'commit Update openclaw to 2027.1.2\npush\nrelease' ]]

# Older versions never move backwards.
reset_fixture
latest_fixture='2026.12.4'
_update_openclaw
unchanged

# Invalid responses leave files untouched.
for candidate in error 2026.12 2027.1.0-beta.1 latest; do
  reset_fixture
  latest_fixture="$candidate"
  if _update_openclaw 2>/dev/null; then
    echo "Accepted invalid OpenClaw version: $candidate" >&2
    exit 1
  fi
  unchanged
done

# Missing OPENCLAW_VER in workflow fails cleanly.
reset_fixture
printf 'env:\n  OPENCLAW2026: 2026.12.5\n' > .github/workflows/workflow.yml
cp .github/workflows/workflow.yml workflow.expected
if _update_openclaw 2>/dev/null; then
  echo 'Accepted workflow without OPENCLAW_VER' >&2
  exit 1
fi
unchanged

echo 'OpenClaw updater tests passed.'
