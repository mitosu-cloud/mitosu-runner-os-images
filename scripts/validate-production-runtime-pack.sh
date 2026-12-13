#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
umask 077

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=scripts/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

pack_dir=
github_release=false
target_os=linux
while (($# > 0)); do
  case "$1" in
    --github-release)
      github_release=true
      shift
      ;;
    --target-os)
      (($# >= 2)) || die '--target-os requires a value'
      target_os=$2
      shift 2
      ;;
    --pack-dir)
      (($# >= 2)) || die '--pack-dir requires a value'
      pack_dir=$2
      shift 2
      ;;
    -h | --help)
      printf 'usage: validate-production-runtime-pack.sh --pack-dir DIRECTORY [--target-os linux|macos] [--github-release]\n'
      exit 0
      ;;
    *) die "unknown argument: $1" ;;
  esac
done

[[ -n $pack_dir ]] || die '--pack-dir is required'
pack_dir=$(realpath -e -- "$pack_dir")
"$SCRIPT_DIR/verify-runtime-pack-candidate.sh" --pack-dir "$pack_dir" >/dev/null
manifest="$pack_dir/manifest.json"
require_command python3
require_command zstd

case "$target_os" in linux|macos) ;; *) die 'unsupported production target OS' ;; esac
[[ $(jq -er '.target_os' "$manifest") == "$target_os" ]] ||
  die 'candidate platform differs from the requested release target'

[[ $(jq -er '.schema_version' "$manifest") =~ ^[23]$ ]] ||
  die 'production OpenShell runtime packs must use schema version 2 or 3'
if [[ $github_release == true ]]; then
  jq -e '.schema_version == 3 and all(.artifacts[];
    .transport.compression == "zstd" and (.transport.path | contains("/") | not)
    and .transport.size < 2147483648)' "$manifest" >/dev/null ||
    die 'GitHub Release packs require schema 3, flat zstd transport paths, and assets under 2 GiB'
fi
[[ $(jq '[.artifacts[] | select(.name == "openshell_driver_vm" and .executable == true)] | length' "$manifest") -eq 1 ]] ||
  die 'production runtime pack must contain one executable openshell_driver_vm artifact'
provenance=$(python3 "$SCRIPT_DIR/verify-openshell-driver-provenance.py" "$pack_dir" --require-mode-a)
control_lock="$REPOSITORY_ROOT/locks/openshell.json"
source_revision=$(jq -er '.source_commit' <<<"$provenance")
jq -e --arg revision "$source_revision" '.source_revision == $revision' "$control_lock" >/dev/null ||
  die 'embedded runtime differs from the qualified OpenShell source revision'
jq -e --arg revision "$source_revision" '.release.source_revision == $revision' "$control_lock" >/dev/null ||
  die 'missing reviewed control image release for the selected source revision'
jq -e --arg revision "$source_revision" '.openshell_source_revision == $revision' "$manifest" >/dev/null ||
  die 'signed control image revision must match the embedded runtime'
for component in supervisor sandbox; do
  case "$component" in
    supervisor) image_name=openshell_supervisor_image ;;
    sandbox) image_name=openshell_sandbox_runtime_image ;;
  esac
  digest=$(jq -er --arg component "$component" \
    '.release.images[$component].index_digest | strings | select(test("^sha256:[0-9a-f]{64}$"))' "$control_lock") ||
    die "missing qualified $component image digest"
  reference="ghcr.io/mitosu-cloud/openshell-$component@$digest"
  jq -e --arg name "$image_name" --arg ref "$reference" \
    '[.oci_images[] | select(.name == $name and .reference == $ref and .attestation == null)] | length == 1' \
    "$manifest" >/dev/null || die "runtime pack differs from the qualified $component image"
done

runner_lock="$REPOSITORY_ROOT/locks/runner.json"
runner_ref=$(jq -er 'select(.status == "locked" and .verified_transport == "Noise_NKpsk0+hfs_25519+MLKEM1024_ChaChaPoly_BLAKE2s")
  | .repository + "@" + .index_digest' "$runner_lock") ||
  die 'production requires a runner digest qualified for hybrid transport on both architectures'
jq -e --arg runner "$runner_ref" '
  all(.oci_images[] | select(.attestation != null); .attestation.runner_source_digest == $runner)
' "$manifest" >/dev/null || die 'attested workload image uses a different runner digest from the qualified lock'

target_arch=$(jq -er '.target_arch' "$manifest")
guest_target="linux_$target_arch"
for image_id in ubuntu-26.04-node ubuntu-26.04-python; do
  [[ $(jq --arg image_id "$image_id" --arg guest_target "$guest_target" '
      [.oci_images[]
       | select(.attestation.image_id == $image_id
                and .attestation.guest_target == $guest_target)] | length
    ' "$manifest") -eq 1 ]] ||
    die "production runtime pack must contain one attested $image_id image for $guest_target"
done

jq -e '
  all(.oci_images[]; (.reference | startswith("ghcr.io/mitosu-cloud/")))
  and all(.oci_images[] | select(.attestation != null);
          (.attestation.runner_source_digest | startswith("ghcr.io/mitosu-cloud/")))
' "$manifest" >/dev/null ||
  die 'production OCI and runner references must be immutable mitosu-cloud GHCR digests'

jq -S -n \
  --arg pack_id "$(jq -er '.pack_id' "$manifest")" \
  --arg guest_target "$guest_target" \
  '{status: "production-candidate", pack_id: $pack_id, guest_target: $guest_target}'
