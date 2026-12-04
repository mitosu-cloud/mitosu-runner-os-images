#!/usr/bin/env python3
import contextlib
import hashlib
import importlib.util
import json
from pathlib import Path
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("runner_images", ROOT / "scripts/verify-runner-images.py")
images = importlib.util.module_from_spec(spec)
spec.loader.exec_module(images)


class PackagedRunner(unittest.TestCase):
    def setUp(self):
        self.lock = json.loads((ROOT / "locks/runner.json").read_bytes())
        self.marker = json.loads((ROOT / "tests/common/image-marker.valid.json").read_bytes())
        self.marker["runner_source_digest"] = self.lock["repository"] + "@" + self.lock["index_digest"]
        self.claim = {key: self.marker[key] for key in (
            "image_id", "profile_revision", "runner_protocol", "runner_transport",
            "runner_source_digest", "toolchains", "capabilities")}
        self.claim.update(tool_uid=1000, tool_gid=1000, guest_target="linux_x86_64")
        self.arch = self.marker["architecture"]
        self.binary_hash = self.lock["binary_sha256"][self.arch]
        self.claim["marker_sha256"] = self.marker_file()[0]

    def marker_file(self):
        raw = json.dumps(self.marker).encode()
        return hashlib.sha256(raw).hexdigest(), raw

    def verify(self):
        def read(_, path, limit, keep_bytes=False):
            if path == images.MARKER:
                self.assertTrue(keep_bytes)
                return self.marker_file()
            self.assertEqual(path, images.RUNNER_PATH)
            return self.binary_hash, b""

        with patch.object(images, "read_file", side_effect=read):
            images.verify_workload("container", self.arch, self.claim, self.lock)

    def test_verified_workload(self):
        self.verify()

    def test_other_platform_binary(self):
        self.binary_hash = self.lock["binary_sha256"]["arm64"]
        with self.assertRaisesRegex(ValueError, "binary hash mismatch"):
            self.verify()

    def test_substituted_marker(self):
        self.marker["profile_revision"] += 1
        with self.assertRaisesRegex(ValueError, "marker hash mismatch"):
            self.verify()

    def test_signed_marker_with_incorrect_transport(self):
        self.marker["runner_transport"] = "classical"
        self.claim["marker_sha256"] = self.marker_file()[0]
        with self.assertRaisesRegex(ValueError, "differs on runner_transport"):
            self.verify()

    def test_incorrect_guest_target(self):
        self.claim["guest_target"] = "linux_aarch64"
        with self.assertRaisesRegex(ValueError, "target differs"):
            self.verify()

    def test_incorrect_source_claim(self):
        self.claim["runner_source_digest"] += "0"
        with self.assertRaisesRegex(ValueError, "unqualified"):
            self.verify()


class RunnerQualification(unittest.TestCase):
    def run_check(self, architectures, profiles):
        index = [{"platform": {"os": "linux", "architecture": arch},
                  "digest": "sha256:" + str(i) * 64} for i, arch in enumerate(architectures, 1)]

        def docker(*args):
            if args[0] == "buildx":
                return json.dumps({"manifests": index})
            if args[0] == "run":
                self.assertEqual(args[-1], "check-transport")
                return profiles[args[args.index("--platform") + 1]]
            self.assertEqual(args[0], "pull")

        def stopped(_, arch):
            return contextlib.nullcontext(arch)

        with patch.object(images, "docker", side_effect=docker), \
             patch.object(images, "stopped_container", side_effect=stopped), \
             patch.object(images, "read_file", side_effect=lambda arch, *_: (arch, b"")):
            return images.qualify(images.RUNNER + "@sha256:" + "a" * 64)

    def test_alternate_entrypoint_or_default_arguments_refused(self):
        settings = [
            {"Entrypoint": ["/bin/sh"]},
            {"Entrypoint": [images.RUNNER_PATH, "--version"]},
            {"Entrypoint": [images.RUNNER_PATH], "Cmd": ["--version"]},
        ]
        for config in settings:
            with self.subTest(config=config):
                with patch.object(images, "docker", side_effect=[
                    "container", "image", "linux/amd64", json.dumps(config), "",
                ]) as docker:
                    with self.assertRaisesRegex(ValueError, "entrypoint"):
                        with images.stopped_container("workload", "amd64"):
                            self.fail("unexpected image configuration passed")
                    docker.assert_called_with("rm", "--volumes", "container")

    def test_both_binaries_checked(self):
        profiles = dict.fromkeys(("linux/amd64", "linux/arm64"), images.PROFILE)
        self.assertEqual(self.run_check(["amd64", "arm64"], profiles)["binary_sha256"],
                         {"amd64": "amd64", "arm64": "arm64"})

    def test_ambiguous_platform_rejected(self):
        with self.assertRaisesRegex(ValueError, "ambiguous"):
            self.run_check(["amd64", "amd64"], {})

    def test_classical_second_platform_rejected(self):
        with self.assertRaisesRegex(ValueError, "arm64.*hybrid"):
            self.run_check(["amd64", "arm64"], {"linux/amd64": images.PROFILE, "linux/arm64": "classical"})


if __name__ == "__main__":
    unittest.main()
