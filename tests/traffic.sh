#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2329,SC2030,SC2031 # settings and stand-ins the loaded script reads; some cases run in a subshell
# Traffic limits: sizes, the provider's month and the day, what holds at which use, one reading after another, what
# standby does to the containers, the questions, and what is written for compose and the commands.
# Run in a disposable Linux container with Bash/coreutils; nothing is read from or written to the host:
#   docker run --rm -e VPS_OPTIMIZE_TEST_CONTAINER=1 -v "$PWD:/repo:ro" ubuntu:24.04 bash /repo/tests/traffic.sh
set -Eeuo pipefail
[[ -f /.dockerenv && ${VPS_OPTIMIZE_TEST_CONTAINER:-} == 1 ]] || { echo 'disposable Docker test container required' >&2; exit 1; }
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# Load definitions without running the install entry point.
# shellcheck disable=SC1090
source <(sed '$d' "$repo/install.sh")

fail() { echo "FAIL: $*" >&2; exit 1; }
# The zones are POSIX ones (no tzdata in the test image): Moscow's three hours ahead, New York's five behind.
EAST=MSK-3 WEST=EST5
at() { date -u -d "$1" +%s; }
G=$TRAFFIC_GB

# ---- sizes
for pair in '500=500' '500 GB=500' '500gb=500' ' 2 TB =2000' '2t=2000' '1.5 TB=1500' '1,5tb=1500' '20TB=20000' \
  '1=1' '10000000=10000000' '10000 tb=10000000' 'none=none' 'NONE=none' 'off=none' 'unlimited=none' '0=none'; do
  [[ $(traffic_parse_size "${pair%=*}") == "${pair#*=}" ]] || fail "the size '${pair%=*}' read as '$(traffic_parse_size "${pair%=*}" || true)'"
done
# shellcheck disable=SC2016 # text that must never be evaluated
for bad in '' 'a lot' '-5' '1.5' '1.5 GB' '1.25 TB' '5 MB' '10000001' '10001 TB' '2 TB a month' '12345678' '$(id)' '1e3'; do
  if traffic_parse_size "$bad" >/dev/null; then fail "'$bad' was taken for a size"; fi
done
[[ $(traffic_size_text 500) == '500 GB' && $(traffic_size_text 2000) == '2 TB' && $(traffic_size_text 1500) == '1.5 TB' &&
  $(traffic_size_text 1250) == '1250 GB' && $(traffic_size_text 20000) == '20 TB' ]] || fail "sizes as text"
[[ $(traffic_gb_text 0) == 0 && $(traffic_gb_text $((12 * G + 449999999))) == 12.4 && $(traffic_gb_text $((310 * G))) == 310 ]] ||
  fail "bytes as GB"
[[ $(traffic_gb '') == 0 && $(traffic_gb 200) == 200 && $(traffic_gb 0200) == 0 && $(traffic_gb x) == 0 ]] || fail "a setting as GB"
echo 'PASS: sizes are read in GB and TB, whole GB only, and anything else is refused'

# ---- the hosters
for p in hetzner digitalocean vultr linode oracle aws azure gcp ovh scaleway; do
  IFS='|' read -r usual count note <<<"$(traffic_provider_defaults "$p")"
  [[ $usual =~ ^[0-9]+$ && $count == out && -n $note ]] || fail "the defaults of $p: $usual|$count|$note"
done
[[ $(traffic_provider_defaults hetzner) == 20000\|* && $(traffic_provider_defaults oracle) == 10000\|* &&
  $(traffic_provider_defaults aws) == 100\|* && $(traffic_provider_defaults ovh) == 0\|* ]] || fail "the usual limits"
[[ $(traffic_provider_defaults '') == '0|ask|' && $(traffic_provider_defaults somewhere) == '0|ask|' ]] ||
  fail "an unknown hoster has a usual limit"
echo 'PASS: every hoster the installer knows has a usual limit or none, and counts outgoing traffic; an unknown one is asked'

# ---- one reading against the last
[[ $(traffic_delta 100 250) == 150 && $(traffic_delta 100 100) == 0 ]] || fail "a counter that went on"
[[ $(traffic_delta 5000 40) == 40 ]] || fail "a counter that started again counts from nothing"
[[ $(traffic_delta '' 40) == 0 && $(traffic_delta x 40) == 0 && $(traffic_delta 40 '') == 0 ]] || fail "no earlier reading counts something"
echo 'PASS: what moved since the last reading; a counter that started again is what it shows; a first reading is nothing'

# ---- the provider's month and the day
noon=$(at '2026-12-27 12:00:00')
[[ $(traffic_month_start "$noon" 1 UTC) == 2026-12-01 && $(traffic_month_start "$noon" 27 UTC) == 2026-12-27 &&
  $(traffic_month_start "$noon" 28 UTC) == 2026-11-28 ]] || fail "the month of 27 December"
[[ $(traffic_month_start "$(at '2027-01-05 00:00:00')" 15 UTC) == 2026-12-15 ]] || fail "a month that began last year"
[[ $(traffic_month_start "$(at '2027-03-01 00:00:00')" 1 UTC) == 2027-03-01 ]] || fail "the first second of a month"
[[ $(traffic_month_next 2026-12-01) == 2027-01-01 && $(traffic_month_next 2026-11-28) == 2026-12-28 &&
  $(traffic_month_next 2027-01-28) == 2027-02-28 && $(traffic_month_next 2027-08-09) == 2027-09-09 ]] || fail "the month after"
# 22:30 UTC on 31 December: next year already in the east, still the 31st in the west.
late=$(at '2026-12-31 22:30:00')
[[ $(traffic_day "$late" UTC) == 2026-12-31 && $(traffic_day "$late" $EAST) == 2027-01-01 && $(traffic_day "$late" $WEST) == 2026-12-31 ]] ||
  fail "the day by zone"
[[ $(traffic_month_start "$late" 1 $EAST) == 2027-01-01 && $(traffic_month_start "$late" 1 $WEST) == 2026-12-01 ]] || fail "the month by zone"
[[ $(traffic_day_next 2026-12-31) == 2027-01-01 && $(traffic_day_next 2028-02-28) == 2028-02-29 && $(traffic_day_next 2027-02-28) == 2027-03-01 ]] ||
  fail "the day after"
[[ $(traffic_midnight 2027-01-01 UTC) == "$(at '2027-01-01 00:00:00')" && $(traffic_midnight 2027-01-01 $EAST) == "$(at '2026-12-31 21:00:00')" &&
  $(traffic_midnight 2027-01-01 $WEST) == "$(at '2027-01-01 05:00:00')" ]] || fail "where a day starts"
echo 'PASS: the month starts on the provider'"'"'s day, days and months are the zone'"'"'s, across a year'"'"'s end and a leap day'

# ---- what holds
[[ $(traffic_state 0 0 0 0) == normal && $(traffic_state $((999 * G)) $((999 * G)) 0 0) == normal ]] || fail "no limits, yet a state"
[[ $(traffic_state $((979 * G)) 0 $((1000 * G)) 0) == normal && $(traffic_state $((980 * G)) 0 $((1000 * G)) 0) == standby &&
  $(traffic_state $((980 * G - 1)) 0 $((1000 * G)) 0) == normal ]] || fail "standby is at 98 % of the month"
[[ $(traffic_state 0 $((100 * G - 1)) 0 $((100 * G))) == normal && $(traffic_state 0 $((100 * G)) 0 $((100 * G))) == soft ]] ||
  fail "the day's limit holds from the limit on"
[[ $(traffic_state $((990 * G)) $((500 * G)) $((1000 * G)) $((100 * G))) == standby ]] || fail "standby goes before the day's limit"
[[ $(traffic_state $((9800000 * G)) 0 $((10000000 * G)) 0) == standby ]] || fail "the largest limit overflows"
[[ $(traffic_json soft 1798761600 2027-01-01 $((310 * G)) $((2000 * G))) == '{"v":1,"state":"soft","until":1798761600,"untilDay":"2027-01-01","monthUsed":310000000000,"monthLimit":2000000000000}' &&
  $(traffic_json standby 1798761600 2027-01-01) == '{"v":1,"state":"standby","until":1798761600,"untilDay":"2027-01-01","monthUsed":0,"monthLimit":0}' &&
  $(traffic_json normal 0 '') == '{"v":1,"state":"normal","until":0}' &&
  $(traffic_json normal 0 '' 5 10 ',"at":1') == '{"v":1,"state":"normal","until":0,"monthUsed":5,"monthLimit":10,"at":1}' &&
  $(traffic_json soft 9 2027-01-01 5 10 ',"at":1') == '{"v":1,"state":"soft","until":9,"untilDay":"2027-01-01","monthUsed":5,"monthLimit":10,"at":1}' ]] ||
  fail "the state file's text"
echo 'PASS: standby at 98 % of the month, the day'"'"'s limit at the limit, standby first; the file says the state and its end'

# ---- one reading after another
DS_DIR="$work/ds"
mkdir -p "$DS_DIR/state"
RTC_INTERFACE=eth0 DISTORTION_UPDATE_TIMEZONE=$EAST
DISTORTION_TRAFFIC_MONTH_GB=1000 DISTORTION_TRAFFIC_DAY_GB=100 DISTORTION_TRAFFIC_COUNT=out DISTORTION_TRAFFIC_RESET_DAY=1
traffic_enabled || fail "limits are set, yet the feature is off"
traffic_load
t=$(at '2026-12-10 09:00:00')
traffic_advance $((50 * G)) $((70 * G)) "$t" eth0
[[ $TR_MONTH_BYTES == 0 && $TR_DAY_BYTES == 0 && $TR_STATE == normal && $TR_MONTH == 2026-12-01 && $TR_DAY == 2026-12-10 ]] ||
  fail "the first reading counted what the server sent before the limits: $TR_MONTH_BYTES"
traffic_advance $((90 * G)) $((100 * G)) $((t + 60)) eth0
[[ $TR_MONTH_BYTES == $((30 * G)) && $TR_DAY_BYTES == $((30 * G)) ]] || fail "only outgoing traffic counts: $TR_DAY_BYTES"
# The file round trip keeps it.
traffic_store; traffic_load
[[ $TR_TX == $((100 * G)) && $TR_IFACE == eth0 && $TR_DAY_BYTES == $((30 * G)) && $TR_STATE == normal ]] || fail "the state file lost something"
[[ $(stat -c %a "$(traffic_file)") == 600 && $(ls "$DS_DIR/state") == traffic ]] || fail "the state file's mode, or a file left beside it"
# A reboot: the counters start again; what they show moved since.
traffic_advance $((1 * G)) $((5 * G)) $((t + 120)) eth0
[[ $TR_DAY_BYTES == $((35 * G)) ]] || fail "after a reboot: $TR_DAY_BYTES"
# Another interface: a new start, nothing counted.
traffic_advance $((900 * G)) $((900 * G)) $((t + 180)) ens3
[[ $TR_DAY_BYTES == $((35 * G)) && $TR_IFACE == ens3 ]] || fail "another interface's counters were counted"
# The day's limit: until the next day starts in the server's zone.
traffic_advance $((900 * G)) $((965 * G)) $((t + 240)) ens3
[[ $TR_STATE == soft && $TR_DAY_BYTES == $((100 * G)) && $TR_UNTIL_DAY == 2026-12-11 && $TR_UNTIL == "$(at '2026-12-10 21:00:00')" ]] ||
  fail "the day's limit: $TR_STATE until $TR_UNTIL_DAY ($TR_UNTIL)"
# The next day: the day starts from nothing, the month goes on.
traffic_advance $((900 * G)) $((966 * G)) "$(at '2026-12-10 21:00:30')" ens3
[[ $TR_STATE == normal && $TR_DAY == 2026-12-11 && $TR_DAY_BYTES == $((1 * G)) && $TR_MONTH_BYTES == $((101 * G)) && $TR_UNTIL == 0 && -z $TR_UNTIL_DAY ]] ||
  fail "a new day: $TR_STATE, $TR_DAY_BYTES of the day, $TR_MONTH_BYTES of the month"
# 98 % of the month: standby until the provider's month starts again.
traffic_advance $((900 * G)) $((1845 * G)) "$(at '2026-12-20 10:00:00')" ens3
[[ $TR_STATE == standby && $TR_MONTH_BYTES == $((980 * G)) && $TR_UNTIL_DAY == 2027-01-01 && $TR_UNTIL == "$(at '2026-12-31 21:00:00')" ]] ||
  fail "standby: $TR_STATE at $TR_MONTH_BYTES until $TR_UNTIL_DAY ($TR_UNTIL)"
# The new month: everything from nothing.
traffic_advance $((900 * G)) $((1846 * G)) "$(at '2026-12-31 21:00:10')" ens3
[[ $TR_STATE == normal && $TR_MONTH == 2027-01-01 && $TR_MONTH_BYTES == $((1 * G)) ]] || fail "a new month: $TR_STATE, $TR_MONTH_BYTES"
# Both directions.
DISTORTION_TRAFFIC_COUNT=both
traffic_advance $((910 * G)) $((1850 * G)) "$(at '2026-12-31 21:01:10')" ens3
[[ $TR_MONTH_BYTES == $((15 * G)) ]] || fail "both directions: $TR_MONTH_BYTES"
# A provider's month that starts on the 15th.
DISTORTION_TRAFFIC_RESET_DAY=15
traffic_advance $((910 * G)) $((1850 * G)) "$(at '2027-01-10 12:00:00')" ens3
[[ $TR_MONTH == 2026-12-15 ]] || fail "the month of a provider that starts on the 15th: $TR_MONTH"
DISTORTION_TRAFFIC_RESET_DAY=31
[[ $(traffic_reset_day) == 1 ]] || fail "a reset day no month has was taken"
# A damaged state file starts from nothing, and nothing in it is run.
# shellcheck disable=SC2016 # text that must never be evaluated
printf '%s\n' 'TR_STATE=$(touch /tmp/ran)' 'TR_MONTH_BYTES=many' 'TR_DAY_BYTES=7' 'PATH=/nowhere' 'TR_IFACE=eth0; id' >"$(traffic_file)"
traffic_load
[[ $TR_STATE == normal && $TR_MONTH_BYTES == 0 && $TR_DAY_BYTES == 7 && -z $TR_IFACE && $PATH != /nowhere && ! -e /tmp/ran ]] ||
  fail "a damaged state file: $TR_STATE $TR_MONTH_BYTES $TR_DAY_BYTES '$TR_IFACE'"
echo 'PASS: a first reading counts nothing; then what moved, by direction; reboots, another interface, the day, the month, 98 %'

# ---- the tick: files, containers, history
rm -rf "$DS_DIR"; mkdir -p "$DS_DIR/state"
sys="$work/sys"; mkdir -p "$sys/eth0/statistics"
TRAFFIC_SYS=$sys
reading() { echo "$1" >"$sys/eth0/statistics/rx_bytes"; echo "$2" >"$sys/eth0/statistics/tx_bytes"; }
NOW=$(at '2026-12-10 09:00:00')
traffic_now() { printf '%s' "$NOW"; }
# Docker as the tick sees it: which containers run, and every change asked of it.
RUNNING=" livekit p2p buffer gateway "
: >"$work/docker"
docker() {
  case $1 in
    inspect) if [[ $RUNNING == *" ${4#distortion-} "* ]]; then echo true; else echo false; fi ;;
    stop) echo "stop ${4#distortion-}" >>"$work/docker" ;;
    restart) echo "restart ${2#distortion-}" >>"$work/docker" ;;
  esac
}
stack_up() { echo "up" >>"$work/docker"; }
asked() { tr '\n' ',' <"$work/docker"; }
state_json() { cat "$DS_DIR/$TRAFFIC_DIR_NAME/state.json"; }
# counts dayUsed dayEnds monthEnds -> what the file says of the counts now, with the 10 GB a month and 1 GB a day below
counts() {
  printf ',"at":%s,"count":"out","dayUsed":%s,"dayLimit":1000000000,"dayEnds":%s,"monthStop":9800000000,"monthEnds":%s}' \
    "$NOW" "$1" "$(at "$2")" "$(at "$3")"
}
events() { cat "$DS_DIR/state/history.log" 2>/dev/null || true; }
DISTORTION_TRAFFIC_MONTH_GB=10 DISTORTION_TRAFFIC_DAY_GB=1 DISTORTION_TRAFFIC_COUNT=out DISTORTION_TRAFFIC_RESET_DAY=1 DISTORTION_TRAFFIC_IFACE=""

# No limits: the tick does nothing at all.
(DISTORTION_TRAFFIC_MONTH_GB="" DISTORTION_TRAFFIC_DAY_GB=""; reading 1 1; traffic_tick)
[[ -z $(ls "$DS_DIR/state") && ! -e $DS_DIR/$TRAFFIC_DIR_NAME ]] || fail "a tick without limits wrote something"

reading 0 $((5 * G)); traffic_tick
[[ $(state_json) == '{"v":1,"state":"normal","until":0,"monthUsed":0,"monthLimit":10000000000'"$(counts 0 '2026-12-10 21:00:00' '2026-12-31 21:00:00')" && -z $(asked) ]] ||
  fail "the first tick: $(state_json) $(asked)"
[[ $(stat -c %a "$DS_DIR/$TRAFFIC_DIR_NAME") == 755 && $(stat -c %a "$DS_DIR/$TRAFFIC_DIR_NAME/state.json") == 644 &&
  $(ls -A "$DS_DIR/$TRAFFIC_DIR_NAME") == state.json ]] || fail "the published file: its mode, or a file left beside it"
[[ $(traffic_status_line) == 'Traffic: today 0 of 1 GB, this month 0 of 10 GB; within the limits' ]] || fail "the status line: $(traffic_status_line)"

# The day's limit: the file says soft; no container is touched.
NOW=$((NOW + 60)); reading 0 $((5 * G + 12 * G / 10)); traffic_tick
[[ $(state_json) == "{\"v\":1,\"state\":\"soft\",\"until\":$(at '2026-12-10 21:00:00'),\"untilDay\":\"2026-12-11\",\"monthUsed\":1200000000,\"monthLimit\":10000000000$(counts 1200000000 '2026-12-10 21:00:00' '2026-12-31 21:00:00')" && -z $(asked) ]] ||
  fail "the day's limit: $(state_json) $(asked)"
[[ $(events) == *"the day's limit is reached"*"until 2026-12-11"* ]] || fail "the history of the day's limit: $(events)"
[[ $(traffic_status_line) == "Traffic: today 1.2 of 1 GB, this month 1.2 of 10 GB; the day's limit is reached: streams at 720p30, no release sharing until 2026-12-11" ]] ||
  fail "the status line past the day's limit: $(traffic_status_line)"
traffic_held livekit && fail "LiveKit counts as stopped on purpose while only the day's limit holds"

# The month's limit (98 %): what carries traffic stops, the gateway restarts once, the file says standby.
NOW=$(at '2026-12-12 10:00:00'); reading 0 $((5 * G + 99 * G / 10)); traffic_tick
[[ $(asked) == 'stop livekit,stop p2p,stop buffer,restart gateway,' ]] || fail "going on standby asked: $(asked)"
[[ $(state_json) == "{\"v\":1,\"state\":\"standby\",\"until\":$(at '2026-12-31 21:00:00'),\"untilDay\":\"2027-01-01\",\"monthUsed\":9900000000,\"monthLimit\":10000000000$(counts 8700000000 '2026-12-12 21:00:00' '2026-12-31 21:00:00')" ]] || fail "standby: $(state_json)"
[[ -f $DS_DIR/state/traffic-standby && $(events) == *"on standby until 2027-01-01"* ]] || fail "standby left no mark or no history"
[[ $(traffic_status_line) == *"; ON STANDBY until 2027-01-01: the month's limit is reached" ]] || fail "the status line on standby: $(traffic_status_line)"
traffic_standby || fail "traffic_standby on standby"
for c in livekit p2p buffer; do traffic_held "$c" || fail "$c is stopped on standby, yet counts for the server's health"; done
traffic_held gateway && fail "the gateway counts as stopped on purpose"
# The next minutes: nothing is restarted again; what is stopped stays; what something started is stopped again.
RUNNING=" gateway "; : >"$work/docker"
NOW=$((NOW + 60)); traffic_tick
[[ -z $(asked) ]] || fail "a later tick on standby asked: $(asked)"
RUNNING=" gateway livekit "
NOW=$((NOW + 60)); traffic_tick
[[ $(asked) == 'stop livekit,' ]] || fail "LiveKit started on standby was not stopped again: $(asked)"
# While an update holds the lock the state is written and the containers wait for the next minute.
RUNNING=" gateway livekit "; : >"$work/docker"
(exec 7>"$DS_DIR/state/lock"; flock 7; sleep 4) &
holder=$!
sleep 1
NOW=$((NOW + 60)); traffic_tick
[[ -z $(asked) && $(state_json) == *standby* ]] || fail "a tick under another command's lock: $(asked)"
wait "$holder"
# The caller that holds the lock itself says so.
TRAFFIC_LOCKED=1 traffic_tick
[[ $(asked) == 'stop livekit,' ]] || fail "a tick of the lock's holder: $(asked)"
# The provider's month starts again: everything is started, once.
RUNNING=" gateway "; : >"$work/docker"
NOW=$(at '2026-12-31 21:00:20'); traffic_tick
[[ $(asked) == 'up,' && $(state_json) == '{"v":1,"state":"normal","until":0,"monthUsed":0,"monthLimit":10000000000'"$(counts 0 '2027-01-01 21:00:00' '2027-01-31 21:00:00')" && ! -e $DS_DIR/state/traffic-standby ]] ||
  fail "the end of standby: $(asked) $(state_json)"
[[ $(events) == *"standby is over, the server runs again"* ]] || fail "the history of the end of standby"
NOW=$((NOW + 60)); traffic_tick
[[ $(asked) == 'up,' ]] || fail "the server was started twice: $(asked)"
traffic_standby && fail "traffic_standby after the month began"
# Only a day's limit, both directions: the month has no limit and no standby. An end that cannot be worked out leaves
# the counts out, and the state still holds.
(
  DISTORTION_TRAFFIC_MONTH_GB="" DISTORTION_TRAFFIC_COUNT=both
  traffic_load
  [[ $(traffic_counts) == *'"count":"both"'*'"dayLimit":1000000000,'*'"monthStop":0,'* ]] || fail "only a day's limit: $(traffic_counts)"
  traffic_midnight() { return 1; }
  [[ -z $(traffic_counts) ]] || fail "counts without an end: $(traffic_counts)"
  TR_STATE=soft TR_UNTIL=9 TR_UNTIL_DAY=2027-01-02 DS_DIR="$work/noend"
  traffic_publish || fail "the state is not published without the counts"
  [[ $(state_json) == '{"v":1,"state":"soft","until":9,"untilDay":"2027-01-02","monthUsed":'*',"monthLimit":0}' ]] || fail "the state without the counts: $(state_json)"
) || exit 1
# An interface whose counters cannot be read: noted once, nothing counted, nothing broken.
: >"$work/docker"; before=$(cat "$(traffic_file)")
(DISTORTION_TRAFFIC_IFACE=wan9; traffic_tick; traffic_tick)
[[ $(grep -c "interface 'wan9' cannot be read" "$DS_DIR/state/history.log") == 1 && $(cat "$(traffic_file)") == "$before" && -z $(asked) ]] ||
  fail "an unreadable interface"
echo 'PASS: the tick writes the state for the gateway; standby stops LiveKit, p2p and the buffer and restarts the gateway once; a new month starts them'

# ---- turning the limits off on standby brings the server back
: >"$DS_DIR/.env"
systemctl() { :; }
DS_BIN="$work/distortion"
# The timer's units are written to a folder of the test.
units="$work/units"; mkdir -p "$units"
timer=$(declare -f traffic_timer); eval "${timer//\/etc\/systemd\/system/$units}"
NOW=$(at '2027-01-20 10:00:00'); reading 0 $((5 * G + 30 * G)); traffic_tick
traffic_standby || fail "the server did not go on standby again"
RUNNING=" gateway "; : >"$work/docker"
(traffic_off) 2>/dev/null
load_env
[[ $(asked) == 'up,' && $(state_json) == '{"v":1,"state":"normal","until":0}' && ! -e $(traffic_file) ]] || fail "'traffic off' on standby: $(asked)"
[[ -z $DISTORTION_TRAFFIC_MONTH_GB && -z $DISTORTION_TRAFFIC_DAY_GB ]] || fail "'traffic off' kept the limits"
traffic_enabled && fail "limits are off, yet the feature is on"
echo "PASS: 'traffic off' removes the limits and starts a server that was on standby"

# ---- the questions, unattended
ASSUME_YES=1 PROVIDER=hetzner
: >"$DS_DIR/.env"
(traffic_choose) 2>/dev/null && fail "without TRAFFIC_MONTH_GB an unattended install set limits"
load_env
traffic_enabled && fail "an unattended install without answers has limits"
# The month given: a tenth of it a day, the hoster's direction, the month from the 1st.
(TRAFFIC_MONTH_GB='2 TB'; traffic_choose) 2>/dev/null || fail "TRAFFIC_MONTH_GB='2 TB' was refused"
load_env
[[ $DISTORTION_TRAFFIC_MONTH_GB == 2000 && $DISTORTION_TRAFFIC_DAY_GB == 200 && $DISTORTION_TRAFFIC_COUNT == out && $DISTORTION_TRAFFIC_RESET_DAY == 1 ]] ||
  fail "the defaults for 2 TB: $DISTORTION_TRAFFIC_MONTH_GB $DISTORTION_TRAFFIC_DAY_GB $DISTORTION_TRAFFIC_COUNT $DISTORTION_TRAFFIC_RESET_DAY"
[[ $(traffic_summary) == '2 TB a month, standby at 98 %, month starts on day 1; 200 GB a day; outgoing traffic of eth0 counts' ]] ||
  fail "the summary: $(traffic_summary)"
[[ $(stat -c %a "$DS_DIR/.env") == 600 ]] || fail ".env is not private after the limits were saved"
# Everything given; an unknown hoster counts both directions unless told.
PROVIDER=unknown
(DISTORTION_TRAFFIC_COUNT=""; TRAFFIC_MONTH_GB=500 TRAFFIC_DAY_GB=20 TRAFFIC_RESET_DAY=15; traffic_choose) 2>/dev/null || fail "all answers given were refused"
load_env
[[ $DISTORTION_TRAFFIC_MONTH_GB == 500 && $DISTORTION_TRAFFIC_DAY_GB == 20 && $DISTORTION_TRAFFIC_COUNT == both && $DISTORTION_TRAFFIC_RESET_DAY == 15 ]] ||
  fail "the answers given: $DISTORTION_TRAFFIC_MONTH_GB $DISTORTION_TRAFFIC_DAY_GB $DISTORTION_TRAFFIC_COUNT $DISTORTION_TRAFFIC_RESET_DAY"
(TRAFFIC_MONTH_GB=500 TRAFFIC_COUNT=out; traffic_choose) 2>/dev/null || fail "TRAFFIC_COUNT=out was refused"
load_env
[[ $DISTORTION_TRAFFIC_COUNT == out ]] || fail "TRAFFIC_COUNT=out was not kept"
# Only a day's limit.
(TRAFFIC_MONTH_GB=none TRAFFIC_DAY_GB=50; traffic_choose) 2>/dev/null || fail "a day's limit alone was refused"
load_env
[[ -z $DISTORTION_TRAFFIC_MONTH_GB && $DISTORTION_TRAFFIC_DAY_GB == 50 ]] || fail "a day's limit alone: '$DISTORTION_TRAFFIC_MONTH_GB' '$DISTORTION_TRAFFIC_DAY_GB'"
traffic_enabled || fail "a day's limit alone does not turn the feature on"
# What is no answer ends the command and changes nothing.
for bad in 'TRAFFIC_MONTH_GB=lots' 'TRAFFIC_MONTH_GB=100 TRAFFIC_DAY_GB=200' 'TRAFFIC_MONTH_GB=100 TRAFFIC_COUNT=in' 'TRAFFIC_MONTH_GB=100 TRAFFIC_RESET_DAY=31'; do
  # shellcheck disable=SC2086 # several assignments in one string
  if (declare $bad; traffic_choose) 2>/dev/null; then fail "'$bad' was taken"; fi
  load_env
  [[ -z $DISTORTION_TRAFFIC_MONTH_GB && $DISTORTION_TRAFFIC_DAY_GB == 50 ]] || fail "'$bad' changed the limits"
done
echo 'PASS: unattended, the month given sets a tenth of it a day; without it there are no limits; a wrong answer changes nothing'

# ---- the offer is made once
ASSUME_YES=1 PROVIDER=unknown
printf '%s\n' RTC_INTERFACE=eth0 >"$DS_DIR/.env"
DISTORTION_TRAFFIC_MONTH_GB="" DISTORTION_TRAFFIC_DAY_GB=""
rm -f "$DS_DIR/state/traffic-asked"
out=$( (traffic_offer) 2>&1)
[[ $out == *"Traffic limits (optional)"* && $out == *"No limits."* && -f $DS_DIR/state/traffic-asked ]] || fail "the first offer: $out"
out=$( (traffic_offer) 2>&1)
[[ -z $out ]] || fail "the offer was made again to an owner who wanted no limits: $out"
rm -f "$DS_DIR/state/traffic-asked"
out=$( (TRAFFIC_MONTH_GB='1 TB'; traffic_offer) 2>&1)
load_env
[[ $out == *"Traffic limits: 1 TB a month"* && $DISTORTION_TRAFFIC_MONTH_GB == 1000 && $DISTORTION_TRAFFIC_DAY_GB == 100 ]] || fail "the offer with an answer: $out"
out=$( (traffic_offer) 2>&1)
[[ $out == *"Set before: 1 TB a month"* ]] || fail "a server that has limits is asked again: $out"
echo 'PASS: the installer asks once; a server with limits says them, one without is left alone'

# ---- compose, the folders, the timer
GATEWAY_DOMAIN=gateway.example.org LIVEKIT_DOMAIN=livekit.example.org TURN_DOMAIN=turn.example.org
DISTORTION_TLS=caddy DISTORTION_BUFFER=off
render_compose
c="$DS_DIR/compose.yml"
gateway=$(sed -n '/^  gateway:$/,/^  chat-relay:$/p' "$c"); p2p=$(sed -n '/^  p2p:$/,/^  livekit:$/p' "$c")
[[ $gateway == *"      Traffic__StateFile: /app/traffic/state.json"* && $gateway == *"      - $DS_DIR/traffic:/app/traffic:ro"* ]] ||
  fail "the gateway is not given the traffic state"
[[ $p2p == *"      P2p__TrafficStateFile: /traffic/state.json"* && $p2p == *"      - $DS_DIR/traffic:/traffic:ro"* ]] ||
  fail "distortion-p2p is not given the traffic state"
DISTORTION_TRAFFIC_MONTH_GB=1000; traffic_timer
grep -q "^ExecStart=$DS_BIN traffic tick$" "$units/distortion-traffic.service" || fail "the timer's service"
grep -q '^OnCalendar=minutely$' "$units/distortion-traffic.timer" || fail "the timer's unit"
DISTORTION_TRAFFIC_MONTH_GB="" DISTORTION_TRAFFIC_DAY_GB=""; traffic_timer
[[ -z $(ls "$units") ]] || fail "the timer's units stay without limits"
echo 'PASS: the gateway and distortion-p2p read the state read-only; the timer is there only while a limit is set'

# ---- the command line
[[ $(bash "$repo/install.sh" --help 2>&1) == *"distortion traffic status|set|off"* ]] || fail "usage"
fake="$work/installed"
mkdir -p "$fake/state"
: >"$fake/.env"; : >"$fake/state/images.env"; : >"$fake/compose.yml"
if out=$(DS_DIR=$fake bash "$repo/install.sh" traffic sideways 2>&1); then fail "an unknown traffic word was taken"; fi
[[ $out == *"Usage: distortion traffic status | set | off"* && $out != *"Unknown option"* ]] || fail "the words after 'traffic' are not passed to it: $out"
out=$(DS_DIR=$fake bash "$repo/install.sh" traffic status 2>&1) || fail "'traffic status' failed on an installed server: $out"
[[ $out == *"Off. 'sudo distortion traffic set' asks for the limits."* ]] || fail "'traffic status' without limits: $out"
out=$(DS_DIR=$fake bash "$repo/install.sh" traffic tick 2>&1) || fail "the timer's tick failed on a server without limits: $out"
[[ -z $out && $(ls "$fake/state") == images.env ]] || fail "a tick without limits said or wrote something: $out"
if out=$(DS_DIR=$fake bash "$repo/install.sh" traffic set </dev/null 2>&1); then fail "'traffic set' without a terminal and without --yes went on"; fi
[[ $out == *"No terminal to ask questions in"* ]] || fail "'traffic set' without a terminal: $out"
echo 'PASS: usage names the command, its words reach it, and the tick is silent where no limit is set'
