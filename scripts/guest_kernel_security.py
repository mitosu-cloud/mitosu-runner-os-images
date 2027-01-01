#!/usr/bin/env python3
"""Prepare and inspect the guest kernel confinement configuration."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import zlib


MAX_CONFIG_BYTES = 1024 * 1024
MAX_FIRMWARE_BYTES = 256 * 1024 * 1024
CONFIG_START = b"IKCFG_ST"
CONFIG_END = b"IKCFG_ED"
GZIP_START = b"\x1f\x8b\x08"
REQUIRED = (
    "CONFIG_SECURITY",
    "CONFIG_SECURITYFS",
    "CONFIG_SECURITY_LANDLOCK",
    "CONFIG_SECCOMP",
    "CONFIG_SECCOMP_FILTER",
    "CONFIG_IKCONFIG",
    "CONFIG_IKCONFIG_PROC",
)
SETTING = re.compile(r"(CONFIG_[A-Z0-9_]+)=(.*)")
DISABLED = re.compile(r"# (CONFIG_[A-Z0-9_]+) is not set")


def settings(text):
    if len(text.encode("utf-8")) > MAX_CONFIG_BYTES:
        raise ValueError("guest kernel configuration exceeds the size limit")
    result = {}
    for line in text.splitlines():
        value = SETTING.fullmatch(line)
        disabled = DISABLED.fullmatch(line)
        if value:
            key, item = value.groups()
        elif disabled:
            key, item = disabled[1], "n"
        else:
            continue
        if key in result:
            raise ValueError("duplicate guest kernel setting: " + key)
        result[key] = item
    return result


def lsm_names(value):
    if not re.fullmatch(r'"(?:[a-z0-9_]+(?:,[a-z0-9_]+)*)?"', value):
        raise ValueError("guest kernel LSM list is malformed")
    names = value[1:-1].split(",") if value != '""' else []
    if len(set(names)) != len(names):
        raise ValueError("guest kernel LSM list has duplicate modules")
    return names


def verify_config(text):
    values = settings(text)
    for key in REQUIRED:
        if values.get(key) != "y":
            raise ValueError("guest kernel requires " + key + "=y")
    if "landlock" not in lsm_names(values.get("CONFIG_LSM", '""')):
        raise ValueError("guest kernel LSM list must enable landlock")
    return {
        "configuration_sha256": hashlib.sha256(text.encode("utf-8")).hexdigest(),
        "required_features": list(REQUIRED),
        "landlock_enabled": True,
    }


def prepare_config(text):
    values = settings(text)
    names = lsm_names(values.get("CONFIG_LSM", '""'))
    if "landlock" not in names:
        names.append("landlock")
    replacements = {key: "y" for key in REQUIRED}
    replacements["CONFIG_LSM"] = '"' + ",".join(names) + '"'
    lines = []
    seen = set()
    for line in text.splitlines():
        match = SETTING.fullmatch(line) or DISABLED.fullmatch(line)
        key = match[1] if match else None
        if key in replacements:
            lines.append(key + "=" + replacements[key])
            seen.add(key)
        else:
            lines.append(line)
    for key, value in replacements.items():
        if key not in seen:
            lines.append(key + "=" + value)
    prepared = "\n".join(lines) + "\n"
    verify_config(prepared)
    return prepared


def verify_firmware(binary):
    marker = CONFIG_START + GZIP_START
    position = binary.find(marker)
    if position < 0:
        raise ValueError("guest firmware lacks the embedded kernel configuration")
    if binary.find(marker, position + len(marker)) >= 0:
        raise ValueError("guest firmware has multiple embedded kernel configurations")
    compressed = binary[position + len(CONFIG_START):]
    reader = zlib.decompressobj(16 + zlib.MAX_WBITS)
    try:
        config = reader.decompress(compressed, MAX_CONFIG_BYTES + 1)
    except zlib.error as error:
        raise ValueError("guest firmware kernel configuration is corrupt") from error
    if len(config) > MAX_CONFIG_BYTES or not reader.eof:
        raise ValueError("guest firmware kernel configuration is truncated or exceeds the size limit")
    if not reader.unused_data.startswith(CONFIG_END):
        raise ValueError("guest firmware kernel configuration has no closing marker")
    try:
        text = config.decode("utf-8")
    except UnicodeDecodeError as error:
        raise ValueError("guest firmware kernel configuration is not UTF-8") from error
    return verify_config(text)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("prepare", "verify-config", "verify-firmware"))
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path, nargs="?")
    args = parser.parse_args()
    try:
        if not args.source.is_file() or args.source.is_symlink():
            raise ValueError("supply a regular guest kernel input file")
        maximum = MAX_FIRMWARE_BYTES if args.operation == "verify-firmware" else MAX_CONFIG_BYTES
        if args.source.stat().st_size > maximum:
            raise ValueError("guest kernel input exceeds the size limit")
        if args.operation == "prepare":
            if args.output is None or args.output.exists() or args.output.is_symlink():
                raise ValueError("prepare requires a new output file")
            text = prepare_config(args.source.read_text())
            with args.output.open("x") as output:
                output.write(text)
            result = verify_config(text)
        elif args.output is not None:
            raise ValueError("verification does not accept an output path")
        elif args.operation == "verify-config":
            result = verify_config(args.source.read_text())
        else:
            result = verify_firmware(args.source.read_bytes())
        print(json.dumps(result, sort_keys=True))
    except (OSError, ValueError) as error:
        parser.exit(1, f"Guest kernel security check failed: {error}\n")


if __name__ == "__main__":
    main()
