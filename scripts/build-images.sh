#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
umask 077

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=scripts/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=scripts/lib/podman.sh
source "$SCRIPT_DIR/lib/podman.sh"

distribution_id=
architecture=$(host_oci_architecture)
profile=common
runner_image=
runner_source_digest=
runner_archive=
runner_stage=
ubuntu_stage=

cleanup() {
  if [[ -n $runner_stage ]]; then
    rm -rf -- "$runner_stage"
  fi
  if [[ -n $ubuntu_stage ]]; then
    rm -rf -- "$ubuntu_stage"
  fi
}
trap cleanup EXIT

stage_toolchain() {
  local url=$1 digest=$2 filename=$3
  local cached downloaded actual

  [[ $url =~ ^https:// && $digest =~ ^[0-9a-f]{64}$ ]] ||
    die "invalid locked toolchain source for $filename"
  cached="$toolchain_cache/$digest"
  downloaded="$cached"
  if [[ ! -f $cached ]]; then
    downloaded="$ubuntu_stage/$filename"
    curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
      --cacert "$ubuntu_ca_bundle" --retry 3 --retry-all-errors --retry-max-time 180 \
      --connect-timeout 10 --max-time 90 --output "$downloaded" "$url"
  fi
  actual=$(sha256_file "$downloaded")
  [[ $actual == "$digest" ]] || die "locked toolchain digest mismatch for $filename"
  if [[ $downloaded != "$cached" ]]; then
    mv -f -- "$downloaded" "$cached"
  fi
  install -m 0644 -- "$cached" "$ubuntu_stage/toolchains/$filename"
}

usage() {
  cat <<'EOF'
Usage: scripts/build-images.sh --distribution ID [options]

Build one image profile for one distribution and architecture.

Options:
  --architecture amd64|arm64
  --profile common|node|python
  --runner-image IMAGE             digest-pinned local or registry image
  --runner-source-digest REPO@DIGEST
  --runner-archive PATH            verified local OCI archive for the locked runner

When the checked-in runner lock is pending, both runner override options are
required. Overrides are for local validation only and never modify the lock.
The archive option requires a locked runner and is exclusive with overrides.
EOF
}

while (($# > 0)); do
  case $1 in
    --distribution)
      (($# >= 2)) || die '--distribution requires a value'
      distribution_id=$2
      shift 2
      ;;
    --architecture)
      (($# >= 2)) || die '--architecture requires a value'
      architecture=$2
      shift 2
      ;;
    --profile)
      (($# >= 2)) || die '--profile requires a value'
      profile=$2
      shift 2
      ;;
    --runner-image)
      (($# >= 2)) || die '--runner-image requires a value'
      runner_image=$2
      shift 2
      ;;
    --runner-source-digest)
      (($# >= 2)) || die '--runner-source-digest requires a value'
      runner_source_digest=$2
      shift 2
      ;;
    --runner-archive)
      (($# >= 2)) || die '--runner-archive requires a value'
      runner_archive=$2
      [[ -n $runner_archive ]] || die '--runner-archive requires a value'
      shift 2
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

[[ -n $distribution_id ]] || die '--distribution is required'
case $architecture in
  amd64|arm64) ;;
  *) die "unsupported architecture: $architecture" ;;
esac
case $profile in
  common|node|python) ;;
  *) die "unsupported image profile: $profile" ;;
esac

require_command git
require_command jq
"$SCRIPT_DIR/validate-locks.sh" >/dev/null

if ! git -C "$REPOSITORY_ROOT" diff --quiet \
  || ! git -C "$REPOSITORY_ROOT" diff --cached --quiet \
  || [[ -n $(git -C "$REPOSITORY_ROOT" ls-files --others --exclude-standard) ]]; then
  die 'refusing to build from a dirty source tree'
fi

matrix="$REPOSITORY_ROOT/locks/image-matrix.json"
distribution=$(jq -c --arg id "$distribution_id" \
  '.distributions[] | select(.id == $id)' "$matrix")
[[ -n $distribution ]] || die "unknown distribution: $distribution_id"
family=$(jq -r '.family' <<<"$distribution")
lock_path=$(jq -r '.os_lock' <<<"$distribution")
absolute_lock="$REPOSITORY_ROOT/$lock_path"
[[ $(jq -r '.status' "$absolute_lock") == locked ]] ||
  die "OS lock is not build-ready: $lock_path"

runner_lock="$REPOSITORY_ROOT/locks/runner.json"
if [[ -n $runner_archive && ( -n $runner_image || -n $runner_source_digest ) ]]; then
  die '--runner-archive cannot be combined with runner overrides'
fi
runner_input=locked-registry
if [[ -z $runner_image ]]; then
  [[ $(jq -r '.status' "$runner_lock") == locked ]] ||
    die 'runner lock is pending; supply an explicit local test override or publish and lock the runner image'
  runner_source_digest="$(jq -r '.repository' "$runner_lock")@$(jq -r '.index_digest' "$runner_lock")"
  runner_image=$runner_source_digest
else
  [[ -n $runner_source_digest ]] ||
    die '--runner-source-digest is required with --runner-image'
  runner_input=local-override
fi

[[ $runner_source_digest =~ ^[a-z0-9._/-]+@sha256:[a-f0-9]{64}$ ]] ||
  die 'runner source digest must be REPOSITORY@sha256:<64 lowercase hexadecimal characters>'
if [[ ! $runner_image =~ @sha256:[a-f0-9]{64}$ && ! $runner_image =~ ^sha256:[a-f0-9]{64}$ ]]; then
  die 'runner image must be selected by immutable repository digest or local image ID'
fi

if [[ -n $runner_archive ]]; then
  require_command python3
  runner_stage=$(make_private_temp_dir archived-runner)
  python3 "$SCRIPT_DIR/verify-runner-images.py" extract-archive-runner \
    "$runner_archive" "$architecture" "$runner_stage/mitosurunner"
  runner_input=locked-archive
fi

"$SCRIPT_DIR/verify-os-repositories.sh" \
  --distribution "$distribution_id" --architecture "$architecture"

source_revision=$(git -C "$REPOSITORY_ROOT" rev-parse HEAD)
source_date_epoch=$(git -C "$REPOSITORY_ROOT" show -s --format=%ct HEAD)
created=$(date -u -d "@$source_date_epoch" '+%Y-%m-%dT%H:%M:%SZ')
base_image="$(jq -r '.base.repository' "$absolute_lock")@$(jq -r '.base.index_digest' "$absolute_lock")"
lock_digest="sha256:$(sha256_file "$absolute_lock")"
common_packages=$(jq -r --arg architecture "$architecture" \
  '.packages[$architecture] | join(" ")' "$absolute_lock")
image_id="$distribution_id-$profile"
image_reference="localhost/mitosu/$image_id:${source_revision:0:12}-$architecture"
containerfile="$REPOSITORY_ROOT/$(jq -r '.containerfile' <<<"$distribution")"

profile_revision=1
capabilities_json='["shell","git"]'
toolchains_json='{"baseline":"1"}'
profile_packages=
toolchain_url=
toolchain_sha256=
python_source_url=
python_source_sha256=
uv_url=
uv_sha256=

if [[ $profile != common ]]; then
  [[ $family == ubuntu ]] || die "$profile is not build-ready for $distribution_id"
  profile_record=$(jq -c --arg id "$profile" '.profiles[] | select(.id == $id)' "$matrix")
  [[ -n $profile_record ]] || die "profile is absent from the image matrix: $profile"
  jq -e --arg image_id "$image_id" '.images[] | select(.id == $image_id)' "$matrix" >/dev/null ||
    die "image is absent from the image matrix: $image_id"
  profile_lock_path=$(jq -r '.toolchain_lock' <<<"$profile_record")
  [[ $profile_lock_path != null ]] || die "profile has no toolchain lock: $profile"
  profile_lock="$REPOSITORY_ROOT/$profile_lock_path"
  [[ $(jq -r '.status' "$profile_lock") == locked ]] ||
    die "profile lock is not build-ready: $profile_lock_path"
  profile_revision=$(jq -r '.revision' <<<"$profile_record")
  capabilities_json=$(jq -c '.capabilities | sort' <<<"$profile_record")
  toolchains_json=$(jq -cS '.versions' "$profile_lock")
  lock_digest="sha256:$(sha256_file "$profile_lock")"
  profile_packages=$(jq -r --arg family "$family" '.distribution_packages[$family] | join(" ")' "$profile_lock")
  [[ -n $profile_packages ]] || die "$profile has no locked packages for $family"

  artifact_value() {
    local name=$1
    local field=$2
    jq -er --arg name "$name" --arg architecture "$architecture" --arg field "$field" \
      '.artifacts[] | select(.name == $name and .architecture == $architecture) | .[$field]' \
      "$profile_lock"
  }

  case $profile in
    node)
      toolchain_url=$(artifact_value node url)
      toolchain_sha256=$(artifact_value node sha256)
      ;;
    python)
      python_source_url=$(artifact_value python-source url)
      python_source_sha256=$(artifact_value python-source sha256)
      uv_url=$(artifact_value uv url)
      uv_sha256=$(artifact_value uv sha256)
      # Older Podman/Buildah releases evaluate every stage before --target.
      # The Node stage precedes Python in the shared Containerfile, so give
      # that otherwise-unused stage its independently locked inputs as well.
      node_profile_lock="$REPOSITORY_ROOT/locks/toolchains/node.json"
      toolchain_url=$(jq -er --arg architecture "$architecture" \
        '.artifacts[] | select(.name == "node" and .architecture == $architecture) | .url' \
        "$node_profile_lock")
      toolchain_sha256=$(jq -er --arg architecture "$architecture" \
        '.artifacts[] | select(.name == "node" and .architecture == $architecture) | .sha256' \
        "$node_profile_lock")
      ;;
  esac
fi

if [[ -n $runner_archive ]]; then
  run_podman build --arch "$architecture" --timestamp 0 \
    --iidfile "$runner_stage/image.id" --file - "$runner_stage" <<'EOF'
FROM scratch
COPY mitosurunner /usr/local/bin/mitosurunner
EOF
  runner_image=$(<"$runner_stage/image.id")
  runner_image=${runner_image#sha256:}
  [[ $runner_image =~ ^[a-f0-9]{64}$ ]] || die 'invalid local runner image ID'
  runner_image="sha256:$runner_image"
fi

build_arguments=(
  --arch "$architecture"
  --pull=missing
  --file "$containerfile"
  --target "$profile"
  --tag "$image_reference"
  --build-arg "BASE_IMAGE=$base_image"
  --build-arg "RUNNER_IMAGE=$runner_image"
  --build-arg "IMAGE_ID=$image_id"
  --build-arg "TARGET_ARCH=$architecture"
  --build-arg "RUNNER_SOURCE_DIGEST=$runner_source_digest"
  --build-arg "SOURCE_REVISION=$source_revision"
  --build-arg "SOURCE_DATE_EPOCH=$source_date_epoch"
  --build-arg "LOCK_DIGEST=$lock_digest"
  --build-arg "CREATED=$created"
  --build-arg "PROFILE_REVISION=$profile_revision"
  --build-arg "CAPABILITIES_JSON=$capabilities_json"
  --build-arg "TOOLCHAINS_JSON=$toolchains_json"
)

if [[ $profile != common ]]; then
  build_arguments+=(--build-arg "PROFILE_PACKAGES=$profile_packages")
fi
case $profile in
  node)
    build_arguments+=(
      --build-arg "TOOLCHAIN_SHA256=$toolchain_sha256"
    )
    ;;
  python)
    build_arguments+=(
      --build-arg "TOOLCHAIN_SHA256=$toolchain_sha256"
      --build-arg "PYTHON_SOURCE_SHA256=$python_source_sha256"
      --build-arg "UV_SHA256=$uv_sha256"
    )
    ;;
esac

case $family in
  ubuntu)
    snapshot_url=$(jq -er --arg arch "$architecture" '.package_repositories[0].metadata[$arch].url' "$absolute_lock")
    ubuntu_snapshot=${snapshot_url#https://snapshot.ubuntu.com/ubuntu/}
    ubuntu_snapshot=${ubuntu_snapshot%%/*}
    [[ $ubuntu_snapshot =~ ^[0-9]{8}T[0-9]{6}Z$ ]] ||
      die "could not resolve Ubuntu snapshot ID from lock: $snapshot_url"

    ubuntu_suites=()
    ubuntu_checksums=()
    while IFS=$'\t' read -r suite url checksum; do
      [[ $suite =~ ^[a-z0-9-]+$ && $checksum =~ ^[0-9a-f]{64}$ ]] ||
        die 'invalid Ubuntu repository ID or digest'
      [[ $url == "https://snapshot.ubuntu.com/ubuntu/$ubuntu_snapshot/dists/$suite/InRelease" ]] ||
        die "Ubuntu repository URL does not match the locked snapshot and suite: $suite"
      ubuntu_suites+=("$suite")
      ubuntu_checksums+=("$checksum  _run_ubuntu-archive_dists_${suite}_InRelease")
    done < <(jq -r --arg arch "$architecture" '
      .package_repositories[] | [.id, .metadata[$arch].url, .metadata[$arch].sha256] | @tsv
    ' "$absolute_lock")
    (( ${#ubuntu_suites[@]} > 0 )) || die 'no Ubuntu suites in OS lock'

    ubuntu_ca_bundle=${MITOSU_BUILD_CA_BUNDLE:-${SSL_CERT_FILE:-}}
    if [[ -z $ubuntu_ca_bundle ]]; then
      for cert_bundle in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/cert.pem; do
        if [[ -s $cert_bundle ]]; then
          ubuntu_ca_bundle=$cert_bundle
          break
        fi
      done
    fi
    [[ -f $ubuntu_ca_bundle && -r $ubuntu_ca_bundle && -s $ubuntu_ca_bundle ]] ||
      die 'Ubuntu builds need a readable host CA bundle in MITOSU_BUILD_CA_BUNDLE'

    require_command python3
    ubuntu_stage=$(make_private_temp_dir ubuntu-indexes)
    python3 "$SCRIPT_DIR/stage-ubuntu-indexes.py" "$absolute_lock" "$architecture" \
      "$(ensure_build_root)/repository-metadata" "$ubuntu_stage/archives" "$ubuntu_ca_bundle"

    if [[ $profile != common ]]; then
      toolchain_cache="$(ensure_build_root)/toolchains"
      mkdir -p -- "$toolchain_cache"
      install -d -m 0755 -- "$ubuntu_stage/toolchains"
      stage_toolchain "$toolchain_url" "$toolchain_sha256" node.tar.xz
      if [[ $profile == python ]]; then
        stage_toolchain "$python_source_url" "$python_source_sha256" python.tar.xz
        stage_toolchain "$uv_url" "$uv_sha256" uv.tar.gz
      fi
      build_arguments+=(--volume "$ubuntu_stage/toolchains:/run/ubuntu-toolchains:ro")
    fi

    build_arguments+=(
      --secret "id=ubuntu_ca,src=$ubuntu_ca_bundle"
      --volume "$ubuntu_stage/archives:/run/ubuntu-archive:ro"
      --build-arg "COMMON_PACKAGES=$common_packages"
      --build-arg "UBUNTU_SNAPSHOT=$ubuntu_snapshot"
      --build-arg "UBUNTU_SUITES=$(IFS=' '; printf '%s' "${ubuntu_suites[*]}")"
      --build-arg "UBUNTU_INRELEASE_SHA256=$(printf '%s\n' "${ubuntu_checksums[@]}")"
    )
    ;;
  almalinux)
    epel_release_package=$(jq -r --arg architecture "$architecture" \
      '.packages[$architecture][] | select(startswith("epel-release-"))' "$absolute_lock")
    epel_packages=$(jq -r --arg architecture "$architecture" \
      '[.packages[$architecture][] | select(startswith("ripgrep-"))] | join(" ")' "$absolute_lock")
    common_packages=$(jq -r --arg architecture "$architecture" \
      '[.packages[$architecture][] | select((startswith("epel-release-") or startswith("ripgrep-")) | not)] | join(" ")' \
      "$absolute_lock")
    build_arguments+=(
      --build-arg "COMMON_PACKAGES=$common_packages"
      --build-arg "EPEL_RELEASE_PACKAGE=$epel_release_package"
      --build-arg "EPEL_PACKAGES=$epel_packages"
    )
    ;;
  *)
    die "unsupported distribution family: $family"
    ;;
esac

run_podman build "${build_arguments[@]}" "$REPOSITORY_ROOT"
image_digest=$(run_podman image inspect --format '{{.Id}}' "$image_reference")
build_root=$(ensure_build_root)
report_directory="$build_root/reports"
mkdir -p -- "$report_directory"
jq -n \
  --arg image_id "$image_id" \
  --arg architecture "$architecture" \
  --arg image_reference "$image_reference" \
  --arg image_digest "$image_digest" \
  --arg source_revision "$source_revision" \
  --arg runner_source_digest "$runner_source_digest" \
  --arg runner_input "$runner_input" \
  --arg profile "$profile" \
  --arg base_image "$base_image" \
  '{
    schema_version: 1,
    image_id: $image_id,
    architecture: $architecture,
    image_reference: $image_reference,
    local_image_digest: $image_digest,
    source_revision: $source_revision,
    runner_source_digest: $runner_source_digest,
    runner_input: $runner_input,
    profile: $profile,
    base_image: $base_image
  }' > "$report_directory/$image_id-$architecture-build.json"

printf '%s\n' "$image_reference"
