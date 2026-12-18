#!/usr/bin/env bash

set -e
set -o pipefail

IMAGES_REPO_ROOT="${IMAGES_REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
IMAGES_HOST_ROOT="${IMAGES_HOST_ROOT:-${IMAGES_REPO_ROOT}}"

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scripts/git_identity.sh"

if [[ -n "${DEBUG:-}" ]]; then
  set -x
fi

urlencode() {
    local length="${#1}"
    local encoded=""
    for (( i = 0; i < length; i++ )); do
        local c="${1:i:1}"
        case "$c" in
            [a-zA-Z0-9.~_-]) encoded+="$c" ;;
            *) printf -v hex '%%%02X' "'$c"
               encoded+="$hex"
               ;;
        esac
    done
    echo "$encoded"
}

_ensure_git_identity() {
  configure_wodbot_git_identity
}

_current_repo_slug() {
  local url
  local slug

  url=$(git config --get remote.origin.url || true)
  slug="${url#https://}"
  slug="${slug#*@github.com/}"
  slug="${slug#github.com/}"
  slug="${slug#git@github.com:}"
  slug="${slug%.git}"

  if [[ -z "${slug}" || "${slug}" == "${url}" ]]; then
    slug=$(basename "$(pwd)")
  fi

  echo "${slug}"
}

_report_event() {
  local type="${1}"
  local repo="${2}"
  local message="${3}"
  local version="${4:-}"
  local previous="${5:-}"
  local report_dir

  if [[ -z "${IMAGES_UPDATE_REPORT_FILE:-}" ]]; then
    return 0
  fi

  if [[ -z "${repo}" ]]; then
    repo=$(_current_repo_slug)
  fi

  report_dir=$(dirname "${IMAGES_UPDATE_REPORT_FILE}")
  mkdir -p "${report_dir}"

  if ! jq -nc \
    --arg type "${type}" \
    --arg repo "${repo}" \
    --arg message "${message}" \
    --arg version "${version}" \
    --arg previous "${previous}" \
    --arg dir "${IMAGES_UPDATE_DIR:-}" \
    --arg script "${IMAGES_UPDATE_SCRIPT:-}" \
    '{
      type: $type,
      repo: $repo,
      message: $message,
      version: $version,
      previous: $previous,
      dir: $dir,
      script: $script,
      created_at: (now | todateiso8601)
    }' >> "${IMAGES_UPDATE_REPORT_FILE}"; then
    echo >&2 "Failed to write update report event"
  fi
}

_git_commit() {
  local dir="${1}"
  local msg="${2}"
  local report_event="${3:-1}"

  cd "${dir}" || return 1
  git add -A || return 1

  if ! git diff --cached --quiet; then
    _ensure_git_identity
    git commit -m "${msg}" || return 1
    if [[ "${report_event}" != "0" ]]; then
      _report_event "commit" "$(_current_repo_slug)" "${msg}"
    fi
  else
    echo 'Nothing to commit'
  fi
}

_get_image_tags() {
  local slug="${1%:*}"
  local filter="${2}"
  local response
  local tag_names
  local res

  local namespace=${slug%/*}
  local repo=${slug#*/}
  if [[ "${namespace}" == "${slug}" ]]; then
    namespace="library"
  fi

  local url="https://hub.docker.com/v2/namespaces/${namespace}/repositories/${repo}/tags"

  for page in {1..10}; do
    response=$(curl -fsSL --connect-timeout 10 --max-time 30 --retry 3 "${url}?page=${page}&page_size=100") || {
      echo >&2 "Failed to fetch tags from ${slug}"
      exit 1
    }
    tag_names=$(jq -r '.results[].name' <<<"${response}") || {
      echo >&2 "Failed to parse tags response from ${slug}"
      exit 1
    }
    res=$(grep -oP "${filter}" <<<"${tag_names}" | sort -rV | head -n1 || true)
    if [[ -n "${res}" ]]; then
      echo "${res}"
      return 0
    fi
  done

  echo >&2 "Failed to find tags in ${slug} with filter ${filter}"
  return 1
}

# Select a published release for an exact runtime/variant prefix. Prefer the
# revision format, retaining legacy tags until the parent publishes its first rN.
# Docker Hub orders pages by update time, so inspect every matching page.
# Print the revision release tags (rN) of an image's GitHub repository, one per
# line. Every wodby image is built from the GitHub repository of the same name,
# and each revision release is a tag there.
_image_repo_revisions() {
  local slug="${1}"
  local refs

  refs=$(git ls-remote --tags --refs "https://github.com/${slug}.git" 'refs/tags/r*') || {
    echo >&2 "Failed to list release tags of ${slug}"
    return 1
  }
  sed -n -E 's#^[0-9a-f]+[[:space:]]+refs/tags/(r(0|[1-9][0-9]*))$#\1#p' <<<"${refs}"
}

# A revision alias of a major/minor line or variant (8.5-r24, 8.5-dev-r24,
# 12.3-r29) carries the repository's release number. Full-version aliases
# (8.5.14-r0) count their own builds, so they have no matching release tag.
_revision_alias_needs_release_tag() {
  [[ ! "${1}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-|$) ]]
}

_get_image_release() {
  local slug="${1}"
  local prefix="${2:-}"
  local page response tag candidate query_prefix latest=""
  local release_tags="" release_tags_loaded=0
  local url="https://hub.docker.com/v2/namespaces/${slug%/*}/repositories/${slug#*/}/tags"
  # Revisions always supersede legacy releases. Query them separately so old
  # runtime tags do not exhaust Docker Hub's anonymous pagination limit.
  for query_prefix in "${prefix}r" "${prefix}"; do
    page=1
    while :; do
      response=$(curl -fsSL --connect-timeout 10 --max-time 30 --retry 3 \
        "${url}?page=${page}&page_size=100&name=$(urlencode "${query_prefix}")") || {
        echo >&2 "Failed to query image releases for ${slug}:${query_prefix} (page ${page})"
        return 1
      }
      jq -e '.results | type == "array"' <<<"${response}" >/dev/null || return 1
      while IFS= read -r tag; do
        [[ "${tag}" == "${query_prefix}"* ]] || continue
        candidate="${tag#"${prefix}"}"
        [[ "${candidate}" =~ ^r(0|[1-9][0-9]*)$ || "${candidate}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
        # A revision tag pushed to Docker Hub without a release behind it, such
        # as one added by hand, must not become the pin: every real release
        # after it would compare as older.
        if [[ "${candidate}" == r* ]] && _revision_alias_needs_release_tag "${prefix}"; then
          if [[ "${release_tags_loaded}" == 0 ]]; then
            release_tags=$(_image_repo_revisions "${slug}") || return 1
            release_tags_loaded=1
          fi
          if ! grep -qxF "${candidate}" <<<"${release_tags}"; then
            echo >&2 "Ignoring ${slug}:${tag}: ${slug} has no ${candidate} release"
            continue
          fi
        fi
        if [[ -z "${latest}" ]] || _image_release_is_newer "${candidate}" "${latest}"; then
          latest="${candidate}"
        fi
      done < <(jq -r '.results[].name' <<<"${response}")
      [[ "$(jq -r '.next // empty' <<<"${response}")" != "" ]] || break
      ((++page))
    done
    if [[ -n "${latest}" ]]; then
      echo "${latest}"
      return 0
    fi
  done
  echo >&2 "No published image release found for ${slug}:${prefix}"
  return 1
}

# Accept the legacy workflow variable while repositories migrate independently.
_base_image_release() {
  sed -n -E 's/^ *BASE_IMAGE_(REVISION|STABILITY_TAG): ([r0-9.]+) *$/\2/p' .github/workflows/workflow.yml | head -n1
}

_set_base_image_release() {
  local release="${1}"
  # Keep the old variable in repositories whose build definitions have not moved.
  sed -i -E "s/(BASE_IMAGE_(REVISION|STABILITY_TAG): )[r0-9.]+/\1${release}/" .github/workflows/workflow.yml
}

_get_image_digest() {
  local repo="${1}"
  local tag="${2}"
  local namespace
  local name
  local url
  local response

  if [[ "${repo}" =~ / ]]; then
    namespace="${repo%/*}"
    name="${repo#*/}"
  else
    namespace="library"
    name="${repo}"
  fi

  url="https://hub.docker.com/v2/namespaces/${namespace}/repositories/${name}/tags/${tag}"
  response=$(curl -fsSL --connect-timeout 10 --max-time 30 --retry 3 "${url}") || {
    echo >&2 "Failed to fetch Docker Hub tag metadata for ${namespace}/${name}:${tag}"
    exit 1
  }

  jq -er '.digest | select(type == "string" and startswith("sha256:"))' <<<"${response}" || {
    echo >&2 "Failed to parse Docker Hub digest for ${namespace}/${name}:${tag}"
    exit 1
  }
}

# The pin file of the build being updated. A variant of an image that is built
# in its own directory keeps its own pin file there; update_variant_from_base_image
# selects it for the functions it calls by setting _VARIANT_DIR.
_base_image_pins_file() {
  echo "${_VARIANT_DIR:+${_VARIANT_DIR}/}base-images.mk"
}

# Invoke the pin editor against the cloned image repository, not the updater checkout.
_base_image_pins() {
  python3 "${IMAGES_REPO_ROOT}/scripts/base_images.py" "$@" --file "$(_base_image_pins_file)"
}

# Permit the updater to ship before individual repositories complete the migration.
_require_base_image_pins() {
  local pins_file
  pins_file=$(_base_image_pins_file)

  if [[ ! -f "${pins_file}" ]]; then
    _report_event manual_review "$(_current_repo_slug)" "Waiting for digest-pinned base image build inputs"
    echo "Skipping base image updates until ${pins_file} is available"
    return 1
  fi
  _base_image_pins repository >/dev/null || exit 1
}

# Release descendants only after their default branch has a pinned parent.
# This also lets the updater deploy before the image repository migrations.
_require_parent_image_revision() {
  if [[ -z "$(_base_image_release)" ]]; then
    _report_event manual_review "$(_current_repo_slug)" "Waiting for a parent image revision on the default branch"
    echo "Skipping updates until the default branch pins its parent image revision"
    return 1
  fi
}

# Select the base actually used by the workflow, including its image revision.
_base_image_ref_for_line() {
  local stability
  stability=$(_base_image_release)
  _base_image_pins ref --line "$1" --stability "${stability}"
}

_join_ws() {
  local IFS=
  local s="${*/#/$1}"
  echo "${s#"$1$1$1"}"
}

_get_minor_series() {
  local version="${1}"
  local major
  local minor

  IFS='.' read -r major minor _ <<<"${version}"

  echo "${major}.${minor:-0}"
}

_head_has_unpushed_commits() {
  local branch_name="${1:-$(git rev-parse --abbrev-ref HEAD)}"

  [[ $(git rev-list --count "origin/${branch_name}..HEAD") -gt 0 ]]
}

_publishing_enabled() {
  [[ "${IMAGES_UPDATE_PUSH:-0}" == "1" ]]
}

# Print the branch a push sends when it sends only commits to one branch:
# "origin" for the current branch, or "origin HEAD:refs/heads/<branch>". Pushes
# with options or tags are left out: a rebase would leave a tag on a commit the
# branch no longer contains.
_git_push_branch() {
  local upstream

  if [[ "$#" == 1 && "$1" == origin ]]; then
    upstream=$(git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null) || return 1
    [[ "${upstream}" == origin/* ]] || return 1
    echo "${upstream#origin/}"
  elif [[ "$#" == 2 && "$1" == origin && "$2" == HEAD:refs/heads/* ]]; then
    echo "${2#HEAD:refs/heads/}"
  else
    return 1
  fi
}

# Push attempts, shared by rebased retries and retries of the same refs.
_GIT_PUSH_ATTEMPTS=3
# Seconds to wait before pushing the same refs again.
_GIT_PUSH_RETRY_DELAY="${IMAGES_GIT_PUSH_RETRY_DELAY:-10}"

# Push, unless publishing is disabled. Two jobs in one run can update the same
# repository, so a branch can move between this job's clone and its push. When
# that rejects a branch-only push, replay the local commits on top of the new
# remote commits and push again; a rebase conflict still fails. Any other
# failure, including one for a push that sends tags, is retried with the same
# refs after a pause: GitHub occasionally rejects a valid push with a bare
# "(failed)", and a lost release tag is not recovered by later runs because
# they find nothing new to release. Pushing the same refs again is safe: refs
# that already landed are reported as up to date.
_git_push() {
  local attempt branch

  if ! _publishing_enabled; then
    echo "Publishing is disabled for this validation run"
    return 0
  fi

  for (( attempt = 1; ; attempt++ )); do
    git push "$@" && return 0
    if (( attempt >= _GIT_PUSH_ATTEMPTS )); then
      return 1
    fi
    if branch=$(_git_push_branch "$@"); then
      git fetch origin "+refs/heads/${branch}:refs/remotes/origin/${branch}" || return 1
      if ! git merge-base --is-ancestor "origin/${branch}" HEAD; then
        echo >&2 "origin/${branch} has new commits; rebasing onto them and pushing again"
        if ! git rebase "origin/${branch}"; then
          git rebase --abort 2>/dev/null || true
          return 1
        fi
        continue
      fi
    fi
    echo >&2 "Push failed; pushing the same refs again in ${_GIT_PUSH_RETRY_DELAY}s (attempt $(( attempt + 1 ))/${_GIT_PUSH_ATTEMPTS})"
    sleep "${_GIT_PUSH_RETRY_DELAY}"
  done
}

_latest_release_tag() {
  local described_tag
  local major="${1:-}"
  local tag

  if [[ -n "${major}" && ! "${major}" =~ ^(0|[1-9][0-9]*)$ ]]; then
    echo >&2 "Invalid product release line: ${major}"
    return 1
  fi

  # Image repositories opt in independently; software releases retain SemVer.
  if _uses_image_revisions; then
    if [[ -n "${major}" ]]; then
      echo >&2 "Cannot select a product major in an image revision repository"
      return 1
    fi
    tag=$(_latest_image_revision)
    if [[ -n "${tag}" ]]; then
      echo "${tag}"
      return 0
    fi
  fi

  # Maintenance branches can descend from a newer major's release. An explicit
  # line must win over graph proximity; default callers still infer their line.
  if [[ -z "${major}" ]]; then
    described_tag=$(git describe --abbrev=0 --tags \
      --match '[0-9]*.[0-9]*.[0-9]*' \
      --exclude '*[!0-9.]*' --exclude '*.*.*.*') || {
      echo >&2 "Failed to find the current release tag"
      return 1
    }

    if [[ ! "${described_tag}" =~ ^([0-9]+)\.[0-9]+\.[0-9]+$ ]]; then
      echo >&2 "Current release tag is not semantic: ${described_tag}"
      return 1
    fi
    major="${BASH_REMATCH[1]}"
  fi

  # git describe returns the closest tag in the commit graph, which can be an
  # older release after branches have been merged. Release tag names are
  # repository-wide, so select the greatest semantic tag in the same major
  # release line before calculating the next version.
  while IFS= read -r tag; do
    if [[ "${tag}" =~ ^${major}\.[0-9]+\.[0-9]+$ ]]; then
      echo "${tag}"
      return 0
    fi
  done < <(git tag --list "${major}.*" --sort=-version:refname)

  echo >&2 "Failed to find a semantic release tag in major line ${major}"
  return 1
}

_next_release_tag() {
  local minor_update="${1}"
  local release_major="${2:-}"
  local current_tag
  local tag
  local -a sem_ver

  if _uses_image_revisions; then
    if [[ -n "${release_major}" ]]; then
      echo >&2 "Cannot select a product major in an image revision repository"
      return 1
    fi
    current_tag=$(_latest_image_revision)
    if [[ -z "${current_tag}" ]]; then
      tag=r0
    else
      tag="r$(( ${current_tag#r} + 1 ))"
    fi
    echo "${tag}"
    return 0
  fi

  current_tag=$(_latest_release_tag "${release_major}") || return 1
  IFS="." read -r -a sem_ver <<<"${current_tag}"

  # Minor version changed.
  if [[ -n "${minor_update}" ]]; then
    ((++sem_ver[1]))
    sem_ver[2]=0
  # Patch version changed.
  else
    ((++sem_ver[2]))
  fi

  tag=$(_join_ws "." "${sem_ver[@]}")
  if git show-ref --verify --quiet "refs/tags/${tag}"; then
    echo >&2 "Refusing to overwrite existing release tag ${tag}"
    return 1
  fi

  echo "${tag}"
}

# The marker lets the updater deploy before image repositories migrate.
_uses_image_revisions() {
  [[ -f .image-release-format ]] && [[ "$(cat .image-release-format)" == revision ]]
}

# One sequence covers every runtime, variant and architecture in a repository.
# Scan all tags, not only ancestors: maintenance branches share the sequence.
_latest_image_revision() {
  local tag
  while IFS= read -r tag; do
    if [[ "${tag}" =~ ^r(0|[1-9][0-9]*)$ ]]; then
      echo "${tag}"
      return 0
    fi
  done < <(git tag --list 'r[0-9]*' --sort=-version:refname)
}

# Revisions follow legacy SemVer releases, but never transition back to them.
_image_release_is_newer() {
  local candidate="${1}"
  local current="${2}"
  if [[ "${candidate}" =~ ^r(0|[1-9][0-9]*)$ ]]; then
    if [[ "${current}" =~ ^r(0|[1-9][0-9]*)$ ]]; then
      _version_is_newer "${candidate#r}" "${current#r}"
    else
      [[ "${current}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
    fi
  elif [[ "${candidate}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "${current}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    _version_is_newer "${candidate}" "${current}"
  else
    return 1
  fi
}

_release_tag() {
  # A batch collects the notes of one updater run into a single release.
  if [[ -n "${_RELEASE_BATCH:-}" ]]; then
    _RELEASE_BATCH_NOTES+=("${1}")
    if [[ -n "${2:-}" ]]; then
      _RELEASE_BATCH_MINOR=1
    fi
    return 0
  fi

  if ! _publishing_enabled; then
    echo "Skipping release tag because publishing is disabled"
    return 0
  fi

  local message="${1}"
  local minor_update="${2}"
  local release_major="${3:-}"
  local gotpl_note
  local tag

  # Name a gotpl update that was committed without a release of its own.
  gotpl_note=$(_pending_gotpl_note) || return 1
  if [[ -n "${gotpl_note}" && "${message}" != *"${gotpl_note}"* ]]; then
    message+=$'\n\n'"${gotpl_note}"
  fi

  tag=$(_next_release_tag "${minor_update}" "${release_major}") || return 1

  _ensure_git_identity
  git tag -m "${message}" "${tag}"
  _git_push origin "${tag}"
  _report_event "release_tag" "$(_current_repo_slug)" "${message}" "${tag}"
}

# Start collecting release notes instead of tagging each update separately, so
# changes found in the same run, such as a new Alpine version and the packages
# it brings, ship as one release. Product releases with a major line are not
# supported in a batch.
_release_batch_start() {
  _RELEASE_BATCH=1
  _RELEASE_BATCH_NOTES=()
  _RELEASE_BATCH_MINOR=
}

# Publish one release for the collected notes, if there are any. Safe to call
# more than once, for example from an EXIT trap after a failed step, so updates
# already pushed in the run are still released.
_release_batch_finish() {
  local -a notes=("${_RELEASE_BATCH_NOTES[@]+"${_RELEASE_BATCH_NOTES[@]}"}")
  local minor_update="${_RELEASE_BATCH_MINOR:-}"

  unset _RELEASE_BATCH
  _RELEASE_BATCH_NOTES=()
  _RELEASE_BATCH_MINOR=
  if [[ "${#notes[@]}" == 0 ]]; then
    return 0
  fi
  # After a failed push, the release tag must not point at a local commit.
  if _publishing_enabled && _head_has_unpushed_commits; then
    echo >&2 "Not releasing unpushed commits: $(printf '%s; ' "${notes[@]}")"
    return 1
  fi

  # Separate the notes with blank lines; the substitution drops the last ones.
  _release_tag "$(printf '%s\n\n' "${notes[@]}")" "${minor_update}"
}

_get_dir() {
  local version="${1}"
  local dir

  if [[ -f Dockerfile ]]; then
    dir="."
  elif [[ -f "${version}/Dockerfile" ]]; then
    dir="${version}"
  elif [[ -f "${version%%.*}/Dockerfile" ]]; then
    dir="${version%%.*}"
  else
    echo >&2 "Couldn't detect directory with Dockerfile"
    exit 1
  fi

  echo "${dir}"
}

_github_get_versions() {
  local version="${1}"
  local slug="${2}"
  local name="${3}"
  local response
  local refs

  local url="https://api.github.com/repos/${slug}/git/refs/tags"
  local user="${WODBOT_GITHUB_USERNAME}:${WODBOT_GITHUB_PAT}"
  local expr=".[] | select ( .ref | ltrimstr(\"refs/tags/\") | ltrimstr(\"releases/${name}/\") | ltrimstr(\"${name}-\") | ltrimstr(\"v\") | ltrimstr(\"release-\") | startswith(\"${version}\")).ref"

  local -a versions

  # Only stable versions.
  response=$(curl -fsSL -u "${user}" "${url}") || {
    echo >&2 "Failed to fetch tags from ${slug}"
    exit 1
  }
  refs=$(jq -r "${expr}" <<<"${response}") || {
    echo >&2 "Failed to parse tags response from ${slug}"
    exit 1
  }
  mapfile -t versions < <(sed -E "s/refs\/tags\/(v|release-|releases\/${name}\/|${name}-)?//" <<<"${refs}" | grep -oP "^[0-9.]+$" | sort -rV || true)

  if [[ "${#versions[@]}" == 0 ]]; then
    echo >&2 "Couldn't find latest version in line ${version} of ${slug}."
    exit 1
  fi

  printf '%s\n' "${versions[@]}"
}

_github_api() {
  local path="${1}"

  if [[ -z "${WODBOT_GITHUB_PAT:-}" ]]; then
    echo >&2 "WODBOT_GITHUB_PAT is required for GitHub API requests"
    return 1
  fi

  curl -fsSL \
    --connect-timeout 10 \
    --max-time 30 \
    --retry 3 \
    -H "Accept: application/vnd.github+json" \
    -H "Authorization: Bearer ${WODBOT_GITHUB_PAT}" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "https://api.github.com/${path}"
}

_gitlab_get_versions() {
  local version="${1}"
  local url="${2}"
  local encoded_path
  local version_prefix
  local response
  local refs

  local host="${url%%/*}"
  encoded_path=$(urlencode "${url#*/}")

  version_prefix=$(urlencode "^${version}.")

  local api_url="https://$host/api/v4/projects/$encoded_path/repository/tags?per_page=100&order_by=version&sort=desc&search=${version_prefix}"
  local expr=".[] | .name"

  local -a versions

  # Only stable versions.
  response=$(curl -fsSL "${api_url}") || {
    echo >&2 "Failed to fetch tags from ${url}"
    exit 1
  }
  refs=$(jq -r "${expr}" <<<"${response}") || {
    echo >&2 "Failed to parse tags response from ${url}"
    exit 1
  }
  mapfile -t versions < <(grep -oP "^[0-9.]+$" <<<"${refs}" | sort -rV || true)

  if [[ "${#versions[@]}" == 0 ]]; then
    echo >&2 "Couldn't find latest version in line ${version} of ${url}."
    exit 1
  fi

  printf '%s\n' "${versions[@]}"
}

_git_get_versions() {
  local version="${1}"
  local url="${2}"
  local name="${3}"
  local tag_prefixes="${4:-}"
  local refs

  local -a versions
  local -a prefixes

  IFS=' ' read -r -a prefixes <<<"${tag_prefixes}"

  refs=$(git ls-remote --tags "https://${url}.git") || {
    echo >&2 "Failed to fetch git tags from ${url}"
    exit 1
  }

  mapfile -t versions < <(
    awk '{print $2}' <<<"${refs}" \
      | sed -E 's#^refs/tags/##; s#\^\{\}$##' \
      | while IFS= read -r tag; do
          tag="${tag#releases/${name}/}"
          # Explicit prefixes go first: "vinyl-cache-" would otherwise lose
          # its "vinyl-" part to the image name and no longer match.
          for prefix in "${prefixes[@]}"; do
            tag="${tag#${prefix}}"
          done
          tag="${tag#${name}-}"
          tag="${tag#release-}"
          if [[ "${tag}" =~ ^v[0-9] ]]; then
            tag="${tag#v}"
          fi
          printf '%s\n' "${tag}"
        done \
      | grep -oP "^[0-9.]+$" \
      | grep -P "^${version//\./\\.}(\.|$)" \
      | sort -rV \
      | uniq || true
  )

  if [[ "${#versions[@]}" == 0 ]]; then
    echo >&2 "Couldn't find latest version in line ${version} of ${url}."
    exit 1
  fi

  printf '%s\n' "${versions[@]}"
}

_packagist_list_versions() {
  local package="${1}"
  local response
  local pkg_encoded="${package//\//%2F}"

  response=$(curl -fsSL "https://repo.packagist.org/p2/${pkg_encoded}.json") || {
    echo >&2 "Failed to fetch package metadata from Packagist for ${package}"
    exit 1
  }

  jq -r --arg package "${package}" '.packages[$package][]?.version' <<<"${response}" \
    | sed -E 's/^(v|release-)//' \
    | grep -oP "^[0-9.]+$" \
    | sort -rV \
    | uniq || true
}

_packagist_get_versions() {
  local version="${1}"
  local package="${2}"

  local -a versions

  mapfile -t versions < <(
    _packagist_list_versions "${package}" \
      | grep -P "^${version//\./\\.}(\\.|$)" \
      | sort -rV \
      | uniq || true
  )

  if [[ "${#versions[@]}" == 0 ]]; then
    echo >&2 "Couldn't find latest version in line ${version} of ${package} on Packagist."
    exit 1
  fi

  printf '%s\n' "${versions[@]}"
}

_packagist_has_version() {
  local version="${1}"
  local package="${2}"

  _packagist_list_versions "${package}" | grep -qx "${version}"
}

_url_exists() {
  local url="${1}"

  if [[ "${url}" == https://builds.matomo.org/* ]]; then
    curl -fsSL --connect-timeout 10 --max-time 120 --retry 3 -o /dev/null "${url}"
    return $?
  fi

  curl -fsSIL --connect-timeout 10 --max-time 30 --retry 3 -o /dev/null "${url}" \
    || curl -fsSL --connect-timeout 10 --max-time 30 --retry 3 --range 0-0 -o /dev/null "${url}" \
    || curl -fsSL --connect-timeout 10 --max-time 120 --retry 3 -o /dev/null "${url}"
}

_release_source_has_version() {
  local release_source="${1}"
  local version="${2}"
  local url

  if [[ -z "${release_source}" ]]; then
    return 0
  fi

  if [[ "${release_source}" == packagist:* ]]; then
    _packagist_has_version "${version}" "${release_source#packagist:}"
    return 0
  fi

  # A release source may list several URL templates when an upstream renamed
  # its downloads between supported version lines; any match is a release.
  local template
  local -a templates

  IFS=' ' read -r -a templates <<<"${release_source}"

  for template in "${templates[@]}"; do
    url="${template//\{\{version\}\}/${version}}"
    if _url_exists "${url}"; then
      return 0
    fi
  done

  return 1
}

_release_source_get_latest_ver() {
  local version="${1}"
  local release_source="${2}"
  local -a versions

  if [[ "${release_source}" == packagist:* ]]; then
    mapfile -t versions < <(_packagist_get_versions "${version}" "${release_source#packagist:}")
    echo "${versions[0]}"
    return 0
  fi

  return 1
}

_get_latest_version() {
  local upstream="${1%:*}"
  local version="${2}"
  local name="${3}"
  local release_source="${4:-}"
  local tag_prefixes="${5:-}"
  local latest_ver

  local -a versions

  if [[ -n "${release_source}" ]]; then
    latest_ver=$(_release_source_get_latest_ver "${version}" "${release_source}" || true)
    if [[ -n "${latest_ver}" ]]; then
      echo "${latest_ver}"
      return 0
    fi
  fi

  # Get latest stable versions from upstream.
  if [[ "${upstream}" == "github.com"* ]]; then
    mapfile -t versions < <(_github_get_versions "${version}" "${upstream/github.com\//}" "${name}")
  elif [[ "${upstream}" == "git.drupalcode.org"* ]]; then
    mapfile -t versions < <(_gitlab_get_versions "${version}" "${upstream}")
  elif [[ "${upstream}" == "code.vinyl-cache.org"* ]]; then
    mapfile -t versions < <(_git_get_versions "${version}" "${upstream}" "${name}" "${tag_prefixes}")
  # From docker hub, only patch updates.
  else
    local makefilePath
    local dockerfilePath
    local suffix="(?=$)"

    makefilePath=$(find . -name Makefile -maxdepth 2 | head -n 1)
    dockerfilePath=$(find . -name Dockerfile -maxdepth 2 | head -n 1)

    # Match the build's exact variant, including PHP's fpm-alpine suffix.
    if [[ -f "$(_base_image_pins_file)" && "$(_base_image_pins repository)" == "${upstream}" ]]; then
      local variant
      variant=$(_base_image_pins suffix) || return 1
      suffix="(?=${variant}$)"
    elif grep -qP "BASE_IMAGE_TAG.+?-alpine" "${makefilePath}" || grep -qP "^FROM .+?-alpine" "${dockerfilePath}"; then
      suffix="(?=\-alpine$)"
    fi

    latest_ver=$(_get_image_tags "${upstream}" "^(${version//\./\\.}\.[0-9.]+)${suffix}")
    echo "${latest_ver}"
    return 0
  fi

  if [[ -n "${release_source}" ]]; then
    local candidate

    # Use the same release source that image Dockerfiles use for builds, so
    # upstream update detection only selects versions the build can fetch.
    for candidate in "${versions[@]}"; do
      if _release_source_has_version "${release_source}" "${candidate}"; then
        latest_ver="${candidate}"
        break
      fi
    done
  else
    latest_ver="${versions[0]}"
  fi

  if [[ -z "${latest_ver}" ]]; then
    if [[ -n "${release_source}" ]]; then
      echo >&2 "Couldn't find released version in line ${version} from ${release_source}."
    else
      echo >&2 "Couldn't find latest version of ${version}."
    fi
    exit 1
  fi

  echo "${latest_ver}"
}

_git_clone() {
  local slug="${1}"
  local branch="${2:-}"
  local -a clone_args=()
  if [[ -n "${branch}" ]]; then
    clone_args=(--branch "${branch}")
  fi

  git clone "${clone_args[@]}" "https://${WODBOT_GITHUB_USERNAME}:${WODBOT_GITHUB_PAT}@github.com/${slug}" "/tmp/${slug#*/}" || return 1
  cd "/tmp/${slug#*/}" || return 1
}

_get_go_downloads_metadata() {
  local response

  response=$(curl -fsSL --connect-timeout 10 --max-time 30 --retry 3 "https://go.dev/dl/?mode=json") || {
    echo >&2 "Failed to fetch Go downloads metadata"
    exit 1
  }

  jq -e 'type == "array" and any(.[]; .stable == true and (.version | type == "string"))' \
    <<<"${response}" >/dev/null || {
      echo >&2 "Failed to parse Go downloads metadata"
      exit 1
    }

  echo "${response}"
}

_get_latest_go_patch_version() {
  local current="${1}"
  local response="${2}"
  local series

  series=$(_get_minor_series "${current}")

  jq -r '.[] | select(.stable == true) | .version | ltrimstr("go")' <<<"${response}" \
    | grep -E "^${series//./\\.}\\.[0-9]+$" \
    | sort -rV \
    | head -n1 \
    || true
}

_get_latest_complete_gotpl_release() {
  local response
  local version

  response=$(_github_api "repos/wodby/gotpl/releases?per_page=20") || return 1
  version=$(jq -r '
    [
      .[]
      | select(.draft == false and .prerelease == false)
      | select(
          ([.assets[]?.name] | index("gotpl-linux-amd64.tar.gz")) != null
          and ([.assets[]?.name] | index("gotpl-linux-arm64.tar.gz")) != null
        )
      | .tag_name
    ][0] // ""
  ' <<<"${response}") || {
    echo >&2 "Failed to parse gotpl releases"
    return 1
  }

  version="${version#v}"
  if [[ ! "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo >&2 "Failed to find a stable gotpl release with amd64 and arm64 artifacts"
    return 1
  fi

  echo "${version}"
}

_get_base_image() {
  if [[ -f "$(_base_image_pins_file)" ]]; then
    _base_image_pins repository
    return
  fi
  local path
  local base_image

  path=$(find . -name Dockerfile -maxdepth 2 | sort -n | head -n 1)
  base_image=$(sed -E 's/\$\{.+\}-?//' "${path}" | grep -oPm1 "(?<=FROM )(.+)" | sed 's/:$//' || true)

  if [[ -z "${base_image}" ]]; then
    echo >&2 "Failed to identify failed image"
    exit 1
  fi

  echo "${base_image}"
}

_get_alpine_ver() {
  local image="${1}"
  local ver

  docker pull "${image}" >/dev/null
  ver=$(docker run --rm --entrypoint=/bin/sh "${image}" -c 'cat /etc/os-release' | grep -oP '(?<=VERSION_ID=)[0-9.]+' || true)

  if [[ -z "${ver}" ]]; then
    echo >&2 "Failed to detect alpine version"
    exit 1
  fi

  echo "${ver}"
}

_update_versions() {
  local version_list="${1}"
  local upstream="${2%:*}"
  local name="${3}"
  local release_source="${4:-}"
  local tag_prefixes="${5:-}"

  local updated=()
  local latest_ver
  local cur_ver
  local cur_series
  local dir
  local has_quotes
  local latest_series

  local minor_update=""
  local version_key
  local name_key
  # A variant has version settings of its own, named with a suffix, and is
  # named in commits and release notes so its updates read apart from those
  # of the image's other builds.
  local key_suffix="${_VARIANT_KEY_SUFFIX:-}"
  local label="${name}${_VARIANT_DIR:+ ${_VARIANT_DIR} variant}"

  IFS=' ' read -r -a arr_versions <<<"${version_list}"

  name_key=$(tr '[:lower:]-' '[:upper:]_' <<<"${name}")

  echo "============================"
  echo "Checking for version updates"
  echo "============================"

  for version in "${arr_versions[@]}"; do
    if [[ -n "${_VARIANT_DIR:-}" ]]; then
      dir="${_VARIANT_DIR}"
    else
      dir=$(_get_dir "${version}")
    fi

    # There are three supported ways to pin a version in workflow.yml:
    # 1. PHP72: 7.2.8 (or PHP7 depending on the provided version)
    # 2. PHP_VER: 7.2.8
    # 3. version: 7.2.8
    # A variant only uses the first, with its suffix: MARIADB118_UBUNTU: 11.8.9
    version_key="${name_key}${version//./}${key_suffix}"
    cur_ver=$(grep -oPm1 "(?<=${version_key}: )'?[0-9.]+" .github/workflows/workflow.yml || true)

    if [[ -z "${cur_ver}" && -z "${key_suffix}" ]]; then
      version_key="${name_key}_VER"
      cur_ver=$(grep -oPm1 "(?<=${version_key}: )'?[0-9.]+" .github/workflows/workflow.yml || true)
    fi

    if [[ -z "${cur_ver}" && -z "${key_suffix}" ]]; then
      version_key="version"
      cur_ver=$(grep -oPm1 "(?<=version: )'?${version//\./\\.}[0-9.]+" .github/workflows/workflow.yml || true)
    fi

    if [[ -z "${cur_ver}" ]]; then
      echo >&2 "Couldn't get the current version of ${version}! Probably need to update the list of supported versions!"
      exit 1
    else
      has_quotes=""
      # Version in YAML may contain optional single quote to avoid types issues (e.g. 8.0 parsed as 8)
      if [[ -n "${cur_ver//[^\']/}" ]]; then
        has_quotes=1
        cur_ver="${cur_ver#\'}"
      fi
    fi

    latest_ver=$(_get_latest_version "${upstream}" "${version}" "${name}" "${release_source}" "${tag_prefixes:-}")
    latest_series=$(_get_minor_series "${latest_ver}")
    cur_series=$(_get_minor_series "${cur_ver}")

    if _version_is_newer "${latest_ver}" "${cur_ver}"; then
      echo "${label^} ${cur_ver} is outdated, updating to ${latest_ver}"

      if [[ -f "$(_base_image_pins_file)" && "$(_base_image_pins repository)" == "${upstream}" ]]; then
        _base_image_pins version --old "${cur_ver}" --new "${latest_ver}" || return 1
      fi

      if [[ "${version_key}" == "version" ]]; then
        if [[ -z "${has_quotes}" ]]; then
          sed -i -E "s/(version): ${version//\./\\.}\.[0-9.]+/\1: '${latest_ver}'/g" .github/workflows/workflow.yml
        else
          sed -i -E "s/(version): '${version//\./\\.}\.[0-9.]+'/\1: '${latest_ver}'/g" .github/workflows/workflow.yml
        fi
      else
        sed -i -E "s/(${version_key}): .+/\1: '${latest_ver}'/g" .github/workflows/workflow.yml
      fi

      # For semver minor updates we should also update tags info.
      if [[ "${latest_series}" != "${cur_series}" ]]; then
        minor_update=1
        sed -i -E "s/(tags): (.+?)${version//\./\\.}\.[0-9.]+/\1: \2${latest_series}/g" .github/workflows/workflow.yml
        sed -i -E "s/\`${version//\./\\.}\.[0-9.]+\`/\`${latest_series}\`/g" README.md
        sed -i -E "s/\`${version//\./\\.}\.[0-9.]+-dev\`/\`${latest_series}-dev\`/g" README.md
        sed -i -E "s/\:${version//\./\\.}\.[0-9.]+(-X\.X\.X)/:${latest_series}\1/g" README.md
      fi

      sed -i -E "s/(${name_key}_VER \?= )${cur_ver}/\1${latest_ver}/" "${dir}/Makefile"

      _git_commit ./ "Update ${label} to ${latest_ver}"
      updated+=("${cur_ver} -> ${latest_ver}")
    else
      echo "Version ${cur_ver} is already the latest version"
    fi
  done

  if [[ "${#updated[@]}" != 0 ]]; then
    _git_push origin

    local ver
    ver=$(_join_ws ", " "${updated[@]}")

    _release_tag "${label} updates: ${ver}" "${minor_update}"
  fi
}

# Group identical Alpine transitions, naming only exceptions when there is one
# shared update. Keep distinct transitions associated with their image tags.
_alpine_release_description() {
  printf 'Alpine Linux updates: %s' "$(_transitions_description "$@")"
}

# Describe per-version transitions of one image, naming each image tag only
# where versions differ.
_transitions_description() {
  local image="${1}"
  local version_list="${2}"
  shift 2
  local -a transitions=("$@") versions=() groups=() descriptions=()
  local -a affected=() excluded=()
  local transition group found i
  IFS=' ' read -r -a versions <<<"${version_list}"

  for transition in "${transitions[@]}"; do
    [[ -n "${transition}" ]] || continue
    found=""
    for group in "${groups[@]}"; do
      [[ "${group}" != "${transition}" ]] || found=1
    done
    [[ -n "${found}" ]] || groups+=("${transition}")
  done

  for group in "${groups[@]}"; do
    affected=()
    excluded=()
    for ((i = 0; i < ${#versions[@]}; i++)); do
      if [[ "${transitions[i]}" == "${group}" ]]; then
        affected+=("${image}:${versions[i]}")
      else
        excluded+=("${image}:${versions[i]}")
      fi
    done
    if [[ "${#groups[@]}" == 1 ]]; then
      if [[ "${#excluded[@]}" == 0 ]]; then
        descriptions+=("${group}")
      else
        descriptions+=("${group} (except $(_join_ws ", " "${excluded[@]}"))")
      fi
    else
      descriptions+=("${group} ($(_join_ws ", " "${affected[@]}"))")
    fi
  done
  _join_ws "; " "${descriptions[@]}"
}

# Copy the parent release's human-readable annotation, excluding its signature.
_parent_revision_notes() {
  local repo="$1" tag="$2" object notes
  object=$(_github_api "repos/${repo}/git/ref/tags/${tag}") || return 1
  object=$(jq -er '.object | select(.type == "tag") | .sha | select(test("^[a-f0-9]{40}$"))' <<<"${object}") || return 1
  notes=$(_github_api "repos/${repo}/git/tags/${object}") || return 1
  jq -er --arg tag "${tag}" '. | select(.tag == $tag) | .message
    | split("\n-----BEGIN PGP SIGNATURE-----")[0]
    | split("\n-----BEGIN SSH SIGNATURE-----")[0]
    | sub("[[:space:]]+$"; "") | select(length > 0)' <<<"${notes}"
}

# Digest changes rebuild floating images. Only a published parent revision creates
# a product patch release; publish its pin commit and tag in one atomic push.
update_backup() {
  local repo="wodby/backup" parent="wodby/alpine" version="${1:-3}"
  local changes tag branch message current latest notes

  _git_clone "${repo}" || return 1
  _require_base_image_pins || return 0
  if _uses_image_revisions; then
    echo >&2 "Backup must use semantic product versions before automatic releases"
    return 1
  fi
  # Deploy the updater first: older Backup checkouts must not keep releasing on
  # digest changes while their build inputs migrate to a published parent pin.
  if ! grep -q "^BASE_IMAGE_DIGEST_${version} := " base-images.mk; then
    _report_event manual_review "${repo}" "Waiting for Backup parent-revision build inputs"
    return 0
  fi
  _require_parent_image_revision || return 0
  current=$(_base_image_release) || return 1
  _base_image_pins ref --line "${version}" --stability "${current}" >/dev/null || return 1
  latest=$(_get_image_release "${parent}" "${version}-") || return 1
  [[ -n "${latest}" ]] || return 1
  branch=$(git symbolic-ref --short HEAD) || return 1

  if _image_release_is_newer "${latest}" "${current}"; then
    # Fetch notes before changing build inputs; incomplete parent publication or
    # API errors must not consume a product version or advance the parent pin.
    notes=$(_parent_revision_notes "${parent}" "${version}-${latest}") || return 1
    _base_image_pins refresh || return 1
    _base_image_pins stability --new "${latest}" || return 1
    _set_base_image_release "${latest}" || return 1
    tag=$(_next_release_tag '') || return 1
    message=$(printf 'Update Alpine base image to %s-%s\n\n%s' "${version}" "${latest}" "${notes}")
    _git_commit ./ "${message}" 0 || return 1
    if ! _publishing_enabled; then
      echo "Publishing is disabled; proposed Backup release: ${tag}"
      return 0
    fi
    _ensure_git_identity
    git tag -m "${message}" "${tag}" || return 1
    _git_push --atomic origin "HEAD:refs/heads/${branch}" "refs/tags/${tag}" || return 1
    _report_event release_tag "${repo}" "${message}" "${tag}"
  else
    changes=$(_base_image_pins refresh) || return 1
    if [[ -z "${changes}" ]]; then
      echo "Backup base image inputs have not changed"
      return 0
    fi
    message=$(printf 'Rebuild against updated base image digests\n\n%s' "${changes}")
    _git_commit ./ "${message}" 0 || return 1
    _git_push origin "HEAD:refs/heads/${branch}" || return 1
    if _publishing_enabled; then
      _report_event commit "${repo}" "Rebuild against updated base image digests"
    fi
  fi
}

# Refresh content pins even when upstream versions and image revisions are unchanged.
_update_digests() {
  local version_list="${1}"
  local base_image="${2}"
  local image="${3:-}"
  local changes version previous current cur_alpine_ver latest_alpine_ver
  local minor_update="" alpine_updated="" alpine_transition ver_list
  local -a versions=() previous_refs=() alpine_transitions=()

  _require_base_image_pins || return 0
  IFS=' ' read -r -a versions <<<"${version_list}"
  if [[ -n "${image}" && "${base_image}" != alpine* ]]; then
    for version in "${versions[@]}"; do
      previous=$(_base_image_ref_for_line "${version}") || return 1
      previous_refs+=("${previous}")
    done
  fi
  changes=$(_base_image_pins refresh) || return 1
  if [[ -z "${changes}" ]]; then
    echo "Base image digests have not changed"
    return 0
  fi
  printf '%s\n' "${changes}"

  local i=0
  for version in "${versions[@]}"; do
    alpine_transition=""
    if [[ -n "${image}" && "${base_image}" != alpine* ]]; then
      previous="${previous_refs[$i]}"
      current=$(_base_image_ref_for_line "${version}") || return 1
      if [[ "${previous}" != "${current}" ]]; then
        # Compare the bases themselves. The published image can lag behind its
        # pinned base while a release is still building or after one failed,
        # and comparing with it would announce that release's Alpine update again.
        cur_alpine_ver=$(_get_alpine_ver "${previous}") || return 1
        latest_alpine_ver=$(_get_alpine_ver "${current}") || return 1
        if _version_is_newer "${latest_alpine_ver}" "${cur_alpine_ver}"; then
          if [[ "$(_get_minor_series "${latest_alpine_ver}")" != "$(_get_minor_series "${cur_alpine_ver}")" ]]; then
            minor_update=1
          fi
          alpine_transition="${cur_alpine_ver} -> ${latest_alpine_ver}"
          alpine_updated=1
        fi
      fi
    fi
    alpine_transitions+=("${alpine_transition}")
    i=$((i + 1))
  done

  _git_commit ./ "Rebuild ${_VARIANT_DIR:+the ${_VARIANT_DIR} variant }against updated base image digests" "0"
  _git_push origin
  if [[ -n "${alpine_updated}" ]]; then
    ver_list=$(_alpine_release_description "${image}" "${version_list}" "${alpine_transitions[@]}")
    _release_tag "${ver_list}" "${minor_update}"
  fi
}

_update_base_alpine_image() {
  # Use the leading line to discover the release, then resolve every pinned line.
  local version="${1%% *}"
  local base_image="${2}"
  local release_tag="${3}"
  local branch_name
  local current
  local had_local_commits
  local latest
  local minor_update=""

  echo "=========================================="
  echo "Checking for alpine base image tag updates"
  echo "=========================================="

  latest=$(_get_image_release "${base_image}" "${version}-")

  if [[ -z "${latest}" ]]; then
    echo >&2 "Failed to acquire latest image tag"
    exit 1
  fi

  current=$(_base_image_release)
  if [[ -z "${current}" ]]; then
    echo >&2 "Failed to acquire current base image revision"
    exit 1
  fi

  if _image_release_is_newer "${latest}" "${current}"; then
    if [[ -f base-images.mk ]]; then
      _base_image_pins stability --new "${latest}" || return 1
    fi
    _set_base_image_release "${latest}"

    _git_commit ./ "Update base image revision to ${latest}"
  else
    release_tag=""
    echo "Base image revision ${current} is already the latest"
  fi

  branch_name=$(git rev-parse --abbrev-ref HEAD)
  had_local_commits=""
  if _head_has_unpushed_commits "${branch_name}"; then
    had_local_commits=1
  fi
  _git_push origin

  if [[ -n "${release_tag}" ]]; then
    # In case there were no new commits but the base image was updated we want to force rebuild latest images.
    if [[ -z "${had_local_commits}" ]]; then
      _ensure_git_identity
      git commit --allow-empty -m "Rebuild against updated Alpine"
      _report_event "commit" "$(_current_repo_slug)" "Rebuild against updated Alpine"
      _git_push origin
    fi
    if [[ "$(_get_minor_series "${current}")" != "$(_get_minor_series "${latest}")" ]]; then
      minor_update=1
    fi

    _release_tag "Base image ${base_image}: ${version}-${current} -> ${version}-${latest}" "${minor_update}"
  fi
}

_update_image_revision() {
  local version="${1}"
  local base_image="${2}"
  local tag=""
  local minor_update=""
  local latest
  local current

  echo "=================================="
  echo "Checking for image revision updates"
  echo "=================================="

  latest=$(_get_image_release "${base_image}" "${version}-")

  if [[ -z "${latest}" ]]; then
    echo >&2 "Failed to acquire latest image tag"
    exit 1
  fi

  current=$(_base_image_release)
  if [[ -z "${current}" ]]; then
    echo >&2 "Failed to acquire current base image revision"
    exit 1
  fi

  if _image_release_is_newer "${latest}" "${current}"; then
    if [[ -f base-images.mk ]]; then
      _base_image_pins stability --new "${latest}" || return 1
    fi
    _set_base_image_release "${latest}"
    _git_commit ./ "Update base image revision to ${latest}"
    _git_push origin
    tag=1
  else
    echo "Base image revision ${current} is already the latest"
  fi

  if [[ -n "${tag}" ]]; then
    if [[ "$(_get_minor_series "${current}")" != "$(_get_minor_series "${latest}")" ]]; then
      minor_update=1
    fi

    _release_tag "Base image ${base_image}: ${version}-${current} -> ${version}-${latest}" "${minor_update}"
  fi
}

_version_is_newer() {
  local latest="${1}"
  local current="${2}"

  [[ "${latest}" != "${current}" ]] \
    && [[ "$(printf '%s\n%s\n' "${current}" "${latest}" | sort -V | tail -n1)" == "${latest}" ]]
}

_image_ref_tag() {
  local ref_without_digest="${1%@*}"

  echo "${ref_without_digest##*:}"
}

_edge_require_current_or_newer() {
  local dependency="${1}"
  local candidate="${2}"
  local current="${3}"
  local compare="${4:-_version_is_newer}"

  if [[ "${candidate}" == "${current}" ]] || "${compare}" "${candidate}" "${current}"; then
    return 0
  fi

  echo >&2 "Refusing to downgrade ${dependency} from ${current} to ${candidate}"
  return 1
}

_dockerfile_arg_value() {
  local name="${1}"
  local dockerfile="${2:-Dockerfile}"
  local value

  value=$(sed -n -E "s/^ARG ${name}=(.+)$/\\1/p" "${dockerfile}" | head -n1)
  if [[ -z "${value}" ]]; then
    echo >&2 "Failed to find ARG ${name} in ${dockerfile}"
    return 1
  fi

  echo "${value}"
}

_update_dockerfile_arg_image() {
  local name="${1}"
  local image="${2}"
  local digest="${3}"
  local dockerfile="${4:-Dockerfile}"
  local current
  local expected

  current=$(_dockerfile_arg_value "${name}" "${dockerfile}") || return 2
  expected="${image}@${digest}"

  if [[ "${current}" == "${expected}" ]]; then
    echo "${name} is already pinned to ${expected}"
    return 1
  fi

  sed -i -E "s|^ARG ${name}=.*$|ARG ${name}=${expected}|" "${dockerfile}"
  echo "Updated ${name} from ${current} to ${expected}"
}

# Keep runtime source updates on their reviewed compatibility lines. lego stays
# on its current major and Wodby's confd fork on its current minor; a newer line
# is reported for review instead. A release commit must descend from a pinned
# commit before replacing that source pin.
_edge_runtime_updates() {
  local dockerfile="${1}"
  local release_major="${2:-3}"
  local name arg repo line current latest newest commit_arg commit comparison sha old_sha
  local changed=1
  while read -r name arg repo line commit_arg; do
    # Edge 2 uses the host's etcd v2 and confd; it has no confd build.
    [[ "${release_major}:${name}" == 2:confd ]] && continue
    current=$(_dockerfile_arg_value "${arg}" "${dockerfile}") || return 2
    current="${current#v}"
    case "${line}" in
      major) line="${current%%.*}" ;;
      minor) line="${current%.*}" ;;
    esac
    latest=$(_get_latest_version "github.com/${repo}" "${line}" "${name}") || return 2
    [[ "${latest}" =~ ^[0-9]+(\.[0-9]+)+$ && "${latest}" == "${line}."* ]] || {
      echo >&2 "Refusing ${name} release outside compatibility line ${line}: ${latest}"
      return 2
    }
    _edge_require_current_or_newer "${name}" "${latest}" "${current}" || return 2
    _edge_report_newer_line "${name}" "${repo}" "${line}" "${latest}"
    [[ "${current}" != "${latest}" ]] || continue
    if [[ "${commit_arg}" != - ]]; then
      _dockerfile_arg_value "${commit_arg}" "${dockerfile}" >/dev/null || return 2
      commit=$(_github_api "repos/${repo}/commits/v${latest}") || return 2
      sha=$(jq -er '.sha | select(test("^[0-9a-f]{40}$"))' <<<"${commit}") || return 2
      sed -i -E "s/^ARG ${commit_arg}=.*/ARG ${commit_arg}=${sha}/" "${dockerfile}"
    fi
    case "${arg}" in
      S6_OVERLAY_VERSION) sed -i -E "s/^ARG ${arg}=.*/ARG ${arg}=${latest}/" "${dockerfile}" ;;
      *) sed -i -E "s/^ARG ${arg}=.*/ARG ${arg}=v${latest}/" "${dockerfile}" ;;
    esac
    _report_event dependency_update wodby/edge-alpine "${name}: ${current} -> ${latest}" "${latest}" "${current}"
    changed=0
  done <<'DEPENDENCIES'
lego LEGO_VERSION go-acme/lego major LEGO_COMMIT
s6-overlay S6_OVERLAY_VERSION just-containers/s6-overlay 3 -
confd CONFD_VERSION wodby/confd minor CONFD_COMMIT
DEPENDENCIES

  while read -r name arg repo line; do
    old_sha=$(_dockerfile_arg_value "${arg}" "${dockerfile}") || return 2
    latest=$(_get_latest_version "github.com/${repo}" "${line}" "${name}") || return 2
    [[ "${latest}" =~ ^[0-9]+(\.[0-9]+)+$ && "${latest}" == "${line}."* ]] || {
      echo >&2 "Refusing ${name} release outside compatibility line ${line}: ${latest}"
      return 2
    }
    commit=$(_github_api "repos/${repo}/commits/${latest}") || return 2
    sha=$(jq -er '.sha | select(test("^[0-9a-f]{40}$"))' <<<"${commit}") || return 2
    [[ "${sha}" != "${old_sha}" ]] || continue
    comparison=$(_github_api "repos/${repo}/compare/${old_sha}...${sha}") || return 2
    comparison=$(jq -er '.status' <<<"${comparison}") || return 2
    case "${comparison}" in
      ahead)
        sed -i -E "s/^ARG ${arg}=.*/ARG ${arg}=${sha}/" "${dockerfile}"
        _report_event dependency_update wodby/edge-alpine "${name}: update to release ${latest}" "${latest}" "${old_sha}"
        changed=0 ;;
      behind)
        echo "${name}: pinned source is newer than release ${latest}; keeping current source" ;;
      diverged)
        _report_event manual_review wodby/edge-alpine "${name} release ${latest} diverges from pinned source; review required" "${latest}" "${old_sha}" ;;
      *) echo >&2 "Unexpected ${name} comparison: ${comparison}"; return 2 ;;
    esac
  done <<'SOURCES'
gotpl GOTPL_COMMIT wodby/gotpl 0.6
SOURCES
  return "${changed}"
}

# Report a newer major (lego) or minor (confd) line; moving to it needs a
# reviewed Edge change, so the updater never does it on its own.
_edge_report_newer_line() {
  local name="${1}" repo="${2}" line="${3}" latest="${4}" newest
  newest=$(_get_latest_version "github.com/${repo}" "" "${name}" 2>/dev/null) || return 0
  [[ "${newest}" != "${line}."* ]] || return 0
  _version_is_newer "${newest}" "${latest}" || return 0
  _report_event manual_review wodby/edge-alpine \
    "${name} ${newest} is available; Edge stays on ${line}.x until the move is reviewed" "${newest}" "${latest}"
}

# Go module overrides, per build stage: the ARG holding them, the ARG naming the
# upstream release whose go.mod they raise, the upstream repository, and the
# binary they end up in. confd has none: its dependencies are updated in
# wodby/confd itself.
_edge_module_pin_stages() {
  echo "LEGO_GO_MODULES LEGO_VERSION go-acme/lego /opt/wodby/bin/lego lego"
}

# Print the module@version overrides of one ARG, one per line. Releases cut
# before LEGO_GO_MODULES existed pinned each module in its own ARG.
_edge_module_pins() {
  local arg="${1}" dockerfile="${2:-Dockerfile}" content value pin legacy
  # Read once: callers also pass process substitutions.
  content=$(cat "${dockerfile}") || return 2
  if ! grep -Eq "^ARG ${arg}=" <<<"${content}"; then
    while read -r legacy pin; do
      [[ "${arg}" == LEGO_GO_MODULES ]] || continue
      value=$(sed -n -E "s/^ARG ${legacy}=(v[0-9.]+)$/\\1/p" <<<"${content}" | head -n1)
      [[ -z "${value}" ]] || echo "${pin}@${value}"
    done <<'LEGACY'
GO_CRYPTO_VERSION golang.org/x/crypto
GO_NET_VERSION golang.org/x/net
GO_GRPC_VERSION google.golang.org/grpc
GO_JOSE_VERSION github.com/go-jose/go-jose/v4
LEGACY
    return 0
  fi
  value=$(sed -n -E "s/^ARG ${arg}=(.*)$/\\1/p" <<<"${content}" | head -n1)
  value="${value#\"}"
  value="${value%\"}"
  for pin in ${value}; do
    [[ "${pin}" =~ ^[a-z0-9][a-z0-9./_-]*@v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
      echo >&2 "Invalid Go module override in ${arg}: ${pin}"
      return 2
    }
    echo "${pin}"
  done
}

# Load the overrides of one ARG into the named array; fails on invalid entries.
_edge_load_module_pins() {
  local -n _pins="${1}"
  local output
  output=$(_edge_module_pins "${2}" "${3}") || return 2
  _pins=()
  [[ -z "${output}" ]] || mapfile -t _pins <<<"${output}"
}

# The overridden version of one module, without the v prefix, or nothing.
_edge_pinned_version() {
  local module="${1}"
  shift
  printf '%s\n' "$@" | awk -F@ -v module="${module}" '$1 == module { sub(/^v/, "", $2); print $2; exit }'
}

_edge_write_module_pins() {
  local arg="${1}" dockerfile="${2}"
  shift 2
  local value
  value=$(printf '%s\n' "$@" | sed '/^$/d' | sort -u | paste -sd' ' -)
  sed -i -E "s|^ARG ${arg}=.*$|ARG ${arg}=\"${value}\"|" "${dockerfile}"
}

# The version an upstream release's go.mod requires for a module, or nothing.
_edge_upstream_requirement() {
  local repo="${1}" ref="${2}" module="${3}" response
  response=$(_github_api "repos/${repo}/contents/go.mod?ref=${ref}") || return 2
  jq -er '.content' <<<"${response}" | base64 -d \
    | awk -v module="${module}" '
        $1 == "require" && $2 == "(" { block = 1; next }
        block && $1 == ")" { block = 0; next }
        block && $1 == module { print $2; exit }
        $1 == "require" && $2 == module { print $3; exit }'
}

# Drop overrides that the pinned upstream release already meets, or no longer
# uses: once upstream catches up, `go get` would only downgrade the module.
_edge_prune_module_pins() {
  local dockerfile="${1}" release_major="${2:-3}"
  local arg source_arg repo binary label ref pin module version required changed=1
  local -a pins kept
  while read -r arg source_arg repo binary label; do
    grep -Eq "^ARG ${arg}=" "${dockerfile}" || continue
    _edge_load_module_pins pins "${arg}" "${dockerfile}" || return 2
    [[ "${#pins[@]}" -gt 0 ]] || continue
    ref=$(_dockerfile_arg_value "${source_arg}" "${dockerfile}") || return 2
    kept=()
    for pin in "${pins[@]}"; do
      module="${pin%@*}"
      version="${pin#*@}"
      required=$(_edge_upstream_requirement "${repo}" "${ref}" "${module}") || return 2
      if [[ -n "${required}" ]] && _version_is_newer "${version#v}" "${required#v}"; then
        kept+=("${pin}")
        continue
      fi
      _report_event dependency_update wodby/edge-alpine \
        "${module} (${label} build): override ${version#v} removed; ${label} ${ref#v} requires ${required:-no version of it}" "" "${version#v}"
      changed=0
    done
    [[ "${#kept[@]}" -eq "${#pins[@]}" ]] || _edge_write_module_pins "${arg}" "${dockerfile}" "${kept[@]}"
  done < <(_edge_module_pin_stages "${release_major}")
  return "${changed}"
}

# High and Critical vulnerabilities with an available fix in a published image,
# one JSON object per line. The repository's Grype configuration applies, so
# accepted findings are ignored the same way the release build ignores them.
_edge_security_findings() {
  local image="${1}"
  local tools="${IMAGES_REPO_ROOT}/.image-security-tools"
  local scan
  local -a config_args=()
  [[ -x "${tools}/grype" && -d "${tools}/db" ]] || {
    echo >&2 "The Grype scanner and database are not prepared in ${tools}"
    return 2
  }
  [[ ! -f .grype.yaml ]] || config_args=(--config .grype.yaml)
  scan=$(GRYPE_DB_CACHE_DIR="${tools}/db" GRYPE_DB_AUTO_UPDATE=false \
    GRYPE_CHECK_FOR_APP_UPDATE=false GRYPE_SEARCH_SCOPE=squashed \
    "${tools}/grype" "registry:${image}" --platform linux/amd64 --by-cve --only-fixed \
    "${config_args[@]}" -o json) || {
    echo >&2 "Failed to scan ${image}"
    return 2
  }
  jq -c '
    [.matches[]
      | select(.vulnerability.severity == "High" or .vulnerability.severity == "Critical")
      | {id: .vulnerability.id, severity: .vulnerability.severity,
         package: .artifact.name, version: (.artifact.version | ltrimstr("v")), type: .artifact.type,
         fixes: [(.vulnerability.fix.versions // [])[] | ltrimstr("v")],
         paths: [(.artifact.locations // [])[].path]}]
    | unique_by([.id, .package, .version]) | .[]' <<<"${scan}"
}

# The lowest fix version newer than the installed one on the same major line.
_edge_fix_version() {
  local installed="${1}" fixes="${2}" fix
  while read -r fix; do
    [[ "${fix%%.*}" == "${installed%%.*}" ]] || continue
    if _version_is_newer "${fix}" "${installed}"; then
      echo "${fix}"
      return 0
    fi
  done < <(jq -r '.[]' <<<"${fixes}" | sort -V)
  return 1
}

# Decide whether the latest release of a line needs a security release. A
# finding counts when the branch image no longer has it, or when this run can
# raise the vulnerable Go module in the lego build. Prints one release
# note line per counted finding. Returns 0 to release, 1 when there is nothing
# to release (unresolved findings are reported for review), 2 on errors.
_edge_security_plan() {
  local previous="${1}" release_major="${2}" branch_image="${3}" dockerfile="${4:-Dockerfile}"
  local released current finding id severity package version fixes binary fix pinned arg label tag pin
  local source_arg repo ref required
  local -a pins kept unresolved=() notes=()
  local pin_status
  # A release whose build failed has no image; the build failure needs a person.
  for tag in "${previous}" "${branch_image}"; do
    if ! (_get_image_digest wodby/edge-alpine "${tag}") >/dev/null 2>&1; then
      _report_event manual_review wodby/edge-alpine \
        "wodby/edge-alpine:${tag} is not published; skipped the security check" "" "${previous}"
      return 1
    fi
  done
  released=$(_edge_security_findings "docker.io/wodby/edge-alpine:${previous}") || return 2
  [[ -n "${released}" ]] || return 1
  current=$(_edge_security_findings "docker.io/wodby/edge-alpine:${branch_image}") || return 2
  while IFS= read -r finding; do
    id=$(jq -r '.id' <<<"${finding}")
    severity=$(jq -r '.severity' <<<"${finding}")
    package=$(jq -r '.package' <<<"${finding}")
    version=$(jq -r '.version' <<<"${finding}")
    fixes=$(jq -c '.fixes' <<<"${finding}")
    if ! jq -e --arg id "${id}" --arg package "${package}" \
      'select(.id == $id and .package == $package)' <<<"${current}" >/dev/null 2>&1; then
      notes+=("- ${id} (${severity}): ${package} ${version}.")
      continue
    fi
    pin_status=1
    # Go standard library findings are fixed by the Go builder image instead.
    if [[ "$(jq -r '.type' <<<"${finding}")" == go-module && "${package}" != stdlib ]] \
      && fix=$(_edge_fix_version "${version}" "${fixes}"); then
      while read -r arg source_arg repo binary label; do
        jq -e --arg binary "${binary}" '.paths | index($binary)' <<<"${finding}" >/dev/null || continue
        grep -Eq "^ARG ${arg}=" "${dockerfile}" || continue
        # The branch may already build a release that requires the fixed version;
        # an override below that requirement would downgrade the module.
        ref=$(_dockerfile_arg_value "${source_arg}" "${dockerfile}") || return 2
        required=$(_edge_upstream_requirement "${repo}" "${ref}" "${package}") || return 2
        if [[ -n "${required}" ]] && ! _version_is_newer "${fix}" "${required#v}"; then
          notes+=("- ${id} (${severity}): ${package} ${version} in the ${label} build, fixed by ${label} ${ref#v}.")
          pin_status=0
          continue
        fi
        _edge_load_module_pins pins "${arg}" "${dockerfile}" || return 2
        pinned=$(_edge_pinned_version "${package}" "${pins[@]}")
        if [[ -z "${pinned}" ]] || _version_is_newer "${fix}" "${pinned}"; then
          kept=()
          for pin in "${pins[@]}"; do
            [[ "${pin%@*}" == "${package}" ]] || kept+=("${pin}")
          done
          _edge_write_module_pins "${arg}" "${dockerfile}" "${kept[@]}" "${package}@v${fix}"
          _report_event dependency_update wodby/edge-alpine \
            "${package} (${label} build): override ${fix} for ${id}" "${fix}" "${version}"
        fi
        notes+=("- ${id} (${severity}): ${package} ${version} in the ${label} build, raised to ${fix}.")
        pin_status=0
      done < <(_edge_module_pin_stages "${release_major}")
    fi
    [[ "${pin_status}" -eq 0 ]] || unresolved+=("${id} in ${package} ${version}")
  done <<<"${released}"

  if [[ "${#unresolved[@]}" -gt 0 ]]; then
    _report_event manual_review wodby/edge-alpine \
      "Edge ${previous} has fixable vulnerabilities that ${branch_image} does not fix yet: $(_join_words "${unresolved[@]}")" "" "${previous}"
  fi
  [[ "${#notes[@]}" -gt 0 ]] || return 1
  printf '%s\n' "${notes[@]}" | sort -u
}

_prepare_edge_alpine_update() {
  local dockerfile="${1:-Dockerfile}"
  local release_major="${2:-3}"
  local nginx_revision
  local nginx_tag
  local nginx_digest
  local current_nginx_image
  local current_nginx_tag
  local current_nginx_revision
  local go_tag
  local go_digest
  local current_go_image
  local current_go_tag
  local update_status
  local updated=""

  nginx_revision=$(_get_image_release "wodby/nginx" "1.31-") || return 2
  nginx_tag="1.31-${nginx_revision}"
  nginx_digest=$(_get_image_digest "wodby/nginx" "${nginx_tag}") || return 2

  current_nginx_image=$(_dockerfile_arg_value "NGINX_IMAGE" "${dockerfile}") || return 2
  current_nginx_tag=$(_image_ref_tag "${current_nginx_image}")
  if [[ "${current_nginx_tag}" != 1.31-* ]]; then
    echo >&2 "Expected NGINX_IMAGE to remain on the 1.31 compatibility line"
    return 2
  fi
  current_nginx_revision="${current_nginx_tag#1.31-}"
  _edge_require_current_or_newer \
    "wodby/nginx image revision" \
    "${nginx_revision}" \
    "${current_nginx_revision}" _image_release_is_newer || return 2

  # The Go image only builds static binaries (CGO_ENABLED=0), so its Alpine
  # release does not reach Edge. Follow the newest Go 1.26 patch on the newest
  # Alpine 3.x it is published for: the Go images drop older Alpine releases,
  # and pinning one stops Go security patches.
  go_tag=$(_get_image_tags "golang" '^1\.26\.[0-9]+-alpine3\.[0-9]+$') || return 2
  go_digest=$(_get_image_digest "golang" "${go_tag}") || return 2

  current_go_image=$(_dockerfile_arg_value "GO_IMAGE" "${dockerfile}") || return 2
  current_go_tag=$(_image_ref_tag "${current_go_image}")
  if [[ ! "${current_go_tag}" =~ ^1\.26\.[0-9]+-alpine3\.[0-9]+$ ]]; then
    echo >&2 "Expected GO_IMAGE to remain on the Go 1.26 / Alpine 3.x compatibility line"
    return 2
  fi
  # Version order compares the Go patch first, then the Alpine release, so
  # neither can move backwards.
  _edge_require_current_or_newer \
    "Go image" \
    "${go_tag}" \
    "${current_go_tag}" || return 2

  if _update_dockerfile_arg_image \
    "NGINX_IMAGE" \
    "wodby/nginx:${nginx_tag}" \
    "${nginx_digest}" \
    "${dockerfile}"; then
    updated=1
  else
    update_status=$?
    [[ "${update_status}" -eq 1 ]] || return 2
  fi

  if _update_dockerfile_arg_image \
    "GO_IMAGE" \
    "golang:${go_tag}" \
    "${go_digest}" \
    "${dockerfile}"; then
    updated=1
  else
    update_status=$?
    [[ "${update_status}" -eq 1 ]] || return 2
  fi

  if _edge_runtime_updates "${dockerfile}" "${release_major}"; then
    updated=1
  else
    update_status=$?
    [[ "${update_status}" -eq 1 ]] || return 2
  fi

  # After source updates, so overrides are checked against the new releases.
  if _edge_prune_module_pins "${dockerfile}" "${release_major}"; then
    updated=1
  else
    update_status=$?
    [[ "${update_status}" -eq 1 ]] || return 2
  fi

  [[ -n "${updated}" ]]
}

# Resolve the NGINX patch version from the build definition of the pinned
# Wodby image release; its Docker tag only exposes the 1.31 compatibility line.
_edge_nginx_version() {
  local tag
  local release
  local workflow
  local version

  tag=$(_image_ref_tag "${1}")
  release="${tag#1.31-}"
  [[ "${tag}" =~ ^1\.31-(r(0|[1-9][0-9]*)|[0-9]+\.[0-9]+\.[0-9]+)$ ]] || return 1
  workflow=$(_github_api "repos/wodby/nginx/contents/.github/workflows/workflow.yml?ref=${release}") || return 1
  workflow=$(jq -er '.content' <<<"${workflow}" | base64 -d) || return 1
  version=$(sed -n -E "s/^[[:space:]]*NGINX131: ['\"]?([0-9.]+).*$/\\1/p" <<<"${workflow}")
  [[ "${version}" =~ ^1\.31\.[0-9]+$ ]] || return 1
  echo "${version}"
}

# One line per component that differs between a ref's Dockerfile and the
# working Dockerfile.
_edge_change_lines() {
  local ref="${1}"
  local old_dockerfile
  local old_nginx new_nginx old_version new_version
  local old_go new_go old_tag new_tag
  local arg label old_value new_value
  local pins_arg source_arg binary stage module old_pin new_pin
  local -a old_pins new_pins

  old_dockerfile=$(git show "${ref}:Dockerfile") || return 1
  old_nginx=$(_dockerfile_arg_value NGINX_IMAGE <(printf '%s\n' "${old_dockerfile}")) || return 1
  new_nginx=$(_dockerfile_arg_value NGINX_IMAGE Dockerfile) || return 1
  if [[ "${old_nginx}" != "${new_nginx}" ]]; then
    old_version=$(_edge_nginx_version "${old_nginx}") || return 1
    new_version=$(_edge_nginx_version "${new_nginx}") || return 1
    old_tag=$(_image_ref_tag "${old_nginx}")
    new_tag=$(_image_ref_tag "${new_nginx}")
    if [[ "${old_version}" != "${new_version}" ]]; then
      printf -- '- NGINX: %s -> %s.\n' "${old_version}" "${new_version}"
    fi
    if [[ "${old_tag}" != "${new_tag}" ]]; then
      printf -- '- NGINX base image: wodby/nginx:%s -> wodby/nginx:%s.\n' "${old_tag}" "${new_tag}"
    else
      printf -- '- Refresh NGINX base image wodby/nginx:%s (image digest changed).\n' "${new_tag}"
    fi
  fi

  # Builder image changes also trigger releases, including digest-only refreshes.
  old_go=$(_dockerfile_arg_value GO_IMAGE <(printf '%s\n' "${old_dockerfile}")) || return 1
  new_go=$(_dockerfile_arg_value GO_IMAGE Dockerfile) || return 1
  if [[ "${old_go}" != "${new_go}" ]]; then
    old_tag=$(_image_ref_tag "${old_go}")
    new_tag=$(_image_ref_tag "${new_go}")
    if [[ "${old_tag}" != "${new_tag}" ]]; then
      printf -- '- Go builder image: %s -> %s.\n' "${old_tag}" "${new_tag}"
    else
      printf -- '- Refresh Go builder image %s (image digest changed).\n' "${new_tag}"
    fi
  fi
  while read -r arg label; do
    grep -Eq "^ARG ${arg}=" Dockerfile || continue
    new_value=$(_dockerfile_arg_value "${arg}" Dockerfile) || return 1
    # A pin added since the previous release has no old value to compare.
    if ! grep -Eq "^ARG ${arg}=" <<<"${old_dockerfile}"; then
      case "${arg}" in
        *_COMMIT) printf -- '- Pinned %s.\n' "${label}" ;;
        *) printf -- '- %s: pinned to %s.\n' "${label}" "${new_value#v}" ;;
      esac
      continue
    fi
    old_value=$(_dockerfile_arg_value "${arg}" <(printf '%s\n' "${old_dockerfile}")) || return 1
    if [[ "${old_value}" != "${new_value}" ]]; then
      case "${arg}" in
        *_COMMIT) printf -- '- Updated %s.\n' "${label}" ;;
        *) printf -- '- %s: %s -> %s.\n' "${label}" "${old_value#v}" "${new_value#v}" ;;
      esac
    fi
  done <<'RUNTIME_NOTES'
LEGO_VERSION lego (certificate issuance and renewal)
S6_OVERLAY_VERSION s6-overlay (service supervision)
GOTPL_COMMIT gotpl (configuration templates)
CONFD_VERSION confd (configuration generation)
RUNTIME_NOTES

  while read -r pins_arg source_arg _ binary stage; do
    grep -Eq "^ARG ${pins_arg}=" Dockerfile || continue
    _edge_load_module_pins old_pins "${pins_arg}" <(printf '%s\n' "${old_dockerfile}") || return 1
    _edge_load_module_pins new_pins "${pins_arg}" Dockerfile || return 1
    for module in $(printf '%s\n' "${old_pins[@]%@*}" "${new_pins[@]%@*}" | sed '/^$/d' | sort -u); do
      old_pin=$(_edge_pinned_version "${module}" "${old_pins[@]}")
      new_pin=$(_edge_pinned_version "${module}" "${new_pins[@]}")
      if [[ -z "${old_pin}" ]]; then
        printf -- '- %s (%s build): raised to %s.\n' "${module}" "${stage}" "${new_pin}"
      elif [[ -z "${new_pin}" ]]; then
        printf -- '- %s (%s build): override removed, %s now requires a fixed version.\n' "${module}" "${stage}" "${stage}"
      elif [[ "${old_pin}" != "${new_pin}" ]]; then
        printf -- '- %s (%s build): %s -> %s.\n' "${module}" "${stage}" "${old_pin}" "${new_pin}"
      fi
    done
  done < <(_edge_module_pin_stages)
}

# Compare with the last release so notes include all accumulated changes.
_edge_release_notes() {
  local previous="${1}"
  local security="${2:-}"
  local next_release changes

  next_release=$(_next_release_tag "" "${previous%%.*}") || return 1
  changes=$(_edge_change_lines "${previous}") || return 1
  printf 'Changes since %s\n\n' "${previous}"
  if [[ -n "${security}" ]]; then
    printf 'Fixes these vulnerabilities:\n%s\n\n' "${security}"
  fi
  if [[ -n "${changes}" ]]; then
    printf '%s\n\n' "${changes}"
  fi
  printf 'Full changes: https://github.com/wodby/edge-alpine/compare/%s...%s\n' "${previous}" "${next_release}"
}

# Image digest refreshes alone do not describe a dependency change.
_edge_update_requires_release() {
  local previous current
  previous=$(git show HEAD:Dockerfile) || return 2
  previous=$(sed -E '/^ARG (NGINX_IMAGE|GO_IMAGE)=/s/@sha256:[^[:space:]]+//' <<<"${previous}") || return 2
  current=$(sed -E '/^ARG (NGINX_IMAGE|GO_IMAGE)=/s/@sha256:[^[:space:]]+//' Dockerfile) || return 2
  [[ "${previous}" != "${current}" ]]
}

# Keep each Edge branch current every day, but tag a release only when the
# latest release has a fixable High or Critical vulnerability that the branch
# fixes, or that this run fixes by raising a Go module in the lego build. Customers update Edge release by release, and each update restarts it.
update_edge_alpine() {
  local repo="wodby/edge-alpine"
  local release_major="${1:-3}"
  local branch_image
  local prepare_status
  local plan_status
  local previous_release
  local security_notes=""
  local message
  local changes

  case "${release_major}" in
    2) _git_clone "${repo}" release/edge-2.x || return 1; branch_image=2.x ;;
    3) _git_clone "${repo}" || return 1; branch_image=latest ;;
    *) echo >&2 "Unsupported Edge release line: ${release_major}"; return 1 ;;
  esac

  if _prepare_edge_alpine_update Dockerfile "${release_major}"; then
    :
  else
    prepare_status=$?
    if [[ "${prepare_status}" -ne 1 ]]; then
      echo >&2 "Failed to prepare Edge Alpine dependency updates"
      return "${prepare_status}"
    fi
    echo "Edge Alpine image pins are already current"
  fi

  previous_release=$(_latest_release_tag "${release_major}") || return 1
  if _publishing_enabled; then
    if security_notes=$(_edge_security_plan "${previous_release}" "${release_major}" "${branch_image}"); then
      plan_status=0
    else
      plan_status=$?
      [[ "${plan_status}" -eq 1 ]] || return "${plan_status}"
    fi
  else
    echo "Skipping the Edge security check in validation runs"
    plan_status=1
  fi

  if [[ "${plan_status}" -eq 0 ]] && git diff --quiet "${previous_release}" -- .; then
    _report_event manual_review "${repo}" \
      "Edge ${previous_release} has fixable vulnerabilities, but its branch has no changes to release" "" "${previous_release}"
    plan_status=1
  fi

  if [[ "${plan_status}" -eq 0 ]]; then
    message=$(_edge_release_notes "${previous_release}" "${security_notes}") || return 1
    _git_commit ./ "${message}" || return 1
    _git_push origin || return 1
    # Build outcomes belong to the image repository; updates do not wait for CI.
    _release_tag "${message}" "" "${release_major}" || return 1
    return 0
  fi

  git diff --quiet -- Dockerfile && return 0
  if _edge_update_requires_release; then
    changes=$(_edge_change_lines HEAD) || return 1
    message=$(printf 'Update Edge dependencies\n\n%s\n' "${changes}")
  else
    prepare_status=$?
    [[ "${prepare_status}" -eq 1 ]] || return "${prepare_status}"
    message="Refresh pinned image digests"
  fi
  _git_commit ./ "${message}" || return 1
  _git_push origin || return 1
}

# Pins in workspace agents' versions.env, as "VARIABLE Label" lines.
_workspace_agents_pins() {
  cat <<'PINS'
CLAUDE_CODE_VERSION Claude Code
CODEX_VERSION Codex
OPENCODE_VERSION opencode
RIPGREP_VERSION ripgrep
PINS
}

# Prints "Label: old -> new" for each pin that differs from the given versions.env.
_workspace_agents_changes() {
  local previous="${1}"
  local var label old new

  while read -r var label; do
    old=$(sed -n "s/^${var}=//p" <<<"${previous}")
    new=$(sed -n "s/^${var}=//p" versions.env)
    if [[ -z "${new}" ]]; then
      echo >&2 "versions.env has no ${var}"
      return 1
    fi
    if [[ "${old}" != "${new}" ]]; then
      printf '%s: %s -> %s\n' "${label}" "${old:-none}" "${new}"
    fi
  done < <(_workspace_agents_pins)
}

# Joins arguments as an English list: "A", "A and B", "A, B and C".
_join_words() {
  local -a words=("$@")
  local count="${#words[@]}"
  local head

  if (( count < 2 )); then
    printf '%s\n' "${words[@]}"
    return 0
  fi
  head=$(IFS=,; echo "${words[*]:0:count-1}")
  printf '%s and %s\n' "${head//,/, }" "${words[count-1]}"
}

_workspace_agents_release_notes() {
  local previous_release="${1}"
  local next_release="${2}"
  local changes="${3}"
  local -a labels=()
  local line

  while IFS= read -r line; do
    labels+=("${line%%:*}")
  done <<<"${changes}"

  printf 'Update %s\n\n' "$(_join_words "${labels[@]}")"
  printf 'Changes since %s\n\n' "${previous_release}"
  while IFS= read -r line; do
    printf -- '- %s.\n' "${line}"
  done <<<"${changes}"
  printf '\nFull changes: https://github.com/wodby/workspace-agents/compare/%s...%s\n' "${previous_release}" "${next_release}"
}

# Workspace agents bundles coding agent releases. The repository's own script
# pins newer releases with verified checksums. Every version change is a
# product patch release; its pin commit and tag are published in one atomic push.
update_workspace_agents() {
  local repo="wodby/workspace-agents"
  local previous_versions previous_release changes notes tag branch

  _git_clone "${repo}" || return 1
  # The first release is tagged by hand; automatic releases continue from it.
  if [[ -z "$(git tag --list '[0-9]*.[0-9]*.[0-9]*')" ]]; then
    _report_event manual_review "${repo}" "Waiting for the first workspace agents release"
    return 0
  fi

  previous_versions=$(git show HEAD:versions.env) || return 1
  GITHUB_TOKEN="${WODBOT_GITHUB_PAT:-}" ./scripts/update.sh >/dev/null || return 1
  changes=$(_workspace_agents_changes "${previous_versions}") || return 1

  if [[ -z "${changes}" ]]; then
    # A replaced upstream asset keeps its version but not its checksum.
    if ! git diff --quiet -- checksums.txt; then
      _report_event manual_review "${repo}" "Workspace agent checksums changed without a version change"
      echo >&2 "Workspace agent checksums changed without a version change"
      git diff -- checksums.txt >&2
      return 1
    fi
    echo "Workspace agents are current"
    return 0
  fi

  branch=$(git symbolic-ref --short HEAD) || return 1
  previous_release=$(_latest_release_tag) || return 1
  tag=$(_next_release_tag '') || return 1
  notes=$(_workspace_agents_release_notes "${previous_release}" "${tag}" "${changes}") || return 1
  _git_commit ./ "${notes}" 0 || return 1
  if ! _publishing_enabled; then
    echo "Publishing is disabled; proposed workspace agents release: ${tag}"
    return 0
  fi
  _ensure_git_identity
  git tag -m "${notes}" "${tag}" || return 1
  _git_push --atomic origin "HEAD:refs/heads/${branch}" "refs/tags/${tag}" || return 1
  _report_event release_tag "${repo}" "${notes}" "${tag}"
}

sync_solr_fork() {
  git clone "https://${WODBOT_GITHUB_USERNAME}:${WODBOT_GITHUB_PAT}@github.com/wodby/base-solr" /tmp/base-solr
  cd /tmp/base-solr
  git remote add upstream "https://github.com/docker-solr/docker-solr"
  git fetch upstream
  _ensure_git_identity
  git merge --strategy-option ours --no-edit upstream/master

  ./tools/update.sh

  _git_commit ./ "Update from upstream"
  _git_push origin
}

update_from_base_image() {
  local image="${1}"
  local version_list="${2}"
  local base_image

  _git_clone "${image}"
  _require_base_image_pins || return 0

  base_image=$(_get_base_image)

  # Compare yesterday's tested images before new input commits make them stale.
  if [[ "${image}" == wodby/alpine ]]; then
    update_alpine_security || return 1
  fi
  _update_versions "${version_list}" "${base_image}" "${image#*/}"
  _update_digests "${version_list}" "${base_image}" "${image}"
}

# Update a variant of an image that is built on an official image in its own
# directory of the image repository, such as the Ubuntu variant of
# wodby/mariadb, built on the official mariadb image in ubuntu/.
#
# The variant has its own pin file, <dir>/base-images.mk, and its own version
# settings in the workflow, named with the given suffix (MARIADB118_UBUNTU).
# They are separate from the image's other builds because the official image is
# published some time after the release those are built from.
#
# A newer version of the official image updates the setting and the pin, and is
# released. A rebuilt official image of the same version only refreshes the pin.
update_variant_from_base_image() {
  local image="${1}"
  local version_list="${2}"
  # Dynamic scope: the pin and version helpers called below read these.
  local _VARIANT_DIR="${3}"
  local _VARIANT_KEY_SUFFIX="${4}"
  local base_image

  # An earlier step of the same run has usually cloned the repository already.
  if [[ -d "/tmp/${image#*/}/.git" ]]; then
    cd "/tmp/${image#*/}" || return 1
  else
    _git_clone "${image}"
  fi

  _require_base_image_pins || return 0

  base_image=$(_get_base_image)
  _update_versions "${version_list}" "${base_image}" "${image#*/}"
  # No image argument: the official image is not Alpine, so there is no Alpine
  # version to compare, as for wodby/mysql.
  _update_digests "${version_list}" "${base_image}"
}

# Refresh and release a descendant from the repository's cloned default branch.
update_from_parent_image() {
  local image="${1}"
  local version_list="${2}"
  local base_image=

  _git_clone "${image}"
  _require_base_image_pins || return 0
  _require_parent_image_revision || return 0

  base_image=$(_get_base_image)

  IFS=' ' read -r -a array <<<"${version_list}"

  _update_digests "${version_list}" "${base_image}"
  _update_image_revision "${array[0]}" "${base_image}"
}

update_base_alpine() {
  local image="${1}"
  local version="${2}"
  local release_tag="${3}"
  local base_image="wodby/alpine"
  local gotpl_status=0

  _git_clone "${image}"

  _require_base_image_pins || return 0

  # Commit a gotpl update first so a base image release can ship it. A gotpl
  # failure must not hold back base image updates, so it is reported last.
  _update_image_gotpl || gotpl_status=$?
  _update_digests "${version}" "${base_image}"
  _update_base_alpine_image "${version}" "${base_image}" "${release_tag}"
  if [[ -n "${release_tag}" ]]; then
    _release_due_gotpl_update || return 1
  fi
  return "${gotpl_status}"
}

update_from_upstream() {
  local image="${1}"
  local version_list="${2}"
  local upstream="${3%:*}"
  local release_source="${4:-}"
  local tag_prefixes="${5:-}"
  local base_image

  _git_clone "${image}"
  # Application updates must use the same pinned parent as dependency releases.
  base_image=$(_get_base_image) || return 1
  if [[ "${base_image}" == wodby/* ]]; then
    _require_base_image_pins || return 0
    _require_parent_image_revision || return 0
  fi

  _update_versions "${version_list}" "${upstream}" "${image#*/}" "${release_source}" "${tag_prefixes}"
}

update_docker4x() {
  local project="${1}"
  local branch="${2}"

  local -a lines=()
  local -a tags=()
  local -a env_files=(.env)
  local image env_var current latest name prefix tag escaped_tag active_tag
  local changed line file
  local -A releases=()

  _git_clone "${project}"

  if [[ -d tests ]]; then
    while IFS= read -r -d '' file; do
      env_files+=("${file}")
    done < <(find tests/ -name .env -print0)
  fi

  mapfile -t lines < <(grep -hoP "(?<=image: )wodby\/.+" compose*.yml | sort -u || true)

  if [[ -f Dockerfile ]]; then
    if grep -q "FROM wodby/python" Dockerfile; then
      lines+=(wodby/python:\$PYTHON_TAG)
    fi

    if grep -q "FROM wodby/ruby" Dockerfile; then
      lines+=(wodby/ruby:\$RUBY_TAG)
    fi
  fi

  for line in "${lines[@]}"; do
    [[ "${line}" =~ ^(wodby/[^:[:space:]]+):\$([A-Z0-9_]+) ]] || continue

    image="${BASH_REMATCH[1]}"
    env_var="${BASH_REMATCH[2]}"
    name="${image#*/}"
    changed=0
    active_tag=$(sed -n -E "s/^[[:blank:]]*${env_var}=([^[:space:]#]+).*$/\\1/p" .env | head -n1)

    # Include commented alternatives and test-only versions, even when the
    # active tag is already current. Each runtime/variant has its own release.
    mapfile -t tags < <(sed -n -E "s/^[[:blank:]]*#?[[:blank:]]*${env_var}=([^[:space:]#]+).*$/\\1/p" "${env_files[@]}" | sort -u)
    if [[ "${#tags[@]}" == 0 ]]; then
      echo >&2 "Failed to acquire current tags for ${env_var}"
      return 1
    fi

    for tag in "${tags[@]}"; do
      [[ "${tag}" == latest ]] && continue
      current="${tag##*-}"
      prefix="${tag%"${current}"}"
      if [[ -z "${releases[${image}:${prefix}]:-}" ]]; then
        latest=$(_get_image_release "${image}" "${prefix}") || return 1
        if [[ -z "${latest}" ]]; then
          echo >&2 "Failed to acquire latest image tag for ${image}:${prefix}"
          return 1
        fi
        releases["${image}:${prefix}"]="${latest}"
      fi
      latest="${releases[${image}:${prefix}]}"

      if _image_release_is_newer "${latest}" "${current}"; then
        escaped_tag="${tag//./\\.}"
        sed -i -E "s/^([[:blank:]]*#?[[:blank:]]*${env_var}=)${escaped_tag}([[:blank:]]*(#.*)?)$/\\1${prefix}${latest}\\2/" "${env_files[@]}"
        changed=1
        echo "${image}: ${tag} -> ${prefix}${latest}"

        # Keep older Docker4X test fixtures working during the terminology change.
        if [[ "${tag}" == "${active_tag}" && "${name}" == "${project#*docker4}" && -d tests ]]; then
          find tests/ -name .env -exec sed -i -E "s/^(${name^^}_(IMAGE_REVISION|STABILITY_TAG))=.+$/\\1=${latest}/" {} +
        fi
      else
        echo "${image}: ${tag} is already latest"
      fi
    done

    if [[ "${changed}" == 1 ]]; then
      _git_commit ./ "Update ${name} image revisions"
      _git_push origin
    fi
  done
}

# gotpl releases follow every Go patch release. Images that use gotpl pin it
# themselves; a pending update waits this many days for another image release
# to carry it before it is released on its own.
GOTPL_RELEASE_DELAY_DAYS="${GOTPL_RELEASE_DELAY_DAYS:-7}"

# Dockerfiles that install their own pinned gotpl release, relative to the image repository root.
# Images that inherit gotpl or do not use it have none, so the gotpl helpers do nothing for them.
_gotpl_dockerfiles() {
  local dockerfile

  while IFS= read -r dockerfile; do
    if grep -q '^ARG GOTPL_VERSION=' "${dockerfile}"; then
      echo "${dockerfile#./}"
    fi
  done < <(find . -path ./.git -prune -o -type f -name Dockerfile -print | sort)
}

# Pin every gotpl Dockerfile to the newest complete gotpl release. The update is
# committed without a release: the next image release ships it, see
# _pending_gotpl_note and _release_due_gotpl_update.
_update_image_gotpl() {
  local -a dockerfiles
  local dockerfile
  local current
  local latest
  local changed=""

  mapfile -t dockerfiles < <(_gotpl_dockerfiles)
  if [[ "${#dockerfiles[@]}" -eq 0 ]]; then
    return 0
  fi

  latest=$(_get_latest_complete_gotpl_release) || return 1

  # Check every pin before editing so a refused downgrade leaves the checkout unchanged.
  for dockerfile in "${dockerfiles[@]}"; do
    current=$(_dockerfile_arg_value "GOTPL_VERSION" "${dockerfile}") || return 1
    if [[ "${current}" != "${latest}" ]] && ! _version_is_newer "${latest}" "${current}"; then
      echo >&2 "Refusing to downgrade gotpl in ${dockerfile} from ${current} to ${latest}"
      return 1
    fi
  done

  for dockerfile in "${dockerfiles[@]}"; do
    current=$(_dockerfile_arg_value "GOTPL_VERSION" "${dockerfile}") || return 1
    if [[ "${current}" != "${latest}" ]]; then
      sed -i -E "s/^ARG GOTPL_VERSION=.*/ARG GOTPL_VERSION=${latest}/" "${dockerfile}"
      echo "Updated gotpl in ${dockerfile} from ${current} to ${latest}"
      changed=1
    fi
  done

  if [[ -z "${changed}" ]]; then
    echo "gotpl is already pinned to ${latest}"
    return 0
  fi

  if ! _git_commit ./ "Update gotpl to ${latest}"; then
    git checkout HEAD -- "${dockerfiles[@]}"
    return 1
  fi
}

# The newest release of the current repository, in its release format.
_current_release_tag() {
  if _uses_image_revisions; then
    _latest_image_revision
  else
    _latest_release_tag 2>/dev/null || true
  fi
}

# Print the release note for a gotpl update committed since the newest release,
# or nothing when that release already ships the pinned version. A Dockerfile
# that did not pin gotpl at that release has nothing to announce.
_pending_gotpl_note() {
  local dockerfile
  local tag
  local released
  local current

  dockerfile=$(_gotpl_dockerfiles | sed -n 1p)
  if [[ -z "${dockerfile}" ]]; then
    return 0
  fi

  tag=$(_current_release_tag)
  if [[ -z "${tag}" ]]; then
    return 0
  fi

  released=$(git show "${tag}:${dockerfile}" 2>/dev/null | sed -n -E 's/^ARG GOTPL_VERSION=(.+)$/\1/p' | sed -n 1p || true)
  current=$(_dockerfile_arg_value "GOTPL_VERSION" "${dockerfile}") || return 1

  if [[ -n "${released}" && "${released}" != "${current}" ]]; then
    echo "gotpl updated from ${released} to ${current}"
  fi
}

# Release a pending gotpl update on its own once it has waited
# GOTPL_RELEASE_DELAY_DAYS for another image release to carry it.
_release_due_gotpl_update() {
  local note
  local tag
  local oldest
  local -a dockerfiles

  note=$(_pending_gotpl_note) || return 1
  if [[ -z "${note}" ]]; then
    return 0
  fi

  tag=$(_current_release_tag)
  mapfile -t dockerfiles < <(_gotpl_dockerfiles)
  oldest=$(git log --format=%ct -G '^ARG GOTPL_VERSION=' "${tag}..HEAD" -- "${dockerfiles[@]}" | tail -n1) || return 1
  if [[ -z "${oldest}" ]]; then
    return 0
  fi

  if (( $(date +%s) - oldest < GOTPL_RELEASE_DELAY_DAYS * 86400 )); then
    echo "Waiting for the next image release to ship the pending update: ${note}"
    return 0
  fi

  _release_tag "${note}" ""
}

update_gotpl_go() {
  local latest
  local current
  local metadata
  local series

  _git_clone "wodby/gotpl"

  current=$(sed -n -E 's/.*go-version: ([0-9.]+).*/\1/p' .github/workflows/workflow.yml | head -n1)

  if [[ -z "${current}" ]]; then
    echo >&2 "Failed to acquire current Go version from gotpl workflow"
    exit 1
  fi

  metadata=$(_get_go_downloads_metadata)
  latest=$(_get_latest_go_patch_version "${current}" "${metadata}")
  series=$(_get_minor_series "${current}")

  # The default Go downloads feed contains the supported release lines. If the
  # configured line is absent, patch-only automation cannot safely move gotpl
  # to a new minor line and must make that visible to operators.
  if [[ -z "${latest}" ]]; then
    echo "Go ${series} used by gotpl is EOL and requires a manual minor-line update"
    _report_event \
      "eol_warning" \
      "wodby/gotpl" \
      "gotpl uses EOL Go ${series}; automatic updates are limited to patches and a supported minor line must be selected manually" \
      "${current}"
    return 0
  fi

  if [[ "${current}" == "${latest}" ]]; then
    echo "Go ${current} is already the latest patch in supported line ${series}"
    return 0
  fi

  if ! _version_is_newer "${latest}" "${current}"; then
    echo "Go downloads metadata reports ${latest} behind configured ${current}; refusing to downgrade"
    _report_event \
      "manual_review" \
      "wodby/gotpl" \
      "Go downloads metadata reports ${latest} behind configured ${current}; automatic downgrade skipped" \
      "${current}" \
      "${latest}"
    return 0
  fi

  sed -i -E "s/(go-version: )[0-9.]+/\1${latest}/" .github/workflows/workflow.yml

  _git_commit ./ "Update Go to ${latest}"
  _git_push origin
  _release_tag "Go updated from ${current} to ${latest}" ""
}

# Publish a security revision only after all tested mutable variants are available.
# Push the receipt commit and annotated tag atomically: retries cannot leave an
# untagged release commit or reuse an already reserved revision number.
update_alpine_security() {
  if [[ ! -f .image-security-updates ]] || [[ "$(cat .image-security-updates)" != 1 ]]; then
    echo "Alpine security release detection is not enabled"
    return 0
  fi
  if ! _publishing_enabled; then
    echo "Skipping Alpine security release detection in validation runs"
    return 0
  fi
  local release plan_file notes branch
  release=$(_next_release_tag "") || return 1
  plan_file=$(mktemp) || return 1
  if ! python3 "${IMAGES_REPO_ROOT}/scripts/alpine_security.py" plan \
    --tools "${IMAGES_REPO_ROOT}/.image-security-tools" \
    --release "${release}" --output "${plan_file}"; then
    rm -f "${plan_file}"
    return 1
  fi
  if ! jq -e '.release' "${plan_file}" >/dev/null; then
    rm -f "${plan_file}"
    return 0
  fi
  notes=$(jq -er '.notes' "${plan_file}") || return 1
  branch=$(git branch --show-current) || return 1
  test -n "${branch}" || return 1
  mv "${plan_file}" .image-security-release.json || return 1
  _ensure_git_identity
  git add -- .image-security-release.json || return 1
  git commit -m "${notes}" || return 1
  git tag -a "${release}" -m "${notes}" || return 1
  _git_push --atomic origin "HEAD:refs/heads/${branch}" "refs/tags/${release}" || return 1
  _report_event release_tag wodby/alpine "${notes}" "${release}"
}
