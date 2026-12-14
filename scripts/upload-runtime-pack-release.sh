#!/usr/bin/env bash
# Upload a reviewed release directory sequentially over explicit HTTP/1.1.
set -euo pipefail
IFS=$'\n\t'
umask 077
export LC_ALL=C

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=scripts/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

mode=upload
if (( $# )) && [[ $1 == --verify-draft ]]; then
  mode=verify-draft
  shift
fi
if (($# == 4)) && [[ $1 == --verify && $mode == upload ]]; then
  mode=verify
  release_dir=${2%/}
  checksum_inventory=$3
  checksum_digest=$4
elif (($# == 5)); then
  repository=$1
  release_id=$2
  release_dir=${3%/}
  checksum_inventory=$4
  checksum_digest=$5
else
  die 'usage: upload-runtime-pack-release.sh [--verify | [--verify-draft] OWNER/REPOSITORY RELEASE-ID] RELEASE-DIRECTORY SHA512-INVENTORY INVENTORY-SHA512'
fi

require_command realpath
require_command python3
[[ $release_dir == /* && -d $release_dir && ! -L $release_dir ]] ||
  die 'release directory must be an absolute, non-symlink directory'
test "$(realpath -e -- "$release_dir")" = "$release_dir" ||
  die 'release directory must use its canonical path'
[[ $checksum_digest =~ ^[a-f0-9]{128}$ ]] || die 'invalid approved inventory SHA-512 digest'
[[ -f $checksum_inventory && ! -L $checksum_inventory ]] || die 'unsafe SHA-512 inventory'

staging=$(mktemp -d -- /tmp/mitosu-release-upload.XXXXXXXX)
cleanup() {
  rm -rf -- "$staging"
}
trap cleanup EXIT

shopt -s dotglob nullglob
assets=("$release_dir/"*)
((${#assets[@]} > 1)) || die 'release directory must contain SHA256SUMS and assets'
for asset in "${assets[@]}"; do
  [[ -f $asset && ! -L $asset ]] || die "unsafe release asset: $asset"
  name=${asset##*/}
  [[ $name =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,191}$ ]] || die "unsafe release asset name: $name"
done

approved="$staging/approved-checksums"
cp -P -- "$checksum_inventory" "$approved"
[[ -f $approved && ! -L $approved ]] || die 'unsafe SHA-512 inventory'
digests=$(runtime_artifact_digests "$approved")
IFS=$'\t' read -r _ inventory_sha512 <<< "$digests"
[[ $inventory_sha512 == "$checksum_digest" ]] ||
  die 'SHA-512 inventory differs from the approved digest'
sha256_receipts="$staging/receipt-checksums"
: > "$sha256_receipts"
{
  for asset in "${assets[@]}"; do
    name=${asset##*/}
    digests=$(runtime_artifact_digests "$asset") || die "could not hash release asset: $name"
    IFS=$'\t' read -r asset_sha256 asset_sha512 <<< "$digests"
    printf '%s  %s\n' "$asset_sha256" "$name" >> "$sha256_receipts"
    printf '%s  %s\n' "$asset_sha512" "$name"
  done
} > "$staging/actual-checksums"
cmp -s -- "$staging/actual-checksums" "$approved" ||
  die 'release assets differ from the approved SHA-512 inventory'
awk '$2 != "SHA256SUMS"' "$sha256_receipts" > "$staging/actual-sha256sums"
cmp -s -- "$staging/actual-sha256sums" "$release_dir/SHA256SUMS" ||
  die 'release SHA256SUMS differs from the verified assets'
if [[ $mode == verify ]]; then
  exit 0
fi

[[ $repository =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die 'invalid GitHub repository'
[[ $release_id =~ ^[1-9][0-9]{0,19}$ ]] || die 'invalid GitHub release ID'
[[ -n ${GH_TOKEN:-} && $GH_TOKEN != *$'\n'* ]] || die 'GH_TOKEN is required and must be one line'
require_command gh
if [[ $mode == verify-draft ]]; then
  require_command sha512sum
  listing="repos/$repository/releases/$release_id/assets?per_page=100"
  list_draft_assets() {
    gh api --hostname github.com "$listing" --paginate \
      --jq '.[] | [.id, .name, .state] | @tsv' | sort -t $'\t' -k2,2
  }
  draft_assets=$(list_draft_assets)
  [[ $(cut -f2 <<< "$draft_assets") == "$(printf '%s\n' "${assets[@]##*/}")" ]] ||
    die 'draft assets differ from the approved inventory'
  while IFS=$'\t' read -r asset_id name state; do
    [[ $asset_id =~ ^[1-9][0-9]{0,19}$ && $state == uploaded ]] ||
      die "draft asset is incomplete or has an invalid ID: $name"
    expected=$(awk -v asset_name="$name" '$2 == asset_name { print $1 }' "$approved")
    digest=$(gh api --hostname github.com "repos/$repository/releases/assets/$asset_id" \
      --header 'Accept: application/octet-stream' --allow-escape-sequences | sha512sum) ||
      die "could not read back draft asset: $name"
    [[ ${digest%% *} == "$expected" ]] || die "draft asset SHA-512 mismatch: $name"
  done <<< "$draft_assets"
  current_assets=$(list_draft_assets)
  [[ $current_assets == "$draft_assets" ]] || die 'draft asset inventory changed during verification'
  printf 'verified draft GitHub Release asset bytes\n'
  exit 0
fi

require_command curl
require_command jq
curl_config="$staging/curl.conf"
response="$staging/response.json"
{
  printf 'header = "Accept: application/vnd.github+json"\n'
  printf 'header = "Authorization: Bearer %s"\n' "$GH_TOKEN"
  printf 'header = "X-GitHub-Api-Version: 2022-11-28"\n'
} > "$curl_config"

existing_count=$(gh api "repos/$repository/releases/$release_id/assets" --paginate \
  --jq '. | length' | awk '{total += $1} END {print total + 0}')
test "$existing_count" -eq 0 || die 'release must not contain assets before upload'

for asset in "${assets[@]}"; do
  [[ -f $asset && ! -L $asset ]] || die "unsafe release asset: $asset"
  name=${asset##*/}
  digest=$(awk -v asset_name="$name" '$2 == asset_name { print $1 }' "$sha256_receipts")
  [[ $digest =~ ^[a-f0-9]{64}$ ]] || die "missing verified receipt checksum for $name"
  expected_digest="sha256:$digest"
  expected_size=$(stat -c %s -- "$asset")
  ((expected_size > 0 && expected_size < 2147483648)) ||
    die "release asset has unsafe size: $name"
  upload_url="https://uploads.github.com/repos/$repository/releases/$release_id/assets?name=$name"
  printf 'uploading %s (%s bytes) over HTTP/1.1\n' "$name" "$expected_size"
  : > "$response"
  if ! curl --config "$curl_config" \
      --http1.1 --fail-with-body --silent --show-error \
      --connect-timeout 30 --max-time 7200 \
      --speed-limit 32768 --speed-time 120 \
      --header 'Content-Type: application/octet-stream' \
      --request POST --data-binary "@$asset" \
      --write-out 'upload transport: remote_ip=%{remote_ip} http_version=%{http_version} speed_upload=%{speed_upload} time_total=%{time_total}\n' \
      --output "$response" "$upload_url"; then
    while IFS=$'\t' read -r asset_id server_name state; do
      if [[ $server_name == "$name" && $state == starter ]]; then
        gh api --method DELETE "repos/$repository/releases/assets/$asset_id"
      fi
    done < <(
      gh api "repos/$repository/releases/$release_id/assets" --paginate \
        --jq '.[] | [.id, .name, .state] | @tsv'
    )
    die "HTTP/1.1 upload failed: $name"
  fi
  server_name=$(jq -er '.name' "$response")
  server_state=$(jq -er '.state' "$response")
  server_size=$(jq -er '.size' "$response")
  server_digest=$(jq -er '.digest' "$response")
  test "$server_name" = "$name" || die "uploaded asset name mismatch: $name"
  test "$server_state" = uploaded || die "uploaded asset is not complete: $name"
  test "$server_size" = "$expected_size" || die "uploaded asset size mismatch: $name"
  test "$server_digest" = "$expected_digest" || die "uploaded asset digest mismatch: $name"
  printf 'verified %s as %s\n' "$name" "$server_digest"
done
