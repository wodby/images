#!/usr/bin/env bash
set -euo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/../update.sh"

# wodby/openclaw tracks a single rolling CalVer release line (YYYY.M.D) across calendar years.
# Its build workflow records the current release as OPENCLAW_VER: '2026.12.5', while published
# Docker tags remain numeric (2026-rN, 2026.12-rN, 2026.12.5-r0, rolling to 2027-rN next year).

# Prints the newest stable OpenClaw CalVer release tag, such as 2026.12.5 or 2027.1.0.
_openclaw_latest() {
  git ls-remote --tags https://github.com/openclaw/openclaw.git 'refs/tags/v*' \
    | sed -nE 's#^.*refs/tags/v([0-9]{4}\.[0-9]+\.[0-9]+)$#\1#p' | sort -V | tail -n1
}

_update_openclaw() {
  local workflow=.github/workflows/workflow.yml
  local current latest old_year new_year

  current=$(sed -nE "s/^  OPENCLAW_VER: '?([0-9]{4}\.[0-9]+\.[0-9]+)'?$/\1/p" "${workflow}")
  [[ -n "${current}" ]] || {
    echo >&2 'Expected OPENCLAW_VER in the build workflow'
    return 1
  }

  latest=$(_openclaw_latest) || return 1
  [[ "${latest}" =~ ^[0-9]{4}\.[0-9]+\.[0-9]+$ ]] || {
    echo >&2 "Unexpected OpenClaw release: ${latest}"
    return 1
  }

  # Never move backwards.
  if ! _version_is_newer "${latest}" "${current}"; then
    echo "OpenClaw ${current} is already the latest version"
    return 0
  fi

  sed -i -E "s/^(  OPENCLAW_VER: ).*/\1'${latest}'/" "${workflow}"
  sed -i -E "s/^(OPENCLAW_VER \?= ).*/\1${latest}/" Makefile

  old_year="${current%%.*}"
  new_year="${latest%%.*}"
  if [[ "${old_year}" != "${new_year}" && -f README.md ]]; then
    sed -i -E "s/^- \`${old_year}\`, \`latest\`/- \`${new_year}\`, \`latest\`/" README.md
  fi

  _git_commit ./ "Update openclaw to ${latest}" || return 1
  _git_push origin || return 1
  _release_tag "openclaw updates: ${current} -> ${latest}" ""
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  _git_clone "wodby/openclaw"
  _update_openclaw
fi
