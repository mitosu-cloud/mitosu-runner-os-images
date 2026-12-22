#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
umask 077

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=scripts/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
  printf '%s\n' 'usage: publish-runner-image.sh OCI_ARCHIVE' \
    'Publishes only the digest authorized by the runner lock proof.' \
    'Uses the release public pins and proof accepted by runner-lock-proof.sh.'
}

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
  usage
  exit 0
fi
if [[ $# != 1 ]]; then
  usage >&2
  exit 2
fi

require_command skopeo
require_command jq
require_command python3
staging=$(make_private_temp_dir runner-image-publish)
trap 'rm -rf -- "$staging"' EXIT
lock="$staging/verified-runner.json"
layout="$staging/oci"
"$SCRIPT_DIR/runner-lock-proof.sh" verify "$REPOSITORY_ROOT/locks/runner.json" > "$lock"
python3 "$SCRIPT_DIR/verify-runner-images.py" verify-archive "$1" \
  --runner-lock "$lock" --stage-layout "$layout" > "$staging/receipt.json"

repository=$(jq -er .repository "$lock")
digest=$(jq -er .index_digest "$lock")
reference="$repository@$digest"
[[ $(jq -er .reference "$staging/receipt.json") == "$reference" ]] ||
  die 'verified archive receipt differs from the approved runner reference'
skopeo copy --all --preserve-digests --dest-tls-verify=true "oci:$layout" "docker://$reference" >&2

verify_registry_manifest() {
  local expected=$1
  skopeo inspect --raw --tls-verify=true "docker://$repository@$expected" > "$staging/registry-manifest.json"
  [[ "sha256:$(sha256_file "$staging/registry-manifest.json")" == "$expected" ]] ||
    die 'the registry returned bytes that differ from the approved OCI manifest'
}

verify_registry_manifest "$digest"
jq -er '.manifests[].digest' "$staging/registry-manifest.json" > "$staging/platforms"
while IFS= read -r platform; do
  verify_registry_manifest "$platform"
done < "$staging/platforms"
printf '%s\n' "$reference"
