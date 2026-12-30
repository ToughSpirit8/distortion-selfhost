#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2329 # settings and stand-ins the loaded script reads
# The part external-integrations on a server that an older script set up, where it was called gifs: its image, its pin,
# and the change of the container's name.
# Run in a disposable Linux container with Bash/coreutils; nothing is read from or written to the host:
#   docker run --rm -e VPS_OPTIMIZE_TEST_CONTAINER=1 -v "$PWD:/repo:ro" ubuntu:24.04 bash /repo/tests/integrations.sh
set -Eeuo pipefail
[[ -f /.dockerenv && ${VPS_OPTIMIZE_TEST_CONTAINER:-} == 1 ]] || { echo 'disposable Docker test container required' >&2; exit 1; }
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# shellcheck disable=SC1090
source <(sed '$d' "$repo/install.sh")
fail() { echo "FAIL: $*" >&2; exit 1; }

DS_DIR="$work/ds"
mkdir -p "$DS_DIR/state"
GATEWAY_DOMAIN=gateway.example.org LIVEKIT_DOMAIN=livekit.example.org TURN_DOMAIN=turn.example.org
NEW=docker.io/toughspirit/distortion-external-integrations OLD=docker.io/toughspirit/distortion-gifs
: >"$work/docker"
docker() { echo "$*" >>"$work/docker"; }

# ---- the image
[[ $(comp_ref external-integrations) == "$NEW:main" ]] || fail "a new server's image: $(comp_ref external-integrations)"
DISTORTION_IMAGE_GIFS=$OLD:main
[[ $(comp_ref external-integrations) == "$NEW:main" ]] || fail "the old .env line keeps the old image: $(comp_ref external-integrations)"
DISTORTION_IMAGE_GIFS=$OLD:develop
[[ $(comp_ref external-integrations) == "$NEW:develop" ]] || fail "the old .env line lost its tag"
DISTORTION_IMAGE_GIFS=registry.example.org/mine:1
[[ $(comp_ref external-integrations) == registry.example.org/mine:1 ]] || fail "an image of the owner's was replaced"
DISTORTION_IMAGE_EXTERNAL_INTEGRATIONS=$NEW:x
[[ $(comp_ref external-integrations) == "$NEW:x" ]] || fail "the new name does not win"
unset DISTORTION_IMAGE_GIFS DISTORTION_IMAGE_EXTERNAL_INTEGRATIONS
echo 'PASS: the image follows the new name, an older .env included; an image of the owner stays'

# ---- the pin
printf 'PIN_GATEWAY=g@sha256:1\nPIN_GIFS=%s@sha256:2\n' "$OLD" >"$DS_DIR/state/images.env"
load_pins
[[ $(comp_pin external-integrations) == "$OLD@sha256:2" ]] || fail "the older script's pin is not read"
comp_enabled external-integrations || fail "the part is off after the script changed"
declare -A pins=()
for c in "${COMPONENTS[@]}"; do pins[$c]=$(comp_pin "$c"); done
write_pins pins; load_pins
grep -qx "PIN_EXTERNAL_INTEGRATIONS=$OLD@sha256:2" "$DS_DIR/state/images.env" || fail "the pin is not written under the new name"
! grep -q PIN_GIFS "$DS_DIR/state/images.env" || fail "the old pin stays in the file"
pins[external-integrations]=""; write_pins pins; load_pins
if comp_enabled external-integrations; then fail "a part turned off comes back through the old pin"; fi
echo 'PASS: the pin of the older script is read, written under the new name, and gone when the part is off'

# ---- the container
printf 'PIN_GATEWAY=g@sha256:1\nPIN_GIFS=%s@sha256:2\n' "$OLD" >"$DS_DIR/state/images.env"; load_pins
printf 'services:\n  gifs:\n    container_name: distortion-gifs\n' >"$DS_DIR/compose.yml"
stop_writers
grep -q '^stop -t 30 distortion-gifs$' "$work/docker" || fail "the old container is not stopped"
grep -q '^rm -f distortion-gifs$' "$work/docker" || fail "the old container is not removed"
grep -q ' stop gateway .*external-integrations' "$work/docker" || fail "the writers are not stopped by the new name"
grep -qx '    container_name: distortion-external-integrations' "$DS_DIR/compose.yml" || fail "compose.yml is not written again"
grep -q 'Gifs__ServiceUrl: http://external-integrations:8098' "$DS_DIR/compose.yml" || fail "the gateway is not pointed at the part"
# shellcheck disable=SC2016 # compose's own variables
grep -qF 'image: ${PIN_EXTERNAL_INTEGRATIONS:-${PIN_GIFS:-none}}' "$DS_DIR/compose.yml" || fail "the image before the first update"
grep -q "$DS_DIR/data/gateway/gifs:/data" "$DS_DIR/compose.yml" || fail "the libraries' folder changed"
: >"$work/docker"; stop_writers
! grep -q distortion-gifs "$work/docker" || fail "a second run looks for the old container again"
echo 'PASS: the container by the old name goes once, before a copy of the data, and its folder stays'
cp "$DS_DIR/compose.yml" "${OUT:-$work}/compose.yml"
