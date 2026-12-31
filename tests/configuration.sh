#!/usr/bin/env bash
# shellcheck disable=SC2034 # settings the loaded script reads
# The configuration the script writes: LiveKit's and Caddy's files and their sums in compose.yml, by which a part is
# started again when its file is another one and left alone when it is not.
# Run in a disposable Linux container with Bash/coreutils; nothing is read from or written to the host:
#   docker run --rm -e VPS_OPTIMIZE_TEST_CONTAINER=1 -v "$PWD:/repo:ro" ubuntu:24.04 bash /repo/tests/configuration.sh
set -Eeuo pipefail
[[ -f /.dockerenv && ${VPS_OPTIMIZE_TEST_CONTAINER:-} == 1 ]] || { echo 'disposable Docker test container required' >&2; exit 1; }
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# Load definitions without running the install entry point.
# shellcheck disable=SC1090
source <(sed '$d' "$repo/install.sh")

fail() { echo "FAIL: $*" >&2; exit 1; }
DS_DIR="$work/ds"
mkdir -p "$DS_DIR/state"
GATEWAY_DOMAIN=gateway.example.org LIVEKIT_DOMAIN=livekit.example.org TURN_DOMAIN=turn.example.org
DISTORTION_TLS=caddy NODE_PUBLIC_IP=192.0.2.10 RTC_INTERFACE=eth0 LIVEKIT_KEYS='APItest: not-a-secret'
compose="$DS_DIR/compose.yml"

# label livekit|caddy -> the sum its service has in compose.yml
label() { sed -n "/^  $1:\$/,/^\$/s/^      distortion\.$1-yaml: \"\(.*\)\"\$/\1/p" "$compose"; }
sum() { sha256sum <"$DS_DIR/config/$1.yaml" | cut -d' ' -f1; }

# ---- the sums
render_all
for part in livekit caddy; do
  [[ $(label "$part") =~ ^[0-9a-f]{64}$ && $(label "$part") == "$(sum "$part")" ]] || fail "$part has the sum '$(label "$part")', its file $(sum "$part")"
done
cp -a "$DS_DIR" "$work/first"
render_all
diff -r "$work/first" "$DS_DIR" || fail "the same settings gave another configuration"
echo 'PASS: LiveKit and Caddy carry the sums of their files; writing the same settings again changes nothing'

NODE_PUBLIC_IP=192.0.2.11
render_all
[[ $(diff "$work/first/compose.yml" "$compose" | grep '^>') == ">       distortion.livekit-yaml: \"$(sum livekit)\"" ]] ||
  fail "another address changed this in compose.yml: $(diff "$work/first/compose.yml" "$compose")"
livekit=$(label livekit) caddy=$(label caddy)
ACME_EMAIL=owner@example.org
render_all
[[ $(label caddy) == "$(sum caddy)" && $(label caddy) != "$caddy" && $(label livekit) == "$livekit" ]] ||
  fail "a certificate address did not change Caddy's sum alone"
echo "PASS: another address changes LiveKit's sum and nothing else, another certificate address Caddy's"

DISTORTION_TLS=external
render_all
[[ ! -e $DS_DIR/config/caddy.yaml && -z $(label caddy) && $(label livekit) == "$livekit" ]] || fail "a server behind its own proxy"
echo 'PASS: behind the own proxy there is no file for Caddy, and LiveKit stays as it is'

# ---- a file that cannot be written in full (here: no file may grow) leaves the earlier one, whoever calls
DISTORTION_TLS=caddy
render_all
rm -rf "$work/first"; cp -a "$DS_DIR" "$work/first"
NODE_PUBLIC_IP=192.0.2.12 ACME_EMAIL=other@example.org
written=$(
  trap '' XFSZ
  ulimit -f 0
  for render in render_livekit render_caddy render_compose; do if "$render" 2>/dev/null; then echo "$render"; fi; done
)
[[ -z $written ]] || fail "counts as written, though no file can grow: ${written//$'\n'/, }"
diff -r "$work/first" "$DS_DIR" || fail "a file that could not be written in full replaced the earlier one"
rm "$DS_DIR/config/livekit.yaml"
if render_compose 2>/dev/null; then fail "compose.yml was written without a sum"; fi
cmp -s "$work/first/compose.yml" "$compose" || fail "compose.yml was replaced without a sum"
echo 'PASS: a file that cannot be written or read in full replaces nothing'
