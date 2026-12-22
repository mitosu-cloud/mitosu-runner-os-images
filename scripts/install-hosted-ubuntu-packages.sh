#!/usr/bin/env bash
set -euo pipefail

if (( $# == 0 )); then
  printf 'usage: install-hosted-ubuntu-packages.sh PACKAGE...\n' >&2
  exit 2
fi

# Use the self-hosted Ubuntu 24.04 image's signed distribution sources.
sources=(
  -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/ubuntu.sources
  -o Dir::Etc::sourceparts=-
)
sudo apt-get "${sources[@]}" update
sudo apt-get "${sources[@]}" install --yes "$@"
