#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
umask 077

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPOSITORY_ROOT=$(cd -- "$TEST_DIR/.." && pwd -P)
# shellcheck source=scripts/lib/common.sh
source "$REPOSITORY_ROOT/scripts/lib/common.sh"

require_command jq
require_command openssl
staging=$(make_private_temp_dir runtime-pack-contract)
trap 'rm -rf -- "$staging"' EXIT

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

pass() {
  printf 'ok - %s\n' "$1"
}

printf 'fixture kernel bytes\n' >"$staging/vmlinux"
printf '#!/bin/sh\nprintf "mitosurunner fixture\\n"\n' >"$staging/mitosurunner"
chmod 0755 -- "$staging/mitosurunner"
openssl genpkey -algorithm ED25519 -out "$staging/signing-key.pem" 2>/dev/null
openssl pkey -in "$staging/signing-key.pem" -pubout -outform DER -out "$staging/ed.der"
MITOSU_RUNTIME_PACK_ED25519_PUBLIC_KEY_HEX=$(tail -c 32 "$staging/ed.der" | od -An -v -tx1 | tr -d '[:space:]')
export MITOSU_RUNTIME_PACK_ED25519_PUBLIC_KEY_HEX
chmod 0600 -- "$staging/signing-key.pem"

pack="$staging/apple-container-test-pack"
initfs="ghcr.io/apple/containerization/vminit@sha256:$(printf '1%.0s' {1..64})"
tool_image="ghcr.io/mitosu-cloud/runner-os-test@sha256:$(printf '2%.0s' {1..64})"
"$REPOSITORY_ROOT/scripts/generate-runtime-pack.sh" \
  --output "$pack" \
  --pack-id apple-container-test-aarch64 \
  --kernel "$staging/vmlinux" \
  --runner "$staging/mitosurunner" \
  --initfs "$initfs" \
  --tool-image "$tool_image" >/dev/null
pq_pack="$staging/dual-pack"
cp -a -- "$pack" "$pq_pack"
openssl genpkey -algorithm ML-DSA-87 -out "$staging/pq.pem"
openssl pkey -in "$staging/pq.pem" -pubout -outform DER -out "$staging/pq.der"
openssl genpkey -algorithm ML-DSA-87 -out "$staging/other.pem"
openssl pkey -in "$staging/other.pem" -pubout -outform DER -out "$staging/other.der"
mkdir "$staging/signing-check-bin"
cat >"$staging/signing-check-bin/openssl" <<'SH'
#!/bin/sh
if [ "$1" = pkeyutl ] && [ "${2:-}" = -sign ]; then
  touch "$SIGNING_ATTEMPT"
  exit 91
fi
exec "$REAL_OPENSSL" "$@"
SH
chmod 0700 "$staging/signing-check-bin/openssl"
sign_dual=("$REPOSITORY_ROOT/scripts/sign-runtime-pack.sh" --pack-dir "$pq_pack"
  --private-key "$staging/signing-key.pem" --ml-dsa-87-private-key "$staging/pq.pem" --source "$pq_pack")
real_openssl=$(command -v openssl)
check_signing_attempt() {
  local marker=$1
  shift
  REAL_OPENSSL="$real_openssl" SIGNING_ATTEMPT="$marker" PATH="$staging/signing-check-bin:$PATH" "$@"
}

signing_attempt="$staging/signing-attempt"
if MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY="$staging/other.der" \
  check_signing_attempt "$signing_attempt" "${sign_dual[@]}" >"$staging/wrong-signing-key.log" 2>&1; then
  fail 'signer accepted a different ML-DSA-87 private key'
fi
grep -Fq 'ML-DSA-87 signing key differs from the pinned release key' "$staging/wrong-signing-key.log" || \
  fail 'signer refused the ML-DSA-87 key for an unrelated reason'
if MITOSU_RUNTIME_PACK_ED25519_PUBLIC_KEY_HEX="$(printf '%064d' 0)" \
  MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY="$staging/pq.der" \
  check_signing_attempt "$signing_attempt" "${sign_dual[@]}" >"$staging/wrong-signing-key.log" 2>&1; then
  fail 'signer accepted a different Ed25519 private key'
fi
grep -Fq 'Ed25519 signing key differs from the approved release key' "$staging/wrong-signing-key.log" || \
  fail 'signer refused the Ed25519 key for an unrelated reason'
[[ ! -e $signing_attempt ]] || fail 'a signature was attempted before verifying both key pins'
[[ ! -e $pq_pack/manifest.sig && ! -e $pq_pack/manifest.ml-dsa-87.sig && ! -e $pq_pack.signing-lock ]] ||
  fail 'failed signing attempt left partial output or a lock'
pass 'both signing pins are verified before either signature is attempted'

chmod 0644 "$staging/pq.pem"
if MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY="$staging/pq.der" \
  "${sign_dual[@]}" >"$staging/wrong-signing-key.log" 2>&1; then
  fail 'signer accepted an exposed private key'
fi
grep -Fq 'signing key requires an owner-only regular file with one link' "$staging/wrong-signing-key.log" ||
  fail 'signer refused the exposed key for an unrelated reason'
chmod 0600 "$staging/pq.pem"
ln "$staging/pq.pem" "$staging/hard-linked.pem"
if MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY="$staging/pq.der" \
  "${sign_dual[@]}" >"$staging/wrong-signing-key.log" 2>&1; then
  fail 'signer accepted a multiply linked private key'
fi
grep -Fq 'signing key requires an owner-only regular file with one link' "$staging/wrong-signing-key.log" ||
  fail 'signer refused the hard-linked key for an unrelated reason'
rm "$staging/hard-linked.pem"
ln -s "$staging/pq.pem" "$staging/alias.pem"
if MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY="$staging/pq.der" \
  "$REPOSITORY_ROOT/scripts/sign-runtime-pack.sh" --pack-dir "$pq_pack" \
  --private-key "$staging/signing-key.pem" --ml-dsa-87-private-key "$staging/alias.pem" --source "$pq_pack" \
  >"$staging/wrong-signing-key.log" 2>&1; then
  fail 'signer followed a private key symlink'
fi
grep -Fq 'error: ml-dsa-87-private.pem:' "$staging/wrong-signing-key.log" ||
  fail 'signer refused the linked key for an unrelated reason'
[[ ! -e $pq_pack/manifest.sig && ! -e $pq_pack/manifest.ml-dsa-87.sig && ! -e $pq_pack.signing-lock ]] ||
  fail 'failed custody check left signatures or a lock'
pass 'signing refuses exposed and linked keys before producing any outputs'

cp "$pq_pack/manifest.json" "$staging/manifest-snapshot.json"
"$REPOSITORY_ROOT/scripts/verify-runtime-pack-candidate.sh" --pack-dir "$pq_pack" \
  --manifest-snapshot "$staging/manifest-snapshot.json" >/dev/null
jq '.artifacts[0].size += 1' "$pq_pack/manifest.json" >"$staging/wrong-manifest-snapshot.json"
if "$REPOSITORY_ROOT/scripts/verify-runtime-pack-candidate.sh" --pack-dir "$pq_pack" \
  --manifest-snapshot "$staging/wrong-manifest-snapshot.json" >"$staging/unsigned-snapshot.log" 2>&1; then
  fail 'unsigned candidate validator used the live manifest instead of its snapshot'
fi
grep -Fq 'artifact size mismatch' "$staging/unsigned-snapshot.log" ||
  fail 'unsigned candidate validator did not check the snapshot inventory'
pass 'unsigned candidate verification uses the supplied manifest snapshot for the inventory checks'

ambiguous_pack="$staging/ambiguous-pack"
cp -a -- "$pq_pack" "$ambiguous_pack"
python3 - "$pq_pack/manifest.json" "$staging" <<'PYTHON'
from pathlib import Path
import re
import sys

source = Path(sys.argv[1]).read_text()
destination = Path(sys.argv[2])
duplicate = re.sub(r'"(target_arch)"\s*:\s*("[^"]+")', r'"\1": \2, "\1": \2', source, count=1)
nested = re.sub(r'"(executable)"\s*:\s*(true|false)', r'"\1": \2, "\1": \2', source, count=1)
fraction = re.sub(r'"schema_version"\s*:\s*([0-9]+)', r'"schema_version": \1.0', source, count=1)
assert source != duplicate and source != nested and source != fraction
(destination / "duplicate.json").write_text(duplicate)
(destination / "nested.json").write_text(nested)
(destination / "fraction.json").write_text(fraction)
(destination / "oversize.json").write_text(source + " " * (1024 * 1024))
PYTHON
for fixture in duplicate nested fraction oversize; do
  install -m 0444 -- "$staging/$fixture.json" "$ambiguous_pack/manifest.json"
  if "$REPOSITORY_ROOT/scripts/verify-runtime-pack-candidate.sh" --pack-dir "$ambiguous_pack" \
    >"$staging/$fixture.log" 2>&1; then
    fail "candidate validator accepted $fixture manifest"
  fi
  case "$fixture" in
    duplicate | nested) reason='duplicate manifest field' ;;
    fraction) reason='manifest numbers must be integers' ;;
    oversize) reason='manifest exceeds 1 MiB' ;;
  esac
  grep -Fq "$reason" "$staging/$fixture.log" || fail "validator refused $fixture for the wrong reason"
done

install -m 0444 -- "$staging/duplicate.json" "$ambiguous_pack/manifest.json"
ambiguous_signing_attempt="$staging/ambiguous-signing-attempt"
if MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY="$staging/pq.der" \
  check_signing_attempt "$ambiguous_signing_attempt" "$REPOSITORY_ROOT/scripts/sign-runtime-pack.sh" \
  --pack-dir "$ambiguous_pack" --private-key "$staging/signing-key.pem" \
  --ml-dsa-87-private-key "$staging/pq.pem" --source "$ambiguous_pack" \
  >"$staging/ambiguous-signing.log" 2>&1; then
  fail 'signer accepted a manifest with duplicate fields'
fi
grep -Fq 'duplicate manifest field' "$staging/ambiguous-signing.log" || \
  fail 'signer refused the manifest for the wrong reason'
[[ ! -e $ambiguous_signing_attempt ]] || fail 'a signature was attempted on the ambiguous manifest'
[[ ! -e $ambiguous_pack/manifest.sig && ! -e $ambiguous_pack/manifest.ml-dsa-87.sig && \
   ! -e $ambiguous_pack.signing-lock ]] || fail 'ambiguous manifest left partial signatures or a lock'
pass 'candidate validation and signing refuse ambiguous or oversized manifest bytes'

previous_pack="$staging/previous-schema"
cp -a -- "$pq_pack" "$previous_pack"
jq '.schema_version = 3' "$pq_pack/manifest.json" > "$staging/previous-manifest.json"
install -m 0444 -- "$staging/previous-manifest.json" "$previous_pack/manifest.json"
for input_pack in "$previous_pack" "$ambiguous_pack"; do
  signing_attempt="$staging/manifest-only-signing-attempt"
  approval=$(openssl dgst -sha512 -r "$input_pack/manifest.json")
  if MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY="$staging/pq.der" \
    check_signing_attempt "$signing_attempt" "$REPOSITORY_ROOT/scripts/sign-runtime-pack.sh" \
    --manifest-only --pack-dir "$input_pack" --private-key "$staging/signing-key.pem" \
    --ml-dsa-87-private-key "$staging/pq.pem" --approved-manifest-sha512 "${approval%% *}" \
    --source 'https://downloads.example/mitosu/qualified-runtime/' \
    >"$staging/manifest-only.log" 2>&1; then
    fail 'manifest-only signer accepted an unsupported or ambiguous manifest'
  fi
  [[ ! -e $signing_attempt && ! -e $input_pack/manifest.sig && ! -e $input_pack.signing-lock ]] ||
    fail 'manifest-only signer attempted to sign invalid input or left a lock'
  if [[ $input_pack == "$previous_pack" ]]; then
    grep -Fq 'runtime-pack manifest requires schema version 4' "$staging/manifest-only.log" ||
      fail 'manifest-only signer rejected the previous schema for the wrong reason'
  else
    grep -Fq 'duplicate manifest field' "$staging/manifest-only.log" ||
      fail 'manifest-only signer rejected the ambiguous manifest for the wrong reason'
  fi
done
if MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY="$staging/pq.der" \
  check_signing_attempt "$staging/previous-schema-signing-attempt" "$REPOSITORY_ROOT/scripts/sign-runtime-pack.sh" \
  --pack-dir "$previous_pack" --private-key "$staging/signing-key.pem" \
  --ml-dsa-87-private-key "$staging/pq.pem" --source "$previous_pack" \
  >"$staging/previous-schema.log" 2>&1; then
  fail 'signer accepted a runtime pack before schema version 4'
fi
grep -Fq 'runtime-pack manifest requires schema version 4' "$staging/previous-schema.log" ||
  fail 'signer rejected the previous schema for the wrong reason'
[[ ! -e $staging/previous-schema-signing-attempt && ! -e $previous_pack/manifest.sig && ! -e $previous_pack.signing-lock ]] ||
  fail 'signer attempted to sign a previous schema or left a lock'
pass 'both signing modes require schema version 4 and manifest-only signing rejects duplicate fields'

MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY="$staging/pq.der" \
  "${sign_dual[@]}" >/dev/null
check_pq=("$REPOSITORY_ROOT/scripts/verify-runtime-pack.sh" --pack-dir "$pq_pack" --ml-dsa-87-public-key "$staging/pq.der")
"${check_pq[@]}" >/dev/null
if "$REPOSITORY_ROOT/scripts/verify-runtime-pack.sh" --pack-dir "$pq_pack" --ml-dsa-87-public-key "$staging/other.der" >/dev/null 2>&1; then
  fail 'unexpected ML-DSA-87 trust root accepted'
fi
mv -- "$pq_pack/manifest.ml-dsa-87.sig" "$staging/saved.sig"
if "${check_pq[@]}" >/dev/null 2>&1; then fail 'missing ML-DSA-87 signature accepted'; fi
openssl pkeyutl -sign -rawin -inkey "$staging/pq.pem" -in "$pq_pack/manifest.json" -out "$pq_pack/manifest.ml-dsa-87.sig"
if "${check_pq[@]}" >/dev/null 2>&1; then fail 'signature without runtime-pack domain accepted'; fi
mv -f -- "$staging/saved.sig" "$pq_pack/manifest.ml-dsa-87.sig"
"${check_pq[@]}" >/dev/null
pass 'dual runtime-pack signatures require the independently pinned keys and signing domain'
export MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY="$staging/pq.der"
if (unset MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY; "$REPOSITORY_ROOT/scripts/sign-runtime-pack.sh" --pack-dir "$pack" --private-key "$staging/signing-key.pem" --source "$pack") >/dev/null 2>&1; then
  fail 'signing succeeded without an ML-DSA-87 private key'
fi
if (unset MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY; "$REPOSITORY_ROOT/scripts/verify-runtime-pack.sh" --pack-dir "$pq_pack") >/dev/null 2>&1; then
  fail 'verification accepted a pack without an approved ML-DSA-87 pin'
fi
mv -- "$pq_pack/manifest.ml-dsa-87.sig" "$staging/saved.sig"
if (unset MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY; "$REPOSITORY_ROOT/scripts/verify-runtime-pack.sh" --pack-dir "$pq_pack") >/dev/null 2>&1; then
  fail 'classical-only runtime pack accepted with the PQ policy unset'
fi
mv -- "$staging/saved.sig" "$pq_pack/manifest.ml-dsa-87.sig"
https_pack="$staging/apple-container-https-pack"
unsafe_pack="$staging/apple-container-unsafe-pack"
cp -a -- "$pack" "$https_pack"
cp -a -- "$pack" "$unsafe_pack"
"$REPOSITORY_ROOT/scripts/sign-runtime-pack.sh" \
  --pack-dir "$pack" \
  --private-key "$staging/signing-key.pem" --ml-dsa-87-private-key "$staging/pq.pem" \
  --source "$pack" >/dev/null
"$REPOSITORY_ROOT/scripts/sign-runtime-pack.sh" \
  --pack-dir "$https_pack" \
  --private-key "$staging/signing-key.pem" --ml-dsa-87-private-key "$staging/pq.pem" \
  --source 'https://downloads.example/mitosu/apple-container-test-aarch64/' >/dev/null

validate_json_schema "$REPOSITORY_ROOT/schemas/runtime-pack.schema.json" "$pack/manifest.json"
validate_json_schema "$REPOSITORY_ROOT/schemas/release-handoff.schema.json" "$pack/release-handoff.json"
verification=$("$REPOSITORY_ROOT/scripts/verify-runtime-pack.sh" --pack-dir "$pack")
authenticated=$("$REPOSITORY_ROOT/scripts/verify-runtime-pack.sh" --pack-dir "$pack" --include-manifest)
jq -e --slurpfile candidate "$pack/manifest.json" '.manifest == $candidate[0]' <<<"$authenticated" >/dev/null ||
  fail "verification receipt did not return the authenticated manifest"
jq -e 'has("manifest") | not' <<<"$verification" >/dev/null ||
  fail "default verification unexpectedly included the manifest"

[[ $(jq -r '.status' <<<"$verification") == verified ]] || fail 'signed pack did not verify'
[[ $(jq -r '.manifest_sha256' <<<"$verification") == "$(sha256_file "$pack/manifest.json")" ]] ||
  fail 'verification returned the wrong manifest digest'
[[ $(jq -r '.public_key_hex' <<<"$verification") == "$(tr -d '[:space:]' <"$pack/ed25519-public-key.hex")" ]] ||
  fail 'verification returned the wrong public key'
[[ $(jq -r '.source.type' "$pack/release-handoff.json") == directory ]] ||
  fail 'release handoff did not retain the directory source'
[[ $(jq -r '.source.base_url' "$https_pack/release-handoff.json") == \
    'https://downloads.example/mitosu/apple-container-test-aarch64/' ]] ||
  fail 'release handoff did not retain the HTTPS source'
"$REPOSITORY_ROOT/scripts/verify-runtime-pack.sh" --pack-dir "$https_pack" >/dev/null ||
  fail 'HTTPS-source runtime pack did not verify'
[[ $(jq -r '.oci_images[] | select(.name == "tool_image") | .reference' "$pack/manifest.json") == "$tool_image" ]] ||
  fail 'runtime pack did not retain the immutable tool-image reference'
[[ ! -e $pack/signing-key.pem ]] || fail 'private signing key leaked into the runtime pack'
pass 'runtime pack generation, signing, and handoff verification pass'

cp -- "$staging/signing-key.pem" "$unsafe_pack/signing-key.pem"
if "$REPOSITORY_ROOT/scripts/sign-runtime-pack.sh" \
    --pack-dir "$unsafe_pack" \
    --private-key "$unsafe_pack/signing-key.pem" --ml-dsa-87-private-key "$staging/pq.pem" \
    --source "$unsafe_pack" \
    >"$staging/unsafe-key.stdout" 2>"$staging/unsafe-key.stderr"; then
  fail 'signer accepted a private key stored inside the runtime pack'
fi
[[ ! -e $unsafe_pack/manifest.sig ]] || fail 'rejected signing attempt left a signature behind'
pass 'runtime pack signer rejects an embedded private key'

chmod 0644 -- "$pack/kernel/vmlinux"
printf 'tamper\n' >>"$pack/kernel/vmlinux"
if "$REPOSITORY_ROOT/scripts/verify-runtime-pack.sh" --pack-dir "$pack" \
    >"$staging/tamper.stdout" 2>"$staging/tamper.stderr"; then
  fail 'tampered runtime-pack artifact was accepted'
fi
pass 'runtime pack verification rejects artifact tampering'

openssl genpkey -algorithm ED25519 -out "$staging/wrong-key.pem" 2>/dev/null
openssl pkey -in "$staging/wrong-key.pem" -pubout -outform DER -out "$staging/wrong-key.der" 2>/dev/null
wrong_public_key=$(tail -c 32 "$staging/wrong-key.der" | od -An -v -tx1 | tr -d '[:space:]')
if "$REPOSITORY_ROOT/scripts/verify-runtime-pack.sh" \
    --pack-dir "$pack" --public-key "$wrong_public_key" \
    >"$staging/wrong-key.stdout" 2>"$staging/wrong-key.stderr"; then
  fail 'runtime pack verified with an unrelated public key'
fi
pass 'runtime pack verification rejects an unrelated Ed25519 key'

openshell_pack="$staging/openshell-runtime-pack"
supervisor_image="ghcr.io/nvidia/openshell/supervisor@sha256:$(printf 'a%.0s' {1..64})"
sandbox_image="ghcr.io/nvidia/openshell/sandbox@sha256:$(printf 'b%.0s' {1..64})"
"$REPOSITORY_ROOT/scripts/generate-runtime-pack.sh" \
  --output "$openshell_pack" \
  --pack-id openshell-linux-x86_64 \
  --kernel "$staging/vmlinux" \
  --runner "$staging/mitosurunner" \
  --initfs "$initfs" \
  --tool-image "$tool_image" \
  --target-os linux \
  --target-arch x86_64 \
  --openshell-source-revision 1111111111111111111111111111111111111111 \
  --openshell-supervisor-image "$supervisor_image" \
  --openshell-sandbox-runtime-image "$sandbox_image" >/dev/null
[[ $(jq -r '.schema_version' "$openshell_pack/manifest.json") == 4 ]] ||
  fail 'OpenShell runtime pack did not bump the schema version'
[[ $(jq -r '.oci_images[] | select(.name == "openshell_supervisor_image") | .reference' \
  "$openshell_pack/manifest.json") == "$supervisor_image" ]] ||
  fail 'OpenShell supervisor image was not pinned'
[[ $(jq -r '.oci_images[] | select(.name == "openshell_sandbox_runtime_image") | .reference' \
  "$openshell_pack/manifest.json") == "$sandbox_image" ]] ||
  fail 'OpenShell sandbox runtime image was not pinned'
pass 'schema version 4 pins the OpenShell supervisor and sandbox runtime images'
