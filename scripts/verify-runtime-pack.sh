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
usage: verify-runtime-pack.sh --pack-dir DIRECTORY [--public-key LOWERCASE-HEX] [--ml-dsa-87-public-key DER-FILE]

Supply the approved ML-DSA-87 DER key with the option or MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY.
The Ed25519 pin defaults to MITOSU_RUNTIME_PACK_ED25519_PUBLIC_KEY_HEX or the reviewed release key.
EOF
}

pack_dir=
public_key_hex=${MITOSU_RUNTIME_PACK_ED25519_PUBLIC_KEY_HEX:-}
pq_public=${MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY:-}

while (($# > 0)); do
  case "$1" in
    --pack-dir)
      (($# >= 2)) || die '--pack-dir requires a value'
      pack_dir=$2
      shift 2
      ;;
    --ml-dsa-87-public-key)
      [[ -n ${2:-} ]] || die '--ml-dsa-87-public-key requires a file'
      pq_public=$2
      shift 2
      ;;
    --public-key)
      [[ -n ${2:-} ]] || die '--public-key requires a value'
      public_key_hex=$2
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
require_command realpath
require_command jsonschema

[[ -n $pack_dir ]] || die '--pack-dir is required'
pack_dir=$(realpath -e -- "$pack_dir")
[[ -d $pack_dir && ! -L $pack_dir ]] || die '--pack-dir must be a non-symlink directory'
for control_file in manifest.json manifest.sig; do
  [[ -f $pack_dir/$control_file && ! -L $pack_dir/$control_file ]] ||
    die "$control_file is missing or unsafe"
done
if [[ -z $public_key_hex ]]; then
  public_key_hex=$(<"$REPOSITORY_ROOT/release/runtime-pack-ed25519-public-key.hex")
fi
if [[ -e $pack_dir/ed25519-public-key.hex || -L $pack_dir/ed25519-public-key.hex ]]; then
  [[ -f $pack_dir/ed25519-public-key.hex && ! -L $pack_dir/ed25519-public-key.hex ]] ||
    die 'ed25519-public-key.hex is unsafe'
  [[ $(<"$pack_dir/ed25519-public-key.hex") == "$public_key_hex" ]] ||
    die 'bundled Ed25519 key differs from the approved key'
fi
[[ $public_key_hex =~ ^[a-f0-9]{64}$ ]] || die 'Ed25519 public key must be 64 lowercase hexadecimal characters'

"$SCRIPT_DIR/verify-runtime-pack-candidate.sh" --pack-dir "$pack_dir" --signed >/dev/null
signature_hex=$(<"$pack_dir/manifest.sig")
[[ $signature_hex =~ ^[a-f0-9]{128}$ ]] || die 'manifest signature must be 128 lowercase hexadecimal characters'

staging=$(make_private_temp_dir runtime-pack-verify)
trap 'rm -rf -- "$staging"' EXIT

hex_to_binary() {
  local value=$1
  local offset

  (( ${#value} % 2 == 0 )) || die 'hexadecimal input has an odd length'
  for ((offset = 0; offset < ${#value}; offset += 2)); do
    printf '%b' "\\x${value:offset:2}"
  done
}

public_der="$staging/public.der"
signature_raw="$staging/signature.raw"
hex_to_binary "302a300506032b6570032100$public_key_hex" >"$public_der"
hex_to_binary "$signature_hex" >"$signature_raw"
openssl pkeyutl -verify -rawin -pubin -keyform DER \
  -inkey "$public_der" \
  -sigfile "$signature_raw" \
  -in "$pack_dir/manifest.json" >/dev/null || die 'manifest Ed25519 signature is invalid'

pq_signature="$pack_dir/manifest.ml-dsa-87.sig"
[[ -n $pq_public ]] || die 'dual-signed pack requires an independently supplied ML-DSA-87 public key'
require_runtime_pack_pq_key "$pq_public"
case "$(realpath -e -- "$pq_public")" in "$pack_dir"/*) die 'ML-DSA-87 trust root must be outside the pack' ;; esac
[[ -f $pq_signature && ! -L $pq_signature && $(wc -c <"$pq_signature") -eq 4627 ]] ||
  die 'missing or invalid ML-DSA-87 signature'
runtime_pack_pq_message "$pack_dir/manifest.json" >"$staging/pq.msg"
openssl pkeyutl -verify -rawin -pubin -keyform DER -inkey "$pq_public" -sigfile "$pq_signature" -in "$staging/pq.msg" >/dev/null ||
  die 'manifest ML-DSA-87 signature is invalid'

manifest_sha256=$(sha256_file "$pack_dir/manifest.json")
pack_id=$(jq -er '.pack_id' "$pack_dir/manifest.json")
if [[ -e $pack_dir/release-handoff.json ]]; then
  [[ -f $pack_dir/release-handoff.json && ! -L $pack_dir/release-handoff.json ]] || die 'release-handoff.json is unsafe'
  validate_json_schema "$REPOSITORY_ROOT/schemas/release-handoff.schema.json" "$pack_dir/release-handoff.json"
  [[ $(jq -er '.pack_id' "$pack_dir/release-handoff.json") == "$pack_id" ]] || die 'release handoff pack ID mismatch'
  [[ $(jq -er '.manifest_sha256' "$pack_dir/release-handoff.json") == "$manifest_sha256" ]] || die 'release handoff manifest SHA-256 mismatch'
  [[ $(jq -er '.public_key_hex' "$pack_dir/release-handoff.json") == "$public_key_hex" ]] || die 'release handoff public key mismatch'
fi

jq -S -n \
  --arg pack_id "$pack_id" \
  --arg manifest_sha256 "$manifest_sha256" \
  --arg public_key_hex "$public_key_hex" \
  '{
    status: "verified",
    pack_id: $pack_id,
    manifest_sha256: $manifest_sha256,
    public_key_hex: $public_key_hex
  }'
