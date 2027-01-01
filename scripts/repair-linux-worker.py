"""Apply or restore the inspected Mitosu-only Linux workspace settings."""

import json
import os
from pathlib import Path
import platform
import stat
import subprocess
import sys
import time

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


def workspace_directory(path, create=False):
    parts = path.relative_to(Path(NEW_ROOT)).parts
    if any(part in (".", "..", "") for part in parts):
        raise ValueError("Use only prepared workspace descendants")
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    descriptor = os.open(NEW_ROOT, flags)
    try:
        if os.fstat(descriptor).st_uid != os.getuid():
            raise ValueError("The workspace must remain owner-controlled")
        for part in parts:
            try:
                child = os.open(part, flags, dir_fd=descriptor)
            except FileNotFoundError:
                if not create:
                    return False
                os.mkdir(part, 0o700, dir_fd=descriptor)
                child = os.open(part, flags, dir_fd=descriptor)
            if os.fstat(child).st_uid != os.getuid():
                os.close(child)
                raise ValueError("Preserve workspace directories owned by another identity")
            os.close(descriptor)
            descriptor = child
        return True
    finally:
        os.close(descriptor)


def listener_present():
    installation = Path.home() / "mitosu-actions-runner"
    for pid in subprocess.run(["pgrep", "-x", "Runner.Listener"], capture_output=True, text=True).stdout.split():
        try:
            if Path(os.readlink("/proc/" + pid + "/exe")).parent.parent == installation:
                return True
        except OSError:
            continue
    return False


def workspace_status(directory, prepare=False):
    record = json.loads(checked_file(directory / "state.json")[0])
    current = {name: checked_file(path)[0] for name, path in paths().items()}
    if any(digest(data) != record["changes"][name]["after_sha512"] for name, data in current.items()):
        raise ValueError("Preserve configuration changed after the qualified maintenance")
    if digest(current["cache"]) != CACHE_SHA512 or json.loads(current["runner"])["workFolder"] != NEW_ROOT:
        raise ValueError("Use the qualified applied workspace and unchanged cache helper")
    keys = record["environment_keys"]
    selected = {}
    for line in current["environment"].decode().splitlines():
        key, separator, value = line.partition("=")
        if separator and key in keys:
            if key in selected:
                raise ValueError("Duplicate prepared workspace environment key")
            selected[key] = Path(value)
    if len(selected) != 19 or set(selected) != set(keys):
        raise ValueError("The prepared workspace environment changed")
    directories = sorted(set(selected.values()), key=str)
    missing = [str(path) for path in directories if not workspace_directory(path)]
    before = listener_present()
    if prepare:
        if not idle() or not missing:
            raise ValueError("Prepare only missing directories while native jobs are idle")
        for path in directories:
            workspace_directory(path, create=True)
        service("restart")
        for _ in range(30):
            if listener_present():
                break
            time.sleep(1)
    state = subprocess.run(["systemctl", "show", UNIT,
                            "--property=ActiveState,SubState,Result,ExecMainStatus,NRestarts"],
                           capture_output=True, text=True, check=True).stdout
    status = dict(line.split("=", 1) for line in state.splitlines() if "=" in line)
    present = listener_present()
    return {"workspace_verified": True, "cache_helper_unchanged": True,
            "baseline_configuration_hashes_match": True, "missing_directories_before": missing,
            "directories_prepared": prepare, "listener_present_before": before,
            "listener_present": present, "service_status": status,
            "kvm_device_present": Path("/dev/kvm").is_char_device(),
            "configuration_changed": prepare, "other_runner_registrations_modified": False,
            "credentials_modified": False, "dns_changed": False,
            "cache_bucket_metadata": directory_metadata(CACHE_BUCKET),
            "cache_parent_metadata": directory_metadata(CACHE_BUCKET.parent),
            "tool_directory_metadata": directory_metadata(Path(NEW_ROOT) / "_tool"),
            "native_jobs_idle": idle(),
            "result": "success" if not prepare or present and status.get("ActiveState") == "active" else "failure"}


CACHE_BUCKET = Path("/Volumes/scratch/runner-caches/linux/mitosu")


def directory_metadata(path):
    try:
        value = path.lstat()
        return {"exists": True, "uid": value.st_uid, "mode": oct(stat.S_IMODE(value.st_mode)),
                "directory": stat.S_ISDIR(value.st_mode), "symlink": stat.S_ISLNK(value.st_mode)}
    except FileNotFoundError:
        return {"exists": False}


def quarantine_owned_directory(path, identifier):
    if len(identifier.split("-")) != 2 or not all(value.isdigit() for value in identifier.split("-")):
        raise ValueError("Use an exact cache maintenance run and attempt")
    descriptor = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        if os.fstat(descriptor).st_uid not in (0, os.getuid()):
            raise ValueError("Preserve cache parents owned by another identity")
        try:
            value = os.stat(path.name, dir_fd=descriptor, follow_symlinks=False)
        except FileNotFoundError:
            return None
        if not stat.S_ISDIR(value.st_mode) or value.st_uid != os.getuid():
            raise ValueError("Quarantine only the existing owner-controlled cache directory")
        target = "." + path.name + ".unqualified-" + identifier
        try:
            os.stat(target, dir_fd=descriptor, follow_symlinks=False)
        except FileNotFoundError:
            pass
        else:
            raise ValueError("Preserve the existing cache quarantine")
        os.rename(path.name, target, src_dir_fd=descriptor, dst_dir_fd=descriptor)
        return str(path.with_name(target))
    finally:
        os.close(descriptor)


def reset_cache(directory, identifier):
    before = workspace_status(directory)
    if not idle():
        raise ValueError("Reset only Mitosu cache while native jobs are idle")
    targets = (Path(NEW_ROOT) / "_tool", CACHE_BUCKET)
    for path in targets:
        info = directory_metadata(path)
        if info["exists"] and (not info["directory"] or info["symlink"] or info["uid"] != os.getuid()):
            raise ValueError("Preserve a cache directory with unexpected ownership or type")
    checkpoint = Path.home() / ".local/share/runner-storage/mitosu-cache-maintenance" / identifier
    checkpoint.mkdir(parents=True, mode=0o700, exist_ok=False)
    checkpoint.chmod(0o700)
    record = {"operation": "reset-cache", "quarantines": [], "cache_bucket": str(CACHE_BUCKET),
              "configuration_changed": False, "cache_state_changed": False,
              "cache_helper_unchanged": True, "credentials_modified": False, "dns_changed": False}
    service("stop")
    try:
        for path in targets:
            saved = quarantine_owned_directory(path, identifier)
            if saved:
                record["quarantines"].append(saved)
                record["cache_state_changed"] = True
        CACHE_BUCKET.mkdir(mode=0o700)
        result = workspace_status(directory, prepare=True)
        record.update(result, operation="reset-cache", cache_state_changed=True,
                      cache_bucket_reset=True, cache_helper_unchanged=before["cache_helper_unchanged"],
                      other_cache_namespaces_modified=False)
    finally:
        (checkpoint / "receipt.json").write_text(json.dumps(record, indent=2) + "\n")
        (checkpoint / "receipt.json").chmod(0o600)
        service("start")
    return record


def main():
    if (platform.system(), platform.machine()) != ("Linux", "aarch64") or os.getuid() != 501:
        raise SystemExit("Use the inspected native Ubuntu identity")
    if platform.node() not in ("lima-ubuntu", "lima-ubuntu-m5studio"):
        raise SystemExit("Use the inspected Ubuntu VM")
    if len(sys.argv) == 4 and sys.argv[1] == "reset-cache":
        _, mode, baseline, identifier = sys.argv
        if any(len(value.split("-")) != 2 or not all(part.isdigit() for part in value.split("-"))
               for value in (baseline, identifier)):
            raise SystemExit("Use exact successful maintenance and cache reset identities")
        directory = Path.home() / ".local/share/runner-storage/mitosu-native-repair" / baseline
        print(json.dumps(reset_cache(directory, identifier)))
        return
    mode, identifier = sys.argv[1:]
    if mode not in ("check", "apply", "restore", "verify", "idle", "status", "prepare-directories") or not all(
            value.isdigit() for value in identifier.split("-")):
        raise SystemExit("Use a fixed maintenance operation and workflow identity")
    directory = Path.home() / ".local/share/runner-storage/mitosu-native-repair" / identifier
    if mode == "idle":
        print(json.dumps({"idle": idle()}))
        return
    if mode == "restore":
        print(json.dumps(restore(directory)))
        return
    if mode in ("status", "prepare-directories"):
        print(json.dumps(workspace_status(directory, prepare=mode == "prepare-directories")))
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
