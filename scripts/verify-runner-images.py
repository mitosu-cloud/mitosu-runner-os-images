#!/usr/bin/env python3
"""Qualify immutable runner inputs and verify workload image contents before signing."""

import argparse
from contextlib import contextmanager
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import re
import runpy
import subprocess
import sys
import tarfile
import tempfile

PROFILE = "Noise_NKpsk0+hfs_25519+MLKEM1024_ChaChaPoly_BLAKE2s"
RUNNER = "ghcr.io/mitosu-cloud/mitosurunner"
RUNNER_PATH = "/usr/local/bin/mitosurunner"
GUEST_INIT_PATH = "/usr/local/libexec/mitosu-runner-vm-init"
MARKER = "/usr/share/mitosu/image.json"
DIGEST = r"sha256:[a-f0-9]{64}"
MAX_ROOTFS_BYTES = 32 * 1024**3
MAX_VM_BINDING_BYTES = 16 * 1024
MAX_VM_BINDING_TRANSPORT_BYTES = 64 * 1024
GITHUB_ASSET_LIMIT = 2 * 1024**3
VM_WORKLOADS = {"ubuntu-26.04-node", "ubuntu-26.04-python"}
RUNNER_FILE_LIMIT = 128 << 20
GUEST_INIT_LIMIT = 16 << 20
OCI_METADATA_LIMIT = 64 << 10


def require(condition, message):
    if not condition:
        raise ValueError(message)


def docker(*args):
    return subprocess.check_output(["docker", *args], text=True).strip()


@contextmanager
def stopped_container(image, arch):
    platform = "linux/" + arch
    cid = docker("create", "--pull=never", "--platform", platform, "--network", "none",
                 "--read-only", "--cap-drop", "ALL", "--entrypoint", RUNNER_PATH, image)
    try:
        image_id = docker("inspect", "--type", "container", "--format", "{{.Image}}", cid)
        inspection = json.loads(docker("image", "inspect", "--platform", platform,
                                       "--format", "{{json .}}", image_id))
        require(inspection.get("Os") == "linux" and inspection.get("Architecture") == arch,
                "image configuration has the wrong platform")
        settings = inspection["Config"]
        require(settings.get("Entrypoint") == [RUNNER_PATH] and not settings.get("Cmd"),
                "unexpected runner entrypoint or default arguments")
        yield cid
    finally:
        docker("rm", "--volumes", cid)


def read_file(cid, path, limit, keep_bytes=False, expected_sha512=None):
    with subprocess.Popen(["docker", "cp", f"{cid}:{path}", "-"], stdout=subprocess.PIPE) as proc:
        try:
            with tarfile.open(fileobj=proc.stdout, mode="r|") as archive:
                entry = archive.next()
                require(entry is not None and entry.isfile() and Path(entry.name).name == Path(path).name
                        and 0 < entry.size <= limit, f"invalid image file at {path}")
                with archive.extractfile(entry) as stream:
                    result = hash_stream(
                        stream, entry.size, keep_bytes=keep_bytes, expected_sha512=expected_sha512,
                    )
                require(archive.next() is None, f"unexpected files alongside {path}")
            while proc.stdout.read(65536):
                pass
            require(proc.wait() == 0, f"could not read image file {path}")
        finally:
            if proc.poll() is None:
                proc.kill()
    return result


def qualify(reference):
    require(re.fullmatch(re.escape(RUNNER) + "@" + DIGEST, reference),
            "an immutable runner index reference is required")
    index = json.loads(docker("buildx", "imagetools", "inspect", "--raw", reference))
    sha256, sha512 = {}, {}
    for arch in ("amd64", "arm64"):
        children = [m["digest"] for m in index["manifests"]
                    if m.get("platform", {}).get("os") == "linux"
                    and m["platform"].get("architecture") == arch]
        require(len(children) == 1 and re.fullmatch(DIGEST, children[0]),
                f"missing or ambiguous linux/{arch} manifest")
        image = RUNNER + "@" + children[0]
        docker("pull", "--platform", "linux/" + arch, image)
        result = docker("run", "--rm", "--pull=never", "--platform", "linux/" + arch,
                        "--network", "none", "--read-only", "--cap-drop", "ALL",
                        "--security-opt", "no-new-privileges", "--user", "1000:1000",
                        "--env", "TOKIO_WORKER_THREADS=2", "--tmpfs", "/tmp:rw,mode=1777",
                        "--entrypoint", RUNNER_PATH, image, "check-transport")
        require(result == PROFILE, f"linux/{arch} runner failed the hybrid transport check")
        with stopped_container(image, arch) as cid:
            sha256[arch], executable = read_file(cid, RUNNER_PATH, RUNNER_FILE_LIMIT, keep_bytes=True)
            sha512[arch] = hashlib.sha512(executable).hexdigest()
    return runner_lock(reference, sha256, sha512)


def runner_lock(reference, sha256, sha512):
    return dict(schema_version=2, status="locked", repository=RUNNER,
                index_digest=reference.split("@")[1], verified_transport=PROFILE,
                binary_path=RUNNER_PATH, binary_sha256=sha256, binary_sha512=sha512)


def runner_sha512(lock, arch):
    if lock["schema_version"] == 1:
        return None
    require(lock["schema_version"] == 2, "unsupported runner lock schema")
    digest = lock["binary_sha512"][arch]
    require(isinstance(digest, str) and re.fullmatch(r"[a-f0-9]{128}", digest) is not None,
            "invalid locked runner SHA-512")
    return digest


def verify_workload(cid, arch, attestation, lock):
    def reader(path, limit, keep_bytes=False, expected_sha512=None):
        return read_file(cid, path, limit, keep_bytes=keep_bytes, expected_sha512=expected_sha512)

    return verify_workload_files(reader, arch, attestation, lock)


def require_locked_runner(lock, reference, transport):
    pinned = lock["repository"] + "@" + lock["index_digest"]
    require(lock["status"] == "locked" and lock["verified_transport"] == PROFILE
            and lock["repository"] == RUNNER and reference == pinned
            and transport == PROFILE, "unqualified workload runner")


def archive_member(archive, name, limit):
    entry = archive.getmember(name)
    require(entry.isfile() and 0 < entry.size <= limit, f"invalid archive member {name}")
    return entry


def oci_blob(archive, descriptor, limit):
    digest = descriptor["digest"]
    require(re.fullmatch(DIGEST, digest), "invalid OCI blob digest")
    entry = archive_member(archive, "blobs/sha256/" + digest.split(":")[1], limit)
    require(type(descriptor["size"]) is int and descriptor["size"] == entry.size, "OCI blob size mismatch")
    with archive.extractfile(entry) as stream:
        actual, payload = hash_stream(stream, entry.size, keep_bytes=True)
    require(digest == "sha256:" + actual, "OCI blob hash mismatch")
    return payload


def verify_archive(path, lock, *, extract=None, staged_layout=None):
    reference = lock["repository"] + "@" + lock["index_digest"]
    require_locked_runner(lock, reference, PROFILE)
    return inspect_runner_archive(path, lock=lock, extract=extract, staged_layout=staged_layout)


def inspect_candidate(path, source_revision):
    require(re.fullmatch(r"[a-f0-9]{40}", source_revision), "expected a full runner source revision")
    result = inspect_runner_archive(path, source_revision=source_revision)
    return runner_lock(result["reference"], result["binary_sha256"], result["binary_sha512"])


def inspect_runner_archive(path, *, lock=None, source_revision=None, extract=None, staged_layout=None):
    require(path.is_file() and path.stat().st_size <= 2 * RUNNER_FILE_LIMIT, "invalid runner archive size")
    sha256, sha512 = {}, {}
    executable = None
    if staged_layout is not None:
        blob_directory = staged_layout / "blobs/sha256"
        blob_directory.mkdir(parents=True)
    with tarfile.open(path, "r:") as archive:
        def read_blob(descriptor, limit):
            contents = oci_blob(archive, descriptor, limit)
            if staged_layout is not None:
                (blob_directory / descriptor["digest"].removeprefix("sha256:")).write_bytes(contents)
            return contents

        names = archive.getnames()
        require(len(names) == len(set(names)), "duplicate runner archive member")
        with archive.extractfile(archive_member(archive, "oci-layout", OCI_METADATA_LIMIT)) as stream:
            require(json.load(stream).get("imageLayoutVersion") == "1.0.0", "invalid OCI archive layout")
        with archive.extractfile(archive_member(archive, "index.json", OCI_METADATA_LIMIT)) as stream:
            layout = json.load(stream)
        require(layout.get("schemaVersion") == 2, "invalid OCI archive index")
        roots = layout["manifests"]
        require(len(roots) == 1, "runner archive must contain exactly one index")
        if lock is not None:
            require(roots[0]["digest"] == lock["index_digest"], "runner archive does not contain the exact locked index")
        index = json.loads(read_blob(roots[0], OCI_METADATA_LIMIT))
        reference = RUNNER + "@" + roots[0]["digest"]
        require(len(index["manifests"]) == 2, "expected both locked runner platforms")
        for descriptor in index["manifests"]:
            platform = descriptor["platform"]
            arch = platform["architecture"]
            require(platform["os"] == "linux" and arch in ("amd64", "arm64") and arch not in sha256,
                    "unexpected or duplicate runner platform")
            manifest = json.loads(read_blob(descriptor, OCI_METADATA_LIMIT))
            config = json.loads(read_blob(manifest["config"], OCI_METADATA_LIMIT))
            require(config["os"] == "linux" and config["architecture"] == arch, "runner platform mismatch")
            settings = config["config"]
            if source_revision is not None:
                labels = settings.get("Labels", {})
                require(labels.get("org.opencontainers.image.revision") == source_revision
                        and labels.get("org.opencontainers.image.source") == "https://github.com/mitosu-cloud/mitosurunner",
                        f"linux/{arch} image does not match the selected runner source revision")
            require(settings.get("Entrypoint") == [RUNNER_PATH] and not settings.get("Cmd"),
                    "unexpected runner entrypoint or default arguments")
            layers = manifest["layers"]
            require(len(layers) == 1, "expected a single runner image layer")
            layer = read_blob(layers[0], RUNNER_FILE_LIMIT)
            with tarfile.open(fileobj=io.BytesIO(layer), mode="r:gz") as filesystem:
                runner = RUNNER_PATH.lstrip("/")
                require(filesystem.getnames().count(runner) == 1, "missing or duplicate runner executable")
                entry = archive_member(filesystem, runner, RUNNER_FILE_LIMIT)
                require(entry.mode & 0o111, "archived runner is not executable")
                selected = extract is not None and extract[0] == arch
                with filesystem.extractfile(entry) as stream:
                    sha256[arch], payload = hash_stream(stream, entry.size, keep_bytes=True)
                sha512[arch] = hashlib.sha512(payload).hexdigest()
                if selected:
                    executable = payload
            if lock is not None:
                require(sha256[arch] == lock["binary_sha256"][arch], "archived runner binary hash mismatch")
                expected = runner_sha512(lock, arch)
                if expected is not None:
                    require(sha512[arch] == expected, "archived runner binary SHA-512 mismatch")
    if staged_layout is not None:
        (staged_layout / "index.json").write_text(json.dumps(layout) + "\n")
        (staged_layout / "oci-layout").write_text('{"imageLayoutVersion":"1.0.0"}\n')
    if extract is not None:
        require(executable is not None, "missing selected runner platform")
        with extract[1].open("xb") as destination:
            destination.write(executable)
            os.fchmod(destination.fileno(), 0o755)
    return {"status": "verified-archive", "reference": reference,
            "binary_sha256": sha256, "binary_sha512": sha512}


def stage_runner_layout(path, lock, destination):
    require(not destination.exists() and not destination.is_symlink(), "runner layout destination already exists")
    with tempfile.TemporaryDirectory(prefix=".runner-layout-", dir=destination.parent) as directory:
        staging = Path(directory) / "oci"
        result = verify_archive(path, lock, staged_layout=staging)
        require(not destination.exists() and not destination.is_symlink(), "runner layout destination already exists")
        staging.rename(destination)
    return result


def verify_local_amd64(reference, approved_workload, lock):
    require(re.fullmatch(r"[a-z0-9][a-z0-9._:/-]*@" + DIGEST, reference)
            and reference == approved_workload["reference"],
            "echo2 workload must use the exact reference from the verified pack")
    attestation = approved_workload["attestation"]
    require(attestation["guest_target"] == "linux_aarch64",
            "expected the macOS pack's Linux ARM64 workload")
    runner_source = attestation["runner_source_digest"]
    require_locked_runner(lock, runner_source, attestation["runner_transport"])
    labels = json.loads(docker("image", "inspect", "--platform", "linux/amd64",
                               "--format", "{{json .Config.Labels}}", reference))
    require(isinstance(labels, dict) and labels.get("dev.mitosu.image.id") == attestation["image_id"]
            and labels.get("dev.mitosu.runner.digest") == runner_source,
            "workload image labels differ from the selected profile and locked runner")
    with stopped_container(reference, "amd64") as cid:
        verify_amd64_counterpart(cid, attestation, lock)


def verify_amd64_counterpart(cid, attestation, lock):
    _, raw = read_file(cid, MARKER, 65536, keep_bytes=True)
    marker = json.loads(raw)
    verify_workload_marker(marker, "amd64", attestation)
    digest, _ = read_file(cid, RUNNER_PATH, RUNNER_FILE_LIMIT, expected_sha512=runner_sha512(lock, "amd64"))
    verify_runner_binary(digest, "amd64", lock)
    return marker


def verify_workload_marker(marker, arch, attestation):
    for field in ("image_id", "profile_revision", "runner_protocol", "runner_transport",
                  "runner_source_digest", "toolchains"):
        require(marker[field] == attestation[field], f"image marker differs on {field}")
    require(marker["architecture"] == arch and marker["tool_user"]["uid"] == attestation["tool_uid"]
            and marker["tool_user"]["gid"] == attestation["tool_gid"]
            and sorted(marker["capabilities"]) == sorted(attestation["capabilities"]),
            "image marker platform, identity or capabilities differ")


def verify_runner_binary(digest, arch, lock):
    require(digest == lock["binary_sha256"][arch], "packaged runner binary hash mismatch")


def verify_workload_files(reader, arch, attestation, lock):
    require_locked_runner(lock, attestation["runner_source_digest"], attestation["runner_transport"])
    expected_target = {"amd64": "linux_x86_64", "arm64": "linux_aarch64"}[arch]
    require(attestation["guest_target"] == expected_target, "runner target differs from the pack")
    marker_hash, raw = reader(MARKER, 65536, keep_bytes=True)
    require(marker_hash == attestation["marker_sha256"], "signed image marker hash mismatch")
    marker = json.loads(raw)
    verify_workload_marker(marker, arch, attestation)
    digest, _ = reader(RUNNER_PATH, RUNNER_FILE_LIMIT, expected_sha512=runner_sha512(lock, arch))
    verify_runner_binary(digest, arch, lock)
    return marker


def artifact_path(directory, relative):
    path = PurePosixPath(relative)
    require(path.parts and not path.is_absolute() and ".." not in path.parts,
            "unsafe rootfs artifact path")
    for part in path.parts:
        directory /= part
        require(not directory.is_symlink(), "rootfs artifact path traverses a symlink")
    require(directory.is_file(), "rootfs artifact is missing or not a regular file")
    return directory


def hash_stream(stream, size, *, sparse=None, keep_bytes=False, expected_sha512=None):
    digest = hashlib.sha256()
    sha512 = hashlib.sha512() if expected_sha512 is not None else None
    read = 0
    content = bytearray()
    while block := stream.read(min(1024 * 1024, size - read + 1)):
        read += len(block)
        require(read <= size, "rootfs or guest file exceeds its declared size")
        digest.update(block)
        if sha512 is not None:
            sha512.update(block)
        if keep_bytes:
            content.extend(block)
        if sparse is not None:
            if block.strip(b"\0"):
                sparse.write(block)
            else:
                sparse.seek(len(block), os.SEEK_CUR)
    require(read == size, "rootfs or guest file does not match its declared size")
    if sha512 is not None:
        require(sha512.hexdigest() == expected_sha512, "artifact SHA-512 mismatch")
    if sparse is not None:
        sparse.truncate(size)
    return digest.hexdigest(), content


@contextmanager
def verified_artifact(directory, artifact, max_size, max_transport_size=GITHUB_ASSET_LIMIT - 1):
    size = artifact["size"]
    require(artifact["executable"] is False and type(size) is int and 0 < size <= max_size,
            "invalid guest artifact size or mode")
    transport = artifact.get("transport")
    if transport is None:
        source = artifact_path(directory, artifact["path"])
        with source.open("rb") as stream:
            actual, _ = hash_stream(stream, size, expected_sha512=artifact.get("sha512"))
        require(actual == artifact["sha256"], "guest artifact SHA-256 mismatch")
        yield source
        return

    compressed_size = transport["size"]
    require(transport["compression"] == "zstd" and type(compressed_size) is int
            and 0 < compressed_size <= max_transport_size, "invalid guest artifact transport")
    source = artifact_path(directory, transport["path"])
    with source.open("rb") as stream:
        compressed_hash, _ = hash_stream(stream, compressed_size, expected_sha512=transport.get("sha512"))
    require(compressed_hash == transport["sha256"], "compressed guest artifact SHA-256 mismatch")
    frames = subprocess.run(["zstd", "--list", "--quiet", source],
                            capture_output=True, text=True, check=True, timeout=60).stdout.splitlines()
    require(len(frames) == 2 and frames[1].split()[:2] == ["1", "0"],
            "guest artifact must contain exactly one zstd frame without skippable frames")
    with tempfile.TemporaryDirectory(prefix="mitosu-rootfs-") as scratch:
        expanded = Path(scratch) / "guest.ext4"
        with expanded.open("xb") as disk, subprocess.Popen(
                ["zstd", "--decompress", "--stdout", "--quiet", "--memory=64MB", source],
                stdout=subprocess.PIPE) as process:
            try:
                actual, _ = hash_stream(
                    process.stdout, size, sparse=disk, expected_sha512=artifact.get("sha512"),
                )
                require(process.wait(timeout=60) == 0, "guest artifact transport decompression failed")
            finally:
                if process.poll() is None:
                    process.kill()
        require(actual == artifact["sha256"], "guest artifact SHA-256 mismatch")
        yield expanded


def read_guest_file(rootfs, path, limit, keep_bytes=False, expected_sha512=None):
    env = dict(os.environ, LC_ALL="C")
    # Read through userspace without mounting the candidate or running guest code.
    metadata = subprocess.check_output(
        ["debugfs", "-R", f"stat {path}", rootfs],
        env=env, text=True, stderr=subprocess.DEVNULL, timeout=20)
    mode = re.search(r"Type: regular\s+Mode:\s+([0-7]+)", metadata)
    size = re.search(r"\bSize:\s*([0-9]+)", metadata)
    require(mode is not None and size is not None and 0 < int(size[1]) <= limit,
            f"invalid or missing guest file: {path}")
    if path == RUNNER_PATH:
        permissions = int(mode[1], 8)
        require(permissions & 0o111 and not permissions & 0o6000,
                "guest runner must be executable without a set-ID bit")
    if path == GUEST_INIT_PATH:
        permissions = int(mode[1], 8)
        require(permissions & 0o111 and not permissions & 0o6022,
                "guest init must be executable without set-ID or group and other write bits")
    with subprocess.Popen(["debugfs", "-R", f"cat {path}", rootfs],
                          env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as process:
        try:
            result = hash_stream(
                process.stdout, int(size[1]), keep_bytes=keep_bytes, expected_sha512=expected_sha512,
            )
            require(process.wait(timeout=20) == 0, f"could not read guest file: {path}")
            return result
        finally:
            if process.poll() is None:
                process.kill()


def unique_json_fields(pairs):
    fields = dict(pairs)
    require(len(fields) == len(pairs), "duplicate field in VM rootfs binding")
    return fields


def verify_vm_binding(directory, artifact, entry, rootfs, guest_arch):
    attestation = entry["attestation"]
    expected = {
        "schema_version": 1,
        "image_reference": entry["reference"],
        "guest_arch": guest_arch,
        "marker_sha256": attestation["marker_sha256"],
        "rootfs_sha256": rootfs["sha256"],
        "tool_uid": attestation["tool_uid"],
        "tool_gid": attestation["tool_gid"],
    }
    with verified_artifact(directory, artifact, MAX_VM_BINDING_BYTES,
                           MAX_VM_BINDING_TRANSPORT_BYTES) as path:
        binding = json.loads(path.read_bytes(), object_pairs_hook=unique_json_fields)
    require(isinstance(binding, dict) and binding.keys() == expected.keys()
            and all(type(binding[key]) is type(value) and binding[key] == value
                    for key, value in expected.items()),
            "VM rootfs binding does not match the packaged disk and attested image")


def verify_guest_rootfs(directory, lock, target_os):
    manifest = json.loads((directory / "manifest.json").read_bytes())
    guest_arch = manifest["target_arch"]
    architectures = {"x86_64": "amd64", "aarch64": "arm64"}
    require(manifest["target_os"] == target_os and guest_arch in architectures
            and (target_os == "linux" or guest_arch == "aarch64"),
            f"rootfs qualification requires a supported {target_os} runtime pack")
    workloads = locked_workloads(manifest, lock)
    ids = {entry["attestation"]["image_id"] for entry in workloads}
    require(VM_WORKLOADS <= ids and len(ids) == len(workloads),
            "VM rootfs requires distinct attested Node and Python workloads")
    artifacts = manifest["artifacts"]
    elf_policy = Path(__file__).with_name("verify-openshell-driver-provenance.py")
    check_linux_elf = runpy.run_path(str(elf_policy))["check_linux_elf"]

    def required_artifact(name):
        matches = [artifact for artifact in artifacts if artifact["name"] == name]
        require(len(matches) == 1, f"expected exactly one guest artifact: {name}")
        return matches[0]

    for entry in workloads:
        record = entry["attestation"]
        name = f"runner_rootfs_{record['image_id']}_{guest_arch}"
        rootfs = required_artifact(name)
        binding = required_artifact(name + "_binding")
        verify_vm_binding(directory, binding, entry, rootfs, guest_arch)
        with verified_artifact(directory, rootfs, MAX_ROOTFS_BYTES) as disk:
            def reader(path, limit, keep_bytes=False, expected_sha512=None):
                return read_guest_file(disk, path, limit, keep_bytes=keep_bytes, expected_sha512=expected_sha512)

            verify_workload_files(reader, architectures[guest_arch], record, lock)
            _, init = reader(GUEST_INIT_PATH, GUEST_INIT_LIMIT, keep_bytes=True)
            check_linux_elf(init, "guest init", guest_arch, static=True)
        print("Verified packaged runner, guest init, image marker, and rootfs binding in", name)


def verify_workload_index(reference):
    index = json.loads(docker("manifest", "inspect", reference))
    require(isinstance(index, dict) and index.get("schemaVersion") == 2 and index.get("mediaType") in (
        "application/vnd.oci.image.index.v1+json",
        "application/vnd.docker.distribution.manifest.list.v2+json",
    ), "macOS workload reference must identify an OCI image index")
    images = index.get("manifests")
    require(isinstance(images, list)
            and all(isinstance(image, dict) and isinstance(image.get("platform"), dict) for image in images),
            "workload index manifests must declare their platforms")
    digests = set()
    for arch in ("arm64", "amd64"):
        platform = [image for image in images
                    if image["platform"].get("os") == "linux" and image["platform"].get("architecture") == arch]
        require(len(platform) == 1, f"workload index requires exactly one linux/{arch} image")
        image = platform[0]
        digest = image.get("digest")
        require(image.get("mediaType") in (
            "application/vnd.oci.image.manifest.v1+json",
            "application/vnd.docker.distribution.manifest.v2+json",
        ) and isinstance(digest, str) and re.fullmatch(DIGEST, digest), f"invalid linux/{arch} workload manifest")
        digests.add(digest)
    require(len(digests) == 2, "workload index must have distinct platform manifests")


def locked_workloads(manifest, lock):
    records = [entry for entry in manifest["oci_images"] if entry.get("attestation") is not None]
    require(records, "missing attested workload images")
    for entry in records:
        attestation = entry["attestation"]
        require_locked_runner(lock, attestation["runner_source_digest"], attestation["runner_transport"])
    return records


def verify_pack(directory, lock=None):
    manifest = json.loads((directory / "manifest.json").read_bytes())
    if lock is None:
        lock = load_runner_lock()
    arch = {"x86_64": "amd64", "aarch64": "arm64"}[manifest["target_arch"]]
    macos = manifest["target_os"] == "macos"
    require(not macos or arch == "arm64", "macOS workload packs require Apple Silicon")
    for entry in locked_workloads(manifest, lock):
        ref = entry["reference"]
        require(re.fullmatch(r"ghcr\.io/mitosu-cloud/[a-z0-9._/-]+@" + DIGEST, ref),
                "expected an immutable workload reference")
        if macos:
            verify_workload_index(ref)
        attestation = entry["attestation"]
        docker("pull", "--platform", "linux/" + arch, ref)
        with stopped_container(ref, arch) as cid:
            native = verify_workload(cid, arch, attestation, lock)
        print(f"Verified linux/{arch} packaged runner in {ref}")
        if macos:
            docker("pull", "--platform", "linux/amd64", ref)
            with stopped_container(ref, "amd64") as cid:
                counterpart = verify_amd64_counterpart(cid, attestation, lock)
            for field, pattern in (("source_revision", r"[a-f0-9]{40,64}"), ("lock_digest", DIGEST)):
                expected = native.get(field)
                require(isinstance(expected, str) and re.fullmatch(pattern, expected)
                        and counterpart.get(field) == expected, f"x86-64 workload differs from ARM64 on {field}")
            print(f"Verified linux/amd64 packaged runner and build identity in {ref}")


def load_runner_lock(path=None):
    if path is None:
        path = Path(__file__).resolve().parents[1] / "locks/runner.json"
    return json.loads(path.read_bytes())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="operation", required=True)
    sub.add_parser("qualify").add_argument("reference")
    candidate = sub.add_parser("inspect-candidate", help="compute a proposed runner lock from a local OCI candidate")
    candidate.add_argument("path", type=Path)
    candidate.add_argument("--source-revision", required=True)
    archive = sub.add_parser("verify-archive", help="check both runner binaries against the lock before publishing")
    archive.add_argument("path", type=Path)
    archive.add_argument("--runner-lock", type=Path)
    archive.add_argument("--stage-layout", type=Path, help="write a fresh OCI layout with only verified image blobs")
    extract = sub.add_parser("extract-archive-runner", help="stage a verified runner for a local workload build")
    extract.add_argument("path", type=Path)
    extract.add_argument("architecture", choices=("amd64", "arm64"))
    extract.add_argument("destination", type=Path)
    extract.add_argument("--runner-lock", type=Path)
    pack = sub.add_parser("verify-pack")
    pack.add_argument("directory", type=Path)
    pack.add_argument("--runner-lock", type=Path)
    references = sub.add_parser("verify-pack-runner-lock")
    references.add_argument("directory", type=Path)
    references.add_argument("--runner-lock", type=Path, required=True)
    macos_rootfs = sub.add_parser("verify-macos-rootfs")
    macos_rootfs.add_argument("directory", type=Path)
    macos_rootfs.add_argument("--runner-lock", type=Path)
    linux_rootfs = sub.add_parser("verify-linux-rootfs")
    linux_rootfs.add_argument("directory", type=Path)
    linux_rootfs.add_argument("--runner-lock", type=Path, required=True)
    local = sub.add_parser("verify-local-amd64", help="inspect an already installed image without starting it")
    local.add_argument("reference")
    local.add_argument("approved_workload", type=json.loads)
    local.add_argument("lock_json", type=json.loads)
    args = parser.parse_args()
    try:
        if args.operation == "qualify":
            print(json.dumps(qualify(args.reference), indent=2))
        elif args.operation == "inspect-candidate":
            print(json.dumps(inspect_candidate(args.path, args.source_revision), indent=2))
        elif args.operation == "verify-archive":
            lock = load_runner_lock(args.runner_lock)
            if args.stage_layout is None:
                result = verify_archive(args.path, lock)
            else:
                result = stage_runner_layout(args.path, lock, args.stage_layout)
            print(json.dumps(result, indent=2))
        elif args.operation == "extract-archive-runner":
            verify_archive(args.path, load_runner_lock(args.runner_lock), extract=(args.architecture, args.destination))
        elif args.operation == "verify-pack":
            verify_pack(args.directory, load_runner_lock(args.runner_lock))
        elif args.operation == "verify-pack-runner-lock":
            manifest = json.loads((args.directory / "manifest.json").read_bytes())
            locked_workloads(manifest, load_runner_lock(args.runner_lock))
        elif args.operation == "verify-local-amd64":
            verify_local_amd64(args.reference, args.approved_workload, args.lock_json)
            print("Verified local linux/amd64 workload runner bytes")
        elif args.operation == "verify-linux-rootfs":
            verify_guest_rootfs(args.directory, load_runner_lock(args.runner_lock), "linux")
        else:
            verify_guest_rootfs(args.directory, load_runner_lock(args.runner_lock), "macos")
    except (KeyError, TypeError, ValueError, OSError, tarfile.TarError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
