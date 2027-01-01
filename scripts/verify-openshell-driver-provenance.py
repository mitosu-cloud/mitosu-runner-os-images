#!/usr/bin/env python3
"""Verify that an OpenShell VM driver's declared runtime bytes are embedded."""

import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import platform
import plistlib
import re
import runpy
import struct
import subprocess
import tempfile


ZSTD_MAGIC = b"\x28\xb5\x2f\xfd"
HEX_SHA256 = re.compile(r"[0-9a-f]{64}")
SOURCE_COMMIT = re.compile(r"[0-9a-f]{40}")
KERNEL_SECURITY = runpy.run_path(str(Path(__file__).with_name("guest_kernel_security.py")))
RUNTIME_LIBRARIES = {
    "linux": {"libkrun.so.zst", "libkrunfw.so.5.zst"},
    "macos": {"libkrun.dylib.zst", "libkrunfw.5.dylib.zst"},
}
GUEST_COMPONENTS = {
    "openshell-sandbox.zst",
    "openshell-supervisor.zst",
    "openshell-vm-init.zst",
    "umoci.zst",
}
LINUX_MACHINES = {'x86_64': 62, 'aarch64': 183}
PT_LOAD = 1
PT_DYNAMIC = 2
PT_INTERP = 3
PF_X = 1
DT_NULL = 0
DT_NEEDED = 1
MAX_DRIVER_BYTES = 512 * 1024**2
MAX_PROVENANCE_BYTES = 1024**2
MAX_EMBEDDED_BYTES = 256 * 1024**2
ARM64_MACHO = b"\xcf\xfa\xed\xfe\x0c\x00\x00\x01"
MH_EXECUTE = 2
MH_DYLIB = 6
VM_HOST_ARTIFACTS = {"runner_vm_host", "libkrun", "libkrunfw", "libkrun_runtime_binding"}
DEVELOPER_ID_REQUIREMENT = (
    "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists "
    "and certificate leaf[field.1.2.840.113635.100.6.1.13] exists "
    'and certificate leaf[subject.OU] = "AA56999Y73"'
)


def fail(message):
    raise SystemExit(f"error: {message}")


def require(condition, message):
    if not condition:
        fail(message)


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, f"provenance contains duplicate key: {key}")
        result[key] = value
    return result


def artifact(manifest, name):
    matches = [item for item in manifest["artifacts"] if item["name"] == name]
    require(len(matches) == 1, f"production pack must contain one {name} artifact")
    return matches[0]


def safe_pack_path(pack, relative):
    path = PurePosixPath(relative)
    require(not path.is_absolute() and ".." not in path.parts, "unsafe artifact path")
    candidate = pack
    for part in path.parts:
        candidate /= part
        require(not candidate.is_symlink(), "artifact path traverses a symlink")
    require(candidate.is_file(), f"artifact is missing: {relative}")
    return candidate


def decode_zstd(source, expected_size, label):
    process = subprocess.Popen(
        ["zstd", "--decompress", "--stdout", "--quiet", "--memory=64MB", source],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    try:
        data = process.stdout.read(expected_size + 1)
        if len(data) > expected_size:
            process.kill()
            process.wait()
            fail(f"{label} exceeds its declared expanded size")
        stderr = process.stderr.read()
        require(process.wait() == 0, f"{label} failed to decode: {stderr.decode(errors='replace')}")
        require(len(data) == expected_size, f"{label} expanded size mismatch")
        return data
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()


def expand_artifact(pack, item, maximum_size):
    require(0 < item["size"] <= maximum_size, f"artifact is too large: {item['name']}")
    transport = item.get("transport")
    if transport is None:
        data = safe_pack_path(pack, item["path"]).read_bytes()
    else:
        require(transport["compression"] == "zstd", "unsupported artifact compression")
        source = safe_pack_path(pack, transport["path"])
        data = decode_zstd(source, item["size"], f"compressed artifact {item['name']}")
    require(len(data) == item["size"], f"expanded size mismatch: {item['name']}")
    require(
        hashlib.sha256(data).hexdigest() == item["sha256"],
        f"expanded SHA-256 mismatch: {item['name']}",
    )
    if "sha512" in item:
        require(
            hashlib.sha512(data).hexdigest() == item["sha512"],
            f"expanded SHA-512 mismatch: {item['name']}",
        )
    return data


def version_matches_source(version, binary_name, source_commit, expanded):
    prefix = f"{binary_name} "
    require(version.startswith(prefix), f"invalid {binary_name} version")
    component = version[len(prefix) :]
    match = re.search(r"\+g([0-9a-f]{7,40})$", component)
    require(match is not None, f"{binary_name} version lacks a source revision")
    require(source_commit.startswith(match.group(1)), f"{binary_name} source revision mismatch")
    require(component.encode() in expanded, f"{binary_name} version is absent from embedded bytes")


def embedded_blob(driver, entry):
    compressed_size = entry.get("compressed_bytes")
    compressed_sha256 = entry.get("compressed_sha256")
    require(
        isinstance(compressed_size, int) and 0 < compressed_size <= MAX_EMBEDDED_BYTES,
        "invalid compressed byte count",
    )
    require(
        isinstance(compressed_sha256, str) and HEX_SHA256.fullmatch(compressed_sha256),
        "invalid compressed SHA-256",
    )
    matches = []
    offset = 0
    while True:
        offset = driver.find(ZSTD_MAGIC, offset)
        if offset < 0:
            break
        candidate = driver[offset : offset + compressed_size]
        if len(candidate) == compressed_size and hashlib.sha256(candidate).hexdigest() == compressed_sha256:
            matches.append(candidate)
        offset += 1
    require(len(matches) == 1, f"embedded bytes not found exactly once: {entry.get('name')}")
    expanded_size = entry.get("expanded_bytes")
    require(
        isinstance(expanded_size, int) and 0 < expanded_size <= MAX_EMBEDDED_BYTES,
        f"invalid embedded expanded size: {entry.get('name')}",
    )
    with tempfile.NamedTemporaryFile() as source:
        source.write(matches[0])
        source.flush()
        expanded = decode_zstd(source.name, expanded_size, f"embedded artifact {entry.get('name')}")
    require(
        isinstance(entry.get("expanded_sha256"), str)
        and HEX_SHA256.fullmatch(entry["expanded_sha256"])
        and hashlib.sha256(expanded).hexdigest() == entry["expanded_sha256"],
        f"embedded expanded SHA-256 mismatch: {entry.get('name')}",
    )
    return expanded


def target(manifest):
    os_name, architecture = manifest["target_os"], manifest["target_arch"]
    require(
        (os_name == "linux" and architecture in {"aarch64", "x86_64"})
        or (os_name == "macos" and architecture == "aarch64"),
        "unsupported production VM driver target",
    )
    return os_name


def check_linux_elf(binary, name, architecture, *, shared=False, static=False):
    label = f'{name} must be a Linux {architecture} ELF'
    if len(binary) < 64 or binary[:7] != b'\x7fELF\x02\x01\x01':
        raise ValueError(label)
    kind, machine = struct.unpack_from('<HH', binary, 16)
    entry_point, offset, entry_size, count = struct.unpack_from('<QQ14xHH', binary, 24)
    allowed_kinds = (3,) if shared else (2, 3)
    if kind not in allowed_kinds or machine != LINUX_MACHINES[architecture]:
        raise ValueError(label)
    if offset < 64 or entry_size != 56 or not count:
        raise ValueError(f'{name} has invalid ELF program headers')
    if offset + entry_size * count > len(binary):
        raise ValueError(f'{name} has a truncated ELF program table')
    segments = [
        struct.unpack_from('<IIQQ8xQQ', binary, offset + entry_size * index)
        for index in range(count)
    ]
    loads = [segment for segment in segments if segment[0] == PT_LOAD]
    if not loads:
        raise ValueError(f'{name} has no loadable ELF segments')
    if any(start + size > len(binary) or size > memory
           for _, _, start, _, size, memory in loads):
        raise ValueError(f'{name} has an invalid ELF load segment')
    if not shared and (entry_point == 0 or not any(
            flags & PF_X and address <= entry_point < address + size
            for _, flags, _, address, size, _ in loads)):
        raise ValueError(f'{name} has no executable ELF entry point')
    segment_types = {segment[0] for segment in segments}
    if shared and PT_INTERP in segment_types:
        raise ValueError(f'{name} must be a shared object without an interpreter')
    if not static:
        return
    if PT_INTERP in segment_types:
        raise ValueError(f'{name} must be statically linked')
    for segment, _, start, _, size, _ in segments:
        if segment != PT_DYNAMIC:
            continue
        end = start + size
        if not size or size % 16 or end > len(binary):
            raise ValueError(f'{name} has an invalid ELF dynamic table')
        for entry in range(start, end, 16):
            tag = struct.unpack_from('<q', binary, entry)[0]
            if tag == DT_NULL:
                break
            if tag == DT_NEEDED:
                raise ValueError(f'{name} must be statically linked')
        else:
            raise ValueError(f'{name} has an unterminated ELF dynamic table')


def check_darwin_macho(binary, name, *, shared=False):
    require(len(binary) >= 32 and binary.startswith(ARM64_MACHO),
            f"{name} must be a thin ARM64 Mach-O")
    file_type = struct.unpack_from("<I", binary, 12)[0]
    require(file_type == (MH_DYLIB if shared else MH_EXECUTE),
            f"{name} has the wrong Mach-O file type")


def verify_darwin_signature(binary, name, *, shared=False, require_hypervisor=False):
    check_darwin_macho(binary, name, shared=shared)
    with tempfile.NamedTemporaryFile(prefix="mitosu-native-runtime-") as signed:
        signed.write(binary)
        signed.flush()
        signature = subprocess.run(
            ["/usr/bin/codesign", "--verify", "--strict", "-R", "=" + DEVELOPER_ID_REQUIREMENT, signed.name],
            capture_output=True, timeout=20,
        )
        require(signature.returncode == 0, f"{name} must have a valid Tlaloc Developer ID signature")
        if not require_hypervisor:
            return
        entitlements = subprocess.run(
            ["/usr/bin/codesign", "--display", "--xml", "--entitlements", "-", signed.name],
            capture_output=True, timeout=20,
        )
        try:
            values = plistlib.loads(entitlements.stdout) if entitlements.returncode == 0 else {}
        except (ValueError, TypeError, plistlib.InvalidFileException):
            values = {}
        require(
            isinstance(values, dict) and values.get("com.apple.security.hypervisor") is True,
            f"{name} must be signed with the Hypervisor entitlement",
        )


def binding(pack, manifest, name):
    entry = artifact(manifest, name)
    require(entry["executable"] is False, f"{name} must be data")
    try:
        value = json.loads(expand_artifact(pack, entry, 16 * 1024), object_pairs_hook=unique_object)
    except ValueError:
        fail(f"{name} is not valid JSON")
    require(isinstance(value, dict), f"{name} is not an object")
    return value


def verify_native_binary(binary, name, os_name, architecture, *,
                         shared=False, verify_signatures=False, require_hypervisor=False):
    if os_name == "linux":
        check_linux_elf(binary, name, architecture, shared=shared)
    elif verify_signatures:
        verify_darwin_signature(binary, name, shared=shared, require_hypervisor=require_hypervisor)
    else:
        check_darwin_macho(binary, name, shared=shared)


def verify_mode_a(pack, manifest, os_name, architecture, *, verify_signatures):
    host_item = artifact(manifest, "runner_vm_host")
    require(host_item["executable"] is True, "libkrun VM host must be executable")
    host = expand_artifact(pack, host_item, MAX_DRIVER_BYTES)
    verify_native_binary(host, "libkrun VM host", os_name, architecture,
                         verify_signatures=verify_signatures, require_hypervisor=True)
    libraries = [artifact(manifest, name) for name in ("libkrun", "libkrunfw")]
    for library in libraries:
        require(library["executable"] is False, f"{library['name']} must be a library artifact")
        binary = expand_artifact(pack, library, MAX_EMBEDDED_BYTES)
        verify_native_binary(binary, library["name"], os_name, architecture,
                             shared=True, verify_signatures=verify_signatures)
        if library["name"] == "libkrunfw":
            KERNEL_SECURITY["verify_firmware"](binary)
    scoped_sync = binding(pack, manifest, "libkrun_runtime_binding")
    expected_sync = {
        "scoped_sync_abi": 1,
        "stage_isolation_abi": 1,
        "dirty_object_limit_per_writable_device": 128,
        "worker_sha256": host_item["sha256"],
        "library_sha256": libraries[0]["sha256"],
    }
    require(
        all(type(scoped_sync.get(key)) is type(value) and scoped_sync.get(key) == value
            for key, value in expected_sync.items()),
        "libkrun runtime binding differs from the packaged VM host and library",
    )
    for entry in manifest["oci_images"]:
        attestation = entry.get("attestation")
        if attestation is None or attestation["guest_target"] != f"linux_{architecture}":
            continue
        name = f"runner_rootfs_{attestation['image_id']}_{architecture}"
        rootfs = artifact(manifest, name)
        require(rootfs["executable"] is False, f"{name} must be a disk image artifact")
        value = binding(pack, manifest, name + "_binding")
        expected = {
            "schema_version": 1,
            "guest_arch": architecture,
            "image_reference": entry["reference"],
            "rootfs_sha256": rootfs["sha256"],
            **{key: attestation[key] for key in ("marker_sha256", "tool_uid", "tool_gid")},
        }
        require(
            all(type(value.get(key)) is type(item) and value.get(key) == item for key, item in expected.items()),
            f"{name} binding differs from the attested workload and packaged rootfs",
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pack", type=Path)
    parser.add_argument("--verify-darwin-signatures", action="store_true")
    parser.add_argument("--require-mode-a", action="store_true")
    args = parser.parse_args()
    manifest = json.loads((args.pack / "manifest.json").read_text())
    os_name = target(manifest)
    architecture = manifest["target_arch"]
    if args.verify_darwin_signatures:
        require(
            os_name == "macos" and platform.system() == "Darwin" and platform.machine() == "arm64",
            "native verification requires an Apple Silicon macOS verifier and pack",
        )
    driver_item = artifact(manifest, "openshell_driver_vm")
    provenance_item = artifact(manifest, "openshell_driver_vm_provenance")
    require(driver_item["executable"] is True, "OpenShell VM driver must be executable")
    require(provenance_item["executable"] is False, "driver provenance must not be executable")
    driver = expand_artifact(args.pack, driver_item, MAX_DRIVER_BYTES)
    verify_native_binary(driver, "OpenShell VM driver", os_name, architecture,
                         verify_signatures=args.verify_darwin_signatures, require_hypervisor=True)
    provenance_bytes = expand_artifact(args.pack, provenance_item, MAX_PROVENANCE_BYTES)
    try:
        provenance = json.loads(provenance_bytes, object_pairs_hook=unique_object)
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        fail(f"driver provenance is not valid JSON: {error}")

    require(provenance.get("schema_version") == 2, "driver provenance schema version must be 2")
    require(provenance.get("artifact") == "openshell_driver_vm", "driver provenance artifact mismatch")
    require(provenance.get("clean_build_checkout") is True, "driver build checkout was not clean")
    require(
        provenance.get("source_repository") == "https://github.com/mitosu-cloud/openshell",
        "driver source repository mismatch",
    )
    source_commit = provenance.get("source_commit")
    require(isinstance(source_commit, str) and SOURCE_COMMIT.fullmatch(source_commit), "invalid source commit")
    require(provenance.get("driver_bytes") == len(driver), "provenance driver size mismatch")
    require(
        provenance.get("driver_sha256") == hashlib.sha256(driver).hexdigest(),
        "provenance driver SHA-256 mismatch",
    )
    driver_version = provenance.get("driver_version")
    require(isinstance(driver_version, str), "driver version is missing")
    version_matches_source(driver_version, "openshell-driver-vm", source_commit, driver)

    runtime = provenance.get("embedded_runtime")
    require(isinstance(runtime, dict), "embedded runtime provenance is missing")
    require(runtime.get("source_commit") == source_commit, "embedded runtime source commit mismatch")
    require(runtime.get("source_sensitive_reused") is False, "source-sensitive runtime was reused")
    build_command = runtime.get("build_command")
    require(
        isinstance(build_command, str) and "build-supervisor-bundle.sh" in build_command,
        "embedded runtime build command is missing",
    )
    entries = runtime.get("artifacts")
    require(isinstance(entries, list), "embedded runtime artifact inventory is missing")
    by_name = {entry.get("name"): entry for entry in entries if isinstance(entry, dict)}
    require(len(by_name) == len(entries), "embedded runtime artifact names are missing or duplicated")
    require(
        set(by_name) == GUEST_COMPONENTS | RUNTIME_LIBRARIES[os_name],
        "embedded runtime artifact inventory does not match the pack platform",
    )

    expanded = {name: embedded_blob(driver, entry) for name, entry in by_name.items()}
    for name in ("openshell-sandbox", "openshell-vm-init", "umoci"):
        check_linux_elf(expanded[name + ".zst"], f"embedded {name}", architecture, static=True)
    verify_native_binary(expanded["openshell-supervisor.zst"], "embedded openshell-supervisor",
                         os_name, architecture, verify_signatures=args.verify_darwin_signatures)
    for name in sorted(RUNTIME_LIBRARIES[os_name]):
        verify_native_binary(expanded[name], f"embedded {name.removesuffix('.zst')}",
                             os_name, architecture, shared=True, verify_signatures=args.verify_darwin_signatures)
        if name.startswith("libkrunfw."):
            KERNEL_SECURITY["verify_firmware"](expanded[name])
    for name, binary_name in [
        ("openshell-supervisor.zst", "openshell-supervisor"),
        ("openshell-sandbox.zst", "openshell-sandbox"),
    ]:
        version = by_name[name].get("version")
        require(isinstance(version, str), f"{binary_name} version is missing")
        version_matches_source(version, binary_name, source_commit, expanded[name])
    supervisor = by_name["openshell-supervisor.zst"]
    require(supervisor.get("parent_liveness_stdin") is True, "supervisor liveness contract is missing")
    require(
        b"parent-liveness-stdin" in expanded["openshell-supervisor.zst"],
        "embedded supervisor lacks the parent-liveness-stdin option",
    )
    has_mode_a = any(item["name"] in VM_HOST_ARTIFACTS or item["name"].startswith("runner_rootfs_")
                     for item in manifest["artifacts"])
    if args.require_mode_a or os_name == "macos" or has_mode_a:
        verify_mode_a(args.pack, manifest, os_name, architecture,
                      verify_signatures=args.verify_darwin_signatures)
    print(
        json.dumps(
            {
                "driver_sha256": provenance["driver_sha256"],
                "source_commit": source_commit,
                "status": "embedded-runtime-provenance-verified",
            },
            sort_keys=True,
        )
    )


if __name__ == "__main__":
    try:
        main()
    except ValueError as error:
        fail(str(error))
