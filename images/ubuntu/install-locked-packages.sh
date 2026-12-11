#!/bin/sh
set -eu

ca_bundle=/run/secrets/ubuntu_ca
manifest=/usr/share/mitosu/ubuntu-inrelease.sha256
sources=/etc/apt/sources.list.d/ubuntu.sources
test -s "$ca_bundle"
test -s "$manifest"

snapshot=$(sed -n 's/^URIs: //p' "$sources")
if ! printf '%s\n' "$snapshot" | grep -Eq '^https://snapshot\.ubuntu\.com/ubuntu/[0-9]{8}T[0-9]{6}Z$'; then
  printf 'Invalid Ubuntu snapshot source\n' >&2
  exit 1
fi

staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
{
  sed 's|^URIs: .*|URIs: file:/run/ubuntu-archive|' "$sources"
  printf 'Targets: Packages\nBy-Hash: no\n'
} > "$staging/local.sources"

apt() {
  apt-get -o Acquire::https::CAInfo="$ca_bundle" -o Acquire::https::Verify-Peer=true \
    -o Acquire::https::Verify-Host=true \
    -o Dir::Etc::sourcelist="$staging/local.sources" -o Dir::Etc::sourceparts=- "$@"
}

rm -rf /var/lib/apt/lists/*
apt -o APT::Update::Error-Mode=any update
(
  cd /var/lib/apt/lists
  sha256sum --check --strict "$manifest"
)

apt -o Acquire::ForceHash=sha256 --print-uris install \
  --assume-yes --no-install-recommends "$@" > "$staging/plan"
awk '
  /^\047/ {
    if (NF != 4 || $1 !~ /^\047file:\/run\/ubuntu-archive\/pool\/[[:alnum:]%_+~.\/-]+\.deb\047$/ ||
        $2 !~ /^[[:alnum:]][[:alnum:]%_+~.:-]*\.deb$/ ||
        $3 !~ /^[0-9]+$/ || $4 !~ /^SHA256:[0-9a-f]+$/ || length($4) != 71) {
      exit 1
    }
    print substr($1, 2, length($1) - 2), $2, $4
  }
' "$staging/plan" > "$staging/downloads"

case $(dpkg --print-architecture) in
  amd64) package_mirror=https://archive.ubuntu.com/ubuntu ;;
  arm64) package_mirror=https://ports.ubuntu.com/ubuntu-ports ;;
  *) printf 'Unsupported Ubuntu package architecture\n' >&2; exit 1 ;;
esac

install -d -m 0700 -o _apt -g root /var/cache/apt/archives/partial
# shellcheck disable=SC2016
xargs -r -n 3 -P 4 sh -eu -c '
  ca=$1 mirror=$2 snapshot=$3 uri=$4 filename=$5 digest=$6
  relative=${uri#file:/run/ubuntu-archive/}
  target=/var/cache/apt/archives/partial/$filename

  download() {
    /usr/lib/apt/apt-helper -o Acquire::https::CAInfo="$ca" \
      -o Acquire::https::Verify-Peer=true -o Acquire::https::Verify-Host=true \
      -o Acquire::Retries="$1" -o Acquire::https::Timeout="$2" \
      download-file "$3" "$target" "$digest"
  }

  if ! download 0 15 "$snapshot/$relative"; then
    if ! download 0 15 "$mirror/$relative" &&
       ! download 0 15 "https://launchpad.net/ubuntu/+archive/primary/+files/${relative##*/}"; then
      download 4 45 "$snapshot/$relative"
    fi
  fi
  mv -- "$target" "/var/cache/apt/archives/$filename"
' sh "$ca_bundle" "$package_mirror" "$snapshot" < "$staging/downloads"
apt install --assume-yes --no-install-recommends --no-download "$@"
