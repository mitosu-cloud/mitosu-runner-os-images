#!/usr/bin/env python3
import importlib.util
import json
from pathlib import Path
import unittest
import sys
import tempfile
from unittest import mock

spec = importlib.util.spec_from_file_location("repair", Path(__file__).resolve().parents[1] / "scripts/native_worker_repair.py")
repair = importlib.util.module_from_spec(spec)
spec.loader.exec_module(repair)
sys.modules["native_worker_repair"] = repair
linux_spec = importlib.util.spec_from_file_location("linux_repair", Path(__file__).resolve().parents[1] / "scripts/repair-linux-worker.py")
linux = importlib.util.module_from_spec(linux_spec)
linux_spec.loader.exec_module(linux)

host_spec = importlib.util.spec_from_file_location("host_repair", Path(__file__).resolve().parents[1] / "scripts/repair-native-arm-worker.py")
host = importlib.util.module_from_spec(host_spec)
host_spec.loader.exec_module(host)


class RepairBoundaries(unittest.TestCase):
    def test_only_native_virtualization_setting_changes(self):
        original = b"vmType: vz\narch: aarch64\ndns: [192.0.2.53]\nmounts: []\n"
        self.assertEqual(repair.nested_config(original), original + b"nestedVirtualization: true\n")
        self.assertEqual(repair.nested_config(original + b"nestedVirtualization: false # local\n"),
                         original + b"nestedVirtualization: true # local\n")
        with self.assertRaises(ValueError):
            repair.nested_config(b"nestedVirtualization: false\nnestedVirtualization: true\n")
        with self.assertRaises(ValueError):
            repair.nested_config(b"nestedVirtualization: unexpected\n")

    def test_cache_helper_keeps_the_existing_environment_reader(self):
        readers = ["os.environ['RUNNER_BUILD_ROOT']",
                   "os.environ.get('RUNNER_BUILD_ROOT','')",
                   "os.getenv('RUNNER_BUILD_ROOT','')"]
        for reader in readers:
            original = ("import os\nroot=" + reader + "\n"
                        "if not root.startswith('/Volumes/runner-scratch/'):\n raise ValueError('root')\n").encode()
            self.assertEqual(repair.cache_source(original, repair.digest(original)), original)
            with self.assertRaises(ValueError):
                repair.cache_source(original, "0" * 128)

    def test_cache_hook_without_the_workspace_reader_is_refused(self):
        original = b"root='/Volumes/runner-scratch/'\n"
        with self.assertRaises(ValueError):
            repair.cache_source(original, repair.digest(original))
        duplicate = b"import os\na=os.getenv('RUNNER_BUILD_ROOT')\nb=os.getenv('RUNNER_BUILD_ROOT')\n"
        with self.assertRaises(ValueError):
            repair.cache_source(duplicate, repair.digest(duplicate))

    def test_candidate_name_uses_the_valid_template_identifier(self):
        name = repair.candidate_name("123456-1")
        self.assertRegex(name[:-5], r"^[A-Za-z0-9]+(?:[._-](?:[A-Za-z0-9]+))*$")
        for value in ("../bad", ".hidden", "1-2-3", "1_2"):
            with self.assertRaises(ValueError):
                repair.candidate_name(value)

    def test_restore_without_prepared_state_has_no_service_effect(self):
        with tempfile.TemporaryDirectory() as work, mock.patch.object(linux, "service") as service:
            self.assertEqual(linux.restore(Path(work)), {"restored": False, "no_change_prepared": True})
            service.assert_not_called()

    def test_restore_refuses_external_changes_before_writing_any_file(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            backup = root / "backup"
            backup.mkdir()
            targets, changes, modes = {}, {}, {}
            for name in ("cache", "runner", "environment"):
                target = root / name
                before, after = (name + "-before").encode(), (name + "-after").encode()
                target.write_bytes(after)
                target.chmod(0o600)
                (backup / name).write_bytes(before)
                targets[name] = target
                changes[name] = {"before_sha512": repair.digest(before), "after_sha512": repair.digest(after)}
                modes[name] = 0o600
            (backup / "state.json").write_text(json.dumps({"changes": changes, "modes": modes}))
            targets["environment"].write_text("external-edit")
            with mock.patch.object(linux, "paths", return_value=targets), mock.patch.object(linux, "service") as service:
                with self.assertRaises(ValueError):
                    linux.restore(backup)
                service.assert_not_called()
            self.assertEqual(targets["cache"].read_bytes(), b"cache-after")
            self.assertEqual(targets["runner"].read_bytes(), b"runner-after")
            self.assertEqual(targets["environment"].read_text(), "external-edit")

    def test_workspace_directory_creation_keeps_the_owned_boundary(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work) / "workspace"
            root.mkdir(mode=0o700)
            outside = Path(work) / "outside"
            outside.mkdir()
            (root / "redirect").symlink_to(outside, target_is_directory=True)
            with mock.patch.object(linux, "NEW_ROOT", str(root)):
                self.assertFalse(linux.workspace_directory(root / "tmp"))
                self.assertTrue(linux.workspace_directory(root / "tmp", create=True))
                self.assertTrue(linux.workspace_directory(root / "tmp"))
                for path in (outside / "escape", root / ".." / "escape", root / "redirect" / "escape"):
                    with self.assertRaises((ValueError, OSError)):
                        linux.workspace_directory(path, create=True)
            self.assertFalse((outside / "escape").exists())
            self.assertEqual((root / "tmp").stat().st_mode & 0o777, 0o700)

    def test_only_the_fixed_managed_vm_has_an_independent_lifetime(self):
        completed = mock.Mock(returncode=0, stdout="ready", stderr="")
        with mock.patch.dict(host.os.environ, {"RUNNER_TRACKING_ID": "fixture", "KEEP_THIS": "value"}), \
                mock.patch.object(host.subprocess, "run", return_value=completed) as run:
            host.command(["/existing/limactl", "list", "--json"])
            self.assertIsNone(run.call_args.kwargs["env"])
            host.command(["/existing/limactl", "start", "--tty=false", "ubuntu"], managed_vm_start=True)
            environment = run.call_args.kwargs["env"]
            self.assertNotIn("RUNNER_TRACKING_ID", environment)
            self.assertEqual(environment["KEEP_THIS"], "value")
            for arguments in (["start", "--tty=false", "another"], ["shell", "ubuntu"]):
                with self.assertRaises(ValueError):
                    host.command(["/existing/limactl", *arguments], managed_vm_start=True)

    def test_cache_quarantine_preserves_bytes_and_refuses_redirects(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            cache = root / "cache"
            cache.mkdir()
            (cache / "state").write_bytes(b"preserved-cache")
            saved = Path(linux.quarantine_owned_directory(cache, "1234-1"))
            self.assertFalse(cache.exists())
            self.assertEqual((saved / "state").read_bytes(), b"preserved-cache")
            cache.mkdir()
            with self.assertRaises(ValueError):
                linux.quarantine_owned_directory(cache, "1234-1")
            cache.rmdir()
            cache.symlink_to(saved, target_is_directory=True)
            with self.assertRaises(ValueError):
                linux.quarantine_owned_directory(cache, "1234-2")
            with self.assertRaises(ValueError):
                linux.quarantine_owned_directory(cache, "../escape")
            self.assertEqual((saved / "state").read_bytes(), b"preserved-cache")

    def test_registration_and_unrelated_environment_values_stay_fixed(self):
        original = {"workFolder": repair.OLD_ROOT, "fixture_identity": 123, "fixture_url": "https://example.invalid/"}
        result = json.loads(repair.runner_settings(json.dumps(original).encode()))
        self.assertEqual(result, dict(original, workFolder=repair.NEW_ROOT))
        source = "".join("CACHE_" + str(i) + "=" + repair.OLD_ROOT + "/value\n" for i in range(19))
        source += "UNCHANGED=keep-this\n"
        result, keys = repair.runner_environment(source.encode())
        self.assertEqual(len(keys), 19)
        self.assertTrue(result.endswith(b"UNCHANGED=keep-this\n"))
        self.assertNotIn(repair.OLD_ROOT.encode(), result)
        with self.assertRaises(ValueError):
            repair.runner_environment(b"UNEXPECTED=value\n")


if __name__ == "__main__":
    unittest.main()
