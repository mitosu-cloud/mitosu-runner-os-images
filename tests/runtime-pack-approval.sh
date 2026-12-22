#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
umask 077

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=scripts/lib/common.sh
source "$TEST_DIR/../scripts/lib/common.sh"

staging=$(make_private_temp_dir runtime-pack-approval-test)
trap 'rm -rf -- "$staging"' EXIT
tool="$REPOSITORY_ROOT/scripts/runtime-pack-approval.sh"

for key in approval pack; do
  openssl genpkey -algorithm ML-DSA-87 -out "$staging/$key.pem"
  openssl pkey -in "$staging/$key.pem" -outform DER -pubout -out "$staging/$key.der"
done

digest() {
  printf '%0*d' "$2" 0 | tr 0 "$1"
}

source_sha=$(digest a 40)
tag=runtime-pack-test
sha256=$(digest b 64)
sha512=$(digest c 128)
printf '{"pack_id":"test"}\n' > "$staging/manifest.json"
args=("$source_sha" "$tag" 1234 "$sha256" "$sha512" "$staging/manifest.json")
APPROVAL_B64=$("$tool" sign "${args[@]}" "$staging/approval.der" "$staging/approval.pem")
APPROVAL_PIN_B64=$(openssl base64 -A -in "$staging/approval.der")
PACK_PIN_B64=$(openssl base64 -A -in "$staging/pack.der")
export APPROVAL_B64 APPROVAL_PIN_B64 PACK_PIN_B64

"$tool" verify "${args[@]}"
printf 'ok - accepted independent ML-DSA-87 approval\n'

approved=$(openssl dgst -sha512 -r "$staging/manifest.json")
[[ $("$tool" verify "${args[@]}" --print-manifest-sha512) == "${approved%% *}" ]] ||
  die 'approval did not return the actual verified manifest digest'
printf 'ok - approval reports the verified manifest SHA-512\n'

reject() {
  local name=$1
  shift
  if "$@" > "$staging/rejection.log" 2>&1; then
    die "unexpected approval: $name"
  fi
  printf 'ok - rejected %s\n' "$name"
}
reject 'changed source revision' "$tool" verify "$(digest f 40)" "${args[@]:1}"
reject 'changed release tag' "$tool" verify "$source_sha" runtime-pack-other "${args[@]:2}"
reject 'changed staging run' "$tool" verify "$source_sha" "$tag" 1235 "${args[@]:3}"
reject 'changed archive SHA-256' "$tool" verify "${args[@]:0:3}" "$(digest d 64)" "${args[@]:4}"
reject 'changed archive SHA-512' "$tool" verify "${args[@]:0:4}" "$(digest d 128)" "${args[5]}"
cp -- "$staging/manifest.json" "$staging/modified.json"
printf ' ' >> "$staging/modified.json"
reject 'changed manifest bytes' "$tool" verify "${args[@]:0:5}" "$staging/modified.json"
reject 'missing proof' env APPROVAL_B64= "$tool" verify "${args[@]}"
reject 'shared signing key' env PACK_PIN_B64="$APPROVAL_PIN_B64" "$tool" verify "${args[@]}"
reject 'wrong approval private key' "$tool" sign "${args[@]}" "$staging/approval.der" "$staging/pack.pem"
other_proof=$("$tool" sign "${args[@]}" "$staging/pack.der" "$staging/pack.pem")
reject 'proof from the pack signer' env APPROVAL_B64="$other_proof" "$tool" verify "${args[@]}"
