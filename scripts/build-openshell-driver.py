#!/usr/bin/env python3
"""Build a native OpenShell VM driver and its schema 2 runtime provenance."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import runpy
import shutil
import struct
import subprocess
import tempfile


SCRIPTS = Path(__file__).resolve().parent
BUNDLE_SCRIPT = 'tasks/scripts/vm/build-supervisor-bundle.sh'
LINUX_MACHINES = {'x86_64': 62, 'aarch64': 183}
DARWIN_LIBRARIES = ('libkrun.dylib', 'libkrunfw.5.dylib')
LINUX_LIBRARIES = ('libkrun.so', 'libkrunfw.so.5')
DRIVER = 'openshell-driver-vm'
SUPERVISOR = 'openshell-supervisor'
SANDBOX = 'openshell-sandbox'
VM_INIT = 'openshell-vm-init'
PT_LOAD = 1
PT_DYNAMIC = 2
PT_INTERP = 3
DT_NULL = 0
DT_NEEDED = 1


def clean_checkout(source, revision):
    head = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=source, text=True).strip()
    changes = subprocess.check_output(['git', 'status', '--porcelain', '--untracked-files=all'], cwd=source)
    if head != revision or changes:
        raise ValueError('OpenShell build checkout must stay clean at the locked source revision')


def check_linux_elf(binary, name, architecture, *, shared=False, static=False):
    label = f'{name} must be a Linux {architecture} ELF'
    if len(binary) < 64 or binary[:7] != b'\x7fELF\x02\x01\x01':
        raise ValueError(label)
    kind, machine = struct.unpack_from('<HH', binary, 16)
    offset, entry_size, count = struct.unpack_from('<Q14xHH', binary, 32)
    allowed_kinds = (3,) if shared else (2, 3)
    if kind not in allowed_kinds or machine != LINUX_MACHINES[architecture]:
        raise ValueError(label)
    if offset < 64 or entry_size != 56 or not count:
        raise ValueError(f'{name} has invalid ELF program headers')
    if offset + entry_size * count > len(binary):
        raise ValueError(f'{name} has a truncated ELF program table')
    segments = [
        struct.unpack_from('<I4xQ16xQ', binary, offset + entry_size * index)
        for index in range(count)
    ]
    segment_types = {segment for segment, _, _ in segments}
    if PT_LOAD not in segment_types:
        raise ValueError(f'{name} has no loadable ELF segments')
    if shared and PT_INTERP in segment_types:
        raise ValueError(f'{name} must be a shared object without an interpreter')
    if not static:
        return
    if PT_INTERP in segment_types:
        raise ValueError(f'{name} must be statically linked')
    for segment, start, size in segments:
        if segment != PT_DYNAMIC:
            continue
        end = start + size
        if not size or size % 16 or end > len(binary):
            raise ValueError(f'{name} has an invalid ELF dynamic table')
        for entry in range(start, end, 16):
            tag = struct.unpack_from('<q', binary, entry)[0]
            if tag == DT_NULL:
                break
            if tag == DT_NEEDED:
                raise ValueError(f'{name} must be statically linked')
        else:
            raise ValueError(f'{name} has an unterminated ELF dynamic table')


def sign(path, identity, entitlements=None):
    command = ['/usr/bin/codesign', '--force', '--options', 'runtime', '--timestamp', '--sign', identity]
    if entitlements is not None:
        command.extend(['--entitlements', entitlements])
    subprocess.run([*command, path], check=True)


def compress(source, destination):
    subprocess.run(['zstd', '--quiet', '--force', '-3', source, '-o', destination], check=True)


def build(args, architecture, host_target, identity, output, stage):
    policy = runpy.run_path(str(SCRIPTS / 'verify-openshell-driver-provenance.py'))
    revision = json.loads((SCRIPTS.parent / 'locks/openshell.json').read_text())['source_revision']
    if not isinstance(revision, str) or not policy['SOURCE_COMMIT'].fullmatch(revision):
        raise ValueError('OpenShell lock must contain a full source revision')

    source = stage / 'source'
    subprocess.run(['git', 'clone', '--shared', '--no-tags', '--no-checkout', '--', args.openshell_source, source],
                   check=True)
    subprocess.run(['git', 'checkout', '--detach', revision], cwd=source, check=True)
    clean_checkout(source, revision)
    darwin = host_target == 'aarch64-apple-darwin'
    guest_target = f'{architecture}-unknown-linux-musl'
    target = source / 'target'
    bundle = stage / 'compressed'
    bundle.mkdir()
    released = stage / 'release'
    released.mkdir(mode=0o700)

    umoci = stage / 'umoci'
    shutil.copyfile(args.umoci, umoci)
    inputs = {'umoci': umoci}
    check_linux_elf(umoci.read_bytes(), 'umoci', architecture, static=True)
    for name in DARWIN_LIBRARIES if darwin else LINUX_LIBRARIES:
        library = stage / name
        shutil.copyfile(args.libraries / name, library)
        if darwin:
            policy['verify_darwin_signature'](library.read_bytes(), name)
        else:
            check_linux_elf(library.read_bytes(), name, architecture, shared=True)
        inputs[name] = library
    for name, path in inputs.items():
        compress(path, bundle / (name + '.zst'))

    env = dict(os.environ, CARGO_TARGET_DIR=str(target), CARGO_INCREMENTAL='0',
               RUSTC_WRAPPER='', RUSTC_WORKSPACE_WRAPPER='',
               OPENSHELL_VM_RUNTIME_COMPRESSED_DIR=str(bundle), OPENSHELL_GIT_VERSION=f'0.0.0+g{revision}')
    env.pop('CARGO_BUILD_TARGET', None)
    subprocess.run(['cargo', 'fetch', '--locked', '--target', guest_target, '--target', host_target],
                   cwd=source, env=env, check=True)
    env['CARGO_NET_OFFLINE'] = 'true'
    subprocess.run(['bash', BUNDLE_SCRIPT, '--arch', architecture], cwd=source, env=env, check=True)
    for name in (SANDBOX, VM_INIT):
        path = target / guest_target / 'release' / name
        check_linux_elf(path.read_bytes(), name, architecture, static=True)
        inputs[name] = path

    supervisor = target / 'release' / SUPERVISOR
    inputs[SUPERVISOR] = supervisor
    if darwin:
        sign(supervisor, identity)
        compress(supervisor, bundle / (SUPERVISOR + '.zst'))
    else:
        check_linux_elf(supervisor.read_bytes(), SUPERVISOR, architecture)
    supervisor_version = subprocess.check_output([supervisor, '--version'], text=True).strip()
    policy['version_matches_source'](supervisor_version, SUPERVISOR, revision, supervisor.read_bytes())

    subprocess.run(['cargo', 'build', '--locked', '--release', '-p', DRIVER, '--bin', DRIVER],
                   cwd=source, env=env, check=True)
    clean_checkout(source, revision)
    driver = released / DRIVER
    shutil.copy2(target / 'release' / DRIVER, driver)
    if darwin:
        sign(driver, identity, source / 'crates/openshell-driver-vm/entitlements.plist')
    driver_bytes = driver.read_bytes()
    if darwin:
        policy['verify_darwin_signature'](driver_bytes, DRIVER, require_hypervisor=True)
    else:
        check_linux_elf(driver_bytes, DRIVER, architecture)
    driver_version = subprocess.check_output([driver, '--version'], text=True).strip()
    policy['version_matches_source'](driver_version, DRIVER, revision, driver_bytes)

    artifacts = []
    for name, path in sorted(inputs.items()):
        expanded = path.read_bytes()
        compressed = (bundle / (name + '.zst')).read_bytes()
        entry = {
            'name': name + '.zst',
            'compressed_bytes': len(compressed),
            'compressed_sha256': hashlib.sha256(compressed).hexdigest(),
            'expanded_bytes': len(expanded),
            'expanded_sha256': hashlib.sha256(expanded).hexdigest(),
        }
        policy['embedded_blob'](driver_bytes, entry)
        if name == SANDBOX:
            entry['version'] = f'{SANDBOX} {supervisor_version.removeprefix(SUPERVISOR + " ")}'
            policy['version_matches_source'](entry['version'], name, revision, expanded)
        if name == SUPERVISOR:
            entry['version'] = supervisor_version
            if b'parent-liveness-stdin' not in expanded:
                raise ValueError('the host supervisor lacks the parent liveness option')
            entry['parent_liveness_stdin'] = True
        artifacts.append(entry)

    provenance = {
        'schema_version': 2,
        'artifact': 'openshell_driver_vm',
        'clean_build_checkout': True,
        'source_repository': 'https://github.com/mitosu-cloud/openshell',
        'source_commit': revision,
        'driver_version': driver_version,
        'driver_bytes': len(driver_bytes),
        'driver_sha256': hashlib.sha256(driver_bytes).hexdigest(),
        'embedded_runtime': {
            'source_commit': revision,
            'source_sensitive_reused': False,
            'build_command': f'bash {BUNDLE_SCRIPT} --arch {architecture}',
            'artifacts': artifacts,
        },
    }
    (released / 'openshell-driver-vm-provenance.json').write_text(json.dumps(provenance, indent=2) + '\n')
    if output.exists() or output.is_symlink():
        raise ValueError('output directory already exists')
    released.rename(output)


def main(*, macos_only=False):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--openshell-source', required=True, type=Path, help='local Git checkout with the locked commit')
    parser.add_argument('--libraries', required=True, type=Path, help='directory containing the native libkrun libraries')
    parser.add_argument('--umoci', required=True, type=Path, help='reviewed static umoci binary for the Linux guest')
    parser.add_argument('--output', required=True, type=Path, help='new directory for the driver and provenance')
    args = parser.parse_args()
    system, machine = platform.system(), platform.machine()
    identity = None
    if system == 'Darwin' and machine == 'arm64':
        architecture = 'aarch64'
        host_target = 'aarch64-apple-darwin'
        identity = os.environ.get('MITOSU_MACOS_APPLICATION_IDENTITY')
        if not identity:
            parser.error('set MITOSU_MACOS_APPLICATION_IDENTITY to the Tlaloc Developer ID Application identity')
    elif not macos_only and system == 'Linux' and machine in LINUX_MACHINES:
        architecture = machine
        host_target = f'{machine}-unknown-linux-gnu'
    else:
        supported = 'Apple Silicon' if macos_only else 'Apple Silicon or Linux AMD64 or ARM64'
        parser.error(f'the driver requires a native {supported} build host')
    for command in ('cargo-zigbuild', 'zig', 'zstd'):
        if shutil.which(command) is None:
            parser.error(f'{command} is required on PATH')
    output = args.output.absolute()
    if output.exists() or output.is_symlink():
        parser.error('output directory already exists')
    try:
        output.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='.openshell-driver-', dir=output.parent) as staging:
            build(args, architecture, host_target, identity, output, Path(staging))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f'error: {error}\n')


if __name__ == '__main__':
    main()
