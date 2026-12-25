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

# ---- what reads the disk, as it is (the cases below replace these with a server they describe)
eval "real_$(declare -f write_probe)"
eval "real_$(declare -f source_is_mmc)"
eval "real_$(declare -f dir_free_kb)"
mkdir -p "$work/probe/data/buffer" "$work/probe/data/.buffer-probe.left"
: >"$work/probe/data/.buffer-probe.left/data.killed"
# A name an earlier test could be led to: a link out of the buffer's folder, which its user owns.
echo keep >"$work/victim"
ln -s "$work/victim" "$work/probe/data/buffer/.write-test.$$"
chown 10001:10001 "$work/probe/data/buffer"
rate=$(BUFFER_PROBE_MB=2 real_write_probe "$work/probe/data/buffer") || fail_early=1
[[ -z ${fail_early:-} && $rate =~ ^[1-9][0-9]*$ ]] || { echo "FAIL: the write test gave '${rate:-}'" >&2; exit 1; }
[[ $(ls -A "$work/probe/data") == buffer ]] || { echo "FAIL: the write test left files, or did not clean an earlier test's: $(ls -A "$work/probe/data")" >&2; exit 1; }
[[ $(cat "$work/victim") == keep && -z $(find "$work/probe/data/buffer" -type f) ]] ||
  { echo "FAIL: the write test wrote in the buffer's own folder, or through a link" >&2; exit 1; }
# shellcheck disable=SC2016 # the script's own text
grep -q 'dd of="$file" .*oflag=nofollow' "$repo/install.sh" || { echo "FAIL: the write test's dd follows links" >&2; exit 1; }
echo 'PASS: the write test runs in a folder of its own beside the buffer, cleans up, and writes nothing in the folder the container owns'
[[ $(real_dir_free_kb "$work/not-there") == 0 ]] || { echo "FAIL: free space of a folder that cannot be read" >&2; exit 1; }
real_source_is_mmc '/dev/mmcblk0p2[/@]' || { echo "FAIL: a btrfs subvolume on an SD card was not seen" >&2; exit 1; }
if real_source_is_mmc '/dev/vda1[/mmcblk]'; then echo "FAIL: a subvolume's name was taken for the device" >&2; exit 1; fi
echo 'PASS: an unreadable folder has no free space and stops nothing; an SD card is seen under a btrfs subvolume'

# The server the checks see. Each case changes what it is about.
server() {
  T_TOTAL=$((8 * GIB)) T_AVAIL=$((6 * GIB)) T_SWAP=0 T_LIMIT="" T_VIRT=kvm T_FS=ext4 T_SRC=/dev/vda1 T_MMC=0
  T_FREE=$((100 * GIB)) T_PROBE=180 T_CGROUP2=1 T_MEMORY=1 T_BUSY=0
  T_PIN=1 T_HELD=0
  DISTORTION_BUFFER=off DISTORTION_BUFFER_MB="" DISTORTION_BUFFER_STREAMS=2 DISTORTION_BUFFER_KBPS=20000
  DISTORTION_TLS=caddy PIN_BUFFER=""
  ASSUME_YES=1 HAVE_TTY=0
  unset BUFFER BUFFER_MB BUFFER_STREAMS BUFFER_KBPS
  : >"$DS_DIR/.env"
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
buffer_held_kb() { printf '%s' "$T_HELD"; }
source_is_mmc() { [[ $T_MMC == 1 ]]; }
source_rotational() { printf '0'; }
write_probe() { : >"$work/probed"; printf '%s' "$T_PROBE"; }
livekit_busy() { [[ $T_BUSY == 1 ]]; }
detect_provider() { PROVIDER=aws; }
swarm_listens() { return 0; }
lock_or_die() { :; }
buffer_pin() { [[ $T_PIN == 1 ]] && printf 'docker.io/toughspirit/distortion-buffer@sha256:cc'; }
fail() { echo "FAIL: $*" >&2; exit 1; }
# The questions are answered by their defaults and the BUFFER* variables, as under --yes; the talk goes nowhere.
check() { buffer_check "$@" 2>/dev/null; }
choose_buffer() { buffer_prompt "$@" 2>"$work/said"; }
said() { grep -qF -- "$1" "$work/said"; }
# typed line…: the operator at a terminal, typing these lines (an empty one is Enter: the default)
typed() { ASSUME_YES=0 HAVE_TTY=1; printf '%s\n' "$@" >"$work/typed"; exec 3<"$work/typed"; }

# ---- sizes
[[ $(buffer_mb_for 1 20000 60) == 165 && $(buffer_mb_for 1 20000 600) == 1646 && $(buffer_mb_for 2 8000 300) == 659 ]] ||
  fail "the MiB of a window"
[[ $(buffer_window_for 1646 1 20000) == 600 && $(buffer_window_for 165 1 20000) == 60 && $(buffer_window_for 99999 1 20000) == 600 ]] ||
  fail "the window of a budget"
[[ $(buffer_window_for 164 1 20000) == 59 ]] || fail "a budget one MiB short is under a minute"
[[ $(buffer_fit 330 20000) == 2 && $(buffer_fit 329 20000) == 1 && $(buffer_fit 164 20000) == 0 && $(buffer_fit 999999 500) == 64 ]] ||
  fail "the shares a budget holds for a minute each"
[[ $(buffer_size 768 2 20000) == 659 && $(buffer_size 99999 2 20000) == 3291 ]] || fail "the size of the longest window that fits"
if buffer_size 329 2 20000 >/dev/null; then fail "a size was found for a budget under one minute"; fi
echo 'PASS: a window costs cap x 1.15, and a budget gives back the window and the shares it was sized for'

# ---- disk
server
check 1 1
# Fresh install: 2 GiB + 4 GiB of chat files + 1 GiB of mirror + 0.5 GiB for one next copy are kept; half of the rest.
[[ $BUF_DISK_MB == $(((100 * 1024 - 7680) / 2)) && -z $BUF_DISK_WHY && $BUF_PROBE == 180 ]] || fail "disk on a roomy server: $BUF_DISK_MB $BUF_DISK_WHY"
BUFFER=disk choose_buffer 1
[[ $BUF_MODE == disk && $BUF_MB == 3291 && $BUF_STREAMS == 2 && $BUF_KBPS == 20000 ]] ||
  fail "two shares and the longest window are the default: $BUF_MODE $BUF_STREAMS $BUF_MB"
said '2 shares at once, up to 20000 kbit/s each: viewers can go back 10 min in each. That takes 3.2 GiB of disk.' ||
  fail "how far back two shares go and the disk it takes: $(cat "$work/said")"
BUFFER=disk BUFFER_STREAMS=1 choose_buffer 1
[[ $BUF_MB == 1646 && $BUF_STREAMS == 1 ]] || fail "one share: $BUF_STREAMS $BUF_MB"
said '1 share at once, up to 20000 kbit/s each: viewers can go back 10 min. That takes 1.6 GiB of disk.' || fail "the line for one share"
server; T_FREE=$((9 * GIB))
check 1 1
[[ $BUF_DISK_MB == 768 ]] || fail "9 GiB free leave 768 MiB, got $BUF_DISK_MB"
BUFFER=disk choose_buffer 1
[[ $BUF_STREAMS == 2 && $BUF_MB == 659 ]] || fail "768 MiB hold 2 minutes of two shares, got $BUF_STREAMS in $BUF_MB MiB"
said 'viewers can go back 2 min in each. That takes 659 MiB of disk.' || fail "the line for 768 MiB"
BUFFER=disk BUFFER_STREAMS=2 BUFFER_KBPS=8000 choose_buffer 1
[[ $BUF_MB == 659 && $BUF_STREAMS == 2 && $BUF_KBPS == 8000 ]] || fail "two shares at 8 Mbit/s: $BUF_MB MiB"
said 'viewers can go back 5 min in each.' || fail "two shares at 8 Mbit/s go back 5 minutes"
BUFFER=disk BUFFER_STREAMS=4 choose_buffer 1
[[ $BUF_STREAMS == 4 && $BUF_MB == 659 ]] || fail "four shares get a minute each: $BUF_STREAMS $BUF_MB"
said 'viewers can go back 1 min in each.' || fail "four shares go back one minute"
BUFFER=disk BUFFER_MB=500 choose_buffer 1
[[ $BUF_MB == 500 && $BUF_STREAMS == 2 ]] || fail "BUFFER_MB gives the budget: $BUF_MB"
{ [[ $(grep -c 'viewers can go back 91 s in each. That takes 500 MiB of disk.' "$work/said") == 2 ]] && ! said '659 MiB of disk'; } ||
  fail "the offer and the last summary both follow BUFFER_MB: $(cat "$work/said")"
BUFFER=disk BUFFER_STREAMS=1 BUFFER_MB=760 choose_buffer 1
[[ $BUF_MB == 760 && $BUF_STREAMS == 1 ]] || fail "a budget between two windows is kept: $BUF_MB"
if (BUFFER=disk BUFFER_MB=300 choose_buffer 1); then fail "a budget under one minute of two shares was taken"; fi
if (BUFFER=disk BUFFER_MB=900 choose_buffer 1); then fail "a budget above what the server has was taken"; fi
if (BUFFER=disk BUFFER_MB=12x choose_buffer 1); then fail "BUFFER_MB=12x was taken"; fi
# More than ten minutes' worth is never used by the service: it is lowered to that, and said.
server
check 1 1
BUFFER=disk BUFFER_MB=9000 choose_buffer 1
[[ $BUF_MB == 3291 && $BUF_STREAMS == 2 ]] || fail "BUFFER_MB above ten minutes' worth: $BUF_MB"
[[ $(grep -c 'BUFFER_MB=9000 is more than the 10 minutes back viewers can go at most; the buffer gets 3.2 GiB.' "$work/said") == 1 ]] ||
  fail "the note for a budget above ten minutes' worth, once: $(cat "$work/said")"
server; T_FREE=$((9 * GIB))
check 1 1
if (BUFFER=disk BUFFER_STREAMS=5 choose_buffer 1); then fail "more shares than fit were taken"; fi
if BUFFER=disk BUFFER_STREAMS=5 choose_buffer 0; then fail "the installer took more shares than fit"; fi
if BUFFER=sideways choose_buffer 0; then fail "the installer took BUFFER=sideways"; fi
echo 'PASS: disk mode gets half of the free space above the reserve; two shares by default, and how far back they go is computed and said'

# ---- memory
server; T_MMC=1
check 1 1
[[ $BUF_DISK_MB == 0 && $BUF_RAM_MB == 1792 ]] || fail "fresh install, 8 GiB: a quarter of 7 GiB, got $BUF_RAM_MB"
BUFFER=ram choose_buffer 1
[[ $BUF_MODE == ram && $BUF_STREAMS == 2 && $BUF_MB == 1646 ]] || fail "memory mode on 8 GiB: $BUF_MODE $BUF_STREAMS $BUF_MB"
said '2 shares at once, up to 20000 kbit/s each: viewers can go back 5 min in each. That takes up to 1.7 GiB of memory.' ||
  fail "how far back two shares go and the memory it takes: $(cat "$work/said")"
if (BUFFER=disk choose_buffer 1); then fail "disk was taken on an SD card"; fi
server; T_MMC=1; T_AVAIL=$((2 * GIB))
check 1 0
[[ $BUF_RAM_MB == 512 ]] || fail "running server: a quarter of what is available, got $BUF_RAM_MB"
choose_buffer 1
[[ $BUF_MODE == ram && $BUF_STREAMS == 2 && $BUF_MB == 330 ]] || fail "512 MiB of memory hold a minute of two shares: $BUF_MODE $BUF_MB"
server; T_MMC=1; T_TOTAL=$((16 * GIB)); T_LIMIT=$((3 * GIB))
check 1 1
[[ $BUF_RAM_MB == 512 ]] || fail "a container's own limit counts, not the host's memory: $BUF_RAM_MB"
server; T_MMC=1; T_AVAIL=$((GIB * 6 / 10))
check 1 0
[[ $BUF_RAM_MB == 0 && $BUF_RAM_WHY == *"leaving 512 MiB"* ]] || fail "512 MB must stay free: $BUF_RAM_MB"
echo 'PASS: memory mode gets a quarter of the memory counted on (the total less 1 GiB when fresh), leaving 512 MiB'

# ---- two shares do not fit
# 2 GiB of memory and a small disk: 256 MiB in memory, which holds one minute of one share (165 MiB), not of two (330).
server; T_FREE=$((7 * GIB)); T_TOTAL=$((2 * GIB))
check 1 1
[[ $BUF_DISK_MB == 0 && $BUF_RAM_MB == 256 ]] || fail "2 GiB fresh: a quarter of 1 GiB, got $BUF_RAM_MB"
choose_buffer 0 || fail "a server that holds one share was not offered it"
[[ $BUF_MODE == ram && $BUF_STREAMS == 1 && $BUF_MB == 165 ]] || fail "the most that fits is one share: $BUF_STREAMS $BUF_MB"
said 'One minute of each of 2 shares at 20000 kbit/s takes 330 MiB; this server has 256 MiB of memory for the buffer, which holds 1 at once.' ||
  fail "why fewer than two are offered: $(cat "$work/said")"
said '1 share at once, up to 20000 kbit/s each: viewers can go back 1 min. That takes up to 293 MiB of memory.' || fail "the line for one share in memory"
if BUFFER_STREAMS=2 choose_buffer 0; then fail "two shares asked for outright were taken where one fits"; fi
said 'BUFFER_STREAMS=2 does not fit.' || fail "why BUFFER_STREAMS=2 was refused"
# At a terminal: Enter turns it on, 2 is typed for the shares, it is refused with the reason, Enter takes the 1 offered.
typed '' 2 '' '' '' ''
choose_buffer 0 || fail "the operator's answers were not taken"
[[ $BUF_STREAMS == 1 && $BUF_MB == 165 && $(grep -c 'which holds 1 at once' "$work/said") == 2 ]] ||
  fail "typing 2 where 1 fits: $BUF_STREAMS $BUF_MB"
echo 'PASS: where two shares do not get a minute each, the most that do are offered, with the reason'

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

# ---- the installer's offer
# At a terminal, Enter on every question: on, on disk, two shares, the longest window.
server; typed '' '' '' '' ''
buffer_offer 2>"$work/said"
[[ $DISTORTION_BUFFER == disk && $DISTORTION_BUFFER_STREAMS == 2 && $DISTORTION_BUFFER_MB == 3291 && -e $work/probed ]] ||
  fail "Enter on every question: $DISTORTION_BUFFER $DISTORTION_BUFFER_STREAMS $DISTORTION_BUFFER_MB"
[[ $(grep -c '2 shares at once, up to 20000 kbit/s each: viewers can go back 10 min in each. That takes 3.2 GiB of disk.' "$work/said") == 2 ]] ||
  fail "what it takes is shown with the offer and again before the last question: $(cat "$work/said")"
[[ $(grep -cx 'DISTORTION_BUFFER=disk\|DISTORTION_BUFFER_MB=3291\|DISTORTION_BUFFER_STREAMS=2\|DISTORTION_BUFFER_KBPS=20000' "$DS_DIR/.env") == 4 ]] ||
  fail "the choice is not in .env: $(cat "$DS_DIR/.env")"
# The operator chooses memory and three shares.
server; typed y 2 3 '' y
buffer_offer 2>"$work/said"
[[ $DISTORTION_BUFFER == ram && $DISTORTION_BUFFER_STREAMS == 3 && $DISTORTION_BUFFER_MB == 988 ]] ||
  fail "memory and three shares: $DISTORTION_BUFFER $DISTORTION_BUFFER_STREAMS $DISTORTION_BUFFER_MB"
said '3 shares at once, up to 20000 kbit/s each: viewers can go back 2 min in each. That takes up to 1 GiB of memory.' ||
  fail "the line for three shares in memory: $(cat "$work/said")"
server; typed n
buffer_offer 2>"$work/said"
[[ $DISTORTION_BUFFER == off ]] || fail "the operator said no and it is on"
said 'That takes 3.2 GiB of disk.' || fail "what it takes was not shown before the question"
echo 'PASS: the offer shows what it takes, yes is its default, and the operator chooses the shares'

# Unattended (--yes): the same default.
server
buffer_offer 2>/dev/null
[[ $DISTORTION_BUFFER == disk && $DISTORTION_BUFFER_STREAMS == 2 && $DISTORTION_BUFFER_MB == 3291 ]] ||
  fail "--yes without BUFFER: $DISTORTION_BUFFER $DISTORTION_BUFFER_STREAMS $DISTORTION_BUFFER_MB"
server; T_MMC=1
buffer_offer 2>/dev/null
[[ $DISTORTION_BUFFER == ram && $DISTORTION_BUFFER_MB == 1646 ]] || fail "--yes where only memory passes: $DISTORTION_BUFFER $DISTORTION_BUFFER_MB"
server
BUFFER=off buffer_offer 2>/dev/null
[[ $DISTORTION_BUFFER == off && ! -e $work/probed ]] || fail "BUFFER=off was not kept, or the server was tested for nothing"
server
BUFFER=ram BUFFER_STREAMS=1 BUFFER_KBPS=8000 BUFFER_MB=400 buffer_offer 2>/dev/null
[[ $DISTORTION_BUFFER == ram && $DISTORTION_BUFFER_MB == 400 && $DISTORTION_BUFFER_STREAMS == 1 && $DISTORTION_BUFFER_KBPS == 8000 ]] ||
  fail "BUFFER, BUFFER_STREAMS, BUFFER_KBPS and BUFFER_MB under --yes"
out=$(buffer_costs disk 1646 1 20000 2>&1)
[[ $out == *"216 GB a day"* && $out == *"36 GB at 4 hours"* && $out == *"up to 9 GB per hour at 20 Mbit/s"* && $out == *"AWS"* && $out == *"at most 8 of one share"* ]] ||
  fail "what it takes: $out"
out=$(buffer_costs ram 330 1 8000 2>&1)
[[ $out == *"3.6 GB per hour at 8 Mbit/s"* && $out != *"GB a day"* ]] || fail "what memory mode takes: $out"
server; T_MMC=1; T_VIRT=lxc
BUFFER=disk buffer_offer 2>/dev/null
[[ $DISTORTION_BUFFER == off ]] || fail "an install that cannot have the feature must go on without it"
server; T_MMC=1; T_VIRT=lxc
buffer_offer 2>/dev/null
[[ $DISTORTION_BUFFER == off ]] || fail "--yes turned the feature on where the server does not pass"
server
BUFFER=sideways buffer_offer 2>/dev/null
[[ $DISTORTION_BUFFER == off ]] || fail "BUFFER=sideways stopped the install or turned the feature on"
echo 'PASS: under --yes a server that passes gets it with the defaults, BUFFER=off declines, and a wish that does not fit never stops the install'

# ---- the image cannot be fetched
server; T_PIN=0
buffer_offer 2>"$work/said"
[[ $DISTORTION_BUFFER == off && ! -e $work/probed ]] || fail "offered, or tested, without an image to run"
[[ $(grep -c . "$work/said") == 2 && $(grep -c "This server's installer cannot fetch the buffer yet" "$work/said") == 1 ]] ||
  fail "one line when the image cannot be fetched: $(cat "$work/said")"
server; T_PIN=0
BUFFER=disk buffer_offer 2>/dev/null
[[ $DISTORTION_BUFFER == off ]] || fail "BUFFER=disk turned it on without an image"
if out=$( (NOW=0; buffer_on) 2>&1 ); then fail "'buffer on' went on without an image"; fi
[[ $out == *"cannot fetch the buffer yet"* && $out == *"Nothing was changed"* && ! -e $work/probed ]] || fail "'buffer on' without an image: $out"
echo 'PASS: while the image cannot be fetched nothing is offered, in one line, and the install goes on with it off'

# ---- compose
GATEWAY_DOMAIN=gateway.example.org LIVEKIT_DOMAIN=livekit.example.org TURN_DOMAIN=turn.example.org
# Turned on, but the image is not pinned: the part cannot run, so nothing points at it.
server
DISTORTION_BUFFER=disk DISTORTION_BUFFER_MB=1646 DISTORTION_BUFFER_STREAMS=1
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

# ---- .env edited by hand
server
DISTORTION_BUFFER=disk DISTORTION_BUFFER_MB=1646
comp_wanted buffer || fail "valid settings do not count"
# shellcheck disable=SC2016 # text that must never be evaluated
for bad in DISTORTION_BUFFER_STREAMS=0 DISTORTION_BUFFER_STREAMS= DISTORTION_BUFFER_STREAMS=65 DISTORTION_BUFFER_KBPS=499 \
  DISTORTION_BUFFER_KBPS=40001 DISTORTION_BUFFER_KBPS=x DISTORTION_BUFFER_MB=0 DISTORTION_BUFFER_MB=1234567890 \
  'DISTORTION_BUFFER_STREAMS=a[$(id)]' DISTORTION_BUFFER=sideways; do
  if (declare "$bad"; comp_wanted buffer); then fail "$bad counts as a buffer that is on"; fi
  out=$(declare "$bad"; render_compose 2>&1; grep -c 'container_name: distortion-buffer' "$DS_DIR/compose.yml" || true)
  [[ $out == 0 ]] || fail "$bad reached compose.yml: $out"
done
# With the buffer off, numbers that are not valid do not become the defaults of the next offer.
server; DISTORTION_BUFFER_STREAMS=0 DISTORTION_BUFFER_KBPS=7
check 1 1
choose_buffer 0 || fail "invalid numbers in .env stopped the offer"
[[ $BUF_STREAMS == 2 && $BUF_KBPS == 20000 ]] || fail "the defaults after invalid numbers: $BUF_STREAMS $BUF_KBPS"
echo 'PASS: buffer values in .env outside the bounds count as off and never reach arithmetic or compose.yml'

# ---- a buffer that cannot be started never stops the server
# docker compose: the first step (the parts every server runs) and the buffer's own are told apart, and fail on demand.
dc() {
  printf '%s|%s\n' "${DS_SKIP_OPTIONAL:-0}" "$*" >>"$work/dc"
  if [[ ${DS_SKIP_OPTIONAL:-0} == 1 ]]; then [[ $T_REQUIRED_UP == 1 ]]; return; fi
  if [[ $* == *"--no-deps buffer"* ]]; then [[ $T_BUFFER_UP == 1 ]]; return; fi
}
docker() { :; }
sleep() { :; }
pull() { :; }
container_ok() { [[ $1 != distortion-buffer || $T_BUFFER_OK == 1 ]]; }
wait_healthy() { :; }
open_swarm_port() { :; }
install_timer() { :; }
install_self() { echo self >>"$work/dc"; }
cmd_status() { :; }
PIN_C=docker.io/toughspirit/distortion-buffer@sha256:cc
# running mode: a server whose .env and pins have the buffer in that mode (off: without it)
running() {
  server
  T_REQUIRED_UP=1 T_BUFFER_UP=1 T_BUFFER_OK=1 NOW=0
  printf '%s\n' PIN_GATEWAY=docker.io/toughspirit/distortion-gateway@sha256:aa >"$DS_DIR/state/images.env"
  if [[ $1 != off ]]; then
    printf '%s\n' "PIN_BUFFER=$PIN_C" >>"$DS_DIR/state/images.env"
    set_env_key DISTORTION_BUFFER_MB 1646; set_env_key DISTORTION_BUFFER_STREAMS 1
    set_env_key DISTORTION_BUFFER_KBPS 20000; set_env_key DISTORTION_BUFFER "$1"
  fi
  load_pins
  render_all
  rm -f "$work/dc" "$DS_DIR/state/history.log" "$DS_DIR/state/quarantine"
}
gateway_points_at_buffer() { grep -q BufferedShare "$DS_DIR/compose.yml"; }
# stopped command…: runs it as the script does, where a step that fails ends the run; STOPPED is its status.
# (Called on a line of its own: inside `if` the shell would not let a failing step end it.)
stopped() { set +e; (set -e; "$@") >/dev/null 2>&1; STOPPED=$?; set -e; }

# A new server: the buffer's container cannot be created or started.
running disk; T_BUFFER_UP=0
gateway_points_at_buffer || fail "the gateway is not pointed at a buffer that is pinned"
first_start 2>"$work/said" || fail "a buffer that cannot be started stopped the install"
[[ $(head -n 1 "$work/dc") == "1|up -d --remove-orphans" ]] || fail "the parts every server runs are not started first, on their own: $(cat "$work/dc")"
[[ $DISTORTION_BUFFER == off && -z $PIN_BUFFER && $(cat "$DS_DIR/.env") == *DISTORTION_BUFFER=off* ]] || fail "the buffer was not turned off: $DISTORTION_BUFFER $PIN_BUFFER"
if gateway_points_at_buffer; then fail "the gateway is still pointed at a buffer that is gone"; fi
{ said 'All services healthy' && said 'The buffer did not start, so buffered streaming is off.'; } || fail "what the install says: $(cat "$work/said")"
# It starts but never becomes healthy.
running disk; T_BUFFER_OK=0
first_start 2>"$work/said" || fail "a buffer that is not healthy stopped the install"
[[ $DISTORTION_BUFFER == off && -z $PIN_BUFFER ]] || fail "a buffer that never became healthy was kept"
if gateway_points_at_buffer; then fail "the gateway is pointed at a buffer that is not healthy"; fi
# It starts.
running disk
first_start 2>"$work/said" || fail "the install stopped"
{ [[ $DISTORTION_BUFFER == disk && $PIN_BUFFER == "$PIN_C" ]] && said 'Buffered streaming is on'; } || fail "a buffer that started was not kept"
# The parts every server runs still stop an install when they cannot start.
running disk; T_REQUIRED_UP=0
stopped first_start
[[ $STOPPED != 0 ]] || fail "an install went on although the server's own parts could not start"
echo 'PASS: an install whose buffer cannot be started, or never becomes healthy, goes on with the buffer off'

# apply, an update after a script change, the installer run again: the pin goes, the setting stays for the next update.
running ram; T_BUFFER_UP=0
: >"$DS_DIR/$BUFFER_DIR_NAME/left-by-disk-mode"
rewrite_configuration 2>"$work/said" || fail "a buffer that cannot be started stopped the configuration"
[[ -z $PIN_BUFFER && $DISTORTION_BUFFER == ram && $(compose_profiles) == tls ]] || fail "the pin of a buffer that cannot start was kept: $PIN_BUFFER"
if gateway_points_at_buffer; then fail "the gateway is pointed at a buffer that could not be started"; fi
[[ $(grep -c '^1|up -d --remove-orphans$' "$work/dc") == 2 && $(grep -c 'could not be started' "$DS_DIR/state/history.log") == 1 ]] ||
  fail "the server's parts are started again without the buffer, and the history says why: $(cat "$work/dc")"
[[ ! -e $DS_DIR/$BUFFER_DIR_NAME/left-by-disk-mode ]] || fail "what disk mode left behind stays while the buffer is in memory"
running disk
: >"$DS_DIR/$BUFFER_DIR_NAME/a-share"
rewrite_configuration 2>/dev/null
[[ $PIN_BUFFER == "$PIN_C" && -e $DS_DIR/$BUFFER_DIR_NAME/a-share ]] || fail "a buffer on disk that starts lost its pin or its files"
set_env_key DISTORTION_BUFFER off
rewrite_configuration 2>/dev/null
[[ ! -e $DS_DIR/$BUFFER_DIR_NAME/a-share ]] || fail "what the buffer held stays after it was turned off in .env"
running disk; T_REQUIRED_UP=0
stopped rewrite_configuration
[[ $STOPPED != 0 ]] || fail "the configuration went on although the server's own parts could not start"
echo 'PASS: apply and a script change drop a buffer that cannot be started and carry on; leftovers of disk mode are deleted'

# `buffer on`: it says so, and the server is as before.
running off; T_BUFFER_UP=0
check 1 0
BUFFER=disk choose_buffer 1
if buffer_start "$PIN_C" 2>/dev/null; then fail "'buffer on' reported a buffer that could not be started"; fi
[[ $BUF_WHY == *"The server runs as before."* && $DISTORTION_BUFFER == off && -z $PIN_BUFFER ]] || fail "'buffer on' after a failed start: $BUF_WHY"
if gateway_points_at_buffer; then fail "'buffer on' left the gateway pointed at the buffer"; fi
if out=$( (buffer_on) 2>&1 ); then fail "'buffer on' ended well although the buffer could not be started"; fi
[[ $out == *"The server runs as before."* && $(cat "$DS_DIR/.env") == *DISTORTION_BUFFER=off* ]] || fail "'buffer on' with a buffer that cannot start: $out"
T_BUSY=1
if out=$( (buffer_on) 2>&1 ); then fail "'buffer on' went on during a call"; fi
[[ $out == *"can then only offer memory mode"* ]] || fail "what --now gives during a call is not said: $out"
echo "PASS: 'buffer on' with a buffer that cannot be started ends with it off, and says the server runs as before"

# ---- the installer run again on an installed server
running off
install_again 2>"$work/said" || fail "the installer run again stopped"
[[ $(grep -c '^self$' "$work/dc") == 1 ]] || fail "the new script was not installed as the command"
{ said "Configuration written" && [[ $(grep -c 'configuration rewritten' "$DS_DIR/state/history.log") == 1 ]]; } || fail "the new script's configuration was not written"
{ said 'Buffered streaming (optional)' && said 'viewers can go back 10 min in each. That takes 3.2 GiB of disk.'; } || fail "the offer was not made where the buffer is off"
[[ $DISTORTION_BUFFER == disk && $DISTORTION_BUFFER_STREAMS == 2 && $DISTORTION_BUFFER_MB == 3291 && $PIN_BUFFER == "$PIN_C" ]] ||
  fail "the default offer was not taken: $DISTORTION_BUFFER $DISTORTION_BUFFER_STREAMS $DISTORTION_BUFFER_MB $PIN_BUFFER"
gateway_points_at_buffer || fail "the gateway is not pointed at the buffer that was turned on"
# Again: nothing is asked and nothing changes.
before=$(cat "$DS_DIR/.env" "$DS_DIR/state/images.env" "$DS_DIR/compose.yml")
install_again 2>"$work/said" || fail "the installer run a second time stopped"
if said 'Buffered streaming (optional)'; then fail "the offer was made where the buffer is on"; fi
[[ $(cat "$DS_DIR/.env" "$DS_DIR/state/images.env" "$DS_DIR/compose.yml") == "$before" ]] || fail "running it twice changed the server"
# BUFFER=off declines; a buffer that cannot be started leaves the server as it was; a live call stops it before anything.
running off
BUFFER=off install_again 2>/dev/null
[[ $DISTORTION_BUFFER == off && -z $PIN_BUFFER ]] || fail "BUFFER=off was not kept"
running off; T_BUFFER_UP=0
install_again 2>"$work/said" || fail "a buffer that cannot be started stopped the installer run again"
{ [[ $DISTORTION_BUFFER == off && -z $PIN_BUFFER ]] && said "'sudo distortion buffer on' tries again."; } || fail "a failed start in the installer run again"
running off; T_BUSY=1
if out=$( (install_again) 2>&1 ); then fail "the installer run again went on during a call"; fi
[[ $out == *"A call is live"* && ! -e $work/dc ]] || fail "something was changed during a call: $out"
echo 'PASS: the installer run again installs the script, writes its configuration and offers the buffer where it is off; twice changes nothing'

# ---- pins
server; DISTORTION_BUFFER=ram DISTORTION_BUFFER_MB=330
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
set_env_key DISTORTION_BUFFER_MB 1646
set_env_key DISTORTION_BUFFER disk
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
# In memory the service's own rule counts: it uses its whole budget while 512 MiB stay available beside it. A new
# buffer is sized by a quarter, so one sized on a fresh install is not reported once the server's parts run.
server; T_MMC=1
buffer_offer 2>/dev/null
[[ $DISTORTION_BUFFER == ram && $DISTORTION_BUFFER_MB == 1646 ]] || fail "the default in memory on 8 GiB"
T_AVAIL=$((6 * GIB))
buffer_nightly
T_AVAIL=$((2 * GIB + 110 * 1024))
buffer_nightly
[[ $(grep -c 'no longer fits' "$DS_DIR/state/history.log") == 2 ]] || fail "a buffer in memory that the service can use in full was reported"
T_AVAIL=$((2 * GIB))
buffer_nightly; buffer_nightly
[[ $(grep -c 'no longer fits' "$DS_DIR/state/history.log") == 3 && $(tail -n 1 "$DS_DIR/state/history.log") == *"it has 1.5 GiB for it now"* ]] ||
  fail "memory under the budget plus 512 MiB is written once: $(tail -n 1 "$DS_DIR/state/history.log")"
# What the buffer itself holds is its own room.
T_HELD=$((200 * 1024))
buffer_nightly
[[ ! -e $DS_DIR/state/buffer-does-not-fit ]] || fail "what the buffer holds was counted against it"
echo 'PASS: the nightly check writes one history line when the budget no longer fits, and never changes the setting'

# ---- the command line
[[ $(bash "$repo/install.sh" --help 2>&1) == *"distortion buffer on|off|status"* ]] || fail "usage"
# On a server that is installed (the three files that say so), so that the word itself is what is refused.
fake="$work/installed"
mkdir -p "$fake/state"
: >"$fake/.env"; : >"$fake/state/images.env"; : >"$fake/compose.yml"
if out=$(DS_DIR=$fake bash "$repo/install.sh" buffer sideways 2>&1); then fail "an unknown buffer word was taken"; fi
[[ $out == *"Usage: distortion buffer on | off | status"* && $out != *"Unknown option"* ]] || fail "the words after 'buffer' are not passed to it: $out"
out=$(DS_DIR=$fake bash "$repo/install.sh" buffer status 2>&1) || fail "'buffer status' failed on an installed server: $out"
[[ $out == *"Off."* ]] || fail "'buffer status' with the buffer off: $out"
echo 'PASS: usage names the command, and its words reach it'
