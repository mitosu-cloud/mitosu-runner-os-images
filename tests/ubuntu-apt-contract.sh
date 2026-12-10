#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
umask 077

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=scripts/lib/common.sh
source "$TEST_DIR/../scripts/lib/common.sh"

staging=$(make_private_temp_dir ubuntu-apt-contract)
trap 'rm -rf -- "$staging"' EXIT
mkdir "$staging/bin" "$staging/lists" "$staging/archives"
# Direct the real install script to private fixtures instead of system paths.
sed -e "s|/run/secrets/ubuntu_ca|$staging/ca.pem|g" \
    -e "s|/usr/share/mitosu/ubuntu-inrelease.sha256|$staging/InRelease.sha256|g" \
    -e "s|/etc/apt/sources.list.d/ubuntu.sources|$staging/ubuntu.sources|g" \
    -e "s|/var/lib/apt/lists|$staging/lists|g" \
    -e "s|/var/cache/apt/archives|$staging/archives|g" \
    -e "s|/usr/lib/apt/apt-helper|$staging/bin/apt-helper|g" \
    -e 's/install -d -m 0700 -o _apt -g root/mkdir -p/' \
    "$REPOSITORY_ROOT/images/ubuntu/install-locked-packages.sh" > "$staging/install.sh"
printf 'fixture authority\n' > "$staging/ca.pem"
printf 'verified metadata fixture\n' > "$staging/locked"
printf '%s  InRelease\n' "$(sha256_file "$staging/locked")" > "$staging/InRelease.sha256"
cat > "$staging/ubuntu.sources" <<'EOF'
Types: deb
URIs: https://snapshot.ubuntu.com/ubuntu/20260724T000000Z
Suites: resolute
Components: main universe restricted multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
EOF

cat > "$staging/bin/apt-get" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
test "$2" = "Acquire::https::CAInfo=$APT_FIXTURE/ca.pem"
test "$4" = 'Acquire::https::Verify-Peer=true'
test "$6" = 'Acquire::https::Verify-Host=true'
test "${10}" = 'Dir::Etc::sourceparts=-'
local_sources=${8#Dir::Etc::sourcelist=}
grep -Fxq 'URIs: file:/run/ubuntu-archive' "$local_sources"
grep -Fxq 'Targets: Packages' "$local_sources"
grep -Fxq 'By-Hash: no' "$local_sources"
grep -Fxq 'Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg' "$local_sources"
shift 10
case "$1" in
  -o)
    if [[ "$2" == 'Acquire::ForceHash=sha256' ]]; then
      test "$3" = --print-uris
      test "$4" = install
      test "$7" = example=1
      if [[ "$APT_RESULT" == unsafe-plan ]]; then
        name=../example.deb
      else
        name=example.deb
      fi
      printf "'%s' %s 23 SHA256:%s\n" \
        file:/run/ubuntu-archive/pool/main/e/example/example.deb \
        "$name" "$(sha256sum "$APT_FIXTURE/locked" | awk '{print $1}')"
      exit 0
    fi
    test "$2" = 'APT::Update::Error-Mode=any'
    test "$3" = update
    case "$APT_RESULT" in
      matching|mirror|launchpad|unsafe-plan|bad-package) cp "$APT_FIXTURE/locked" "$APT_FIXTURE/lists/InRelease" ;;
      changed) printf 'different metadata\n' > "$APT_FIXTURE/lists/InRelease" ;;
      missing) ;;
      failed) exit 100 ;;
    esac
    ;;
  install)
    test "$4" = --no-download
    test "$5" = example=1
    cmp "$APT_FIXTURE/locked" "$APT_FIXTURE/archives/example.deb"
    touch "$APT_FIXTURE/installed"
    ;;
  *) exit 1 ;;
esac
MOCK
cat > "$staging/bin/apt-helper" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
test "$2" = "Acquire::https::CAInfo=$APT_FIXTURE/ca.pem"
test "$4" = 'Acquire::https::Verify-Peer=true'
test "$6" = 'Acquire::https::Verify-Host=true'
test "${11}" = download-file
test "${13}" = "$APT_FIXTURE/archives/partial/example.deb"
test "${14}" = "SHA256:$(sha256sum "$APT_FIXTURE/locked" | awk '{print $1}')"
test "$APT_RESULT" != bad-package
case "$APT_RESULT" in
  mirror)
    test "${12}" = https://archive.ubuntu.com/ubuntu/pool/main/e/example/example.deb
    touch "$APT_FIXTURE/mirror-used"
    ;;
  launchpad)
    test "${12}" = https://launchpad.net/ubuntu/+archive/primary/+files/example.deb
    touch "$APT_FIXTURE/launchpad-used"
    ;;
  matching)
    test "${12}" = https://snapshot.ubuntu.com/ubuntu/20260724T000000Z/pool/main/e/example/example.deb
    ;;
  *) exit 1 ;;
esac
cp "$APT_FIXTURE/locked" "${13}"
MOCK
cat > "$staging/bin/dpkg" <<'MOCK'
#!/bin/sh
test "$1" = --print-architecture
printf 'amd64\n'
MOCK
chmod 0755 "$staging/bin/apt-get" "$staging/bin/apt-helper" "$staging/bin/dpkg"
export APT_FIXTURE="$staging" PATH="$staging/bin:$PATH"

APT_RESULT=matching sh "$staging/install.sh" example=1 >/dev/null
test -f "$staging/installed"
rm "$staging/installed"
APT_RESULT=mirror sh "$staging/install.sh" example=1 >/dev/null
test -f "$staging/installed" && test -f "$staging/mirror-used"
rm "$staging/installed"
APT_RESULT=launchpad sh "$staging/install.sh" example=1 >/dev/null
test -f "$staging/installed" && test -f "$staging/launchpad-used"
rm "$staging/installed"
for status in changed missing failed unsafe-plan bad-package; do
  if APT_RESULT=$status sh "$staging/install.sh" example=1 > "$staging/refused" 2>&1; then
    die "Ubuntu installer accepted $status APT metadata"
  fi
  test ! -e "$staging/installed" || die "Ubuntu install ran with $status metadata"
done
printf 'ok - Ubuntu install rejects missing or changed metadata and update errors\n'
printf 'ok - Ubuntu install requires safe download paths and verified package hashes\n'
printf 'ok - Ubuntu package mirror fallback retains the SHA-256 from the snapshot\n'

mkdir "$staging/cache"
printf 'signed package index contents\n' > "$staging/index"
index_digest=$(sha256_file "$staging/index")
index_size=$(wc -c < "$staging/index" | tr -d ' ')
cp "$staging/index" "$staging/cache/$index_digest"
{
  printf 'Suite: resolute\nSHA256:\n'
  for component in main universe restricted multiverse; do
    printf ' %s %s %s/binary-arm64/Packages\n' "$index_digest" "$index_size" "$component"
  done
} > "$staging/release"
release_digest=$(sha256_file "$staging/release")
cp "$staging/release" "$staging/cache/$release_digest"
jq -n --arg release_digest "$release_digest" '{
  package_repositories: [{
    id: "resolute", metadata: {arm64: {
      url: "https://snapshot.ubuntu.com/ubuntu/20260724T000000Z/dists/resolute/InRelease",
      sha256: $release_digest
    }}
  }]
}' > "$staging/lock.json"
printf '#!/bin/sh\nexit 99\n' > "$staging/bin/curl"
chmod 0755 "$staging/bin/curl"
stage_indexes() {
  python3 "$REPOSITORY_ROOT/scripts/stage-ubuntu-indexes.py" "$staging/lock.json" arm64 \
    "$staging/cache" "$1" "$staging/ca.pem"
}
stage_indexes "$staging/mirror"
for component in main universe restricted multiverse; do
  cmp "$staging/index" "$staging/mirror/dists/resolute/$component/binary-arm64/Packages"
done
printf 'different index contents\n' > "$staging/cache/$index_digest"
if stage_indexes "$staging/untrusted" > "$staging/refused" 2>&1; then
  die 'staged Ubuntu indexes accepted a corrupt cache'
fi
grep -Fq 'corrupt cached Ubuntu package index' "$staging/refused"
printf 'ok - Ubuntu stages exact signed indexes from cache and rejects changed bytes\n'

rm "$staging/cache/$index_digest"
cat > "$staging/bin/curl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
while [[ "$1" != --output ]]; do shift; done
target=$2
case "$3" in
  https://snapshot.ubuntu.com/ubuntu/20260724T000000Z/dists/resolute/*/by-hash/SHA256/*)
    test "${3##*/}" = "$(sha256sum "$APT_FIXTURE/index" | awk '{print $1}')"
    cp "$APT_FIXTURE/index" "$target"
    ;;
  *)
    printf 'incorrect bytes\n' > "$target"
    ;;
esac
MOCK
chmod 0755 "$staging/bin/curl"
stage_indexes "$staging/fallback"
cmp "$staging/index" "$staging/cache/$index_digest"
cmp "$staging/index" "$staging/fallback/dists/resolute/main/binary-arm64/Packages"
printf 'ok - Ubuntu only caches index downloads matching the signed digest\n'
