#!/usr/bin/env bash
# Usage: build-images/bootstrap.sh check <base commit>
#   check: fails if a version record is invalid, a published record changed relative to <base commit>,
#          NEXT_VERSION is invalid or lower than the highest record, or src/ changed relative to
#          <base commit> while NEXT_VERSION is not above every record.
set -euo pipefail
cd "$(dirname "$0")"
source ./source_record

function usage {
  echo "Usage: $0 check <base commit>" >&2
  exit 1
}

function fail {
  echo "check: $*" >&2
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

case "${1:-}" in
  check)
    [ $# -eq 2 ] || usage
    check "$2"
    ;;
  *)
    usage
    ;;
esac
