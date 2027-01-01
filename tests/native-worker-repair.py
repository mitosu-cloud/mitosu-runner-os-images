#!/usr/bin/env python3
import importlib.util
import json
import os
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

    def test_cache_root_mapping_keeps_other_namespaces(self):
        expressions = [
            ("from pathlib import Path", "Path('/Volumes/runner-scratch/'+bucket+'-builds')"),
            ("from pathlib import Path", "Path('/Volumes/runner-scratch/') / (bucket+'-builds')"),
            ("from pathlib import Path", "Path('/Volumes/runner-scratch/').joinpath(bucket+'-builds')"),
            ("from pathlib import Path as P", "P('/Volumes/runner-scratch/'+bucket+'-builds')"),
            ("import pathlib as p", "p.Path('/Volumes/runner-scratch/'+bucket+'-builds')"),
            ("from pathlib import Path", "Path(Path('/Volumes/runner-scratch/') / (bucket+'-builds'))"),
            ("import pathlib; P = pathlib.Path", "P('/Volumes/runner-scratch/'+bucket+'-builds')"),
        ]
        for imports, expression in expressions:
            original = (imports + "\ndef root(bucket):\n return " + expression + "\n").encode()
            result = repair.cache_source(original, repair.digest(original))
            namespace = {}
            exec(compile(result, "fixture", "exec"), namespace)
            with mock.patch.dict(os.environ, {}, clear=True):
                self.assertEqual(str(namespace["root"]("mitosu")), repair.NEW_ROOT)
                for bucket in ("pelion", "izuma", "tlaloc"):
                    self.assertEqual(str(namespace["root"](bucket)), "/Volumes/runner-scratch/" + bucket + "-builds")
            with self.assertRaises(ValueError):
                repair.cache_source(original, "0" * 128)
            with self.assertRaises(ValueError):
                repair.cache_source(original + original, repair.digest(original + original))

    def test_cache_root_can_be_named_before_path_construction(self):
        original = ("from pathlib import Path as P\nimport os\n"
                    "def root(bucket):\n"
                    " value=os.environ.get('RUNNER_BUILD_ROOT','/Volumes/runner-scratch/'+bucket+'-builds')\n"
                    " return P(value)\n").encode()
        result = repair.cache_source(original, repair.digest(original))
        namespace = {}
        exec(compile(result, "fixture", "exec"), namespace)
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertEqual(str(namespace["root"]("mitosu")), repair.NEW_ROOT)
            self.assertEqual(str(namespace["root"]("pelion")), "/Volumes/runner-scratch/pelion-builds")
        with mock.patch.dict(os.environ, {"RUNNER_BUILD_ROOT": repair.NEW_ROOT}):
            self.assertEqual(str(namespace["root"]("mitosu")), repair.NEW_ROOT)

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
