"""Apply or restore the inspected Mitosu-only Linux workspace settings."""

import json
import os
from pathlib import Path
import platform
import stat
import subprocess
import sys

from native_worker_repair import (CACHE_SHA512, NEW_ROOT, OLD_ROOT, UNIT, cache_source,
                                  digest, runner_environment, runner_settings)


def atomic(path, data, mode):
    temporary = path.with_name(path.name + ".mitosu-repair-next")
    descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, "wb") as stream:
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
    temporary.chmod(mode)
    temporary.replace(path)


def idle():
    return subprocess.run(["pgrep", "-x", "Runner.Worker"], capture_output=True).returncode == 1


def service(action):
    subprocess.run(["sudo", "-n", "systemctl", action, UNIT], check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=30)


def paths():
    home = Path.home()
    installation = home / "mitosu-actions-runner"
    return {"cache": home / ".local/share/runner-storage/cache.py",
            "runner": installation / ".runner", "environment": installation / ".env"}


def checked_file(path):
    info = path.lstat()
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
            or info.st_nlink != 1 or info.st_size > 131072):
        raise ValueError("Unexpected inspected file metadata: " + path.name + " owner=" + str(info.st_uid) + " current=" + str(os.getuid()) + " links=" + str(info.st_nlink))
    return path.read_bytes(), stat.S_IMODE(info.st_mode)


def plan():
    current = {name: checked_file(path) for name, path in paths().items()}
    environment, keys = runner_environment(current["environment"][0])
    proposed = {"cache": cache_source(current["cache"][0]),
                "runner": runner_settings(current["runner"][0]), "environment": environment}
    destination = Path(NEW_ROOT)
    if destination.exists() or destination.is_symlink():
        if (destination.is_symlink() or not destination.is_dir()
                or destination.stat().st_uid != os.getuid() or any(destination.iterdir())):
            raise ValueError("The new Linux working directory must be absent or owner-controlled and empty")
    active = subprocess.run(["systemctl", "is-active", UNIT], capture_output=True, text=True).stdout.strip()
    result = {"idle": idle(), "service": UNIT, "service_state": active,
              "old_work_root": OLD_ROOT, "new_work_root": NEW_ROOT,
              "shared_vm_restart_requires_all_workers_idle": True,
              "other_runner_registrations_modified": False,
              "cache_preimage_matches": digest(current["cache"][0]) == CACHE_SHA512,
              "cache_helper_unchanged": proposed["cache"] == current["cache"][0],
              "environment_keys": keys, "registration_fields_unchanged_except_workspace": True,
              "changes": {name: {"before_sha512": digest(current[name][0]),
                                   "after_sha512": digest(data)} for name, data in proposed.items()},
              "configuration_changed": False}
    return current, proposed, result


def restore(directory):
    if not (directory / "state.json").exists():
        return {"restored": False, "no_change_prepared": True}
    record = json.loads((directory / "state.json").read_text())
    targets = paths()
    for name, path in targets.items():
        data, _ = checked_file(path)
        if digest(data) not in (record["changes"][name]["before_sha512"], record["changes"][name]["after_sha512"]):
            raise ValueError("Configuration changed after preparation; preserve it for review")
        original = (directory / name).read_bytes()
        if digest(original) != record["changes"][name]["before_sha512"]:
            raise ValueError("The private configuration backup changed")
    for name, path in targets.items():
        original = (directory / name).read_bytes()
        if checked_file(path)[0] != original:
            atomic(path, original, record["modes"][name])
    service("start")
    return {"restored": True, "service_started": True}


def main():
    if (platform.system(), platform.machine()) != ("Linux", "aarch64") or os.getuid() != 501:
        raise SystemExit("Use the inspected native Ubuntu identity")
    if platform.node() not in ("lima-ubuntu", "lima-ubuntu-m5studio"):
        raise SystemExit("Use the inspected Ubuntu VM")
    mode, identifier = sys.argv[1:]
    if mode not in ("check", "apply", "restore", "verify", "idle") or not all(
            value.isdigit() for value in identifier.split("-")):
        raise SystemExit("Use a fixed maintenance operation and workflow identity")
    directory = Path.home() / ".local/share/runner-storage/mitosu-native-repair" / identifier
    if mode == "idle":
        print(json.dumps({"idle": idle()}))
        return
    if mode == "restore":
        print(json.dumps(restore(directory)))
        return
    if mode == "verify":
        record = json.loads((directory / "state.json").read_text())
        for name, path in paths().items():
            if digest(checked_file(path)[0]) != record["changes"][name]["after_sha512"]:
                raise ValueError("Applied workspace configuration differs from the prepared bytes")
        if json.loads(checked_file(paths()["runner"])[0])["workFolder"] != NEW_ROOT:
            raise ValueError("The Linux workspace was not selected")
        service("start")
        print(json.dumps({"workspace_verified": True, "service_started": True,
                          "kvm_device_present": Path("/dev/kvm").is_char_device()}))
        return
    current, proposed, result = plan()
    if mode == "check":
        print(json.dumps(result))
        return
    if not result["idle"] or result["service_state"] != "active":
        raise ValueError("Maintenance requires idle native workers and the expected active service")
    directory.mkdir(parents=True, mode=0o700, exist_ok=False)
    directory.chmod(0o700)
    for name, (data, _) in current.items():
        destination = directory / name
        destination.write_bytes(data)
        destination.chmod(0o600)
    result["modes"] = {name: value[1] for name, value in current.items()}
    (directory / "state.json").write_text(json.dumps(result))
    (directory / "state.json").chmod(0o600)
    try:
        if not idle():
            raise ValueError("A native job started before maintenance")
        service("stop")
        destination = Path(NEW_ROOT)
        destination.mkdir(mode=0o700, exist_ok=True)
        destination.chmod(0o700)
        for name, path in paths().items():
            if digest(checked_file(path)[0]) != result["changes"][name]["before_sha512"]:
                raise ValueError("Configuration changed during preparation")
        for name, path in paths().items():
            if proposed[name] != current[name][0]:
                atomic(path, proposed[name], current[name][1])
    except BaseException:
        restore(directory)
        raise
    result.update(configuration_changed=True, private_backups_preserved=True,
                  service_stopped_for_vm_restart=True)
    print(json.dumps(result))


if __name__ == "__main__":
    main()
