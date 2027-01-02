#!/usr/bin/env bash
# install.sh on a real server: install, updates by hand and at night, versions that do not work, runs that are cut off,
# people in a call, going back, uninstall. It changes the whole machine, so it needs one that is thrown away afterwards,
# with root, systemd and Docker with Compose:
#
#   DS_TEST_SERVER=throwaway bash tests/server.sh updates | failures | cut-off | calls | earlier
#
# .github/workflows/server.yml runs each part on a machine of its own. What differs from a person's server:
#   - a `curl` in front of the real one gives the script, the public address and the DNS names from files of the test;
#   - our own images come from a registry on this machine, where the test publishes newer ones;
#   - what the containers send to the internet is dropped, so that they never meet other servers;
#   - a new version has one minute to become healthy instead of five.
set -uo pipefail
export LC_ALL=C PATH=/usr/local/sbin:$PATH

if [[ ${DS_TEST_SERVER:-} != throwaway || $EUID -ne 0 ]]; then
  echo "This test changes the whole machine. As root, on a machine that is thrown away: DS_TEST_SERVER=throwaway bash tests/server.sh PART" >&2
  exit 2
fi

REPO=$(cd "$(dirname "$0")/.." && pwd)
D=/opt/distortion T=/srv/distortion-test HUB=localhost:5000
REGISTRY=docker.io/library/registry:2@sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373
LIVEKIT_CLI=docker.io/livekit/livekit-cli@sha256:c9b4ac38e81d7eecb261ae7854e53750e1519e1d3f16239d56f4fadd25f8620c
# LiveKit's version after the one install.sh names, for a script that brings another one
LIVEKIT_NEXT=docker.io/livekit/livekit-server:v1.13.11@sha256:25cd902de7cacbd5f1f779f6a6ac1eae20ba8f56b0935934ce6b0ab80d1e3d20
# Earlier scripts, by commit: the last one that follows `main`, the first one that updates itself, and one that calls
# external-integrations gifs
LAST_ON_MAIN=ff7dc005f7a1fbc309c65c9a3e6cd5d9deb426eb FIRST_ON_MAIN=6f9da96269b62e0f969a672dcb24ba053fe31165
GIFS_ON_MAIN=2d9dfa8a646703aae2f4a4f9f35ddf55e4befdab
REQUIRED=(gateway chat-relay p2p livekit caddy keyholder)

# ================================================================ what the checks are made of

failed=0 CODE=0
step() { printf '\n== %s  [%d s]\n' "$*" "$SECONDS"; }
# run command…: its output goes to a file, and its exit code to CODE
run() { shown=0; "$@" >"$T/out" 2>&1 </dev/null; CODE=$?; }
# check "what holds" command…: one promise. The first one that does not hold after a command shows what happened.
check() {
  local text=$1; shift
  if "$@"; then printf '  PASS %s\n' "$text"; return; fi
  printf '  FAIL %s\n' "$text"; failed=$((failed + 1))
  if [[ ${shown:-0} == 0 ]]; then shown=1; show | sed 's/^/       /'; fi
}
show() {
  echo "--- exit $CODE, the end of its output"; tail -n 40 "$T/out"
  echo "--- history.log"; tail -n 20 "$D/state/history.log" 2>/dev/null
  echo "--- containers"; docker ps -a --format '{{.Names}}: {{.Status}}, {{.Image}}'
}
not() { ! "$@"; }
soon() { local end=$((SECONDS + $1)); shift; until "$@"; do if ((SECONDS >= end)); then return 1; fi; sleep 1; done; }

# works -> 0 when every part that a server needs runs and answers
works() {
  local c
  for c in "${REQUIRED[@]}"; do [[ $(docker inspect -f '{{.State.Status}}' "distortion-$c" 2>/dev/null) == running ]] || return 1; done
  for c in gateway p2p; do [[ $(docker inspect -f '{{.State.Health.Status}}' "distortion-$c") == healthy ]] || return 1; done
  /usr/bin/curl -fsS --max-time 5 http://127.0.0.1:8082/readyz >/dev/null 2>&1 &&
    /usr/bin/curl -fsS --max-time 5 http://127.0.0.1:7880/ >/dev/null 2>&1
}
# look remembers every container of ours; afterwards untouched says that these were not even started again, and same
# that they are still the same containers.
see() { docker ps -a --filter 'name=^distortion-' --format '{{.Names}}' | xargs -r docker inspect -f '{{.Name}} {{.Id}} {{.State.StartedAt}}'; }
look() { see >"$T/see"; }
untouched() { local c; for c in "$@"; do [[ $(see | grep "^/distortion-$c ") == "$(grep "^/distortion-$c " "$T/see")" ]] || return 1; done; }
same() { local c; for c in "$@"; do [[ $(see | grep "^/distortion-$c " | cut -d' ' -f2) == "$(grep "^/distortion-$c " "$T/see" | cut -d' ' -f2)" ]] || return 1; done; }

runs() { [[ $(docker inspect -f '{{.Config.Image}}' "distortion-$1" 2>/dev/null) == "$2" ]]; } # part image
command_is() { cmp -s "$T/$1.sh" /usr/local/bin/distortion; } # version
configured_by() { [[ $(cat "$D/state/script") == "$1 $(sha256sum <"$T/$1.sh" | cut -d' ' -f1)" ]]; } # version
audio_packets() { grep -qx "  packet_buffer_size_audio: $1" "$D/config/livekit.yaml"; } # number: how a test version differs
skipped() { grep -qxF -- "$1" "$D/state/quarantine" 2>/dev/null; } # image, or "script <sum>"
skipped_script() { skipped "script $(sha256sum <"$T/$1.sh" | cut -d' ' -f1)"; } # version
settled() { [[ ! -e $D/state/trial && ! -e $D/state/stopped ]]; }
# mark, then said "text": history.log has a line with it since
mark() { MARK=$(wc -l <"$D/state/history.log"); }
said() { tail -n "+$((MARK + 1))" "$D/state/history.log" | grep -qF -- "$1"; }
files() { (cd "$D" && sha256sum compose.yml config/* state/images.env state/script /usr/local/bin/distortion); }
# gone -> 0 when no container, command, timer or service of ours is left
gone() {
  [[ -z $(see) && ! -e /usr/local/bin/distortion && -z $(find /etc/systemd/system -name 'distortion-*') &&
    -z $(systemctl list-units --all --plain --no-legend 'distortion-*') ]]
}

# ================================================================ the machine

prepare() {
  step "A machine with Docker"
  mkdir -p "$T"
  soon 60 docker info >/dev/null 2>&1 || { echo "Docker does not run"; exit 2; }
  local dev host
  dev=$(ip -4 route show default | awk '{print $5; exit}')
  ip -4 -o addr show "$dev" | awk '{print $4; exit}' | cut -d/ -f1 >"$T/address"
  printf '{"Answer":[{"data":"%s"}]}\n' "$(cat "$T/address")" >"$T/names"
  iptables -C DOCKER-USER -o "$dev" -j DROP 2>/dev/null || iptables -I DOCKER-USER -o "$dev" -j DROP
  # Caddy uses the machine's own network. It must not ask for certificates of names that are not ours.
  for host in acme-v02.api.letsencrypt.org acme-staging-v02.api.letsencrypt.org acme.zerossl.com; do
    grep -qF " $host" /etc/hosts || echo "127.0.0.1 $host" >>/etc/hosts
  done
  cat >/usr/local/sbin/curl <<'EOF'
#!/bin/bash
# What a server asks the internet, from the files of the test; everything else goes to the real curl.
file="" out="" last=""
for a in "$@"; do
  case $a in
    https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/main/install.sh) file=main.sh ;;
    https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/refs/tags/servers/install.sh) file=servers.sh ;;
    https://api.ipify.org) file=address ;;
    https://cloudflare-dns.com/*) file=names ;;
    http://169.254.169.254/*) exit 7 ;;
  esac
  if [[ $last == -o ]]; then out=$a; fi
  last=$a
done
if [[ -z $file ]]; then exec /usr/bin/curl "$@"; fi
cd /srv/distortion-test && [[ -f $file ]] || exit 22
if [[ -n $out ]]; then cat "$file" >"$out"; else cat "$file"; fi
EOF
  chmod 755 /usr/local/sbin/curl
  if ! docker container inspect registry >/dev/null 2>&1; then
    docker run -d --name registry --restart always -p 127.0.0.1:5000:5000 "$REGISTRY" >/dev/null 2>&1 || { echo "No registry"; exit 2; }
  fi
  local part
  for part in gateway p2p external-integrations; do variant "$part" one 'LABEL variant=one'; done
  # A start time for the nightly run that does not come while the test runs.
  export DS_IMAGE_BASE=$HUB DOMAIN_MODE=own BASE_DOMAIN=distortion.example.com TLS_MODE=caddy BUFFER=off BASELINE=no
  export UPDATE_TZ=UTC UPDATE_TIME; UPDATE_TIME=$(date -u -d '+12 hours' +%H:%M)
}

# variant part name "line of a Dockerfile": that published image with one line more
variant() {
  docker image inspect "$HUB/distortion-$1:$2" >/dev/null 2>&1 && return
  printf 'FROM docker.io/toughspirit/distortion-%s:main\n%s\n' "$1" "$3" | docker build -q -t "$HUB/distortion-$1:$2" - >/dev/null ||
    { echo "Could not build $1 $2"; exit 2; }
}
# publish part variant: the tag `main` names it from now on
publish() {
  if [[ $2 == bad ]]; then variant "$1" bad 'ENTRYPOINT ["/bin/false"]'; else variant "$1" "$2" "LABEL variant=$2"; fi
  docker tag "$HUB/distortion-$1:$2" "$HUB/distortion-$1:main" && docker push -q "$HUB/distortion-$1:main" >/dev/null || exit 2
}
# published part -> the image that the tag names now, by digest
published() {
  local types='application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json'
  printf '%s/distortion-%s@%s' "$HUB" "$1" "$(/usr/bin/curl -fsSI -H "Accept: $types" "http://$HUB/v2/distortion-$1/manifests/main" | tr -d '\r' | sed -n 's/^docker-content-digest: //Ip')"
}

# version number [sed command…]: a version of install.sh. Without a command its configuration is this repository's.
version() {
  local number=$1 args=() e; shift
  for e in "$@"; do args+=(-e "$e"); done
  sed -e "s/^SCRIPT_VERSION=.*/SCRIPT_VERSION=\"$number\"/" -e 's/^HEALTH_SECONDS=.*/HEALTH_SECONDS=60/' -e 's/^IDLE_SECONDS=.*/IDLE_SECONDS=5/' \
    "${args[@]}" "$REPO/install.sh" >"$T/$number.sh"
  bash -n "$T/$number.sh" || exit 2
}
AUDIO='s/^  packet_buffer_size_audio: 500$/  packet_buffer_size_audio:'
# offer version: the tag `servers` names it from now on
offer() { cp "$T/$1.sh" "$T/servers.sh"; }

from_a_pipe() { curl -fsSL "https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/$1/install.sh" | bash -s -- --yes; }
nightly() { systemctl reset-failed distortion-nightly.service 2>/dev/null; systemctl start distortion-nightly.service; local code=$?; journalctl -u distortion-nightly.service --since "$1" -o cat --no-pager; return "$code"; }
night() { mark; run nightly "$(date '+%F %T')"; }

install_first() { # version
  local part
  for part in gateway p2p external-integrations; do publish "$part" one; done
  offer "$1"
  run from_a_pipe refs/tags/servers
  check "the installer ends well" test "$CODE" = 0
  check "every part works" soon 60 works
}

# ================================================================ the parts

part_updates() {
  version one; version two "$AUDIO 501/"; version three "$AUDIO 503/"

  step "Install with one command and no question"
  install_first one
  check "the command is the script of the tag" command_is one
  check "state/script names it" configured_by one
  check "the nightly run is on" systemctl is-active --quiet distortion-nightly.timer
  check "a run that is cut off is ended at the next start" systemctl is-enabled --quiet distortion-resume.service
  check "nothing is left open" settled
  run distortion status
  check "distortion status ends well" test "$CODE" = 0

  step "A night that brings a newer script and a newer image"
  local first; first=$(published gateway)
  offer two; publish gateway two
  night
  check "the nightly run ends well" test "$CODE" = 0
  check "every part works" works
  check "the newer script is the command" command_is two
  check "its configuration runs" audio_packets 501
  check "the newer image runs" runs gateway "$(published gateway)"
  check "the version before is kept, with a copy of the data" test -f "$(cat "$D/state/previous/data")"
  check "nothing is left open" settled

  step "The night after it changes nothing"
  look; night
  check "every part works" works
  check "no container was replaced" same "${REQUIRED[@]}" external-integrations
  check "LiveKit and Caddy ran on" untouched livekit caddy

  step "distortion rollback"
  touch "$D/data/gateway/written-since"
  run distortion rollback --yes
  check "it ends well" test "$CODE" = 0
  check "every part works" works
  check "the command of before is back" command_is one
  check "its configuration is back" audio_packets 500
  check "the image of before is back" runs gateway "$first"
  check "the data of before is back" test ! -e "$D/data/gateway/written-since"
  check "what was left is skipped" skipped "$(published gateway)"
  check "its script too" skipped_script two
  look; night
  check "the next night does not bring it again" same "${REQUIRED[@]}"
  check "nor its script" command_is one
  run distortion rollback --yes
  check "there is no second way back" test "$CODE" = 1
  offer three; publish gateway three
  night
  check "the next script still arrives" command_is three
  check "the next image too" runs gateway "$(published gateway)"

  step "distortion uninstall keeps the data, and what is not ours"
  run distortion uninstall --yes
  check "it ends well" test "$CODE" = 0
  check "no container, command, timer or service of ours is left" gone
  check "the data is there" test -d "$D/data/gateway"
  check "the other container runs on" docker exec registry true
  run from_a_pipe refs/tags/servers
  check "the installer takes the data up again" test "$CODE" = 0
  check "every part works" soon 60 works

  step "uninstall.sh removes all of it"
  run bash "$REPO/uninstall.sh" --yes
  check "it ends well" test "$CODE" = 0
  check "no container, command, timer or service of ours is left" gone
  check "no data" test ! -e "$D"
  check "the other container runs on" docker exec registry true
}

part_failures() {
  version one; version two "$AUDIO 501/"; version three "$AUDIO 503/"
  version broken 's/^port: 7880$/port: 7890/'
  local before

  step "The server"
  install_first one

  step "An image that does not start"
  before=$(published gateway)
  publish gateway bad; look
  night
  check "every part works" works
  check "the image before runs" runs gateway "$before"
  check "the other one is skipped" skipped "$(published gateway)"
  check "history.log says so" said "update failed, rolled back: gateway"
  check "LiveKit and Caddy ran on" untouched livekit caddy
  look; night
  check "the next night does not try it again" same "${REQUIRED[@]}"
  check "and works" works

  step "A part that was down before does not hold up an update"
  docker stop distortion-caddy >/dev/null
  docker run -d --name other-web -p 443:5000 "$REGISTRY" >/dev/null
  docker start distortion-caddy >/dev/null 2>&1
  offer two; publish gateway two
  night
  check "history.log says what was down" said "did not work before: caddy"
  check "the newer script stays" command_is two
  check "the newer image stays" runs gateway "$(published gateway)"
  check "it is not skipped" not skipped "$(published gateway)"
  docker rm -f other-web >/dev/null; docker restart distortion-caddy >/dev/null
  check "every part works" soon 30 works

  step "A script whose configuration does not work"
  files >"$T/files"
  offer broken; night
  check "every part works" works
  check "the files and the command of before are back" cmp -s "$T/files" <(files)
  check "the script is skipped" skipped_script broken
  check "history.log says so" said "script broken does not work here (not ready: livekit)"
  publish gateway three; look
  night
  check "the next night does not try it again" untouched livekit caddy
  check "and still brings a newer image" runs gateway "$(published gateway)"

  step "A part that a server works without"
  before=$(published external-integrations)
  publish external-integrations bad; look
  run distortion update
  check "its image before runs again" runs external-integrations "$before"
  check "nothing else was touched" untouched "${REQUIRED[@]}"
  check "the other image is skipped" skipped "$(published external-integrations)"

  step "distortion apply with a setting that does not work"
  cp "$D/.env" "$T/env"
  echo "DISTORTION_IMAGE_CHAT_RELAY=$(published external-integrations)" >>"$D/.env"
  files >"$T/files"
  run distortion apply
  check "it says so" test "$CODE" = 1
  check "every part works" works
  check "the files of before are back" cmp -s "$T/files" <(files)
  cp "$T/env" "$D/.env"
  look; run distortion apply
  check "without it apply ends well" test "$CODE" = 0
  check "and starts nothing again" untouched "${REQUIRED[@]}"

  step "A night with a setting from which no configuration can be written"
  sed -i 's/^DISTORTION_GATEWAY_BIND=.*/DISTORTION_GATEWAY_BIND=here/' "$D/.env"
  offer three; look; night
  check "every part works" works
  check "LiveKit and Caddy ran on" untouched livekit caddy
  check "history.log says why" said "DISTORTION_GATEWAY_BIND in $D/.env: 'here' is not an IPv4 address"
  check "the newer script is not skipped for it" not skipped_script three
  cp "$T/env" "$D/.env"; night
  check "it arrives once the setting is right" command_is three
  check "every part works" works
}

# ---- a run that is cut off

# the moment command…: waits until that is so, and looks often, because the moment is short
the_moment() { local end=$((SECONDS + 90)); until "$@"; do if ((SECONDS >= end)); then return 1; fi; sleep 0.05; done; }
there() { [[ -e $D/state/$1 ]]; }
gateway_down() { [[ $(docker inspect -f '{{.State.Running}}' distortion-gateway 2>/dev/null) == false ]]; }
# stop_at signal "moment" command…: the command runs in a session of its own, and all of it gets the signal then
stop_at() {
  local signal=$1 moment=$2 pid; shift 2
  setsid "$@" >"$T/out" 2>&1 </dev/null & pid=$!; shown=0
  # shellcheck disable=SC2086 # the words of the moment
  the_moment $moment; kill -s "$signal" -- "-$pid"
  wait "$pid" 2>/dev/null; CODE=$?
}

part_cut_off() {
  version one; version two "$AUDIO 501/"; version three "$AUDIO 503/"

  step "The server"
  install_first one

  step "A backup is stopped while the server is down for the copy"
  stop_at TERM gateway_down distortion backup
  check "the command ends as stopped" test "$CODE" = 143
  check "nothing is left open" settled
  check "every part works" soon 60 works

  step "A backup is killed there, and the machine starts again"
  stop_at KILL gateway_down distortion backup
  systemctl restart docker
  run systemctl start distortion-resume.service
  check "nothing is left open" settled
  check "every part works" soon 60 works

  step "A nightly run is killed while it tries a newer script"
  offer two; files >"$T/files"; mark
  systemctl start --no-block distortion-nightly.service
  the_moment there trial/started; systemctl kill -s KILL distortion-nightly.service
  check "the server is put back by itself" soon 90 settled
  check "every part works" soon 60 works
  check "the files and the command of before are back" cmp -s "$T/files" <(files)
  check "history.log says so" said "a change was cut off: back on the version before"
  night
  check "the next night brings that script" command_is two
  check "every part works" works

  step "A nightly run is killed while it tries a newer image"
  publish gateway two; mark
  systemctl start --no-block distortion-nightly.service
  the_moment there trial/started; systemctl kill -s KILL distortion-nightly.service
  check "the change is ended by itself" soon 150 settled
  check "every part works" works
  check "the newer image works, so it stays" runs gateway "$(published gateway)"
  check "history.log says so" said "a change was cut off after its start: judging it now"

  step "The terminal of an update closes"
  offer three; files >"$T/files"; mark
  stop_at HUP "there trial/started" distortion update
  check "the command ends as stopped" test "$CODE" = 129
  check "nothing is left open" settled
  check "every part works" soon 60 works
  check "the files and the command of before are back" cmp -s "$T/files" <(files)
  check "the script is not skipped for it" not skipped_script three

  step "The power goes during an update"
  stop_at KILL "there trial/started" distortion update
  systemctl restart docker
  run systemctl start distortion-resume.service
  check "nothing is left open" settled
  check "every part works" soon 60 works
  check "the files and the command of before are back" cmp -s "$T/files" <(files)

  step "The power goes on the way back"
  local before; before=$(docker inspect -f '{{.Config.Image}}' distortion-gateway)
  offer two; publish gateway bad
  stop_at KILL "there trial/back" distortion update
  systemctl restart docker
  run distortion backup
  check "the next command ends it" settled
  check "every part works" soon 60 works
  check "the image before runs" runs gateway "$before"
  check "the other one is skipped" skipped "$(published gateway)"
}

# ---- people in a call

# client option…: LiveKit's own client, with the keys of this server
client() {
  local keys how=$1; shift
  keys=$(sed -n 's/^LIVEKIT_KEYS=//p' "$D/.env")
  # shellcheck disable=SC2086 # the options of docker run, one a word
  docker run $how --network host -e LIVEKIT_URL=http://127.0.0.1:7880 -e "LIVEKIT_API_KEY=${keys%%:*}" \
    -e "LIVEKIT_API_SECRET=${keys#*: }" "$LIVEKIT_CLI" --legacy-auth "$@" 2>/dev/null
}
# LiveKit counts a person some seconds after they came.
in_call() { client --rm room list --json | grep -q '"numParticipants"'; }
join() { client "-d --name person" room join --identity person --publish-demo test >/dev/null; soon 30 in_call; }
leave() { docker stop -t 3 person >/dev/null; docker rm -f person >/dev/null; soon 60 not in_call; }

# during_download command…: the command runs, and a person joins while it downloads an image
during_download() {
  rm -f "$T/downloading"; touch "$T/hold"
  "$@" >"$T/out" 2>&1 </dev/null & local pid=$!; shown=0
  check "a person joins meanwhile" eval 'the_moment test -e "$T/downloading" && join'
  rm -f "$T/hold"
  wait "$pid"; CODE=$?; shown=0
}

part_calls() {
  local address; address=$(cat "$T/address")
  version one
  version two "$AUDIO 501/" 's/^  tcp_port: 7881$/  tcp_port: 7883/' "s#docker.io/livekit/livekit-server:v[0-9.]*@sha256:[0-9a-f]*#$LIVEKIT_NEXT#"
  # A download waits while the file `hold` is there.
  cat >/usr/local/sbin/docker <<'EOF'
#!/bin/bash
cd /srv/distortion-test 2>/dev/null
if [[ $1 == pull && $* == *@sha256:* && -e hold ]]; then touch downloading; while [[ -e hold ]]; do sleep 0.1; done; fi
exec /usr/bin/docker "$@"
EOF
  chmod 755 /usr/local/sbin/docker
  local all=("${REQUIRED[@]}" external-integrations) command since

  step "The server, with one update behind it"
  install_first one
  publish gateway two
  run distortion update
  check "distortion update brings the newer image" runs gateway "$(published gateway)"
  check "every part works" works

  step "Nothing restarts while a person is in a call"
  offer two
  check "a person is in a call" join
  look; files >"$T/files"
  for command in apply backup "rollback --yes" update "self-update --yes"; do
    # shellcheck disable=SC2086 # the command's words
    run distortion $command
    check "distortion $command says no" test "$CODE" = 1
    check "and nothing is started again" untouched "${all[@]}"
  done
  night
  check "the nightly run waits for its end, and ends well without it" test "$CODE" = 0
  check "history.log says so" said "nightly skipped: a call was live"
  check "nothing was started again" untouched "${all[@]}"
  check "and no file is another one" cmp -s "$T/files" <(files)

  step "The server's address changes meanwhile"
  echo 10.11.12.13 >"$T/address"; mark
  run distortion ipwatch
  check "the new address is written" grep -qx '  node_ip: 10.11.12.13' "$D/config/livekit.yaml"
  check "LiveKit runs on" untouched "${all[@]}"
  check "history.log says when it moves" said "LiveKit moves to 10.11.12.13 after the current call"

  step "LiveKit does not answer"
  iptables -I INPUT -i lo -p tcp --dport 7880 -j REJECT --reject-with tcp-reset
  run distortion apply
  iptables -D INPUT -i lo -p tcp --dport 7880 -j REJECT --reject-with tcp-reset
  check "distortion apply says no" test "$CODE" = 1
  check "and why" grep -q 'nobody knows whether a call is live' "$T/out"
  check "nothing is started again" untouched "${all[@]}"

  step "The call ends"
  check "nobody is in a call" leave
  run distortion ipwatch
  check "LiveKit moves to the new address" not untouched livekit
  check "nothing else is started again" untouched gateway chat-relay p2p caddy keyholder external-integrations
  look; run distortion ipwatch
  check "once" untouched livekit
  echo "$address" >"$T/address"; run distortion ipwatch
  check "and back again" grep -qx "  node_ip: $address" "$D/config/livekit.yaml"

  step "A person joins while the new version is downloaded"
  docker image rm -f "$LIVEKIT_NEXT" >/dev/null 2>&1
  look; files >"$T/files"
  during_download distortion update
  check "distortion update says no" test "$CODE" = 1
  check "nothing is started again" untouched "${all[@]}"
  check "and no file is another one" cmp -s "$T/files" <(files)
  leave

  step "Without a call the same update runs"
  docker image rm -f "$LIVEKIT_NEXT" >/dev/null 2>&1
  since=$(date +%s); sleep 1
  run distortion update
  check "it ends well" test "$CODE" = 0
  check "every part works" works
  check "the script's LiveKit runs" runs livekit "${LIVEKIT_NEXT/:v*@/@}"
  check "with the script's configuration" bash -c "exec 9<>/dev/tcp/127.0.0.1/7883"
  check "state/script names it" configured_by two
  check "LiveKit was started once" test "$(docker events --since "$since" --until "$(date +%s)" --filter container=distortion-livekit --filter event=start --format '{{.Action}}' | wc -l)" = 1
  look; run distortion update
  check "the next update starts nothing again" untouched "${all[@]}"
  run distortion apply
  check "nor does distortion apply" untouched "${all[@]}"

  step "A person joins while a newer image is downloaded"
  publish gateway three
  during_download distortion update
  check "distortion update says no" test "$CODE" = 1
  check "nothing is started again" untouched "${all[@]}"

  step "Going back during that call"
  run distortion rollback --yes
  check "distortion rollback says no" test "$CODE" = 1
  check "nothing is started again" untouched "${all[@]}"
  run distortion rollback --yes --now
  check "with --now it goes back" test "$CODE" = 0
  check "every part works" works
  check "the LiveKit of before runs" not runs livekit "${LIVEKIT_NEXT/:v*@/@}"
  check "the command of before is back" command_is one
}

# ---- servers that an earlier script installed

# earlier commit name: the script of that commit
earlier() {
  /usr/bin/curl -fsSL --retry 3 "https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/$1/install.sh" -o "$T/$2.sh" ||
    { echo "Could not download the script of $1"; exit 2; }
}
configuration() { (cd "$D" && sha256sum compose.yml config/*); }

part_earlier() {
  version one; version two "$AUDIO 501/"; version three "$AUDIO 503/"
  version broken 's/^    container_name: distortion-livekit$/    container_name: [/'
  earlier "$LAST_ON_MAIN" last; earlier "$FIRST_ON_MAIN" first; earlier "$GIFS_ON_MAIN" gifs
  local part before

  step "A server that runs the script of before"
  for part in gateway p2p external-integrations; do publish "$part" one; done
  cp "$T/last.sh" "$T/main.sh"
  run from_a_pipe main
  check "it is installed" soon 120 works
  check "with that script" command_is last
  configuration >"$T/files"

  step "Its first night with the tag"
  cp "$T/one.sh" "$T/main.sh"; offer two; publish gateway two
  night
  check "the nightly run ends well" test "$CODE" = 0
  check "every part works" works
  check "the script of the tag is the command" command_is two
  check "its configuration runs" configured_by two
  check "the newer image runs" runs gateway "$(published gateway)"
  check "a run that is cut off is ended at the next start" systemctl is-enabled --quiet distortion-resume.service
  look; night
  check "the next night changes nothing" same "${REQUIRED[@]}" external-integrations
  check "LiveKit and Caddy ran on" untouched livekit caddy

  step "It goes back"
  run distortion rollback --yes
  check "it ends well" test "$CODE" = 0
  check "every part works" works
  check "the configuration of before is back" cmp -s "$T/files" <(configuration)
  check "the command stays: the one of before knows no way back" command_is two
  publish gateway three
  night
  check "the next night leaves the configuration as it is" cmp -s "$T/files" <(configuration)
  check "and brings a newer image" runs gateway "$(published gateway)"
  check "every part works" works
  offer three; night
  check "a newer script arrives" configured_by three
  check "every part works" works
  bash "$REPO/uninstall.sh" --yes >/dev/null 2>&1

  step "A server that was off for weeks"
  publish gateway one
  cp "$T/first.sh" "$T/main.sh"
  run from_a_pipe main
  check "it is installed" soon 120 works
  configuration >"$T/files"

  step "Its first night, while the tag cannot be read"
  cp "$T/one.sh" "$T/main.sh"; rm -f "$T/servers.sh"; publish gateway two
  night
  check "every part works" works
  check "the configuration stays" cmp -s "$T/files" <(configuration)
  check "the newer image runs" runs gateway "$(published gateway)"

  step "Its first night with the tag, and a script that writes what Docker does not take"
  offer broken; before=$(docker inspect -f '{{.Config.Image}}' distortion-livekit)
  night
  check "every part works" works
  check "the configuration of before is back" cmp -s "$T/files" <(configuration)
  check "the LiveKit of before runs" runs livekit "$before"
  check "the script is skipped" skipped_script broken
  publish gateway three
  night
  check "the next night does not try it again" cmp -s "$T/files" <(configuration)
  check "and brings a newer image" runs gateway "$(published gateway)"
  check "every part works" works

  step "The next script works there"
  offer three; night
  check "every part works" works
  check "it is the command" command_is three
  check "its configuration runs" configured_by three
  check "with the part that is new since then" soon 60 docker exec distortion-external-integrations true
  bash "$REPO/uninstall.sh" --yes >/dev/null 2>&1

  step "A server whose script calls external-integrations gifs"
  publish gateway one; publish external-integrations one
  docker tag "$HUB/distortion-external-integrations:one" "$HUB/distortion-gifs:main" && docker push -q "$HUB/distortion-gifs:main" >/dev/null || exit 2
  cp "$T/gifs.sh" "$T/main.sh"
  run from_a_pipe main
  check "it is installed" soon 120 works
  publish gateway two
  run distortion update
  check "its update starts that part" soon 30 docker exec distortion-gifs true
  cp "$T/one.sh" "$T/main.sh"; offer two
  night
  check "every part works" works
  check "its first night brings the script of the tag" configured_by two
  check "the part runs by its new name" soon 60 docker exec distortion-external-integrations true
  check "and only by that" not docker inspect distortion-gifs
  run distortion rollback --yes
  check "it goes back" works
  check "with the part by its name of then" soon 30 docker exec distortion-gifs true
  check "and only by that" not docker inspect distortion-external-integrations
}

[[ $# -gt 0 ]] || { echo "Which part? updates, failures, cut-off, calls, earlier" >&2; exit 2; }
prepare
for part in "$@"; do "part_${part//-/_}"; done
step "$([[ $failed == 0 ]] && echo "All of it holds" || echo "$failed checks failed")"
[[ $failed == 0 ]]
