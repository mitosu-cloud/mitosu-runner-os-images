#!/usr/bin/env python3
"""Exercise the guest confinement contract and embedded configuration bounds."""

import gzip
from pathlib import Path
import runpy
import unittest


ROOT = Path(__file__).resolve().parents[1]
MODULE = runpy.run_path(str(ROOT / "scripts/guest_kernel_security.py"))
FIXTURE = (ROOT / "tests/common/guest-kernel.config").read_text()


def firmware(text=FIXTURE):
    return b"native firmware\0IKCFG_ST" + gzip.compress(text.encode(), mtime=0) + b"IKCFG_ED\0"


class GuestKernelSecurity(unittest.TestCase):
    def test_valid_embedded_configuration(self):
        self.assertTrue(MODULE["verify_firmware"](firmware())["landlock_enabled"])

    def test_firmware_without_configuration_is_refused(self):
        with self.assertRaisesRegex(ValueError, "lacks the embedded"):
            MODULE["verify_firmware"](b"native firmware")

    def test_every_required_feature_must_be_enabled(self):
        for key in MODULE["REQUIRED"]:
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, key + "=y"):
                MODULE["verify_firmware"](firmware(FIXTURE.replace(key + "=y", "# " + key + " is not set")))

    def test_lsm_must_activate_landlock(self):
        with self.assertRaisesRegex(ValueError, "LSM list must enable landlock"):
            MODULE["verify_firmware"](firmware(FIXTURE.replace('"landlock"', '"yama"')))

    def test_duplicate_setting_is_refused(self):
        with self.assertRaisesRegex(ValueError, "duplicate guest kernel setting"):
            MODULE["verify_firmware"](firmware(FIXTURE + "CONFIG_SECURITY_LANDLOCK=n\n"))

    def test_multiple_embedded_configurations_are_refused(self):
        with self.assertRaisesRegex(ValueError, "multiple embedded"):
            MODULE["verify_firmware"](firmware() + firmware())

    def test_bounded_decompression_refuses_oversized_configuration(self):
        with self.assertRaisesRegex(ValueError, "exceeds the size limit"):
            MODULE["verify_firmware"](firmware(FIXTURE + "#" * MODULE["MAX_CONFIG_BYTES"]))

    def test_corrupt_crc_is_refused(self):
        data = bytearray(firmware())
        position = data.index(b"IKCFG_ED")
        data[position - 8] ^= 1
        with self.assertRaisesRegex(ValueError, "configuration is corrupt"):
            MODULE["verify_firmware"](bytes(data))

    def test_truncated_stream_is_refused(self):
        data = firmware()
        with self.assertRaisesRegex(ValueError, "truncated"):
            MODULE["verify_firmware"](data[:data.index(b"IKCFG_ED") - 12])

    def test_missing_closing_marker_is_refused(self):
        with self.assertRaisesRegex(ValueError, "no closing marker"):
            MODULE["verify_firmware"](firmware().replace(b"IKCFG_ED", b"missing"))

    def test_preparation_preserves_existing_security_modules(self):
        original = '# CONFIG_SECURITY is not set\nCONFIG_LSM="yama,integrity,bpf"\nCONFIG_TEST_FEATURE=y\n'
        prepared = MODULE["prepare_config"](original)
        self.assertIn('CONFIG_LSM="yama,integrity,bpf,landlock"', prepared)
        self.assertIn("CONFIG_TEST_FEATURE=y", prepared)
        self.assertTrue(MODULE["verify_config"](prepared)["landlock_enabled"])
        self.assertEqual(prepared, MODULE["prepare_config"](prepared))

    def test_malformed_lsm_source_is_refused(self):
        with self.assertRaisesRegex(ValueError, "LSM list is malformed"):
            MODULE["prepare_config"]('CONFIG_LSM="landlock,,yama"\n')

    def test_duplicate_lsm_modules_are_refused(self):
        with self.assertRaisesRegex(ValueError, "duplicate modules"):
            MODULE["prepare_config"]('CONFIG_LSM="landlock,yama,landlock"\n')


if __name__ == "__main__":
    unittest.main()
