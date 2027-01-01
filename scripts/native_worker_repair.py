"""Bounded configuration edits for the existing native runtime worker."""

import ast
import hashlib
import json
import re

OLD_ROOT = "/Volumes/runner-scratch/mitosu-builds"
NEW_ROOT = "/Volumes/runner-scratch/mitosu-linux-builds"
CACHE_SHA512 = "c6fcb6c1247c7aaa3174bfd506f06be22b7bc96f9d440a5d7fa2ddcfd2bd9b0059783ec99581fc84c793329fc7d9f0cac6a4e133fc3e7900771e063ab73bace5"
UNIT = "actions.runner.mitosu-cloud.ubuntu-m5-ultra-studio.service"


def digest(data):
    return hashlib.sha512(data).hexdigest()


def candidate_name(identifier):
    if not re.fullmatch(r"[0-9]+-[0-9]+", identifier):
        raise ValueError("Use an exact workflow run and attempt for the candidate name")
    return "native-worker-check-" + identifier + ".yaml"


def nested_config(data):
    text = data.decode("utf-8")
    matches = list(re.finditer(r"(?m)^nestedVirtualization\s*:[^\n]*$", text))
    if len(matches) > 1:
        raise ValueError("Duplicate native virtualization setting")
    if matches:
        match = matches[0]
        setting = re.fullmatch(r"nestedVirtualization\s*:\s*(true|false|null)(\s*(?:#.*)?)", match[0])
        if not setting:
            raise ValueError("Unexpected native virtualization setting")
        replacement = "nestedVirtualization: true" + setting[2]
        return (text[:match.start()] + replacement + text[match.end():]).encode("utf-8")
    return data + (b"" if data.endswith(b"\n") else b"\n") + b"nestedVirtualization: true\n"


def cache_source(data, expected=CACHE_SHA512):
    if digest(data) != expected:
        raise ValueError("The inspected cache helper changed")
    tree = ast.parse(data.decode("ascii"))
    readers = []
    for node in ast.walk(tree):
        if (isinstance(node, ast.Subscript) and isinstance(node.value, ast.Attribute)
                and node.value.attr == "environ" and isinstance(node.slice, ast.Constant)
                and node.slice.value == "RUNNER_BUILD_ROOT"):
            readers.append(node)
        if (isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)
                and node.args and isinstance(node.args[0], ast.Constant)
                and node.args[0].value == "RUNNER_BUILD_ROOT"
                and (node.func.attr == "getenv" or node.func.attr == "get"
                     and isinstance(node.func.value, ast.Attribute)
                     and node.func.value.attr == "environ")):
            readers.append(node)
    if len(readers) != 1:
        raise ValueError("The inspected cache hook must read the runner workspace environment")
    return data


def runner_settings(data):
    original = json.loads(data)
    if original.get("workFolder") != OLD_ROOT:
        raise ValueError("The inspected runner workspace changed")
    updated = dict(original, workFolder=NEW_ROOT)
    if {key: value for key, value in updated.items() if key != "workFolder"} != {
            key: value for key, value in original.items() if key != "workFolder"}:
        raise ValueError("Unrelated registration settings changed")
    return (json.dumps(updated, indent=2) + "\n").encode("utf-8")


def runner_environment(data):
    lines, changed = [], []
    for line in data.decode("utf-8").splitlines(keepends=True):
        key, sep, value = line.partition("=")
        if sep and (value.rstrip("\n") == OLD_ROOT or value.startswith(OLD_ROOT + "/")):
            value = NEW_ROOT + value[len(OLD_ROOT):]
            changed.append(key)
        lines.append(key + sep + value)
    if len(changed) != 19 or len(set(changed)) != 19:
        raise ValueError("The inspected environment path set changed")
    return "".join(lines).encode("utf-8"), changed
