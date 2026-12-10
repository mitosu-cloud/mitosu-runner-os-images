#!/bin/sh
set -eu

ca_bundle=/run/secrets/ubuntu_ca
manifest=/usr/share/mitosu/ubuntu-inrelease.sha256
test -s "$ca_bundle"
test -s "$manifest"

apt() {
  apt-get -o Acquire::https::CAInfo="$ca_bundle" -o Acquire::https::Verify-Peer=true \
    -o Acquire::https::Verify-Host=true \
    -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/ubuntu.sources \
    -o Dir::Etc::sourceparts=- \
    -o Acquire::Retries=4 -o Acquire::https::Timeout=45 "$@"
}

rm -rf /var/lib/apt/lists/*
apt -o APT::Update::Error-Mode=any update
(
  cd /var/lib/apt/lists
  sha256sum --check --strict "$manifest"
)

staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
apt -o Acquire::ForceHash=sha256 --print-uris install \
  --assume-yes --no-install-recommends "$@" > "$staging/plan"
awk '
  /^\047/ {
    if (NF != 4 || $1 !~ /^\047https:\/\/snapshot\.ubuntu\.com\/ubuntu\/[0-9TZ]+\/pool\/[[:alnum:]%_+~.\/-]+\.deb\047$/ ||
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
xargs -r -n 3 -P 4 sh -eu -c '
  ca=$1 mirror=$2 uri=$3 filename=$4 digest=$5
  target=/var/cache/apt/archives/partial/$filename

  download() {
    /usr/lib/apt/apt-helper -o Acquire::https::CAInfo="$ca" \
      -o Acquire::https::Verify-Peer=true -o Acquire::https::Verify-Host=true \
      -o Acquire::Retries="$1" -o Acquire::https::Timeout="$2" \
      download-file "$3" "$target" "$digest"
  }

  if ! download 0 15 "$uri"; then
    relative=${uri#https://snapshot.ubuntu.com/ubuntu/}
    relative=${relative#*/}
    if ! download 0 15 "$mirror/$relative" &&
       ! download 0 15 "https://launchpad.net/ubuntu/+archive/primary/+files/${relative##*/}"; then
      download 4 45 "$uri"
    fi
  fi
  mv -- "$target" "/var/cache/apt/archives/$filename"
' sh "$ca_bundle" "$package_mirror" < "$staging/downloads"
apt install --assume-yes --no-install-recommends --no-download "$@"
