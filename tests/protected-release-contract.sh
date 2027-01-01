#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
umask 077

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPOSITORY_ROOT=$(cd -- "$TEST_DIR/.." && pwd -P)
# shellcheck source=scripts/lib/common.sh
source "$REPOSITORY_ROOT/scripts/lib/common.sh"

staging=$(make_private_temp_dir protected-release-contract)
trap 'rm -rf -- "$staging"' EXIT

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

pass() {
  printf 'ok - %s\n' "$1"
}

policy_fixture="$staging/runtime-release-policy.json"
branch_fixture="$staging/runtime-release-branches.json"
policy_tools="$staging/policy-tools"
mkdir -m 0700 -- "$policy_tools"
cat >"$policy_tools/curl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
[[ $1 == --disable && -z ${GH_TOKEN+x} && -z ${GITHUB_TOKEN+x} ]]
case ${!#} in
  https://api.github.com/repos/mitosu-cloud/mitosu-runner-os-images/environments/runtime-release)
    [[ $POLICY_RESPONSE != unavailable ]] || exit 22
    printf '%s\n' "$POLICY_RESPONSE"
    ;;
  https://api.github.com/repos/mitosu-cloud/mitosu-runner-os-images/environments/runtime-release/deployment-branch-policies)
    [[ $BRANCH_POLICY_RESPONSE != unavailable ]] || exit 22
    printf '%s\n' "$BRANCH_POLICY_RESPONSE"
    ;;
  *) exit 1 ;;
esac
MOCK
chmod 0700 "$policy_tools/curl"
cat >"$policy_fixture" <<'JSON'
{
  "id": 24126755831,
  "name": "runtime-release",
  "can_admins_bypass": false,
  "deployment_branch_policy": {
    "protected_branches": false,
    "custom_branch_policies": true
  },
  "protection_rules": [
    {"type": "required_reviewers", "prevent_self_review": false,
      "reviewers": [{"type": "User", "reviewer": {"id": 1031878, "login": "edhemphill"}}]},
    {"type": "branch_policy"}
  ]
}
JSON
cat >"$branch_fixture" <<'JSON'
{
  "total_count": 1,
  "branch_policies": [{"id": 62842762, "name": "main", "type": "branch"}]
}
JSON
check_review_policy() {
  env -i PATH="$policy_tools:$PATH" POLICY_RESPONSE="$1" GITHUB_REF="$2" \
    BRANCH_POLICY_RESPONSE="${3-$(cat "$branch_fixture")}" \
    GITHUB_ACTOR_ID="${4-1031878}" GITHUB_ACTOR="${5-edhemphill}" \
    GITHUB_TRIGGERING_ACTOR="${6-edhemphill}" GITHUB_EVENT_NAME="${7-workflow_dispatch}" \
    GITHUB_REPOSITORY=mitosu-cloud/mitosu-runner-os-images \
    bash "$REPOSITORY_ROOT/scripts/verify-runtime-release-environment.sh"
}
check_review_policy "$(cat "$policy_fixture")" refs/heads/main >/dev/null ||
  fail 'the approved greenfield operator policy was refused'
for change in '.id = 1' 'del(.id)' '.name = "other"' \
  '.can_admins_bypass = true' 'del(.can_admins_bypass)' \
  '.deployment_branch_policy.protected_branches = true' \
  '.deployment_branch_policy.custom_branch_policies = false' \
  'del(.deployment_branch_policy)' '.protection_rules = []' \
  '.protection_rules[0].prevent_self_review = true' \
  'del(.protection_rules[0].prevent_self_review)' \
  '.protection_rules[0].reviewers = []' \
  '.protection_rules[0].reviewers[0].type = "Team"' \
  '.protection_rules[0].reviewers[0].reviewer.id = 1' \
  '.protection_rules[0].reviewers[0].reviewer.login = "x85446"' \
  '.protection_rules[0].reviewers += [{"type":"User","reviewer":{"id":2,"login":"other"}}]' \
  '.protection_rules |= map(select(.type != "branch_policy"))' \
  '.protection_rules += [{"type":"required_reviewers","prevent_self_review":false,"reviewers":[]}]'; do
  if check_review_policy "$(jq -c "$change" "$policy_fixture")" refs/heads/main >/dev/null 2>&1; then
    fail "an unapproved runtime environment policy passed: $change"
  fi
done
for change in '.total_count = 2' '.total_count = "1"' '.branch_policies = []' \
  '.branch_policies[0].id = 1' '.branch_policies[0].name = "*"' \
  '.branch_policies[0].name = "release/*"' '.branch_policies[0].type = "tag"' \
  '.branch_policies += [{"id":2,"name":"other","type":"branch"}] | .total_count = 2'; do
  if check_review_policy "$(cat "$policy_fixture")" refs/heads/main \
    "$(jq -c "$change" "$branch_fixture")" >/dev/null 2>&1; then
    fail "an unapproved runtime branch policy passed: $change"
  fi
done
for actor_id in '' 0 1031878.0 ' 1031878'; do
  if check_review_policy "$(cat "$policy_fixture")" refs/heads/main \
    "$(cat "$branch_fixture")" "$actor_id" >/dev/null 2>&1; then
    fail 'an unapproved operator identity passed the runtime policy'
  fi
done
if check_review_policy "$(cat "$policy_fixture")" refs/heads/main \
    "$(cat "$branch_fixture")" 1031878 x85446 >/dev/null 2>&1 ||
  check_review_policy "$(cat "$policy_fixture")" refs/heads/main \
    "$(cat "$branch_fixture")" 1031878 edhemphill x85446 >/dev/null 2>&1 ||
  check_review_policy "$(cat "$policy_fixture")" refs/heads/main \
    "$(cat "$branch_fixture")" 1031878 edhemphill edhemphill push >/dev/null 2>&1; then
  fail 'a different operator, rerun author or event passed the runtime policy'
fi
if check_review_policy unavailable refs/heads/main >/dev/null 2>&1 ||
  check_review_policy '{"name":"runtime-release"}' refs/heads/main >/dev/null 2>&1 ||
  check_review_policy "$(cat "$policy_fixture")$(cat "$policy_fixture")" refs/heads/main >/dev/null 2>&1 ||
  check_review_policy "$(cat "$policy_fixture")" refs/heads/main unavailable >/dev/null 2>&1 ||
  check_review_policy "$(cat "$policy_fixture")" refs/heads/main \
    "$(cat "$branch_fixture")$(cat "$branch_fixture")" >/dev/null 2>&1 ||
  check_review_policy "$(cat "$policy_fixture")" refs/heads/security/post-quantum >/dev/null 2>&1; then
  fail 'missing, ambiguous or alternate-branch runtime policy evidence passed'
fi
pass 'runtime publication requires the pinned greenfield operator and exact main-only environment'

python3 - "$REPOSITORY_ROOT/scripts/verify-openshell-driver-provenance.py" <<'PY'
import runpy
import struct
import sys

from unittest import TestCase

check_elf = runpy.run_path(sys.argv[1])['check_linux_elf']
assertions = TestCase()
for architecture, machine, foreign in [('x86_64', 62, 183), ('aarch64', 183, 62)]:
    guest = bytearray(64 + 2 * 56 + 32)
    guest[:7] = b'\x7fELF\x02\x01\x01'
    struct.pack_into('<HH', guest, 16, 2, machine)
    struct.pack_into('<QQ14xHH', guest, 24, 0x401000, 64, 56, 2)
    struct.pack_into('<IIQQ8xQQ', guest, 64, 1, 5, 176, 0x401000, 16, 16)
    check_elf(guest, 'VM fixture', architecture, static=True)
    for field, offset, value in (('<H', 18, foreign), ('<I', 120, 3), ('<H', 56, 9)):
        invalid = bytearray(guest)
        struct.pack_into(field, invalid, offset, value)
        with assertions.assertRaises(ValueError):
            check_elf(invalid, 'VM fixture', architecture, static=True)
    struct.pack_into('<I4xQ16xQ', guest, 120, 2, 176, 32)
    check_elf(guest, 'static PIE fixture', architecture, static=True)
    struct.pack_into('<q', guest, 176, 1)
    with assertions.assertRaisesRegex(ValueError, 'statically linked'):
        check_elf(guest, 'shared dependency fixture', architecture, static=True)
    with assertions.assertRaises(ValueError):
        check_elf(guest, 'libkrun fixture', architecture, shared=True)
    struct.pack_into('<H', guest, 16, 3)
    check_elf(guest, 'libkrun fixture', architecture, shared=True)
    struct.pack_into('<Q', guest, 24, 0)
    with assertions.assertRaisesRegex(ValueError, 'no executable ELF entry point'):
        check_elf(guest, 'non-executable shared object fixture', architecture)
PY
pass 'driver producer and release verifier share native Linux and static guest checks'

python3 - "$REPOSITORY_ROOT/scripts/verify-openshell-driver-provenance.py" <<'PY'
import plistlib
import runpy
import subprocess
import sys
from unittest.mock import patch

verifier = runpy.run_path(sys.argv[1])
verify = verifier['verify_darwin_signature']
fixture = verifier['ARM64_MACHO'] + bytes.fromhex('0000000002000000') + b'\0' * 16
hypervisor = 'com.apple.security.hypervisor'

for attributes in ({hypervisor: True}, {}, {hypervisor: False}, {hypervisor: 'true'}):
    with patch('subprocess.run') as codesign:
        codesign.side_effect = (
            subprocess.CompletedProcess([], 0),
            subprocess.CompletedProcess([], 0, plistlib.dumps(attributes)),
        )
        try:
            verify(fixture, 'VM fixture', require_hypervisor=True)
        except SystemExit as error:
            assert attributes.get(hypervisor) is not True
            assert 'must be signed with the Hypervisor entitlement' in str(error)
        else:
            assert attributes.get(hypervisor) is True
        assert codesign.call_args.args[0][:-1] == [
            '/usr/bin/codesign', '--display', '--xml', '--entitlements', '-',
        ]
PY
pass 'Darwin signature verification requests XML and requires a boolean Hypervisor entitlement'

source_commit=1111111111111111111111111111111111111111
source_version=0.1.0+g111111111
embedded="$staging/embedded-runtime"
mkdir -m 0700 -- "$embedded"
python3 - "$staging" "$source_version" "$REPOSITORY_ROOT/tests/common/guest-kernel.config" <<'PY'
from pathlib import Path
import gzip
import struct
import sys

staging = Path(sys.argv[1])
version = sys.argv[2].encode()
kernel_config = b"IKCFG_ST" + gzip.compress(Path(sys.argv[3]).read_bytes(), mtime=0) + b"IKCFG_ED"
(staging / "guest-kernel.bin").write_bytes(kernel_config)

def elf(payload, *, shared=False):
    header = bytearray(64 + 56)
    header[:7] = b"\x7fELF\x02\x01\x01"
    struct.pack_into("<HH", header, 16, 3 if shared else 2, 62)
    struct.pack_into("<QQ14xHH", header, 24, 0 if shared else 0x401000, 64, 56, 1)
    struct.pack_into("<IIQQ8xQQ", header, 64, 1, 5, 120, 0x401000, len(payload), len(payload))
    return header + payload

driver = staging / "openshell-driver-vm"
driver.write_bytes(elf(version))
driver.chmod(0o755)
embedded = staging / "embedded-runtime"
for name in ("libkrun.so", "libkrunfw.so.5"):
    (embedded / name).write_bytes(elf(name.encode() + (kernel_config if name == "libkrunfw.so.5" else b""), shared=True))
for name, payload in {
    "openshell-sandbox": version,
    "openshell-supervisor": version + b" --parent-liveness-stdin",
    "openshell-vm-init": b"VM init fixture",
    "umoci": b"OCI unpacker fixture",
}.items():
    (embedded / name).write_bytes(elf(payload))
(staging / "runner_vm_host").write_bytes(elf(b"separate host fixture"))
(staging / "runner_vm_host").chmod(0o755)
(staging / "libkrun").write_bytes(elf(b"separate VM library fixture", shared=True))
(staging / "libkrunfw").write_bytes(elf(b"separate VM firmware fixture" + kernel_config, shared=True))
PY
for embedded_name in \
  libkrun.so libkrunfw.so.5 openshell-sandbox openshell-supervisor openshell-vm-init umoci; do
  zstd --quiet --force "$embedded/$embedded_name" -o "$embedded/$embedded_name.zst"
  cat -- "$embedded/$embedded_name.zst" >>"$staging/openshell-driver-vm"
done
driver_sha256=$(sha256_file "$staging/openshell-driver-vm")
driver_bytes=$(wc -c <"$staging/openshell-driver-vm")
cat >"$staging/openshell-driver-vm-provenance.json" <<EOF
{
  "schema_version": 2,
  "artifact": "openshell_driver_vm",
  "clean_build_checkout": true,
  "source_repository": "https://github.com/mitosu-cloud/openshell",
  "source_branch": "mitosu-main",
  "source_commit": "$source_commit",
  "driver_version": "openshell-driver-vm $source_version",
  "driver_sha256": "$driver_sha256",
  "driver_bytes": $driver_bytes,
  "embedded_runtime": {
    "source_commit": "$source_commit",
    "source_sensitive_reused": false,
    "build_command": "tasks/scripts/vm/build-supervisor-bundle.sh --arch x86_64",
    "artifacts": [
      {
        "name": "libkrun.so.zst",
        "compressed_bytes": $(wc -c <"$embedded/libkrun.so.zst"),
        "compressed_sha256": "$(sha256_file "$embedded/libkrun.so.zst")",
        "expanded_bytes": $(wc -c <"$embedded/libkrun.so"),
        "expanded_sha256": "$(sha256_file "$embedded/libkrun.so")"
      },
      {
        "name": "libkrunfw.so.5.zst",
        "compressed_bytes": $(wc -c <"$embedded/libkrunfw.so.5.zst"),
        "compressed_sha256": "$(sha256_file "$embedded/libkrunfw.so.5.zst")",
        "expanded_bytes": $(wc -c <"$embedded/libkrunfw.so.5"),
        "expanded_sha256": "$(sha256_file "$embedded/libkrunfw.so.5")"
      },
      {
        "name": "openshell-sandbox.zst",
        "version": "openshell-sandbox $source_version",
        "compressed_bytes": $(wc -c <"$embedded/openshell-sandbox.zst"),
        "compressed_sha256": "$(sha256_file "$embedded/openshell-sandbox.zst")",
        "expanded_bytes": $(wc -c <"$embedded/openshell-sandbox"),
        "expanded_sha256": "$(sha256_file "$embedded/openshell-sandbox")"
      },
      {
        "name": "openshell-supervisor.zst",
        "version": "openshell-supervisor $source_version",
        "parent_liveness_stdin": true,
        "compressed_bytes": $(wc -c <"$embedded/openshell-supervisor.zst"),
        "compressed_sha256": "$(sha256_file "$embedded/openshell-supervisor.zst")",
        "expanded_bytes": $(wc -c <"$embedded/openshell-supervisor"),
        "expanded_sha256": "$(sha256_file "$embedded/openshell-supervisor")"
      },
      {
        "name": "openshell-vm-init.zst",
        "compressed_bytes": $(wc -c <"$embedded/openshell-vm-init.zst"),
        "compressed_sha256": "$(sha256_file "$embedded/openshell-vm-init.zst")",
        "expanded_bytes": $(wc -c <"$embedded/openshell-vm-init"),
        "expanded_sha256": "$(sha256_file "$embedded/openshell-vm-init")"
      },
      {
        "name": "umoci.zst",
        "compressed_bytes": $(wc -c <"$embedded/umoci.zst"),
        "compressed_sha256": "$(sha256_file "$embedded/umoci.zst")",
        "expanded_bytes": $(wc -c <"$embedded/umoci"),
        "expanded_sha256": "$(sha256_file "$embedded/umoci")"
      }
    ]
  }
}
EOF
digest() {
  local character=$1
  local index
  for ((index = 0; index < 64; index += 1)); do
    printf '%s' "$character"
  done
}
cat >"$staging/oci-images.json" <<EOF
[
  {
    "name": "openshell_supervisor_image",
    "reference": "ghcr.io/mitosu-cloud/openshell-supervisor@sha256:$(digest a)"
  },
  {
    "name": "openshell_sandbox_runtime_image",
    "reference": "ghcr.io/mitosu-cloud/openshell-sandbox@sha256:$(digest b)"
  },
  {
    "name": "ubuntu_26_04_node_linux_x86_64",
    "reference": "ghcr.io/mitosu-cloud/ubuntu-26.04-node@sha256:$(digest c)",
    "attestation": {
      "schema_version": 1,
      "image_id": "ubuntu-26.04-node",
      "profile_revision": 1,
      "guest_target": "linux_x86_64",
      "marker_sha256": "$(digest d)",
      "runner_protocol": "mitosu.runner.v1",
      "runner_transport": "Noise_NKpsk0+hfs_25519+MLKEM1024_ChaChaPoly_BLAKE2s",
      "runner_source_digest": "ghcr.io/mitosu-cloud/mitosurunner@sha256:$(digest e)",
      "tool_uid": 1000,
      "tool_gid": 1000,
      "capabilities": ["shell", "git", "curl", "node"],
      "toolchains": {"node": "22.22.1"}
    }
  },
  {
    "name": "ubuntu_26_04_python_linux_x86_64",
    "reference": "ghcr.io/mitosu-cloud/ubuntu-26.04-python@sha256:$(digest f)",
    "attestation": {
      "schema_version": 1,
      "image_id": "ubuntu-26.04-python",
      "profile_revision": 1,
      "guest_target": "linux_x86_64",
      "marker_sha256": "$(digest 1)",
      "runner_protocol": "mitosu.runner.v1",
      "runner_transport": "Noise_NKpsk0+hfs_25519+MLKEM1024_ChaChaPoly_BLAKE2s",
      "runner_source_digest": "ghcr.io/mitosu-cloud/mitosurunner@sha256:$(digest e)",
      "tool_uid": 1000,
      "tool_gid": 1000,
      "capabilities": ["shell", "git", "curl", "python", "uv"],
      "toolchains": {"python": "3.14.4", "uv": "0.10.8"}
    }
  }
]
EOF

linux_vm_artifacts=(
  --artifact runner_vm_host "$staging/runner_vm_host" bin/runner_vm_host true
  --artifact libkrun "$staging/libkrun" lib/libkrun.so false
  --artifact libkrunfw "$staging/libkrunfw" lib/libkrunfw.so.5 false
  --artifact libkrun_runtime_binding "$staging/libkrun_runtime_binding" bin/libkrun-runtime.json false
)
jq -n --arg worker "$(sha256_file "$staging/runner_vm_host")" \
  --arg library "$(sha256_file "$staging/libkrun")" '
    {scoped_sync_abi:1,stage_isolation_abi:1,dirty_object_limit_per_writable_device:128,
     worker_sha256:$worker,library_sha256:$library}
  ' >"$staging/libkrun_runtime_binding"
while IFS= read -r entry; do
  image_id=$(jq -er '.attestation.image_id' <<<"$entry")
  rootfs="runner_rootfs_${image_id}_x86_64"
  printf '%s\n' "$rootfs" >"$staging/$rootfs"
  jq --arg sha "$(sha256_file "$staging/$rootfs")" '
    {schema_version:1,guest_arch:"x86_64",image_reference:.reference,rootfs_sha256:$sha}
    + (.attestation | {marker_sha256,tool_uid,tool_gid})
  ' <<<"$entry" >"$staging/${rootfs}_binding"
  linux_vm_artifacts+=(
    --artifact "$rootfs" "$staging/$rootfs" "vm/$rootfs" false
    --artifact "${rootfs}_binding" "$staging/${rootfs}_binding" "vm/${rootfs}_binding" false
  )
done < <(jq -c '.[] | select(.attestation != null)' "$staging/oci-images.json")

pack="$staging/pack"
"$REPOSITORY_ROOT/scripts/assemble-runtime-pack.sh" \
  --output "$pack" \
  --pack-id fixture-linux-x86_64 \
  --target-os linux \
  --target-arch x86_64 \
  --openshell-source-revision "$source_commit" --oci-images "$staging/oci-images.json" \
  --artifact openshell_driver_vm "$staging/openshell-driver-vm" bin/openshell-driver-vm true \
  --artifact openshell_driver_vm_provenance "$staging/openshell-driver-vm-provenance.json" bin/openshell-driver-vm-provenance.json false \
  "${linux_vm_artifacts[@]}" \
  >/dev/null
# Exercise the release gate with a private copy of its reviewed source inputs.
qualified="$staging/qualified-source"
mkdir -p "$qualified"
cp -R "$REPOSITORY_ROOT/scripts" "$REPOSITORY_ROOT/schemas" "$REPOSITORY_ROOT/locks" "$qualified/"
control_lock="$qualified/locks/openshell.json"
write_control_lock() {
  jq -n --arg revision "$1" --arg supervisor "$2" --arg sandbox "$3" '
    def image($name; $digest; $a; $b):
      ("ghcr.io/mitosu-cloud/openshell-" + $name) as $repository
      | {$repository, index_digest:$digest, index_reference:($repository + "@" + $digest),
         manifests:{amd64:("sha256:" + $a * 64), arm64:("sha256:" + $b * 64)},
         provenance:{type:"github-build-provenance", attestation_id:("test-" + $name)}};
    {source_revision:$revision, release:{schema_version:1, release_tag:"test-images", source_revision:$revision,
      images:{supervisor:image("supervisor"; $supervisor; "2"; "3"),
              sandbox:image("sandbox"; $sandbox; "4"; "5")}}}
  ' >"$control_lock"
}
require_control_failure() {
  if "$qualified/scripts/validate-production-runtime-pack.sh" --pack-dir "$pack" >"$staging/control.log" 2>&1; then
    fail "accepted $1"
  fi
  grep -F -- "$2" "$staging/control.log" >/dev/null || fail "unexpected failure for $1"
}
supervisor_digest="sha256:$(digest a)"
sandbox_digest="sha256:$(digest b)"
jq -n --arg revision "$source_commit" '{source_revision:$revision,release:null}' >"$control_lock"
require_control_failure 'unpublished release' 'missing reviewed control image release'
write_control_lock "$source_commit" "$supervisor_digest" "$sandbox_digest"
jq '.release.source_revision = "2222222222222222222222222222222222222222"' "$control_lock" >"$staging/old-report.json"
cp "$staging/old-report.json" "$control_lock"
require_control_failure 'old release report' 'missing reviewed control image release'
write_control_lock "$source_commit" "" ""
require_control_failure 'unpublished control images' 'missing qualified supervisor image digest'
write_control_lock "$(printf '%040d' 2)" "$supervisor_digest" "$sandbox_digest"
require_control_failure 'different driver revision' 'differs from the qualified OpenShell source revision'
write_control_lock "$source_commit" "$sandbox_digest" "$sandbox_digest"
require_control_failure 'different supervisor image' 'differs from the qualified supervisor image'
write_control_lock "$source_commit" "$supervisor_digest" "$supervisor_digest"
require_control_failure 'different sandbox image' 'differs from the qualified sandbox image'
write_control_lock "$source_commit" "$supervisor_digest" "$sandbox_digest"
cp "$control_lock" "$staging/complete-control.json"
for edit in 'del(.release.images.supervisor.manifests)' \
            '.release.images.sandbox.manifests.arm64 = .release.images.sandbox.manifests.amd64' \
            'del(.release.images.sandbox.provenance)' \
            '.release.images.supervisor.index_reference = .release.images.sandbox.index_reference' \
            '.release.images.supervisor.repository = .release.images.sandbox.repository' \
            '.release.release_tag = "../unreviewed"' '.release.schema_version = true'; do
  jq "$edit" "$staging/complete-control.json" >"$control_lock"
  if python3 "$qualified/scripts/verify-openshell-lock.py" --allow-pending >/dev/null 2>&1; then
    fail "accepted a malformed nonempty lock: $edit"
  fi
done
jq 'del(.release.images.sandbox.manifests.arm64)' "$staging/complete-control.json" >"$control_lock"
require_control_failure 'incomplete release report' 'expected distinct sandbox AMD64 and ARM64 image digests'
cp "$staging/complete-control.json" "$control_lock"
pass 'only a pending or complete OpenShell report passes source validation and signing requires a complete report'
cp "$pack/manifest.json" "$staging/current-manifest.json"
chmod u+w "$pack/manifest.json"
jq '.openshell_source_revision = "2222222222222222222222222222222222222222"' "$staging/current-manifest.json" >"$pack/manifest.json"
require_control_failure 'different manifest revision' 'signed control image revision must match'
cp "$staging/current-manifest.json" "$pack/manifest.json"
chmod 0444 "$pack/manifest.json"
pass 'production packs require the reviewed driver revision and both exact control images'
gate_lock="$qualified/locks/runner.json"
jq '.verified_transport = null' "$gate_lock" >"$staging/test-lock.json"
cp "$staging/test-lock.json" "$gate_lock"
if "$qualified/scripts/validate-production-runtime-pack.sh" --pack-dir "$pack" >/dev/null 2>&1; then
  fail 'unqualified runner digest accepted'
fi
jq --arg profile "Noise_NKpsk0+hfs_25519+MLKEM1024_ChaChaPoly_BLAKE2s" --arg digest "sha256:$(digest f)" \
  '.verified_transport = $profile | .index_digest = $digest' "$gate_lock" >"$staging/test-lock.json"
cp "$staging/test-lock.json" "$gate_lock"
if "$qualified/scripts/validate-production-runtime-pack.sh" --pack-dir "$pack" >/dev/null 2>&1; then
  fail 'workload from a different runner digest accepted'
fi
jq --arg digest "sha256:$(digest e)" '.index_digest = $digest' "$gate_lock" >"$staging/test-lock.json"
cp "$staging/test-lock.json" "$gate_lock"
pass 'production requires the exact dual-architecture qualified runner digest'
"$qualified/scripts/validate-production-runtime-pack.sh" --pack-dir "$pack" >/dev/null
[[ $(jq -r '.schema_version' "$pack/manifest.json") == 4 ]] ||
  fail 'production assembler did not select schema version 4'
[[ $(jq '[.oci_images[] | select(.attestation != null)] | length' "$pack/manifest.json") == 2 ]] ||
  fail 'production assembler did not retain both workload attestations'
pass 'production pack assembly validates OpenShell and attested Node/Python inputs'
compressed_pack="$staging/compressed-production"
"$REPOSITORY_ROOT/scripts/assemble-runtime-pack.sh" \
  --output "$compressed_pack" --pack-id fixture-compressed-linux-x86_64 \
  --target-os linux --target-arch x86_64 --openshell-source-revision "$source_commit" --oci-images "$staging/oci-images.json" \
  --compression zstd \
  --artifact openshell_driver_vm "$staging/openshell-driver-vm" bin/openshell-driver-vm true \
  --artifact openshell_driver_vm_provenance "$staging/openshell-driver-vm-provenance.json" bin/openshell-driver-vm-provenance.json false \
  "${linux_vm_artifacts[@]}" >/dev/null
"$qualified/scripts/validate-production-runtime-pack.sh" --pack-dir "$compressed_pack" --github-release >/dev/null
if "$qualified/scripts/validate-production-runtime-pack.sh" --pack-dir "$pack" --github-release >/dev/null 2>&1; then
  fail 'GitHub Release validator accepted uncompressed source paths'
fi
pass 'production GitHub packs require compressed flat assets and preserve workload attestations'

legacy_pack="$staging/legacy-production"
cp -R "$compressed_pack" "$legacy_pack"
chmod u+w "$legacy_pack/manifest.json"
jq '.schema_version = 3 | .artifacts[] |= del(.sha512, .transport.sha512)' \
  "$compressed_pack/manifest.json" >"$legacy_pack/manifest.json"
if "$qualified/scripts/validate-production-runtime-pack.sh" --pack-dir "$legacy_pack" --github-release \
    >"$staging/legacy.log" 2>&1; then
  fail 'production validator accepted a SHA-256-only runtime pack'
fi
grep -Fq 'runtime-pack manifest requires schema version 4' "$staging/legacy.log" ||
  fail 'older pack was rejected for an unrelated reason'
pass 'protected production release requires SHA-512 artifact commitments'

linux_validator="$qualified/scripts/validate-production-runtime-pack.sh"
relabelled_pack="$staging/relabelled-production"
cp -R "$pack" "$relabelled_pack"
chmod u+w "$relabelled_pack/manifest.json"
jq '.target_arch = "aarch64"' "$pack/manifest.json" >"$relabelled_pack/manifest.json"
if "$linux_validator" --pack-dir "$relabelled_pack" >"$staging/relabelled.log" 2>&1; then
  fail 'Linux pack accepted an AMD64 executable under an ARM64 manifest'
fi
grep -Fq 'OpenShell VM driver must be a Linux aarch64 ELF' "$staging/relabelled.log" ||
  fail 'native driver mismatch was rejected for an unrelated reason'

foreign_guest="$staging/foreign-guest-production"
python3 - "$staging" "$pack" "$foreign_guest" <<'PY'
import hashlib
import json
from pathlib import Path
import shutil
import struct
import subprocess
import sys

staging, original, pack = map(Path, sys.argv[1:])
shutil.copytree(original, pack)
manifest_path = pack / "manifest.json"
manifest = json.loads(manifest_path.read_text())
entries = {item["name"]: item for item in manifest["artifacts"]}

def rewrite(name, data):
    item = entries[name]
    destination = pack / item["path"]
    destination.chmod(0o755 if item["executable"] else 0o644)
    destination.write_bytes(data)
    destination.chmod(0o555 if item["executable"] else 0o444)
    item.update(size=len(data), sha256=hashlib.sha256(data).hexdigest(),
                sha512=hashlib.sha512(data).hexdigest())

embedded = staging / "embedded-runtime"
guest = bytearray((embedded / "openshell-sandbox").read_bytes())
struct.pack_into("<H", guest, 18, 183)
compressed = subprocess.check_output(["zstd", "--quiet", "--stdout"], input=guest)
driver = (pack / entries["openshell_driver_vm"]["path"]).read_bytes()
original_guest = (embedded / "openshell-sandbox.zst").read_bytes()
assert driver.count(original_guest) == 1
driver = driver.replace(original_guest, compressed)
provenance = json.loads((pack / entries["openshell_driver_vm_provenance"]["path"]).read_bytes())
item = next(item for item in provenance["embedded_runtime"]["artifacts"]
            if item["name"] == "openshell-sandbox.zst")
item.update(compressed_bytes=len(compressed), compressed_sha256=hashlib.sha256(compressed).hexdigest(),
            expanded_bytes=len(guest), expanded_sha256=hashlib.sha256(guest).hexdigest())
provenance.update(driver_bytes=len(driver), driver_sha256=hashlib.sha256(driver).hexdigest())
rewrite("openshell_driver_vm", driver)
rewrite("openshell_driver_vm_provenance", json.dumps(provenance).encode())
manifest_path.chmod(0o644)
manifest_path.write_text(json.dumps(manifest))
PY
if "$linux_validator" --pack-dir "$foreign_guest" >"$staging/foreign-guest.log" 2>&1; then
  fail 'Linux pack accepted a rehashed ARM64 sandbox in an AMD64 driver'
fi
grep -Fq 'embedded openshell-sandbox must be a Linux x86_64 ELF' "$staging/foreign-guest.log" ||
  fail 'embedded guest mismatch was rejected for an unrelated reason'
pass 'protected Linux validation checks the actual driver and embedded guest architecture'

driver_only="$staging/linux-driver-only"
"$REPOSITORY_ROOT/scripts/assemble-runtime-pack.sh" \
  --output "$driver_only" --pack-id fixture-linux-driver-only \
  --target-os linux --target-arch x86_64 --openshell-source-revision "$source_commit" \
  --oci-images "$staging/oci-images.json" \
  --artifact openshell_driver_vm "$staging/openshell-driver-vm" bin/openshell-driver-vm true \
  --artifact openshell_driver_vm_provenance "$staging/openshell-driver-vm-provenance.json" bin/provenance.json false >/dev/null
python3 "$REPOSITORY_ROOT/scripts/verify-openshell-driver-provenance.py" "$driver_only" >/dev/null
if "$linux_validator" --pack-dir "$driver_only" >"$staging/driver-only.log" 2>&1; then
  fail 'protected Linux release accepted an OpenShell driver without the separate VM host'
fi
grep -Fq 'must contain one runner_vm_host artifact' "$staging/driver-only.log" ||
  fail 'missing Linux VM host was rejected for an unrelated reason'
pass 'protected Linux releases require the separate VM host while standalone driver checks still work'

wrong_binding_pack="$staging/linux-binding-production"
cp -R "$pack" "$wrong_binding_pack"
linux_binding=bin/libkrun-runtime.json
chmod u+w "$wrong_binding_pack/$linux_binding" "$wrong_binding_pack/manifest.json"
jq '.scoped_sync_abi = true' "$pack/$linux_binding" >"$wrong_binding_pack/$linux_binding"
binding_digests=$(runtime_artifact_digests "$wrong_binding_pack/$linux_binding")
IFS=$'\t' read -r binding_sha256 binding_sha512 <<<"$binding_digests"
jq --arg sha256 "$binding_sha256" --arg sha512 "$binding_sha512" \
  --argjson size "$(wc -c < "$wrong_binding_pack/$linux_binding")" '
    (.artifacts[] | select(.name == "libkrun_runtime_binding")) |= (.size = $size | .sha256 = $sha256 | .sha512 = $sha512)
  ' "$pack/manifest.json" >"$wrong_binding_pack/manifest.json"
if "$linux_validator" --pack-dir "$wrong_binding_pack" >"$staging/linux-binding.log" 2>&1; then
  fail 'Linux pack accepted an invalid ABI type in a rehashed library binding'
fi
grep -Fq 'libkrun runtime binding differs' "$staging/linux-binding.log" ||
  fail 'Linux binding was rejected for an unrelated reason'
pass 'protected Linux validation checks the packaged VM host and scoped library binding'

mac_pack="$staging/macos-production"
python3 - "$staging" "$mac_pack" <<'PYTHON'
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import sys

fixture, pack = map(Path, sys.argv[1:])
kernel_config = (fixture / "guest-kernel.bin").read_bytes()
pack.mkdir()
embedded = fixture / "embedded-runtime"
provenance = json.loads((fixture / "openshell-driver-vm-provenance.json").read_text())
manifest = json.loads((fixture / "current-manifest.json").read_text())
manifest.update(pack_id="fixture-macos-aarch64", target_os="macos", target_arch="aarch64", artifacts=[])

macho = bytes.fromhex("cffaedfe0c0000010000000002000000") + b"\0" * 16
macho_library = macho[:12] + struct.pack("<I", 6) + macho[16:]
def digest(data):
    return hashlib.sha256(data).hexdigest()

def write(name, data, executable=False):
    path = pack / name
    path.write_bytes(data)
    path.chmod(0o555 if executable else 0o444)
    manifest["artifacts"].append({
        "name": name, "path": name, "size": len(data), "sha256": digest(data),
        "sha512": hashlib.sha512(data).hexdigest(), "executable": executable,
    })

def write_json(name, value):
    write(name, json.dumps(value).encode())

driver_payload = macho + b"0.1.0+g111111111"
libraries = {"libkrun.so": "libkrun.dylib", "libkrunfw.so.5": "libkrunfw.5.dylib"}
for item in provenance["embedded_runtime"]["artifacts"]:
    original = item["name"].removesuffix(".zst")
    expanded = (embedded / original).read_bytes()
    if original in libraries:
        item["name"] = libraries[original] + ".zst"
        expanded = macho_library + original.encode() + (kernel_config if original == "libkrunfw.so.5" else b"")
    elif original == "openshell-supervisor":
        expanded = macho + expanded[120:]
    else:
        expanded = bytearray(expanded)
        struct.pack_into("<H", expanded, 18, 183)
    compressed = subprocess.check_output(["zstd", "--quiet", "--stdout"], input=expanded)
    item.update(compressed_bytes=len(compressed), compressed_sha256=digest(compressed),
                expanded_bytes=len(expanded), expanded_sha256=digest(expanded))
    driver_payload += compressed
provenance.update(driver_sha256=digest(driver_payload), driver_bytes=len(driver_payload))
write("openshell_driver_vm", driver_payload, True)
write_json("openshell_driver_vm_provenance", provenance)
host, libkrun = macho + b"host", macho_library + b"library"
write("runner_vm_host", host, True)
write("libkrun", libkrun)
write("libkrunfw", macho_library + b"firmware" + kernel_config)
write_json("libkrun_runtime_binding", {
    "scoped_sync_abi": 1,
    "stage_isolation_abi": 1,
    "dirty_object_limit_per_writable_device": 128,
    "worker_sha256": digest(host),
    "library_sha256": digest(libkrun),
})
for image in manifest["oci_images"]:
    if not image.get("attestation"):
        continue
    record = image["attestation"]
    image["name"] = image["name"].replace("x86_64", "aarch64")
    record["guest_target"] = "linux_aarch64"
    name = f"runner_rootfs_{record['image_id']}_aarch64"
    rootfs = name.encode()
    write(name, rootfs)
    write_json(name + "_binding", {
        "schema_version": 1,
        "guest_arch": "aarch64",
        "image_reference": image["reference"],
        "rootfs_sha256": digest(rootfs),
        **{key: record[key] for key in ("marker_sha256", "tool_uid", "tool_gid")},
    })
(pack / "manifest.json").write_text(json.dumps(manifest))
PYTHON
mac_validator="$qualified/scripts/validate-production-runtime-pack.sh"
"$mac_validator" --pack-dir "$mac_pack" --target-os macos >/dev/null
if "$mac_validator" --pack-dir "$mac_pack" >"$staging/mac-target.log" 2>&1; then
  fail 'macOS package bypassed the explicit release platform'
fi
grep -Fq 'candidate platform differs' "$staging/mac-target.log" ||
  fail 'the platform mismatch did not stop validation'
pass 'macOS validates both VM modes and requires its own release target'

mac_compressed="$staging/macos-github"
mac_artifacts=()
while IFS=$'\t' read -r name path executable; do
  mac_artifacts+=(--artifact "$name" "$mac_pack/$path" "$path" "$executable")
done < <(jq -r '.artifacts[] | [.name, .path, .executable] | @tsv' "$mac_pack/manifest.json")
jq '.oci_images' "$mac_pack/manifest.json" >"$staging/macos-images.json"
"$REPOSITORY_ROOT/scripts/assemble-runtime-pack.sh" \
  --output "$mac_compressed" --pack-id fixture-github-macos-aarch64 \
  --target-os macos --target-arch aarch64 --openshell-source-revision "$source_commit" \
  --oci-images "$staging/macos-images.json" --compression zstd "${mac_artifacts[@]}" >/dev/null
"$mac_validator" --pack-dir "$mac_compressed" --target-os macos --github-release >/dev/null
pass 'macOS release proof covers the compressed artifact bytes'

python3 - "$REPOSITORY_ROOT/scripts/verify-openshell-driver-provenance.py" "$mac_compressed" "$staging/guest-kernel.bin" <<'PY'
from pathlib import Path
import plistlib
import runpy
import struct
import subprocess
import sys
from unittest.mock import patch

script, pack, kernel_path = sys.argv[1:]
kernel_config = Path(kernel_path).read_bytes()
verifier = runpy.run_path(script)
macho = verifier['ARM64_MACHO'] + bytes.fromhex('0000000002000000') + b'\0' * 16
macho_library = macho[:12] + struct.pack('<I', 6) + macho[16:]
libraries = {
    macho_library + b'library': 'libkrun',
    macho_library + b'firmware' + kernel_config: 'libkrunfw',
    macho_library + b'libkrun.so': 'embedded libkrun.dylib',
    macho_library + b'libkrunfw.so.5' + kernel_config: 'embedded libkrunfw.5.dylib',
    macho + b'0.1.0+g111111111 --parent-liveness-stdin': 'embedded openshell-supervisor',
}

for denied in (None, *libraries):
    checked = []

    def codesign(args, **kwargs):
        if args[1] == '--verify':
            assert args[-2] == '=' + verifier['DEVELOPER_ID_REQUIREMENT']
            binary = Path(args[-1]).read_bytes()
            checked.append(binary)
            return subprocess.CompletedProcess(args, int(binary == denied))
        assert args[1:-1] == ['--display', '--xml', '--entitlements', '-']
        return subprocess.CompletedProcess(args, 0, plistlib.dumps({'com.apple.security.hypervisor': True}))

    with patch('sys.argv', [script, pack, '--verify-darwin-signatures']), \
            patch('platform.system', return_value='Darwin'), patch('platform.machine', return_value='arm64'), \
            patch('subprocess.run', side_effect=codesign):
        try:
            verifier['main']()
        except SystemExit as error:
            assert denied is not None
            assert str(error) == f'error: {libraries[denied]} must have a valid Tlaloc Developer ID signature'
        else:
            assert denied is None and len(checked) == 7 and libraries.keys() <= set(checked)
PY
pass 'native release verifies signatures on standalone components and the embedded supervisor and libraries'

cp "$mac_pack/manifest.json" "$staging/mac-manifest.json"
darwin_binding=libkrun_runtime_binding
cp "$mac_pack/$darwin_binding" "$staging/darwin-binding.json"
chmod u+w "$mac_pack/$darwin_binding"
jq '.worker_sha256 = ("f" * 64)' "$staging/darwin-binding.json" >"$mac_pack/$darwin_binding"
binding_digests=$(runtime_artifact_digests "$mac_pack/$darwin_binding")
IFS=$'\t' read -r binding_sha256 binding_sha512 <<<"$binding_digests"
jq --arg name "$darwin_binding" --arg sha256 "$binding_sha256" --arg sha512 "$binding_sha512" \
  --argjson size "$(wc -c <"$mac_pack/$darwin_binding")" '
    (.artifacts[] | select(.name == $name)) |= (.sha256 = $sha256 | .sha512 = $sha512 | .size = $size)
  ' "$staging/mac-manifest.json" > "$mac_pack/manifest.json"
if "$mac_validator" --pack-dir "$mac_pack" --target-os macos >"$staging/mac-binding.log" 2>&1; then
  fail 'macOS pack accepted a binding for different VM worker bytes'
fi
grep -Fq 'libkrun runtime binding differs' "$staging/mac-binding.log" ||
  fail 'native VM binding rejection failed for an unrelated reason'
pass 'macOS native VM binding must name the actual packaged host'

missing_provenance_pack="$staging/missing-provenance"
"$REPOSITORY_ROOT/scripts/assemble-runtime-pack.sh" \
  --output "$missing_provenance_pack" --pack-id fixture-missing-provenance-linux-x86_64 \
  --target-os linux --target-arch x86_64 --openshell-source-revision "$source_commit" --oci-images "$staging/oci-images.json" \
  --artifact openshell_driver_vm "$staging/openshell-driver-vm" bin/openshell-driver-vm true >/dev/null
if "$qualified/scripts/validate-production-runtime-pack.sh" \
    --pack-dir "$missing_provenance_pack" >/dev/null 2>&1; then
  fail 'production validator accepted a driver without embedded-runtime provenance'
fi
stale_provenance="$staging/stale-provenance.json"
jq '.embedded_runtime.source_commit = "2222222222222222222222222222222222222222"' \
  "$staging/openshell-driver-vm-provenance.json" >"$stale_provenance"
stale_provenance_pack="$staging/stale-provenance-pack"
"$REPOSITORY_ROOT/scripts/assemble-runtime-pack.sh" \
  --output "$stale_provenance_pack" --pack-id fixture-stale-provenance-linux-x86_64 \
  --target-os linux --target-arch x86_64 --openshell-source-revision "$source_commit" --oci-images "$staging/oci-images.json" \
  --artifact openshell_driver_vm "$staging/openshell-driver-vm" bin/openshell-driver-vm true \
  --artifact openshell_driver_vm_provenance "$stale_provenance" bin/openshell-driver-vm-provenance.json false >/dev/null
if "$qualified/scripts/validate-production-runtime-pack.sh" \
    --pack-dir "$stale_provenance_pack" >/dev/null 2>&1; then
  fail 'production validator accepted a mismatched embedded-runtime source commit'
fi
pass 'production validation proves embedded driver bytes and rejects stale source provenance'


printf 'undeclared\n' >"$pack/extra.txt"
if "$REPOSITORY_ROOT/scripts/verify-runtime-pack-candidate.sh" --pack-dir "$pack" \
    >"$staging/extra.stdout" 2>"$staging/extra.stderr"; then
  fail 'candidate verifier accepted an undeclared file'
fi
rm -- "$pack/extra.txt"
pass 'candidate verifier rejects undeclared pack files'

COPYFILE_DISABLE=1 tar -C "$staging" -czf "$staging/candidate.tar.gz" pack
"$REPOSITORY_ROOT/scripts/extract-runtime-pack-candidate.py" \
  "$staging/candidate.tar.gz" "$staging/extracted"
"$qualified/scripts/validate-production-runtime-pack.sh" \
  --pack-dir "$staging/extracted/pack" >/dev/null
[[ -x $staging/extracted/pack/bin/openshell-driver-vm ]] ||
  fail 'candidate extraction lost the driver executable bit'
pass 'candidate extractor preserves the validated pack contract'

mkdir -p "$staging/unsafe/pack"
chmod 0700 "$staging/unsafe" "$staging/unsafe/pack"
cp -- "$pack/manifest.json" "$staging/unsafe/pack/manifest.json"
ln -s /etc/passwd "$staging/unsafe/pack/escape"
COPYFILE_DISABLE=1 tar -C "$staging/unsafe" -czf "$staging/unsafe.tar.gz" pack
if "$REPOSITORY_ROOT/scripts/extract-runtime-pack-candidate.py" \
    "$staging/unsafe.tar.gz" "$staging/unsafe-extracted" \
    >"$staging/unsafe.stdout" 2>"$staging/unsafe.stderr"; then
  fail 'candidate extractor accepted a symlink'
fi
pass 'candidate extractor rejects links and special archive members'
mkdir -p "$staging/mock-bin"
cat >"$staging/mock-bin/gh" <<'MOCK'
#!/usr/bin/env bash
if [[ "$*" == *'--jq .size'* ]]; then
  printf '17\n'
else
  printf 'candidate fixture'
fi
MOCK
chmod 0755 "$staging/mock-bin/gh"
GITHUB_REPOSITORY=mitosu-cloud/mitosu-runner-os-images PATH="$staging/mock-bin:$PATH" \
  "$REPOSITORY_ROOT/scripts/download-runtime-pack-candidate.sh" \
    https://api.github.com/repos/mitosu-cloud/mitosu-runner-os-images/releases/assets/123 \
    "$staging/downloaded-candidate"
[[ $(<"$staging/downloaded-candidate") == 'candidate fixture' ]] || fail 'draft candidate bytes changed'
if GITHUB_REPOSITORY=mitosu-cloud/mitosu-runner-os-images PATH="$staging/mock-bin:$PATH" \
  "$REPOSITORY_ROOT/scripts/download-runtime-pack-candidate.sh" \
    https://api.github.com/repos/mitosu-cloud/mitosu-runner-os-images/releases/assets/123/extra \
    "$staging/invalid-candidate" >/dev/null 2>&1; then
  fail 'draft candidate downloader accepted a malformed asset ID'
fi
[[ ! -e $staging/invalid-candidate ]] || fail 'failed candidate download retained output'
pass 'draft candidate staging authenticates only exact same-repository GitHub asset URLs'


export MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY="$staging/pq.der"
openssl genpkey -algorithm ML-DSA-87 -out "$staging/pq.pem"
openssl pkey -in "$staging/pq.pem" -pubout -outform DER -out "$MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY"
openssl genpkey -algorithm ED25519 -out "$staging/pages-signing-key.pem" 2>/dev/null
prior_pack="$staging/prior-pack"
current_pack="$staging/current-pack"
for pages_pack_id in pages-prior-linux-x86_64 pages-current-linux-x86_64; do
  pages_pack="$current_pack"
  if [[ $pages_pack_id == pages-prior-linux-x86_64 ]]; then
    pages_pack="$prior_pack"
  fi
  "$REPOSITORY_ROOT/scripts/assemble-runtime-pack.sh" \
    --output "$pages_pack" \
    --pack-id "$pages_pack_id" \
    --target-os linux \
    --target-arch x86_64 \
    --openshell-source-revision "$source_commit" --oci-images "$staging/oci-images.json" \
    --artifact openshell_driver_vm "$staging/openshell-driver-vm" bin/openshell-driver-vm true \
    >/dev/null
  signing=(
    --pack-dir "$pages_pack"
    --private-key "$staging/pages-signing-key.pem" --ml-dsa-87-private-key "$staging/pq.pem"
    --source "https://mitosu-cloud.github.io/mitosu-runner-os-images/runtime-packs/$pages_pack_id/"
  )
  if [[ $pages_pack == "$current_pack" ]]; then
    if "$REPOSITORY_ROOT/scripts/sign-runtime-pack.sh" "${signing[@]}" \
        --approved-manifest-sha512 "$(printf '%0128d' 0)" >"$staging/wrong-digest.log" 2>&1; then
      fail 'protected signing accepted an unapproved manifest digest'
    fi
    grep -Fq 'manifest does not match the approved SHA-512 digest' "$staging/wrong-digest.log" ||
      fail 'signing rejected the manifest for an unrelated reason'
    [[ ! -e $pages_pack/manifest.sig && ! -e $pages_pack/manifest.ml-dsa-87.sig ]] ||
      fail 'signing left an output for an unapproved manifest digest'
    approved=$(openssl dgst -sha512 -r "$pages_pack/manifest.json")
    signing+=(--approved-manifest-sha512 "${approved%% *}")
  fi
  "$REPOSITORY_ROOT/scripts/sign-runtime-pack.sh" "${signing[@]}" >/dev/null
done
pass 'protected signing uses the approved manifest bytes for both signatures'
workflow="$REPOSITORY_ROOT/.github/workflows/runtime-pack-release.yml"
fixture_root="$staging/assembly"
mkdir -p -- "$fixture_root/input" "$fixture_root/release-state/candidate" "$fixture_root/qualified"
"$REPOSITORY_ROOT/scripts/assemble-runtime-pack.sh" \
  --output "$fixture_root/input/pack" --pack-id detached-linux-x86_64 --target-os linux --target-arch x86_64 \
  --compression zstd --openshell-source-revision "$source_commit" --oci-images "$staging/oci-images.json" \
  --artifact openshell_driver_vm "$staging/openshell-driver-vm" bin/openshell-driver-vm true >/dev/null
COPYFILE_DISABLE=1 tar -cf "$fixture_root/release-state/candidate/unsigned.tar" -C "$fixture_root/input" pack
qualified="$fixture_root/qualified"
cp -- "$fixture_root/input/pack/manifest.json" "$qualified/manifest.json"
approved=$(openssl dgst -sha512 -r "$qualified/manifest.json")
detached=(--manifest-only --pack-dir "$qualified" --private-key "$staging/pages-signing-key.pem"
          --ml-dsa-87-private-key "$staging/pq.pem" --source https://github.com/mitosu-cloud/runtime-fixture/releases/download/fixture/)
if "$REPOSITORY_ROOT/scripts/sign-runtime-pack.sh" "${detached[@]}" >"$staging/detached-no-approval.log" 2>&1; then
  fail 'manifest-only signing accepted a missing approval digest'
fi
grep -Fq 'manifest-only signing requires an approved manifest SHA-512' "$staging/detached-no-approval.log"
"$REPOSITORY_ROOT/scripts/sign-runtime-pack.sh" "${detached[@]}" \
  --approved-manifest-sha512 "${approved%% *}" >/dev/null
[[ ! -e $qualified/bin ]] || fail 'manifest-only signing staged payloads beside the manifest'
mkdir -- "$fixture_root/release" "$fixture_root/release-state/signatures"
ln -s -- "$REPOSITORY_ROOT/scripts" "$fixture_root/scripts"
for name in manifest.sig manifest.ml-dsa-87.sig ed25519-public-key.hex release-handoff.json; do
  cp -- "$qualified/$name" "$fixture_root/release-state/signatures/$name"
done
cp -- "$qualified/ed25519-public-key.hex" "$fixture_root/release/runtime-pack-ed25519-public-key.hex"
qualification_archive="$fixture_root/release-state/candidate/unsigned.tar"
digests=$(runtime_artifact_digests "$qualification_archive")
IFS=$'\t' read -r candidate_sha256 candidate_sha512 <<< "$digests"
assembly_step=$(awk '
  /^      - name: Authenticate the archive and assemble the signed pack$/ { selecting=1; next }
  selecting && /^      - name:/ { exit }
  selecting && /^        run: \|$/ { reading=1; next }
  reading && /^          / { print substr($0, 11) }
' "$workflow")
test -n "$assembly_step" || fail 'missing runtime assembly step'
reassemble() {
  (
    cd "$fixture_root"
    CANDIDATE_SHA256="$candidate_sha256" CANDIDATE_SHA512="$1" \
      PACK_PIN_B64="$(openssl base64 -A -in "$staging/pq.der")" RELEASE_STAGING="$fixture_root/release-state" \
      GITHUB_RUN_ATTEMPT=1 GITHUB_OUTPUT="$fixture_root/assembly-output" \
      bash --noprofile --norc -euo pipefail -c "$assembly_step"
  )
}
if reassemble "$(printf '%0128d' 0)" >"$staging/detached-wrong-archive.log" 2>&1; then
  fail 'runtime assembly accepted the wrong approved archive digest'
fi
[[ ! -e $fixture_root/release-state/source && ! -e $fixture_root/assembly-output ]] ||
  fail 'runtime assembly wrote output for a mismatched archive'
cp -- "$qualification_archive" "$fixture_root/retry.tar"
detached_proof="$fixture_root/release-state/signatures/manifest.ml-dsa-87.sig"
chmod u+w -- "$detached_proof"
python3 - "$detached_proof" <<'PYTHON'
from pathlib import Path
import sys

signature = Path(sys.argv[1])
value = signature.read_bytes()
signature.write_bytes(bytes([value[0] ^ 1]) + value[1:])
PYTHON
if reassemble "$candidate_sha512" >"$staging/detached-invalid-signature.log" 2>&1; then
  fail 'runtime assembly accepted a changed detached signature'
fi
grep -Fq 'ML-DSA-87 signature is invalid' "$staging/detached-invalid-signature.log"
[[ ! -e $fixture_root/assembly-output ]] || fail 'runtime assembly staged an invalid signed bundle'
rm -rf -- "$fixture_root/release-state/source"
mv -- "$fixture_root/retry.tar" "$qualification_archive"
install -m 0400 -- "$qualified/manifest.ml-dsa-87.sig" "$detached_proof"
reassemble "$candidate_sha512" >/dev/null
grep -Fxq 'artifact=runtime-pack-signed-1' "$fixture_root/assembly-output"
(
  cd "$fixture_root/release-state/source/pack"
  sha256sum --check --strict SHA256SUMS >/dev/null
)
pass 'detached signing requires approval and the assembled pack verifies both signatures'

pages_public_key=$(tr -d '[:space:]' < "$current_pack/ed25519-public-key.hex")
prior_release_name=runtime-pack-pages-prior-linux-x86_64
prior_release_dir="$staging/prior-releases/$prior_release_name"
prior_archive_root="$staging/prior-archive-root"
mkdir -p "$prior_release_dir" "$prior_archive_root"
cp -a -- "$prior_pack" "$prior_archive_root/pack"
COPYFILE_DISABLE=1 tar -C "$prior_archive_root" -czf "$prior_release_dir/$prior_release_name.tar.gz" pack
printf '%s  %s\n' \
  "$(sha256_file "$prior_release_dir/$prior_release_name.tar.gz")" \
  "$prior_release_name.tar.gz" > "$prior_release_dir/SHA256SUMS"
pages_site="$staging/pages-site"
"$REPOSITORY_ROOT/scripts/stage-runtime-pack-pages.sh" \
  --site-dir "$pages_site" \
  --current-pack "$current_pack" \
  --prior-releases-dir "$staging/prior-releases" \
  --public-key "$pages_public_key" >/dev/null
[[ -f $pages_site/runtime-packs/pages-prior-linux-x86_64/manifest.sig ]] ||
  fail 'Pages staging omitted a prior immutable runtime pack'
[[ -f $pages_site/runtime-packs/pages-current-linux-x86_64/manifest.sig ]] ||
  fail 'Pages staging omitted the current runtime pack'
pass 'Pages staging preserves prior signed packs beside the current release'

awk '
  /^  [a-z-]+:$/ { job = $1; sub(/:$/, "", job) }
  /scripts\/install-pinned-openssl.sh / { openssl[job] = NR }
  /^[[:space:]]+make test$/ { validation = openssl["validate-candidate"] > 0 && job == "validate-candidate" }
  /name: Verify independent approval before signing/ {
    signing = openssl["sign-runtime-pack"] > 0 && job == "sign-runtime-pack"
  }
  /name: Reverify signed release bytes/ {
    publication = openssl["publish-release"] > 0 && job == "publish-release"
  }
  END { exit !(validation && signing && publication) }
' "$workflow" || fail 'protected Linux jobs must install pinned OpenSSL before checking release proofs'
pass 'protected Linux jobs share the pinned OpenSSL installer'
awk '
  /runner-lock-proof.sh verify/ && !signing { runner_lock = NR }
  /verify-linux-rootfs/ && /--runner-lock "\$runner_lock"/ { linux_disks = NR }
  /verify-runtime-image-provenance.sh/ { provenance = NR }
  /verify-runner-images.py verify-pack[[:space:]]/ { contents = NR }
  /name: Sign and verify the approved manifest/ { signing = NR }
  END { exit !(runner_lock > 0 && linux_disks > runner_lock && provenance > linux_disks &&
               contents > provenance && signing > contents) }
' "$workflow" || fail 'protected signing must verify provenance, Linux guest disks and packaged runner bytes'
mkdir -m 0700 "$staging/provenance-bin" "$staging/provenance-fixture"
cat >"$staging/provenance-bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ $1 == attestation && $2 == verify ]]
[[ $4 == --repo && $6 == --signer-workflow ]]
[[ $7 == "$5/.github/workflows/"* ]]
printf '%s %s\n' "$3" "$7" >> "$FIXTURE_PROVENANCE_CALLS"
case "$3" in
  oci://ghcr.io/mitosu-cloud/runner-os@*)
    [[ $7 == mitosu-cloud/mitosu-runner-os-images/.github/workflows/self-hosted-publish.yml ]]
    ;;
  oci://ghcr.io/mitosu-cloud/openshell-supervisor@*)
    [[ $7 == mitosu-cloud/mitosu-runner-os-images/.github/workflows/openshell-control-images.yml ]]
    ;;
  oci://ghcr.io/mitosu-cloud/openshell-sandbox@*)
    [[ $7 == mitosu-cloud/openshell/.github/workflows/mitosu-runtime-images.yml ]]
    ;;
  *) exit 1 ;;
esac
shift 7
if [[ $1 == --source-ref ]]; then
  [[ $2 == "${FIXTURE_PROVENANCE_REF:-refs/heads/main}" ]]
  shift 2
fi
[[ $# == 2 && $1 == --predicate-type && $2 == https://slsa.dev/provenance/v1 ]]
[[ ${FIXTURE_PROVENANCE_ALLOWED:-true} == true ]]
EOF
chmod 0700 "$staging/provenance-bin/gh"
cat >"$staging/provenance-bin/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ $1 == buildx && $2 == imagetools && $3 == inspect ]]
case "$4" in
  ghcr.io/mitosu-cloud/openshell-supervisor@sha256:*|ghcr.io/mitosu-cloud/openshell-sandbox@sha256:*) ;;
  *) exit 1 ;;
esac
image=${4#ghcr.io/mitosu-cloud/openshell-}
component=${image%@*}
case "$component" in
  supervisor) index=a; x86=2; arm=3 ;;
  sandbox) index=b; x86=4; arm=5 ;;
  *) exit 1 ;;
esac
amd64="sha256:$(printf '%064d' 0 | tr 0 "$x86")"
arm64="sha256:$(printf '%064d' 0 | tr 0 "$arm")"
if [[ $5 == --raw ]]; then
  [[ $# -eq 5 && $4 == *@sha256:"$(printf '%064d' 0 | tr 0 "$index")" ]]
  if [[ ${FIXTURE_CONTROL_LAYOUT:-} == repeated ]]; then arm64=$amd64; fi
  jq -n --arg amd64 "$amd64" --arg arm64 "$arm64" --arg layout "${FIXTURE_CONTROL_LAYOUT:-}" '
    {schemaVersion:2, mediaType:"application/vnd.oci.image.index.v1+json",
     manifests: ([{platform:{os:"linux",architecture:"amd64"}, digest:$amd64},
                  {platform:{os:"linux",architecture:"arm64"}, digest:$arm64}]
                | if $layout == "single" then .[:1] elif $layout == "reverse" then reverse else . end
                | map(. + {mediaType:"application/vnd.oci.image.manifest.v1+json"}))}
  '
else
  [[ $# -eq 6 && $5 == --format && $6 == '{{json .Image}}' ]]
  case "${4##*@}" in
    "$amd64") arch=amd64 ;;
    "$arm64") arch=arm64 ;;
    *) exit 1 ;;
  esac
  revision=$FIXTURE_CONTROL_REVISION
  if [[ ${FIXTURE_CONTROL_STALE:-} == "$component/$arch" ]]; then
    revision=2222222222222222222222222222222222222222
  fi
  jq -n --arg architecture "$arch" --arg revision "$revision" '
    {os:"linux", $architecture, config:{Labels:{"org.opencontainers.image.revision":$revision,
      "org.opencontainers.image.source":"https://github.com/mitosu-cloud/openshell"}}}
  '
fi
EOF
chmod 0700 "$staging/provenance-bin/docker"
fixture_provenance_calls="$staging/provenance-calls"
provenance_manifest="$staging/provenance-fixture/manifest.json"
digest=$(printf '%064d' 1)
provenance_revision=$(jq -er '.source_revision' "$REPOSITORY_ROOT/locks/openshell.json")
write_control_lock "$provenance_revision" "$supervisor_digest" "$sandbox_digest"
jq -n --arg digest "$digest" --slurpfile lock "$control_lock" '
  {openshell_source_revision:$lock[0].source_revision, oci_images:
    ([{reference:("ghcr.io/mitosu-cloud/runner-os@sha256:" + $digest)}]
     + [$lock[0].release.images[] | {reference:.index_reference}])}
' >"$provenance_manifest"
fixture_verifier="$staging/qualified-source/scripts/verify-runtime-image-provenance.sh"
run_provenance_fixture() {
  if [[ $# -eq 0 ]]; then set -- "$staging/provenance-fixture"; fi
  PATH="$staging/provenance-bin:$PATH" FIXTURE_PROVENANCE_CALLS="$fixture_provenance_calls" \
    FIXTURE_CONTROL_REVISION="$provenance_revision" "$fixture_verifier" "$@"
}
run_provenance_fixture || fail 'approved producer provenance was rejected'
[[ $(wc -l < "$fixture_provenance_calls") -eq 4 ]] ||
  fail 'producer provenance verification did not check each image and the alternate control workflow'
cp "$control_lock" "$staging/expected-lock.json"
jq '.release' "$control_lock" >"$staging/report.json"
jq '.release = null' "$staging/expected-lock.json" >"$control_lock"
cp "$control_lock" "$staging/pending-lock.json"
if run_provenance_fixture >"$staging/provenance.log" 2>&1; then
  fail 'accepted a pending lock during pack qualification'
fi
FIXTURE_CONTROL_LAYOUT=reverse run_provenance_fixture --control-report "$staging/report.json" >"$staging/proposed.json"
cmp "$control_lock" "$staging/pending-lock.json" || fail 'report verification wrote to the source lock'
jq -e --slurpfile expected "$staging/expected-lock.json" '. == $expected[0]' "$staging/proposed.json" >/dev/null ||
  fail 'report verification changed the tested digests'
for edit in '.source_revision = "2222222222222222222222222222222222222222"' \
            '.images.sandbox.manifests.arm64 = .images.supervisor.manifests.arm64' \
            'del(.images.supervisor.provenance.attestation_id)'; do
  jq "$edit" "$staging/report.json" >"$staging/invalid.json"
  if run_provenance_fixture --control-report "$staging/invalid.json" >"$staging/rejected.json" 2>/dev/null ||
       [[ -s $staging/rejected.json ]]; then
    fail "produced a lock from an invalid report: $edit"
  fi
done
if FIXTURE_PROVENANCE_ALLOWED=false run_provenance_fixture --control-report "$staging/report.json" \
     >"$staging/rejected.json" 2>/dev/null || [[ -s $staging/rejected.json ]]; then
  fail 'produced a lock without verified build provenance'
fi
cp "$staging/proposed.json" "$control_lock"
pass 'report review emits the proposed lock only after both indexes and their provenance pass'
for pair in supervisor/amd64 supervisor/arm64 sandbox/amd64 sandbox/arm64; do
  jq --arg pair "$pair" '
    ($pair | split("/")) as $id
    | .release.images[$id[0]].manifests[$id[1]] = ("sha256:" + "9" * 64)
  ' "$staging/proposed.json" >"$control_lock"
  if run_provenance_fixture >"$staging/provenance.log" 2>&1; then
    fail "accepted a different tested manifest for $pair"
  fi
  grep -Fq "linux/${pair#*/} control image differs from the tested manifest" "$staging/provenance.log" ||
    fail "rejected $pair for an unrelated reason"
done
cp "$staging/proposed.json" "$control_lock"
pass 'both architectures of each control index must match the smoke-tested digests'
for stale in supervisor/amd64 sandbox/arm64; do
  if FIXTURE_CONTROL_STALE="$stale" run_provenance_fixture >"$staging/provenance.log" 2>&1; then
    fail "accepted an attested $stale from a different OpenShell revision"
  fi
  grep -Fq "linux/${stale#*/} control image does not match the locked OpenShell source" "$staging/provenance.log" ||
    fail "rejected stale $stale for an unrelated reason"
done
for layout in single repeated; do
  if FIXTURE_CONTROL_LAYOUT="$layout" run_provenance_fixture >"$staging/provenance.log" 2>&1; then
    fail "accepted an attested control index with $layout architecture digests"
  fi
  grep -Fq 'control image index must contain distinct Linux AMD64 and ARM64 manifests' "$staging/provenance.log" ||
    fail "rejected the $layout control index for an unrelated reason"
done
pass 'both attested control images must carry the locked OpenShell revision on both architectures'
if FIXTURE_PROVENANCE_ALLOWED=false run_provenance_fixture; then
  fail 'runtime image provenance verification tolerated a rejected producer'
fi
cp "$provenance_manifest" "$staging/provenance-original.json"
jq '.openshell_source_revision = "2222222222222222222222222222222222222222"' \
  "$staging/provenance-original.json" > "$provenance_manifest"
if run_provenance_fixture >"$staging/provenance.log" 2>&1; then
  fail 'accepted a control image manifest revision that differs from the source lock'
fi
grep -Fq 'control image manifest revision does not match the OpenShell source lock' "$staging/provenance.log" ||
  fail 'rejected the mismatched source lock for an unrelated reason'
for image in runner-os openshell-supervisor openshell-sandbox; do
  jq -e --arg image "$image" '
    .oci_images |= map(select(.reference | startswith("ghcr.io/mitosu-cloud/" + $image + "@")))
    | select((.oci_images | length) == 1)
  ' "$staging/provenance-original.json" > "$provenance_manifest"
  for source_ref in refs/heads/security/post-quantum refs/tags/runtime-image; do
    if FIXTURE_PROVENANCE_REF="$source_ref" run_provenance_fixture >/dev/null 2>&1; then
      fail "runtime image provenance accepted $image from $source_ref"
    fi
  done
done
for ref in 'ghcr.io/mitosu-cloud/runner-os:latest' \
           "ghcr.io/mitosu-cloud/other@sha256:$digest"; do
  jq -n --arg ref "$ref" '{oci_images: [{reference: $ref}]}' > "$provenance_manifest"
  if run_provenance_fixture >/dev/null 2>&1; then
    fail 'runtime image provenance verification accepted a mutable or unrecognized image'
  fi
done
jq '.oci_images += [{reference: null}]' "$staging/provenance-original.json" > "$provenance_manifest"
if run_provenance_fixture >/dev/null 2>&1; then
  fail 'runtime image provenance verification ignored an invalid image reference'
fi
pass 'runtime image provenance is restricted to the approved producer workflows on main'

stage_workflow="$REPOSITORY_ROOT/.github/workflows/stage-runtime-pack-candidate.yml"
publish_workflow="$REPOSITORY_ROOT/.github/workflows/self-hosted-publish.yml"
control_workflow="$REPOSITORY_ROOT/.github/workflows/openshell-control-images.yml"
awk '
  /bash scripts\/verify-runtime-control-tls[.]sh/ { tls = NR }
  /name: Build exact runtime binaries/ { build = NR }
  /--output "type=image,name=[$]repository,push=true,push-by-digest=true,name-canonical=true"/ { push = NR }
  /name: Smoke-test exact architecture digests/ { smoke = NR; testing = 1 }
  /name: Upload smoke-tested digests/ { upload = NR; testing = 0 }
  testing && /docker pull / { pull = NR }
  testing && /[.]Config[.]Entrypoint == / { entrypoint = NR }
  testing && /docker cp .* cmp / { compare_binary = NR }
  testing && /docker run --rm --pull=never --network=none --read-only --cap-drop ALL/ { execute = NR }
  /[.]source_revision == [$]source_revision/ { verify_source = NR }
  /imagetools create --dry-run/ { preview = NR }
  /verify_index .* < / { check_preview = NR }
  /oras manifest push "[$]repository@[$]index_digest"/ { publish = NR }
  /oras manifest fetch "[$]repository@[$]index_digest"/ { readback = NR }
  /cmp .*registry[.]json/ { compare = NR }
  /imagetools create --tag|--tag |--push[[:space:]]*\\|[$]repository:[$]RELEASE_TAG/ { tag_write = NR }
  END { exit !(tls && tls < build && build < push && push < smoke &&
               smoke < pull && pull < entrypoint && entrypoint < compare_binary &&
               compare_binary < execute && execute < upload && upload < verify_source &&
               verify_source < preview && preview < check_preview && check_preview < publish &&
               publish < readback && readback < compare && !tag_write) }
' "$control_workflow" || fail 'control images must verify executable bytes before running and read back the tested indexes'
pass 'control image indexes are qualified by digest before publication'
for definition in "$REPOSITORY_ROOT"/.github/workflows/*.yml; do
  awk '/^[[:space:]]*runs-on:/ && !/runs-on: \[self-hosted, / { exit 1 }' "$definition" ||
    fail "workflow must explicitly select self-hosted workers: $definition"
done
pass 'every job requires a self-hosted runner'
preflight_workflow="$REPOSITORY_ROOT/.github/workflows/runtime-control-tls.yml"
native_control_runners() {
  awk '/- architecture: / { architecture = $3 } /^[[:space:]]+runner: / { print architecture, $2 }' "$1"
}
[[ $(native_control_runners "$control_workflow") == $'amd64 X64\narm64 ARM64' &&
   $(native_control_runners "$control_workflow") == "$(native_control_runners "$preflight_workflow")" ]] ||
  fail 'protected control builds must use the native runners qualified by preflight'
grep -Fq 'amd64:x86_64|arm64:aarch64)' "$control_workflow" ||
  fail 'protected control builds must check their native architecture'
pass 'protected control builds use the preflight runner architectures'
awk '
  /^      - name:/ { provenance = ($0 == "      - name: Verify provenance and finalize report") }
  /^[[:space:]]+GH_TOKEN:/ { count++; scoped += provenance }
  END { exit !(count == 1 && scoped == 1) }
' "$control_workflow" || fail 'OpenShell shell token must be scoped to provenance verification'
gh_installer="$REPOSITORY_ROOT/scripts/install-pinned-gh.sh"
release_uploader="$REPOSITORY_ROOT/scripts/upload-runtime-pack-release.sh"
release_public_key="$REPOSITORY_ROOT/release/runtime-pack-ed25519-public-key.hex"
[[ -f $release_public_key && ! -L $release_public_key ]] ||
  fail 'source-controlled release public key is missing or unsafe'
public_key_value=$(tr -d '[:space:]' < "$release_public_key")
[[ $public_key_value =~ ^[a-f0-9]{64}$ ]] ||
  fail 'source-controlled release public key is not 32-byte lowercase hexadecimal'
grep -Fq 'environment: runtime-release' "$workflow" ||
  fail 'runtime-pack signing job is not protected by the release environment'
grep -Fq 'MITOSU_RUNTIME_PACK_SIGNING_KEY_PEM' "$workflow" ||
  fail 'runtime-pack workflow does not use the protected signing secret'
grep -Fq 'release/runtime-pack-ed25519-public-key.hex' "$workflow" ||
  fail 'runtime-pack workflow does not compare against the source-controlled public key'
grep -Fq -- '--json databaseId,isImmutable' "$workflow" ||
  fail 'runtime-pack workflow does not verify its published release is immutable'
grep -Fq 'needs: [validate-candidate, qualify-runtime-pack, sign-runtime-pack, assemble-runtime-pack]' "$workflow" ||
  fail 'release publication is not ordered after validation and protected signing'
grep -Fq 'needs: [validate-candidate, verify-darwin-runtime]' "$workflow" ||
  fail 'protected signing does not depend on the native verification job'
grep -Fq "inputs.target_os == 'macos' && needs.verify-darwin-runtime.result == 'success'" "$workflow" ||
  fail 'macOS packs may reach signing without successful native verification'
grep -Fq 'native-runtime-source/pack" --verify-darwin-signatures' "$workflow" ||
  fail 'native verification does not check signatures on the packaged executables'
awk '
  /^  verify-darwin-runtime:/ { native = NR }
  /verify-runner-images.py verify-macos-rootfs/ { rootfs = NR }
  /^  sign-runtime-pack:/ { sign = NR }
  END { exit !(native > 0 && rootfs > native && sign > rootfs) }
' "$workflow" || fail 'protected signing requires inspection of the actual macOS guest filesystems'
grep -Fq -- '-F draft=false' "$workflow" ||
  fail 'release is not finalized after draft byte verification'
grep -Fq 'scripts/fetch-runtime-pack-release.py' "$workflow" ||
  fail 'public GitHub assets are not independently verified'
grep -Fq 'scripts/upload-runtime-pack-release.sh' "$workflow" ||
  fail 'runtime-pack publication does not use the reviewed sequential uploader'
grep -Fq 'timeout-minutes: 180' "$workflow" ||
  fail 'runtime-pack publisher cannot accommodate measured release-upload throughput'
grep -Fq 'Release checksums differ from the verified pack.' "$workflow" ||
  fail 'runtime-pack publication does not regenerate checksums from the verified pack'
if grep -Fq 'sha256sum --check --strict SHA256SUMS' "$workflow"; then
  fail 'runtime-pack publication trusts file names from downloaded checksums'
fi
# shellcheck disable=SC2016
grep -Fq 'subject-checksums: ${{ steps.verified.outputs.directory }}/SHA256SUMS' "$workflow" ||
  fail 'runtime-pack attestation does not use the verified snapshot'
awk '
  /sha512sum -- \*/ { inventory = NR }
  /upload-runtime-pack-release.sh --verify-draft/ { verified = NR; getline
    bound = ($0 ~ /"\$release_id" "\$RELEASE_DIR" "\$SHA512_INVENTORY" "\$INVENTORY_SHA512"/) }
  /releases\/\$release_id" -F draft=false/ { publish = NR }
  END { exit !(inventory > 0 && inventory < verified && verified < publish && bound) }
' "$workflow" || fail 'draft publication does not verify the approved SHA-512 inventory'

published="$staging/publish-fixture"
mkdir -m 0700 "$published"
printf 'verified manifest\n' > "$published/manifest.json"
printf 'verified payload\n' > "$published/payload.zst"
write_publish_checksums() {
  (
    cd "$published"
    for name in manifest.json payload.zst; do
      printf '%s  %s\n' "$(sha256_file "$name")" "$name"
    done
  ) > "$published/SHA256SUMS"
}
write_publish_checksums
publish_inventory="$staging/publish.sha512"
write_publish_inventory() {
  (
    cd "$published"
    for name in SHA256SUMS manifest.json payload.zst; do
      digests=$(runtime_artifact_digests "$name")
      IFS=$'\t' read -r _ asset_sha512 <<< "$digests"
      printf '%s  %s\n' "$asset_sha512" "$name"
    done
  ) > "$publish_inventory"
}
write_publish_inventory
digests=$(runtime_artifact_digests "$publish_inventory")
IFS=$'\t' read -r _ publish_digest <<< "$digests"
"$release_uploader" --verify "$published" "$publish_inventory" "$publish_digest"
if "$release_uploader" --verify "$published" "$(sha256_file "$published/SHA256SUMS")" \
    >"$staging/sha256-only.log" 2>&1; then
  fail 'publication accepted a SHA-256-only inventory'
fi
grep -Fq 'INVENTORY-SHA512' "$staging/sha256-only.log"

mkdir "$staging/upload-bin"
cat >"$staging/upload-bin/gh" <<'GH'
#!/bin/sh
printf '0\n'
GH
cat >"$staging/upload-bin/curl" <<'CURL'
#!/usr/bin/env bash
set -euo pipefail
while (($#)); do
  case $1 in
    --data-binary) asset=${2#@}; shift ;;
    --output) response=$2; shift ;;
  esac
  shift
done
asset_name=${asset##*/}
sha256=$(sha256sum -- "$asset")
printf '{"name":"%s","state":"uploaded","size":%s,"digest":"sha256:%s"}\n' \
  "$asset_name" "$(wc -c < "$asset")" "${sha256%% *}" > "$response"
CURL
chmod 0700 "$staging/upload-bin/"*
PATH="$staging/upload-bin:$PATH" GH_TOKEN=fixture "$release_uploader" \
  mitosu-cloud/runtime-fixture 1 "$published" "$publish_inventory" "$publish_digest" >"$staging/upload.log"
test "$(grep -c '^verified .* as sha256:' "$staging/upload.log")" -eq 3

cat >"$staging/upload-bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
[[ $1 == api && $2 == --hostname && $3 == github.com ]]
case $4 in
  'repos/mitosu-cloud/runtime-fixture/releases/1/assets?per_page=100')
    [[ $5 == --paginate ]]
    printf '33\tpayload.zst\t%s\n' "${DRAFT_STATE:-uploaded}"
    printf '11\tSHA256SUMS\tuploaded\n'
    if [[ ${DRAFT_CASE:-} != missing ]]; then
      printf '22\tmanifest.json\tuploaded\n'
    fi
    if [[ ${DRAFT_CASE:-} == extra || ( ${DRAFT_CASE:-} == changed && -e $DRAFT_READ ) ]]; then
      printf '44\textra.zst\tuploaded\n'
    fi
    ;;
  repos/mitosu-cloud/runtime-fixture/releases/assets/*)
    [[ $5 == --header && $6 == 'Accept: application/octet-stream' && $7 == --allow-escape-sequences ]]
    touch -- "$DRAFT_READ"
    case ${4##*/} in
      11) cat -- "$DRAFT_PACK/SHA256SUMS" ;;
      22) cat -- "$DRAFT_PACK/manifest.json" ;;
      33)
        if [[ ${DRAFT_CASE:-} == corrupt ]]; then
          printf 'other payload\n'
        else
          cat -- "$DRAFT_PACK/payload.zst"
          [[ ${DRAFT_CASE:-} != interrupted ]]
        fi
        ;;
      *) exit 1 ;;
    esac
    ;;
  *) exit 1 ;;
esac
GH
verify_draft() {
  env PATH="$staging/upload-bin:$PATH" GH_TOKEN=fixture DRAFT_READ="$staging/draft-read" \
    DRAFT_PACK="$published" "$release_uploader" --verify-draft \
    mitosu-cloud/runtime-fixture 1 "$published" "$publish_inventory" "$publish_digest"
}
verify_draft >"$staging/draft.log"
grep -Fq 'verified draft GitHub Release asset bytes' "$staging/draft.log"
for variant in extra missing corrupt interrupted changed; do
  rm -f -- "$staging/draft-read"
  if DRAFT_CASE="$variant" verify_draft >"$staging/draft-$variant.log" 2>&1; then
    fail "draft verification accepted $variant"
  fi
  case $variant in
    extra|missing)
      grep -Fq 'draft assets differ from the approved inventory' "$staging/draft-$variant.log"
      [[ ! -e $staging/draft-read ]]
      ;;
    corrupt) grep -Fq 'draft asset SHA-512 mismatch: payload.zst' "$staging/draft-$variant.log" ;;
    interrupted) grep -Fq 'could not read back draft asset: payload.zst' "$staging/draft-$variant.log" ;;
    changed) grep -Fq 'draft asset inventory changed during verification' "$staging/draft-$variant.log" ;;
  esac
done
if DRAFT_STATE=starter verify_draft >"$staging/draft-starter.log" 2>&1; then
  fail 'draft verification accepted an unfinished upload'
fi
grep -Fq 'draft asset is incomplete' "$staging/draft-starter.log"
pass 'draft readback streams approved asset bytes and rejects inventory and transfer failures'

printf 'changed payload\n' > "$published/payload.zst"
if "$release_uploader" --verify "$published" "$publish_inventory" "$publish_digest" \
    >"$staging/changed-payload.log" 2>&1; then
  fail 'publication accepted changed asset bytes'
fi
grep -Fq 'release assets differ from the approved SHA-512 inventory' "$staging/changed-payload.log"
write_publish_checksums
if "$release_uploader" --verify "$published" "$publish_inventory" "$publish_digest" \
    >"$staging/changed-sha256.log" 2>&1; then
  fail 'publication accepted a refreshed SHA256SUMS for changed bytes'
fi
grep -Fq 'release assets differ from the approved SHA-512 inventory' "$staging/changed-sha256.log"
write_publish_inventory
if "$release_uploader" --verify "$published" "$publish_inventory" "$publish_digest" \
    >"$staging/changed-sha512.log" 2>&1; then
  fail 'publication accepted a regenerated SHA-512 inventory for changed bytes'
fi
grep -Fq 'SHA-512 inventory differs from the approved digest' "$staging/changed-sha512.log"
pass 'runtime-pack publication binds draft assets with SHA-512 and checks GitHub upload receipts'

grep -Fq 'Remove incomplete draft after publication failure' "$workflow" ||
  fail 'runtime-pack publication does not clean failed draft releases'
# shellcheck disable=SC2016
grep -Fq 'steps.publish.outputs.created_release_id !=' "$workflow" ||
  fail 'runtime-pack publication may clean a draft it did not create'
# shellcheck disable=SC2016
grep -Fq '"$release_id" == "$CREATED_RELEASE_ID" && "$is_draft" == true' "$workflow" ||
  fail 'draft cleanup is not restricted to its recorded ID'
# Keep the workflow's immutable revision expression literal.
# shellcheck disable=SC2016
grep -Fq 'WORKFLOW_SHA: ${{ github.workflow_sha }}' "$workflow" ||
  fail 'approval verification may run source from a different revision than the workflow'
# shellcheck disable=SC2016
grep -Fq 'test "$SOURCE_SHA" = "$WORKFLOW_SHA"' "$workflow" ||
  fail 'protected runtime-pack release does not bind source to the dispatched workflow'
grep -Fq 'approval_b64:' "$workflow" ||
  fail 'protected runtime-pack release accepts an unsigned approval request'
[[ $(grep -Fc 'scripts/runtime-pack-approval.sh verify' "$workflow") -eq 3 ]] ||
  fail 'qualification, signing and publication do not each verify independent approval'
[[ $(grep -Fc 'sha512sum --check --strict' "$workflow") -eq 2 ]] ||
  fail 'qualification and assembly do not both check the approved archive SHA-512'
grep -Fq 'candidate_run_id:' "$workflow" ||
  fail 'runtime-pack release does not require an immutable staging run ID'
grep -Fq 'stage-runtime-pack-candidate.yml' "$workflow" ||
  fail 'runtime-pack release does not authenticate the candidate staging workflow'
# GitHub expressions must remain literal here.
# shellcheck disable=SC2016
grep -Fq 'run-id: ${{ inputs.candidate_run_id }}' "$workflow" ||
  fail 'runtime-pack release does not download from the exact staging run'
[[ $(grep -Fc 'actions/download-artifact@d3f86a106a0bac45b974a628896c90dbdf5c8093' \
  "$workflow") -eq 6 ]] || fail 'runtime-pack release does not pin all artifact downloads'
awk '
  /^  validate-candidate:/ { validating = 1; next }
  /^  [a-z-]+:/ { validating = 0 }
  validating && /runs-on: \[self-hosted, Linux, ARM64, runtime-pack-verify\]$/ { native = 1 }
  validating && /(environment:|GH_TOKEN:|: write)/ { permission = 1 }
  END { exit !(native && !permission) }
' "$workflow" || fail 'runtime-pack source validation must use a read-only self-hosted ARM64 runner'
[[ $(grep -Fc 'runs-on: [self-hosted, Linux, ARM64, runtime-pack-release]' "$workflow") -eq 1 ]] ||
  fail 'candidate qualification must use the dedicated ARM64 release lane'
awk '
  /^  [a-z-]+:/ { job=$1 }
  job == "qualify-runtime-pack:" && /runs-on:.*runtime-pack-release/ { qualifier=1 }
  job == "qualify-runtime-pack:" && /environment:|: write/ { privileged=1 }
  job == "sign-runtime-pack:" && /runs-on: \[self-hosted, Linux, ARM64, runtime-pack-sign\]$/ { signer=1 }
  job == "sign-runtime-pack:" && /environment: runtime-release/ { protected=1 }
  job == "sign-runtime-pack:" && /scripts\/verify-runtime-release-environment.sh/ { review_check=NR }
  job == "sign-runtime-pack:" && /needs: qualify-runtime-pack/ { depends=1 }
  job == "sign-runtime-pack:" && /docker|GH_TOKEN:|packages:|: write|candidate\.tar/ { privileged=1 }
  job == "sign-runtime-pack:" && /QUALIFIED_MANIFEST_SHA512/ { qualified_hash++ }
  /secrets\.MITOSU_RUNTIME_PACK_.*SIGNING_KEY_PEM/ {
    key_count++
    if (job != "sign-runtime-pack:" || !review_check || review_check >= NR) leaked=1
  }
  job == "assemble-runtime-pack:" && /needs: \[validate-candidate, qualify-runtime-pack, sign-runtime-pack\]/ { assembly=1 }
  job == "assemble-runtime-pack:" && /environment:|: write|GH_TOKEN:/ { privileged=1 }
  END { exit !(qualifier && signer && protected && depends && assembly &&
               qualified_hash == 2 && key_count == 2 && !leaked && !privileged) }
' "$workflow" || fail 'production signing keys must stay in the isolated self-hosted signer after qualification'
awk '
  /^  [a-z-]+:/ { job=$1 }
  /runs-on: \[self-hosted, Linux, ARM64, runtime-pack-publish\]$/ {
    if (job == "assemble-runtime-pack:") assembly++
    if (job == "publish-release:") publication++
  }
  END { exit !(assembly == 1 && publication == 1) }
' "$workflow" || fail 'all bundle sizes must use dedicated self-hosted assembly and publication'
asset_check=$(awk '
  /^      - name: Check qualified asset sizes$/ { selecting=1; next }
  selecting && /^      - name:/ { exit }
  selecting && /^        run: \|$/ { reading=1; next }
  reading && /^          / { print substr($0, 11) }
' "$workflow")
test -n "$asset_check" || fail 'missing qualified asset size check'
publication_root="$staging/publisher-selection"
mkdir -p -- "$publication_root/release-input/extracted/pack"
check_assets() {
  MITOSU_BUILD_ROOT="$publication_root" bash --noprofile --norc -euo pipefail -c "$asset_check"
}
truncate -s 1073741824 "$publication_root/release-input/extracted/pack/asset-a"
truncate -s 1073741824 "$publication_root/release-input/extracted/pack/asset-b"
check_assets
truncate -s 1073741825 "$publication_root/release-input/extracted/pack/asset-b"
check_assets
truncate -s 2147483648 "$publication_root/release-input/extracted/pack/asset-b"
if check_assets; then
  fail 'an asset at the per-file limit reached publication'
fi
pass 'dedicated publication permits large bundles and enforces the per-file limit'
if grep -Fq 'runs-on: [self-hosted, Linux, X64]' "$workflow"; then
  fail 'protected runtime-pack workflow still targets the lossy x86_64 lane'
fi
[[ $(grep -Fc 'scripts/install-pinned-gh.sh' "$workflow") -eq 2 ]] ||
  fail 'qualification and publication do not install the pinned GitHub CLI'
grep -Fq 'packages+=(docker.io)' "$workflow" ||
  fail 'candidate qualification does not provision Docker on a bare runner'
# The workflow shell expression must remain literal here.
# shellcheck disable=SC2016
grep -Fq 'sudo setfacl -m "u:$(id -un):rw" /var/run/docker.sock' "$workflow" ||
  fail 'candidate qualification does not grant access to its Docker socket'
if grep -Fq 'actions/deploy-pages@' "$workflow"; then
  fail 'new Release asset publication would replace historical Pages downloads'
fi
[[ -f $stage_workflow && ! -L $stage_workflow ]] ||
  fail 'protected candidate staging workflow is missing or unsafe'
runner_promotion="$REPOSITORY_ROOT/.github/workflows/publish-runner-image.yml"
[[ -f $runner_promotion && ! -L $runner_promotion ]] ||
  fail 'protected runner promotion workflow is missing or unsafe'
for source_workflow in "$stage_workflow" "$publish_workflow" "$runner_promotion"; do
  gate=$(awk '
    /^      - name: Validate immutable inputs$/ { validating = 1; next }
    /^      - name: Check out exact source revision$/ { checkout = reading; exit }
    validating && /^        run: \|$/ { reading = 1; next }
    reading && /^          / { print substr($0, 11) }
    END { if (!checkout) exit 1 }
  ' "$source_workflow") || fail "source validation must precede checkout in ${source_workflow##*/}"
  # shellcheck disable=SC2016
  grep -Fq 'ref: ${{ github.workflow_sha }}' "$source_workflow" ||
    fail "checkout must be pinned to the workflow revision in ${source_workflow##*/}"
  for requested_source in "$source_commit" 2222222222222222222222222222222222222222; do
    if env -i PATH="$PATH" SOURCE_SHA="$requested_source" WORKFLOW_SHA="$source_commit" \
      GITHUB_REPOSITORY=mitosu-cloud/mitosu-runner-os-images \
      CANDIDATE_ASSET_URL=https://api.github.com/repos/mitosu-cloud/mitosu-runner-os-images/releases/assets/123 \
      CANDIDATE_SHA256=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
      CANDIDATE_SHA512="$(printf '%0128d' 0)" \
      RELEASE_TAG=v0.1 DISTRIBUTION=ubuntu-26.04 PROFILE=node \
      ARCHITECTURE=amd64 ALLOW_EMULATED=false bash -euo pipefail -c "$gate"; then
      [[ $requested_source == "$source_commit" ]] ||
        fail "alternate source revision passed validation in ${source_workflow##*/}"
    else
      [[ $requested_source != "$source_commit" ]] ||
        fail "matching source revision failed validation in ${source_workflow##*/}"
    fi
  done
done
pass 'candidate and image publication workflows bind the source before checkout'
apt_log="$staging/apt-invocations.log"
cat >"$staging/mock-bin/sudo" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$APT_LOG"
MOCK
chmod 0700 "$staging/mock-bin/sudo"
APT_LOG="$apt_log" PATH="$staging/mock-bin:$PATH" \
  "$REPOSITORY_ROOT/scripts/install-hosted-ubuntu-packages.sh" --no-install-recommends binutils musl-tools
apt_source_args='apt-get -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/ubuntu.sources -o Dir::Etc::sourceparts=-'
printf '%s\n' "$apt_source_args update" "$apt_source_args install --yes --no-install-recommends binutils musl-tools" \
  > "$staging/expected-apt-invocations"
cmp -s "$apt_log" "$staging/expected-apt-invocations" ||
  fail 'self-hosted dependency installation must use the Ubuntu distribution sources for both commands'
pass 'self-hosted dependency installation scopes both APT calls to Ubuntu distribution sources'
awk '
  /^      - name:/ { publication = ($0 == "      - name: Publish the approved runner by digest") }
  /^    environment: runtime-release$/ { environment = NR }
  /^      packages: write$/ { registry = NR }
  /scripts\/verify-runtime-release-environment.sh/ { review_check = NR }
  /name: Download and verify the runner archive/ { download = NR }
  publication && /RUNNER_LOCK_PROOF_B64:/ { proof = NR }
  publication && /scripts\/publish-runner-image.sh/ { push = NR }
  /^  verify-pull:$/ { readback = NR }
  readback && /packages: read/ { reader = NR }
  readback && /(packages: write|environment:)/ { extra_access = 1 }
  readback && /--src-authfile/ { authenticated = NR }
  readback && /verify-runner-images.py verify-archive/ { verified = NR }
  END {
    exit !(environment && environment < registry && registry < review_check && review_check < download &&
      download < proof && proof < push && push < readback && readback < reader &&
      reader < authenticated && authenticated < verified && !extra_access)
  }
' "$runner_promotion" || fail 'runner promotion must authenticate the runner lock inside the protected environment'
awk '
  /^      - name:/ {
    needs_token = ($0 == "      - name: Publish the approved runner by digest" ||
                   $0 == "      - name: Download and verify the runner archive" ||
                   $0 == "      - name: Verify both runner platforms with read-only package access")
  }
  /^[[:space:]]+GH_TOKEN:/ { total++; scoped += needs_token }
  END { exit !(total == 3 && total == scoped) }
' "$runner_promotion" || fail 'runner promotion exposes repository credentials outside its authenticated steps'
runner_publish_step=$(awk '
  /^      - name: Publish the approved runner by digest$/ { selecting = 1; next }
  selecting && /^        run: \|$/ { reading = 1; next }
  reading && /^      - name:/ { exit }
  reading && /^          / { print substr($0, 11) }
' "$runner_promotion")
[[ -n $runner_publish_step ]] || fail 'runner promotion has no publication script'
promotion="$staging/runner-promotion"
mkdir -p -- "$promotion/scripts"
cat >"$promotion/scripts/publish-runner-image.sh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
test "$1" = "$RUNNER_TEMP/runner.oci.tar"
test -z "${GH_TOKEN+x}"
auth=$(printf '%s' 'runner-fixture:dummy-credential' | base64 | tr -d '\n')
jq -e --arg auth "$auth" '.auths == {"ghcr.io": {auth: $auth}}' "$REGISTRY_AUTH_FILE" >/dev/null
[[ ${PROMOTION_FAILURE:-} != yes ]] || { printf 'simulated publish refusal\n' >&2; exit 1; }
printf 'ghcr.io/mitosu-cloud/mitosurunner@sha256:%064d\n' 1
MOCK
chmod 0700 "$promotion/scripts/publish-runner-image.sh"
for promotion_failure in no yes; do
  promotion_output="$promotion/output-$promotion_failure"
  promotion_log="$promotion/log-$promotion_failure"
  if (
    cd -- "$promotion"
    env -i PATH="$PATH" RUNNER_TEMP="$promotion" GITHUB_OUTPUT="$promotion_output" \
      GH_TOKEN=dummy-credential GITHUB_ACTOR=runner-fixture PROMOTION_FAILURE="$promotion_failure" \
      bash -euo pipefail -c "$runner_publish_step"
  ) >"$promotion_log" 2>&1; then
    [[ $promotion_failure == no ]] || fail 'runner promotion hid a refused publication'
    grep -Eq '^reference=ghcr.io/mitosu-cloud/mitosurunner@sha256:[a-f0-9]{64}$' "$promotion_output" ||
      fail 'runner promotion omitted the immutable reference'
  else
    [[ $promotion_failure == yes ]] || { cat "$promotion_log" >&2; fail 'runner promotion rejected a verified reference'; }
    grep -Fq 'simulated publish refusal' "$promotion_log" ||
      fail 'runner promotion refused the test fixture for an unrelated reason'
    [[ ! -e $promotion_output ]] || fail 'failed runner promotion emitted a reference'
  fi
  [[ -z $(find "$promotion" -maxdepth 1 -name 'runner-ghcr-auth.*' -print -quit) ]] ||
    fail 'runner promotion retained registry credentials'
done
pass 'protected runner promotion scopes credentials and exposes only a successfully published digest'
awk '
  /^  build:/ { build = NR }
  /^  publish:/ { publish = NR }
  /environment: runtime-release/ { environment = NR; environments++ }
  /packages: write/ { credentials = NR; writers++ }
  /scripts\/verify-runtime-release-environment.sh/ { review_check = NR }
  /name: Authenticate the independently approved runner lock/ { approval = NR }
  /name: Verify every native image before publication/ { verification = NR }
  /name: Publish verified manifests and read back immutable digests/ { upload = NR }
  END {
    exit !(build && build < publish && publish < environment && environment < credentials &&
      credentials < review_check && review_check < approval && approval < verification && verification < upload &&
      environments == 1 && writers == 1)
  }
' "$publish_workflow" || fail 'native workload build and verification must precede protected publication'
# Match the GitHub expression and shell variable literally.
# shellcheck disable=SC2016
{
  grep -Fq 'if: ${{ !inputs.verify_only }}' "$publish_workflow" ||
    fail 'verification-only workload runs must skip protected publication'
  grep -Fq './scripts/runner-lock-proof.sh verify locks/runner.json > "$runner_lock"' "$publish_workflow" ||
    fail 'protected workload publication must authenticate its runner lock'
}
pass 'native workload archives are checked before publication credentials are used'
awk '
  /^  build:$/ { native = NR }
  /^  publish:$/ { release = NR }
  /^      - name:/ { pull_step = ($0 == "      - name: Pull the locked runner with read-only package access") }
  native && !release && /packages: read/ { reader = NR }
  native && !release && /GH_TOKEN:/ { credentials++; scoped += pull_step }
  pull_step && /run_podman pull --authfile/ { pull = NR }
  pull_step && /run_podman image inspect/ { local_image = NR }
  /name: Build and exercise the locked native image/ { build = NR }
  /--runner-image.*RUNNER_IMAGE_ID.*--runner-source-digest.*RUNNER_REFERENCE/ { locked_build = NR }
  END {
    exit !(native && native < reader && reader < pull && pull < local_image &&
      local_image < build && build < locked_build && locked_build < release &&
      credentials == 1 && scoped == 1)
  }
' "$publish_workflow" || fail 'native workload builds need a scoped read-only pull before executing the image build'
pass 'native workload builds pre-pull the pinned runner and reuse its local platform image'
awk '
  /^      - name:/ { download = ($0 == "      - name: Download and validate candidate") }
  /^[[:space:]]+GH_TOKEN:/ { total++; scoped += download }
  END { if (total != 1 || scoped != 1) exit 1 }
' "$stage_workflow" || fail 'candidate staging token is exposed outside candidate download'
grep -Fq 'runs-on: [self-hosted, Linux, ARM64, runtime-pack-stage]' "$stage_workflow" ||
  fail 'candidate staging does not use a dedicated self-hosted ARM64 runner'
grep -Fq 'environment: runtime-release' "$stage_workflow" ||
  fail 'candidate staging is not protected by the release environment'
grep -Fq 'contents: write' "$stage_workflow" ||
  fail 'protected candidate staging cannot read private draft-release assets'
grep -Fq 'candidate_asset_url:' "$stage_workflow" ||
  fail 'candidate staging does not require an exact draft-release asset URL'
# The workflow shell variable must remain literal here.
# shellcheck disable=SC2016
grep -Fq 'https://api.github.com/repos/$GITHUB_REPOSITORY/releases/assets/' \
  "$stage_workflow" || fail 'candidate staging does not restrict authenticated ingress to its repository'
grep -Fq 'scripts/download-runtime-pack-candidate.sh' "$stage_workflow" ||
  fail 'candidate staging does not use the bounded reviewed downloader'
grep -Fq 'scripts/install-pinned-gh.sh' "$stage_workflow" ||
  fail 'candidate staging does not install the pinned GitHub CLI'
candidate_stage_step=$(awk '
  /^      - name: Download and validate candidate$/ { selecting = 1; next }
  selecting && /^        run: \|$/ { reading = 1; next }
  reading && /^      - name:/ { exit }
  reading && /^          / { print substr($0, 11) }
' "$stage_workflow")
[[ -n $candidate_stage_step ]] || fail 'candidate staging has no validation step'
fixture_sha256=$(sha256_file "$staging/downloaded-candidate")
fixture_sha512=$(sha512sum -- "$staging/downloaded-candidate")
fixture_sha512=${fixture_sha512%% *}
staged_candidate="$staging/runtime-pack-candidate-$fixture_sha256.tar"
for candidate_hash_case in valid wrong-sha256 wrong-sha512; do
  actual_sha256=$fixture_sha256
  actual_sha512=$fixture_sha512
  case "$candidate_hash_case" in
    wrong-sha256) actual_sha256=$(printf '%064d' 0) ;;
    wrong-sha512) actual_sha512=$(printf '%0128d' 0) ;;
  esac
  stage_output="$staging/stage-$candidate_hash_case.out"
  stage_log="$staging/stage-$candidate_hash_case.log"
  if (
    cd -- "$REPOSITORY_ROOT"
    env -i PATH="$staging/mock-bin:$PATH" RUNNER_TEMP="$staging" GITHUB_OUTPUT="$stage_output" \
      GITHUB_REPOSITORY=mitosu-cloud/mitosu-runner-os-images \
      CANDIDATE_ASSET_URL=https://api.github.com/repos/mitosu-cloud/mitosu-runner-os-images/releases/assets/123 \
      CANDIDATE_SHA256="$actual_sha256" CANDIDATE_SHA512="$actual_sha512" \
      bash -euo pipefail -c "$candidate_stage_step"
  ) >"$stage_log" 2>&1; then
    [[ $candidate_hash_case == valid ]] ||
      fail "candidate staging accepted $candidate_hash_case"
    grep -Fxq "path=$staged_candidate" "$stage_output" ||
      fail 'candidate staging did not expose the verified file'
    cmp -s "$staged_candidate" "$staging/downloaded-candidate" ||
      fail 'candidate staging changed the verified candidate bytes'
    rm -- "$staged_candidate"
  else
    [[ $candidate_hash_case != valid ]] || { cat "$stage_log" >&2; fail 'candidate staging rejected valid hashes'; }
    grep -Fq 'FAILED' "$stage_log" ||
      fail "candidate staging rejected $candidate_hash_case for an unrelated reason"
    [[ ! -e $stage_output && ! -e $staging/runtime-pack-candidate-$actual_sha256.tar ]] ||
      fail "candidate staging retained bytes or published a path after $candidate_hash_case"
  fi
done
pass 'the staging step verifies both candidate hashes and removes rejected bytes'
grep -Fq 'actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02' \
  "$stage_workflow" || fail 'candidate staging does not pin artifact upload'
grep -Fq 'compression-level: 0' "$stage_workflow" ||
  fail 'candidate staging recompresses an already compressed runtime pack'
grep -Fq 'retention-days: 1' "$stage_workflow" ||
  fail 'candidate staging retains the transient artifact too long'
[[ $(grep -Fc 'compression-level: 0' "$workflow") -eq 1 ]] ||
  fail 'signed runtime-pack artifacts are recompressed in transit'
# GitHub expressions must remain literal here.
# shellcheck disable=SC2016
grep -Fq 'name: runtime-pack-candidate-${{ inputs.candidate_sha256 }}-${{ inputs.candidate_sha512 }}' "$stage_workflow" ||
  fail 'candidate staging artifact is not bound to both reviewed hashes'
release_input_step=$(awk '
  /^      - name: Validate immutable inputs$/ { selecting = 1; next }
  selecting && /^        run: \|$/ { reading = 1; next }
  reading && /^      - name:/ { exit }
  reading && /^          / { print substr($0, 11) }
' "$workflow")
[[ -n $release_input_step ]] || fail 'runtime-pack release has no reviewed-input step'
env -i PATH="$PATH" GITHUB_REPOSITORY=mitosu-cloud/mitosu-runner-os-images \
  GITHUB_OUTPUT="$staging/release-input.out" TARGET_OS=linux CANDIDATE_RUN_ID=123 \
  SOURCE_SHA="$source_commit" WORKFLOW_SHA="$source_commit" RELEASE_TAG=runtime-pack-fixture \
  SOURCE_BASE_URL=https://github.com/mitosu-cloud/mitosu-runner-os-images/releases/download/runtime-pack-fixture/ \
  CANDIDATE_SHA256="$fixture_sha256" CANDIDATE_SHA512="$fixture_sha512" \
  bash -euo pipefail -c "$release_input_step" ||
  fail 'runtime-pack release failed to bind candidate lookup to the reviewed inputs'
grep -Fxq "candidate_artifact=runtime-pack-candidate-$fixture_sha256-$fixture_sha512" "$staging/release-input.out" ||
  fail 'runtime-pack release lookup does not use both reviewed hashes'
if grep -Fq 'gh release upload' "$stage_workflow"; then
  fail 'candidate staging still uses the non-resumable GitHub Release upload path'
fi
if grep -Fq 'STAGING_ROOT:' "$stage_workflow"; then
  fail 'candidate staging still depends on one runner host filesystem'
fi
[[ -x $gh_installer && ! -L $gh_installer ]] ||
  fail 'pinned GitHub CLI installer is missing, unsafe, or not executable'
grep -Fq 'readonly version=2.100.0' "$gh_installer" ||
  fail 'GitHub CLI installer does not pin the reviewed version'
grep -Fq 'ea4e7a581a32ccad6cc7923cb1576ac5859ba4b9a16ab22eb8f8a96e78e2e961' \
  "$gh_installer" || fail 'GitHub CLI installer does not pin the reviewed ARM64 checksum'
grep -Fq 'e4d4bb4498e8d007abe545b6568926793ace1b6447da598294a610018cb164be' \
  "$gh_installer" || fail 'GitHub CLI installer does not pin the reviewed x86_64 checksum'
[[ -x $release_uploader && ! -L $release_uploader ]] ||
  fail 'sequential release uploader is missing, unsafe, or not executable'
grep -Fq -- '--http1.1' "$release_uploader" ||
  fail 'release uploader does not force HTTP/1.1'
grep -Fq -- '--max-time 7200' "$release_uploader" ||
  fail 'release uploader does not allow a measured large-asset transfer to finish'
grep -Fq 'speed_upload=%{speed_upload}' "$release_uploader" ||
  fail 'release uploader does not report safe transport throughput diagnostics'
grep -Fq 'server_digest' "$release_uploader" ||
  fail 'release uploader does not verify server-recorded digests'
grep -Fq 'release must not contain assets before upload' "$release_uploader" ||
  fail 'release uploader does not require an empty draft'
provenance_pin_count=0
for workflow_file in "$workflow" "$publish_workflow"; do
  workflow_pin_count=$(grep -Fc \
    'actions/attest-build-provenance@977bb373ede98d70efdf65b84cb5f73e068dcc2a' \
    "$workflow_file" || true)
  provenance_pin_count=$((provenance_pin_count + workflow_pin_count))
done
[[ $provenance_pin_count -eq 2 ]] ||
  fail 'release workflows do not pin both provenance actions to the reviewed commit'
grep -Fq 'push-to-registry: true' "$publish_workflow" ||
  fail 'image provenance is not pushed beside the OCI manifest'
# GitHub expressions must remain literal here.
# shellcheck disable=SC2016
[[ $(grep -Fc 'HOME: ${{ runner.temp }}/mitosu-attest-${{ github.run_id }}-${{ github.run_attempt }}' \
  "$publish_workflow") -eq 4 ]] ||
  fail 'provenance credential setup, use, verification and cleanup do not share the isolated home'
# The workflow shell variable must remain literal here.
# shellcheck disable=SC2016
grep -Fq 'rm -f -- "$HOME/.docker/config.json"' "$publish_workflow" ||
  fail 'image publication does not remove provenance registry credentials'
if grep -Fq 'MITOSU_RUNTIME_PACK_SIGNING_KEY_PEM' "$publish_workflow"; then
  fail 'image publication job references the runtime-pack signing key'
fi
# Match the Bash variables in the workflow literally.
# shellcheck disable=SC2016
{
  [[ $(grep -Fc './scripts/runner-lock-proof.sh verify locks/runner.json > "$runner_lock"' "$workflow") -eq 2 ]] ||
    fail 'the qualifier and publisher must both authenticate the runner lock'
  grep -Fq 'verify-pack "$pack" --runner-lock "$runner_lock"' "$workflow" ||
    fail 'workload byte verification must use the authenticated runner lock'
  grep -Fq 'verify-pack-runner-lock "$pack" --runner-lock "$runner_lock"' "$workflow" ||
    fail 'release publication must check workloads against the authenticated runner lock'
}
pass 'qualification and publication use the independently authenticated runner lock'
# shellcheck disable=SC2016
grep -Fq 'readelf --program-headers --wide "$sandbox"' "$control_workflow" ||
  fail 'OpenShell sandbox must inspect ELF program headers'
# shellcheck disable=SC2016
grep -Fq 'readelf --dynamic --wide "$sandbox"' "$control_workflow" ||
  fail 'OpenShell sandbox must inspect dynamic dependencies'
grep -Fq 'sandbox runtime depends on an ELF loader or shared library' "$control_workflow" ||
  fail 'OpenShell sandbox must reject an ELF interpreter or shared library dependency'
# GitHub expressions must remain literal here.
# shellcheck disable=SC2016
grep -Fq 'targets: ${{ matrix.gnu_target }},${{ matrix.musl_target }}' "$control_workflow" ||
  fail 'OpenShell publication does not install both Rust targets on bare runners'
grep -Fq 'dtolnay/rust-toolchain@4360b52568e2003a75bf9bc1d59f33a8e3fc893c' "$control_workflow" ||
  fail 'OpenShell publication does not pin its rustup bootstrap action'
[[ $(grep -Fc 'cache-binary: false' "$control_workflow") -eq 2 ]] ||
  fail 'OpenShell publication allows setup-buildx to use GitHub cache storage'
awk '
  /name: Verify the native build runner/ { native = NR }
  /docker version/ { docker_ready = NR }
  /name: Read the reviewed control image revision/ { source = NR }
  END { exit !(native && native < docker_ready && docker_ready < source) }
' "$control_workflow" || fail 'OpenShell publication must verify Docker on the native self-hosted runner'
if grep -Eq 'docker\.io\)|setfacl|systemctl start docker' "$control_workflow"; then
  fail 'OpenShell publication must leave the self-hosted runner Docker service configuration intact'
fi
pass 'protected workflows isolate signing and pin GitHub provenance actions'
