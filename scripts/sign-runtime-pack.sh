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
usage: sign-runtime-pack.sh \
  --pack-dir DIRECTORY \
  --private-key ED25519-PEM \
  --source HTTPS-DIRECTORY-URL|ABSOLUTE-DIRECTORY --ml-dsa-87-private-key FILE

Protected signing can supply --approved-manifest-sha512 to bind both signatures
to the exact manifest reviewed by the independent release authority.
With --manifest-only, supply a directory containing manifest.json and the
approved SHA-512. Use this mode after qualifying the full archive separately.
Set MITOSU_RUNTIME_PACK_ED25519_PUBLIC_KEY_HEX to check the approved Ed25519 signer.

Writes manifest.sig, manifest.ml-dsa-87.sig, ed25519-public-key.hex, and release-handoff.json without
ever copying the private key into the runtime pack.
EOF
}

pack_dir=
private_key=
pq_private=
approved_manifest_sha512=
source_value=
manifest_only=false

while (($# > 0)); do
  case "$1" in
    --pack-dir)
      (($# >= 2)) || die '--pack-dir requires a value'
      pack_dir=$2
      shift 2
      ;;
    --private-key)
      (($# >= 2)) || die '--private-key requires a value'
      private_key=$2
      shift 2
      ;;
    --ml-dsa-87-private-key)
      [[ -n ${2:-} ]] || die '--ml-dsa-87-private-key requires a file'
      pq_private=$2
      shift 2
      ;;
    --approved-manifest-sha512)
      [[ ${2:-} =~ ^[a-f0-9]{128}$ ]] || die 'expected an approved SHA-512 manifest digest'
      approved_manifest_sha512=$2
      shift 2
      ;;
    --manifest-only)
      manifest_only=true
      shift
      ;;
    --source)
      (($# >= 2)) || die '--source requires a value'
      source_value=$2
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

require_command jq
require_command openssl
require_command python3
require_command realpath
require_command jsonschema

[[ -n $pack_dir ]] || die '--pack-dir is required'
[[ -n $private_key ]] || die '--private-key is required'
if [[ $manifest_only == true ]]; then
  [[ -n $approved_manifest_sha512 ]] || die 'manifest-only signing requires an approved manifest SHA-512'
  [[ $source_value == https://* ]] || die 'manifest-only signing requires an HTTPS release source'
fi
[[ -n $source_value ]] || die '--source is required'
pack_dir=$(realpath -e -- "$pack_dir")
[[ -d $pack_dir && ! -L $pack_dir ]] || die '--pack-dir must be a non-symlink directory'
[[ -n $pq_private ]] || die '--ml-dsa-87-private-key is required'
pq_public=${MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY:-}
[[ -n $pq_public ]] || die 'supply the approved ML-DSA-87 public key before signing'
expected_public_key=${MITOSU_RUNTIME_PACK_ED25519_PUBLIC_KEY_HEX:-}
[[ -z $expected_public_key || $expected_public_key =~ ^[a-f0-9]{64}$ ]] ||
  die 'approved Ed25519 public key must be 64 lowercase hexadecimal characters'
lock="${pack_dir}.signing-lock"
mkdir -- "$lock" || die 'another signer holds the runtime-pack lock'
trap 'rmdir -- "$lock"' EXIT
for output_name in manifest.sig manifest.ml-dsa-87.sig ed25519-public-key.hex release-handoff.json; do
  [[ ! -e $pack_dir/$output_name && ! -L $pack_dir/$output_name ]] || die "refusing to overwrite $pack_dir/$output_name"
done

staging=$(make_private_temp_dir runtime-pack-sign)
outputs_installed=false
cleanup() {
  rm -rf -- "$staging"
  if [[ $outputs_installed == true ]]; then
    rm -f -- \
      "$pack_dir/manifest.ml-dsa-87.sig" \
      "$pack_dir/manifest.sig" \
      "$pack_dir/ed25519-public-key.hex" \
      "$pack_dir/release-handoff.json"
  fi
  rmdir -- "$lock"
}
trap cleanup EXIT
case "$(realpath -e -- "$staging")" in
  "$pack_dir"/*) die 'signing workspace must be outside the runtime pack' ;;
esac

python3 - "$pack_dir" "$staging" "$private_key" "$pq_private" "$pq_public" <<'SNAPSHOT'
import os
from pathlib import Path
import stat
import sys

pack, staging, classical, post_quantum, approved = map(Path, sys.argv[1:])
for source, name, limit, secret in (
    (pack / "manifest.json", "manifest.json", 1024 * 1024, False),
    (classical, "ed25519-private.pem", 8192, True),
    (post_quantum, "ml-dsa-87-private.pem", 32768, True),
    (approved, "pq-public.der", 2614, False),
):
    try:
        if name != "manifest.json" and pack in source.resolve(strict=True).parents:
            raise ValueError("signing keys and trust roots must be outside the runtime pack")
        fd = os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as stream:
            metadata = os.fstat(stream.fileno())
            if not stat.S_ISREG(metadata.st_mode):
                raise ValueError("expected a regular file")
            if secret and (metadata.st_uid != os.geteuid() or metadata.st_nlink != 1
                           or stat.S_IMODE(metadata.st_mode) not in (0o400, 0o600)):
                raise ValueError("signing key requires an owner-only regular file with one link")
            data = stream.read(limit + 1)
        if not 0 < len(data) <= limit:
            raise ValueError(f"expected 1 to {limit} bytes")
        (staging / name).write_bytes(data)
    except (OSError, ValueError) as error:
        raise SystemExit(f"error: {name}: {error}") from error
SNAPSHOT

manifest="$staging/manifest.json"
private_key="$staging/ed25519-private.pem"
pq_private="$staging/ml-dsa-87-private.pem"
pq_public="$staging/pq-public.der"
require_runtime_pack_pq_key "$pq_public"
if [[ -n $approved_manifest_sha512 ]]; then
  actual_manifest_sha512=$(openssl dgst -sha512 -r "$manifest")
  [[ ${actual_manifest_sha512%% *} == "$approved_manifest_sha512" ]] ||
    die 'manifest does not match the approved SHA-512 digest'
fi
if [[ $manifest_only == true ]]; then
  validate_json_schema "$REPOSITORY_ROOT/schemas/runtime-pack.schema.json" "$manifest"
else
  "$SCRIPT_DIR/verify-runtime-pack-candidate.sh" --pack-dir "$pack_dir" \
    --manifest-snapshot "$manifest" >/dev/null
fi
manifest_unchanged() {
  [[ -f $pack_dir/manifest.json && ! -L $pack_dir/manifest.json ]] &&
    cmp -s -- "$manifest" "$pack_dir/manifest.json"
}
manifest_unchanged || die 'manifest changed before signing'
openssl pkey -in "$private_key" -check -noout >/dev/null
public_der="$staging/public.der"
signature_raw="$staging/signature.raw"
openssl pkey -in "$private_key" -pubout -outform DER -out "$public_der"
[[ $(wc -c <"$public_der") -eq 44 ]] || die 'signing key is not an Ed25519 key'
der_prefix=$(dd if="$public_der" bs=1 count=12 2>/dev/null | od -An -v -tx1 | tr -d '[:space:]')
[[ $der_prefix == 302a300506032b6570032100 ]] || die 'signing key is not an Ed25519 key'
public_key_hex=$(tail -c 32 "$public_der" | od -An -v -tx1 | tr -d '[:space:]')
[[ $public_key_hex =~ ^[a-f0-9]{64}$ ]] || die 'could not extract the Ed25519 public key'
[[ -z $expected_public_key || $public_key_hex == "$expected_public_key" ]] ||
  die 'Ed25519 signing key differs from the approved release key'
openssl pkey -in "$pq_private" -pubout -outform DER -out "$staging/pq.der"
cmp -s -- "$staging/pq.der" "$pq_public" ||
  die 'ML-DSA-87 signing key differs from the pinned release key'

openssl pkeyutl -sign -rawin \
  -inkey "$private_key" \
  -in "$manifest" \
  -out "$signature_raw"
[[ $(wc -c <"$signature_raw") -eq 64 ]] || die 'Ed25519 signature has the wrong size'
openssl pkeyutl -verify -rawin -pubin -keyform DER \
  -inkey "$public_der" \
  -sigfile "$signature_raw" \
  -in "$manifest" >/dev/null
signature_hex=$(od -An -v -tx1 "$signature_raw" | tr -d '[:space:]')
manifest_sha256=$(sha256_file "$manifest")
pack_id=$(jq -er '.pack_id' "$manifest")

if [[ $source_value == https://* ]]; then
  [[ $source_value == */ ]] || die 'HTTPS runtime-pack source must end with /'
  [[ $source_value != *\?* && $source_value != *\#* ]] || die 'HTTPS runtime-pack source cannot contain a query or fragment'
  authority=${source_value#https://}
  authority=${authority%%/*}
  [[ -n $authority && $authority != *@* ]] || die 'HTTPS runtime-pack source cannot contain credentials'
  source_json=$(jq -cn --arg base_url "$source_value" '{type: "https", base_url: $base_url}')
elif [[ $source_value == /* ]]; then
  source_directory=$(realpath -e -- "$source_value")
  [[ -d $source_directory && ! -L $source_directory ]] || die 'directory runtime-pack source must be a non-symlink directory'
  [[ $source_directory == "$pack_dir" ]] || die 'directory runtime-pack source must identify --pack-dir exactly'
  source_json=$(jq -cn --arg path "$source_directory" '{type: "directory", path: $path}')
else
  die '--source must be an HTTPS directory URL or absolute directory path'
fi

printf '%s\n' "$signature_hex" >"$staging/manifest.sig"
printf '%s\n' "$public_key_hex" >"$staging/ed25519-public-key.hex"
jq -S -n \
  --arg pack_id "$pack_id" \
  --argjson source "$source_json" \
  --arg manifest_sha256 "$manifest_sha256" \
  --arg public_key_hex "$public_key_hex" \
  '{
    schema_version: 1,
    pack_id: $pack_id,
    source: $source,
    manifest_sha256: $manifest_sha256,
    public_key_hex: $public_key_hex
  }' >"$staging/release-handoff.json"
validate_json_schema "$REPOSITORY_ROOT/schemas/release-handoff.schema.json" "$staging/release-handoff.json"

runtime_pack_pq_message "$manifest" >"$staging/pq.msg"
openssl pkeyutl -sign -rawin -inkey "$pq_private" -in "$staging/pq.msg" -out "$staging/manifest.ml-dsa-87.sig"

manifest_unchanged || die 'manifest changed during signing'
outputs_installed=true
install -m 0444 -- "$staging/manifest.ml-dsa-87.sig" "$pack_dir/manifest.ml-dsa-87.sig"
install -m 0444 -- "$staging/manifest.sig" "$pack_dir/manifest.sig"
install -m 0444 -- "$staging/ed25519-public-key.hex" "$pack_dir/ed25519-public-key.hex"
install -m 0444 -- "$staging/release-handoff.json" "$pack_dir/release-handoff.json"
if [[ $manifest_only == true ]]; then
  openssl pkeyutl -verify -rawin -pubin -keyform DER -inkey "$pq_public" \
    -in "$staging/pq.msg" -sigfile "$pack_dir/manifest.ml-dsa-87.sig" >/dev/null
else
  "$SCRIPT_DIR/verify-runtime-pack.sh" \
    --pack-dir "$pack_dir" \
    --public-key "$public_key_hex" --ml-dsa-87-public-key "$pq_public" >/dev/null
fi
outputs_installed=false
rm -rf -- "$staging"
rmdir -- "$lock"
trap - EXIT
cat "$pack_dir/release-handoff.json"
