#!/usr/bin/env bash
# Usage: build-images/bootstrap.sh check <base commit>
#   check: fails if a version record is invalid, a published record changed relative to <base commit>,
#          NEXT_VERSION is invalid or lower than the highest record, or src/ changed relative to
#          <base commit> while NEXT_VERSION is not above every record.
#        build-images/bootstrap.sh build <arch>
#   build: builds build, devbox and sysbox from src/ for <arch> with the local Docker daemon, labelled with
#          the ci3 commit. Needs no credentials and pushes nothing. The instance metadata service is blocked
#          from the build's networks first, and a probe step proves it.
set -euo pipefail
cd "$(dirname "$0")"
source ./source_record

revision_label=org.opencontainers.image.revision

targets=(build devbox sysbox)
metadata_ip=169.254.169.254

function usage {
  echo "Usage: $0 check <base commit> | build <arch>" >&2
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

cmd=${1:-}
case "$cmd" in
  build)
    [ $# -eq 2 ] && [[ $2 =~ ^(amd64|arm64)$ ]] || usage
    build "$2"
    ;;
  check)
    [ $# -eq 2 ] || usage
    check "$2"
    ;;
  *)
    usage
    ;;
esac
