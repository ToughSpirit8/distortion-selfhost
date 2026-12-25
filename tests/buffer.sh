#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2329,SC2030,SC2031 # settings and stand-ins the loaded script reads; one case runs in a subshell
# Buffered streaming: the verdict for each kind of server, the choices, and what is written for compose.
# Run in a disposable Linux container with Bash/coreutils; nothing is read from or written to the host:
#   docker run --rm -e VPS_OPTIMIZE_TEST_CONTAINER=1 -v "$PWD:/repo:ro" ubuntu:24.04 bash /repo/tests/buffer.sh
set -Eeuo pipefail
[[ -f /.dockerenv && ${VPS_OPTIMIZE_TEST_CONTAINER:-} == 1 ]] || { echo 'disposable Docker test container required' >&2; exit 1; }
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# Load definitions without running the install entry point.
# shellcheck disable=SC1090
source <(sed '$d' "$repo/install.sh")

DS_DIR="$work/ds"
mkdir -p "$DS_DIR/state" "$DS_DIR/$BUFFER_DIR_NAME"
GIB=1048576 # in kB, the unit the checks read

# The server the checks see. Each case changes what it is about.
server() {
  T_TOTAL=$((8 * GIB)) T_AVAIL=$((6 * GIB)) T_SWAP=0 T_LIMIT="" T_VIRT=kvm T_FS=ext4 T_SRC=/dev/vda1 T_MMC=0
  T_FREE=$((100 * GIB)) T_PROBE=180 T_CGROUP2=1 T_MEMORY=1 T_BUSY=0
  DISTORTION_BUFFER=off DISTORTION_BUFFER_MB="" DISTORTION_BUFFER_STREAMS=1 DISTORTION_BUFFER_KBPS=20000
  DISTORTION_BUFFER_WINDOW="" DISTORTION_TLS=caddy PIN_BUFFER=""
  ASSUME_YES=1
  unset BUFFER BUFFER_MB BUFFER_STREAMS BUFFER_KBPS BUFFER_WINDOW
  rm -f "$work/probed"
}
mem_kb() {
  case $1 in
    MemTotal) printf '%s' "$T_TOTAL" ;;
    MemAvailable) printf '%s' "$T_AVAIL" ;;
    SwapTotal) printf '%s' "$T_SWAP" ;;
  esac
}
cgroup_mem_max() { printf '%s' "$T_LIMIT"; }
cgroup_v2() { [[ $T_CGROUP2 == 1 ]]; }
memory_controller() { [[ $T_MEMORY == 1 ]]; }
virt_kind() { printf '%s' "$T_VIRT"; }
cpu_count() { printf '2'; }
dir_fs() { printf '%s' "$T_FS"; }
dir_source() { printf '%s' "$T_SRC"; }
dir_free_kb() { printf '%s' "$T_FREE"; }
source_is_mmc() { [[ $T_MMC == 1 ]]; }
source_rotational() { printf '0'; }
write_probe() { : >"$work/probed"; printf '%s' "$T_PROBE"; }
livekit_busy() { [[ $T_BUSY == 1 ]]; }
detect_provider() { PROVIDER=aws; }
swarm_listens() { return 0; }
fail() { echo "FAIL: $*" >&2; exit 1; }
# The questions are answered by their defaults and the BUFFER* variables, as under --yes; the talk goes nowhere.
check() { buffer_check "$@" 2>/dev/null; }
choose_buffer() { buffer_prompt "$@" 2>/dev/null; }

# ---- sizes
[[ $(buffer_mb_for 1 20000 60) == 165 && $(buffer_mb_for 1 20000 600) == 1646 && $(buffer_mb_for 2 8000 300) == 659 ]] ||
  fail "the MiB of a window"
[[ $(buffer_window_for 1646 1 20000) == 600 && $(buffer_window_for 165 1 20000) == 60 && $(buffer_window_for 99999 1 20000) == 600 ]] ||
  fail "the window of a budget"
[[ $(buffer_window_for 164 1 20000) == 59 ]] || fail "a budget one MiB short is under a minute"
echo 'PASS: a window costs cap x 1.15, and a budget gives back the window it was sized for'

# ---- disk
server
check 1 1
# Fresh install: 2 GiB + 4 GiB of chat files + 1 GiB of mirror + 0.5 GiB for a copy are kept; half of the rest.
[[ $BUF_DISK_MB == $(((100 * 1024 - 7680) / 2)) && -z $BUF_DISK_WHY && $BUF_PROBE == 180 ]] || fail "disk on a roomy server: $BUF_DISK_MB $BUF_DISK_WHY"
BUFFER=disk choose_buffer 1
[[ $BUF_MODE == disk && $BUF_WINDOW == 600 && $BUF_MB == 1646 && $BUF_STREAMS == 1 && $BUF_KBPS == 20000 ]] ||
  fail "the largest window is preselected: $BUF_MODE $BUF_WINDOW $BUF_MB"
server; T_FREE=$((9 * GIB))
check 1 1
[[ $BUF_DISK_MB == 768 ]] || fail "9 GiB free leave 768 MiB, got $BUF_DISK_MB"
BUFFER=disk choose_buffer 1
[[ $BUF_WINDOW == 120 && $BUF_MB == 330 ]] || fail "768 MiB hold 2 minutes, got $BUF_WINDOW s in $BUF_MB MiB"
BUFFER=disk BUFFER_STREAMS=2 BUFFER_KBPS=8000 choose_buffer 1
[[ $BUF_WINDOW == 300 && $BUF_MB == 659 && $BUF_STREAMS == 2 ]] || fail "two shares at 8 Mbit/s: $BUF_WINDOW s in $BUF_MB MiB"
BUFFER=disk BUFFER_WINDOW=60 choose_buffer 1
[[ $BUF_WINDOW == 60 && $BUF_MB == 165 ]] || fail "BUFFER_WINDOW picks the window"
BUFFER=disk BUFFER_MB=500 choose_buffer 1
[[ $BUF_MB == 500 && $BUF_WINDOW == 182 ]] || fail "BUFFER_MB gives the budget, the window follows: $BUF_WINDOW"
if (BUFFER=disk BUFFER_WINDOW=600 choose_buffer 1); then fail "a window that does not fit was taken"; fi
if (BUFFER=disk BUFFER_STREAMS=5 choose_buffer 1); then fail "more shares than fit were taken"; fi
if BUFFER=disk BUFFER_WINDOW=600 choose_buffer 0; then fail "the installer took a window that does not fit"; fi
echo 'PASS: disk mode gets half of the free space above the reserve, and the window is computed from it'

# ---- memory
server; T_MMC=1
check 1 1
[[ $BUF_DISK_MB == 0 && $BUF_RAM_MB == 1792 ]] || fail "fresh install, 8 GiB: a quarter of 7 GiB, got $BUF_RAM_MB"
BUFFER=ram choose_buffer 1
[[ $BUF_MODE == ram && $BUF_WINDOW == 600 ]] || fail "memory mode on 8 GiB: $BUF_MODE $BUF_WINDOW"
if (BUFFER=disk choose_buffer 1); then fail "disk was taken on an SD card"; fi
server; T_MMC=1; T_AVAIL=$((2 * GIB))
check 1 0
[[ $BUF_RAM_MB == 512 ]] || fail "running server: a quarter of what is available, got $BUF_RAM_MB"
choose_buffer 1
[[ $BUF_MODE == ram && $BUF_WINDOW == 120 ]] || fail "512 MiB of memory hold 2 minutes: $BUF_MODE $BUF_WINDOW"
server; T_MMC=1; T_TOTAL=$((16 * GIB)); T_LIMIT=$((3 * GIB))
check 1 1
[[ $BUF_RAM_MB == 512 ]] || fail "a container's own limit counts, not the host's memory: $BUF_RAM_MB"
server; T_MMC=1; T_AVAIL=$((GIB * 6 / 10))
check 1 0
[[ $BUF_RAM_MB == 0 && $BUF_RAM_WHY == *"leaving 512 MB"* ]] || fail "512 MB must stay free: $BUF_RAM_MB"
echo 'PASS: memory mode gets a quarter of the memory counted on (the total less 1 GiB when fresh), leaving 512 MB'

# ---- refusals
server; T_MMC=1; T_SRC=/dev/mmcblk0p2
check 1 1
[[ $BUF_DISK_MB == 0 && $BUF_DISK_WHY == *"SD card"* && ! -e $work/probed ]] || fail "SD card: $BUF_DISK_WHY"
echo 'PASS: refused on an SD card or eMMC, without the write test'

server; T_PROBE=12
check 1 1
[[ $BUF_DISK_MB == 0 && $BUF_DISK_WHY == *"12 MB/s"* && -e $work/probed ]] || fail "slow disk: $BUF_DISK_WHY"
server; T_BUSY=1
check 1 0
[[ $BUF_DISK_MB == 0 && $BUF_DISK_WHY == *"call is live"* && ! -e $work/probed ]] || fail "the write test ran during a call"
server
check 0 0
[[ $BUF_DISK_MB -gt 0 && ! -e $work/probed ]] || fail "the cheap check ran the write test"
echo 'PASS: refused under 20 MB/s; the write test never runs during a call or in the nightly check'

server; T_FS=nfs4
check 1 1
[[ $BUF_DISK_MB == 0 && $BUF_DISK_WHY == *nfs4* && ! -e $work/probed ]] || fail "network filesystem: $BUF_DISK_WHY"
server; T_FS=fuse.sshfs
check 1 1
[[ $BUF_DISK_MB == 0 ]] || fail "FUSE filesystem"
echo 'PASS: refused on a network or FUSE filesystem'

server; T_VIRT=lxc
check 1 1
[[ $BUF_RAM_MB == 0 && $BUF_RAM_WHY == *container* && $BUF_DISK_MB -gt 0 ]] || fail "LXC: $BUF_RAM_WHY / $BUF_DISK_MB"
server; T_VIRT=openvz
check 1 1
[[ $BUF_RAM_MB == 0 ]] || fail "OpenVZ"
echo 'PASS: memory mode is refused in an LXC or OpenVZ container; disk mode is not'

# A 10 GB disk: about 7 GiB are free once the system and Docker are on it.
server; T_FREE=$((7 * GIB)); T_TOTAL=$((2 * GIB))
check 1 1
[[ $BUF_DISK_MB == 0 && $BUF_DISK_WHY == *"one minute"* && ! -e $work/probed ]] || fail "small disk: $BUF_DISK_MB $BUF_DISK_WHY"
[[ $BUF_RAM_MB == 256 ]] || fail "2 GiB fresh: a quarter of 1 GiB, got $BUF_RAM_MB"
server; T_FREE=$((7 * GIB)); T_TOTAL=$((GIB * 3 / 2))
check 1 1
[[ $BUF_DISK_MB == 0 && $BUF_RAM_MB == 0 ]] || fail "a small server got a mode: $BUF_DISK_MB $BUF_RAM_MB"
if choose_buffer 0; then fail "the installer offered a server that fits neither mode"; fi
if (choose_buffer 1); then fail "'buffer on' went on with a server that fits neither mode"; fi
echo 'PASS: a small disk on a fresh install gets no disk mode; a server that fits neither is not supported'

server; T_MEMORY=0; T_SWAP=$((GIB / 10))
check 1 1
[[ $BUF_RAM_MB == 0 && $BUF_RAM_WHY == *"memory controller"* && $BUF_HINT == *cgroup_enable=memory* ]] || fail "memory controller off: $BUF_RAM_WHY"
server; T_MEMORY=0
check 1 1
[[ $BUF_RAM_MB -gt 0 ]] || fail "without swap the memory disk's own size bounds it"
server; T_CGROUP2=0
check 1 1
[[ $BUF_DISK_MB == 0 && $BUF_RAM_MB == 0 && $BUF_DISK_WHY == *"cgroup v1"* && ! -e $work/probed ]] || fail "cgroup v1"
echo 'PASS: memory mode is refused with the memory controller off and swap on; cgroup v1 gets neither mode'

# ---- unattended installs
server
buffer_offer 2>/dev/null
[[ $DISTORTION_BUFFER == off && ! -e $work/probed ]] || fail "--yes turned the feature on without BUFFER"
: >"$DS_DIR/.env"
BUFFER=disk BUFFER_WINDOW=300 buffer_offer 2>/dev/null
[[ $DISTORTION_BUFFER == disk && $DISTORTION_BUFFER_MB == 823 && $DISTORTION_BUFFER_WINDOW == 300 ]] || fail "BUFFER=disk under --yes"
[[ $(grep -cx 'DISTORTION_BUFFER=disk\|DISTORTION_BUFFER_MB=823' "$DS_DIR/.env") == 2 ]] || fail "the choice is not in .env"
out=$(buffer_costs disk 1646 1 20000 600 2>&1)
[[ $out == *"216 GB a day"* && $out == *"36 GB at 4 hours"* && $out == *"up to 9 GB per hour at 20 Mbit/s"* && $out == *"AWS"* && $out == *"at most 8 of one share"* ]] ||
  fail "what it takes: $out"
out=$(buffer_costs ram 330 1 8000 120 2>&1)
[[ $out == *"3.6 GB per hour at 8 Mbit/s"* && $out != *"GB a day"* ]] || fail "what memory mode takes: $out"
server; T_MMC=1; T_VIRT=lxc; : >"$DS_DIR/.env"
BUFFER=disk buffer_offer 2>/dev/null
[[ $DISTORTION_BUFFER == off ]] || fail "an install that cannot have the feature must go on without it"
echo 'PASS: under --yes the feature is off unless BUFFER asks, and a wish that does not fit never stops the install'

# ---- compose
GATEWAY_DOMAIN=gateway.example.org LIVEKIT_DOMAIN=livekit.example.org TURN_DOMAIN=turn.example.org
# A .env written before the feature existed has none of its keys: a fresh copy of the script reads it.
(
  # shellcheck disable=SC1090
  source <(sed '$d' "$repo/install.sh")
  DS_DIR="$work/ds"
  printf '%s\n' DISTORTION_TLS=caddy DISTORTION_AUTO_UPDATE=true GATEWAY_DOMAIN=gateway.example.org \
    LIVEKIT_DOMAIN=livekit.example.org TURN_DOMAIN=turn.example.org 'LIVEKIT_KEYS=APIabc: secret' \
    NODE_PUBLIC_IP=192.0.2.10 RTC_INTERFACE=eth0 >"$DS_DIR/.env"
  printf '%s\n' PIN_GATEWAY=docker.io/toughspirit/distortion-gateway@sha256:aa PIN_CADDY=docker.io/livekit/caddyl4@sha256:bb >"$DS_DIR/state/images.env"
  swarm_listens() { return 0; }
  load_env; load_pins
  render_compose
  [[ $(compose_profiles) == tls ]] || fail "an old .env: profiles $(compose_profiles)"
  if grep -q 'distortion-buffer\|BufferedShare' "$DS_DIR/compose.yml"; then fail "an old .env rendered the buffer"; fi
  grep -q 'networks: \[default, chat, keyholder\]$' "$DS_DIR/compose.yml" || fail "the gateway's networks changed without the buffer"
  [[ $(wanted_components | tr '\n' ' ') == "gateway chat-relay p2p livekit caddy " ]] || fail "an old .env wants the buffer"
)
echo 'PASS: an old .env without the new keys renders compose, with no unbound variable and no buffer'

# Turned on, but the image is not pinned: the part cannot run, so nothing points at it.
server
DISTORTION_BUFFER=disk DISTORTION_BUFFER_MB=1646
comp_wanted buffer || fail "the setting asks for the buffer"
if comp_enabled buffer; then fail "comp_enabled is true without a pin"; fi
[[ $(compose_profiles) == tls ]] || fail "the profile is on without a pin: $(compose_profiles)"
[[ $(required_components | tr '\n' ' ') == "gateway chat-relay p2p livekit caddy " ]] || fail "required: $(required_components | tr '\n' ' ')"
render_compose
grep -q 'container_name: distortion-buffer' "$DS_DIR/compose.yml" || fail "the buffer service is missing"
if grep -q BufferedShare "$DS_DIR/compose.yml"; then fail "the gateway is pointed at a buffer that cannot run"; fi
echo 'PASS: comp_enabled is false without a pin: no profile, and the gateway is not pointed at the buffer'

PIN_BUFFER=docker.io/toughspirit/distortion-buffer@sha256:cc
comp_enabled buffer || fail "comp_enabled with the setting and a pin"
[[ $(compose_profiles) == tls,buffer ]] || fail "profiles for tls + buffer: $(compose_profiles)"
[[ $(DISTORTION_TLS=external compose_profiles) == buffer ]] || fail "profiles for an own proxy + buffer"
[[ $(DISTORTION_BUFFER=off compose_profiles) == tls ]] || fail "profiles with the buffer off"
[[ $(DISTORTION_BUFFER=off DISTORTION_TLS=external DS_ALL_PROFILES=1 compose_profiles) == tls,buffer ]] || fail "uninstall takes both profiles down"
[[ $(required_components | tr '\n' ' ') == "gateway chat-relay p2p livekit caddy " ]] || fail "the buffer counts for the server's health"
[[ $(enabled_components | tr '\n' ' ') == *buffer* ]] || fail "the buffer is not listed as enabled"
echo 'PASS: the profile list is tls,buffer, and the buffer never counts for the server'"'"'s health'

render_compose
c="$DS_DIR/compose.yml"
grep -q '      BufferedShare__ServiceUrl: http://buffer:8097$' "$c" || fail "the gateway's ServiceUrl"
grep -q 'networks: \[default, chat, keyholder, buffer\]$' "$c" || fail "the gateway is not on the buffer's network"
grep -q 'depends_on: \[chat-relay\]$' "$c" || fail "the gateway must not wait for the buffer"
# shellcheck disable=SC2016 # compose reads that variable, not this script
for line in 'image: ${PIN_BUFFER:-none}' 'profiles: [buffer]' 'Buffer__Mode: disk' "Buffer__Bytes: \"$((1646 * 1048576))\"" \
  'Buffer__MaxStreams: "1"' 'Buffer__MaxKbps: "20000"' 'Buffer__MaxViewersPerShare: "8"' "- $DS_DIR/data/buffer:/data" \
  'read_only: true' 'cpu_shares: 256' 'mem_limit: 256m' 'memswap_limit: 256m' 'pids_limit: 64' 'networks: [buffer]' \
  'test: [CMD, /usr/local/bin/distortion-buffer, healthcheck]'; do
  grep -qF -- "    $line" "$c" || fail "disk mode compose lacks: $line"
done
service=$(sed -n '/^  buffer:$/,/^networks:$/p' "$c")
[[ $service == *container_name* && $service != *ports:* && $service != *tmpfs:* && $service != *depends_on* ]] ||
  fail "the buffer has a port, a tmpfs or a dependency in disk mode"
DISTORTION_BUFFER=ram DISTORTION_BUFFER_MB=330 DISTORTION_BUFFER_STREAMS=2 DISTORTION_BUFFER_KBPS=8000
render_compose
for line in 'Buffer__Mode: ram' "Buffer__Bytes: \"$((330 * 1048576))\"" 'Buffer__MaxStreams: "2"' 'Buffer__MinFreeBytes: "536870912"' \
  '  - /data:size=330m,uid=10001,gid=10001,mode=0700' 'mem_limit: 458m' 'memswap_limit: 458m'; do
  grep -qF -- "    $line" "$c" || fail "memory mode compose lacks: $line"
done
service=$(sed -n '/^  buffer:$/,/^networks:$/p' "$c")
[[ $service == *tmpfs:* && $service != *data/buffer* && $service != *ports:* ]] || fail "memory mode mounts the folder"
echo 'PASS: the compose service for disk and for memory, and the gateway joined to it only when it can run'

# ---- pins
printf '%s\n' PIN_GATEWAY=docker.io/toughspirit/distortion-gateway@sha256:aa >"$DS_DIR/state/images.env"
load_pins
[[ -z $PIN_BUFFER && -z $PIN_CADDY && $PIN_GATEWAY == *sha256:aa ]] || fail "a pin the file does not name survived load_pins"
if comp_enabled buffer; then fail "after the earlier pins came back, the profile is on without a pin"; fi
# Going back: a buffer turned on since keeps the image it ran, unless that image failed here.
declare -A ran=([buffer]=docker.io/toughspirit/distortion-buffer@sha256:cc)
docker() { :; }
keep_optional_pins ran 2>/dev/null
[[ $PIN_BUFFER == *sha256:cc && $(cat "$DS_DIR/state/images.env") == *PIN_BUFFER=docker.io/toughspirit/distortion-buffer@sha256:cc* ]] ||
  fail "the buffer lost its image in a rollback"
printf '%s\n' PIN_GATEWAY=docker.io/toughspirit/distortion-gateway@sha256:aa >"$DS_DIR/state/images.env"
printf '%s\n' docker.io/toughspirit/distortion-buffer@sha256:cc >"$DS_DIR/state/quarantine"
load_pins
keep_optional_pins ran 2>/dev/null
[[ -z $PIN_BUFFER ]] || fail "an image that failed here came back in a rollback"
[[ $(compose_profiles) == tls ]] || fail "the profile is on without a pin after a rollback"
rm -f "$DS_DIR/state/quarantine" "$DS_DIR/state/history.log"
echo 'PASS: a rollback cannot leave the profile on without a pin, and keeps a buffer that was turned on since'

# ---- the nightly check
server
DISTORTION_BUFFER=disk DISTORTION_BUFFER_MB=1646
before=$(cat "$DS_DIR/.env")
buffer_nightly
[[ ! -e $DS_DIR/state/history.log ]] || fail "the nightly check wrote about a budget that fits"
T_FREE=$((8 * GIB))
buffer_nightly; buffer_nightly
[[ $(grep -c 'no longer fits' "$DS_DIR/state/history.log") == 1 ]] || fail "the nightly check writes one line, once"
[[ $DISTORTION_BUFFER == disk && $DISTORTION_BUFFER_MB == 1646 && $(cat "$DS_DIR/.env") == "$before" && ! -e $work/probed ]] ||
  fail "the nightly check changed the setting or ran the write test"
T_FREE=$((100 * GIB))
buffer_nightly
T_FREE=$((8 * GIB))
buffer_nightly
[[ $(grep -c 'no longer fits' "$DS_DIR/state/history.log") == 2 ]] || fail "it writes again after the budget fitted in between"
echo 'PASS: the nightly check writes one history line when the budget no longer fits, and never changes the setting'

# ---- the command line
[[ $(bash "$repo/install.sh" --help 2>&1) == *"distortion buffer on|off|status"* ]] || fail "usage"
if out=$(bash "$repo/install.sh" buffer sideways 2>&1); then fail "an unknown buffer word was taken"; fi
[[ $out != *"Unknown option"* ]] || fail "the words after 'buffer' are not passed to it: $out"
echo 'PASS: usage names the command, and its words reach it'
