#!/usr/bin/env python3
"""Stage locked Ubuntu package indexes for APT to authenticate and read locally."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import tempfile

COMPONENTS = ("main", "universe", "restricted", "multiverse")
SUFFIXES = (".xz", ".gz", "")
MIRRORS = {
    "amd64": "https://archive.ubuntu.com/ubuntu",
    "arm64": "https://ports.ubuntu.com/ubuntu-ports",
}


def matches(path, expected, size=None):
    if size is not None and path.stat().st_size != size:
        return False
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest() == expected


def index_records(release):
    records = {}
    _, section, contents = release.read_text(encoding="utf-8").partition("\nSHA256:\n")
    if not section:
        raise ValueError(f"missing SHA-256 index section in {release}")
    for line in contents.splitlines():
        if not line.startswith(" "):
            break
        digest, size, relative = line.split()
        if not re.fullmatch("[0-9a-f]{64}", digest) or not size.isdecimal() or relative in records:
            raise ValueError(f"invalid SHA-256 index record for {relative}")
        records[relative] = (digest, int(size))
    return records


def copy_readable(source, target):
    shutil.copyfile(source, target)
    target.chmod(0o644)


def fetch_index(cache, output, relative, records, snapshot, mirror, ca_bundle):
    target = output / relative
    target.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    if records[target.name][1] == 0:
        target.touch(mode=0o644)
        if not matches(target, *records[target.name]):
            raise ValueError(f"incorrect empty index digest for {target}")
        return

    for filename, (digest, size) in records.items():
        cached = cache / digest
        if cached.exists():
            if not matches(cached, digest, size):
                raise ValueError(f"corrupt cached Ubuntu package index {digest}")
            copy_readable(cached, target.with_name(filename))
            return

    with tempfile.TemporaryDirectory(dir=cache) as temporary:
        download = Path(temporary) / "index"
        base, stamp = snapshot.rsplit("/", 1)
        minute_after = datetime.strptime(stamp, "%Y%m%dT%H%M%SZ") + timedelta(minutes=1)
        nearby_snapshot = f"{base}/{minute_after:%Y%m%dT%H%M%SZ}"
        for filename, (digest, size) in records.items():
            by_hash = relative.parent / "by-hash" / "SHA256" / digest
            archive_path = relative.with_name(filename)
            # The locked InRelease still determines the accepted index bytes.
            for url in (f"{snapshot}/{archive_path}", f"{snapshot}/{by_hash}",
                        f"{mirror}/{by_hash}", f"{nearby_snapshot}/{archive_path}"):
                result = subprocess.run([
                    "curl", "--fail", "--silent", "--location", "--proto", "=https",
                    "--cacert", str(ca_bundle), "--connect-timeout", "8", "--max-time", "40",
                    "--max-filesize", str(size), "--output", str(download), url,
                ], check=False)
                if result.returncode == 0 and matches(download, digest, size):
                    cached = cache / digest
                    download.replace(cached)
                    copy_readable(cached, target.with_name(filename))
                    return
    raise ValueError(f"locked Ubuntu package index unavailable: {target}")


def stage(lock, architecture, cache, output, ca_bundle):
    tasks = []
    for repository in json.loads(lock.read_text(encoding="utf-8"))["package_repositories"]:
        suite = repository["id"]
        metadata = repository["metadata"][architecture]
        digest = metadata["sha256"]
        if not re.fullmatch("[0-9a-f]{64}", digest) or not re.fullmatch("[a-z0-9-]+", suite):
            raise ValueError("invalid Ubuntu repository ID or digest")
        url = re.fullmatch(
            r"(https://snapshot\.ubuntu\.com/ubuntu/[0-9]{8}T[0-9]{6}Z)/dists/([^/]+)/InRelease",
            metadata["url"],
        )
        if url is None or url[2] != suite:
            raise ValueError(f"invalid snapshot URL for {suite}")
        release = cache / digest
        if not matches(release, digest):
            raise ValueError(f"corrupt cached Ubuntu InRelease for {suite}")
        records = index_records(release)
        suite_directory = output / "dists" / suite
        suite_directory.mkdir(mode=0o755, parents=True)
        copy_readable(release, suite_directory / "InRelease")
        for component in COMPONENTS:
            index = f"{component}/binary-{architecture}/Packages"
            variants = {f"Packages{suffix}": records[index + suffix]
                        for suffix in SUFFIXES if index + suffix in records}
            if "Packages" not in variants:
                raise ValueError(f"missing signed index for {suite}/{index}")
            tasks.append((cache, output, PurePosixPath("dists", suite, index), variants, url[1],
                          MIRRORS[architecture], ca_bundle))
    with ThreadPoolExecutor(max_workers=4) as pool:
        pending = [pool.submit(fetch_index, *arguments) for arguments in tasks]
        for task in pending:
            task.result()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("lock", type=Path)
    parser.add_argument("architecture", choices=MIRRORS)
    parser.add_argument("cache", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("ca_bundle", type=Path)
    options = parser.parse_args()
    # APT reads the staged public files as its unprivileged download user.
    os.umask(0o022)
    try:
        stage(options.lock, options.architecture, options.cache, options.output, options.ca_bundle)
    except (OSError, ValueError) as exc:
        parser.exit(1, f"error: {exc}\n")


if __name__ == "__main__":
    main()
