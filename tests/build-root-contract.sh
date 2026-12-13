#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
umask 077

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPOSITORY_ROOT=$(cd -- "$TEST_DIR/.." && pwd -P)
COMMON_LIBRARY="$REPOSITORY_ROOT/scripts/lib/common.sh"

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

pass() {
  printf 'ok - %s\n' "$1"
}

probe_build_root() {
  local requested=$1

  MITOSU_BUILD_ROOT=$requested bash -c \
    'source "$1"; mitosu_build_root' _ "$COMMON_LIBRARY"
}

accepted=$(probe_build_root /tmp/mitosu-runner-os-images-contract)
temporary_root=$(cd -- /tmp && pwd -P)
[[ $accepted == "$temporary_root/mitosu-runner-os-images-contract" ]] ||
  fail 'a dedicated /tmp build root was not canonicalized'
pass 'build root accepts and canonicalizes a dedicated directory beneath /tmp'

if probe_build_root /tmp > /dev/null 2>&1; then
  fail 'the shared /tmp root was accepted as a build root'
fi
pass 'build root rejects the shared /tmp root'

if probe_build_root /var/tmp/mitosu-runner-os-images > /dev/null 2>&1; then
  fail 'a build root outside /tmp was accepted'
fi
pass 'build root rejects storage outside /tmp'

if probe_build_root "$REPOSITORY_ROOT/.cache/build" > /dev/null 2>&1; then
  fail 'a checkout-local build root was accepted'
fi
pass 'build root rejects checkout-local storage'

fixture=$(mktemp -d "$temporary_root/mitosu-build-root-contract.XXXXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
created=$(MITOSU_BUILD_ROOT="$fixture/private" bash -c \
  'source "$1"; make_private_temp_dir contract' _ "$COMMON_LIBRARY")
[[ $created == "$fixture/private/contract."* && -d $created ]] ||
  fail 'private staging was not created beneath its build root'
python3 - "$created" "$fixture/private" <<'PYTHON'
from pathlib import Path
import stat
import sys

for location in sys.argv[1:]:
    assert stat.S_IMODE(Path(location).stat().st_mode) == 0o700
PYTHON
pass 'private staging and its build root have owner-only access'

if MITOSU_BUILD_ROOT=/tmp bash -c '
  source "$1"
  mktemp() { printf "unexpected temporary directory\n"; }
  make_private_temp_dir contract
' _ "$COMMON_LIBRARY" > /dev/null 2>&1; then
  fail 'private staging tried to continue after rejecting the build root'
fi
pass 'private staging fails closed when build-root validation fails'
