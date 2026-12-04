#!/usr/bin/env python3
"""Qualify immutable runner inputs and verify workload image contents before signing."""

import argparse
from contextlib import contextmanager
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tarfile

PROFILE = "Noise_NKpsk0+hfs_25519+MLKEM1024_ChaChaPoly_BLAKE2s"
RUNNER = "ghcr.io/mitosu-cloud/mitosurunner"
RUNNER_PATH = "/usr/local/bin/mitosurunner"
MARKER = "/usr/share/mitosu/image.json"
DIGEST = r"sha256:[a-f0-9]{64}"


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
        config = docker("inspect", "--type", "container", "--format", "{{.Image}}", cid)
        require(docker("image", "inspect", "--format", "{{.Os}}/{{.Architecture}}", config)
                == platform, "image configuration has the wrong platform")
        settings = json.loads(docker("image", "inspect", "--format", "{{json .Config}}", config))
        require(settings.get("Entrypoint") == [RUNNER_PATH] and not settings.get("Cmd"),
                "unexpected runner entrypoint or default arguments")
        yield cid
    finally:
        docker("rm", "--volumes", cid)


def read_file(cid, path, limit, keep_bytes=False):
    with subprocess.Popen(["docker", "cp", f"{cid}:{path}", "-"], stdout=subprocess.PIPE) as proc:
        try:
            with tarfile.open(fileobj=proc.stdout, mode="r|") as archive:
                entry = archive.next()
                require(entry is not None and entry.isfile() and Path(entry.name).name == Path(path).name
                        and 0 < entry.size <= limit, f"invalid image file at {path}")
                digest = hashlib.sha256()
                content = bytearray()
                with archive.extractfile(entry) as stream:
                    for chunk in iter(lambda: stream.read(65536), b""):
                        digest.update(chunk)
                        if keep_bytes:
                            content.extend(chunk)
                require(archive.next() is None, f"unexpected files alongside {path}")
            while proc.stdout.read(65536):
                pass
            require(proc.wait() == 0, f"could not read image file {path}")
        finally:
            if proc.poll() is None:
                proc.kill()
    return digest.hexdigest(), content


def qualify(reference):
    require(re.fullmatch(re.escape(RUNNER) + "@" + DIGEST, reference),
            "an immutable runner index reference is required")
    index = json.loads(docker("buildx", "imagetools", "inspect", "--raw", reference))
    hashes = {}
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
            hashes[arch], _ = read_file(cid, RUNNER_PATH, 128 << 20)
    return dict(schema_version=1, status="locked", repository=RUNNER,
                index_digest=reference.split("@")[1], verified_transport=PROFILE,
                binary_path=RUNNER_PATH, binary_sha256=hashes)


def verify_workload(cid, arch, attestation, lock):
    pinned = lock["repository"] + "@" + lock["index_digest"]
    require(lock["status"] == "locked" and lock["verified_transport"] == PROFILE
            and lock["repository"] == RUNNER and attestation["runner_source_digest"] == pinned
            and attestation["runner_transport"] == PROFILE, "unqualified workload runner")
    expected_target = {"amd64": "linux_x86_64", "arm64": "linux_aarch64"}[arch]
    require(attestation["guest_target"] == expected_target, "runner target differs from the pack")
    marker_hash, raw = read_file(cid, MARKER, 65536, keep_bytes=True)
    require(marker_hash == attestation["marker_sha256"], "signed image marker hash mismatch")
    marker = json.loads(raw)
    for field in ("image_id", "profile_revision", "runner_protocol", "runner_transport",
                  "runner_source_digest", "toolchains"):
        require(marker[field] == attestation[field], f"image marker differs on {field}")
    require(marker["architecture"] == arch and marker["tool_user"]["uid"] == attestation["tool_uid"]
            and marker["tool_user"]["gid"] == attestation["tool_gid"]
            and sorted(marker["capabilities"]) == sorted(attestation["capabilities"]),
            "image marker platform, identity or capabilities differ")
    actual, _ = read_file(cid, RUNNER_PATH, 128 << 20)
    require(actual == lock["binary_sha256"][arch], "packaged runner binary hash mismatch")


def verify_pack(directory):
    manifest = json.loads((directory / "manifest.json").read_bytes())
    lock = json.loads((Path(__file__).resolve().parents[1] / "locks/runner.json").read_bytes())
    arch = {"x86_64": "amd64", "aarch64": "arm64"}[manifest["target_arch"]]
    records = [entry for entry in manifest["oci_images"] if entry.get("attestation") is not None]
    require(records, "missing attested workload images")
    for entry in records:
        ref = entry["reference"]
        require(re.fullmatch(r"ghcr\.io/mitosu-cloud/[a-z0-9._/-]+@" + DIGEST, ref),
                "expected an immutable workload reference")
        docker("pull", "--platform", "linux/" + arch, ref)
        with stopped_container(ref, arch) as cid:
            verify_workload(cid, arch, entry["attestation"], lock)
        print("Verified packaged runner in", ref)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="operation", required=True)
    sub.add_parser("qualify").add_argument("reference")
    sub.add_parser("verify-pack").add_argument("directory", type=Path)
    args = parser.parse_args()
    try:
        if args.operation == "qualify":
            print(json.dumps(qualify(args.reference), indent=2))
        else:
            verify_pack(args.directory)
    except (KeyError, TypeError, ValueError, OSError, tarfile.TarError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
