#!/usr/bin/env python3
"""Check the OpenShell release report against the reviewed source pin."""

import argparse
import json
from pathlib import Path
import re


def require(condition, message):
    if not condition:
        raise SystemExit(f"error: {message}")


def unique_fields(pairs):
    fields = dict(pairs)
    require(len(fields) == len(pairs), "duplicate field in OpenShell JSON")
    return fields


def read_object(path):
    require(path.is_file() and not path.is_symlink(), "expected a regular OpenShell JSON file")
    try:
        value = json.loads(path.read_bytes(), object_pairs_hook=unique_fields)
    except (OSError, ValueError) as exc:
        raise SystemExit(f"error: cannot read OpenShell JSON: {exc}") from exc
    require(isinstance(value, dict), "expected an OpenShell JSON object")
    return value


def digest(value):
    return isinstance(value, str) and re.fullmatch(r"sha256:[0-9a-f]{64}", value)


def check_image(component, image):
    repository = f"ghcr.io/mitosu-cloud/openshell-{component}"
    require(isinstance(image, dict) and digest(image.get("index_digest")),
            f"missing qualified {component} image digest")
    require(image.get("repository") == repository and
            image.get("index_reference") == f"{repository}@{image['index_digest']}",
            f"incorrect {component} image reference")
    manifests = image.get("manifests")
    require(isinstance(manifests, dict) and manifests.keys() == {"amd64", "arm64"}
            and all(map(digest, manifests.values())) and manifests["amd64"] != manifests["arm64"],
            f"expected distinct {component} AMD64 and ARM64 image digests")
    proof = image.get("provenance")
    require(isinstance(proof, dict) and proof.get("type") == "github-build-provenance"
            and isinstance(proof.get("attestation_id"), str) and proof["attestation_id"].strip(),
            f"missing {component} build provenance")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--allow-pending", action="store_true")
    mode.add_argument("--report", type=Path)
    args = parser.parse_args()
    lock = read_object(Path(__file__).resolve().parents[1] / "locks/openshell.json")
    revision = lock.get("source_revision")
    require(isinstance(revision, str) and re.fullmatch(r"[0-9a-f]{40}", revision),
            "invalid OpenShell source revision")
    if args.report is not None:
        lock["release"] = read_object(args.report)
    if args.allow_pending and "release" in lock and lock["release"] is None:
        return
    report = lock.get("release")
    require(isinstance(report, dict) and report.get("source_revision") == revision,
            "missing reviewed control image release for the selected source revision")
    require(type(report.get("schema_version")) is int and report["schema_version"] == 1
            and isinstance(report.get("release_tag"), str)
            and re.fullmatch(r"[a-z0-9][a-z0-9._-]{0,63}", report["release_tag"]),
            "invalid OpenShell report version or release tag")
    images = report.get("images")
    require(isinstance(images, dict) and images.keys() == {"supervisor", "sandbox"},
            "expected supervisor and sandbox control images")
    for component in ("supervisor", "sandbox"):
        check_image(component, images[component])
    print(json.dumps(lock, indent=2, allow_nan=False))


if __name__ == "__main__":
    main()
