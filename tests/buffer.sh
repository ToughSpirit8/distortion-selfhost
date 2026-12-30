#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2329,SC2030,SC2031 # settings and stand-ins the loaded script reads; some cases run in a subshell
# Buffered streaming: which servers are offered it, the one question, the memory it gets, and what is written for
# compose and shown by the status commands.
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
GATEWAY_DOMAIN=gateway.example.org LIVEKIT_DOMAIN=livekit.example.org TURN_DOMAIN=turn.example.org

fail() { echo "FAIL: $*" >&2; exit 1; }

# ---- what reads the disk, as it is (the cases below replace these with a server they describe)
eval "real_$(declare -f write_probe)"
eval "real_$(declare -f source_is_mmc)"
eval "real_$(declare -f dir_free_kb)"
mkdir -p "$work/probe/data/buffer" "$work/probe/data/.buffer-probe.left" "$work/kept"
: >"$work/probe/data/.buffer-probe.left/data.killed"
# What an earlier test left may be a name that leads elsewhere: it is deleted, never followed.
echo keep >"$work/kept/file"
ln -s "$work/kept" "$work/probe/data/.buffer-probe.link"
: >"$work/probe/data/buffer/a-stream"
chown 10001:10001 "$work/probe/data/buffer"
# (2 MiB on a busy machine may well take over a second: any whole number is a result, 0 too.)
rate=$(BUFFER_PROBE_MB=2 real_write_probe "$work/probe/data/buffer") || fail "the write test did not run"
[[ $rate =~ ^[0-9]+$ ]] || fail "the write test gave '$rate'"
[[ $(ls -A "$work/probe/data") == buffer ]] || fail "the write test left files, or did not clean an earlier test's: $(ls -A "$work/probe/data")"
[[ $(cat "$work/kept/file") == keep ]] || fail "the write test followed a link an earlier test left"
[[ $(ls -A "$work/probe/data/buffer") == a-stream ]] || fail "the write test wrote in the folder the container owns: $(ls -A "$work/probe/data/buffer")"
# shellcheck disable=SC2016 # the script's own text
grep -q 'dd of="$file" .*oflag=nofollow' "$repo/install.sh" || fail "the write test's dd follows links"
echo 'PASS: the write test runs in a folder of its own beside the buffer, cleans up, and writes nothing in the folder the container owns'

# The buffer's folder as a disk of its own (here the container's /dev/shm): the test's folder is inside it, where
# the container's user could swap names. It stands in that folder, and leaves nothing.
shm=/dev/shm
[[ $(stat -c %d "$shm") != "$(stat -c %d /dev)" ]] || fail "this container has no mount at $shm to test with"
find "$shm" -mindepth 1 -delete
: >"$shm/a-stream"
chown 10001:10001 "$shm"
rate=$(BUFFER_PROBE_MB=2 real_write_probe "$shm") || fail "the write test did not run in a folder that is its own mount"
[[ $rate =~ ^[0-9]+$ && $(ls -A "$shm") == a-stream ]] || fail "the write test in a mount of its own: '$rate', left $(ls -A "$shm")"
# The folder it stands in must be the one it made: root's, closed to others, empty, on the buffer's device.
pd="$work/stand"; mkdir -m 700 "$pd"; dev=$(stat -c %d "$pd")
(cd "$pd" && probe_dir_ok "$dev") || fail "the test's own new folder was not accepted"
(cd "$pd" && ! probe_dir_ok "$((dev + 1))") || fail "a folder on another device was accepted"
(cd "$work/kept" && ! probe_dir_ok "$dev") || fail "a folder that is not empty was accepted"
chmod 755 "$pd"; (cd "$pd" && ! probe_dir_ok "$dev") || fail "a folder open to others was accepted"
chmod 700 "$pd"; chown 10001 "$pd"; (cd "$pd" && ! probe_dir_ok "$dev") || fail "a folder of the container's user was accepted"
echo 'PASS: where the buffer has a disk of its own the write test stands in its own folder, checked, and leaves nothing'

# A disk that is far too slow: the pass is cut off after its time (5 s for 2 MiB), the result is what was written
# until then, and the second pass is not run. (A dd that writes 1 MiB and then hangs.)
mkdir "$work/slowbin"
cat >"$work/slowbin/dd" <<'DD'
#!/usr/bin/env bash
for a in "$@"; do if [[ $a == of=* ]]; then head -c 1048576 /dev/zero >"${a#of=}"; fi; done
exec sleep 60
DD
chmod +x "$work/slowbin/dd"
started=$SECONDS
rate=$(PATH="$work/slowbin:$PATH" BUFFER_PROBE_MB=2 real_write_probe "$work/probe/data/buffer") || fail "a write test that was cut off gave no result"
[[ $rate == 0 && $((SECONDS - started)) -lt 9 && $(ls -A "$work/probe/data") == buffer ]] ||
  fail "a write that hangs: rate '$rate' after $((SECONDS - started)) s, left $(ls -A "$work/probe/data")"
echo 'PASS: a write test that does not end is cut off, counts as too slow and leaves nothing'
[[ $(real_dir_free_kb "$work/not-there") == 0 ]] || { echo "FAIL: free space of a folder that cannot be read" >&2; exit 1; }
real_source_is_mmc '/dev/mmcblk0p2[/@]' || { echo "FAIL: a btrfs subvolume on an SD card was not seen" >&2; exit 1; }
if real_source_is_mmc '/dev/vda1[/mmcblk]'; then echo "FAIL: a subvolume's name was taken for the device" >&2; exit 1; fi
echo 'PASS: an unreadable folder has no free space and stops nothing; an SD card is seen under a btrfs subvolume'

# The server the checks see. Each case changes what it is about.
server() {
  T_AVAIL=$((6 * GIB)) T_LIMIT="" T_VIRT=kvm T_FS=ext4 T_SRC=/dev/vda1 T_MMC=0
  T_FREE=$((100 * GIB)) T_PROBE=180 T_CGROUP2=1 T_BUSY=0 T_PIN=1 T_JSON="" T_HEALTHY=1
  # What Docker Hub has: the buffer's image; for the gateway the image it runs, unless a case names a newer one.
  T_HUB=$PIN_C T_HUB_GATEWAY=""
  DISTORTION_BUFFER=off DISTORTION_BUFFER_MB="" DISTORTION_BUFFER_MEM_MB="" DISTORTION_BUFFER_QUEUE_MB=""
  DISTORTION_TLS=caddy PIN_BUFFER=""
  # Nothing is known of the server until buffer_check has looked at it.
  BUF_WHY="" BUF_SILENT=0 BUF_MOUNT="" BUF_FREE_GB=0 BUF_FREE_MB=0 BUF_GB="" BUF_MEM_MB="" BUF_QUEUE_MB=""
  ASSUME_YES=1 HAVE_TTY=0 NOW=0
  unset BUFFER BUFFER_GB BUFFER_MEM_MB
  : >"$DS_DIR/.env"
  rm -f "$work/probed"
}
mem_kb() { if [[ $1 == MemAvailable ]]; then printf '%s' "$T_AVAIL"; else printf '0'; fi; }
cgroup_mem_max() { printf '%s' "$T_LIMIT"; }
cgroup_v2() { [[ $T_CGROUP2 == 1 ]]; }
virt_kind() { printf '%s' "$T_VIRT"; }
dir_fs() { printf '%s' "$T_FS"; }
dir_source() { printf '%s' "$T_SRC"; }
dir_mount() { printf '/'; }
dir_free_kb() { printf '%s' "$T_FREE"; }
source_is_mmc() { [[ $T_MMC == 1 ]]; }
write_probe() { : >"$work/probed"; printf '%s' "$T_PROBE"; }
livekit_busy() { [[ $T_BUSY == 1 ]]; }
swarm_listens() { return 0; }
lock_or_die() { :; }
PIN_C=docker.io/toughspirit/distortion-buffer@sha256:cc
PIN_D=docker.io/toughspirit/distortion-buffer@sha256:dd
target_pin() {
  [[ $T_PIN == 1 ]] || return 1
  case $1 in
    buffer) printf '%s' "$T_HUB" ;;
    gateway) printf '%s' "${T_HUB_GATEWAY:-$(comp_pin gateway)}" ;;
    *) comp_pin "$1" ;;
  esac
}
buffer_status_json() { printf '%s' "$T_JSON"; }
said() { grep -qF -- "$1" "$work/said"; }
# typed line…: the operator at a terminal, typing these lines (an empty one is Enter: the proposal)
typed() { ASSUME_YES=0 HAVE_TTY=1; printf '%s\n' "$@" >"$work/typed"; exec 3<"$work/typed"; }
# gone: the operator's terminal went away at a question (Ctrl-D)
gone() { ASSUME_YES=0 HAVE_TTY=1; exec 3</dev/null; }

# docker compose: the first step (the parts every server runs) and the buffer's own are told apart, and fail on demand.
dc() {
  printf '%s|%s\n' "${DS_SKIP_OPTIONAL:-0}" "$*" >>"$work/dc"
  if [[ ${DS_SKIP_OPTIONAL:-0} == 1 ]]; then [[ $T_REQUIRED_UP == 1 ]]; return; fi
  if [[ $* == *"--no-deps buffer"* ]]; then [[ $T_BUFFER_UP == 1 ]]; return; fi
}
# The buffer's container is there and runs; whether it is healthy is container_ok's.
docker() { if [[ ${1:-} == inspect ]]; then echo running; fi; }
sleep() { :; }
pull() { :; }
container_ok() { [[ $1 != distortion-buffer || $T_BUFFER_OK == 1 ]]; }
wait_healthy() { [[ $T_HEALTHY == 1 ]]; }
unhealthy_list() { printf 'gateway'; }
# The copy of the data an update makes, and going back to it: only that they happened.
take_snapshot() { echo snapshot >>"$work/dc"; printf '%s' "$work/snap.tar"; }
restore_snapshot() { echo restore >>"$work/dc"; }
open_swarm_port() { :; }
install_timer() { :; }
install_self() { echo self >>"$work/dc"; }
cmd_status() { :; }
# running on|off: a server that runs, with buffered streaming on (4 GiB of disk, 1280 MiB of memory) or without it
running() {
  server
  T_REQUIRED_UP=1 T_BUFFER_UP=1 T_BUFFER_OK=1
  printf '%s\n' PIN_GATEWAY=docker.io/toughspirit/distortion-gateway@sha256:aa >"$DS_DIR/state/images.env"
  if [[ $1 == on ]]; then
    printf '%s\n' "PIN_BUFFER=$PIN_C" >>"$DS_DIR/state/images.env"
    set_env_key DISTORTION_BUFFER_MB 4096; set_env_key DISTORTION_BUFFER_MEM_MB 1280
    set_env_key DISTORTION_BUFFER_QUEUE_MB 128; set_env_key DISTORTION_BUFFER on
  fi
  load_pins
  render_all
  mkdir -p "$DS_DIR/$BUFFER_DIR_NAME"
  rm -f "$work/dc" "$DS_DIR/state/history.log" "$DS_DIR/state/quarantine" "$DS_DIR/state/buffer-does-not-fit"
}
gateway_points_at_buffer() { grep -q BufferedShare "$DS_DIR/compose.yml"; }
is_off() { [[ $DISTORTION_BUFFER == off && -z $PIN_BUFFER ]] && ! gateway_points_at_buffer; }
# stopped command…: runs it as the script does, where a step that fails ends the run; STOPPED is its status.
# (Called on a line of its own: inside `if` the shell would not let a failing step end it.)
stopped() { set +e; (set -e; "$@") >/dev/null 2>&1; STOPPED=$?; set -e; }
# The reserve of a server with nothing on it yet: 2 GiB, 0.5 GiB for the next copy of the data, 4 GiB of chat files
# and 1 GiB of client mirror still to fill.
RESERVE=$((GIB * 15 / 2))

# ---- the arithmetic the qualification stands on
# 30 Mbit/s = 3 750 000 B/s; x 1.15; x 60 s x 3 streams = 776 250 000 B, which 1 GiB holds.
((30000 * 125 * 115 * 60 * 3 / 100 == 776250000 && 776250000 <= 1073741824)) || fail "one minute of three streams does not fit 1 GiB"
[[ "$(mb_text 512) $(mb_text 1280) $(bytes_text 1288490189) $(bytes_text 104857600)" == "512 MiB 1.2 GiB 1.2 GiB 100 MiB" ]] || fail "sizes as text"
[[ "$(span_text 45) $(span_text 200) $(span_text 7500)" == "45 s 3 min 2 h 5 min" ]] || fail "lengths as text"
echo 'PASS: 1 GiB holds one minute of three streams at 30 Mbit/s'

# ---- the disk: free space, the reserve, the proposal
server
buffer_check 1 2>/dev/null || fail "a roomy server was refused: $BUF_WHY"
[[ $BUF_FREE_GB == 92 && $BUF_MOUNT == / && -e $work/probed ]] || fail "100 GiB free less the 7.5 GiB reserve are 92 whole GiB, got $BUF_FREE_GB on $BUF_MOUNT"
buffer_choose 0 2>"$work/said" || fail "the default was not taken"
[[ $BUF_GB == 46 ]] || fail "the proposal is half of what is free, got $BUF_GB"
said 'Buffered streams are kept on / (92 GiB free). How much of it may they use, in GiB?: 46' || fail "the question names the mount and the free space: $(cat "$work/said")"
[[ $(grep -c . "$work/said") == 1 ]] || fail "more than the one question was asked: $(cat "$work/said")"
# 1.9 GiB free: qualified, the proposal is 1 (half of it is under 1), and 1 is the only answer.
server; T_FREE=$((RESERVE + GIB * 19 / 10))
buffer_check 1 2>/dev/null || fail "1.9 GiB free does not qualify: $BUF_WHY"
buffer_choose 0 2>/dev/null
[[ $BUF_FREE_GB == 1 && $BUF_GB == 1 ]] || fail "1.9 GiB free: $BUF_FREE_GB free, proposal $BUF_GB"
BUFFER_GB=1 buffer_choose 0 2>/dev/null || fail "1 GiB was not accepted where 1.9 GiB are free"
if BUFFER_GB=2 buffer_choose 0 2>"$work/said"; then fail "2 GiB were taken where 1.9 GiB are free"; fi
said "BUFFER_GB is a whole number of GiB from 1 to 1 (what is free on /), not '2'. Buffered streaming stays off." || fail "why BUFFER_GB=2 was refused: $(cat "$work/said")"
# Exactly 1 GiB free qualifies; one kB under it does not, with the sentence as it is written.
server; T_FREE=$((RESERVE + GIB))
buffer_check 1 2>/dev/null || fail "1 GiB free does not qualify"
server; T_FREE=$((RESERVE + GIB - 1))
if buffer_check 1 2>/dev/null; then fail "under 1 GiB free qualified"; fi
[[ $BUF_SILENT == 0 && ! -e $work/probed && $BUF_WHY == "This server is not qualified for buffered streaming: it does not have enough free disk space. Free some space and run the installer again to add buffered streaming." ]] ||
  fail "the refusal under 1 GiB: $BUF_WHY"
# BUFFER_GB: any whole number from 1 to what is free, and nothing else. A server that was not checked has nothing
# free (`server` starts from there), so no amount is taken before the check.
server
BUFFER_GB=92 buffer_choose 0 2>/dev/null && fail "an amount was taken before the server was checked"
buffer_check 0 2>/dev/null
for gb in 1 46 92; do BUFFER_GB=$gb buffer_choose 0 2>/dev/null && [[ $BUF_GB == "$gb" ]] || fail "BUFFER_GB=$gb of 92"; done
for gb in 0 93 1.5 x -1 ' 4' 4g; do
  if BUFFER_GB=$gb buffer_choose 0 2>/dev/null; then fail "BUFFER_GB='$gb' was taken"; fi
done
if (BUFFER_GB=93 buffer_choose 1) 2>/dev/null; then fail "'buffer on' went on with BUFFER_GB out of range"; fi
echo 'PASS: free space is what is free above the reserve in whole GiB; qualified at 1 GiB, refused under it with the exact sentence; the proposal is max(1, half)'

# ---- the answers at a terminal
server; buffer_check 0
typed ''
buffer_choose 0 2>"$work/said" || fail "Enter was not taken"
[[ $BUF_GB == 46 ]] || fail "Enter takes the proposal: $BUF_GB"
if grep -q . "$work/said"; then fail "more than the one question was put: $(cat "$work/said")"; fi
typed x 200 0 10
buffer_choose 0 2>"$work/said" || fail "a good answer after three bad ones was not taken"
[[ $BUF_GB == 10 && $(grep -c 'The amount is a whole number of GiB from 1 to 92.' "$work/said") == 3 ]] || fail "asked again after an answer that does not fit: $BUF_GB"
echo 'PASS: at a terminal Enter takes the proposal, and an answer that is not from 1 to what is free is asked again'

# ---- memory: measured after the stack is up, never asked
# unused, dedicated -> limit, queue, the line under 640 MiB (the table of the design, row by row)
row() {
  buffer_memory "$1" "$2" "${6:-}"
  [[ "$BUF_MEM_MB $BUF_QUEUE_MB $BUF_MEM_LOW" == "$3 $4 $5" ]] || fail "memory for $1 MiB unused, $2 MiB dedicated${6:+, $6 given}: limit $BUF_MEM_MB, queue $BUF_QUEUE_MB, line $BUF_MEM_LOW"
}
row 4096 1024 1280 128 0
row 4096 8192 3276 128 0
row 800 4096 640 128 0
row 799 4096 639 128 1
row 400 4096 320 80 1
row 200 4096 256 40 1
row 100 4096 256 32 1
# BUFFER_MEM_MB stands in for the 80 %; the rest follows in the same way.
row 100 4096 512 128 1 512
row 8000 1024 1280 128 0 2000
row 8000 4096 256 64 1 256
server; T_AVAIL=$((16 * GIB)); T_LIMIT=$((3 * GIB))
[[ $(buffer_avail_mb) == 3072 ]] || fail "a container's own limit counts, not the host's memory: $(buffer_avail_mb)"
T_LIMIT=$((32 * GIB))
[[ $(buffer_avail_mb) == 16384 ]] || fail "a limit above what is unused changes nothing"
server; T_AVAIL=$((400 * 1024)); buffer_check 0
BUFFER_GB=4 buffer_choose 0 2>"$work/said" || fail "little memory refused the feature"
{ [[ "$BUF_MEM_MB $BUF_QUEUE_MB" == "320 80" ]] && said 'Little memory is free, so buffered streams will mostly be read from disk and may skip when the disk is slow.'; } ||
  fail "400 MiB unused: $BUF_MEM_MB $BUF_QUEUE_MB $(cat "$work/said")"
T_AVAIL=$((800 * 1024))
BUFFER_GB=4 buffer_choose 0 2>"$work/said"
{ [[ "$BUF_MEM_MB $BUF_QUEUE_MB" == "640 128" ]] && ! said 'Little memory'; } || fail "800 MiB unused: $BUF_MEM_MB $BUF_QUEUE_MB"
BUFFER_GB=4 BUFFER_MEM_MB=1000 buffer_choose 0 2>/dev/null
[[ "$BUF_MEM_MB $BUF_QUEUE_MB" == "1000 128" ]] || fail "BUFFER_MEM_MB=1000: $BUF_MEM_MB $BUF_QUEUE_MB"
for mem in 255 0 x 1.5; do
  if BUFFER_GB=4 BUFFER_MEM_MB=$mem buffer_choose 0 2>"$work/said"; then fail "BUFFER_MEM_MB=$mem was taken"; fi
  said "BUFFER_MEM_MB is a number of MiB, 256 or more, not '$mem'." || fail "why BUFFER_MEM_MB=$mem was refused"
done
echo 'PASS: the memory limit is 80 % of what is unused, at most the disk + 256 MiB and never under 256; the queue is a quarter, 32 to 128; one line under 640 MiB'

# ---- refusals: which the offer says nothing about, which get one line; `buffer on` says every one
# refused silent text: the server described is refused, with that word in the reason
refused() {
  if buffer_check 1 2>/dev/null; then fail "not refused: $2"; fi
  [[ $BUF_SILENT == "$1" && $BUF_WHY == *"$2"* ]] || fail "refusal '$2': silent $BUF_SILENT, $BUF_WHY"
}
server; T_MMC=1; T_SRC=/dev/mmcblk0p2; refused 1 "SD card"
[[ ! -e $work/probed ]] || fail "the write test ran on an SD card"
server; T_FS=nfs4; refused 1 nfs4
server; T_FS=fuse.sshfs; refused 1 fuse.sshfs
server; T_FS=tmpfs; refused 1 tmpfs
[[ ! -e $work/probed ]] || fail "the write test ran on a memory filesystem"
server; T_PROBE=19; refused 1 "19 MB/s"
[[ -e $work/probed ]] || fail "the slow disk was not measured"
server; T_PROBE=20; buffer_check 1 2>/dev/null || fail "20 MB/s were refused"
server; T_PROBE=""; refused 1 "could not run"
server; T_CGROUP2=0; refused 0 "cgroup v1"
server; T_VIRT=lxc; refused 0 "container (lxc)"
server; T_VIRT=openvz; refused 0 "container (openvz)"
server; T_BUSY=1; refused 0 "A call is live"
[[ ! -e $work/probed ]] || fail "the write test ran during a call"
server; T_BUSY=1; buffer_check 0 2>/dev/null || fail "the cheap check minds a call"
[[ ! -e $work/probed ]] || fail "the cheap check ran the write test"
echo 'PASS: an SD card, a network, FUSE or memory filesystem and a disk under 20 MB/s are refused; so are cgroup v1, OpenVZ, LXC and a live call, and the write test never runs during one'

# ---- the installer's offer
# Unattended (--yes): a server that qualifies gets it, with the proposal.
running off
buffer_offer 2>"$work/said" || fail "the offer stopped the install"
[[ $DISTORTION_BUFFER == on && $DISTORTION_BUFFER_MB == $((46 * 1024)) && $DISTORTION_BUFFER_MEM_MB == 4915 && $DISTORTION_BUFFER_QUEUE_MB == 128 && $PIN_BUFFER == "$PIN_C" ]] ||
  fail "--yes: $DISTORTION_BUFFER $DISTORTION_BUFFER_MB $DISTORTION_BUFFER_MEM_MB $DISTORTION_BUFFER_QUEUE_MB $PIN_BUFFER"
[[ $(grep -cx "DISTORTION_BUFFER=on\|DISTORTION_BUFFER_MB=$((46 * 1024))\|DISTORTION_BUFFER_MEM_MB=4915\|DISTORTION_BUFFER_QUEUE_MB=128" "$DS_DIR/.env") == 4 ]] ||
  fail "the choice is not in .env: $(cat "$DS_DIR/.env")"
gateway_points_at_buffer || fail "the gateway is not pointed at the buffer that was turned on"
said 'This server stores only encrypted pieces it does not hold the key to' || fail "the offer does not say what the server stores"
said "Buffered streaming is on: 46 GiB of disk in $DS_DIR/data/buffer, up to 4.7 GiB of memory." || fail "the summary line: $(cat "$work/said")"
for gone in streams\ at\ once shares kbit window 'In memory' 'On disk' 'Use these settings' 'Turn buffered streaming on?' 'cannot fetch'; do
  if said "$gone"; then fail "the offer still speaks of '$gone': $(cat "$work/said")"; fi
done
# A limit under 1 GiB is not printed as 0 GiB.
running off; T_AVAIL=$((400 * 1024))
BUFFER_GB=4 buffer_offer 2>"$work/said"
said "Buffered streaming is on: 4 GiB of disk in $DS_DIR/data/buffer, up to 320 MiB of memory." || fail "the summary with little memory: $(cat "$work/said")"
# BUFFER_GB and BUFFER_MEM_MB give the answers outright.
running off
BUFFER=on BUFFER_GB=8 BUFFER_MEM_MB=700 buffer_offer 2>/dev/null
[[ $DISTORTION_BUFFER == on && $DISTORTION_BUFFER_MB == 8192 && $DISTORTION_BUFFER_MEM_MB == 700 && $DISTORTION_BUFFER_QUEUE_MB == 128 ]] ||
  fail "BUFFER_GB and BUFFER_MEM_MB: $DISTORTION_BUFFER_MB $DISTORTION_BUFFER_MEM_MB $DISTORTION_BUFFER_QUEUE_MB"
# At a terminal: Enter takes the proposal, an amount is taken as typed.
running off; typed ''
buffer_offer 2>/dev/null
[[ $DISTORTION_BUFFER == on && $DISTORTION_BUFFER_MB == $((46 * 1024)) ]] || fail "Enter at the question: $DISTORTION_BUFFER $DISTORTION_BUFFER_MB"
running off; typed 5
buffer_offer 2>/dev/null
[[ $DISTORTION_BUFFER == on && $DISTORTION_BUFFER_MB == 5120 ]] || fail "5 at the question: $DISTORTION_BUFFER $DISTORTION_BUFFER_MB"
# BUFFER=off declines in one line, before anything is tested; a word that is neither is off too.
running off
BUFFER=off buffer_offer 2>"$work/said"
{ is_off && [[ ! -e $work/probed && $(grep -c . "$work/said") == 2 ]]; } || fail "BUFFER=off: $(cat "$work/said")"
running off
BUFFER=disk buffer_offer 2>"$work/said" || fail "BUFFER=disk stopped the install"
{ is_off && said "BUFFER is on or off, not 'disk'."; } || fail "BUFFER=disk: $(cat "$work/said")"
# A wish that does not fit leaves it off, with the reason, and the install goes on.
running off
BUFFER_GB=500 buffer_offer 2>"$work/said" || fail "BUFFER_GB out of range stopped the install"
{ is_off && said "BUFFER_GB is a whole number of GiB from 1 to 92" && [[ ! -e $work/dc ]]; } || fail "BUFFER_GB=500: $(cat "$work/said")"
echo 'PASS: --yes turns it on with half of the free disk; BUFFER_GB and BUFFER_MEM_MB answer outright; BUFFER=off and a wish that does not fit leave it off'

# A disk that streams do not belong on: no offer, and not a word.
for bad in T_MMC=1 T_FS=nfs4 T_FS=fuse.sshfs T_FS=tmpfs T_PROBE=12 T_PROBE=; do
  running off; declare "$bad"
  buffer_offer 2>"$work/said" || fail "$bad stopped the install"
  { is_off && [[ ! -s $work/said && ! -e $work/dc ]]; } || fail "$bad: the offer is not silent: $(cat "$work/said")"
  # The operator who asks is told why.
  if out=$( (buffer_on) 2>&1 ); then fail "$bad: 'buffer on' went on"; fi
  [[ $out == *"Error: "* && $out != *"not qualified"* ]] || fail "$bad: 'buffer on' does not say why: $out"
done
running off; T_PROBE=12
out=$( (buffer_on) 2>&1 ) || true
[[ $out == *"The disk took 12 MB/s in the write test; 20 MB/s are needed."* ]] || fail "'buffer on' on a slow disk: $out"
# The other refusals: one line under the heading, and no question.
one_line() {
  buffer_offer 2>"$work/said" || fail "$1 stopped the install"
  { is_off && [[ $(grep -c . "$work/said") == 2 && ! -e $work/dc ]] && said "$1"; } || fail "one line for '$1': $(cat "$work/said")"
}
running off; T_CGROUP2=0; one_line "cgroup v1"
running off; T_VIRT=lxc; one_line "This is a container (lxc)"
running off; T_VIRT=openvz; one_line "This is a container (openvz)"
running off; T_BUSY=1; one_line "Run the installer again, or 'sudo distortion buffer on', after the call."
running off; T_FREE=$((RESERVE + GIB / 2))
one_line "  This server is not qualified for buffered streaming: it does not have enough free disk space. Free some space and run the installer again to add buffered streaming."
if out=$( (buffer_on) 2>&1 ); then fail "'buffer on' went on without the disk space"; fi
[[ $out == *"This server is not qualified for buffered streaming"* ]] || fail "'buffer on' without the disk space: $out"
echo "PASS: a bad disk is silent in the offer and explained by 'buffer on'; cgroup v1, OpenVZ, LXC, a live call and too little disk get one line"

# The offer comes after the start: a new server's parts are up before anything is asked or measured.
# new_server: an install that was begun (its .env is there) and now runs to its end. Called in a subshell.
new_server() {
  rm -f "$DS_DIR/compose.yml" "$DS_DIR/state/images.env" "$work/dc" "$DS_DIR/state/history.log"
  server
  T_REQUIRED_UP=1 T_BUFFER_UP=1 T_BUFFER_OK=1
  printf '%s\n' "GATEWAY_DOMAIN=$GATEWAY_DOMAIN" >"$DS_DIR/.env"
  for f in preflight install_docker host_tuning offer_baseline mark_livekit_ip public_checks reach_checks show_claim; do eval "$f() { :; }"; done
  closing() { echo closing >>"$work/dc"; }
  first_pins() {
    printf '%s\n' PIN_GATEWAY=docker.io/toughspirit/distortion-gateway@sha256:aa >"$DS_DIR/state/images.env"
    load_pins
  }
  write_probe() { echo probe >>"$work/dc"; printf '180'; }
}
(
  new_server
  cmd_install 2>"$work/said" || fail "the install stopped"
  [[ $(grep -n . "$work/dc" | grep -m1 -F 'up -d --remove-orphans') == 1:* ]] || fail "the server's parts are not started first: $(cat "$work/dc")"
  [[ $(grep -n '^probe$' "$work/dc" | cut -d: -f1) -gt 1 ]] || fail "the disk was tested before the start: $(cat "$work/dc")"
  [[ $(grep -c -- '--no-deps buffer' "$work/dc") == 1 ]] || fail "the buffer was not started on its own: $(cat "$work/dc")"
  [[ $(grep -n 'All services healthy\|Buffered streaming (optional)' "$work/said" | cut -d: -f2- | tr -d '\n') == *"All services healthy"*"Buffered streaming (optional)"* ]] ||
    fail "the offer is not made after the start: $(cat "$work/said")"
  grep -q '^DISTORTION_BUFFER=on$' "$DS_DIR/.env" || fail "the install under --yes did not turn it on"
  [[ $DISTORTION_BUFFER == on && $PIN_BUFFER == "$PIN_C" ]] || fail "the install does not know what the offer settled: $DISTORTION_BUFFER $PIN_BUFFER"
  # The command is in place before the disk is tested, so an offer that is broken off leaves a whole server.
  [[ $(grep -n '^self$' "$work/dc" | cut -d: -f1) -lt $(grep -n '^probe$' "$work/dc" | cut -d: -f1) ]] || fail "the disk was tested before the command was installed: $(cat "$work/dc")"
  grep -q ' installed$' "$DS_DIR/state/history.log" || fail "the history does not say installed"
  [[ $(tail -n 1 "$work/dc") == closing ]] || fail "the install did not go on after the offer"
) || exit 1
# The terminal goes away at the question (Ctrl-D, after "y" to going on with the install): the offer ends there,
# the install does not.
(
  new_server
  typed y
  stopped cmd_install
  [[ $STOPPED == 0 && $(tail -n 1 "$work/dc") == closing ]] || fail "a question without an answer stopped the install: $(cat "$work/dc")"
  if grep -q '^DISTORTION_BUFFER=on$' "$DS_DIR/.env" || grep -q -- '--no-deps buffer' "$work/dc"; then fail "a question without an answer turned the buffer on"; fi
) || exit 1
echo 'PASS: the offer comes after the first start and after the command is installed, and the install goes on after it, also when the question gets no answer'

# ---- compose
# Turned on, but the image is not pinned: the part cannot run, so nothing points at it.
server
DISTORTION_BUFFER=on DISTORTION_BUFFER_MB=4096 DISTORTION_BUFFER_MEM_MB=1280 DISTORTION_BUFFER_QUEUE_MB=128
comp_wanted buffer || fail "the setting asks for the buffer"
if comp_enabled buffer; then fail "comp_enabled is true without a pin"; fi
[[ $(compose_profiles) == tls ]] || fail "the profile is on without a pin: $(compose_profiles)"
[[ $(required_components | tr '\n' ' ') == "gateway chat-relay p2p livekit caddy " ]] || fail "required: $(required_components | tr '\n' ' ')"
render_compose
grep -q 'container_name: distortion-buffer' "$DS_DIR/compose.yml" || fail "the buffer service is missing"
if gateway_points_at_buffer; then fail "the gateway is pointed at a buffer that cannot run"; fi
echo 'PASS: comp_enabled is false without a pin: no profile, and the gateway is not pointed at the buffer'

PIN_BUFFER=$PIN_C
comp_enabled buffer || fail "comp_enabled with the setting and a pin"
[[ $(compose_profiles) == tls,buffer ]] || fail "profiles for tls + buffer: $(compose_profiles)"
[[ $(DISTORTION_TLS=external compose_profiles) == buffer ]] || fail "profiles for an own proxy + buffer"
[[ $(DISTORTION_BUFFER=off compose_profiles) == tls ]] || fail "profiles with the buffer off"
[[ $(DISTORTION_BUFFER=off DISTORTION_TLS=external DS_ALL_PROFILES=1 compose_profiles) == external-integrations,tls,buffer ]] || fail "uninstall takes every profile down"
[[ $(required_components | tr '\n' ' ') == "gateway chat-relay p2p livekit caddy " ]] || fail "the buffer counts for the server's health"
[[ $(enabled_components | tr '\n' ' ') == *buffer* ]] || fail "the buffer is not listed as enabled"
echo 'PASS: the profile list is tls,buffer, and the buffer never counts for the server'"'"'s health'

render_compose
c="$DS_DIR/compose.yml"
grep -q '      BufferedShare__ServiceUrl: http://buffer:8097$' "$c" || fail "the gateway's ServiceUrl"
grep -q 'networks: \[default, chat, keyholder, buffer\]$' "$c" || fail "the gateway is not on the buffer's network"
grep -q 'depends_on: \[chat-relay\]$' "$c" || fail "the gateway must not wait for the buffer"
# shellcheck disable=SC2016 # compose reads that variable, not this script
for line in 'image: ${PIN_BUFFER:-none}' 'profiles: [buffer]' 'Buffer__Listen: 0.0.0.0:8097' 'Buffer__Dir: /data' \
  'Buffer__Bytes: "4294967296"' 'Buffer__MinFreeBytes: "1073741824"' 'Buffer__WriteBehindBytes: "134217728"' \
  "- $DS_DIR/data/buffer:/data" 'read_only: true' 'cpu_shares: 256' 'mem_limit: 1280m' 'memswap_limit: 1280m' \
  'pids_limit: 64' 'networks: [buffer]' 'test: [CMD, /usr/local/bin/distortion-buffer, healthcheck]'; do
  grep -qF -- "    $line" "$c" || fail "the compose service lacks: $line"
done
service=$(sed -n '/^  buffer:$/,/^networks:$/p' "$c")
[[ $service == *container_name* && $service != *ports:* && $service != *tmpfs:* && $service != *depends_on* ]] ||
  fail "the buffer has a port, a tmpfs or a dependency"
[[ $(grep -c 'Buffer__' <<<"$service") == 5 ]] || fail "the service gets settings that are gone: $(grep 'Buffer__' <<<"$service")"
DISTORTION_BUFFER_MB=1024 DISTORTION_BUFFER_MEM_MB=256 DISTORTION_BUFFER_QUEUE_MB=40
render_compose
for line in 'Buffer__Bytes: "1073741824"' 'Buffer__WriteBehindBytes: "41943040"' 'mem_limit: 256m' 'memswap_limit: 256m'; do
  grep -qF -- "    $line" "$c" || fail "the smallest buffer's compose lacks: $line"
done
echo 'PASS: the compose service carries the dedicated bytes, the write-behind queue and the memory limit, and the gateway is joined to it only when it can run'

# ---- .env edited by hand
server
DISTORTION_BUFFER=on DISTORTION_BUFFER_MB=4096 DISTORTION_BUFFER_MEM_MB=1280 DISTORTION_BUFFER_QUEUE_MB=128
comp_wanted buffer || fail "valid settings do not count"
for good in DISTORTION_BUFFER_QUEUE_MB=32 DISTORTION_BUFFER_QUEUE_MB=128 DISTORTION_BUFFER_MEM_MB=256 DISTORTION_BUFFER_MB=1024; do
  (declare "$good"; comp_wanted buffer) || fail "$good does not count"
done
# shellcheck disable=SC2016 # text that must never be evaluated
for bad in DISTORTION_BUFFER_QUEUE_MB=31 DISTORTION_BUFFER_QUEUE_MB=129 DISTORTION_BUFFER_QUEUE_MB= DISTORTION_BUFFER_QUEUE_MB=x \
  DISTORTION_BUFFER_MEM_MB=255 DISTORTION_BUFFER_MEM_MB= DISTORTION_BUFFER_MEM_MB=12345678 DISTORTION_BUFFER_MB=0 \
  DISTORTION_BUFFER_MB=1000 DISTORTION_BUFFER_MB= DISTORTION_BUFFER_MB=12345678901234 'DISTORTION_BUFFER_MB=a[$(id)]' \
  DISTORTION_BUFFER=disk DISTORTION_BUFFER=ram DISTORTION_BUFFER=sideways; do
  if (declare "$bad"; comp_wanted buffer); then fail "$bad counts as a buffer that is on"; fi
  out=$(declare "$bad"; render_compose 2>&1; grep -c 'container_name: distortion-buffer' "$DS_DIR/compose.yml" || true)
  [[ $out == 0 ]] || fail "$bad reached compose.yml: $out"
done
# A queue edited out of its bounds: the buffer counts as off, and the installer run again makes its offer again.
running on
set_env_key DISTORTION_BUFFER_QUEUE_MB 200
install_again 2>"$work/said" || fail "the installer run again stopped on a hand-edited .env"
{ said 'Buffered streams are kept on / (92 GiB free).' && ! said 'Chosen before'; } || fail "the offer was not made again: $(cat "$work/said")"
[[ $DISTORTION_BUFFER == on && $DISTORTION_BUFFER_QUEUE_MB == 128 && $DISTORTION_BUFFER_MB == $((46 * 1024)) ]] || fail "the offer made again was not taken: $DISTORTION_BUFFER_QUEUE_MB"
echo 'PASS: buffer values in .env outside the bounds count as off, never reach arithmetic or compose.yml, and the offer is made again'

# ---- a buffer that cannot be started never stops the server
# An install picked up again with the buffer already on in .env: its container cannot be created or started.
running on; T_BUFFER_UP=0
gateway_points_at_buffer || fail "the gateway is not pointed at a buffer that is pinned"
first_start 2>"$work/said" || fail "a buffer that cannot be started stopped the install"
[[ $(head -n 1 "$work/dc") == "1|up -d --remove-orphans" ]] || fail "the parts every server runs are not started first, on their own: $(cat "$work/dc")"
{ is_off && [[ $(cat "$DS_DIR/.env") == *DISTORTION_BUFFER=off* ]]; } || fail "the buffer was not turned off: $DISTORTION_BUFFER $PIN_BUFFER"
{ said 'All services healthy' && said 'The buffer did not start, so buffered streaming is off.'; } || fail "what the install says: $(cat "$work/said")"
# It starts but never becomes healthy.
running on; T_BUFFER_OK=0
first_start 2>"$work/said" || fail "a buffer that is not healthy stopped the install"
is_off || fail "a buffer that never became healthy was kept"
# It starts.
running on
first_start 2>"$work/said" || fail "the install stopped"
{ [[ $DISTORTION_BUFFER == on && $PIN_BUFFER == "$PIN_C" ]] && said 'Buffered streaming is on'; } || fail "a buffer that started was not kept"
# The parts every server runs still stop an install when they cannot start.
running on; T_REQUIRED_UP=0
stopped first_start
[[ $STOPPED != 0 ]] || fail "an install went on although the server's own parts could not start"
# The offer on a new server: the buffer cannot be started, is not healthy, or has no image. The install goes on.
for bad in T_BUFFER_UP=0 T_BUFFER_OK=0 T_PIN=0; do
  running off; declare "$bad"
  stopped buffer_offer
  [[ $STOPPED == 0 ]] || fail "$bad: the offer stopped the install"
  buffer_offer 2>"$work/said"
  { is_off && said "'sudo distortion buffer on' tries again." && [[ $(cat "$DS_DIR/.env") != *DISTORTION_BUFFER=on* ]]; } ||
    fail "$bad: the offer left the buffer half on: $(cat "$work/said")"
done
running off; T_PIN=0
buffer_offer 2>"$work/said"
{ said 'Nothing was changed.' && ! grep -q 'up -d' "$work/dc" 2>/dev/null; } || fail "without an image something was restarted: $(cat "$work/said")"
echo 'PASS: a buffer that cannot be started, never becomes healthy or has no image leaves the install going, with the buffer off'

# apply, an update after a script change, the installer run again: the pin goes, the setting stays for the next update.
running on; T_BUFFER_UP=0
rewrite_configuration 2>"$work/said" || fail "a buffer that cannot be started stopped the configuration"
[[ -z $PIN_BUFFER && $DISTORTION_BUFFER == on && $(compose_profiles) == tls ]] || fail "the pin of a buffer that cannot start was kept: $PIN_BUFFER"
if gateway_points_at_buffer; then fail "the gateway is pointed at a buffer that could not be started"; fi
[[ $(grep -c '^1|up -d --remove-orphans$' "$work/dc") == 2 && $(grep -c 'could not be started' "$DS_DIR/state/history.log") == 1 ]] ||
  fail "the server's parts are started again without the buffer, and the history says why: $(cat "$work/dc")"
[[ $(grep -c -- '--no-deps buffer$' "$work/dc") == 2 ]] || fail "a buffer that did not start was not tried once more before it was dropped: $(cat "$work/dc")"
[[ $(buffer_status_line) == "Buffered streaming: 4 GiB of disk; off for now: it could not be started (distortion update tries again)" ]] ||
  fail "the status of a buffer that was dropped: $(buffer_status_line)"
running on
# What the service keeps (shares, .trash), and a file that is not its own: the folder may be a disk with other files.
mkdir -p "$DS_DIR/$BUFFER_DIR_NAME/shares" "$DS_DIR/$BUFFER_DIR_NAME/.trash"
: >"$DS_DIR/$BUFFER_DIR_NAME/shares/a-stream"; : >"$DS_DIR/$BUFFER_DIR_NAME/.trash/old"; : >"$DS_DIR/$BUFFER_DIR_NAME/not-the-buffers"
rewrite_configuration 2>/dev/null
[[ $PIN_BUFFER == "$PIN_C" && -e $DS_DIR/$BUFFER_DIR_NAME/shares/a-stream ]] || fail "a buffer that starts lost its pin or its files"
set_env_key DISTORTION_BUFFER off
rewrite_configuration 2>/dev/null
[[ $(ls -A "$DS_DIR/$BUFFER_DIR_NAME") == not-the-buffers ]] ||
  fail "after it was turned off in .env: what the buffer held stays, or a file that is not its own went: $(ls -A "$DS_DIR/$BUFFER_DIR_NAME")"
rm -f "$DS_DIR/$BUFFER_DIR_NAME/not-the-buffers"
running on; T_REQUIRED_UP=0
stopped rewrite_configuration
[[ $STOPPED != 0 ]] || fail "the configuration went on although the server's own parts could not start"
echo 'PASS: apply and a script change drop a buffer that cannot be started and carry on; what it held is deleted once it is off'

# `buffer on`: it says so, and the server is as before.
running off; T_BUFFER_UP=0
if out=$( (buffer_on) 2>&1 ); then fail "'buffer on' ended well although the buffer could not be started"; fi
[[ $out == *"The server runs as before."* && $(cat "$DS_DIR/.env") == *DISTORTION_BUFFER=off* ]] || fail "'buffer on' with a buffer that cannot start: $out"
running off; T_BUFFER_UP=0
buffer_check 1 2>/dev/null; buffer_choose 1 2>/dev/null
if buffer_start 2>/dev/null; then fail "'buffer on' reported a buffer that could not be started"; fi
{ [[ $BUF_WHY == *"The server runs as before."* ]] && is_off; } || fail "'buffer on' after a failed start: $BUF_WHY"
# During a call it refuses before anything; with --now the write test still does not run, and it says so.
running off; T_BUSY=1
if out=$( (buffer_on) 2>&1 ); then fail "'buffer on' went on during a call"; fi
[[ $out == *"A call is live. Turning buffered streaming on restarts the gateway"* && ! -e $work/dc && ! -e $work/probed ]] || fail "'buffer on' during a call: $out"
if out=$( (NOW=1; buffer_on) 2>&1 ); then fail "'buffer on --now' went on during a call"; fi
[[ $out == *"the disk's write test does not run during a call"* && ! -e $work/probed ]] || fail "'buffer on --now' during a call: $out"
# It works, and run again it changes the amount and measures the memory again.
running off
out=$( (buffer_on; grep '^DISTORTION_BUFFER' "$DS_DIR/.env") 2>&1 ) || fail "'buffer on' failed: $out"
[[ $out == *"Buffered streaming lets people share their screen with a short delay"* && $out == *"Buffered streaming is on: 46 GiB of disk"* && $out == *"DISTORTION_BUFFER_MB=47104"* ]] ||
  fail "'buffer on': $out"
running on; T_AVAIL=$((GIB))
out=$( (BUFFER_GB=2; buffer_on; grep '^DISTORTION_BUFFER' "$DS_DIR/.env") 2>&1 ) || fail "'buffer on' run again failed: $out"
[[ $out == *"DISTORTION_BUFFER_MB=2048"* && $out == *"DISTORTION_BUFFER_MEM_MB=819"* && $out == *"DISTORTION_BUFFER_QUEUE_MB=128"* && $out == *"DISTORTION_BUFFER=on"* ]] ||
  fail "'buffer on' run again: $out"
# Run again it keeps the image it runs: a newer one is not looked for (here: one that failed on this server, and
# then Docker Hub out of reach).
running on; T_HUB=$PIN_D
printf '%s\n' "$PIN_D" >"$DS_DIR/state/quarantine"
out=$( (BUFFER_GB=3; buffer_on; cat "$DS_DIR/.env" "$DS_DIR/state/images.env") 2>&1 ) || fail "'buffer on' run again beside a newer image that failed here: $out"
[[ $out == *"DISTORTION_BUFFER_MB=3072"* && $out == *"PIN_BUFFER=$PIN_C"* && $out != *"$PIN_D"* ]] || fail "changing the amount changed the image: $out"
running on; T_PIN=0
out=$( (BUFFER_GB=3; buffer_on; cat "$DS_DIR/.env" "$DS_DIR/state/images.env") 2>&1 ) || fail "'buffer on' run again without Docker Hub: $out"
[[ $out == *"DISTORTION_BUFFER_MB=3072"* && $out == *"PIN_BUFFER=$PIN_C"* ]] || fail "changing the amount without Docker Hub: $out"
# A call that starts while the question waits: nothing is written and the gateway is not restarted.
running off
buffer_check 1 2>/dev/null; buffer_choose 1 2>/dev/null
T_BUSY=1
if buffer_start 2>/dev/null; then fail "the buffer was turned on during a call that started at the question"; fi
{ [[ $BUF_WHY == *"A call started meanwhile"* && ! -e $work/dc ]] && is_off && ! grep -q PIN_BUFFER "$DS_DIR/state/images.env"; } ||
  fail "a call that started at the question: $BUF_WHY"
# A gateway that is not the newest may be from before buffered streaming: it says so instead of promising the offer.
running off
out=$( (buffer_on) 2>&1 ) || fail "'buffer on' failed: $out"
[[ $out == *"People are offered Buffered"* && $out != *"gateway is not the newest"* ]] || fail "'buffer on' beside the newest gateway: $out"
running off; T_HUB_GATEWAY=docker.io/toughspirit/distortion-gateway@sha256:bb
out=$( (buffer_on) 2>&1 ) || fail "'buffer on' beside an older gateway failed: $out"
[[ $out == *"gateway is not the newest: run 'sudo distortion update'"* && $out != *"People are offered Buffered"* ]] || fail "'buffer on' beside an older gateway: $out"
echo "PASS: 'buffer on' says why it refused, ends with the buffer off when it cannot be started, and run again changes the amount"

# ---- the installer run again on an installed server
running off
install_again 2>"$work/said" || fail "the installer run again stopped"
[[ $(grep -c '^self$' "$work/dc") == 1 ]] || fail "the new script was not installed as the command"
{ said "Configuration written" && [[ $(grep -c 'configuration rewritten' "$DS_DIR/state/history.log") == 1 ]]; } || fail "the new script's configuration was not written"
{ said 'Buffered streaming (optional)' && said 'Buffered streams are kept on / (92 GiB free).'; } || fail "the offer was not made where the buffer is off"
[[ $DISTORTION_BUFFER == on && $DISTORTION_BUFFER_MB == $((46 * 1024)) && $PIN_BUFFER == "$PIN_C" ]] ||
  fail "the default offer was not taken: $DISTORTION_BUFFER $DISTORTION_BUFFER_MB $PIN_BUFFER"
gateway_points_at_buffer || fail "the gateway is not pointed at the buffer that was turned on"
# Again: nothing is asked and nothing changes.
before=$(cat "$DS_DIR/.env" "$DS_DIR/state/images.env" "$DS_DIR/compose.yml")
install_again 2>"$work/said" || fail "the installer run a second time stopped"
{ said "Chosen before: 46 GiB of disk in $DS_DIR/data/buffer, up to 4.7 GiB of memory" && ! said 'How much of it'; } || fail "the question was asked where the buffer is on: $(cat "$work/said")"
[[ $(cat "$DS_DIR/.env" "$DS_DIR/state/images.env" "$DS_DIR/compose.yml") == "$before" ]] || fail "running it twice changed the server"
# BUFFER=off declines; a buffer that cannot be started leaves the server as it was; a live call stops it before anything.
running off
BUFFER=off install_again 2>/dev/null
is_off || fail "BUFFER=off was not kept"
running off; T_BUFFER_UP=0
install_again 2>"$work/said" || fail "a buffer that cannot be started stopped the installer run again"
{ is_off && said "'sudo distortion buffer on' tries again."; } || fail "a failed start in the installer run again"
running off; T_BUSY=1
if out=$( (install_again) 2>&1 ); then fail "the installer run again went on during a call"; fi
[[ $out == *"A call is live"* && ! -e $work/dc ]] || fail "something was changed during a call: $out"
# With --now during a call the configuration is written, and the offer waits for the call to end: one line.
running off; T_BUSY=1; NOW=1
install_again 2>"$work/said" || fail "the installer run again with --now stopped"
{ is_off && said "Configuration written" && said "after the call." && [[ ! -e $work/probed ]]; } || fail "--now during a call: $(cat "$work/said")"
echo 'PASS: the installer run again installs the script, writes its configuration and offers the buffer where it is off; twice changes nothing'

# ---- pins
server; DISTORTION_BUFFER=on DISTORTION_BUFFER_MB=4096 DISTORTION_BUFFER_MEM_MB=1280 DISTORTION_BUFFER_QUEUE_MB=128
printf '%s\n' PIN_GATEWAY=docker.io/toughspirit/distortion-gateway@sha256:aa >"$DS_DIR/state/images.env"
load_pins
[[ -z $PIN_BUFFER && -z $PIN_CADDY && $PIN_GATEWAY == *sha256:aa ]] || fail "a pin the file does not name survived load_pins"
if comp_enabled buffer; then fail "after the earlier pins came back, the profile is on without a pin"; fi
# Going back: a buffer turned on since keeps the image it ran, unless that image failed here.
declare -A ran=([buffer]=$PIN_C)
keep_optional_pins ran 2>/dev/null
[[ $PIN_BUFFER == *sha256:cc && $(cat "$DS_DIR/state/images.env") == *PIN_BUFFER=docker.io/toughspirit/distortion-buffer@sha256:cc* ]] ||
  fail "the buffer lost its image in a rollback"
printf '%s\n' PIN_GATEWAY=docker.io/toughspirit/distortion-gateway@sha256:aa >"$DS_DIR/state/images.env"
printf '%s\n' "$PIN_C" >"$DS_DIR/state/quarantine"
load_pins
keep_optional_pins ran 2>/dev/null
[[ -z $PIN_BUFFER ]] || fail "an image that failed here came back in a rollback"
[[ $(compose_profiles) == tls ]] || fail "the profile is on without a pin after a rollback"
# An image that failed here is not started by the offer either.
running off
printf '%s\n' "$PIN_C" >"$DS_DIR/state/quarantine"
buffer_offer 2>"$work/said" || fail "an image that failed here stopped the install"
{ is_off && said 'The newest buffer image did not start on this server after an update' && ! grep -q 'up -d' "$work/dc" 2>/dev/null; } || fail "an image that failed here was started: $(cat "$work/said")"
rm -f "$DS_DIR/state/quarantine" "$DS_DIR/state/history.log"
echo 'PASS: a rollback cannot leave the profile on without a pin, and keeps a buffer that was turned on since'

# ---- `buffer off`
running on
mkdir -p "$DS_DIR/$BUFFER_DIR_NAME/shares/s1" "$DS_DIR/$BUFFER_DIR_NAME/.trash/t1" "$DS_DIR/$BUFFER_DIR_NAME/.buffer-probe.left" "$DS_DIR/$BUFFER_DIR_NAME/lost+found"
: >"$DS_DIR/$BUFFER_DIR_NAME/shares/s1/segment"; : >"$DS_DIR/$BUFFER_DIR_NAME/.buffer-probe.left/data"
buffer_off 2>"$work/said" || fail "'buffer off' failed"
{ is_off && grep -qx 'DISTORTION_BUFFER=off' "$DS_DIR/.env" && ! grep -q PIN_BUFFER "$DS_DIR/state/images.env"; } || fail "'buffer off' left it on: $DISTORTION_BUFFER $PIN_BUFFER"
# What the buffer and the write test made is gone; what is not theirs (a disk's lost+found) stays.
[[ $(ls -A "$DS_DIR/$BUFFER_DIR_NAME") == "lost+found" ]] || fail "'buffer off' left what the buffer held, or deleted more: $(ls -A "$DS_DIR/$BUFFER_DIR_NAME")"
rmdir "$DS_DIR/$BUFFER_DIR_NAME/lost+found"
{ said 'Buffered streaming is off; the buffer and what it held are removed' && grep -q 'buffered streaming off$' "$DS_DIR/state/history.log" &&
  grep -qx '1|up -d --remove-orphans' "$work/dc"; } || fail "'buffer off': $(cat "$work/said")"
# It restarts the gateway: not during a call, unless --now.
running on; T_BUSY=1
if out=$( (buffer_off) 2>&1 ); then fail "'buffer off' went on during a call"; fi
[[ $out == *"A call is live. Turning buffered streaming off restarts the gateway"* && ! -e $work/dc ]] || fail "'buffer off' during a call: $out"
NOW=1
buffer_off 2>/dev/null || fail "'buffer off --now' failed"
is_off || fail "'buffer off --now' left it on"
# The buffer's folder is a disk of its own, mounted there (the container's /dev/shm stands in): a mount cannot be
# removed, only emptied. Off must end off all the same, and a resumed install must go on.
dir_name=$BUFFER_DIR_NAME
BUFFER_DIR_NAME=$(realpath -m --relative-to="$DS_DIR" "$shm")
find "$shm" -mindepth 1 -delete # what the write test's cases above left there
running on
mkdir -p "$shm/shares"; : >"$shm/shares/a-stream"; : >"$shm/not-the-buffers"
stopped buffer_off
[[ $STOPPED == 0 ]] || fail "'buffer off' stopped where the buffer's folder is a mount"
{ grep -qx 'DISTORTION_BUFFER=off' "$DS_DIR/.env" && ! grep -q PIN_BUFFER "$DS_DIR/state/images.env" && ! gateway_points_at_buffer &&
  [[ -d $shm && $(ls -A "$shm") == not-the-buffers ]]; } || fail "'buffer off' on a mount left it half on: $(cat "$DS_DIR/.env") $(ls -A "$shm")"
running on; T_BUFFER_UP=0
mkdir -p "$shm/shares"; : >"$shm/shares/a-stream"
stopped first_start
[[ $STOPPED == 0 ]] || fail "a buffer that cannot start stopped an install where its folder is a mount"
{ grep -qx 'DISTORTION_BUFFER=off' "$DS_DIR/.env" && [[ $(ls -A "$shm") == not-the-buffers ]]; } || fail "a buffer that cannot start on a mount was left on"
rm -f "$shm/not-the-buffers"
BUFFER_DIR_NAME=$dir_name
echo "PASS: 'buffer off' removes the buffer and what it held, and nothing else in its folder, also where the folder is a mount that cannot be removed"

# ---- the settings files are replaced only by one written in full
running off
before=$(cat "$DS_DIR/state/images.env")
declare -A some=([gateway]=docker.io/toughspirit/distortion-gateway@sha256:ee)
if (DS_DIR="$work/not-there"; write_pins some) 2>/dev/null; then fail "pins were written where they cannot be"; fi
write_pins some
[[ $(grep -c . "$DS_DIR/state/images.env") == 2 && $(cat "$DS_DIR/state/images.env") == *PIN_GATEWAY=*sha256:ee ]] || fail "the pins as written: $(cat "$DS_DIR/state/images.env")"
printf '%s\n' "$before" >"$DS_DIR/state/images.env"
# .env cannot be read (it is gone): the key is not set, no empty file takes its place, nothing is left lying.
running off; rm "$DS_DIR/.env"
if set_env_key DISTORTION_BUFFER on 2>/dev/null; then fail "a key was set in an .env that cannot be read"; fi
[[ $DISTORTION_BUFFER == off && ! -e $DS_DIR/.env && -z $(find "$DS_DIR" -maxdepth 1 -name '.env.*') ]] || fail "a failed write left: $(ls -A "$DS_DIR")"
# Turning the buffer on where the settings cannot be written: it says so, and nothing is started.
running off
(
  set_env_key() { return 1; }
  buffer_offer 2>"$work/said" || fail "settings that cannot be written stopped the install"
  { said "The settings could not be written in $DS_DIR (is the disk full?). 'sudo distortion buffer on' tries again." && [[ $DISTORTION_BUFFER == off ]] &&
    ! grep -q 'up -d' "$work/dc" 2>/dev/null && ! grep -q '^DISTORTION_BUFFER=on$' "$DS_DIR/.env"; } || fail "settings that cannot be written: $(cat "$work/said")"
) || exit 1
echo 'PASS: a settings file that cannot be written stays as it was, and the buffer is not started on half of its settings'

# ---- updates: the buffer's image is tried on its own
# Only the buffer has a new image: no copy of the data, nothing else is stopped, and it is watched for a minute.
running on; T_HUB=$PIN_D
rm -f "$DS_DIR/state/images.prev.env"
do_update manual 2>"$work/said" || fail "an update of the buffer alone failed"
{ [[ $PIN_BUFFER == "$PIN_D" ]] && grep -qx "PIN_BUFFER=$PIN_D" "$DS_DIR/state/images.env" && grep -q 'updated buffer: dd$' "$DS_DIR/state/history.log"; } ||
  fail "the buffer's new image was not kept: $PIN_BUFFER"
{ [[ $(grep -c -- '--no-deps buffer' "$work/dc") == 1 && ! -e $DS_DIR/state/images.prev.env ]] && ! grep -q 'snapshot\||stop' "$work/dc"; } ||
  fail "an update of the buffer alone copied the data or stopped the server: $(cat "$work/dc")"
do_update manual 2>"$work/said" || fail "an update with nothing new failed"
said 'Nothing to update.' || fail "nothing new: $(cat "$work/said")"
# `distortion check` only tells.
running on; T_HUB=$PIN_D
do_update check 2>"$work/said"
{ [[ $PIN_BUFFER == "$PIN_C" && ! -e $work/dc ]] && said "Run 'distortion update' to install."; } || fail "'check' changed something: $PIN_BUFFER"
# The new image does not become healthy: the buffer goes back to the one it ran, that image is skipped from then
# on, and the update does not count as failed.
running on; T_HUB=$PIN_D T_BUFFER_OK=0
do_update manual 2>"$work/said" || fail "a buffer image that does not start made the update fail"
{ [[ $PIN_BUFFER == "$PIN_C" && $DISTORTION_BUFFER == on ]] && grep -qx "PIN_BUFFER=$PIN_C" "$DS_DIR/state/images.env" && grep -qxF "$PIN_D" "$DS_DIR/state/quarantine" &&
  gateway_points_at_buffer && said 'buffer did not become healthy with its new image; it goes back to the previous one.'; } ||
  fail "a buffer image that does not start: $PIN_BUFFER $(cat "$work/said")"
T_BUFFER_OK=1
do_update manual 2>"$work/said" || fail "the update after a skipped image failed"
{ [[ $PIN_BUFFER == "$PIN_C" ]] && said 'failed here before; skipped until a newer image' && said 'Nothing to update.'; } || fail "an image that failed here was tried again: $(cat "$work/said")"
# A buffer that had no image (it could not be started before) and whose new one does not start either stays off,
# with its setting kept; one that starts is on again.
no_image() {
  running on
  printf '%s\n' PIN_GATEWAY=docker.io/toughspirit/distortion-gateway@sha256:aa >"$DS_DIR/state/images.env"
  load_pins; render_all; rm -f "$work/dc"
  T_HUB=$PIN_D
}
no_image; T_BUFFER_OK=0
do_update manual 2>"$work/said" || fail "a buffer that stays off made the update fail"
{ [[ -z $PIN_BUFFER && $DISTORTION_BUFFER == on ]] && ! gateway_points_at_buffer && said 'buffer did not become healthy; it stays off until a newer image is published.' &&
  grep -qx '1|up -d --remove-orphans' "$work/dc"; } || fail "a buffer without an image whose new one does not start: $PIN_BUFFER $(cat "$work/said")"
no_image
do_update manual 2>"$work/said" || fail "an update that brings the buffer back failed"
{ [[ $PIN_BUFFER == "$PIN_D" ]] && gateway_points_at_buffer; } || fail "the buffer did not come back with a new image: $PIN_BUFFER"
# The gateway and the buffer both have a new image, and the gateway's does not become healthy: everything goes back,
# the buffer to the image it ran, and only the gateway's image is marked as failed.
running on; T_HUB=$PIN_D T_HUB_GATEWAY=docker.io/toughspirit/distortion-gateway@sha256:bb T_HEALTHY=0
if do_update manual 2>"$work/said"; then fail "an update whose gateway is not healthy counted as done"; fi
{ [[ $PIN_GATEWAY == *sha256:aa && $PIN_BUFFER == "$PIN_C" ]] && grep -qx "PIN_BUFFER=$PIN_C" "$DS_DIR/state/images.env" && gateway_points_at_buffer &&
  grep -qx restore "$work/dc" && grep -qxF "$T_HUB_GATEWAY" "$DS_DIR/state/quarantine" && ! grep -qxF "$PIN_D" "$DS_DIR/state/quarantine"; } ||
  fail "going back after a failed update: $PIN_GATEWAY $PIN_BUFFER $(cat "$DS_DIR/state/quarantine")"
echo 'PASS: a new buffer image is tried on its own: kept when it starts, taken back and skipped when it does not, and never the reason an update fails'

# ---- `distortion rollback` on a server whose buffer was turned on after the last update
# The earlier pins do not name the buffer: it keeps the image it runs, and the gateway stays pointed at it.
turned_on_since() {
  running on; T_HEALTHY=1
  printf '%s\n' PIN_GATEWAY=docker.io/toughspirit/distortion-gateway@sha256:99 >"$DS_DIR/state/images.prev.env"
}
turned_on_since
roll_back "$work/snap.tar" 2>"$work/said" || fail "going back failed"
{ [[ $PIN_GATEWAY == *sha256:99 && $PIN_BUFFER == "$PIN_C" ]] && grep -qx "PIN_BUFFER=$PIN_C" "$DS_DIR/state/images.env" && gateway_points_at_buffer &&
  [[ $(compose_profiles) == tls,buffer ]] && grep -q -- '--no-deps buffer' "$work/dc" && said 'Back on the previous version'; } ||
  fail "going back lost a buffer that was turned on since: $PIN_GATEWAY $PIN_BUFFER"
# Unless that image failed here: then the buffer is off until an update finds another, and the server goes back.
turned_on_since
printf '%s\n' "$PIN_C" >"$DS_DIR/state/quarantine"
roll_back "$work/snap.tar" 2>"$work/said" || fail "going back without a buffer image failed"
{ [[ $PIN_GATEWAY == *sha256:99 && -z $PIN_BUFFER && $DISTORTION_BUFFER == on && $(compose_profiles) == tls ]] && ! gateway_points_at_buffer &&
  said 'buffer has no image to go back to' && ! grep -q -- '--no-deps buffer' "$work/dc"; } || fail "going back with a buffer image that failed here: $PIN_BUFFER $(cat "$work/said")"
rm -f "$DS_DIR/state/quarantine" "$DS_DIR/state/history.log" "$DS_DIR/state/images.prev.env"
echo 'PASS: going back keeps a buffer that was turned on since, or leaves it off when its image failed here'

# ---- the nightly check
running on
before=$(cat "$DS_DIR/.env")
buffer_nightly
[[ ! -e $DS_DIR/state/history.log ]] || fail "the nightly check wrote about an amount that fits"
# (1 MiB over, for the few kB the folders made by now take in the reserve)
T_FREE=$((RESERVE + 3 * GIB + 1024))
buffer_nightly; buffer_nightly
[[ $(grep -c 'no longer fit' "$DS_DIR/state/history.log") == 1 ]] || fail "the nightly check writes one line, once"
[[ $(tail -n 1 "$DS_DIR/state/history.log") == *"the 4 GiB of disk dedicated to it no longer fit this server (it has 3 GiB for it now)"* ]] ||
  fail "the nightly line: $(tail -n 1 "$DS_DIR/state/history.log")"
[[ $DISTORTION_BUFFER == on && $DISTORTION_BUFFER_MB == 4096 && $(cat "$DS_DIR/.env") == "$before" && ! -e $work/probed ]] ||
  fail "the nightly check changed the setting or ran the write test"
T_FREE=$((100 * GIB))
buffer_nightly
T_FREE=$((RESERVE + GIB / 2 + 1024))
buffer_nightly
[[ $(grep -c 'no longer fit' "$DS_DIR/state/history.log") == 2 && $(tail -n 1 "$DS_DIR/state/history.log") == *"(it has 512 MiB for it now)"* ]] ||
  fail "it writes again after the amount fitted in between: $(tail -n 1 "$DS_DIR/state/history.log")"
T_FREE=$((100 * GIB))
buffer_nightly
T_MMC=1
buffer_nightly
[[ $(grep -c 'no longer fit' "$DS_DIR/state/history.log") == 3 && $(tail -n 1 "$DS_DIR/state/history.log") == *"SD card"* ]] || fail "a disk that became one streams do not belong on"
# The amount that was dedicated fits exactly what is free.
running on; T_FREE=$((RESERVE + 4 * GIB + 1024))
buffer_nightly
[[ ! -e $DS_DIR/state/history.log ]] || fail "an amount equal to what is free was reported"
running off
buffer_nightly
[[ ! -e $DS_DIR/state/history.log && ! -e $work/probed ]] || fail "the nightly check ran with the buffer off"
echo 'PASS: the nightly check writes one history line when the dedicated disk no longer fits, and never changes the setting'

# ---- the status commands, from the service's status (version 2)
io() { # queueBytes oldestQueuedMs writeMsMax60 droppedSegments writeErrors
  printf '"io":{"queueBytes":%s,"queueSegments":2,"queueMaxBytes":134217728,"queueMaxSegments":4096,"oldestQueuedMs":%s,"writeMsLast":3,"writeMsMax60":%s,"writeMsMax":900,"slowOps":0,"droppedSegments":%s,"droppedBytes":0,"writeErrors":%s,"failedSegments":0,"removalsWaiting":0,"ioPressureSome10":null}' "$@"
}
LIVE='{"id":"a","owner":"u1","room":"r","state":"live","bytes":536870912,"segments":200,"firstSeq":0,"lastSeq":199,"storedStartUs":1000000,"storedEndUs":201000000,"viewers":3,"finishByMs":null,"unwrittenSegments":2,"lostSegments":0}'
FINISHING='{"id":"b","owner":"u2","room":"r","state":"finishing","bytes":104857600,"segments":40,"firstSeq":5,"lastSeq":44,"storedStartUs":5000000,"storedEndUs":50000000,"viewers":1,"finishByMs":1766666666000,"unwrittenSegments":0,"lostSegments":0}'
EMPTY='{"id":"c","owner":"u3","room":"r","state":"live","bytes":0,"segments":0,"firstSeq":null,"lastSeq":null,"storedStartUs":null,"storedEndUs":null,"viewers":0,"finishByMs":null,"unwrittenSegments":0,"lostSegments":0}'
status() { # state reason-or-null io streams
  printf '{"v":2,"state":"%s","reason":%s,"dedicatedBytes":4294967296,"capacityBytes":4294967296,"usedBytes":1288490189,"trashBytes":0,"minFreeBytes":1073741824,"floorBytes":258750000,%s,"streams":[%s]}' "$@"
}
show() { buffer_show 2>"$work/said"; }
running on
T_JSON=$(status ok null "$(io 3145728 2400 41 0 0)" "$LIVE,$FINISHING,$EMPTY")
show
for line in "  Disk space  4 GiB dedicated in $DS_DIR/data/buffer, 1.2 GiB in use" \
  '  Memory      up to 1.2 GiB; up to 128 MiB of it wait to be written to the disk' 'The service: ok' \
  '  Streams     2 running, 1 finishing' '    running    512 MiB, 3 min stored' '    finishing  100 MiB, 45 s stored' \
  '    running    0 MiB, 0 s stored' \
  '  Disk: 3 MiB waiting to be written, the oldest for 2 s; slowest write in the last minute 41 ms.'; do
  said "$line" || fail "'buffer status' lacks: $line: $(cat "$work/said")"
done
if said 'did not keep up' || said 'writes to the disk failed' || said 'reverse proxy'; then fail "'buffer status' reports what did not happen: $(cat "$work/said")"; fi
[[ $(buffer_status_line) == "Buffered streaming: 4 GiB of disk, 1.2 GiB in use, 3 streams; ok" ]] || fail "the line of 'distortion status': $(buffer_status_line)"
# Something was dropped: the second line, and only it.
T_JSON=$(status ok null "$(io 0 0 2100 7 0)" "")
show
{ said '  Disk: 0 MiB waiting to be written, the oldest for 0 s; slowest write in the last minute 2100 ms.' &&
  said 'The disk did not keep up: 7 parts of streams were lost since the service started. Viewers who were behind saw them skip.' &&
  ! said 'writes to the disk failed' && said '  Streams     0 running, 0 finishing'; } || fail "the status after drops: $(cat "$work/said")"
[[ $(buffer_status_line) == "Buffered streaming: 4 GiB of disk, 1.2 GiB in use, 0 streams; ok" ]] || fail "the line with no streams: $(buffer_status_line)"
# A write failed: the third line, and only it.
T_JSON=$(status ok null "$(io 1 100 5 0 4)" "$LIVE")
show
{ said '4 writes to the disk failed since the service started.' && ! said 'did not keep up' && said '  Disk: 1 MiB waiting to be written'; } ||
  fail "the status after failed writes: $(cat "$work/said")"
# A disk that refuses writes: the service refuses new streams, and both commands say why.
T_JSON=$(status refusing '"the disk refuses writes"' "$(io 134217728 9000 30000 12 9)" "$LIVE")
show
{ said 'The service: refusing new streams: the disk refuses writes' && said 'The disk did not keep up: 12 parts' && said '9 writes to the disk failed'; } ||
  fail "the status of a refusing service: $(cat "$work/said")"
[[ $(buffer_status_line) == "Buffered streaming: 4 GiB of disk, 1.2 GiB in use, 1 streams; refusing new streams: the disk refuses writes" ]] ||
  fail "the line of a refusing service: $(buffer_status_line)"
T_JSON=$(status refusing '"the free space left above Buffer:MinFreeBytes does not hold 60 seconds of one stream"' "$(io 0 0 0 0 0)" "")
[[ $(buffer_status_line) == *"; refusing new streams: the free space left above Buffer:MinFreeBytes does not hold 60 seconds of one stream" ]] || fail "a reason with a colon: $(buffer_status_line)"
# A stream's own state is never taken for the service's.
T_JSON='{"v":2,"streams":['$FINISHING'],"state":"ok","reason":null,"usedBytes":0,'$(io 0 0 0 0 0)'}'
[[ $(buffer_status_line) == "Buffered streaming: 4 GiB of disk, 0 GiB in use, 1 streams; ok" ]] || fail "the fields in another order: $(buffer_status_line)"
# No answer, or one of an older service.
T_JSON=""
show
{ said 'The service: running, but its status did not answer' && said "  Disk space  4 GiB dedicated in $DS_DIR/data/buffer" && ! said 'in use' && ! said 'Disk:'; } ||
  fail "the status without an answer: $(cat "$work/said")"
T_JSON='{"state":"ok","reason":null,"windowSeconds":600,"usedBytes":5,"streams":[]}'
[[ $(buffer_status_line) == "Buffered streaming: 4 GiB of disk; running, but its status did not answer" ]] || fail "an older service's status: $(buffer_status_line)"
# Behind the owner's own reverse proxy: the note on request bodies.
DISTORTION_TLS=external; T_JSON=$(status ok null "$(io 0 0 0 0 0)" "")
show
said 'Your reverse proxy must accept request bodies of 16 MiB on gateway.example.org' || fail "the reverse-proxy note"
running off
show
said "Off. 'sudo distortion buffer on' checks this server and turns it on." || fail "'buffer status' with the buffer off"
DISTORTION_BUFFER=on DISTORTION_BUFFER_MB=4096 DISTORTION_BUFFER_MEM_MB=1280 DISTORTION_BUFFER_QUEUE_MB=500
show
said 'Off: the DISTORTION_BUFFER_ values' || fail "'buffer status' with values that are not valid"
echo "PASS: 'buffer status' and 'status' read status v2: space, memory, streams, the disk line, the lost parts only when some were, the failed writes only when some did, and why it refuses"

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
# An .env of an older script (modes, shares, bitrate) is a server without the feature: nothing is carried over.
printf '%s\n' DISTORTION_BUFFER=disk DISTORTION_BUFFER_MB=3291 DISTORTION_BUFFER_STREAMS=2 DISTORTION_BUFFER_KBPS=20000 >"$fake/.env"
out=$(DS_DIR=$fake bash "$repo/install.sh" buffer status 2>&1) || fail "'buffer status' failed on an older .env: $out"
[[ $out == *"Off."* && $out != *"not valid"* ]] || fail "'buffer status' on an older .env: $out"
echo 'PASS: usage names the command, and its words reach it'
