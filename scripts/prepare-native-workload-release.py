#!/usr/bin/env python3
"""Bind smoke-tested native workload archives to an immutable release report."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import sys
import tarfile


REPOSITORY = "ghcr.io/mitosu-cloud/runner-os"
SOURCE = "https://github.com/mitosu-cloud/mitosu-runner-os-images"
OCI_MANIFEST = "application/vnd.oci.image.manifest.v1+json"
OCI_CONFIG = "application/vnd.oci.image.config.v1+json"
OCI_INDEX = "application/vnd.oci.image.index.v1+json"
METADATA_LIMIT = 1024 * 1024
DIGEST = re.compile(r"sha256:[0-9a-f]{64}")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def metadata(archive, name):
    entries = [entry for entry in archive.getmembers() if entry.name == name]
    require(len(entries) == 1 and entries[0].isfile() and entries[0].size <= METADATA_LIMIT,
            f"missing or invalid OCI metadata: {name}")
    with archive.extractfile(entries[0]) as stream:
        return stream.read()


def blob(archive, descriptor, media_type):
    digest = descriptor["digest"]
    require(DIGEST.fullmatch(digest) and descriptor["mediaType"] == media_type,
            f"invalid OCI descriptor: {digest}")
    contents = metadata(archive, "blobs/sha256/" + digest.removeprefix("sha256:"))
    require(descriptor["size"] == len(contents), f"OCI blob size mismatch: {digest}")
    require(digest == "sha256:" + hashlib.sha256(contents).hexdigest(),
            f"OCI blob digest mismatch: {digest}")
    return json.loads(contents)


def verify_stage(stage, architecture, source_revision, release_tag, image_id, runner_lock):
    receipt = json.loads((stage / "receipt.json").read_bytes())
    expected = {
        "schema_version": 1,
        "source_revision": source_revision,
        "release_tag": release_tag,
        "image_id": image_id,
        "architecture": architecture,
        "verification": "native",
        "runner_sha256": runner_lock["binary_sha256"][architecture],
        "runner_sha512": runner_lock["binary_sha512"][architecture],
    }
    for key, value in expected.items():
        require(receipt[key] == value, f"{architecture} receipt {key} mismatch")

    path = stage / "image.oci.tar"
    sha256, sha512 = hashlib.sha256(), hashlib.sha512()
    with path.open("rb") as stream:
        while chunk := stream.read(1024 * 1024):
            sha256.update(chunk)
            sha512.update(chunk)
        require(receipt["archive_sha256"] == sha256.hexdigest() and
                receipt["archive_sha512"] == sha512.hexdigest(), f"{architecture} archive hash mismatch")
        stream.seek(0)
        with tarfile.open(fileobj=stream, mode="r:") as archive:
            layout = json.loads(metadata(archive, "oci-layout"))
            require(layout["imageLayoutVersion"] == "1.0.0", "unexpected OCI layout version")
            index = json.loads(metadata(archive, "index.json"))
            require(index["schemaVersion"] == 2 and len(index["manifests"]) == 1,
                    "expected one manifest in the native OCI archive")
            descriptor = index["manifests"][0]
            manifest = blob(archive, descriptor, OCI_MANIFEST)
            require(manifest["schemaVersion"] == 2, "unexpected OCI manifest version")
            config_descriptor = manifest["config"]
            require(config_descriptor["digest"] == receipt["configuration_digest"],
                    f"{architecture} image differs from the smoke-tested configuration")
            config = blob(archive, config_descriptor, OCI_CONFIG)
    require(config["os"] == "linux" and config["architecture"] == architecture,
            f"{architecture} OCI platform mismatch")
    labels = config["config"]["Labels"]
    for key, value in {
        "org.opencontainers.image.title": image_id,
        "org.opencontainers.image.source": SOURCE,
        "org.opencontainers.image.revision": source_revision,
        "dev.mitosu.runner.digest": runner_lock["repository"] + "@" + runner_lock["index_digest"],
    }.items():
        require(labels.get(key) == value, f"{architecture} OCI label mismatch: {key}")
    return {
        "mediaType": OCI_MANIFEST,
        "digest": descriptor["digest"],
        "size": descriptor["size"],
        "platform": {"os": "linux", "architecture": architecture},
    }


def prepare(staging, output, selection, source_revision, release_tag, image_id, runner_lock):
    architectures = ("amd64", "arm64") if selection == "both" else (selection,)
    stages = {arch: staging / f"native-workload-{arch}" for arch in architectures}
    require(set(staging.iterdir()) == set(stages.values()), "unexpected architecture artifact set")
    manifests = [verify_stage(stages[arch], arch, source_revision, release_tag, image_id, runner_lock)
                 for arch in architectures]
    require(len({manifest["digest"] for manifest in manifests}) == len(manifests),
            "duplicate native manifest digests")
    image = {"image_id": image_id, "architectures": {}}
    for architecture, manifest in zip(architectures, manifests):
        digest = manifest["digest"]
        image["architectures"][architecture] = {
            "reference": f"{REPOSITORY}:{image_id}-{release_tag}-{architecture}@{digest}",
            "manifest_digest": digest,
            "verification": "native",
        }
    output.mkdir(mode=0o700)
    if len(manifests) == 2:
        index = {"schemaVersion": 2, "mediaType": OCI_INDEX, "manifests": manifests}
        contents = json.dumps(index, separators=(",", ":")).encode()
        digest = "sha256:" + hashlib.sha256(contents).hexdigest()
        (output / "index.json").write_bytes(contents)
        image.update(index_digest=digest, index_reference=f"{REPOSITORY}@{digest}")
    report = {"schema_version": 1, "repository": REPOSITORY, "release_tag": release_tag,
              "source_revision": source_revision, "images": [image]}
    (output / "verified-report.json").write_text(json.dumps(report, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("staging", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--architecture", required=True, choices=("amd64", "arm64", "both"))
    parser.add_argument("--source-revision", required=True)
    parser.add_argument("--release-tag", required=True)
    parser.add_argument("--image-id", required=True)
    parser.add_argument("--runner-lock", required=True, type=Path)
    args = parser.parse_args()
    try:
        prepare(args.staging, args.output, args.architecture, args.source_revision, args.release_tag,
                args.image_id, json.loads(args.runner_lock.read_bytes()))
    except (OSError, ValueError, KeyError, TypeError, tarfile.TarError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
