#!/usr/bin/env bash
# shellcheck disable=SC2034 # settings the loaded script reads
# The configuration the script writes: LiveKit's and Caddy's files and their sums in compose.yml, by which a part is
# started again when its file is another one and left alone when it is not; the images it names, with what an older
# script left of them in .env; a configuration that a call put off, and which script it is of; a call that begins
# while an update runs, or while `distortion rollback` asks.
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

buffers() { grep -E '^  packet_buffer_size_(video|audio): [0-9]+$' "$1"; }
[[ $(buffers "$DS_DIR/config/livekit.yaml" | wc -l) == 2 &&
  $(buffers "$DS_DIR/config/livekit.yaml") == "$(buffers "$repo/k8s/helm/distortion/files/setup.sh")" ]] ||
  fail "the script and the Helm chart give LiveKit other packet buffers"
echo 'PASS: LiveKit gets the same packet buffers from the script and from the Helm chart'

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

# ---- the images
[[ $(image_repo docker.io/a/b:1@sha256:c) == docker.io/a/b && $(image_repo registry.example.org:5000/b:1) == registry.example.org:5000/b &&
  $(image_repo registry.example.org:5000/b) == registry.example.org:5000/b ]] || fail "the name of an image"
for part in chat-relay livekit caddy; do
  ref=$(comp_default "$part")
  [[ $ref =~ ^docker\.io/[a-z0-9/-]+:v?[0-9]+(\.[0-9]+)+@sha256:[0-9a-f]{64}$ ]] || fail "$part is not named by version and digest: $ref"
  # This container has neither curl nor Docker: a pin comes out only when nobody is asked for it.
  [[ $(target_pin "$part") == "$(image_repo "$ref")@${ref#*@}" ]] || fail "$part: the digest it is named by is not its pin"
done
chart="$repo/k8s/helm/distortion/values.yaml"
[[ $(comp_default chat-relay) == "$(sed -n 's/^  chatRelay: //p' "$chart")" && $(comp_default livekit) == "$(sed -n 's/^  livekit: //p' "$chart")" ]] ||
  fail "the script and the Helm chart name different images"
echo 'PASS: the relay, LiveKit and Caddy are named by version and digest, the digest is the pin, and the Helm chart names the same'

# old_env image: .env as an older script wrote it on a test server, with this image for LiveKit
old_env() {
  printf '%s\n' '# After editing, run: distortion apply' DISTORTION_TLS=caddy DISTORTION_IMAGE_GATEWAY=docker.io/toughspirit/distortion-gateway:develop \
    DISTORTION_IMAGE_CHAT_RELAY=docker.io/evoluhq/relay:4.2.13 "DISTORTION_IMAGE_LIVEKIT=$1" DISTORTION_IMAGE_CADDY=docker.io/livekit/caddyl4:v2.11.3 \
    "GATEWAY_DOMAIN=$GATEWAY_DOMAIN" "LIVEKIT_KEYS=$LIVEKIT_KEYS" >"$DS_DIR/.env"
  load_env
}
old_env docker.io/livekit/livekit-server:v1.13.4
for part in chat-relay livekit caddy; do
  [[ $(comp_ref "$part") == "$(comp_default "$part")" ]] || fail "an older .env keeps $part at $(comp_ref "$part")"
done
[[ $(comp_ref gateway) == docker.io/toughspirit/distortion-gateway:develop ]] || fail "a test server lost its tag: $(comp_ref gateway)"
grep -vE '^DISTORTION_IMAGE_(CHAT_RELAY|LIVEKIT|CADDY)=' "$DS_DIR/.env" >"$work/env"
render_all
diff "$work/env" "$DS_DIR/.env" || fail "an older .env was not brought up to date"
[[ $(stat -c %a "$DS_DIR/.env") == 600 ]] || fail ".env is open to others"
old_env registry.example.org/livekit:1
grep -vE '^DISTORTION_IMAGE_(CHAT_RELAY|CADDY)=' "$DS_DIR/.env" >"$work/env"
render_all
[[ $(comp_ref livekit) == registry.example.org/livekit:1 ]] || fail "an image of the owner's was replaced by $(comp_ref livekit)"
diff "$work/env" "$DS_DIR/.env" || fail "the line of the owner's image did not stay alone"
echo "PASS: what an older .env says of their versions does not count and goes; another image and our own images' tag stay"

unset "${!DISTORTION_IMAGE_@}"
DISTORTION_IMAGE_CADDY=registry.example.org/caddy:2
write_env 2>/dev/null
[[ $(sed -n 's/^DISTORTION_IMAGE_//p' "$DS_DIR/.env") == "GATEWAY=docker.io/toughspirit/distortion-gateway:main
P2P=docker.io/toughspirit/distortion-p2p:main
EXTERNAL_INTEGRATIONS=docker.io/toughspirit/distortion-external-integrations:main
CADDY=registry.example.org/caddy:2
BUFFER=docker.io/toughspirit/distortion-buffer:main" ]] || fail "a new .env names these images: $(grep '^DISTORTION_IMAGE_' "$DS_DIR/.env")"
echo 'PASS: a new .env names our own images and what the owner chose, not the three the script names'

# ---- a configuration that a call put off
# Stand-ins: the call, and what reaches Docker, the firewall and systemd.
call=1 started=0
livekit_busy() { [[ $call == 1 ]]; }
stack_up() { started=$((started + 1)); }
for f in prepare_dirs open_swarm_port install_timer; do eval "$f() { :; }"; done
apply_script_changes nightly 2>/dev/null
[[ $started == 0 ]] || fail "a configuration was started during a call"
call=0
apply_script_changes nightly 2>/dev/null
[[ $started == 0 ]] || fail "what a call put off was started later in the same run"
PUT_OFF=0 # the next run
render_all
apply_script_changes nightly 2>/dev/null
[[ $started == 1 ]] || fail "a configuration that a call put off is not started once its files are written"
apply_script_changes nightly 2>/dev/null
[[ $started == 1 ]] || fail "the same configuration was started again"
echo 'PASS: a configuration that a call put off is started by the next run, also when its files are written already, and only once'

# ---- which script a configuration is of: another one can have the same number
# script_with line: a script of its own with this number: the installer, stand-ins for the server and the line. It ends
# as a nightly run does, during a call with CALL=1.
cat >"$work/stand-ins" <<'END'
livekit_busy() { [[ $CALL == 1 ]]; }
stack_up() { echo up >>"$DS_DIR/started"; }
for f in render_all prepare_dirs open_swarm_port install_timer; do eval "$f() { :; }"; done
END
script_with() { sed '$d' "$repo/install.sh"; cat "$work/stand-ins"; printf '%s\n' "$1" 'apply_script_changes nightly'; }
run() { script_with "$1" >"$work/script.sh"; bash "$work/script.sh" 2>/dev/null; }
starts() { local n; n=$(grep -c . "$DS_DIR/started" || true); [[ $n == "$1" ]] || fail "$2 (started $n times, not $1)"; }
export DS_DIR CALL=0
rm "$DS_DIR/state/script"
run '# one'; run '# one'
starts 1 "the configuration of the same script was started twice"
CALL=1 run '# another'
starts 1 "a configuration was started during a call"
run '# another'
starts 2 "a script that a call put off is taken for the one before, which has the same number"
# shellcheck disable=SC2016 # expanded by the script that runs
{
  # A newer script takes the file's place while one runs: the one that ran is the one that is noted.
  replaced='stack_up() { echo up >>"$DS_DIR/started"; echo "# newer" >"$0.new"; mv "$0.new" "$0"; }'
  run "$replaced"; run "$replaced"
  starts 3 "a script that was replaced while it ran is not the one that is noted"
  # Under curl|bash the script has no file (a file called main, as bash calls it then, is not the script): the command is
  # fetched, and it is what is noted.
  script_with '# fetched' >"$work/fetched"
  mkdir "$work/folder"; echo 'echo another program' >"$work/folder/main"
  { sed '$d' "$repo/install.sh"; cat "$work/stand-ins"; printf '%s\n' 'curl() { cp "$FETCHED" "${@: -1}"; }' install_self rewrite_configuration; } |
    (cd "$work/folder"; FETCHED="$work/fetched" bash) 2>/dev/null
}
cmp "$work/fetched" /usr/local/bin/distortion || fail "under curl|bash another file became the command"
/usr/local/bin/distortion 2>/dev/null
starts 4 "the script that a server was installed with is not the one that is noted"
echo 'PASS: a script is told from another one with the same number, also when it was replaced while it ran or came through curl|bash'

# ---- a call that begins as soon as an update has started its new parts, and goes on
# The whole commands, with stand-ins for what reaches Docker, the network and systemd; `broken` names those that fail.
set_env_key DISTORTION_AUTO_UPDATE true
for f in refresh_script pull docker sleep stop_writers restore_snapshot; do eval "$f() { :; }"; done
works() { [[ " $broken " != *" $1 "* ]]; }
for f in optional_up stack_up container_ok wait_healthy; do eval "$f() { works $f; }"; done
required_up() { call=1; works required_up; }
take_snapshot() { printf '%s' "$work/snap.tar"; }
install_timer() { : >"$work/timers"; }
target_pin() { if [[ $1 == "$part" ]]; then printf 'docker.io/a/%s@sha256:new' "$1"; else printf 'docker.io/a/%s@sha256:old' "$1"; fi; }
# run_with update|nightly part broken: that command, where this part has a new image and the script is a new one
run_with() {
  local command=$1 part=$2 broken=$3 c
  local -A pins=()
  for c in "${COMPONENTS[@]}"; do pins[$c]=docker.io/a/$c@sha256:old; done
  write_pins pins
  rm -f "$DS_DIR"/state/{script,history.log,quarantine} "$work/timers"
  (call=0; "cmd_$command") 2>"$work/said"
}
# What the update could start runs, whether it kept the new image or went back. What is left (the firewall, the timers,
# the note) restarts nothing: it is done, and nobody reads that a call put the update off.
for case in 'update livekit -' 'nightly livekit -' 'update external-integrations -' 'nightly external-integrations -' \
  'update external-integrations container_ok' 'nightly livekit wait_healthy'; do
  read -r command part broken <<<"$case"
  run_with "$command" "$part" "$broken" || fail "$case ended with an error: $(cat "$work/said")"
  [[ -e $work/timers && $(cat "$DS_DIR/state/script" 2>/dev/null) == "$(script_id)" ]] || fail "$case left the timers or the note: $(cat "$work/said")"
  if grep -h 'A call is live\|postponed' "$work/said" "$DS_DIR/state/history.log"; then fail "$case speaks of a call"; fi
done
# What it could not start would restart a part: that waits for the end of the call.
for case in 'update external-integrations required_up' 'update external-integrations optional_up' \
  'update external-integrations container_ok stack_up' 'update livekit stack_up'; do
  read -r command part broken <<<"$case"
  if run_with "$command" "$part" "$broken"; then fail "$case: a start that failed counts as done"; fi
  grep -q 'A call is live' "$work/said" || fail "$case ended otherwise than by the call: $(cat "$work/said")"
  [[ ! -e $work/timers && ! -e $DS_DIR/state/script ]] || fail "$case: a start that failed is noted as done"
done
echo 'PASS: an update finishes what it has started when a call begins meanwhile; what it could not start waits for the end of the call'
# A server on standby: the update stops again what it started with the rest, for nothing after it does.
traffic_standby() { :; }
traffic_hold() { : >"$work/held"; }
run_with nightly external-integrations - || fail "an update on standby ended with an error: $(cat "$work/said")"
[[ -e $work/held ]] || fail "an optional part's update left running what standby stops"
echo 'PASS: on standby, an update of an optional part alone leaves LiveKit stopped'

# ---- a call that begins while `distortion rollback` waits for the answer to its question
confirm() { call=1; }
# go_back 0|1: the command on a server that has a version to go back to, 1 with --now
go_back() {
  mkdir -p "$DS_DIR/snapshots"
  : >"$DS_DIR/snapshots/pre-update-1.tar"
  cp "$DS_DIR/state/images.env" "$DS_DIR/state/images.prev.env"
  rm -f "$DS_DIR"/state/{history.log,quarantine}
  (call=0 NOW=$1 broken=-; cmd_rollback) 2>"$work/said"
}
if go_back 0; then fail "going back cut off a call that began during the question"; fi
grep -q 'A call is live' "$work/said" || fail "going back ended otherwise than by the call: $(cat "$work/said")"
[[ -e $DS_DIR/state/images.prev.env && ! -e $DS_DIR/state/quarantine && ! -e $DS_DIR/state/history.log ]] ||
  fail "going back was refused, yet something was changed"
go_back 1 || fail "--now did not go back: $(cat "$work/said")"
[[ ! -e $DS_DIR/state/images.prev.env && -s $DS_DIR/state/quarantine ]] || fail "--now did not go back"
echo 'PASS: going back looks for a call again after its question and changes nothing when there is one; --now goes back'
