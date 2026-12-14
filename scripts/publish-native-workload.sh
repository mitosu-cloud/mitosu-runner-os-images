#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
umask 077

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=scripts/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

[[ $# -eq 2 ]] || die 'usage: publish-native-workload.sh NATIVE-STAGING VERIFIED-RELEASE'
staging=$1
release=$2
plan="$release/verified-report.json"
report="$release/push-report.json"
repository=$(jq -er '.repository' "$plan")
[[ $repository == ghcr.io/mitosu-cloud/runner-os ]] || die 'unexpected workload repository'
release_tag=$(jq -er '.release_tag' "$plan")
image_id=$(jq -er '.images[0].image_id' "$plan")
index_digest=$(jq -r '.images[0].index_digest // ""' "$plan")
package=orgs/mitosu-cloud/packages/container/runner-os
authfile="$HOME/.docker/config.json"
[[ -f $authfile ]] || die 'missing isolated registry credentials'

release_tags=()
release_digests=()
architectures=()
while IFS=$'\t' read -r architecture digest; do
  architectures+=("$architecture")
  release_tags+=("$image_id-$release_tag-$architecture")
  release_digests+=("$digest")
done < <(jq -er '.images[0].architectures | to_entries[] | [.key, .value.manifest_digest] | @tsv' "$plan")
(( ${#architectures[@]} > 0 )) || die 'missing native workload digests'
if [[ -n $index_digest ]]; then
  release_tags+=("$image_id-$release_tag")
  release_digests+=("$index_digest")
fi

registry_tags="$release/registry-tags.tsv"
# The jq program binds its own digest variable.
# shellcheck disable=SC2016
if gh api --paginate "$package/versions?per_page=100" --jq \
    '.[] | .name as $digest | .metadata.container.tags[]? | [., $digest] | @tsv' \
    > "$registry_tags" 2> "$release/registry-error"; then
  :
elif grep -Fq '(HTTP 404)' "$release/registry-error"; then
  : > "$registry_tags"
else
  cat "$release/registry-error" >&2
  die 'could not inspect current GHCR package versions'
fi
for position in "${!release_tags[@]}"; do
  tag=${release_tags[$position]}
  digest=${release_digests[$position]}
  published=$(awk -F '\t' -v tag="$tag" '$1 == tag { print $2 }' "$registry_tags")
  [[ -z $published || $published == "$digest" ]] ||
    die "refusing to overwrite existing GHCR tag: $repository:$tag"
done

verify_remote_digest() {
  local reference=$1 expected=$2 checksum
  rm -f -- "$release/registry-manifest.json"
  oras manifest fetch --registry-config "$authfile" "$reference" --output "$release/registry-manifest.json"
  checksum=$(sha256sum -- "$release/registry-manifest.json")
  [[ "sha256:${checksum%% *}" == "$expected" ]] || die "registry digest differs for $reference"
}

for position in "${!architectures[@]}"; do
  architecture=${architectures[$position]}
  digest=${release_digests[$position]}
  skopeo copy --preserve-digests --dest-tls-verify=true --dest-authfile "$authfile" \
    "oci-archive:$staging/native-workload-$architecture/image.oci.tar" "docker://$repository@$digest"
  verify_remote_digest "$repository@$digest" "$digest"
done
if [[ -n $index_digest ]]; then
  oras manifest push --registry-config "$authfile" "$repository@$index_digest" "$release/index.json"
  verify_remote_digest "$repository@$index_digest" "$index_digest"
  cmp -- "$release/index.json" "$release/registry-manifest.json"
fi

for position in "${!release_tags[@]}"; do
  tag=${release_tags[$position]}
  digest=${release_digests[$position]}
  if ! grep -Fqx -- "$tag"$'\t'"$digest" "$registry_tags"; then
    oras tag --registry-config "$authfile" "$repository@$digest" "$tag"
  fi
  verify_remote_digest "$repository:$tag" "$digest"
done

visibility=$(gh api "$package" --jq .visibility)
[[ $visibility == public || $visibility == private || $visibility == internal ]] ||
  die 'GHCR package visibility could not be determined'
jq -S --arg visibility "$visibility" '.package_visibility = $visibility' "$plan" > "$report"
chmod 0444 -- "$report"
