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
  runtime-pack-approval.sh sign SOURCE_SHA TAG RUN_ID ARCHIVE_SHA256 ARCHIVE_SHA512 MANIFEST APPROVAL_PUBLIC_DER APPROVAL_PRIVATE_PEM
  runtime-pack-approval.sh verify SOURCE_SHA TAG RUN_ID ARCHIVE_SHA256 ARCHIVE_SHA512 MANIFEST [--print-manifest-sha512]

Sign prints a detached base64 approval. Verify reads APPROVAL_B64, APPROVAL_PIN_B64
and PACK_PIN_B64 from the environment. The two public pins must be different.
EOF
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
  usage
  exit 0
fi
case "${1:-}" in
  sign) [[ $# -eq 9 ]] || die 'expected the reviewed release inputs and both approval keys' ;;
  verify)
    [[ $# -eq 7 || ( $# -eq 8 && ${8:-} == --print-manifest-sha512 ) ]] ||
      die 'expected the reviewed release inputs'
    ;;
  *) usage >&2; exit 2 ;;
esac

mode=$1
source_sha=$2
tag=$3
run_id=$4
archive_sha256=$5
archive_sha512=$6
manifest=$7

[[ $source_sha =~ ^[a-f0-9]{40}$ ]] || die 'expected a full source revision'
[[ $tag =~ ^runtime-pack-[a-z0-9][a-z0-9._-]{0,114}$ ]] || die 'expected an immutable runtime pack tag'
[[ $run_id =~ ^[1-9][0-9]{0,19}$ ]] || die 'expected an exact staging run ID'
[[ $archive_sha256 =~ ^[a-f0-9]{64}$ ]] || die 'expected a SHA-256 archive digest'
[[ $archive_sha512 =~ ^[a-f0-9]{128}$ ]] || die 'expected a SHA-512 archive digest'
[[ -f $manifest && ! -L $manifest ]] || die 'expected a regular manifest file'
manifest=$(realpath -e -- "$manifest")

require_command openssl
staging=$(make_private_temp_dir runtime-pack-approval)
trap 'rm -rf -- "$staging"' EXIT
manifest_sha512=$(openssl dgst -sha512 -r "$manifest")
manifest_sha512=${manifest_sha512%% *}
[[ $manifest_sha512 =~ ^[a-f0-9]{128}$ ]] || die 'could not digest the manifest'

{
  printf 'mitosu-runtime-pack-release-approval-v1\0'
  printf 'repository=mitosu-cloud/mitosu-runner-os-images\n'
  printf 'source_sha=%s\nrelease_tag=%s\nstaging_run_id=%s\n' "$source_sha" "$tag" "$run_id"
  printf 'archive_sha256=%s\narchive_sha512=%s\nmanifest_sha512=%s\n' \
    "$archive_sha256" "$archive_sha512" "$manifest_sha512"
} > "$staging/message"

decode_base64() {
  local value=$1 destination=$2 encoded
  printf '%s' "$value" | openssl base64 -A -d > "$destination" ||
    die 'could not decode release approval input'
  encoded=$(openssl base64 -A -in "$destination")
  [[ $encoded == "$value" ]] || die 'expected canonical base64 for release approval'
}

if [[ $mode == sign ]]; then
  public_key=$8
  private_key=$9
  require_runtime_pack_pq_key "$public_key"
  openssl pkeyutl -sign -rawin -inkey "$private_key" \
    -in "$staging/message" -out "$staging/signature"
else
  approval=${APPROVAL_B64:-}
  approval_pin=${APPROVAL_PIN_B64:-}
  pack_pin=${PACK_PIN_B64:-}
  [[ ${#approval} -eq 6172 ]] || die 'expected an ML-DSA-87 release approval'
  [[ ${#approval_pin} -eq 3488 && ${#pack_pin} -eq 3488 ]] ||
    die 'expected independently provisioned approval and pack public pins'
  public_key="$staging/approval.der"
  decode_base64 "$approval_pin" "$public_key"
  decode_base64 "$pack_pin" "$staging/pack.der"
  require_runtime_pack_pq_key "$public_key"
  require_runtime_pack_pq_key "$staging/pack.der"
  if cmp -s -- "$public_key" "$staging/pack.der"; then
    die 'release approval and pack signing must use different keys'
  fi
  decode_base64 "$approval" "$staging/signature"
fi
[[ $(wc -c < "$staging/signature") -eq 4627 ]] || die 'unexpected release approval signature size'
openssl pkeyutl -verify -rawin -pubin -keyform DER -inkey "$public_key" \
  -sigfile "$staging/signature" -in "$staging/message" >/dev/null ||
  die 'ML-DSA-87 release approval did not verify'

if [[ $mode == sign ]]; then
  openssl base64 -A -in "$staging/signature"
  printf '\n'
fi
if [[ $mode == verify && ${8:-} == --print-manifest-sha512 ]]; then
  printf '%s\n' "$manifest_sha512"
fi
