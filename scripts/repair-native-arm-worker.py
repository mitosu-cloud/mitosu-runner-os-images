"""Prepare or apply the bounded native ARM64 build-worker repair."""

import json
import os
from pathlib import Path
import platform
import shutil
import stat
import subprocess
import sys
import tempfile

from native_worker_repair import candidate_name, digest, nested_config

HERE = Path(__file__).resolve().parent


def command(args, timeout=60, managed_vm_start=False):
    environment = None
    if managed_vm_start:
        if args[1:] != ["start", "--tty=false", "ubuntu"]:
            raise ValueError("Only the existing managed VM may outlive the maintenance job")
        environment = {key: value for key, value in os.environ.items() if key != "RUNNER_TRACKING_ID"}
    result = subprocess.run(args, text=True, capture_output=True, timeout=timeout, env=environment)
    if result.returncode:
        last = result.stderr.strip().splitlines()[-1:]
        if last and last[0].startswith(("ValueError: ", "RuntimeError: ")) and len(last[0]) < 180:
            raise RuntimeError(last[0])
        raise RuntimeError("The native maintenance command refused the prepared operation")
    return result.stdout.strip()


def atomic(path, data, mode):
    temporary = path.with_name(path.name + ".mitosu-repair-next")
    descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, "wb") as stream:
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
    temporary.chmod(mode)
    temporary.replace(path)


def main():
    operation = os.environ.get("REPAIR_OPERATION", "check")
    if (operation not in ("check", "apply", "status", "prepare-directories", "resume", "reset-cache") or platform.system() != "Darwin"
            or platform.machine() != "arm64" or os.environ.get("RUNNER_NAME") != "mac-studio-m5-macos"
            or os.environ.get("GITHUB_EVENT_NAME") != "workflow_dispatch"
            or os.environ.get("GITHUB_REF") != "refs/heads/main"
            or os.environ.get("GITHUB_ACTOR_ID") != "1031878"):
        raise SystemExit("Use the fixed main-only native maintenance workflow")
    identifier = os.environ["GITHUB_RUN_ID"] + "-" + os.environ["GITHUB_RUN_ATTEMPT"]
    if not all(value.isdigit() for value in identifier.split("-")):
        raise SystemExit("Unexpected maintenance identity")
    chip = command(["sysctl", "-n", "machdep.cpu.brand_string"])
    if "M5" not in chip:
        raise SystemExit("Use the inspected M5 host")
    cli = shutil.which("limactl")
    if not cli:
        cli = str(Path.home() / ".local/bin/limactl")
    rows = [json.loads(line) for line in command([cli, "list", "--json"]).splitlines() if line.strip()]
    selected = [row for row in rows if row["name"] == "ubuntu"]
    if len(selected) != 1 or any(selected[0].get(key) != value for key, value in (
            ("arch", "aarch64"), ("vmType", "vz"))):
        raise SystemExit("Use the existing native Ubuntu VM")
    vm = selected[0]
    if vm.get("status") not in ("Running", "Stopped") and operation != "status":
        raise SystemExit("Preserve the existing VM while its state is changing")
    if vm["status"] != "Running" and operation not in ("status", "resume"):
        raise SystemExit("Use the existing running native Ubuntu VM")
    yaml = Path(vm["dir"]) / "lima.yaml"
    info = yaml.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1:
        raise SystemExit("Use the existing owner-controlled VM configuration")
    original = yaml.read_bytes()
    candidate = nested_config(original)
    helper = (HERE / "native_worker_repair.py").read_text()
    linux = (HERE / "repair-linux-worker.py").read_text()
    program = ("import sys,types\nm=types.ModuleType('native_worker_repair')\n"
               "exec(compile(" + repr(helper) + ", 'native_worker_repair', 'exec'),m.__dict__)\n"
               "sys.modules['native_worker_repair']=m\nexec(compile(" + repr(linux)
               + ", 'repair_linux_worker', 'exec'),{'__name__':'__main__'})\n")

    def guest(mode, selected_identifier=identifier):
        arguments = [cli, "shell", "ubuntu", "--", "python3", "-c", program, mode, selected_identifier]
        if mode == "reset-cache":
            arguments.append(identifier)
        return json.loads(command(arguments))

    if operation in ("status", "prepare-directories", "resume", "reset-cache"):
        baseline = os.environ.get("MAINTENANCE_BASELINE", "53143096624-1")
        if len(baseline.split("-")) != 2 or not all(value.isdigit() for value in baseline.split("-")):
            raise SystemExit("Use the exact successful maintenance run and attempt")
        report = {"operation": operation, "host_chip": chip, "vm": "ubuntu", "baseline": baseline,
                  "vm_status_before": vm["status"], "vm_status": vm["status"],
                  "configuration_changed": False, "dns_changed": False,
                  "native_workloads_qualified": False, "guest_inspection_available": False}
        if operation == "resume":
            if vm["status"] != "Stopped":
                raise SystemExit("Resume only the existing stopped VM")
            saved = Path.home() / ".local/share/mitosu-native-runner-maintenance" / baseline / "lima.yaml"
            saved_info = saved.lstat()
            if (not stat.S_ISREG(saved_info.st_mode) or saved_info.st_uid != os.getuid()
                    or saved_info.st_nlink != 1 or nested_config(saved.read_bytes()) != original):
                raise SystemExit("Preserve VM settings changed after the qualified maintenance")
            command([cli, "start", "--tty=false", "ubuntu"], timeout=360, managed_vm_start=True)
            live = [json.loads(line) for line in command([cli, "list", "--json"]).splitlines() if line.strip()]
            resumed = [row for row in live if row["name"] == "ubuntu"]
            if len(resumed) != 1 or resumed[0]["status"] != "Running" or yaml.read_bytes() != original:
                raise SystemExit("The existing VM did not resume with unchanged settings")
            report.update(vm_status="Running", managed_vm_started=True,
                          job_tracking_id_in_vm_environment=False, vm_config_unchanged=True)
        if report["vm_status"] == "Running":
            facts = guest("status" if operation == "resume" else operation, baseline)
            report.update(guest=facts, guest_inspection_available=True,
                          configuration_changed=facts["configuration_changed"])
        output = Path(os.environ["RUNNER_TEMP"]) / "native-worker-repair-report.json"
        output.write_text(json.dumps(report, indent=2) + "\n")
        print(json.dumps(report, indent=2), flush=True)
        if report.get("guest", {}).get("result", "success") != "success":
            raise SystemExit("Preserve the native workspace status for review")
        return

    with tempfile.TemporaryDirectory(prefix="native-worker-check-") as work:
        source = Path(work) / "hardware.swift"
        source.write_text("import Virtualization\nif #available(macOS 15.0, *) { print(VZGenericPlatformConfiguration.isNestedVirtualizationSupported) } else { print(false) }\n")
        if command(["xcrun", "swift", str(source)]) != "true":
            raise SystemExit("The host does not expose native nested virtualization")
    validation_file = yaml.with_name(candidate_name(identifier))
    descriptor = os.open(validation_file, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(descriptor, "wb") as work:
            work.write(candidate)
            work.flush()
        command([cli, "validate", str(validation_file)])
    finally:
        validation_file.unlink()
    plan = guest("check")
    report = {"operation": operation, "host_chip": chip, "vm": "ubuntu", "guest_plan": plan,
              "vm_config_before_sha512": digest(original), "vm_config_after_sha512": digest(candidate),
              "dns_changed": False, "configuration_changed": False, "native_workloads_qualified": False}
    output = Path(os.environ["RUNNER_TEMP"]) / "native-worker-repair-report.json"
    output.write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2), flush=True)
    if operation == "check":
        return
    if not plan["idle"]:
        raise SystemExit("A native build is active; preserve it and retry maintenance after it finishes")
    backup = Path.home() / ".local/share/mitosu-native-runner-maintenance" / identifier
    backup.mkdir(parents=True, mode=0o700, exist_ok=False)
    backup.chmod(0o700)
    saved = backup / "lima.yaml"
    saved.write_bytes(original)
    saved.chmod(0o600)
    applied = False
    try:
        print("Preparing the isolated Linux workspace; original configuration backups remain private.", flush=True)
        applied = True
        report["configuration_changed"] = True
        guest("apply")
        if not guest("idle")["idle"]:
            raise RuntimeError("A build became active before VM restart")
        if yaml.read_bytes() != original:
            raise RuntimeError("The VM configuration changed during preparation")
        print("Restarting the idle native build VM with nested virtualization enabled.", flush=True)
        command([cli, "stop", "--tty=false", "ubuntu"], timeout=120)
        atomic(yaml, candidate, stat.S_IMODE(info.st_mode))
        command([cli, "start", "--tty=false", "ubuntu"], timeout=360, managed_vm_start=True)
        verified = guest("verify")
        if not verified["kvm_device_present"]:
            command([cli, "shell", "ubuntu", "--", "sudo", "-n", "modprobe", "kvm"])
            verified = guest("verify")
        if not verified["kvm_device_present"]:
            raise RuntimeError("The restarted guest did not expose the required KVM device")
        report.update(configuration_changed=True, workspace_verified=True, kvm_device_present=True,
                      service_started=True, private_backups_preserved=True, result="success")
    except BaseException:
        report.update(result="failure", rollback_attempted=True)
        try:
            state = [json.loads(line) for line in command([cli, "list", "--json"]).splitlines() if line.strip()]
            row = next(value for value in state if value["name"] == "ubuntu")
            current_yaml = yaml.read_bytes()
            if row["status"] == "Running" and not guest("idle")["idle"]:
                report["rollback_deferred_for_active_job"] = True
                raise RuntimeError("Preserve the running build and private backups for review")
            if current_yaml not in (original, candidate):
                report["external_vm_configuration_preserved"] = True
                if row["status"] != "Running":
                    raise RuntimeError("Preserve the externally changed stopped VM for review")
            else:
                if row["status"] == "Running" and current_yaml != original:
                    command([cli, "stop", "--tty=false", "ubuntu"], timeout=120)
                    row["status"] = "Stopped"
                if row["status"] == "Stopped":
                    atomic(yaml, original, stat.S_IMODE(info.st_mode))
                    command([cli, "start", "--tty=false", "ubuntu"], timeout=360, managed_vm_start=True)
            if applied:
                guest("restore")
            report["rollback_completed"] = True
            report["configuration_changed"] = False
        finally:
            output.write_text(json.dumps(report, indent=2) + "\n")
        raise
    output.write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2), flush=True)


if __name__ == "__main__":
    main()
