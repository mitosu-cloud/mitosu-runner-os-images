#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
umask 077

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=scripts/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=scripts/lib/runtime-pack-pq.sh
source "$SCRIPT_DIR/lib/runtime-pack-pq.sh"

usage() {
  cat <<'EOF'
usage:
  runner-lock-proof.sh sign LOCK OCI_ARCHIVE PUBLIC_DER PRIVATE_PEM
  runner-lock-proof.sh verify LOCK

Sign checks both platform binaries against a schema 2 lock and prints a detached base64 proof.
Verify reads RUNNER_LOCK_PIN_B64, RUNNER_LOCK_PROOF_B64, APPROVAL_PIN_B64 and
PACK_PIN_B64. It writes only the exact authenticated lock bytes to stdout.
EOF
}

mode=${1:-}
case "$mode" in
  sign) [[ $# -eq 5 ]] || die 'expected a lock, archive, and both runner approval keys' ;;
  verify) [[ $# -eq 2 ]] || die 'expected an exact runner lock' ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

require_command openssl
require_command jq
require_command python3
staging=$(make_private_temp_dir runner-lock-proof)
trap 'rm -rf -- "$staging"' EXIT
snapshot="$staging/runner.json"
python3 - "$staging" "$@" <<'SNAPSHOT'
import os
from pathlib import Path
import stat
import sys

staging = Path(sys.argv[1])
mode, lock, *signing = sys.argv[2:]
inputs = [(lock, "runner.json", 4096, False)]
if mode == "sign":
    _, public, private = signing
    inputs.extend([(public, "runner.der", 2614, False), (private, "private.pem", 32768, True)])
for path, name, limit, secret in inputs:
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as stream:
            metadata = os.fstat(stream.fileno())
            if not stat.S_ISREG(metadata.st_mode):
                raise ValueError("expected a regular file")
            if secret and (metadata.st_uid != os.geteuid() or metadata.st_nlink != 1
                           or stat.S_IMODE(metadata.st_mode) not in (0o400, 0o600)):
                raise ValueError("signing key requires an owner-only file with one link")
            data = stream.read(limit + 1)
        if not 0 < len(data) <= limit:
            raise ValueError("input is empty or exceeds its size limit")
        (staging / name).write_bytes(data)
    except (OSError, ValueError) as error:
        sys.exit(f"{name}: {error}")
SNAPSHOT
validate_json_schema "$REPOSITORY_ROOT/schemas/runner-lock.schema.json" "$snapshot" >&2
jq -e '.status == "locked" and .repository == "ghcr.io/mitosu-cloud/mitosurunner"' "$snapshot" >/dev/null ||
  die 'expected a qualified runner lock'
jq -e '.schema_version == 2' "$snapshot" >/dev/null ||
  die 'runner lock approval requires schema 2 with SHA-512 for both binaries'
{
  printf 'mitosu-runner-image-lock-v1\0'
  cat -- "$snapshot"
} > "$staging/message"

decode_fixed_base64() {
  local value=$1 length=$2 destination=$3
  [[ ${#value} -eq $length ]] || die 'unexpected runner proof input size'
  printf '%s' "$value" | openssl base64 -A -d > "$destination"
  [[ $(openssl base64 -A -in "$destination") == "$value" ]] ||
    die 'expected canonical base64 for the runner proof'
}

public_key="$staging/runner.der"
if [[ $mode == sign ]]; then
  require_runtime_pack_pq_key "$public_key"
  python3 "$SCRIPT_DIR/verify-runner-images.py" verify-archive "$3" --runner-lock "$snapshot" >&2
  openssl pkeyutl -sign -rawin -inkey "$staging/private.pem" \
    -in "$staging/message" -out "$staging/signature"
else
  decode_fixed_base64 "${RUNNER_LOCK_PIN_B64:-}" 3488 "$public_key"
  decode_fixed_base64 "${APPROVAL_PIN_B64:-}" 3488 "$staging/approval.der"
  decode_fixed_base64 "${PACK_PIN_B64:-}" 3488 "$staging/pack.der"
  require_runtime_pack_pq_key "$public_key"
  require_runtime_pack_pq_key "$staging/approval.der"
  require_runtime_pack_pq_key "$staging/pack.der"
  if cmp -s -- "$public_key" "$staging/approval.der" || cmp -s -- "$public_key" "$staging/pack.der"; then
    die 'runner lock approval requires a distinct signing key'
  fi
  decode_fixed_base64 "${RUNNER_LOCK_PROOF_B64:-}" 6172 "$staging/signature"
fi
[[ $(wc -c < "$staging/signature") -eq 4627 ]] || die 'unexpected runner proof signature size'
openssl pkeyutl -verify -rawin -pubin -keyform DER -inkey "$public_key" \
  -sigfile "$staging/signature" -in "$staging/message" >/dev/null ||
  die 'ML-DSA-87 runner lock proof did not verify'

if [[ $mode == sign ]]; then
  openssl base64 -A -in "$staging/signature"
  printf '\n'
else
  cat -- "$snapshot"
fi
