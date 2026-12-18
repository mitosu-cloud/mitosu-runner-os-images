#!/usr/bin/env python3

import hashlib
import io
import json
from pathlib import Path
import runpy
import tarfile
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
HELPER = runpy.run_path(str(ROOT / "scripts/prepare-native-workload-release.py"))
LOCK = json.loads((ROOT / "locks/runner.json").read_bytes())
REVISION = "a" * 40
TAG = "v1-test"
IMAGE = "ubuntu-26.04-node"


class NativeReleaseContract(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.stage = self.root / "staging"
        self.stage.mkdir()
        self.output = self.root / "output"

    def fixture(self, architecture, *, platform=None, revision=REVISION):
        stage = self.stage / f"native-workload-{architecture}"
        stage.mkdir()
        archive_path = stage / "image.oci.tar"
        with tarfile.open(archive_path, mode="w") as archive:
            def add(path, data):
                entry = tarfile.TarInfo(path)
                entry.size = len(data)
                archive.addfile(entry, io.BytesIO(data))

            def blob(value, media_type):
                data = json.dumps(value).encode()
                digest = hashlib.sha256(data).hexdigest()
                add(f"blobs/sha256/{digest}", data)
                return {"digest": f"sha256:{digest}", "size": len(data), "mediaType": media_type}

            configuration = blob({
                "architecture": platform or architecture,
                "os": "linux",
                "config": {"Labels": {
                    "org.opencontainers.image.title": IMAGE,
                    "org.opencontainers.image.source": HELPER["SOURCE"],
                    "org.opencontainers.image.revision": REVISION,
                    "dev.mitosu.runner.digest": f'{LOCK["repository"]}@{LOCK["index_digest"]}',
                }},
            }, HELPER["OCI_CONFIG"])
            manifest = blob({"schemaVersion": 2, "config": configuration, "layers": []}, HELPER["OCI_MANIFEST"])
            add("oci-layout", b'{"imageLayoutVersion":"1.0.0"}')
            add("index.json", json.dumps({"schemaVersion": 2, "manifests": [manifest]}).encode())
        data = archive_path.read_bytes()
        receipt = {
            "schema_version": 1,
            "source_revision": revision,
            "release_tag": TAG,
            "image_id": IMAGE,
            "architecture": architecture,
            "verification": "native",
            "runner_sha256": LOCK["binary_sha256"][architecture],
            "runner_sha512": LOCK["binary_sha512"][architecture],
            "archive_sha256": hashlib.sha256(data).hexdigest(),
            "archive_sha512": hashlib.sha512(data).hexdigest(),
            "configuration_digest": configuration["digest"],
        }
        (stage / "receipt.json").write_text(json.dumps(receipt))
        return manifest["digest"]

    def prepare(self, selection="both"):
        HELPER["prepare"](self.stage, self.output, selection, REVISION, TAG, IMAGE, LOCK)
        return json.loads((self.output / "verified-report.json").read_bytes())["images"][0]

    def test_index_preserves_the_two_native_manifests(self):
        amd64, arm64 = self.fixture("amd64"), self.fixture("arm64")
        image = self.prepare()
        data = (self.output / "index.json").read_bytes()
        self.assertEqual(image["index_digest"], "sha256:" + hashlib.sha256(data).hexdigest())
        manifests = json.loads(data)["manifests"]
        self.assertEqual([(item["platform"], item["digest"]) for item in manifests],
                         [({"os": "linux", "architecture": "amd64"}, amd64),
                          ({"os": "linux", "architecture": "arm64"}, arm64)])
        self.assertEqual(image["architectures"]["arm64"]["verification"], "native")

    def test_single_native_architecture_has_no_index(self):
        digest = self.fixture("arm64")
        image = self.prepare("arm64")
        self.assertEqual(image["architectures"]["arm64"]["manifest_digest"], digest)
        self.assertNotIn("index_digest", image)

    def test_wrong_platform_is_rejected(self):
        self.fixture("arm64", platform="amd64")
        with self.assertRaisesRegex(ValueError, "OCI platform mismatch"):
            self.prepare("arm64")
        self.assertFalse(self.output.exists())

    def test_wrong_revision_is_rejected(self):
        self.fixture("amd64")
        self.fixture("arm64", revision="b" * 40)
        with self.assertRaisesRegex(ValueError, "source_revision mismatch"):
            self.prepare()
        self.assertFalse(self.output.exists())

    def test_missing_architecture_is_rejected(self):
        self.fixture("amd64")
        with self.assertRaisesRegex(ValueError, "architecture artifact set"):
            self.prepare()

    def test_receipt_must_bind_smoke_configuration_and_both_checksums(self):
        self.fixture("amd64")
        path = self.stage / "native-workload-amd64/receipt.json"
        original = json.loads(path.read_bytes())
        for field, error in {
            "configuration_digest": "smoke-tested configuration",
            "archive_sha256": "archive hash mismatch",
            "archive_sha512": "archive hash mismatch",
            "runner_sha512": "runner_sha512 mismatch",
        }.items():
            with self.subTest(field=field):
                path.write_text(json.dumps({**original, field: "invalid"}))
                with self.assertRaisesRegex(ValueError, error):
                    self.prepare("amd64")


if __name__ == "__main__":
    unittest.main(verbosity=2)
