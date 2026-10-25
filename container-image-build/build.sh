#!/usr/bin/env bash
set -euo pipefail

die() {
  echo "container-image-build: $*" >&2
  exit 1
}

trim() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

is_docker_tag() {
  [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]]
}

# buildctl parses each --opt and --output as CSV.
# Quote the whole field when the value contains a comma, quote, or newline.
csv_opt() {
  local field="$1"
  if [[ "$field" == *[,\"$'\n']* ]]; then
    field="${field//\"/\"\"}"
    printf '"%s"' "$field"
  else
    printf '%s' "$field"
  fi
}

read_lines() {
  local raw="$1"
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="$(trim "$line")"
    [[ -z "$line" || "$line" == \#* ]] && continue
    printf '%s\n' "$line"
  done <<<"$raw"
}

# Relative paths follow the step working directory. fetch_release_branch
# changes directories later, so remember where the script started.
invoke_cwd="$(pwd)"

abs_path() {
  local path="$1"
  if [[ "$path" != /* ]]; then
    path="${invoke_cwd}/${path}"
  fi
  if [[ -d "$path" ]]; then
    (cd "$path" && pwd)
  else
    local dir base
    dir="$(dirname "$path")"
    [[ -d "$dir" ]] || die "path not found: $1"
    dir="$(cd "$dir" && pwd)"
    base="$(basename "$path")"
    printf '%s/%s' "$dir" "$base"
  fi
}

install_buildctl() {
  local goarch sum url dest tarball bin
  case "$(uname -m)" in
    x86_64) goarch=amd64 ;;
    aarch64 | arm64) goarch=arm64 ;;
    *) die "unsupported architecture $(uname -m)" ;;
  esac
  [[ "$BUILDCTL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "bad buildctl version: $BUILDCTL_VERSION"

  dest="${RUNNER_TOOL_CACHE:-${RUNNER_TEMP:-/tmp}}/buildctl/${BUILDCTL_VERSION}/linux-${goarch}"
  bin="${dest}/buildctl"
  if [[ -x "$bin" ]]; then
    printf '%s' "$bin"
    return
  fi

  case "${BUILDCTL_VERSION}:${goarch}" in
    0.35.1:amd64) sum=b248c2b91698aafef11818fe8b681dc5e341581f7d5676709ff45ca1f29b0408 ;;
    0.35.1:arm64) sum=46c7d1799250bd8b31266ed718715ab9d3464bad0455d5bfbe48e2eeb92ca965 ;;
    *) die "no pinned checksum for buildctl ${BUILDCTL_VERSION} (${goarch}). Add one to build.sh before using this version." ;;
  esac

  url="https://github.com/moby/buildkit/releases/download/v${BUILDCTL_VERSION}/buildkit-v${BUILDCTL_VERSION}.linux-${goarch}.tar.gz"
  mkdir -p "$dest"
  tarball="${dest}/buildkit.tar.gz"
  curl -fsSL -o "$tarball" "$url"
  echo "${sum}  ${tarball}" | sha256sum -c - >&2
  tar -xzf "$tarball" -C "$dest" bin/buildctl
  mv "${dest}/bin/buildctl" "$bin"
  rm -rf "${dest}/bin" "$tarball"
  chmod 755 "$bin"
  printf '%s' "$bin"
}

# Docker tags cannot contain +. Semver build metadata uses +, so publish it as -.
publish_tag() {
  local tag="$1"
  printf '%s' "${tag//+/-}"
}

REGISTRY="$(printf '%s' "$REGISTRY" | tr '[:upper:]' '[:lower:]')"
PROJECT="$(printf '%s' "$PROJECT" | tr '[:upper:]' '[:lower:]')"
[[ "$REGISTRY" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?(:[0-9]+)?$ ]] || die "bad registry: $REGISTRY"
[[ "$PROJECT" =~ ^[a-z0-9]+([._-][a-z0-9]+)*$ ]] || die "bad project: $PROJECT"

if [[ -z "$IMAGE" ]]; then
  [[ -n "${GITHUB_REPOSITORY:-}" ]] || die "image is empty and GITHUB_REPOSITORY is unset"
  IMAGE="${GITHUB_REPOSITORY##*/}"
fi
IMAGE="$(printf '%s' "$IMAGE" | tr '[:upper:]' '[:lower:]')"
[[ "$IMAGE" =~ ^[a-z0-9]+([._/-][a-z0-9]+)*$ ]] || die "bad image name: $IMAGE"

if [[ -z "$PLATFORMS" ]]; then
  PLATFORMS="linux/amd64"
fi
[[ "$PLATFORMS" =~ ^[a-z0-9_./,-]+$ ]] || die "bad platforms: $PLATFORMS"

# Fetch origin/<branch>, unshallowing first so a depth-1 checkout of an older
# tag still contains the commits needed to see that the tag is on the branch.
fetch_release_branch() {
  local branch="$1"
  cd "${GITHUB_WORKSPACE:-.}"
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "auto push needs actions/checkout so the tag can be checked against ${branch}"
  if [[ "$(git rev-parse --is-shallow-repository)" == "true" ]]; then
    git fetch --unshallow origin
  fi
  git fetch --force --no-tags origin "refs/heads/${branch}:refs/remotes/origin/${branch}" \
    || die "release branch ${branch} was not found on origin"
}

case "$PUSH" in
  true | false) do_push="$PUSH" ;;
  auto)
    do_push=false
    [[ "$RELEASE_BRANCH" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ && "$RELEASE_BRANCH" != *..* ]] || die "bad release branch: $RELEASE_BRANCH"
    if [[ "${GITHUB_REF_TYPE:-}" == "tag" ]]; then
      fetch_release_branch "$RELEASE_BRANCH"
      remote_ref="refs/remotes/origin/${RELEASE_BRANCH}"
      git rev-parse --verify --quiet "${remote_ref}^{commit}" >/dev/null \
        || die "release branch ${RELEASE_BRANCH} was not found on origin"
      git cat-file -e "${GITHUB_SHA}^{commit}" 2>/dev/null \
        || die "commit ${GITHUB_SHA} is not in the repository after fetching ${RELEASE_BRANCH}"
      if git merge-base --is-ancestor "$GITHUB_SHA" "$remote_ref"; then
        do_push=true
      else
        die "tag ${GITHUB_REF_NAME:-} (${GITHUB_SHA}) is not on ${RELEASE_BRANCH}; refusing to push"
      fi
    else
      echo "not a git tag; building without push"
    fi
    ;;
  *) die "push must be auto, true, or false" ;;
esac

case "$CACHE" in
  true | false) ;;
  *) die "cache must be true or false" ;;
esac
case "$OVERWRITE" in
  true | false) ;;
  *) die "overwrite must be true or false" ;;
esac
is_docker_tag "$CACHE_TAG" || die "bad cache tag: $CACHE_TAG"

[[ -n "${GITHUB_SHA:-}" ]] || die "GITHUB_SHA is unset"
is_docker_tag "sha-${GITHUB_SHA}" || die "bad GITHUB_SHA"

tags=()
automatic=()
add_automatic() {
  local tag="$1"
  local existing
  is_docker_tag "$tag" || die "invalid image tag: $tag"
  for existing in "${automatic[@]+"${automatic[@]}"}"; do
    [[ "$existing" == "$tag" ]] && return
  done
  automatic+=("$tag")
  tags+=("$tag")
}

is_automatic() {
  local tag="$1"
  local existing
  for existing in "${automatic[@]+"${automatic[@]}"}"; do
    [[ "$existing" == "$tag" ]] && return 0
  done
  return 1
}

is_listed() {
  local tag="$1"
  local existing
  for existing in "${tags[@]+"${tags[@]}"}"; do
    [[ "$existing" == "$tag" ]] && return 0
  done
  return 1
}

explicit=()
while IFS= read -r line; do
  [[ -n "$line" ]] || continue
  published="$(publish_tag "$line")"
  if [[ "$published" != "$line" ]]; then
    echo "tag ${line} publishes ${published}"
  fi
  explicit+=("$published")
done < <(read_lines "$TAGS")

semver=""
if [[ "${GITHUB_REF_TYPE:-}" == "tag" ]]; then
  semver="${GITHUB_REF_NAME:-}"
  [[ -n "$semver" ]] || die "git tag ref is empty"
  if [[ "$semver" == v[0-9]* ]]; then
    semver="${semver#v}"
  fi
  semver="$(publish_tag "$semver")"
  is_docker_tag "$semver" || die "git tag ${GITHUB_REF_NAME} cannot be published as an image tag (${semver})"
  if [[ "$semver" != "${GITHUB_REF_NAME}" && "$semver" != "${GITHUB_REF_NAME#v}" ]]; then
    echo "git tag ${GITHUB_REF_NAME} publishes ${semver}"
  fi
  add_automatic "$semver"
fi

branch=""
if [[ "${GITHUB_REF_TYPE:-}" == "branch" && "${GITHUB_EVENT_NAME:-}" != "pull_request" ]]; then
  branch="$(printf '%s' "${GITHUB_REF_NAME:-}" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9_.-]+/-/g; s/^[^a-z0-9_]+//; s/-+/-/g; s/[._-]+$//')"
  [[ -n "$branch" ]] || die "branch name ${GITHUB_REF_NAME:-} produced an empty tag"
  is_docker_tag "$branch" || die "branch name ${GITHUB_REF_NAME:-} cannot be published as an image tag (${branch})"
  add_automatic "$branch"
fi

add_automatic "sha-${GITHUB_SHA}"

extras=()
for tag in "${explicit[@]+"${explicit[@]}"}"; do
  stripped="$tag"
  if [[ "$stripped" == v[0-9]* ]]; then
    stripped="${stripped#v}"
  fi
  if is_automatic "$tag" || is_automatic "$stripped"; then
    echo "skipping tag ${tag}; it matches an automatic tag"
    continue
  fi
  if is_listed "$tag"; then
    echo "skipping duplicate tag ${tag}"
    continue
  fi
  is_docker_tag "$tag" || die "invalid image tag: $tag"
  tags+=("$tag")
  extras+=("$tag")
done

if [[ -n "$semver" ]]; then
  primary="$semver"
elif [[ -n "$branch" ]]; then
  primary="$branch"
elif [[ ${#extras[@]} -gt 0 ]]; then
  primary="${extras[0]}"
else
  primary="sha-${GITHUB_SHA}"
fi

repo_ref="${REGISTRY}/${PROJECT}/${IMAGE}"
full_refs=()
for tag in "${tags[@]}"; do
  full_refs+=("${repo_ref}:${tag}")
done
IFS=,
tags_csv="${full_refs[*]}"
unset IFS

echo "image:     ${repo_ref}"
echo "primary:   ${repo_ref}:${primary}"
echo "tags:      ${tags_csv}"
echo "platforms: ${PLATFORMS}"
echo "push:      ${do_push}"
echo "overwrite: ${OVERWRITE}"

if [[ "$do_push" == true ]]; then
  [[ -n "$REGISTRY_USERNAME" && -n "$REGISTRY_PASSWORD" ]] || die "username and password are required to push"
fi

context="$(abs_path "$CONTEXT")"
[[ -d "$context" ]] || die "context not found: $context"
if [[ -n "$FILE" ]]; then
  dockerfile="$(abs_path "$FILE")"
else
  dockerfile="${context}/Dockerfile"
fi
[[ -f "$dockerfile" ]] || die "dockerfile not found: $dockerfile"

if [[ "$dockerfile" == "$context"/* ]]; then
  dockerfile_dir="$context"
  dockerfile_name="${dockerfile#"$context"/}"
else
  dockerfile_dir="$(dirname "$dockerfile")"
  dockerfile_name="$(basename "$dockerfile")"
fi

docker_config=""
netrc=""
cleanup() {
  if [[ -n "$docker_config" ]]; then
    rm -rf "$docker_config"
  fi
}
trap cleanup EXIT

if [[ -n "$REGISTRY_USERNAME" || -n "$REGISTRY_PASSWORD" ]]; then
  [[ -n "$REGISTRY_USERNAME" && -n "$REGISTRY_PASSWORD" ]] || die "set both username and password, or neither"
  docker_config="$(mktemp -d "${RUNNER_TEMP:-/tmp}/harbor-docker.XXXXXX")"
  chmod 700 "$docker_config"
  auth="$(printf '%s:%s' "$REGISTRY_USERNAME" "$REGISTRY_PASSWORD" | base64 | tr -d '\n')"
  printf '{"auths":{"%s":{"auth":"%s"}}}\n' "$REGISTRY" "$auth" >"${docker_config}/config.json"
  chmod 600 "${docker_config}/config.json"
  export DOCKER_CONFIG="$docker_config"
  # curl matches netrc on the hostname
  # strip the port if present
  registry_host="${REGISTRY%:*}"
  netrc="${docker_config}/netrc"
  {
    printf 'machine %s\nlogin %s\npassword ' "$registry_host" "$REGISTRY_USERNAME"
    printf '%s\n' "$REGISTRY_PASSWORD"
  } >"$netrc"
  chmod 600 "$netrc"
fi

manifest_code() {
  local tag="$1"
  [[ -n "$netrc" ]] || die "internal: manifest check without credentials"
  curl -sS --netrc-file "$netrc" -o /dev/null -w '%{http_code}' \
    --retry 2 --retry-delay 1 \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
    "https://${REGISTRY}/v2/${PROJECT}/${IMAGE}/manifests/${tag}" || true
}

if [[ "$do_push" == true ]]; then
  occupied=()
  for tag in "${tags[@]}"; do
    code="$(manifest_code "$tag")"
    case "$code" in
      200) occupied+=("$tag") ;;
      404) ;;
      401 | 403) die "Harbor rejected the robot credentials (HTTP ${code}) while checking ${repo_ref}:${tag}" ;;
      *) die "could not check whether ${repo_ref}:${tag} exists (HTTP ${code:-curl-failed})" ;;
    esac
  done
  if [[ ${#occupied[@]} -gt 0 ]]; then
    occupied_list=""
    for tag in "${occupied[@]}"; do
      if [[ -n "$occupied_list" ]]; then
        occupied_list+=", "
      fi
      occupied_list+="${repo_ref}:${tag}"
    done
    if [[ "$OVERWRITE" == true ]]; then
      echo "overwriting existing tags: ${occupied_list}"
    else
      die "tag already exists: ${occupied_list}. Set overwrite to true to replace existing tags."
    fi
  fi
fi

addr="${BUILDKIT_HOST_INPUT:-${BUILDKIT_HOST:-tcp://127.0.0.1:1234}}"
buildctl="$(install_buildctl)"

"$buildctl" --addr "$addr" debug workers >/dev/null

cmd=(
  "$buildctl" --addr "$addr" build
  --frontend dockerfile.v0
  --local "context=${context}"
  --local "dockerfile=${dockerfile_dir}"
  --opt "$(csv_opt "filename=${dockerfile_name}")"
  --opt "label:org.opencontainers.image.revision=${GITHUB_SHA}"
  --opt "label:org.opencontainers.image.created=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  --opt "$(csv_opt "platform=${PLATFORMS}")"
  --metadata-file "${RUNNER_TEMP:-/tmp}/container-image-build-metadata.json"
)

if [[ -n "${GITHUB_SERVER_URL:-}" && -n "${GITHUB_REPOSITORY:-}" ]]; then
  cmd+=(--opt "label:org.opencontainers.image.source=${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}")
fi
if [[ -n "$TARGET" ]]; then
  [[ "$TARGET" =~ ^[A-Za-z0-9_.-]+$ ]] || die "bad target: $TARGET"
  cmd+=(--opt "target=${TARGET}")
fi

while IFS= read -r line; do
  [[ -n "$line" ]] || continue
  [[ "$line" == *=* ]] || die "build-arg must be KEY=VALUE: $line"
  key="${line%%=*}"
  [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "bad build-arg name: $key"
  cmd+=(--opt "$(csv_opt "build-arg:${line}")")
done < <(read_lines "$BUILD_ARGS")

while IFS= read -r line; do
  [[ -n "$line" ]] || continue
  [[ "$line" == *=* ]] || die "label must be KEY=VALUE: $line"
  key="${line%%=*}"
  [[ "$key" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "bad label name: $key"
  cmd+=(--opt "$(csv_opt "label:${line}")")
done < <(read_lines "$LABELS")

use_cache=false
if [[ "$CACHE" == true && -n "$REGISTRY_USERNAME" ]]; then
  use_cache=true
fi

if [[ "$use_cache" == true ]]; then
  cache_ref="${repo_ref}:${CACHE_TAG}"
  if [[ "$do_push" == true ]]; then
    for tag in "${tags[@]}"; do
      if [[ "$tag" == "$CACHE_TAG" ]]; then
        echo "container-image-build: image tag ${CACHE_TAG} is also the registry cache ref ${cache_ref}. The image push and the cache export share that tag." >&2
      fi
    done
  fi
  # BuildKit writes a manifest at this tag that lists layer blobs. mode=max
  # includes intermediate stages. The next build imports that manifest and
  # reuses blobs whose cache keys still match.
  cache_code="$(manifest_code "$CACHE_TAG")"
  case "$cache_code" in
    200) cmd+=(--import-cache "type=registry,ref=${cache_ref}") ;;
    401 | 403) die "Harbor rejected the robot credentials (HTTP ${cache_code})" ;;
    404) ;;
    *) echo "container-image-build: cache probe returned HTTP ${cache_code:-curl-failed}; building without an imported cache" >&2 ;;
  esac
  if [[ "$do_push" == true ]]; then
    cmd+=(--export-cache "type=registry,ref=${cache_ref},mode=max")
  fi
fi

if [[ "$do_push" == true ]]; then
  cmd+=(--output "type=image,\"name=${tags_csv}\",push=true")
else
  cmd+=(--output "type=image,\"name=${tags_csv}\",push=false")
fi

"${cmd[@]}"

meta="${RUNNER_TEMP:-/tmp}/container-image-build-metadata.json"
digest="$(awk -F'"' '$2 == "containerimage.digest" { print $4; exit }' "$meta")"
[[ "$digest" == sha256:* ]] || die "build metadata has no containerimage.digest"

{
  echo "image=${repo_ref}"
  echo "primary=${repo_ref}:${primary}"
  echo "tags=${tags_csv}"
  echo "digest=${digest}"
  echo "pushed=${do_push}"
} >>"${GITHUB_OUTPUT:-/dev/null}"
