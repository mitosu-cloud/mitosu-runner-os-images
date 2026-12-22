#!/usr/bin/env python3
"""Verify the exact raw/compressed inventory of a runtime-pack source directory."""

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import stat
import subprocess

from jsonschema import Draft7Validator, ValidationError

MAX_MANIFEST_BYTES = 1024 * 1024
MAX_PACK_BYTES = 32 * 1024**3
CONTROLS = {"manifest.json", "manifest.sig", "manifest.ml-dsa-87.sig", "complete", "ed25519-public-key.hex", "release-handoff.json"}


def fail(message):
    raise SystemExit(f"error: {message}")


def unique_fields(pairs):
    fields = {}
    for key, value in pairs:
        if key in fields:
            raise ValueError(f"duplicate manifest field {key!r}")
        fields[key] = value
    return fields


def reject_non_integer(value):
    raise ValueError(f"manifest numbers must be integers ({value[:40]!r})")


def load_manifest(path):
    with path.open("rb") as stream:
        data = stream.read(MAX_MANIFEST_BYTES + 1)
    if len(data) > MAX_MANIFEST_BYTES:
        fail("manifest exceeds 1 MiB")
    try:
        manifest = json.loads(
            data.decode("utf-8"),
            object_pairs_hook=unique_fields,
            parse_float=reject_non_integer,
            parse_constant=reject_non_integer,
        )
    except (ValueError, RecursionError) as error:
        fail(f"invalid runtime-pack manifest JSON: {error}")

    schema_path = Path(__file__).resolve().parents[1] / "schemas/runtime-pack.schema.json"
    schema = json.loads(schema_path.read_text(encoding="utf-8"))
    try:
        Draft7Validator(schema).validate(manifest)
    except ValidationError as error:
        if list(error.absolute_path) == ["schema_version"]:
            fail("runtime-pack manifest requires schema version 4")
        fail(f"invalid runtime-pack manifest schema: {error.message}")
    return manifest


def paths_valid(paths):
    folded = [path.lower() for path in paths]
    if len(set(folded)) != len(folded):
        fail("duplicate or case-colliding artifact path")
    for path in folded:
        parts = PurePosixPath(path).parts
        if not parts or parts[0] in CONTROLS:
            fail("artifact path overlaps a runtime-pack control file")
        if any(other != path and other.startswith(path + "/") for other in folded):
            fail("artifact path is a prefix of another path")


def verify_stream(stream, artifact, label):
    sha256 = hashlib.sha256()
    sha512 = hashlib.sha512()
    size = 0
    while chunk := stream.read(128 * 1024):
        size += len(chunk)
        if size > artifact["size"]:
            fail(f"{label} exceeds declared size")
        sha256.update(chunk)
        sha512.update(chunk)
    if size != artifact["size"]:
        fail(f"{label} size mismatch")
    if sha256.hexdigest() != artifact["sha256"]:
        fail(f"{label} SHA-256 mismatch")
    if sha512.hexdigest() != artifact["sha512"]:
        fail(f"{label} SHA-512 mismatch")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pack", type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--signed", action="store_true")
    mode.add_argument("--manifest-only", action="store_true")
    parser.add_argument("--manifest-snapshot", type=Path)
    args = parser.parse_args()
    manifest_path = args.manifest_snapshot or (args.pack / "manifest.json")
    manifest = load_manifest(manifest_path)
    artifacts = manifest["artifacts"]
    paths_valid([item["path"] for item in artifacts])
    paths_valid([item.get("transport", item)["path"] for item in artifacts])
    if len({item["name"] for item in artifacts}) != len(artifacts):
        fail("duplicate artifact name")
    total = sum(item["size"] for item in artifacts)
    transport_total = sum(item.get("transport", item)["size"] for item in artifacts)
    if max(total, transport_total) > MAX_PACK_BYTES:
        fail("runtime pack exceeds 32 GiB")
    images = manifest["oci_images"]
    image_names = {item["name"] for item in images}
    if len(image_names) != len(images):
        fail("duplicate OCI image name")

    control_images = {"openshell_supervisor_image", "openshell_sandbox_runtime_image"}
    identities = set()
    for item in images:
        if "attestation" not in item:
            continue
        if item["name"] in control_images:
            fail("OpenShell control images must not include a workload attestation")
        attestation = item["attestation"]
        identity = (attestation["image_id"], attestation["guest_target"])
        if identity in identities:
            fail("duplicate attested image and guest target")
        identities.add(identity)

    if len(image_names & control_images) == 1:
        fail("OpenShell runtime images must be supplied together")

    if args.manifest_only:
        return

    expected = {"manifest.json"}
    if args.signed:
        expected.update(("manifest.sig", "manifest.ml-dsa-87.sig"))
        expected.update(name for name in ["ed25519-public-key.hex", "release-handoff.json"] if (args.pack / name).exists())
    for item in artifacts:
        download = item.get("transport", item)
        relative = download["path"]
        expected.add(relative)
        source = args.pack
        for component in PurePosixPath(relative).parts:
            source /= component
            if source.is_symlink():
                fail(f"artifact path traverses a symlink: {relative}")
        if not source.is_file():
            fail(f"artifact is missing or not a regular file: {relative}")
        if source.stat().st_size != download["size"]:
            fail(f"artifact size mismatch: {relative}")
        executable = item["executable"] if "transport" not in item else False
        if bool(source.stat().st_mode & 0o111) != executable:
            fail(f"artifact executable mode mismatch: {relative}")
        with source.open("rb") as stream:
            verify_stream(stream, download, f"artifact {relative}")
        if "transport" in item:
            listing = subprocess.run(["zstd", "--list", "--quiet", str(source)], capture_output=True, text=True, check=True)
            rows = listing.stdout.splitlines()
            if len(rows) != 2 or rows[1].split()[:2] != ["1", "0"]:
                fail("compressed artifact must contain exactly one zstd frame without skippable frames")
            with subprocess.Popen(["zstd", "--decompress", "--stdout", "--quiet", "--memory=64MB", str(source)], stdout=subprocess.PIPE) as process:
                try:
                    verify_stream(process.stdout, item, f"expanded artifact {item['path']}")
                    if process.wait() != 0:
                        fail("compressed artifact decoding failed")
                finally:
                    if process.poll() is None:
                        process.kill()

    for directory, directories, files in os.walk(args.pack, followlinks=False):
        for name in directories + files:
            path = Path(directory) / name
            mode = path.lstat().st_mode
            if not (stat.S_ISDIR(mode) or stat.S_ISREG(mode)):
                fail("runtime pack contains a symlink or special file")
            if stat.S_ISREG(mode) and path.relative_to(args.pack).as_posix() not in expected:
                fail(f"runtime pack contains an undeclared file: {path.name}")
    print(json.dumps({"status": "validated", "pack_id": manifest["pack_id"], "artifact_count": len(artifacts), "total_size": total, "transport_size": transport_total}, sort_keys=True))


if __name__ == "__main__":
    main()
