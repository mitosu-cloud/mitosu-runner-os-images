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
apt install --assume-yes --no-install-recommends "$@"
