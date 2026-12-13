#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=scripts/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

[[ $# -eq 1 ]] || die 'usage: verify-runtime-image-provenance.sh PACK-DIRECTORY'
require_command gh
require_command jq

manifest="$1/manifest.json"
[[ -f $manifest && ! -L $manifest ]] || die 'expected a regular runtime pack manifest'

references=$(jq -er '
  .oci_images
  | if type == "array" and length > 0 then .[] | .reference
    else error("runtime pack has no images")
    end
  | if type == "string" then . else error("invalid runtime image reference") end
' "$manifest")

image_repository=mitosu-cloud/mitosu-runner-os-images
fork_repository=mitosu-cloud/openshell
digest='[0-9a-f]{64}'

verify_image() {
  local reference=$1 repository=$2 workflow=$3
  gh attestation verify "oci://$reference" --repo "$repository" \
    --signer-workflow "$repository/.github/workflows/$workflow" \
    --source-ref refs/heads/main \
    --predicate-type https://slsa.dev/provenance/v1
}

while IFS= read -r reference; do
  if [[ $reference =~ ^ghcr\.io/mitosu-cloud/runner-os@sha256:$digest$ ]]; then
    verify_image "$reference" "$image_repository" self-hosted-publish.yml
  elif [[ $reference =~ ^ghcr\.io/mitosu-cloud/openshell-(supervisor|sandbox)@sha256:$digest$ ]]; then
    if ! verify_image "$reference" "$image_repository" openshell-control-images.yml; then
      verify_image "$reference" "$fork_repository" mitosu-runtime-images.yml
    fi
  else
    die 'no approved provenance workflow for the runtime image reference'
  fi
done <<< "$references"
