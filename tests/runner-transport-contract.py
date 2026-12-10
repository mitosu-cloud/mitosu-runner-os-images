#!/usr/bin/env python3
import contextlib
import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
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


class MacGuestRootfs(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="runner-guest-test-")
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.pack = self.directory / "pack"
        self.pack.mkdir()
        self.lock = images.load_runner_lock()
        self.runner = b"expected ARM64 runner bytes"
        self.lock["binary_sha256"]["arm64"] = hashlib.sha256(self.runner).hexdigest()
        self.manifest = dict(target_os="macos", target_arch="aarch64", oci_images=[], artifacts=[])
        self.make_workload("ubuntu-26.04-node", compressed=False)
        self.make_workload("ubuntu-26.04-python", compressed=True)

    def make_workload(self, image_id, compressed, *, runner=True, executable=True, marker=True):
        with tempfile.TemporaryDirectory(dir=self.directory) as files:
            files = Path(files)
            runner_path = files / images.RUNNER_PATH.lstrip("/")
            runner_path.parent.mkdir(parents=True)
            if runner:
                runner_path.write_bytes(self.runner)
                runner_path.chmod(0o755 if executable else 0o644)
            marker_path = files / images.MARKER.lstrip("/")
            marker_path.parent.mkdir(parents=True)
            image_marker = json.loads((ROOT / "tests/common/image-marker.valid.json").read_bytes())
            image_marker.update(image_id=image_id, architecture="arm64",
                                runner_source_digest=self.lock["repository"] + "@" + self.lock["index_digest"])
            approved = json.dumps(image_marker).encode()
            marker_path.write_bytes(approved if marker else approved + b" ")
            claim = {key: image_marker[key] for key in (
                "image_id", "profile_revision", "runner_protocol", "runner_transport",
                "runner_source_digest", "toolchains", "capabilities")}
            claim.update(tool_uid=1000, tool_gid=1000, guest_target="linux_aarch64",
                         marker_sha256=hashlib.sha256(approved).hexdigest())
            record = {"attestation": claim}
            name = f"runner_rootfs_{image_id}_aarch64"
            disk = self.directory / f"{name}.ext4"
            disk.unlink(missing_ok=True)
            subprocess.run(["mke2fs", "-q", "-t", "ext4", "-d", files, disk, "16M"],
                           capture_output=True, check=True)
        data = disk.read_bytes()
        artifact = {"name": name, "path": disk.name, "size": len(data),
                    "sha256": hashlib.sha256(data).hexdigest(), "executable": False}
        if compressed:
            encoded = subprocess.check_output(["zstd", "--quiet", "--stdout", disk])
            artifact["transport"] = {"compression": "zstd", "path": disk.name + ".zst",
                                     "size": len(encoded), "sha256": hashlib.sha256(encoded).hexdigest()}
            (self.pack / artifact["transport"]["path"]).write_bytes(encoded)
        else:
            disk.replace(self.pack / disk.name)
        self.manifest["oci_images"] = [item for item in self.manifest["oci_images"]
                                       if item["attestation"]["image_id"] != image_id] + [record]
        self.manifest["artifacts"] = [item for item in self.manifest["artifacts"] if item["name"] != name] + [artifact]
        return artifact

    def verify(self):
        (self.pack / "manifest.json").write_text(json.dumps(self.manifest))
        images.verify_macos_rootfs(self.pack, self.lock)

    def test_reads_raw_and_compressed_ext4_contents(self):
        self.verify()

    def test_rehashed_rootfs_with_alternate_runner_is_rejected(self):
        self.runner = b"wrong ARM64 runner bytes"
        self.make_workload("ubuntu-26.04-python", compressed=True)
        with self.assertRaisesRegex(ValueError, "runner binary hash mismatch"):
            self.verify()

    def test_rehashed_rootfs_with_altered_marker_is_rejected(self):
        self.make_workload("ubuntu-26.04-node", compressed=False, marker=False)
        with self.assertRaisesRegex(ValueError, "marker hash mismatch"):
            self.verify()

    def test_missing_or_nonexecutable_runner_is_rejected(self):
        for available, error in [(False, "missing guest file"), (True, "runner must be executable")]:
            with self.subTest(available=available):
                self.make_workload("ubuntu-26.04-node", compressed=False, runner=available, executable=False)
                with self.assertRaisesRegex(ValueError, error):
                    self.verify()

    def test_zstd_frames_are_pinned_and_bounded(self):
        artifact = self.manifest["artifacts"][1]
        source = self.pack / artifact["transport"]["path"]
        source.write_bytes(source.read_bytes() * 2)
        with self.assertRaisesRegex(ValueError, "exceeds its declared size"):
            self.verify()
        artifact["transport"]["size"] = source.stat().st_size
        with self.assertRaisesRegex(ValueError, "compressed rootfs SHA-256 mismatch"):
            self.verify()
        artifact["transport"]["sha256"] = hashlib.sha256(source.read_bytes()).hexdigest()
        with self.assertRaisesRegex(ValueError, "exactly one zstd frame"):
            self.verify()

    def test_both_required_workloads_must_be_present(self):
        self.manifest["oci_images"].pop()
        with self.assertRaisesRegex(ValueError, "Node and Python workloads"):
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
