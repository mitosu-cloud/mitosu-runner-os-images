#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
umask 077

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPOSITORY_ROOT=$(cd -- "$TEST_DIR/.." && pwd -P)
# shellcheck source=scripts/lib/common.sh
source "$REPOSITORY_ROOT/scripts/lib/common.sh"
staging=$(make_private_temp_dir compressed-runtime-pack)
trap 'rm -rf -- "$staging"' EXIT
printf '[]\n' >"$staging/images.json"
printf '#!/bin/sh\nexit 0\n' >"$staging/host"
python3 - "$staging/rootfs" <<'PY'
from pathlib import Path
import sys
Path(sys.argv[1]).write_bytes(b'guest filesystem fixture' * 170000 + bytes(1024 * 1024))
PY
pack="$staging/pack"
"$REPOSITORY_ROOT/scripts/assemble-runtime-pack.sh" \
  --output "$pack" --pack-id compressed-fixture --target-os linux --target-arch x86_64 \
  --oci-images "$staging/images.json" --compression zstd \
  --artifact runner_vm_host "$staging/host" bin/mitosu-libkrun-host true \
  --artifact runner_rootfs "$staging/rootfs" images/root.ext4 false >/dev/null
[[ ! -e $pack/images/root.ext4 && -f $pack/runner_rootfs.zst ]] || die 'source pack retained an expanded disk'
[[ $(jq -r .schema_version "$pack/manifest.json") == 4 ]] || die 'compressed pack is not schema 4'
"$REPOSITORY_ROOT/scripts/verify-runtime-pack-candidate.sh" --pack-dir "$pack" >/dev/null
printf 'ok - compressed source inventory verifies expanded bytes and executable intent\n'

for variant in corrupt truncated concatenated oversized expanded-hash expanded-sha512 transport-sha512 \
    missing-expanded-sha512 missing-transport-sha512 transport-path old-schema; do
  copy="$staging/$variant"
  cp -a -- "$pack" "$copy"
  python3 - "$copy" "$variant" <<'PY'
import hashlib
import json
from pathlib import Path
import sys
root = Path(sys.argv[1]); variant = sys.argv[2]
manifest = json.loads((root / 'manifest.json').read_text()); item = manifest['artifacts'][1]
payload = root / item['transport']['path']
if variant in ('corrupt', 'truncated', 'concatenated'):
    data = payload.read_bytes()
    if variant == 'corrupt': data = bytes([data[0] ^ 255]) + data[1:]
    elif variant == 'truncated': data = data[:-1]
    else: data += data
    payload.chmod(0o600); payload.write_bytes(data); payload.chmod(0o444)
    # Authenticate the bad transport so validation must actually decode it.
    item['transport']['size'] = len(data)
    item['transport']['sha256'] = hashlib.sha256(data).hexdigest()
    item['transport']['sha512'] = hashlib.sha512(data).hexdigest()
elif variant == 'oversized': item['size'] -= 1
elif variant == 'expanded-hash': item['sha256'] = '0' * 64
elif variant == 'expanded-sha512': item['sha512'] = '0' * 128
elif variant == 'transport-sha512': item['transport']['sha512'] = '0' * 128
elif variant == 'missing-expanded-sha512': del item['sha512']
elif variant == 'missing-transport-sha512': del item['transport']['sha512']
elif variant == 'transport-path': item['transport']['path'] = 'manifest.json'
else: manifest['schema_version'] = 1
path = root / 'manifest.json'; path.chmod(0o600); path.write_text(json.dumps(manifest)); path.chmod(0o444)
PY
  if "$REPOSITORY_ROOT/scripts/verify-runtime-pack-candidate.sh" --pack-dir "$copy" \
      >"$staging/$variant.stdout" 2>"$staging/$variant.stderr"; then
    die "compressed verifier accepted $variant"
  fi
  case "$variant" in
    expanded-sha512|transport-sha512)
      [[ $(<"$staging/$variant.stderr") == *'SHA-512 mismatch'* ]] ||
        die "compressed verifier rejected $variant for a different reason"
      ;;
  esac
  printf 'ok - compressed verifier rejects %s\n' "$variant"
done

COPYFILE_DISABLE=1 tar -C "$staging" -czf "$staging/candidate.tar.gz" pack
"$REPOSITORY_ROOT/scripts/extract-runtime-pack-candidate.py" "$staging/candidate.tar.gz" "$staging/extracted"
"$REPOSITORY_ROOT/scripts/verify-runtime-pack-candidate.sh" --pack-dir "$staging/extracted/pack" >/dev/null
export MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY="$staging/pq.der"
openssl genpkey -algorithm ML-DSA-87 -out "$staging/pq.pem"
openssl pkey -in "$staging/pq.pem" -pubout -outform DER -out "$MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY"
openssl genpkey -algorithm ED25519 -out "$staging/key.pem" 2>/dev/null
openssl pkey -in "$staging/key.pem" -pubout -outform DER -out "$staging/ed.der"
MITOSU_RUNTIME_PACK_ED25519_PUBLIC_KEY_HEX=$(tail -c 32 "$staging/ed.der" | od -An -v -tx1 | tr -d '[:space:]')
export MITOSU_RUNTIME_PACK_ED25519_PUBLIC_KEY_HEX
"$REPOSITORY_ROOT/scripts/sign-runtime-pack.sh" --pack-dir "$pack" --private-key "$staging/key.pem" --ml-dsa-87-private-key "$staging/pq.pem" \
  --source https://github.com/mitosu-cloud/mitosu-runner-os-images/releases/download/runtime-pack-compressed-fixture/ >/dev/null
"$REPOSITORY_ROOT/scripts/verify-runtime-pack.sh" --pack-dir "$pack" >/dev/null
printf 'ok - compressed candidate survives archive extraction and signed GitHub handoff\n'

mkdir "$staging/trace"
RUNTIME_PACK_ZSTD=$(command -v zstd)
export RUNTIME_PACK_ZSTD
export RUNTIME_PACK_TRACE="$staging/zstd-runs"
cat >"$staging/trace/zstd" <<'ZSTD'
#!/bin/sh
printf '%s\n' checked >>"$RUNTIME_PACK_TRACE"
exec "$RUNTIME_PACK_ZSTD" "$@"
ZSTD
chmod 0700 "$staging/trace/zstd"
for role in ed25519 ml-dsa-87; do
  copy="$staging/invalid-$role"
  cp -a -- "$pack" "$copy"
  if [[ $role == ed25519 ]]; then
    signature="$copy/manifest.sig"
    diagnostic='manifest Ed25519 signature is invalid'
    chmod u+w "$signature"
    printf '%0128d\n' 0 >"$signature"
  else
    signature="$copy/manifest.ml-dsa-87.sig"
    diagnostic='manifest ML-DSA-87 signature is invalid'
    chmod u+w "$signature"
    dd if=/dev/zero of="$signature" bs=4627 count=1 2>/dev/null
  fi
  if PATH="$staging/trace:$PATH" "$REPOSITORY_ROOT/scripts/verify-runtime-pack.sh" --pack-dir "$copy" \
      >"$staging/invalid-$role.log" 2>&1; then
    die 'signed verifier accepted an unapproved signature'
  fi
  grep -Fq "$diagnostic" "$staging/invalid-$role.log" || die 'signed verifier failed before checking the signature'
  [[ ! -e $RUNTIME_PACK_TRACE ]] || die 'signed verifier ran zstd before verifying both signatures'
done
PATH="$staging/trace:$PATH" "$REPOSITORY_ROOT/scripts/verify-runtime-pack.sh" --pack-dir "$pack" >/dev/null
[[ -s $RUNTIME_PACK_TRACE ]] || die 'signed verifier skipped payload checks'
printf 'ok - signed verification gates decompression on both manifest signatures\n'

python3 - "$REPOSITORY_ROOT" <<'PY'
import importlib.util
from io import BytesIO
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from unittest.mock import patch
from urllib.error import HTTPError
from urllib.request import Request
spec = importlib.util.spec_from_file_location('release_fetch', Path(sys.argv[1]) / 'scripts/fetch-runtime-pack-release.py')
module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
assert module.release_base_valid('https://github.com/mitosu-cloud/mitosu-runner-os-images/releases/download/runtime-pack-fixture/')
for url in ['https://github.com/o/r/releases/latest/', 'https://github.com/o/r/releases/download/latest/', 'https://github.com/o/r/releases/download/a%2Fb/', 'https://github.com.evil.example/o/r/releases/download/tag/']:
    assert not module.release_base_valid(url), url
assert module.redirect_allowed('https://release-assets.githubusercontent.com/file?fixture=1')
for url in ['http://objects.githubusercontent.com/file', 'https://objects.githubusercontent.com.evil.example/file', 'https://github.com/login', 'https://objects.githubusercontent.com:444/file', 'https://user@objects.githubusercontent.com/file']:
    assert not module.redirect_allowed(url), url
handler = module.GitHubAssetRedirects()
request = Request('https://github.com/o/r/releases/download/tag/file')
for _ in range(3): handler.redirect_request(request, None, 302, '', {}, 'https://objects.githubusercontent.com/file')
try: handler.redirect_request(request, None, 302, '', {}, 'https://objects.githubusercontent.com/file')
except HTTPError: pass
else: raise AssertionError('redirect loop was not bounded')

with TemporaryDirectory() as directory:
    expected = b'a' * (128 * 1024) + b'last block'
    (Path(directory) / 'fixture.bin').write_bytes(expected)
    arguments = ['fetch-runtime-pack-release.py', '--expected-pack', directory, '--base-url',
                 'https://github.com/o/r/releases/download/tag/']
    for body, diagnostic in (
        (expected, None),
        (expected[:-1] + b'X', 'asset changed'),
        (expected[:-1], 'asset ended early'),
        (expected + b'X', 'asset changed'),
    ):
        response = BytesIO(body)
        response.status = 200
        with (patch.object(sys, 'argv', arguments), patch.object(module, 'build_opener') as opener,
              patch('hashlib.sha256', side_effect=AssertionError('public readback used SHA-256'))):
            opener.return_value.open.return_value = response
            try:
                module.main()
            except SystemExit as error:
                assert diagnostic is not None and diagnostic in str(error), error
            else:
                assert diagnostic is None, diagnostic
PY
printf 'ok - public delivery rejects redirect escapes, mutable aliases and redirect loops\n'
printf 'ok - public delivery compares exact bytes through the final chunk\n'
