#!/usr/bin/env python3
"""Build a signed OpenShell VM driver and its schema 2 runtime provenance."""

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
LIBRARIES = ('libkrun.dylib', 'libkrunfw.5.dylib')
GUEST_TARGET = 'aarch64-unknown-linux-musl'
DRIVER = 'openshell-driver-vm'
SUPERVISOR = 'openshell-supervisor'
SANDBOX = 'openshell-sandbox'
VM_INIT = 'openshell-vm-init'


def clean_checkout(source, revision):
    head = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=source, text=True).strip()
    changes = subprocess.check_output(['git', 'status', '--porcelain', '--untracked-files=all'], cwd=source)
    if head != revision or changes:
        raise ValueError('OpenShell build checkout must stay clean at the locked source revision')


def check_guest(binary, name):
    if len(binary) < 64 or binary[:7] != b'\x7fELF\x02\x01\x01':
        raise ValueError(f'{name} must be a Linux ARM64 ELF executable')
    kind, machine = struct.unpack_from('<HH', binary, 16)
    offset, entry_size, count = struct.unpack_from('<Q14xHH', binary, 32)
    if kind not in (2, 3) or machine != 183 or offset < 64 or entry_size != 56 or not count:
        raise ValueError(f'{name} has invalid ARM64 ELF program headers')
    if offset + entry_size * count > len(binary):
        raise ValueError(f'{name} has a truncated ELF program table')
    segments = {struct.unpack_from('<I', binary, offset + entry_size * i)[0] for i in range(count)}
    if 1 not in segments or 3 in segments:
        raise ValueError(f'{name} must be statically linked')


def sign(path, identity, entitlements=None):
    command = ['/usr/bin/codesign', '--force', '--options', 'runtime', '--timestamp', '--sign', identity]
    if entitlements is not None:
        command.extend(['--entitlements', entitlements])
    subprocess.run([*command, path], check=True)


def compress(source, destination):
    subprocess.run(['zstd', '--quiet', '--force', '-3', source, '-o', destination], check=True)


def build(args, identity, output, stage):
    policy = runpy.run_path(str(SCRIPTS / 'verify-openshell-driver-provenance.py'))
    revision = json.loads((SCRIPTS.parent / 'locks/openshell.json').read_text())['source_revision']
    if not isinstance(revision, str) or not policy['SOURCE_COMMIT'].fullmatch(revision):
        raise ValueError('OpenShell lock must contain a full source revision')

    source = stage / 'source'
    subprocess.run(['git', 'clone', '--shared', '--no-tags', '--no-checkout', '--', args.openshell_source, source],
                   check=True)
    subprocess.run(['git', 'checkout', '--detach', revision], cwd=source, check=True)
    clean_checkout(source, revision)
    target = source / 'target'
    bundle = stage / 'compressed'
    bundle.mkdir()
    released = stage / 'release'
    released.mkdir(mode=0o700)

    inputs = {'umoci': args.umoci}
    for name in LIBRARIES:
        library = stage / name
        shutil.copyfile(args.libraries / name, library)
        policy['verify_darwin_signature'](library.read_bytes(), name)
        inputs[name] = library
    for name, path in inputs.items():
        compress(path, bundle / (name + '.zst'))

    env = dict(os.environ, CARGO_TARGET_DIR=str(target), CARGO_INCREMENTAL='0',
               RUSTC_WRAPPER='', RUSTC_WORKSPACE_WRAPPER='',
               OPENSHELL_VM_RUNTIME_COMPRESSED_DIR=str(bundle), OPENSHELL_GIT_VERSION=f'0.0.0+g{revision}')
    env.pop('CARGO_BUILD_TARGET', None)
    subprocess.run(['cargo', 'fetch', '--locked', '--target', GUEST_TARGET, '--target', 'aarch64-apple-darwin'],
                   cwd=source, env=env, check=True)
    subprocess.run(['bash', BUNDLE_SCRIPT, '--arch', 'aarch64'], cwd=source, env=env, check=True)
    for name in (SANDBOX, VM_INIT):
        path = target / GUEST_TARGET / 'release' / name
        check_guest(path.read_bytes(), name)
        inputs[name] = path

    supervisor = target / 'release' / SUPERVISOR
    sign(supervisor, identity)
    inputs[SUPERVISOR] = supervisor
    compress(supervisor, bundle / (SUPERVISOR + '.zst'))
    supervisor_version = subprocess.check_output([supervisor, '--version'], text=True).strip()
    policy['version_matches_source'](supervisor_version, SUPERVISOR, revision, supervisor.read_bytes())

    subprocess.run(['cargo', 'build', '--locked', '--release', '-p', DRIVER, '--bin', DRIVER],
                   cwd=source, env=env, check=True)
    clean_checkout(source, revision)
    driver = released / DRIVER
    shutil.copy2(target / 'release' / DRIVER, driver)
    sign(driver, identity, source / 'crates/openshell-driver-vm/entitlements.plist')
    driver_bytes = driver.read_bytes()
    policy['verify_darwin_signature'](driver_bytes, DRIVER, require_hypervisor=True)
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
            'build_command': f'bash {BUNDLE_SCRIPT} --arch aarch64',
            'artifacts': artifacts,
        },
    }
    (released / 'openshell-driver-vm-provenance.json').write_text(json.dumps(provenance, indent=2) + '\n')
    if output.exists() or output.is_symlink():
        raise ValueError('output directory already exists')
    released.rename(output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--openshell-source', required=True, type=Path, help='local Git checkout with the locked commit')
    parser.add_argument('--libraries', required=True, type=Path, help='directory containing the signed libkrun dylibs')
    parser.add_argument('--umoci', required=True, type=Path, help='reviewed native ARM64 umoci binary')
    parser.add_argument('--output', required=True, type=Path, help='new directory for the signed driver and provenance')
    args = parser.parse_args()
    identity = os.environ.get('MITOSU_MACOS_APPLICATION_IDENTITY')
    if platform.system() != 'Darwin' or platform.machine() != 'arm64':
        parser.error('the driver requires a native Apple Silicon build host')
    if not identity:
        parser.error('set MITOSU_MACOS_APPLICATION_IDENTITY to the Tlaloc Developer ID Application identity')
    for command in ('cargo-zigbuild', 'zig', 'zstd'):
        if shutil.which(command) is None:
            parser.error(f'{command} is required on PATH')
    output = args.output.absolute()
    if output.exists() or output.is_symlink():
        parser.error('output directory already exists')
    try:
        output.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='.openshell-driver-', dir=output.parent) as staging:
            build(args, identity, output, Path(staging))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f'error: {error}\n')


if __name__ == '__main__':
    main()
