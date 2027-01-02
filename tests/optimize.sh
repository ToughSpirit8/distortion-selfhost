#!/usr/bin/env bash
# Run in a disposable Linux container with Bash/coreutils; no host tuning occurs.
set -Eeuo pipefail
[[ -f /.dockerenv && ${VPS_OPTIMIZE_TEST_CONTAINER:-} == 1 ]] || { echo 'disposable Docker test container required' >&2; exit 1; }
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# Load definitions without running the install entry point.
# shellcheck disable=SC1090
source <(sed '$d' "$repo/install.sh")
printf '%s  %s\n' "$OPTIMIZER_SHA256" "$repo/vps-optimize.sh" | sha256sum --check --status
bash -n "$repo/install.sh" "$repo/vps-optimize.sh"
bash "$repo/install.sh" --help >/dev/null 2>&1
bash "$repo/install.sh" optimize --help | grep -q -- '--keep-kdump'
bash "$repo/vps-optimize.sh" --help | grep -q -- '--dry-run'
echo 'PASS: published artifact checksum, script syntax and help entry points'

mkdir "$work/bin" "$work/tmp"
export PATH="$work/bin:$PATH" TMPDIR="$work/tmp"
export TEST_OPTIMIZER="$work/optimizer.sh" TEST_ARGS="$work/args" TEST_CURL_LOG="$work/curl-log"
cat > "$TEST_OPTIMIZER" <<'OPTIMIZER'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$TEST_ARGS"
exit "${TEST_OPTIMIZER_EXIT:-0}"
OPTIMIZER
cat > "$work/bin/curl" <<'CURL'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$TEST_CURL_LOG"
if [[ ${TEST_DOWNLOAD_FAIL:-0} == 1 ]]; then exit 22; fi
while (($#)); do
  if [[ $1 == -o ]]; then cp "$TEST_OPTIMIZER" "$2"; exit; fi
  shift
done
exit 1
CURL
chmod +x "$work/bin/curl"
OPTIMIZER_SHA256=$(sha256sum "$TEST_OPTIMIZER" | cut -d' ' -f1)
# This goes through main's optimize dispatch, with no TTY, Docker or app settings.
# shellcheck disable=SC2034 # main reads it
SCRIPT_FILE="$repo/install.sh"
main optimize --dry-run --timezone UTC
printf '%s\n' --dry-run --timezone UTC > "$work/expected"
cmp "$work/expected" "$TEST_ARGS"
[[ -z $(find "$TMPDIR" -mindepth 1 -print -quit) ]]
echo 'PASS: arguments are forwarded and downloaded temporary files are removed'

rm "$TEST_ARGS"
OPTIMIZER_SHA256=$(printf '0%.0s' {1..64})
if (cmd_optimize --apply >/dev/null 2>&1); then echo 'checksum mismatch accepted'; exit 1; fi
[[ ! -e $TEST_ARGS ]]
[[ -z $(find "$TMPDIR" -mindepth 1 -print -quit) ]]
echo 'PASS: checksum mismatch prevents execution and cleans up'

export TEST_DOWNLOAD_FAIL=1
if (cmd_optimize --apply >/dev/null 2>&1); then echo 'failed download accepted'; exit 1; fi
[[ ! -e $TEST_ARGS ]]
[[ -z $(find "$TMPDIR" -mindepth 1 -print -quit) ]]
unset TEST_DOWNLOAD_FAIL
echo 'PASS: failed download prevents execution and cleans up'

OPTIMIZER_SHA256=$(sha256sum "$TEST_OPTIMIZER" | cut -d' ' -f1)
export TEST_OPTIMIZER_EXIT=23
if (cmd_optimize --apply >/dev/null 2>&1); then echo 'failed optimizer accepted'; exit 1
else [[ $? == 23 ]]; fi
[[ -z $(find "$TMPDIR" -mindepth 1 -print -quit) ]]
echo 'PASS: optimizer failure status is preserved'

# The normal application installer also persists higher receive limits instead
# of lowering them to its floor or dropping a currently higher maximum on rerun.
mkdir -p /etc/sysctl.d /etc/systemd/journald.conf.d
sysctl() {
  if [[ ${1:-} == -n ]]; then
    case $2 in
      net.core.rmem_default) echo "${TEST_RECEIVE_DEFAULT:-8388608}" ;;
      net.core.rmem_max) echo "${TEST_RECEIVE_MAX:-16777216}" ;;
      *) return 1 ;;
    esac
  fi
}
systemctl() { :; }
host_tuning >/dev/null 2>&1
grep -q '^net.core.rmem_default = 8388608$' /etc/sysctl.d/99-zzz-distortion.conf
grep -q '^net.core.rmem_max = 16777216$' /etc/sysctl.d/99-zzz-distortion.conf
TEST_RECEIVE_DEFAULT=212992 TEST_RECEIVE_MAX=212992 host_tuning >/dev/null 2>&1
grep -q '^net.core.rmem_default = 4194304$' /etc/sysctl.d/99-zzz-distortion.conf
grep -q '^net.core.rmem_max = 8388608$' /etc/sysctl.d/99-zzz-distortion.conf
echo 'PASS: normal installer persists the UDP floor and preserves larger receive buffers'
