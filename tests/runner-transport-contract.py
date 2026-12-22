#!/usr/bin/env python3
import base64
import contextlib
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("runner_images", ROOT / "scripts/verify-runner-images.py")
images = importlib.util.module_from_spec(spec)
spec.loader.exec_module(images)


class RunnerArchive(unittest.TestCase):
    source_revision = "1" * 40

    @staticmethod
    def add(archive, name, contents, mode=0o644):
        entry = tarfile.TarInfo(name)
        entry.size = len(contents)
        entry.mode = mode
        archive.addfile(entry, io.BytesIO(contents))

    def fixture(self):
        def blob(contents):
            if not isinstance(contents, bytes):
                contents = json.dumps(contents).encode()
            digest = hashlib.sha256(contents).hexdigest()
            files[f"blobs/sha256/{digest}"] = contents
            return {"digest": f"sha256:{digest}", "size": len(contents)}

        files, platforms, sha256, sha512 = {}, [], {}, {}
        for arch in ("amd64", "arm64"):
            executable = f"runner-{arch}".encode()
            sha256[arch] = hashlib.sha256(executable).hexdigest()
            sha512[arch] = hashlib.sha512(executable).hexdigest()
            layer = io.BytesIO()
            with tarfile.open(fileobj=layer, mode="w:gz") as filesystem:
                self.add(filesystem, images.RUNNER_PATH.lstrip("/"), executable, mode=0o755)
            layer_descriptor = blob(layer.getvalue())
            platform = {"os": "linux", "architecture": arch}
            config = blob(dict(platform, config={"Entrypoint": [images.RUNNER_PATH], "Labels": {
                "org.opencontainers.image.revision": self.source_revision,
                "org.opencontainers.image.source": "https://github.com/mitosu-cloud/mitosurunner",
            }}))
            manifest = blob({"config": config, "layers": [layer_descriptor]})
            platforms.append(dict(manifest, platform=platform))
        index = blob({"manifests": platforms})
        lock = images.runner_lock(images.RUNNER + "@" + index["digest"], sha256, sha512)
        files["index.json"] = json.dumps({"schemaVersion": 2, "manifests": [index]}).encode()
        files["oci-layout"] = b'{"imageLayoutVersion":"1.0.0"}'
        return files, lock, layer_descriptor

    def write_archive(self, path, files):
        with tarfile.open(path, "w:") as archive:
            for name, contents in files.items():
                self.add(archive, name, contents)

    def test_archive_requires_the_locked_index_layers_and_binaries(self):
        files, lock, layer_descriptor = self.fixture()
        hashes = lock["binary_sha256"]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "runner.tar"
            self.write_archive(path, files)
            receipt = images.verify_archive(path, lock)
            self.assertEqual(receipt["binary_sha256"], hashes)
            self.assertEqual(receipt["binary_sha512"], lock["binary_sha512"])
            for arch in ("amd64", "arm64"):
                destination = Path(directory) / arch
                images.verify_archive(path, lock, extract=(arch, destination))
                self.assertEqual(destination.read_bytes(), f"runner-{arch}".encode())
                self.assertEqual(destination.stat().st_mode & 0o777, 0o755)
                with self.assertRaises(FileExistsError):
                    images.verify_archive(path, lock, extract=(arch, destination))
            wrong_index = dict(lock, index_digest="sha256:" + "0" * 64)
            with self.assertRaisesRegex(ValueError, "exact locked index"):
                images.verify_archive(path, wrong_index)
            wrong_binary = dict(lock, binary_sha256=dict(hashes, arm64="0" * 64))
            destination = Path(directory) / "unverified"
            with self.assertRaisesRegex(ValueError, "binary hash mismatch"):
                images.verify_archive(path, wrong_binary, extract=("amd64", destination))
            self.assertFalse(destination.exists())
            wrong_sha512 = dict(lock, binary_sha512=dict(lock["binary_sha512"], arm64="0" * 128))
            with self.assertRaisesRegex(ValueError, "archived runner binary SHA-512 mismatch"):
                images.verify_archive(path, wrong_sha512, extract=("amd64", destination))
            self.assertFalse(destination.exists())
            layer_name = layer_descriptor["digest"].replace(":", "/")
            contents = files[f"blobs/{layer_name}"]
            files[f"blobs/{layer_name}"] = bytes([contents[0] ^ 1]) + contents[1:]
            self.write_archive(path, files)
            with self.assertRaisesRegex(ValueError, "blob hash mismatch"):
                images.verify_archive(path, lock)

    def test_runner_proof_checks_exact_lock_and_distinct_authorities(self):
        files, lock, _ = self.fixture()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            archive = root / "runner.tar"
            self.write_archive(archive, files)
            lock_path = root / "runner.json"
            lock_path.write_text(json.dumps(lock))
            tool = ROOT / "scripts/runner-lock-proof.sh"
            env = os.environ.copy()
            for role in ("RUNNER_LOCK", "APPROVAL", "PACK"):
                private, public = root / f"{role}.pem", root / f"{role}.der"
                subprocess.run(["openssl", "genpkey", "-algorithm", "ML-DSA-87", "-out", private], check=True)
                private.chmod(0o600)
                subprocess.run(
                    ["openssl", "pkey", "-in", private, "-pubout", "-outform", "DER", "-out", public],
                    check=True,
                )
                env[f"{role}_PIN_B64"] = base64.b64encode(public.read_bytes()).decode()

            arguments = [tool, "sign", lock_path, archive, root / "RUNNER_LOCK.der", root / "RUNNER_LOCK.pem"]
            proof = subprocess.run(arguments, capture_output=True, check=True)
            env["RUNNER_LOCK_PROOF_B64"] = proof.stdout.decode().strip()
            verify = [tool, "verify", lock_path]
            response = subprocess.run(verify, capture_output=True, check=True, env=env)
            self.assertEqual(response.stdout, lock_path.read_bytes())

            for variable, value in (
                ("RUNNER_LOCK_PROOF_B64", ""),
                ("RUNNER_LOCK_PROOF_B64", "A" * 6172),
            ):
                with self.subTest(variable=variable, value_length=len(value)):
                    rejected = subprocess.run(verify, capture_output=True, env=dict(env, **{variable: value}))
                    self.assertNotEqual(rejected.returncode, 0)
                    self.assertEqual(rejected.stdout, b"")

            for role in ("APPROVAL", "PACK"):
                with self.subTest(reused_key=role):
                    reused = subprocess.run(
                        [*arguments[:4], root / f"{role}.der", root / f"{role}.pem"],
                        capture_output=True, check=True,
                    )
                    rejected = subprocess.run(verify, capture_output=True, env=dict(
                        env, RUNNER_LOCK_PIN_B64=env[f"{role}_PIN_B64"],
                        RUNNER_LOCK_PROOF_B64=reused.stdout.decode().strip(),
                    ))
                    self.assertNotEqual(rejected.returncode, 0)
                    self.assertIn(b"distinct signing key", rejected.stderr)

            lock_path.write_text(json.dumps(lock) + "\n")
            self.assertNotEqual(subprocess.run(verify, capture_output=True, env=env).returncode, 0)
            lock["binary_sha256"]["arm64"] = "0" * 64
            lock_path.write_text(json.dumps(lock))
            rejected = subprocess.run(arguments, capture_output=True)
            self.assertNotEqual(rejected.returncode, 0)
            self.assertIn(b"archived runner binary hash mismatch", rejected.stderr)
            lock["binary_sha256"]["arm64"] = hashlib.sha256(b"runner-arm64").hexdigest()
            lock["binary_sha512"]["arm64"] = "0" * 128
            lock_path.write_text(json.dumps(lock))
            rejected = subprocess.run(arguments, capture_output=True)
            self.assertNotEqual(rejected.returncode, 0)
            self.assertIn(b"archived runner binary SHA-512 mismatch", rejected.stderr)

            lock["schema_version"] = 1
            del lock["binary_sha512"]
            lock_path.write_text(json.dumps(lock))
            rejected = subprocess.run(arguments, capture_output=True)
            self.assertNotEqual(rejected.returncode, 0)
            self.assertIn(b"approval requires schema 2", rejected.stderr)

    def test_staged_layout_contains_only_the_approved_image(self):
        files, lock, layer = self.fixture()
        extras = {"unreferenced": b"untrusted archive member", "blobs/sha256/" + "0" * 64: b"unreferenced blob"}
        files.update(extras)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            archive, layout = root / "runner.tar", root / "layout"
            self.write_archive(archive, files)
            receipt = images.stage_runner_layout(archive, lock, layout)
            self.assertEqual(receipt["reference"], lock["repository"] + "@" + lock["index_digest"])
            expected = files.keys() - extras.keys()
            seen = {str(path.relative_to(layout)) for path in layout.rglob("*") if path.is_file()}
            self.assertEqual(seen, expected)
            for name in seen - {"index.json", "oci-layout"}:
                self.assertEqual((layout / name).read_bytes(), files[name])
            with self.assertRaisesRegex(ValueError, "already exists"):
                images.stage_runner_layout(archive, lock, layout)
            files["blobs/" + layer["digest"].replace(":", "/")] = b"changed layer"
            self.write_archive(archive, files)
            bad = root / "bad"
            with self.assertRaisesRegex(ValueError, "blob size mismatch"):
                images.stage_runner_layout(archive, lock, bad)
            self.assertFalse(bad.exists())

    def test_candidate_can_be_reviewed_without_publishing_it(self):
        files, expected, _ = self.fixture()
        with tempfile.TemporaryDirectory() as directory:
            archive = Path(directory) / "runner.tar"
            self.write_archive(archive, files)
            self.assertEqual(images.inspect_candidate(archive, self.source_revision), expected)
            with self.assertRaisesRegex(ValueError, "does not match the selected runner source revision"):
                images.inspect_candidate(archive, "2" * 40)

    def test_publisher_checks_workload_against_authenticated_lock(self):
        _, lock, _ = self.fixture()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            lock_path = root / "verified-runner.json"
            lock_path.write_text(json.dumps(lock))
            claim = {
                "runner_source_digest": lock["repository"] + "@" + lock["index_digest"],
                "runner_transport": images.PROFILE,
            }
            manifest = root / "manifest.json"
            manifest.write_text(json.dumps({"oci_images": [{"attestation": claim}]}))
            verify = [sys.executable, ROOT / "scripts/verify-runner-images.py", "verify-pack-runner-lock", root,
                      "--runner-lock", lock_path]
            subprocess.run(verify, capture_output=True, check=True)
            claim["runner_source_digest"] = lock["repository"] + "@sha256:" + "0" * 64
            manifest.write_text(json.dumps({"oci_images": [{"attestation": claim}]}))
            rejected = subprocess.run(verify, capture_output=True)
            self.assertNotEqual(rejected.returncode, 0)
            self.assertIn(b"unqualified workload runner", rejected.stderr)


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
        def read(_, path, limit, keep_bytes=False, expected_sha512=None):
            if path == images.MARKER:
                self.assertTrue(keep_bytes)
                return self.marker_file()
            self.assertEqual(path, images.RUNNER_PATH)
            self.assertEqual(expected_sha512, self.lock["binary_sha512"][self.arch])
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


class LocalWorkload(unittest.TestCase):
    def setUp(self):
        self.lock = images.load_runner_lock()
        self.source = self.lock["repository"] + "@" + self.lock["index_digest"]
        self.image_id = "ubuntu-26.04-node"
        self.reference = "registry.example/workload@sha256:" + "a" * 64
        self.marker = json.loads((ROOT / "tests/common/image-marker.valid.json").read_bytes())
        self.marker.update(image_id=self.image_id, runner_source_digest=self.source)
        attestation = {key: self.marker[key] for key in (
            "image_id", "profile_revision", "runner_protocol", "runner_transport",
            "runner_source_digest", "toolchains", "capabilities")}
        attestation.update(guest_target="linux_aarch64", tool_uid=1000, tool_gid=1000)
        self.workload = dict(reference=self.reference, attestation=attestation)
        self.binary_hash = self.lock["binary_sha256"]["amd64"]

    def verify(self):
        labels = json.dumps({"dev.mitosu.image.id": self.image_id, "dev.mitosu.runner.digest": self.source})
        files = [("marker-hash", json.dumps(self.marker).encode()), (self.binary_hash, b"")]
        with patch.object(images, "docker", return_value=labels) as docker, \
                patch.object(images, "stopped_container", return_value=contextlib.nullcontext("container")) as stopped, \
                patch.object(images, "read_file", side_effect=files):
            images.verify_local_amd64(self.reference, self.workload, self.lock)
            stopped.assert_called_once_with(self.reference, "amd64")
            docker.assert_called_once_with("image", "inspect", "--platform", "linux/amd64",
                                           "--format", "{{json .Config.Labels}}", self.reference)

    def test_locked_native_runner_is_accepted(self):
        self.verify()

    def test_other_workload_digest_is_rejected_before_docker(self):
        replacement = self.reference[:-1] + "b"
        with patch.object(images, "docker") as docker:
            with self.assertRaisesRegex(ValueError, "exact reference"):
                images.verify_local_amd64(replacement, self.workload, self.lock)
            docker.assert_not_called()

    def test_matching_labels_do_not_prove_runner_bytes(self):
        self.binary_hash = self.lock["binary_sha256"]["arm64"]
        with self.assertRaisesRegex(ValueError, "binary hash mismatch"):
            self.verify()

    def test_marker_must_match_the_signed_profile(self):
        for field, value in (("image_id", "ubuntu-26.04-python"), ("profile_revision", 99),
                             ("runner_protocol", "earlier"), ("toolchains", {}), ("architecture", "arm64"),
                             ("tool_user", {"uid": 1001, "gid": 1000}), ("capabilities", ["other"])):
            with self.subTest(field=field), patch.dict(self.marker, {field: value}):
                with self.assertRaisesRegex(ValueError, "marker.*differ"):
                    self.verify()

    def test_requires_the_signed_arm64_counterpart(self):
        self.workload["attestation"]["guest_target"] = "linux_x86_64"
        with self.assertRaisesRegex(ValueError, "pack's Linux ARM64 workload"):
            self.verify()

    def test_runner_source_must_match_the_qualified_lock(self):
        self.workload["attestation"]["runner_source_digest"] += "0"
        with self.assertRaisesRegex(ValueError, "unqualified workload runner"):
            self.verify()


class ReleaseWorkloadPlatforms(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="release-workload-test-")
        self.addCleanup(temporary.cleanup)
        self.pack = Path(temporary.name)
        self.lock = images.load_runner_lock()
        self.reference = "ghcr.io/mitosu-cloud/runner-os@sha256:" + "a" * 64
        marker = json.loads((ROOT / "tests/common/image-marker.valid.json").read_bytes())
        marker.update(image_id="ubuntu-26.04-node",
                      runner_source_digest=self.lock["repository"] + "@" + self.lock["index_digest"])
        self.markers = {arch: dict(marker, architecture=arch) for arch in ("arm64", "amd64")}
        self.hashes = self.lock["binary_sha256"].copy()
        claim = {field: marker[field] for field in (
            "image_id", "profile_revision", "runner_protocol", "runner_transport",
            "runner_source_digest", "toolchains", "capabilities",
        )}
        claim.update(guest_target="linux_aarch64", tool_uid=1000, tool_gid=1000,
                     marker_sha256=self.marker_file("arm64")[0])
        self.manifest = dict(target_os="macos", target_arch="aarch64",
                             oci_images=[dict(reference=self.reference, attestation=claim)])
        self.index = {
            "schemaVersion": 2, "mediaType": "application/vnd.oci.image.index.v1+json",
            "manifests": [
                {"platform": {"os": "linux", "architecture": arch},
                 "mediaType": "application/vnd.oci.image.manifest.v1+json",
                 "digest": "sha256:" + value * 64}
                for arch, value in (("arm64", "b"), ("amd64", "c"))
            ],
        }
        self.commands = []
        self.platforms = []

    def marker_file(self, arch):
        raw = json.dumps(self.markers[arch]).encode()
        return hashlib.sha256(raw).hexdigest(), raw

    def verify(self):
        (self.pack / "manifest.json").write_text(json.dumps(self.manifest))

        def docker(*args):
            self.commands.append(args)
            self.assertEqual(args[-1], self.reference)
            if args[:2] == ("manifest", "inspect"):
                return json.dumps(self.index)
            self.assertEqual(args[:2], ("pull", "--platform"))

        def stopped(reference, arch):
            self.assertEqual(reference, self.reference)
            self.platforms.append(arch)
            return contextlib.nullcontext(arch)

        def read(arch, path, limit, keep_bytes=False, expected_sha512=None):
            if path == images.MARKER:
                self.assertTrue(keep_bytes)
                return self.marker_file(arch)
            self.assertEqual(path, images.RUNNER_PATH)
            self.assertEqual(expected_sha512, self.lock["binary_sha512"][arch])
            return self.hashes[arch], b""

        with patch.object(images, "docker", side_effect=docker), \
                patch.object(images, "stopped_container", side_effect=stopped), \
                patch.object(images, "read_file", side_effect=read), \
                contextlib.redirect_stdout(io.StringIO()):
            images.verify_pack(self.pack)

    def test_macos_release_verifies_both_platforms_from_the_same_index(self):
        self.verify()
        self.assertEqual(self.platforms, ["arm64", "amd64"])
        self.assertEqual(self.commands, [
            ("manifest", "inspect", self.reference),
            ("pull", "--platform", "linux/arm64", self.reference),
            ("pull", "--platform", "linux/amd64", self.reference),
        ])

    def test_linux_pack_verifies_its_own_platform(self):
        self.manifest["target_os"] = "linux"
        self.verify()
        self.assertEqual(self.platforms, ["arm64"])
        self.assertEqual(self.commands, [("pull", "--platform", "linux/arm64", self.reference)])

    def test_absent_or_ambiguous_x86_64_is_rejected_before_any_pull(self):
        arm, amd = self.index["manifests"]
        for manifests in ([arm], [arm, amd, amd]):
            with self.subTest(manifests=manifests):
                self.index["manifests"] = manifests
                with self.assertRaisesRegex(ValueError, "exactly one linux/amd64"):
                    self.verify()
                self.assertFalse(self.platforms)
                self.assertEqual(self.commands[-1], ("manifest", "inspect", self.reference))

    def test_release_rejects_a_single_image_or_aliased_platform_manifests(self):
        self.index["mediaType"] = "application/vnd.oci.image.manifest.v1+json"
        with self.assertRaisesRegex(ValueError, "OCI image index"):
            self.verify()
        self.index["mediaType"] = "application/vnd.oci.image.index.v1+json"
        arm, amd = self.index["manifests"]
        amd["digest"] = arm["digest"]
        with self.assertRaisesRegex(ValueError, "distinct platform manifests"):
            self.verify()
        self.assertFalse(self.platforms)

    def test_x86_64_must_match_the_approved_marker_and_locked_runner(self):
        self.hashes["amd64"] = self.hashes["arm64"]
        with self.assertRaisesRegex(ValueError, "binary hash mismatch"):
            self.verify()
        self.hashes["amd64"] = self.lock["binary_sha256"]["amd64"]
        self.markers["amd64"]["profile_revision"] += 1
        with self.assertRaisesRegex(ValueError, "marker differs on profile_revision"):
            self.verify()

    def test_x86_64_must_be_from_the_same_source_and_lock(self):
        for field, value in (("source_revision", "0"*40), ("lock_digest", "sha256:" + "0"*64)):
            with self.subTest(field=field), patch.dict(self.markers["amd64"], {field: value}):
                with self.assertRaisesRegex(ValueError, f"differs from ARM64 on {field}"):
                    self.verify()


class MacGuestRootfs(unittest.TestCase):
    target_os = "macos"
    guest_arch = "aarch64"
    platform = "arm64"

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="runner-guest-test-")
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.pack = self.directory / "pack"
        self.pack.mkdir()
        self.lock = images.load_runner_lock()
        self.runner = b"expected native runner bytes"
        self.lock["binary_sha256"][self.platform] = hashlib.sha256(self.runner).hexdigest()
        self.lock["binary_sha512"][self.platform] = hashlib.sha512(self.runner).hexdigest()
        self.manifest = dict(target_os=self.target_os, target_arch=self.guest_arch, oci_images=[], artifacts=[])
        self.make_workload("ubuntu-26.04-node", compressed=False)
        self.make_workload("ubuntu-26.04-python", compressed=True)

    def make_guest_init(self, machine):
        binary = bytearray(64 + 2 * 56 + 32)
        binary[:7] = b"\x7fELF\x02\x01\x01"
        struct.pack_into("<HH", binary, 16, 2, machine)
        struct.pack_into("<QQ14xHH", binary, 24, 0x401000, 64, 56, 2)
        struct.pack_into("<IIQQ8xQQ", binary, 64, 1, 5, 176, 0x401000, 32, 32)
        return binary

    def make_workload(self, image_id, compressed, *, runner=True, executable=True, marker=True,
                      init=True, init_machine=None, init_mode=0o755, init_interpreter=False):
        with tempfile.TemporaryDirectory(dir=self.directory) as files:
            files = Path(files)
            runner_path = files / images.RUNNER_PATH.lstrip("/")
            runner_path.parent.mkdir(parents=True)
            if runner:
                runner_path.write_bytes(self.runner)
                runner_path.chmod(0o755 if executable else 0o644)
            if init:
                init_path = files / images.GUEST_INIT_PATH.lstrip("/")
                init_path.parent.mkdir(parents=True)
                if init_machine is None:
                    init_machine = 62 if self.guest_arch == "x86_64" else 183
                binary = self.make_guest_init(init_machine)
                if init_interpreter:
                    struct.pack_into("<I", binary, 120, 3)
                init_path.write_bytes(binary)
                init_path.chmod(init_mode)
            marker_path = files / images.MARKER.lstrip("/")
            marker_path.parent.mkdir(parents=True)
            image_marker = json.loads((ROOT / "tests/common/image-marker.valid.json").read_bytes())
            image_marker.update(image_id=image_id, architecture=self.platform,
                                runner_source_digest=self.lock["repository"] + "@" + self.lock["index_digest"])
            approved = json.dumps(image_marker).encode()
            marker_path.write_bytes(approved if marker else approved + b" ")
            claim = {key: image_marker[key] for key in (
                "image_id", "profile_revision", "runner_protocol", "runner_transport",
                "runner_source_digest", "toolchains", "capabilities")}
            claim.update(tool_uid=1000, tool_gid=1000, guest_target=f"linux_{self.guest_arch}",
                         marker_sha256=hashlib.sha256(approved).hexdigest())
            reference = "ghcr.io/mitosu-cloud/runner-os@sha256:" + (
                "1" if image_id.endswith("-node") else "2") * 64
            record = {"reference": reference, "attestation": claim}
            name = self.rootfs_name(image_id)
            disk = self.directory / f"{name}.ext4"
            disk.unlink(missing_ok=True)
            subprocess.run(["mke2fs", "-q", "-t", "ext4", "-d", files, disk, "16M"],
                           capture_output=True, check=True)
        artifact = self.write_artifact(name, disk.read_bytes(), compressed)
        disk.unlink()
        binding = {
            "schema_version": 1,
            "image_reference": reference,
            "guest_arch": self.guest_arch,
            "marker_sha256": claim["marker_sha256"],
            "rootfs_sha256": artifact["sha256"],
            "tool_uid": claim["tool_uid"],
            "tool_gid": claim["tool_gid"],
        }
        self.write_artifact(name + "_binding", json.dumps(binding).encode(), compressed)
        self.manifest["oci_images"] = [item for item in self.manifest["oci_images"]
                                       if item["attestation"]["image_id"] != image_id] + [record]
        return artifact

    def write_artifact(self, name, data, compressed):
        artifact = {"name": name, "path": name, "size": len(data),
                    "sha256": hashlib.sha256(data).hexdigest(), "executable": False}
        if compressed:
            encoded = subprocess.run(["zstd", "--quiet", "--stdout"],
                                     input=data, stdout=subprocess.PIPE, check=True).stdout
            artifact["transport"] = {"compression": "zstd", "path": name + ".zst",
                                     "size": len(encoded), "sha256": hashlib.sha256(encoded).hexdigest()}
            (self.pack / artifact["transport"]["path"]).write_bytes(encoded)
        else:
            (self.pack / artifact["path"]).write_bytes(data)
        self.manifest["artifacts"] = [item for item in self.manifest["artifacts"]
                                      if item["name"] != name] + [artifact]
        return artifact

    def artifact(self, name):
        return next(item for item in self.manifest["artifacts"] if item["name"] == name)

    def rootfs_name(self, image_id):
        return f"runner_rootfs_{image_id}_{self.guest_arch}"

    def verify(self):
        (self.pack / "manifest.json").write_text(json.dumps(self.manifest))
        images.verify_guest_rootfs(self.pack, self.lock, self.target_os)

    def test_reads_raw_and_compressed_ext4_contents(self):
        self.verify()

    def test_rehashed_rootfs_with_alternate_runner_is_rejected(self):
        self.runner = b"wrong native runner bytes"
        self.make_workload("ubuntu-26.04-python", compressed=True)
        with self.assertRaisesRegex(ValueError, "artifact SHA-512 mismatch"):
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

    def test_rehashed_rootfs_rejects_unusable_guest_init(self):
        foreign = 183 if self.guest_arch == "x86_64" else 62
        for options, error in [
            ({"init": False}, "missing guest file"),
            ({"init_mode": 0o644}, "guest init must be executable"),
            ({"init_mode": 0o775}, "guest init must be executable"),
            ({"init_machine": foreign}, "guest init must be a Linux"),
            ({"init_interpreter": True}, "guest init must be statically linked"),
        ]:
            with self.subTest(options=options):
                self.make_workload("ubuntu-26.04-python", compressed=True, **options)
                with self.assertRaisesRegex(ValueError, error):
                    self.verify()

    def test_zstd_frames_are_pinned_and_bounded(self):
        artifact = self.artifact(self.rootfs_name("ubuntu-26.04-python"))
        source = self.pack / artifact["transport"]["path"]
        source.write_bytes(source.read_bytes() * 2)
        with self.assertRaisesRegex(ValueError, "exceeds its declared size"):
            self.verify()
        artifact["transport"]["size"] = source.stat().st_size
        with self.assertRaisesRegex(ValueError, "compressed guest artifact SHA-256 mismatch"):
            self.verify()
        artifact["transport"]["sha256"] = hashlib.sha256(source.read_bytes()).hexdigest()
        with self.assertRaisesRegex(ValueError, "exactly one zstd frame"):
            self.verify()

    def test_binding_is_required_and_unique(self):
        name = self.rootfs_name("ubuntu-26.04-node") + "_binding"
        original = self.artifact(name)
        self.manifest["artifacts"].remove(original)
        with self.assertRaisesRegex(ValueError, "exactly one guest artifact"):
            self.verify()
        self.manifest["artifacts"].extend([original, original])
        with self.assertRaisesRegex(ValueError, "exactly one guest artifact"):
            self.verify()

    def test_rehashed_binding_must_match_the_root_and_oci_identity(self):
        name = self.rootfs_name("ubuntu-26.04-node") + "_binding"
        original = json.loads((self.pack / name).read_bytes())
        for key, replacement in [
            ("schema_version", True),
            ("rootfs_sha256", "f" * 64),
            ("image_reference", "ghcr.io/mitosu-cloud/runner-os@sha256:" + "f" * 64),
            ("guest_arch", "aarch64" if self.guest_arch == "x86_64" else "x86_64"),
            ("marker_sha256", "f" * 64),
            ("tool_uid", 1001),
            ("tool_gid", 1001),
            ("unexpected", 0),
        ]:
            with self.subTest(key=key):
                changed = dict(original, **{key: replacement})
                self.write_artifact(name, json.dumps(changed).encode(), compressed=True)
                with self.assertRaisesRegex(ValueError, "binding does not match"):
                    self.verify()

    def test_binding_snapshot_rejects_duplicate_fields_and_oversized_data(self):
        name = self.rootfs_name("ubuntu-26.04-node") + "_binding"
        original = (self.pack / name).read_bytes()
        duplicate = b'{"schema_version": 1, ' + original[1:]
        self.write_artifact(name, duplicate, compressed=False)
        with self.assertRaisesRegex(ValueError, "duplicate field in VM rootfs binding"):
            self.verify()
        self.write_artifact(name, original + b" " * images.MAX_VM_BINDING_BYTES, compressed=True)
        with self.assertRaisesRegex(ValueError, "invalid guest artifact size"):
            self.verify()

    def test_binding_transport_has_a_small_independent_size_limit(self):
        name = self.rootfs_name("ubuntu-26.04-python") + "_binding"
        self.artifact(name)["transport"]["size"] = images.MAX_VM_BINDING_TRANSPORT_BYTES + 1
        with self.assertRaisesRegex(ValueError, "invalid guest artifact transport"):
            self.verify()

    def test_runner_sha512_must_match_with_valid_sha256(self):
        self.lock["binary_sha512"][self.platform] = "0" * 128
        with self.assertRaisesRegex(ValueError, "artifact SHA-512 mismatch"):
            self.verify()

    def test_both_required_workloads_must_be_present(self):
        self.manifest["oci_images"].pop()
        with self.assertRaisesRegex(ValueError, "Node and Python workloads"):
            self.verify()


class LinuxArmGuestRootfs(MacGuestRootfs):
    target_os = "linux"


class LinuxAmdGuestRootfs(MacGuestRootfs):
    target_os = "linux"
    guest_arch = "x86_64"
    platform = "amd64"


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
             patch.object(images, "read_file", side_effect=lambda arch, *_, **kwargs: (arch, arch.encode())):
            return images.qualify(images.RUNNER + "@sha256:" + "a" * 64)

    def test_alternate_entrypoint_or_default_arguments_refused(self):
        settings = [
            {"Entrypoint": ["/bin/sh"]},
            {"Entrypoint": [images.RUNNER_PATH, "--version"]},
            {"Entrypoint": [images.RUNNER_PATH], "Cmd": ["--version"]},
        ]
        for config in settings:
            with self.subTest(config=config):
                image = {"Os": "linux", "Architecture": "amd64", "Config": config}
                with patch.object(images, "docker", side_effect=[
                    "container", "image", json.dumps(image), "",
                ]) as docker:
                    with self.assertRaisesRegex(ValueError, "entrypoint"):
                        with images.stopped_container("workload", "amd64"):
                            self.fail("unexpected image configuration passed")
                    docker.assert_called_with("rm", "--volumes", "container")

    def test_inspects_the_platform_selected_for_the_container(self):
        image = {"Os": "linux", "Architecture": "arm64",
                 "Config": {"Entrypoint": [images.RUNNER_PATH], "Cmd": None}}
        with patch.object(images, "docker", side_effect=["container", "image", json.dumps(image), ""]) as docker:
            with images.stopped_container("workload", "arm64") as container:
                self.assertEqual(container, "container")
            docker.assert_any_call("image", "inspect", "--platform", "linux/arm64",
                                   "--format", "{{json .}}", "image")
            docker.assert_called_with("rm", "--volumes", "container")

    def test_both_binaries_checked(self):
        profiles = dict.fromkeys(("linux/amd64", "linux/arm64"), images.PROFILE)
        result = self.run_check(["amd64", "arm64"], profiles)
        self.assertEqual(result["binary_sha256"], {"amd64": "amd64", "arm64": "arm64"})
        self.assertEqual(result["binary_sha512"], {arch: hashlib.sha512(arch.encode()).hexdigest() for arch in ("amd64", "arm64")})

    def test_ambiguous_platform_rejected(self):
        with self.assertRaisesRegex(ValueError, "ambiguous"):
            self.run_check(["amd64", "amd64"], {})

    def test_classical_second_platform_rejected(self):
        with self.assertRaisesRegex(ValueError, "arm64.*hybrid"):
            self.run_check(["amd64", "arm64"], {"linux/amd64": images.PROFILE, "linux/arm64": "classical"})


if __name__ == "__main__":
    unittest.main()
