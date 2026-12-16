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
#        build-images/bootstrap.sh deploy
#   deploy: from a clean checkout of a commit on origin/main, publishes NEXT_VERSION: pushes both
#          architectures from publish leases, checks the images, makes the multi-arch tags, bakes both AMIs,
#          then writes the version record to versions/<version> and prints it. The version is published
#          when a ci3 PR adds that file. Runs on Linux with the deploy role's credentials.
#
# The Docker Hub secret is a JSON object {"username": ..., "token": ...}. The token reaches docker login
# only through a pipe, never an argument or a variable.
set -euo pipefail
cd "$(dirname "$0")"
source ./source_record

aws_region=us-east-2
dockerhub_secret=ci3/build-images/dockerhub-token
publish_profile=ci3-build-images-publish-profile
publish_role=ci3-build-images-publish-role
publish_sg_name=ci-build-images-publish-sg
bake_profile=ci3-build-images-bake-profile
bake_sg_name=ci-build-images-bake-sg
revision_label=org.opencontainers.image.revision
# Longer than a measured publish build, in minutes.
publish_shutdown_minutes=240
ci3_repository=aztec-labs-eng/ci3
# Pinned by digest, so Docker checks the content when it pulls.
buildx_image=docker/buildx-bin:0.39.1@sha256:65035f720fc63f266620394a62edcde2318b3611ceb50b77af984578d011a0d6
buildx="docker buildx"

targets=(build devbox sysbox)
metadata_ip=169.254.169.254

function usage {
  echo "Usage: $0 check <base commit> | build <arch> | push <version> <arch> | deploy" >&2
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

# Copies the pinned buildx out of its image. The image holds the binary for the daemon's platform, which
# is this machine's platform only on Linux.
function install_buildx {
  local dir=$1 container
  [ "$(uname -s)" = Linux ] || fail "deploy runs on Linux."
  container=$(docker create "$buildx_image" /buildx)
  docker cp "$container:/buildx" "$dir/docker-buildx"
  docker rm "$container" >/dev/null
  buildx=$dir/docker-buildx
}

# actions/checkout leaves a token in the checkout's .git/config, so the probe runs elsewhere with no git config.
function probe_anonymous_clone {
  local dir
  dir=$(mktemp -d)
  (cd "$dir" && env -i PATH="$PATH" HOME="$dir" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 \
    git ls-remote "https://github.com/$ci3_repository.git" HEAD >/dev/null) || fail "$ci3_repository is not readable without credentials."
  rm -rf "$dir"
}

function preflight {
  local f state target tag
  [ -z "$(git status --porcelain)" ] || fail "the checkout is not clean."
  git fetch -q origin main
  commit=$(git rev-parse HEAD)
  git merge-base --is-ancestor "$commit" origin/main || fail "$commit is not on origin/main."
  version=$(git show "$commit:build-images/NEXT_VERSION")
  build_image_version_valid "$version" || fail "NEXT_VERSION '$version' is not <major>.<minor>."
  for f in $(git ls-tree --name-only origin/main versions/); do
    build_image_version_gt "$version" "${f##*/}" || fail "version $version is not higher than published version ${f##*/}."
  done
  probe_anonymous_clone
  install_buildx "$tools"
  for target in "${targets[@]}"; do
    for tag in "$version" "$version-amd64" "$version-arm64"; do
      state=$(tag_state "aztecprotocol/$target:$tag" "$commit") || exit 1
    done
  done
}

# Call only as a background job: it replaces its process with bootstrap_ec2. bootstrap_ec2 ends its
# instance only when it is signalled itself, so the job that for_both_arches signals must be that process.
function lease_push {
  local arch=$1 aws_env
  if [ -n "${AWS_PROFILE:-}" ]; then
    aws_env=(AWS_PROFILE="$AWS_PROFILE" AWS_CONFIG_FILE="${AWS_CONFIG_FILE:-$HOME/.aws/config}")
  else
    aws_env=(AWS_ACCESS_KEY_ID="$AWS_ACCESS_KEY_ID" AWS_SECRET_ACCESS_KEY="$AWS_SECRET_ACCESS_KEY" AWS_SESSION_TOKEN="$AWS_SESSION_TOKEN")
  fi
  cd ..
  exec env -i PATH="$PATH" HOME="$HOME" GITHUB_REPOSITORY="$ci3_repository" "${aws_env[@]}" \
    ${GITHUB_ACTIONS:+GITHUB_ACTIONS="$GITHUB_ACTIONS"} \
    ARCH="$arch" INSTANCE_POSTFIX="build-images-$version" JOB_ID="build-images-$arch" \
    CI3_INSTANCE_PROFILE_NAME=$publish_profile CI3_SECURITY_GROUP_ID=$publish_sg AWS_SHUTDOWN_TIME=$publish_shutdown_minutes \
    ./bootstrap_ec2 "build-images/bootstrap.sh push $version $arch"
}

# Runs "<function> <arch>" for both architectures in parallel. Fails if either fails. A signal to this
# script is passed to both jobs as SIGTERM, because a background job ignores Ctrl-C, and the script then
# waits for them to clean up.
function for_both_arches {
  local amd64 arm64 code=0
  trap 'trap "" INT TERM; kill -TERM $(jobs -p) 2>/dev/null || true; wait; exit 143' INT TERM
  "$1" amd64 & amd64=$!
  "$1" arm64 & arm64=$!
  wait $amd64 || code=1
  wait $arm64 || code=1
  trap - INT TERM
  return $code
}

# Prints the digest of <target>:<version>-<arch> after checking that it holds exactly one runnable image,
# for linux/<arch>, with the revision label of this commit.
function arch_digest {
  local ref=aztecprotocol/$1:$version-$2 digest images
  digest=$($buildx imagetools inspect "$ref" --format '{{json .Manifest}}' | jq -r .digest)
  images=$($buildx imagetools inspect "$ref@$digest" --format '{{json .Image}}' |
    jq -r --arg l "$revision_label" '[.. | objects | select(has("config") and has("architecture")) |
      "\(.os)/\(.architecture) \(.config.Labels[$l] // "none")"] | join(", ")')
  [ "$images" = "linux/$2 $commit" ] || fail "$ref@$digest holds '$images', not one linux/$2 image of revision $commit."
  echo "$digest"
}

# Makes <target>:<version> from the two per-architecture digests.
function create_index {
  $buildx imagetools create -t "aztecprotocol/$1:$version" \
    "aztecprotocol/$1@${digests[$1-amd64]}" "aztecprotocol/$1@${digests[$1-arm64]}"
}

# Prints the digests of the manifests that <repository>@<digest> adds to a multi-arch index: the entries of
# an index, or the image itself.
function index_entries {
  $buildx imagetools inspect "$1" --raw |
    jq -r --arg self "${1#*@}" 'if .manifests then .manifests[].digest else $self end'
}

# Prints the digest of <target>:<version> after checking that its index holds exactly the manifests of the
# two per-architecture digests: one runnable image for linux/amd64, one for linux/arm64, and nothing else.
function index_digest {
  local repo=aztecprotocol/$1 digest raw have want platforms
  digest=$($buildx imagetools inspect "$repo:$version" --format '{{json .Manifest}}' | jq -r .digest)
  raw=$($buildx imagetools inspect "$repo@$digest" --raw)
  have=$(jq -r '.manifests[]?.digest' <<<"$raw" | sort)
  want=$({ index_entries "$repo@${digests[$1-amd64]}"; index_entries "$repo@${digests[$1-arm64]}"; } | sort)
  platforms=$(jq -r '[.manifests[]?.platform | select(.os != "unknown") | "\(.os)/\(.architecture)"] | sort | join(" ")' <<<"$raw")
  [ -n "$want" ] && [ "$have" = "$want" ] && [ "$platforms" = "linux/amd64 linux/arm64" ] ||
    fail "$repo:$version@$digest does not hold exactly the manifests of ${digests[$1-amd64]} and ${digests[$1-arm64]}."
  echo "$digest"
}

# Call only as a background job, like lease_push. ami_update.sh ends its instance when it exits.
function bake_ami {
  exec env ARCH="$1" CI3_INSTANCE_PROFILE_NAME=$bake_profile CI3_SECURITY_GROUP_ID=$bake_sg \
    ../aws/ami_update.sh "$version" "aztecprotocol/build:$version@${digests[build]}" \
    "aztecprotocol/devbox:$version@${digests[devbox]}" >"$tools/ami-$1"
}

# Writes versions/<version> from the three index digests and the two AMI ids, and prints it. The record
# reaches the checkout only when it is complete and valid.
function write_record {
  local target file=$tools/$version
  for target in "${targets[@]}"; do
    echo "${target^^}_IMAGE=aztecprotocol/$target:$version@${digests[$target]}"
  done >"$file"
  echo "AMI_AMD64=$(<"$tools/ami-amd64")" >>"$file"
  echo "AMI_ARM64=$(<"$tools/ami-arm64")" >>"$file"
  build_image_record_check "$file" || exit 1
  cp "$file" "versions/$version"
  cat "versions/$version"
}

# Prints the id of the security group <name>. A launch needs the id, and only the name is known before
# the group is made. Stops unless exactly one group has the name.
function security_group_id {
  local ids
  ids=$(aws ec2 describe-security-groups --region $aws_region --filters "Name=group-name,Values=$1" \
    --query 'SecurityGroups[].GroupId' --output text) || fail "cannot read security group $1."
  [[ $ids =~ ^sg-[0-9a-f]+$ ]] || fail "security group $1: expected one, found '$ids'."
  echo "$ids"
}

function deploy {
  local target arch state
  declare -gA digests
  publish_sg=$(security_group_id "$publish_sg_name") || exit 1
  bake_sg=$(security_group_id "$bake_sg_name") || exit 1
  tools=$(mktemp -d)
  trap 'rm -rf "$tools"' EXIT
  preflight
  for_both_arches lease_push
  for target in "${targets[@]}"; do
    for arch in amd64 arm64; do
      digests[$target-$arch]=$(arch_digest "$target" "$arch") || exit 1
    done
  done
  for target in "${targets[@]}"; do
    state=$(tag_state "aztecprotocol/$target:$version" "$commit") || exit 1
    [ "$state" = reuse ] || with_dockerhub_login create_index "$target"
    digests[$target]=$(index_digest "$target") || exit 1
  done
  for_both_arches bake_ami
  write_record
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
  deploy)
    [ $# -eq 1 ] || usage
    deploy
    ;;
  check)
    [ $# -eq 2 ] || usage
    check "$2"
    ;;
  *)
    usage
    ;;
esac
