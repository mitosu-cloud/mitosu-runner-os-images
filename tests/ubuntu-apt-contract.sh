#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
umask 077

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=scripts/lib/common.sh
source "$TEST_DIR/../scripts/lib/common.sh"

staging=$(make_private_temp_dir ubuntu-apt-contract)
trap 'rm -rf -- "$staging"' EXIT
mkdir "$staging/bin" "$staging/lists"
# Direct the real install script to private fixtures instead of system paths.
sed -e "s|/run/secrets/ubuntu_ca|$staging/ca.pem|g" \
    -e "s|/usr/share/mitosu/ubuntu-inrelease.sha256|$staging/InRelease.sha256|g" \
    -e "s|/var/lib/apt/lists|$staging/lists|g" \
    "$REPOSITORY_ROOT/images/ubuntu/install-locked-packages.sh" > "$staging/install.sh"
printf 'fixture authority\n' > "$staging/ca.pem"
printf 'verified metadata fixture\n' > "$staging/locked"
printf '%s  InRelease\n' "$(sha256_file "$staging/locked")" > "$staging/InRelease.sha256"

cat > "$staging/bin/apt-get" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
test "$2" = "Acquire::https::CAInfo=$APT_FIXTURE/ca.pem"
test "$4" = 'Acquire::https::Verify-Peer=true'
test "$6" = 'Acquire::https::Verify-Host=true'
test "${10}" = 'Dir::Etc::sourceparts=-'
test "${12}" = 'Acquire::Retries=4'
test "${14}" = 'Acquire::https::Timeout=45'
shift 14
case "$1" in
  -o)
    test "$2" = 'APT::Update::Error-Mode=any'
    test "$3" = update
    case "$APT_RESULT" in
      matching) cp "$APT_FIXTURE/locked" "$APT_FIXTURE/lists/InRelease" ;;
      changed) printf 'different metadata\n' > "$APT_FIXTURE/lists/InRelease" ;;
      missing) ;;
      failed) exit 100 ;;
    esac
    ;;
  install)
    test "$4" = example=1
    touch "$APT_FIXTURE/installed"
    ;;
  *) exit 1 ;;
esac
MOCK
chmod 0755 "$staging/bin/apt-get"
export APT_FIXTURE="$staging" PATH="$staging/bin:$PATH"

APT_RESULT=matching sh "$staging/install.sh" example=1 >/dev/null
test -f "$staging/installed"
rm "$staging/installed"
for status in changed missing failed; do
  if APT_RESULT=$status sh "$staging/install.sh" example=1 > "$staging/refused" 2>&1; then
    die "Ubuntu installer accepted $status APT metadata"
  fi
  test ! -e "$staging/installed" || die "Ubuntu install ran with $status metadata"
done
printf 'ok - Ubuntu install rejects missing or changed metadata and update errors\n'
