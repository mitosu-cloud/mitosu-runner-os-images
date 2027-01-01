#!/usr/bin/env python3
"""Inspect the existing native ARM64 worker without changing its configuration."""

import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import tempfile


def output(args, **kwargs):
    return subprocess.check_output(args, text=True, timeout=45, **kwargs).strip()


def main():
    if (platform.system(), platform.machine()) != ("Darwin", "arm64"):
        raise SystemExit("Use the native Apple Silicon management host")
    if os.environ.get("RUNNER_NAME") != "mac-studio-m5-macos":
        raise SystemExit("Use the existing M5 management runner")
    chip = output(["sysctl", "-n", "machdep.cpu.brand_string"])
    if "M5" not in chip:
        raise SystemExit("The selected host must be the existing M5")
    cli = shutil.which("limactl")
    if not cli:
        for candidate in (Path.home() / ".local/bin/limactl", Path("/opt/homebrew/bin/limactl")):
            if candidate.is_file() and os.access(candidate, os.X_OK):
                cli = str(candidate)
                break
    if not cli:
        raise SystemExit("The existing Lima management CLI is unavailable")
    rows = [json.loads(line) for line in output([cli, "list", "--json"]).splitlines() if line.strip()]
    selected = [row for row in rows if row["name"] == "ubuntu"]
    vm = selected[0] if len(selected) == 1 else None
    guest = r"""
import ast,hashlib,json,os,pathlib,platform,stat,subprocess
root=pathlib.Path('/Volumes/runner-scratch/mitosu-builds')
jdk=root/'_tool/Java_Temurin-Hotspot_jdk'
hook=pathlib.Path.home()/'.local/share/runner-storage/cache.py'
assert hook.is_file() and not hook.is_symlink() and hook.stat().st_size<65536
items=[]
metadata_errors=[]
assert platform.machine()=='aarch64'
assert platform.node() in ('lima-ubuntu','lima-ubuntu-m5studio')
if jdk.is_dir():
 for path in sorted(jdk.rglob('LICENSE')):
  if len(items)+len(metadata_errors)==8:break
  try:
   info=path.lstat()
   items.append({'path':str(path.relative_to(root)),'uid':info.st_uid,'gid':info.st_gid,'mode':oct(stat.S_IMODE(info.st_mode)),'symlink':path.is_symlink(),'link_target':os.readlink(path) if path.is_symlink() else None,'readable':os.access(path,os.R_OK),'writable':os.access(path,os.W_OK),'parent_permissions':[{'uid':q.stat().st_uid,'gid':q.stat().st_gid,'mode':oct(stat.S_IMODE(q.stat().st_mode)),'writable':os.access(q,os.W_OK)} for q in (path.parent,path.parent.parent)]})
  except OSError as error:
   metadata_errors.append({'path':str(path.relative_to(root)),'errno':error.errno})

tar_calls=[]
for node in ast.walk(ast.parse(hook.read_text())):
 if isinstance(node,ast.Call) and isinstance(node.func,ast.Name) and node.func.id=='command' and node.args and isinstance(node.args[0],ast.List):
  values=node.args[0].elts
  if values and isinstance(values[0],ast.Constant) and values[0].value=='tar':
   tar_calls.append([v.value if isinstance(v,ast.Constant) and isinstance(v.value,str) and len(v.value)<100 else '<expression>' for v in values])
listeners=[]
for pid in subprocess.run(['pgrep','-x','Runner.Listener'],capture_output=True,text=True).stdout.split():
 try:
  base=pathlib.Path(os.readlink('/proc/'+pid+'/exe')).parent.parent
  settings=base/'.runner'
  assert settings.is_file() and not settings.is_symlink() and settings.stat().st_uid==os.getuid()
  value=json.loads(settings.read_text())['workFolder']
  assert isinstance(value,str) and len(value)<1024
  work=pathlib.Path(value) if pathlib.Path(value).is_absolute() else base/value
  units=[part for line in pathlib.Path('/proc/'+pid+'/cgroup').read_text().splitlines() for part in line.split('/') if part.startswith('actions.runner.') and part.endswith('.service')]
  paths=[]
  env=base/'.env'
  if env.is_file() and not env.is_symlink() and env.stat().st_uid==os.getuid():
   for line in env.read_text().splitlines():
    key,sep,value=line.partition('=')
    if sep and value.startswith(str(root)):paths.append({'key':key,'path':value})
  listeners.append({'installation':str(base),'work_path':str(work),'work_is_symlink':work.is_symlink(),'work_target':os.readlink(work) if work.is_symlink() else None,'resolved_work_path':str(work.resolve()),'services':units,'environment_paths':paths})
 except (OSError,ValueError,KeyError,AssertionError) as error:
  listeners.append({'inspection_error':type(error).__name__})
root_literals=[node.value for node in ast.walk(ast.parse(hook.read_text())) if isinstance(node,ast.Constant) and isinstance(node.value,str) and node.value.startswith('/Volumes/runner-scratch')]
workers=subprocess.run(['pgrep','-x','Runner.Worker'],capture_output=True,text=True)
print(json.dumps({'architecture':platform.machine(),'uid':os.getuid(),'kvm_device_present':pathlib.Path('/dev/kvm').is_char_device(),'active_workflow_process':workers.returncode==0,'cache_root_exists':root.is_dir(),'jdk_copy_exists':jdk.is_dir(),'jdk_license_metadata':items,'cache_metadata_errors':metadata_errors,'listener_work_folders':listeners,'cache_root_literals':root_literals,'cache_hook_sha512':hashlib.sha512(hook.read_bytes()).hexdigest(),'cache_tar_arguments':tar_calls,'cache_root_filesystem_readonly':bool(os.statvfs(root).f_flag&os.ST_RDONLY) if root.exists() else None,'configuration_changed':False}))
"""
    facts = {"inspection_available": False,
             "reason": "The expected native Linux VM is absent or stopped"}
    if (vm and vm.get("status") == "Running" and vm.get("arch") == "aarch64"
            and vm.get("vmType") == "vz"):
        facts = json.loads(output([cli, "shell", vm["name"], "--", "python3", "-c", guest]))
    with tempfile.TemporaryDirectory(prefix="mitosu-native-hardware-") as work:
        source = Path(work) / "hardware.swift"
        source.write_text("import Virtualization\nif #available(macOS 15.0, *) { print(VZGenericPlatformConfiguration.isNestedVirtualizationSupported) } else { print(false) }\n")
        nested = output(["xcrun", "swift", str(source)])
        if nested not in ("true", "false"):
            raise SystemExit("Unexpected native virtualization capability response")
    print(json.dumps({"host_chip": chip, "host_nested_virtualization_supported": nested == "true",
                      "lima_instances": [{key: row.get(key) for key in ("name", "status", "arch", "vmType")}
                                         for row in rows],
                      "vm": {key: vm.get(key) for key in ("name", "status", "arch", "vmType")} if vm else None,
                      "guest": facts, "configuration_changed": False}, indent=2))


if __name__ == "__main__":
    main()
