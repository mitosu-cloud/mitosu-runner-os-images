#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=scripts/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

require_command gh
require_command jq

lock=
if [[ $# -eq 2 && $1 == --control-report ]]; then
  lock=$(python3 "$SCRIPT_DIR/verify-openshell-lock.py" --report "$2")
  references=$(jq -er '.release.images[].index_reference' <<<"$lock")
  revision=$(jq -er '.source_revision' <<<"$lock")
elif [[ $# -eq 1 && $1 != --control-report ]]; then
  manifest="$1/manifest.json"
  [[ -f $manifest && ! -L $manifest ]] || die 'expected a regular runtime pack manifest'
  references=$(jq -er '
    .oci_images
    | if type == "array" and length > 0 then .[] | .reference
      else error("runtime pack has no images")
      end
    | if type == "string" and (test("[[:cntrl:]]") | not) then . else error("invalid runtime image reference") end
  ' "$manifest")
else
  die 'usage: verify-runtime-image-provenance.sh PACK-DIRECTORY | --control-report REPORT'
fi

image_repository=mitosu-cloud/mitosu-runner-os-images
fork_repository=mitosu-cloud/openshell
digest='[0-9a-f]{64}'

verify_image() {
  local reference=$1 repository=$2 workflow=$3
  gh attestation verify "oci://$reference" --repo "$repository" \
    --signer-workflow "$repository/.github/workflows/$workflow" \
    --source-ref refs/heads/main \
    --predicate-type https://slsa.dev/provenance/v1 >&2
}

verify_control_image_source() {
  local reference=$1 revision=$2 expected=$3 index_entries architecture child
  require_command docker
  index_entries=$(docker buildx imagetools inspect "$reference" --raw | jq -er '
    select(.schemaVersion == 2 and (.mediaType == "application/vnd.oci.image.index.v1+json"
      or .mediaType == "application/vnd.docker.distribution.manifest.list.v2+json"))
    | .manifests
    | select(type == "array" and length == 2
      and (map(.platform.architecture) | sort) == ["amd64", "arm64"]
      and all(.[]; .platform.os == "linux"
        and (.mediaType == "application/vnd.oci.image.manifest.v1+json"
          or .mediaType == "application/vnd.docker.distribution.manifest.v2+json")
        and (.digest | type == "string" and test("^sha256:[0-9a-f]{64}$")))
      and (map(.digest) | unique | length) == 2)
    | .[] | [.platform.architecture, .digest] | @tsv
  ') || die 'control image index must contain distinct Linux AMD64 and ARM64 manifests'

  while IFS=$'\t' read -r architecture child; do
    jq -e --arg arch "$architecture" --arg digest "$child" '.[$arch] == $digest' <<<"$expected" >/dev/null ||
      die "linux/$architecture control image differs from the tested manifest: $reference"
    docker buildx imagetools inspect "${reference%@*}@$child" --format '{{json .Image}}' |
      jq -e --arg arch "$architecture" --arg revision "$revision" --arg source "https://github.com/$fork_repository" '
        .os == "linux" and .architecture == $arch
        and .config.Labels["org.opencontainers.image.source"] == $source
        and .config.Labels["org.opencontainers.image.revision"] == $revision
      ' >/dev/null || die "linux/$architecture control image does not match the locked OpenShell source: $reference"
  done <<< "$index_entries"
}

while IFS= read -r reference; do
  if [[ $reference =~ ^ghcr\.io/mitosu-cloud/runner-os@sha256:$digest$ ]]; then
    verify_image "$reference" "$image_repository" self-hosted-publish.yml
  elif [[ $reference =~ ^ghcr\.io/mitosu-cloud/openshell-(supervisor|sandbox)@sha256:$digest$ ]]; then
    component=${BASH_REMATCH[1]}
    if [[ -z $lock ]]; then
      lock=$(python3 "$SCRIPT_DIR/verify-openshell-lock.py")
      revision=$(jq -er '.source_revision' <<<"$lock")
      jq -e --arg revision "$revision" '.openshell_source_revision == $revision' "$manifest" >/dev/null ||
        die 'control image manifest revision does not match the OpenShell source lock'
    fi
    expected=$(jq -ec --arg component "$component" --arg ref "$reference" '
      .release.images[$component] | select(.index_reference == $ref) | .manifests
    ' <<<"$lock") || die "unexpected $component index reference"
    if ! verify_image "$reference" "$image_repository" openshell-control-images.yml; then
      verify_image "$reference" "$fork_repository" mitosu-runtime-images.yml
    fi
    verify_control_image_source "$reference" "$revision" "$expected"
  else
    die 'no approved provenance workflow for the runtime image reference'
  fi
done <<< "$references"

if [[ $1 == --control-report ]]; then
  printf '%s\n' "$lock"
fi
