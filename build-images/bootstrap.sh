#!/usr/bin/env bash
# Usage: build-images/bootstrap.sh check <base commit>
#   check: fails if a version record is invalid, a published record changed relative to <base commit>,
#          NEXT_VERSION is invalid or lower than the highest record, or src/ changed relative to
#          <base commit> while NEXT_VERSION is not above every record.
#        build-images/bootstrap.sh build <arch>
#   build: builds build, devbox and sysbox from src/ for <arch> with the local Docker daemon, labelled with
#          the ci3 commit. Needs no credentials and pushes nothing. The instance metadata service is blocked
#          from the build's networks first, and a probe step proves it.
#        build-images/bootstrap.sh push <version> <arch>
#   push:  on a publish lease, builds <arch> and pushes each aztecprotocol/<target>:<version>-<arch> tag that
#          does not exist yet. A tag that exists with the label of this commit is reused; other contents stop.
#
# The Docker Hub secret is a JSON object {"username": ..., "token": ...}. The token reaches docker login
# only through a pipe, never an argument or a variable.
set -euo pipefail
cd "$(dirname "$0")"
source ./source_record

aws_region=us-east-2
dockerhub_secret=ci3/build-images/dockerhub-token
publish_role=ci3-build-images-publish-role
revision_label=org.opencontainers.image.revision
buildx="docker buildx"

targets=(build devbox sysbox)
metadata_ip=169.254.169.254

function usage {
  echo "Usage: $0 check <base commit> | build <arch> | push <version> <arch>" >&2
  exit 1
}

function fail {
  echo "${cmd:-bootstrap}: $*" >&2
  exit 1
}

function check {
  local base=$1 f highest=0.0 next changed
  for f in versions/*; do
    build_image_record_check "$f" || exit 1
    if build_image_version_gt "${f#versions/}" "$highest"; then highest=${f#versions/}; fi
  done

  changed=$(git diff --name-status --diff-filter=MDR "$base" -- versions/)
  [ -z "$changed" ] || fail "published version records must not change: $changed"

  next=$(cat NEXT_VERSION)
  build_image_version_valid "$next" || fail "NEXT_VERSION '$next' is not <major>.<minor>."
  ! build_image_version_gt "$highest" "$next" || fail "NEXT_VERSION $next is lower than published version $highest."

  if ! git diff --quiet "$base" -- src/; then
    build_image_version_gt "$next" "$highest" || fail "src/ changed: raise NEXT_VERSION above published version $highest."
  fi
}

function local_ref {
  echo "ci3-build-images/$1:$2"
}

# A Dockerfile step could otherwise read the instance role's credentials from the metadata service.
function block_metadata {
  local arch=$1
  sudo iptables -C FORWARD -d $metadata_ip -j DROP 2>/dev/null || sudo iptables -I FORWARD -d $metadata_ip -j DROP
  # --no-cache: a cached probe step does not run, and so proves nothing.
  docker build --no-cache --platform "linux/$arch" - <<EOF || fail "the build network can reach the instance metadata service."
FROM ubuntu:noble
RUN if timeout 5 bash -c '</dev/tcp/$metadata_ip/80'; then echo "metadata service reachable" >&2; exit 1; fi
EOF
}

function build {
  local arch=$1 commit target
  commit=$(git rev-parse HEAD)
  block_metadata "$arch"
  for target in "${targets[@]}"; do
    docker build --platform "linux/$arch" --target "$target" \
      --label "$revision_label=$commit" -t "$(local_ref "$target" "$arch")" src
  done
}

function dockerhub_secret_field {
  aws secretsmanager get-secret-value --region $aws_region --secret-id $dockerhub_secret \
    --query SecretString --output text | jq -r ".$1"
}

# Runs a command with a new temporary DOCKER_CONFIG that is logged in to Docker Hub, then logs out and
# deletes it. The command runs on the left of ||, where bash ignores errexit, so a function passed here
# must return its own failures.
function with_dockerhub_login {
  local dir user code=0
  dir=$(mktemp -d)
  user=$(dockerhub_secret_field username)
  if ! dockerhub_secret_field token | DOCKER_CONFIG=$dir docker login -u "$user" --password-stdin >/dev/null; then
    rm -rf "$dir"
    fail "docker login to Docker Hub failed."
  fi
  DOCKER_CONFIG=$dir "$@" || code=$?
  DOCKER_CONFIG=$dir docker logout >/dev/null 2>&1 || true
  rm -rf "$dir"
  return $code
}

# The write-once rule for one tag. Prints "absent" or "reuse". Stops if the tag holds an image without the
# revision label of <commit>, or if the registry cannot answer.
function tag_state {
  local ref=$1 commit=$2 out revisions
  if ! out=$($buildx imagetools inspect "$ref" --raw 2>&1); then
    if [[ $out == *"not found"* ]]; then
      echo absent
      return
    fi
    fail "registry error for $ref: $out"
  fi
  revisions=$($buildx imagetools inspect "$ref" --format '{{json .Image}}' |
    jq -r --arg l "$revision_label" '[.. | objects | select(has("config")) | .config.Labels[$l] // "none"] | unique | join(" ")')
  [ "$revisions" = "$commit" ] || fail "$ref exists with other contents (revision: ${revisions:-none}). Raise NEXT_VERSION."
  echo reuse
}

function push_tags {
  local tag=$1 target
  for target in "${@:2}"; do docker push "aztecprotocol/$target:$tag" || return 1; done
}

function push {
  local version=$1 arch=$2 commit target state missing=()
  commit=$(git rev-parse HEAD)
  aws sts get-caller-identity --region $aws_region --query Arn --output text |
    grep -q ":assumed-role/$publish_role/" || fail "not running as the publish instance role $publish_role."
  with_dockerhub_login true
  for target in "${targets[@]}"; do
    state=$(tag_state "aztecprotocol/$target:$version-$arch" "$commit") || exit 1
    [ "$state" = reuse ] || missing+=("$target")
  done
  if [ ${#missing[@]} -eq 0 ]; then
    echo "All $version-$arch tags exist with revision $commit."
    return
  fi
  build "$arch"
  for target in "${missing[@]}"; do
    docker tag "$(local_ref "$target" "$arch")" "aztecprotocol/$target:$version-$arch"
  done
  with_dockerhub_login push_tags "$version-$arch" "${missing[@]}"
}

cmd=${1:-}
case "$cmd" in
  build)
    [ $# -eq 2 ] && [[ $2 =~ ^(amd64|arm64)$ ]] || usage
    build "$2"
    ;;
  push)
    [ $# -eq 3 ] && build_image_version_valid "$2" && [[ $3 =~ ^(amd64|arm64)$ ]] || usage
    push "$2" "$3"
    ;;
  check)
    [ $# -eq 2 ] || usage
    check "$2"
    ;;
  *)
    usage
    ;;
esac
