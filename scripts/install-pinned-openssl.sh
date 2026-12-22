#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
umask 077

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=scripts/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

(($# == 1)) || die 'usage: install-pinned-openssl.sh ABSOLUTE-DESTINATION'
[[ $1 == /* && $1 != */ ]] || die 'OpenSSL destination must be an absolute path'
parent=$(cd -- "$(dirname -- "$1")" && pwd -P)
name=${1##*/}
[[ $name != . && $name != .. ]] || die 'invalid OpenSSL destination'
destination=${parent%/}/$name
[[ ! -e $destination && ! -L $destination ]] || die 'OpenSSL destination already exists'

require_command curl
require_command make
require_command perl
require_command tar
readonly version=3.5.10
readonly expected_sha256=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
archive=openssl-$version.tar.gz
url="https://github.com/openssl/openssl/releases/download/openssl-$version/$archive"

staging=$(mktemp -d -- "$parent/.openssl-build.XXXXXXXX")
trap 'rm -rf -- "$staging"' EXIT
curl --fail --silent --show-error --location --max-redirs 3 \
  --proto '=https' --proto-redir '=https' --tlsv1.2 \
  --output "$staging/$archive" "$url"
[[ $(sha256_file "$staging/$archive") == "$expected_sha256" ]] || die 'OpenSSL archive checksum mismatch'
tar -xzf "$staging/$archive" -C "$staging" --no-same-owner
cd -- "$staging/openssl-$version"
./config no-shared no-tests --prefix="$destination" --openssldir="$destination/ssl"
make -j4 build_sw >/dev/null
make install_sw DESTDIR="$staging/install" >/dev/null

installation="$staging/install$destination"
install -d -m 0700 -- "$installation/ssl"
install -m 0644 -- apps/openssl.cnf "$installation/ssl/openssl.cnf"
tool="$installation/bin/openssl"
export OPENSSL_CONF="$installation/ssl/openssl.cnf"
installed_version=$("$tool" version)
[[ $installed_version == "OpenSSL $version "* ]] || die 'OpenSSL did not report the pinned version'

printf '%s\n' 'Runtime release OpenSSL check' > "$staging/message"
"$tool" genpkey -algorithm ML-DSA-87 -out "$staging/private.pem"
"$tool" pkey -in "$staging/private.pem" -pubout -out "$staging/public.pem"
"$tool" pkeyutl -sign -rawin -inkey "$staging/private.pem" \
  -in "$staging/message" -out "$staging/signature"
"$tool" pkeyutl -verify -rawin -pubin -inkey "$staging/public.pem" \
  -in "$staging/message" -sigfile "$staging/signature"

mv -T -n -- "$installation" "$destination"
[[ ! -e $installation ]] || die 'OpenSSL destination already exists'
printf '%s\n' "$installed_version"
