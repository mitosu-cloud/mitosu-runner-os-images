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
    text = data.decode("ascii")
    tree = ast.parse(text)
    helper = "_mitosu_linux_work_root"
    if helper in text:
        raise ValueError("The scoped cache repair already exists")
    path_names = {"Path"}
    for item in tree.body:
        if isinstance(item, ast.ImportFrom) and item.module == "pathlib":
            path_names.update(alias.asname or alias.name for alias in item.names if alias.name == "Path")
    for item in tree.body:
        if isinstance(item, ast.Assign) and (
                isinstance(item.value, ast.Name) and item.value.id in path_names
                or isinstance(item.value, ast.Attribute) and item.value.attr == "Path"):
            path_names.update(target.id for target in item.targets if isinstance(target, ast.Name))
    parents = {child: parent for parent in ast.walk(tree) for child in ast.iter_child_nodes(parent)}

    def scope(value):
        while value in parents:
            value = parents[value]
            if isinstance(value, (ast.FunctionDef, ast.AsyncFunctionDef)):
                return value
        return tree

    def depends_on_root(value, owner, seen):
        if isinstance(value, ast.Constant) and value.value == "/Volumes/runner-scratch/":
            return True
        if isinstance(value, ast.Name) and value.id not in seen:
            definitions = [item.value for item in ast.walk(owner)
                           if isinstance(item, ast.Assign) and scope(item) is owner
                           and any(isinstance(target, ast.Name) and target.id == value.id for target in item.targets)]
            if len(definitions) == 1 and depends_on_root(definitions[0], owner, seen | {value.id}):
                return True
        return any(depends_on_root(child, owner, seen) for child in ast.iter_child_nodes(value))

    calls = []
    for node in ast.walk(tree):
        if not isinstance(node, ast.Call):
            continue
        path = (isinstance(node.func, ast.Name) and node.func.id in path_names) or (
            isinstance(node.func, ast.Attribute) and node.func.attr == "Path")
        if path and depends_on_root(node, scope(node), set()):
            calls.append(node)
    candidates = set(calls)
    outermost = []
    for node in calls:
        parent = parents.get(node)
        while parent is not None and parent not in candidates:
            parent = parents.get(parent)
        if parent is None:
            outermost.append(node)
    if len(outermost) != 1:
        roots = [item for item in ast.walk(tree) if isinstance(item, ast.Constant)
                 and item.value == "/Volumes/runner-scratch/"]
        shapes = []
        for root in roots[:2]:
            chain = []
            for _ in range(5):
                chain.append(type(root).__name__)
                if root not in parents:
                    break
                root = parents[root]
            shapes.append(">".join(chain))
        raise ValueError("Expected one scratch-root construction; found=" + str(len(outermost))
                         + "; shape=" + ",".join(shapes))
    node = outermost[0]
    while True:
        parent = parents.get(node)
        if isinstance(parent, ast.BinOp) and isinstance(parent.op, ast.Div) and parent.left is node:
            node = parent
            continue
        if isinstance(parent, ast.Attribute) and parent.value is node and parent.attr == "joinpath":
            outer = parents.get(parent)
            if isinstance(outer, ast.Call) and outer.func is parent:
                node = outer
                continue
        break
    lines = text.splitlines(keepends=True)
    start = sum(map(len, lines[:node.lineno - 1])) + node.col_offset
    end = sum(map(len, lines[:node.end_lineno - 1])) + node.end_col_offset
    wrapped = text[:start] + helper + "(" + text[start:end] + ")" + text[end:]
    updated = ast.parse(wrapped)
    position = 0
    for item in updated.body:
        if isinstance(item, (ast.Import, ast.ImportFrom)):
            position = max(position, item.end_lineno)
    parts = wrapped.splitlines(keepends=True)
    definition = ("\ndef " + helper + "(value):\n"
                  "    if str(value) == " + repr(OLD_ROOT) + ":\n"
                  "        return type(value)(" + repr(NEW_ROOT) + ")\n"
                  "    return value\n\n")
    parts.insert(position, definition)
    result = "".join(parts)
    check = ast.parse(result)
    check.body = [item for item in check.body if not (
        isinstance(item, ast.FunctionDef) and item.name == helper)]

    class Unwrap(ast.NodeTransformer):
        def visit_Call(self, value):
            self.generic_visit(value)
            if isinstance(value.func, ast.Name) and value.func.id == helper:
                if len(value.args) != 1 or value.keywords:
                    raise ValueError("Unexpected repair wrapper")
                return value.args[0]
            return value

    if ast.dump(Unwrap().visit(check)) != ast.dump(tree):
        raise ValueError("The cache repair changed unrelated program behavior")
    compile(result, "scoped-cache-helper", "exec")
    return result.encode("ascii")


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
