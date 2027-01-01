#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
umask 077

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPOSITORY_ROOT=$(cd -- "$TEST_DIR/.." && pwd -P)
# shellcheck source=scripts/lib/common.sh
source "$REPOSITORY_ROOT/scripts/lib/common.sh"

require_command jq
test_staging=$(make_private_temp_dir contract-test)
trap 'rm -rf -- "$test_staging"' EXIT
matrix="$REPOSITORY_ROOT/locks/image-matrix.json"

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

pass() {
  printf 'ok - %s\n' "$1"
}

expect_invalid() {
  local name=$1
  local filter=$2
  local candidate="$test_staging/$name.json"

  jq "$filter" "$matrix" >"$candidate"
  if "$REPOSITORY_ROOT/scripts/validate-locks.sh" --matrix "$candidate" \
      >"$test_staging/$name.stdout" 2>"$test_staging/$name.stderr"; then
    fail "$name was accepted"
  fi
  pass "$name is rejected"
}

"$REPOSITORY_ROOT/scripts/validate-locks.sh" >/dev/null
pass 'checked-in matrix validates'

validate_json_schema \
  "$REPOSITORY_ROOT/schemas/image-marker.schema.json" \
  "$REPOSITORY_ROOT/tests/common/image-marker.valid.json"
validate_json_schema \
  "$REPOSITORY_ROOT/schemas/image-set.schema.json" \
  "$REPOSITORY_ROOT/tests/common/image-set.valid.json"
pass 'marker and release-manifest fixtures validate'

"$TEST_DIR/runtime-pack-contract.sh"
"$TEST_DIR/compressed-runtime-pack-contract.sh"
"$TEST_DIR/protected-release-contract.sh"
"$TEST_DIR/runtime-pack-approval.sh"
"$TEST_DIR/publish-script-contract.sh"
"$TEST_DIR/build-root-contract.sh"

ubuntu_containerfile="$REPOSITORY_ROOT/images/ubuntu/Containerfile"
ubuntu_installer="$REPOSITORY_ROOT/images/ubuntu/install-locked-packages.sh"
[[ $(grep -Fc 'RUN --mount=type=secret,id=ubuntu_ca' "$ubuntu_containerfile") -eq 3 ]] ||
  fail 'an Ubuntu install stage lacks the build CA bundle'
[[ $(grep -Fc '/usr/local/libexec/mitosu-install-locked-packages $' "$ubuntu_containerfile") -eq 3 ]] ||
  fail 'an Ubuntu install stage bypasses the locked APT installer'
if grep -Fq 'Verify-Peer=false' "$ubuntu_containerfile" "$ubuntu_installer"; then
  fail 'Ubuntu provisioning disables HTTPS peer verification'
fi
grep -Fq 'sha256sum --check --strict' "$ubuntu_installer" ||
  fail 'the Ubuntu installer does not verify the APT metadata it fetched'
pass 'all Ubuntu builds use HTTPS and verify locked metadata before installing packages'
"$TEST_DIR/ubuntu-apt-contract.sh"

for stage in node python; do
  stage_body=$(awk -v stage="$stage" '
    $0 == "FROM common AS " stage {inside = 1; next}
    inside && /^FROM / {exit}
    inside {print}
  ' "$ubuntu_containerfile")
  grep -qx 'ARG BASE_IMAGE' <<<"$stage_body" ||
    fail "$stage stage does not import BASE_IMAGE for its provenance label"
  # The literal build-argument reference must remain in the Containerfile label.
  # shellcheck disable=SC2016
  grep -q 'dev.mitosu.base.digest="${BASE_IMAGE}"' <<<"$stage_body" ||
    fail "$stage stage does not record the locked base image"
done
pass 'profile stages retain the locked base-image provenance label'

grep -Fq 'Older Podman/Buildah releases evaluate every stage before --target' \
  "$REPOSITORY_ROOT/scripts/build-images.sh" ||
  fail 'Python builds do not account for legacy multi-stage target behavior'
python_case=$(awk '
  /^  python\)$/ {inside = 1}
  inside {print}
  inside && /^  esac$/ {exit}
' "$REPOSITORY_ROOT/scripts/build-images.sh")
# These are literal build-argument references in the script under test.
# shellcheck disable=SC2016
grep -Fq -- '--build-arg "TOOLCHAIN_SHA256=$toolchain_sha256"' <<<"$python_case" ||
  fail 'Python builds do not supply the preceding Node stage digest'
# shellcheck disable=SC2016
grep -Fq 'stage_toolchain "$toolchain_url" "$toolchain_sha256" node.tar.xz' \
  "$REPOSITORY_ROOT/scripts/build-images.sh" ||
  fail 'Ubuntu profiles do not stage the archive for the preceding Node stage'
pass 'Python builds support legacy Podman multi-stage target behavior'

for archive in node.tar.xz python.tar.xz uv.tar.gz; do
  grep -F "/run/ubuntu-toolchains/$archive | sha256sum --check --strict" "$ubuntu_containerfile" >/dev/null ||
    fail "Ubuntu workload builds do not verify the staged $archive"
done
pass 'Ubuntu workload builds verify each staged toolchain archive before extraction'

invalid_marker="$test_staging/invalid-marker.json"
jq '.tool_user.uid = 0' "$REPOSITORY_ROOT/tests/common/image-marker.valid.json" >"$invalid_marker"
if validate_json_schema "$REPOSITORY_ROOT/schemas/image-marker.schema.json" "$invalid_marker" \
    >"$test_staging/invalid-marker.stdout" 2>"$test_staging/invalid-marker.stderr"; then
  fail 'marker schema accepted root as the tool user'
fi
pass 'marker schema rejects a changed tool-user contract'

resolved="$test_staging/resolved.json"
"$REPOSITORY_ROOT/scripts/resolve-matrix.sh" --output "$resolved" >/dev/null
validate_json_schema "$REPOSITORY_ROOT/schemas/resolved-matrix.schema.json" "$resolved"

[[ $(jq '.entries | length' "$resolved") == 18 ]] || fail 'resolved matrix does not contain 18 entries'
jq -e '.entries | group_by([.image_id, .architecture]) | all(length == 1)' "$resolved" >/dev/null ||
  fail 'resolved image/architecture tuples are not unique'

expected_ids='["almalinux-10-cpp","almalinux-10-go","almalinux-10-node","almalinux-10-rust","ubuntu-26.04-cpp","ubuntu-26.04-go","ubuntu-26.04-node","ubuntu-26.04-python","ubuntu-26.04-rust"]'
jq -e --argjson expected "$expected_ids" \
  '[.entries[].image_id] | unique == $expected' "$resolved" >/dev/null ||
  fail 'resolved matrix does not contain the required nine image IDs'
pass 'nine images resolve for amd64 and arm64'

jq -e '
  .profiles
  | map(select(.id == "node" or .id == "python"))
  | length == 2 and all(.capabilities | index("curl") != null)
' "$matrix" >/dev/null ||
  fail 'ACP workload profiles do not attest the installed curl capability'
[[ $(jq -r '.profiles[] | select(.id == "node") | .revision' "$matrix") -ge 3 ]] ||
  fail 'Node profile revision was not advanced for the curl capability contract'
[[ $(jq -r '.profiles[] | select(.id == "python") | .revision' "$matrix") -ge 2 ]] ||
  fail 'Python profile revision was not advanced for the curl capability contract'
pass 'ACP workload profiles attest curl at their revised contracts'

expect_invalid unknown_field '.unexpected = true'
expect_invalid unknown_architecture '.architectures += ["ppc64le"]'
expect_invalid duplicate_distribution '.distributions += [.distributions[0]]'
expect_invalid duplicate_profile '.profiles += [.profiles[0]]'
expect_invalid duplicate_image '.images += [.images[0]]'
expect_invalid unknown_distribution_reference '.images[0].distribution = "missing-1"'
expect_invalid unknown_profile_reference '.images[0].profile = "missing"'
expect_invalid mismatched_image_id '.images[0].id = "ubuntu-26.04-wrong"'

synthetic="$test_staging/synthetic.json"
jq '
  .profiles += [{
    id: "synthetic",
    revision: 1,
    capabilities: ["shell"],
    toolchain_lock: null,
    suggested_runtime_egress: []
  }] |
  .images += [
    {id: "ubuntu-26.04-synthetic", distribution: "ubuntu-26.04", profile: "synthetic"},
    {id: "almalinux-10-synthetic", distribution: "almalinux-10", profile: "synthetic"}
  ]
' "$matrix" >"$synthetic"
"$REPOSITORY_ROOT/scripts/validate-locks.sh" --matrix "$synthetic" >/dev/null
synthetic_resolved="$test_staging/synthetic-resolved.json"
"$REPOSITORY_ROOT/scripts/resolve-matrix.sh" \
  --matrix "$synthetic" --output "$synthetic_resolved" >/dev/null
[[ $(jq '.entries | length' "$synthetic_resolved") == 22 ]] ||
  fail 'synthetic profile did not resolve through data-only matrix changes'
pass 'a synthetic profile resolves through one matrix data change'

if "$REPOSITORY_ROOT/scripts/validate-locks.sh" --build-ready \
    >"$test_staging/build-ready.stdout" 2>"$test_staging/build-ready.stderr"; then
  fail 'pending input locks were accepted as build-ready'
fi
pass 'pending locks cannot be used as build inputs'

python3 "$REPOSITORY_ROOT/tests/runner-transport-contract.py"

python3 "$REPOSITORY_ROOT/tests/native-workload-release-contract.py"

python3 "$REPOSITORY_ROOT/tests/guest-kernel-security-contract.py"
python3 "$REPOSITORY_ROOT/tests/native-worker-repair.py"
