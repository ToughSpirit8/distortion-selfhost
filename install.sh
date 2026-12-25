#!/usr/bin/env bash
# shellcheck disable=SC1091 # /etc/os-release is read on the server, not at lint time
# Distortion self-host: installer and manager.
#
#   curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/main/install.sh | sudo bash
#
# Run on a server that is installed, it brings that server up to this script: the command, the configuration, and
# the offer of buffered streaming where it is off.
#
# After installing, the same script is /usr/local/bin/distortion:
#   distortion status | update | check | rollback | backup | autoupdate | apply | self-update | export-keys | uninstall
#   distortion buffer on | off | status     buffered streaming (optional; only on servers that pass its checks)
#
# How updates work: every component is an image on Docker Hub, followed by its tag:
#   docker.io/toughspirit/distortion-{gateway,p2p,buffer}:main   (DS_TAG=develop for test servers); the chat key
#   holder runs the gateway's image (command keyholder) and enrols itself once the owner has registered; the buffer
#   (buffered streaming) is optional and runs only where the owner turned it on
#   evoluhq/relay, livekit/livekit-server, livekit/caddyl4 at the fixed versions production runs
# The server runs each one pinned by digest (/opt/distortion/state/images.env). A systemd timer runs
# `distortion nightly` at the owner's time: when no call is live it backs up the data (a cold copy, a few
# seconds of downtime), and when a tag points at a new digest it pulls it, restarts, checks health, and on
# failure puts the previous images and the data copy back and skips that digest from then on.
#
# The whole script is inside functions called from the last line, so a partial download runs nothing.

set -Eeuo pipefail

SCRIPT_VERSION="2026-12-25.3"
SCRIPT_URL="https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/main/install.sh"
OPTIMIZER_URL="https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/main/vps-optimize.sh"
OPTIMIZER_SHA256="9ac123d57fc48959b21ff5e68cc2c9b77dd1432acad30a7ac0251f15400f7cdc"
DS_DIR="${DS_DIR:-/opt/distortion}"
DS_BIN="/usr/local/bin/distortion"
DS_IMAGE_BASE="${DS_IMAGE_BASE:-docker.io/toughspirit}"
DS_TAG="${DS_TAG:-main}"
# The release swarm: the TCP port where other Distortion servers connect to fetch and give a new desktop client
# (BitTorrent between servers; only what the release key signed is taken or served).
SWARM_PORT=6881
# Images to pin. The chat key holder runs the gateway's image (command keyholder), so it updates with the gateway.
COMPONENTS=(gateway chat-relay p2p livekit caddy buffer)
# Parts a server works without. One that cannot be found, downloaded or started warns and stays off: it never stops
# an install, an update or a rollback, and it does not count for the server's health.
OPTIONAL=(buffer)
# Containers that write data: stopped for a cold copy of it.
WRITERS=(gateway chat-relay p2p keyholder)

ASSUME_YES=0
HAVE_TTY=0
NOW=0

# ================================================================ output

if [[ -t 2 ]]; then
  B=$'\e[1m'; DIM=$'\e[2m'; RED=$'\e[31m'; GRN=$'\e[32m'; YEL=$'\e[33m'; CYN=$'\e[36m'; R=$'\e[0m'
else
  B=; DIM=; RED=; GRN=; YEL=; CYN=; R=
fi

say()  { printf '%s\n' "$*" >&2; }
step() { printf '\n%s==> %s%s\n' "$B$CYN" "$*" "$R" >&2; }
ok()   { printf '%s  ✓ %s%s\n' "$GRN" "$*" "$R" >&2; }
warn() { printf '%s  ! %s%s\n' "$YEL" "$*" "$R" >&2; }
die()  { printf '\n%sError: %s%s\n' "$RED$B" "$*" "$R" >&2; exit 1; }

on_error() {
  printf '\n%sStopped at line %s. Nothing was deleted.%s\n' "$RED" "$1" "$R" >&2
  say "Run the same command again: it picks up where it stopped."
}

history_log() {
  mkdir -p "$DS_DIR/state"
  printf '%s %s\n' "$(date +%Y-%m-%dT%H:%M:%S%z)" "$*" >>"$DS_DIR/state/history.log"
}

# ================================================================ input (from the terminal: under curl|bash, stdin is this script)

open_tty() {
  if { exec 3</dev/tty; } 2>/dev/null; then HAVE_TTY=1; else exec 3</dev/null; fi
}

# read_line "Question" "pre-filled text" -> REPLY: one line from the terminal with line editing (arrows, Home/End,
# Ctrl-A/E, history) and the default already typed in, ready to change or accept with Enter.
read_line() {
  local ans
  # \001 … \002 tell readline that the colour codes take no room on screen, so long answers wrap correctly.
  IFS= read -e -r -i "${2-}" -p $'\001'"$B"$'\002'"  $1: "$'\001'"$R"$'\002' ans <&3 || die "No input."
  REPLY=$ans
}

# ask "Question" "default" -> REPLY
ask() {
  local prompt=$1 def=${2-}
  if [[ $ASSUME_YES == 1 || $HAVE_TTY == 0 ]]; then
    [[ -n $def ]] || die "No terminal to ask \"$prompt\". Run it in a terminal, or give the answer as an environment variable (see README)."
    REPLY=$def; say "  $prompt: $def"; return
  fi
  read_line "$prompt" "$def"
  REPLY=${REPLY:-$def}
}

# ask_secret "Question" "default" -> REPLY (never shown)
ask_secret() {
  local prompt=$1 def=${2-} ans
  if [[ $ASSUME_YES == 1 || $HAVE_TTY == 0 ]]; then
    [[ -n $def ]] || die "No terminal to ask \"$prompt\". Give it as an environment variable (see README)."
    REPLY=$def; say "  $prompt: (given)"; return
  fi
  printf '%s  %s%s: ' "$B" "$prompt" "$R" >&2
  IFS= read -rs ans <&3 || die "No input."
  printf '\n' >&2
  REPLY=${ans:-$def}
}

# ask_opt "Question" "default" [secret] -> REPLY, which may stay empty (Enter skips; unattended: the default)
ask_opt() {
  local prompt=$1 def=${2-} secret=${3:-0} ans
  if [[ $ASSUME_YES == 1 || $HAVE_TTY == 0 ]]; then
    REPLY=$def
    if [[ -n $def && $secret == 0 ]]; then say "  $prompt: $def"; fi
    return
  fi
  if [[ $secret == 1 ]]; then
    printf '%s  %s%s: ' "$B" "$prompt" "$R" >&2
    IFS= read -rs ans <&3 || die "No input."; printf '\n' >&2
    REPLY=${ans:-$def}
  else
    read_line "$prompt" "$def"
  fi
}

# json_eval 'python expression over d' < json -> the value, or nothing (the provider APIs; needs python3)
json_eval() {
  python3 -c 'import json, sys
try:
    v = eval(sys.argv[1], {"d": json.load(sys.stdin)})
except Exception:
    v = ""
print("" if v is None else v)' "$1"
}

# confirm "Question" y|n -> status
confirm() {
  local def=${2:-y} hint ans
  if [[ $def == y ]]; then hint="Y/n"; else hint="y/N"; fi
  if [[ $ASSUME_YES == 1 || $HAVE_TTY == 0 ]]; then [[ $def == y ]]; return; fi
  while :; do
    read_line "$1 [$hint]" ""
    ans=${REPLY:-$def}
    case ${ans,,} in y|yes) return 0 ;; n|no) return 1 ;; esac
  done
}

# choose "Question" default_number "option 1" "option 2" … -> REPLY (number)
choose() {
  local prompt=$1 def=$2 i; shift 2
  say "  $B$prompt$R"
  for ((i = 1; i <= $#; i++)); do say "    $i) ${!i}"; done
  while :; do
    ask "Choose 1-$#" "$def"
    if [[ $REPLY =~ ^[0-9]+$ ]] && ((REPLY >= 1 && REPLY <= $#)); then return; fi
    if [[ $ASSUME_YES == 1 ]]; then die "Invalid choice: $REPLY"; fi
  done
}

# ================================================================ settings files

# Defaults; the installer's answers and /opt/distortion/.env replace them.
# The relay's UDP port (another one where something else owns 3478, e.g. a NetBird host) and the addresses the
# gateway's port is published on (127.0.0.1, plus e.g. a Docker bridge address a reverse proxy in a container reaches).
DISTORTION_TURN_UDP_PORT="${TURN_UDP_PORT:-3478}" DISTORTION_GATEWAY_BIND="${GATEWAY_BIND:-127.0.0.1}"
DISTORTION_TLS="" DISTORTION_AUTO_UPDATE="" DISTORTION_UPDATE_TIME="" DISTORTION_UPDATE_TIMEZONE=""
GATEWAY_DOMAIN="${GATEWAY_DOMAIN:-}" LIVEKIT_DOMAIN="${LIVEKIT_DOMAIN:-}" TURN_DOMAIN="${TURN_DOMAIN:-}"
ACME_EMAIL="${ACME_EMAIL:-}" LIVEKIT_KEYS="" NODE_PUBLIC_IP="${NODE_PUBLIC_IP:-}" RTC_INTERFACE="${RTC_INTERFACE:-}"
BEHIND_NAT=0
DOMAIN_KIND="" DUCKDNS_SUB="" DUCKDNS_TOK="" CLOUDFLARE_TOKEN=""
DISTORTION_IP_WATCH=off DISTORTION_DUCKDNS_NAME="" DISTORTION_DUCKDNS_TOKEN="" DISTORTION_CLOUDFLARE_TOKEN=""
# Buffered streaming: off, disk or ram; the budget in MiB, shares at once and the bitrate cap of one share in kbit/s.
# How far back viewers can go follows from the three.
DISTORTION_BUFFER=off DISTORTION_BUFFER_MB="" DISTORTION_BUFFER_STREAMS=2 DISTORTION_BUFFER_KBPS=20000

# load_kv file: KEY=VALUE lines into variables, only the names this script writes. Values are never evaluated.
load_kv() {
  [[ -f $1 ]] || return 1
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line =~ ^((DISTORTION|PIN|GATEWAY|LIVEKIT|TURN|ACME|NODE|RTC)_[A-Z0-9_]*)=(.*)$ ]] || continue
    printf -v "${BASH_REMATCH[1]}" '%s' "${BASH_REMATCH[3]}"
  done <"$1"
}

load_env() { load_kv "$DS_DIR/.env"; }
# The pins are exactly what the file says: one it does not name is empty, also when an earlier file named it.
load_pins() {
  local c
  for c in "${COMPONENTS[@]}"; do printf -v "PIN_$(comp_var "$c")" '%s' ""; done
  load_kv "$DS_DIR/state/images.env" || true
}
installed() { [[ -f $DS_DIR/.env && -f $DS_DIR/state/images.env && -f $DS_DIR/compose.yml ]]; }

# set_env_key KEY VALUE: replace or append one line of .env, keeping mode 600.
set_env_key() {
  local f="$DS_DIR/.env" tmp
  tmp=$(mktemp "$DS_DIR/.env.XXXXXX")
  awk -v k="$1" -v v="$2" 'BEGIN {done = 0} index($0, k "=") == 1 {print k "=" v; done = 1; next} {print} END {if (!done) print k "=" v}' "$f" >"$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$f"
  printf -v "$1" '%s' "$2"
}

# ================================================================ components

comp_var() { local u=${1^^}; printf '%s' "${u//-/_}"; }

# Our own images follow DS_TAG. The relay, LiveKit and Caddy are upstream images at a fixed version (the versions
# production runs); a fixed tag never moves, so they change only when this script names a newer version.
comp_default() {
  case $1 in
    chat-relay) printf '%s' "docker.io/evoluhq/relay:4.2.14" ;;
    livekit) printf '%s' "docker.io/livekit/livekit-server:v1.13.5" ;;
    caddy) printf '%s' "docker.io/livekit/caddyl4:v2.11.3" ;;
    *) printf '%s' "$DS_IMAGE_BASE/distortion-$1:$DS_TAG" ;;
  esac
}
comp_ref() { local v; v="DISTORTION_IMAGE_$(comp_var "$1")"; printf '%s' "${!v:-$(comp_default "$1")}"; }
comp_pin() { local v; v="PIN_$(comp_var "$1")"; printf '%s' "${!v:-}"; }
comp_optional() { [[ " ${OPTIONAL[*]} " == *" $1 "* ]]; }
# comp_wanted: the settings ask for it. comp_enabled: it can also run; an optional part needs its image pin for that.
comp_wanted() {
  case $1 in
    caddy) [[ $DISTORTION_TLS == caddy ]] ;;
    buffer) buffer_settings_valid ;;
    *) return 0 ;;
  esac
}
# The buffer's settings as .env has them: a mode, and three numbers within the service's own bounds. They reach
# arithmetic and compose.yml, so a line edited by hand into something else counts as off.
buffer_settings_valid() {
  [[ $DISTORTION_BUFFER == disk || $DISTORTION_BUFFER == ram ]] || return 1
  [[ $DISTORTION_BUFFER_MB =~ ^[1-9][0-9]{0,8}$ && $DISTORTION_BUFFER_STREAMS =~ ^[1-9][0-9]?$ &&
    $DISTORTION_BUFFER_KBPS =~ ^[1-9][0-9]{2,4}$ ]] || return 1
  ((DISTORTION_BUFFER_STREAMS <= 64 && DISTORTION_BUFFER_KBPS >= 500 && DISTORTION_BUFFER_KBPS <= 40000))
}
comp_enabled() {
  comp_wanted "$1" || return 1
  if comp_optional "$1"; then [[ -n $(comp_pin "$1") ]]; fi
}
# The compose profile a part is started under; none for the parts every server runs.
comp_profile() {
  case $1 in
    caddy) printf 'tls' ;;
    buffer) printf 'buffer' ;;
  esac
}
wanted_components() { local c; for c in "${COMPONENTS[@]}"; do if comp_wanted "$c"; then printf '%s\n' "$c"; fi; done; }
enabled_components() { local c; for c in "${COMPONENTS[@]}"; do if comp_enabled "$c"; then printf '%s\n' "$c"; fi; done; }
# The parts whose health is the server's health.
required_components() {
  local c
  for c in "${COMPONENTS[@]}"; do if comp_enabled "$c" && ! comp_optional "$c"; then printf '%s\n' "$c"; fi; done
}
enabled_writers() { local c; for c in "${WRITERS[@]}"; do if comp_enabled "$c"; then printf '%s\n' "$c"; fi; done; }

# remote_digest docker.io/ns/name:tag -> sha256:… (a HEAD request: Docker Hub does not count it against pull limits)
remote_digest() {
  local ref=$1 repo tag token accept
  [[ $ref == docker.io/*:* && $ref != *@* ]] || return 1
  repo=${ref#docker.io/}; tag=${repo##*:}; repo=${repo%:*}
  [[ $repo == */* ]] || repo="library/$repo"
  token=$(curl -fsS --max-time 15 "https://auth.docker.io/token?service=registry.docker.io&scope=repository:$repo:pull" 2>/dev/null |
    grep -o '"token":"[^"]*"' | cut -d'"' -f4) || return 1
  [[ -n $token ]] || return 1
  accept='application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json'
  curl -fsSI --max-time 15 -H "Authorization: Bearer $token" -H "Accept: $accept" \
    "https://registry-1.docker.io/v2/$repo/manifests/$tag" 2>/dev/null |
    tr -d '\r' | awk -F': ' 'tolower($1) == "docker-content-digest" {print $2}' | grep -E '^sha256:[0-9a-f]{64}$'
}

# pull image: one try of at most 10 minutes, then one more. A stalled download must never hang the install.
pull() {
  local try
  for try in 1 2; do
    if timeout 600 docker pull -q "$1" >/dev/null 2>&1; then return 0; fi
    if ((try == 1)); then warn "Downloading $1 stalled or failed; trying once more."; fi
  done
  return 1
}

# target_pin component -> repo@sha256:… the component's tag points at now
target_pin() {
  local ref digest repo
  ref=$(comp_ref "$1")
  repo=${ref%:*}
  if digest=$(remote_digest "$ref"); then printf '%s@%s' "$repo" "$digest"; return; fi
  # Not Docker Hub, or the registry API failed: ask Docker, which pulls.
  pull "$ref" || return 1
  docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$ref" 2>/dev/null |
    grep -m1 -E "^${repo//./\\.}@sha256:[0-9a-f]{64}$" || return 1
}

write_pins() { # name of an associative array: component -> pin
  local -n _wp_pins=$1
  local c tmp
  tmp=$(mktemp "$DS_DIR/state/images.XXXXXX")
  {
    echo "# The images this server runs, by digest. Written by distortion; do not edit."
    for c in "${COMPONENTS[@]}"; do
      if [[ -n ${_wp_pins[$c]:-} ]]; then echo "PIN_$(comp_var "$c")=${_wp_pins[$c]}"; fi
    done
  } >"$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$DS_DIR/state/images.env"
}

quarantined() { grep -qxF "$1" "$DS_DIR/state/quarantine" 2>/dev/null; }

# ================================================================ docker compose

# compose_profiles -> tls,buffer: the profiles of the parts that are enabled (DS_ALL_PROFILES=1: every profile, to
# take everything down; DS_SKIP_OPTIONAL=1: without the optional parts, see required_up).
compose_profiles() {
  local c p out=()
  for c in "${COMPONENTS[@]}"; do
    p=$(comp_profile "$c")
    [[ -n $p ]] || continue
    if [[ ${DS_ALL_PROFILES:-0} == 1 ]]; then out+=("$p"); continue; fi
    if [[ ${DS_SKIP_OPTIONAL:-0} == 1 ]] && comp_optional "$c"; then continue; fi
    if comp_enabled "$c"; then out+=("$p"); fi
  done
  local IFS=,
  printf '%s' "${out[*]:-}"
}

dc() {
  local profiles
  profiles=$(compose_profiles)
  COMPOSE_PROFILES=$profiles docker compose --project-name distortion --project-directory "$DS_DIR" \
    -f "$DS_DIR/compose.yml" --env-file "$DS_DIR/.env" --env-file "$DS_DIR/state/images.env" "$@"
}

# Starting is done in two steps, so that an optional part can never stop the parts every server runs.
# required_up [options]: `docker compose up -d` with the optional parts' profiles off. An optional part that runs is
# left as it is.
required_up() { DS_SKIP_OPTIONAL=1 dc up -d "$@"; }
# optional_up: each optional part that can run is created and started on its own. 1 when one could not be, with
# their names in OPTIONAL_FAILED; nothing else is changed.
OPTIONAL_FAILED=()
optional_up() {
  local c
  OPTIONAL_FAILED=()
  for c in "${OPTIONAL[@]}"; do
    comp_enabled "$c" || continue
    dc up -d --no-deps "$c" >/dev/null 2>&1 || OPTIONAL_FAILED+=("$c")
  done
  ((${#OPTIONAL_FAILED[@]} == 0))
}
# optional_drop component…: an optional part that could not be created or started is off for now. Its pin goes, the
# configuration is written without it and the parts every server runs are started again without it. Its setting
# stays, so the next update looks for an image again.
optional_drop() {
  local c
  # shellcheck disable=SC2034 # read through write_pins' name reference
  local -A pins=()
  for c in "${COMPONENTS[@]}"; do pins[$c]=$(comp_pin "$c"); done
  for c in "$@"; do
    pins[$c]=""
    docker rm -f "distortion-$c" >/dev/null 2>&1 || true
    warn "$c could not be started, so it is off for now; the rest of the server is not affected. An update tries again."
    history_log "$c could not be started: off until the next update"
  done
  write_pins pins
  load_pins
  render_all
  required_up --remove-orphans >/dev/null 2>&1 || true
}
# stack_up [options]: both steps. Its status is that of the parts every server runs; an optional part that fails is
# dropped, with a warning, and never changes it.
stack_up() {
  required_up "$@" || return 1
  if ! optional_up; then optional_drop "${OPTIONAL_FAILED[@]}"; fi
  buffer_tidy
}

container_ok() {
  local st
  st=$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$1" 2>/dev/null) || return 1
  [[ $st == "running healthy" || $st == "running none" ]]
}

# The key holder is unhealthy by design until the owner has registered and it has enrolled: it counts while running.
keyholder_running() { [[ $(docker inspect -f '{{.State.Status}}' distortion-keyholder 2>/dev/null) == running ]]; }

# keyholder_state -> one line on the key holder (its health check answers healthy once it has enrolled)
keyholder_state() {
  local health
  health=$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' distortion-keyholder 2>/dev/null) || health=""
  if [[ $health == "running healthy" ]]; then printf 'enrolled, keeping the text channels'"'"' keys'
  elif [[ $health != running* ]]; then printf 'not running (docker logs distortion-keyholder)'
  elif [[ -n $(owner_code) ]]; then printf 'waiting for the owner to register'
  else printf 'setting itself up (docker logs distortion-keyholder if this lasts)'; fi
}

stack_healthy() {
  local c
  while IFS= read -r c; do container_ok "distortion-$c" || return 1; done < <(required_components)
  keyholder_running || return 1
  curl -fsS --max-time 5 http://127.0.0.1:8082/readyz >/dev/null 2>&1 || return 1
  curl -fsS --max-time 5 http://127.0.0.1:7880/ >/dev/null 2>&1 || return 1
}

wait_healthy() {
  local limit=${1:-300} t
  for ((t = 0; t < limit; t += 5)); do
    if stack_healthy; then return 0; fi
    sleep 5
  done
  return 1
}

unhealthy_list() {
  local c out=()
  while IFS= read -r c; do container_ok "distortion-$c" || out+=("$c"); done < <(required_components)
  keyholder_running || out+=(keyholder)
  printf '%s' "${out[*]:-}"
}

# ================================================================ calls

b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }

# livekit_busy -> 0 when a room has someone in it. Asks LiveKit's RoomService with a 60-second token.
livekit_busy() {
  command -v openssl >/dev/null || return 1
  local key=${LIVEKIT_KEYS%%:*} secret=${LIVEKIT_KEYS#*: } now hdr pl sig out
  now=$(date +%s)
  hdr=$(printf '{"alg":"HS256","typ":"JWT"}' | b64url)
  pl=$(printf '{"iss":"%s","nbf":%d,"exp":%d,"video":{"roomList":true}}' "$key" $((now - 10)) $((now + 60)) | b64url)
  sig=$(printf '%s.%s' "$hdr" "$pl" | openssl dgst -sha256 -hmac "$secret" -binary | b64url)
  out=$(curl -fsS --max-time 5 -H "Authorization: Bearer $hdr.$pl.$sig" -H 'Content-Type: application/json' \
    -d '{}' http://127.0.0.1:7880/twirp/livekit.RoomService/ListRooms 2>/dev/null) || return 1
  grep -Eq '"num_?[pP]articipants": *[1-9]' <<<"$out"
}

# wait_idle minutes -> 0 when no call is live (checks every 10 minutes)
wait_idle() {
  local limit=$1 waited=0
  while livekit_busy; do
    if ((waited >= limit)); then return 1; fi
    say "  A call is live; checking again in 10 minutes."
    sleep 600
    waited=$((waited + 10))
  done
}

# ================================================================ snapshots (cold copies of the data, never the secrets)

SNAP_DIRS=(data/gateway data/relay data/keyholder)

take_snapshot() { # kind keep -> path on stdout; the writers must be stopped
  local kind=$1 keep=$2 need avail f dirs=() d
  for d in "${SNAP_DIRS[@]}"; do if [[ -d $DS_DIR/$d ]]; then dirs+=("$d"); fi; done
  mkdir -p "$DS_DIR/snapshots"
  chmod 700 "$DS_DIR/snapshots"
  need=$(du -sk "${dirs[@]/#/$DS_DIR/}" 2>/dev/null | awk '{s += $1} END {print s + 0}')
  avail=$(df -Pk "$DS_DIR/snapshots" | awk 'NR == 2 {print $4}')
  if ((avail < need * 12 / 10 + 524288)); then
    warn "Not enough free disk for a copy of the data (needs $((need / 1024)) MB plus room)."
    return 1
  fi
  f="$DS_DIR/snapshots/$kind-$(date +%Y%m%dT%H%M%S%z).tar"
  # Called inside $( ), where set -e does not apply: every step checks itself.
  tar -C "$DS_DIR" -cf "$f.part" "${dirs[@]}" || { rm -f -- "$f.part"; warn "Copying the data failed."; return 1; }
  mv "$f.part" "$f" || return 1
  # Keep the newest $keep of this kind.
  find "$DS_DIR/snapshots" -maxdepth 1 -name "$kind-*.tar" -printf '%T@ %f\n' | sort -rn | cut -d' ' -f2- | tail -n +$((keep + 1)) |
    while IFS= read -r old; do rm -f -- "$DS_DIR/snapshots/$old"; done
  printf '%s' "$f"
}

restore_snapshot() {
  local f=$1 d
  [[ -s $f ]] || die "The data copy $f is missing; nothing was restored."
  tar -tf "$f" >/dev/null || die "The data copy $f is damaged; nothing was restored."
  for d in "${SNAP_DIRS[@]}"; do rm -rf -- "${DS_DIR:?}/$d"; done
  tar -C "$DS_DIR" -xpf "$f"
}

stop_writers() {
  local list
  mapfile -t list < <(enabled_writers)
  dc stop "${list[@]}" >/dev/null 2>&1 || true
}

# ================================================================ checks

valid_ipv4() { [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
valid_domain() { [[ ${#1} -le 253 && $1 =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]$ ]]; }
valid_email() { [[ $1 =~ ^[^[:space:]@\'\"]+@[^[:space:]@\'\"]+\.[^[:space:]@\'\"]+$ ]]; }

port_busy() { # tcp|udp port
  local flag=-t
  if [[ $1 == udp ]]; then flag=-u; fi
  ss -H -l -n "$flag" "sport = :$2" 2>/dev/null | grep -q .
}

need_root() { [[ $EUID -eq 0 ]] || die "Run it as root (sudo)."; }

preflight() {
  step "Checking this server"
  [[ $EUID -eq 0 ]] || die "Run it as root:  curl -fsSL $SCRIPT_URL | sudo bash"
  [[ $(uname -s) == Linux ]] || die "Distortion runs on Linux."
  case $(uname -m) in
    x86_64) ok "x86_64 (amd64)" ;;
    aarch64|arm64) ok "arm64 (aarch64)" ;;
    *) die "Distortion runs on x86_64 (amd64) and arm64 (aarch64) servers; this one is $(uname -m)." ;;
  esac

  local id="" like="" pretty=""
  if [[ -r /etc/os-release ]]; then
    id=$(. /etc/os-release; echo "${ID:-}"); like=$(. /etc/os-release; echo "${ID_LIKE:-}")
    pretty=$(. /etc/os-release; echo "${PRETTY_NAME:-}")
  fi
  case $id in
    ubuntu|debian) ok "$pretty" ;;
    *) if [[ " $like " == *" debian "* || " $like " == *" ubuntu "* ]]; then
         warn "$pretty is not tested; Ubuntu and Debian are."
         confirm "Continue anyway?" n || exit 1
       elif command -v docker >/dev/null; then
         warn "$pretty is not supported by this script; continuing because Docker is already installed."
       else
         die "$pretty is not supported. Use Ubuntu or Debian, or install Docker yourself and run this again."
       fi ;;
  esac

  local tool
  for tool in curl ss ip awk flock tar systemctl; do
    command -v "$tool" >/dev/null || die "'$tool' is missing. On Debian/Ubuntu: apt-get install -y curl iproute2 gawk util-linux tar systemd"
  done
  command -v openssl >/dev/null || warn "openssl is missing: updates cannot tell whether a call is live (apt-get install -y openssl)."

  local mem_kb disk_kb
  mem_kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
  if ((mem_kb < 1800000)); then warn "Only $((mem_kb / 1024)) MB of memory; 2 GB or more is recommended."
  else ok "Memory: $((mem_kb / 1024)) MB"; fi
  mkdir -p "$(dirname "$DS_DIR")"
  disk_kb=$(df -Pk "$(dirname "$DS_DIR")" | awk 'NR == 2 {print $4}')
  if ((disk_kb < 10000000)); then warn "Only $((disk_kb / 1048576)) GB free under $(dirname "$DS_DIR"); 10 GB or more is recommended."
  else ok "Free disk: $((disk_kb / 1048576)) GB"; fi
}

# ================================================================ docker

install_docker() {
  step "Docker"
  if command -v docker >/dev/null && docker compose version >/dev/null 2>&1; then
    ok "$(docker --version)"; ok "$(docker compose version)"
    systemctl is-active --quiet docker 2>/dev/null || systemctl start docker 2>/dev/null || true
    docker info >/dev/null 2>&1 || die "Docker is installed but not running. Start it (systemctl start docker) and run this again."
    return
  fi
  command -v apt-get >/dev/null || die "Docker is missing and this system has no apt-get. Install Docker Engine with the Compose plugin, then run this again."
  say "  Docker Engine and its Compose plugin are not installed."
  confirm "Install them now from Docker's official repository?" y || die "Install Docker yourself, then run this again."

  local id codename
  id=$(. /etc/os-release; echo "$ID")
  codename=$(. /etc/os-release; echo "${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}")
  if [[ $id != ubuntu && $id != debian ]]; then
    # A derivative (Mint, Pop!_OS, …): Docker's repository of the system it is built on.
    if [[ -n $(. /etc/os-release; echo "${UBUNTU_CODENAME:-}") ]]; then id=ubuntu; else id=debian; fi
  fi
  [[ -n $codename ]] || die "Cannot tell this system's release name for Docker's repository."

  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl openssl >/dev/null
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL "https://download.docker.com/linux/$id/gpg" -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/%s %s stable\n' \
    "$(dpkg --print-architecture)" "$id" "$codename" >/etc/apt/sources.list.d/docker.list
  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null
  systemctl enable --now docker >/dev/null 2>&1 || true
  docker info >/dev/null 2>&1 || die "Docker was installed but does not start. See: journalctl -u docker -n 50"
  ok "$(docker --version)"
}

# ================================================================ questions

public_ip() { # the address the internet sees this server at, or nothing
  local u ip
  for u in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
    ip=$(curl -4 -fsS --max-time 6 "$u" 2>/dev/null | tr -d '[:space:]') || ip=""
    if valid_ipv4 "$ip"; then printf '%s' "$ip"; return 0; fi
  done
  return 1
}

detect_network() {
  step "Network"
  local ip dev
  ip=$(public_ip) || ip=""
  dev=$(ip -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')

  ask "Public IPv4 address of this server" "${NODE_PUBLIC_IP:-$ip}"
  valid_ipv4 "$REPLY" || die "'$REPLY' is not an IPv4 address."
  NODE_PUBLIC_IP=$REPLY
  ask "Network interface that carries it" "${RTC_INTERFACE:-${dev:-eth0}}"
  [[ $REPLY =~ ^[A-Za-z0-9_.:-]+$ ]] || die "'$REPLY' is not an interface name."
  RTC_INTERFACE=$REPLY

  if ip -4 -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -qx "$NODE_PUBLIC_IP"; then
    ok "$NODE_PUBLIC_IP is on $RTC_INTERFACE"
  else
    BEHIND_NAT=1
    warn "$NODE_PUBLIC_IP is not on any interface of this machine: it is behind NAT (a home router or a cloud with private addresses)."
    say "    Calls need every port below forwarded from $NODE_PUBLIC_IP to this machine, with the same numbers."
    say "    Cloud servers (AWS, GCP, Oracle, …) do this when the ports are open in the provider's firewall."
    confirm "Continue?" y || exit 1
  fi
}

resolve_a() { # name -> A records (asks Cloudflare's public DNS, so local caches do not lie)
  curl -fsS --max-time 6 -H 'accept: application/dns-json' \
    "https://cloudflare-dns.com/dns-query?name=$1&type=A" 2>/dev/null |
    grep -o '"data":"[0-9.]*"' | cut -d'"' -f4 || true
}

dns_ready() {
  local name all=0 got first
  for name in "$GATEWAY_DOMAIN" "$LIVEKIT_DOMAIN" "$TURN_DOMAIN"; do
    got=$(resolve_a "$name" | tr '\n' ' ')
    first=${got%% *}
    if grep -qw "$NODE_PUBLIC_IP" <<<"$got"; then ok "$name → $NODE_PUBLIC_IP"
    elif [[ -n $first ]] && cloudflare_ip "$first"; then
      warn "$name → $first, Cloudflare's proxy (orange cloud): switch it to \"DNS only\" (grey cloud), voice cannot pass the proxy"
      all=1
    elif [[ -n $first ]]; then
      warn "$name → ${got% }: that is another server. Change its A record to $NODE_PUBLIC_IP"
      all=1
    else warn "$name → nothing yet: create its A record ($NODE_PUBLIC_IP)"; all=1; fi
  done
  return $all
}

ip_int() { local IFS=. a b c d; read -r a b c d <<<"$1"; printf '%s' $(((a << 24) | (b << 16) | (c << 8) | d)); }

CLOUDFLARE_RANGES=""
cloudflare_ip() { # address -> 0 when it is one of Cloudflare's proxy addresses
  local ip cidr net bits mask
  valid_ipv4 "$1" || return 1
  if [[ -z $CLOUDFLARE_RANGES ]]; then
    CLOUDFLARE_RANGES=$(curl -fsS --max-time 6 https://www.cloudflare.com/ips-v4 2>/dev/null || echo none)
  fi
  ip=$(ip_int "$1")
  for cidr in $CLOUDFLARE_RANGES; do
    [[ $cidr == */* ]] || continue
    net=$(ip_int "${cidr%/*}"); bits=${cidr#*/}
    mask=$(((0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF))
    if (((ip & mask) == (net & mask))); then return 0; fi
  done
  return 1
}

# uses_cloudflare name -> 0 when the name's zone is served by Cloudflare's name servers
uses_cloudflare() {
  local d=$1 ns
  while [[ $d == *.* ]]; do
    ns=$(curl -fsS --max-time 6 -H 'accept: application/dns-json' "https://cloudflare-dns.com/dns-query?name=$d&type=NS" 2>/dev/null |
      grep -o '"data":"[^"]*"' || true)
    if [[ -n $ns ]]; then [[ $ns == *.ns.cloudflare.com* ]]; return; fi
    d=${d#*.}
  done
  return 1
}

cf_api() { # method path [body]
  local args=(-fsS --max-time 20 -X "$1" -H "Authorization: Bearer $CLOUDFLARE_TOKEN" -H 'Content-Type: application/json')
  if [[ -n ${3:-} ]]; then args+=(--data "$3"); fi
  curl "${args[@]}" "https://api.cloudflare.com/client/v4$2"
}

# cloudflare_set_records: the three A records at $NODE_PUBLIC_IP, "DNS only" (created, or updated when they exist)
cloudflare_set_records() {
  local zone="" cand=$GATEWAY_DOMAIN r rid n body
  while [[ $cand == *.* ]]; do
    r=$(cf_api GET "/zones?name=$cand") || return 1
    zone=$(json_eval 'd["result"][0]["id"] if d.get("result") else ""' <<<"$r")
    if [[ -n $zone ]]; then break; fi
    cand=${cand#*.}
  done
  [[ -n $zone ]] || { warn "That token sees no Cloudflare zone for $GATEWAY_DOMAIN."; return 1; }
  for n in "$GATEWAY_DOMAIN" "$LIVEKIT_DOMAIN" "$TURN_DOMAIN"; do
    body="{\"type\":\"A\",\"name\":\"$n\",\"content\":\"$NODE_PUBLIC_IP\",\"ttl\":120,\"proxied\":false}"
    r=$(cf_api GET "/zones/$zone/dns_records?type=A&name=$n") || return 1
    rid=$(json_eval 'd["result"][0]["id"] if d.get("result") else ""' <<<"$r")
    if [[ -n $rid ]]; then r=$(cf_api PUT "/zones/$zone/dns_records/$rid" "$body") || return 1
    else r=$(cf_api POST "/zones/$zone/dns_records" "$body") || return 1; fi
    [[ $(json_eval 'd["success"]' <<<"$r") == True ]] || return 1
    r=$(cf_api GET "/zones/$zone/dns_records?type=AAAA&name=$n") || true
    if [[ -n $(json_eval 'd["result"][0]["id"] if d.get("result") else ""' <<<"$r") ]]; then
      warn "$n also has an AAAA (IPv6) record: remove it in Cloudflare unless it points at this server"
    fi
  done
  ok "Cloudflare: $GATEWAY_DOMAIN, $LIVEKIT_DOMAIN and $TURN_DOMAIN → $NODE_PUBLIC_IP (DNS only)"
}

# Offered for an own domain whose DNS is at Cloudflare: 0 when the records were made.
cloudflare_offer() {
  CLOUDFLARE_TOKEN=${CLOUDFLARE_API_TOKEN:-}
  if [[ -z $CLOUDFLARE_TOKEN ]] && ! uses_cloudflare "$GATEWAY_DOMAIN"; then return 1; fi
  command -v python3 >/dev/null || return 1
  say ""
  say "  This domain's DNS is at Cloudflare: I can create the three records for you."
  say "  Make an API token at dash.cloudflare.com → My Profile → API Tokens → \"Edit zone DNS\" for this zone."
  ask_opt "Cloudflare API token (Enter to create the records yourself)" "$CLOUDFLARE_TOKEN" 1
  CLOUDFLARE_TOKEN=$REPLY
  [[ -n $CLOUDFLARE_TOKEN ]] || return 1
  if cloudflare_set_records; then return 0; fi
  warn "Cloudflare refused (check the token's zone and permission); create the records yourself."
  CLOUDFLARE_TOKEN=""
  return 1
}

wait_dns() {
  say "  Checking that all three names point at $NODE_PUBLIC_IP …"
  local tries=0
  until dns_ready; do
    tries=$((tries + 1))
    if [[ $ASSUME_YES == 1 || $HAVE_TTY == 0 ]]; then
      ((tries < 30)) || die "The names still do not point at $NODE_PUBLIC_IP after 5 minutes."
      sleep 10; continue
    fi
    say "  After you change a record, resolvers can keep the old answer for up to 5 minutes."
    read_line "Press Enter to check again, or type 'skip' to continue anyway" ""
    if [[ ${REPLY,,} == skip ]]; then
      warn "Continuing without working DNS: HTTPS certificates will fail until the names point here."
      return
    fi
  done
}

choose_domains() {
  step "Domain names"
  say "  Your server needs three names that point at $NODE_PUBLIC_IP:"
  say "    gateway  – the address people add in the Distortion app"
  say "    livekit  – voice and video"
  say "    turn     – a relay for people behind strict firewalls"
  say ""
  local mode=1
  case ${DOMAIN_MODE:-} in own|other) mode=1 ;; sslip) mode=2 ;; duckdns) mode=3 ;; esac
  choose "Which names will you use?" "$mode" \
    "My own names (recommended: you create three DNS records)" \
    "Free sslip.io names made from the IP (nothing to set up)" \
    "A free DuckDNS name (you need a duckdns.org account)"

  local base="" kind=$REPLY sub="" token="" answer n gw
  case $kind in
    1)
      # Asked straight: the gateway's name, then the other two pre-filled after its pattern (editable).
      if [[ -z ${GATEWAY_DOMAIN:-} && -n ${BASE_DOMAIN:-} ]]; then GATEWAY_DOMAIN="gateway.${BASE_DOMAIN,,}"; fi
      ask "Gateway name (e.g. chat.example.com)" "${GATEWAY_DOMAIN:-}"
      gw=${REPLY,,}; valid_domain "$gw" || die "'$gw' is not a domain name."
      GATEWAY_DOMAIN=$gw
      if [[ $gw == *gateway* ]]; then
        LIVEKIT_DOMAIN=${LIVEKIT_DOMAIN:-${gw/gateway/livekit}}; TURN_DOMAIN=${TURN_DOMAIN:-${gw/gateway/turn}}
      else
        LIVEKIT_DOMAIN=${LIVEKIT_DOMAIN:-livekit.${gw#*.}}; TURN_DOMAIN=${TURN_DOMAIN:-turn.${gw#*.}}
      fi
      ask "Voice name" "$LIVEKIT_DOMAIN"; LIVEKIT_DOMAIN=${REPLY,,}
      ask "Relay name" "$TURN_DOMAIN"; TURN_DOMAIN=${REPLY,,}
      ;;
    2)
      base="${NODE_PUBLIC_IP//./-}.sslip.io"
      warn "sslip.io names are shared by many people: certificates can hit Let's Encrypt's weekly limits."
      warn "Fine to try Distortion; use your own domain for a server people rely on."
      ;;
    3)
      ask "Your DuckDNS name, without .duckdns.org" "${DUCKDNS_NAME:-}"
      sub=${REPLY,,}; sub=${sub%.duckdns.org}
      [[ $sub =~ ^[a-z0-9-]+$ ]] || die "'$sub' is not a DuckDNS name."
      ask_secret "Your DuckDNS token (shown on duckdns.org after you sign in)" "${DUCKDNS_TOKEN:-}"
      token=$REPLY
      answer=$(curl -fsS --max-time 10 "https://www.duckdns.org/update?domains=$sub&token=$token&ip=$NODE_PUBLIC_IP" || true)
      [[ $answer == OK ]] || die "DuckDNS refused the update (answer: '${answer:-none}'). Check the name and the token."
      ok "$sub.duckdns.org now points at $NODE_PUBLIC_IP (the token is not saved; run this again if your IP changes)"
      base="$sub.duckdns.org"
      ;;
  esac
  if [[ -n $base ]]; then
    GATEWAY_DOMAIN="gateway.$base" LIVEKIT_DOMAIN="livekit.$base" TURN_DOMAIN="turn.$base"
    say "  Names: $GATEWAY_DOMAIN, $LIVEKIT_DOMAIN, $TURN_DOMAIN"
  fi
  for n in "$GATEWAY_DOMAIN" "$LIVEKIT_DOMAIN" "$TURN_DOMAIN"; do valid_domain "$n" || die "'$n' is not a domain name."; done
  [[ $GATEWAY_DOMAIN != "$LIVEKIT_DOMAIN" && $GATEWAY_DOMAIN != "$TURN_DOMAIN" && $LIVEKIT_DOMAIN != "$TURN_DOMAIN" ]] ||
    die "The three names must be different."

  DOMAIN_KIND=$kind
  if [[ $kind == 3 ]]; then DUCKDNS_SUB=$sub; DUCKDNS_TOK=$token; fi
  if [[ $kind == 1 ]] && ! cloudflare_offer; then
    say ""
    say "  Create these DNS records at your domain provider (type A, value $NODE_PUBLIC_IP):"
    say "    $GATEWAY_DOMAIN"
    say "    $LIVEKIT_DOMAIN"
    say "    $TURN_DOMAIN"
    say "  Turn off any proxying (e.g. Cloudflare's orange cloud): voice cannot pass through it."
  fi
  wait_dns
}

choose_tls() {
  step "HTTPS"
  local def=1 users
  if port_busy tcp 80 || port_busy tcp 443; then
    warn "Something on this server already uses port 80 or 443."
    def=2
  fi
  case ${TLS_MODE:-} in caddy) def=1 ;; external) def=2 ;; esac
  choose "Who handles HTTPS?" "$def" \
    "Distortion does (recommended: free certificates from Let's Encrypt, nothing else to set up)" \
    "My own reverse proxy already does (you add three routes yourself)"
  if [[ $REPLY == 1 ]]; then
    DISTORTION_TLS=caddy
    if port_busy tcp 80 || port_busy tcp 443; then
      users=$(ss -H -ltnp 'sport = :443 or sport = :80' 2>/dev/null | grep -o 'users:(("[^"]*' | cut -d'"' -f2 | sort -u | tr '\n' ' ')
      die "Ports 80/443 are in use${users:+ by $users}. Stop that, or choose your own proxy."
    fi
  else
    DISTORTION_TLS=external
  fi
}

check_ports() {
  local busy=() p
  for p in 7880 7881 5349 8082; do
    if port_busy tcp "$p"; then busy+=("$p/tcp"); fi
  done
  if port_busy udp "$DISTORTION_TURN_UDP_PORT"; then busy+=("$DISTORTION_TURN_UDP_PORT/udp"); fi
  ((${#busy[@]} == 0)) || die "These ports are already in use on this server: ${busy[*]}. Distortion needs them."
  ok "The ports Distortion needs are free"
}

firewall_rules() { printf '%s\n' 80/tcp 443/tcp 7881/tcp "$SWARM_PORT/udp" "$DISTORTION_TURN_UDP_PORT/udp" 50000:51000/udp 30000:40000/udp; }
# The same ports as protocol:port for the provider APIs and iptables.
open_ports() { printf '%s\n' tcp:80 tcp:443 tcp:7881 "udp:$SWARM_PORT" "udp:$DISTORTION_TURN_UDP_PORT" udp:50000-51000 udp:30000-40000; }
PROVIDER=""

# The release swarm (2026-12-18: iroh, which is QUIC over UDP; BitTorrent on TCP $SWARM_PORT before that). Servers and
# desktop clients reach this one directly on UDP $SWARM_PORT where it is open, and always through the server's own
# relay, which is behind the gateway's HTTPS name: nothing has to be opened for it to work, the port only makes it
# faster.
# swarm_listens: whether the p2p container may publish the swarm port: it already does, or nothing else on this
# server holds it. Otherwise the server is reached through its relay only.
swarm_listens() {
  if docker port distortion-p2p "$SWARM_PORT/udp" 2>/dev/null | grep -q .; then return 0; fi
  ! port_busy udp "$SWARM_PORT"
}

# open_swarm_port: on a server installed before, open the swarm's port in the local firewall without asking, and only
# where the owner already let this script open the call ports (the 7881 rule is there); the TCP rule of the
# BitTorrent days goes. A hosting provider's firewall is outside the server.
open_swarm_port() {
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q 'Status: active'; then
    if ufw status 2>/dev/null | grep -qE '^7881(/tcp)? +ALLOW'; then
      if ufw status 2>/dev/null | grep -qE "^$SWARM_PORT/tcp +ALLOW"; then
        ufw delete allow "$SWARM_PORT/tcp" >/dev/null 2>&1 && history_log "ufw: closed TCP $SWARM_PORT (no longer used)"
      fi
      if ! ufw status 2>/dev/null | grep -qE "^$SWARM_PORT(/udp)? +ALLOW"; then
        ufw allow "$SWARM_PORT/udp" >/dev/null 2>&1 && history_log "ufw: opened UDP $SWARM_PORT (release swarm)"
      fi
    fi
    return 0
  fi
  command -v iptables >/dev/null || return 0
  iptables -C INPUT -p tcp --dport 7881 -j ACCEPT 2>/dev/null || return 0
  local changed=0
  if iptables -C INPUT -p tcp --dport "$SWARM_PORT" -j ACCEPT 2>/dev/null; then
    iptables -D INPUT -p tcp --dport "$SWARM_PORT" -j ACCEPT 2>/dev/null && changed=1
  fi
  if ! iptables -C INPUT -p udp --dport "$SWARM_PORT" -j ACCEPT 2>/dev/null; then
    iptables -I INPUT 1 -p udp --dport "$SWARM_PORT" -j ACCEPT 2>/dev/null && changed=1
  fi
  [[ $changed == 1 ]] || return 0
  if command -v netfilter-persistent >/dev/null; then netfilter-persistent save >/dev/null 2>&1 || true
  elif [[ -d /etc/iptables ]]; then iptables-save >/etc/iptables/rules.v4 2>/dev/null || true; fi
  history_log "iptables: UDP $SWARM_PORT opened, TCP $SWARM_PORT closed (release swarm)"
}

firewall() {
  step "Firewall"
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q 'Status: active'; then
    say "  ufw is active. Distortion needs: $(firewall_rules | tr "\n" " ")"
    if confirm "Open them in ufw?" y; then
      local r
      while IFS= read -r r; do ufw allow "$r" >/dev/null; done < <(firewall_rules)
      ok "ufw rules added"
    else
      warn "Open them yourself, or calls will not connect."
    fi
  else
    fix_iptables
  fi
  detect_provider
  provider_firewall
}

# Some images (Oracle Cloud's Ubuntu among them) ship iptables rules that reject everything but SSH.
fix_iptables() {
  command -v iptables >/dev/null || { ok "No local firewall on this server"; return 0; }
  local rules p proto port
  rules=$(iptables -S INPUT 2>/dev/null) || { ok "No local firewall on this server"; return 0; }
  if ! grep -qE -- '-P INPUT DROP|-j (REJECT|DROP)' <<<"$rules"; then ok "No local firewall rules block Distortion"; return 0; fi
  warn "This server's own iptables rules drop some incoming traffic (Oracle Cloud images block everything but SSH)."
  if ! confirm "Allow Distortion's ports in iptables?" y; then warn "Open them yourself, or calls will not connect."; return 0; fi
  for p in $(open_ports); do
    proto=${p%%:*}; port=${p#*:}; port=${port/-/:}
    iptables -C INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -p "$proto" --dport "$port" -j ACCEPT
  done
  if command -v netfilter-persistent >/dev/null && netfilter-persistent save >/dev/null 2>&1; then
    ok "iptables rules added, and saved for the next boot"
  elif [[ -d /etc/iptables ]] && iptables-save >/etc/iptables/rules.v4 2>/dev/null; then
    ok "iptables rules added, and saved for the next boot (/etc/iptables/rules.v4)"
  else
    ok "iptables rules added"
    warn "Nothing on this server keeps iptables rules across a reboot: install iptables-persistent to keep them, or add them again after one."
  fi
}

# The hosting provider, from the machine's DMI data (no network), else the metadata of the two whose API we use.
detect_provider() {
  local v="" f
  for f in sys_vendor product_name bios_vendor chassis_asset_tag board_vendor; do
    v+=" $(cat "/sys/class/dmi/id/$f" 2>/dev/null || true)"
  done
  case ${v,,} in
    *amazon*) PROVIDER=aws ;;
    *google*) PROVIDER=gcp ;;
    *oraclecloud*) PROVIDER=oracle ;;
    *7783-7084-3265-9085-8269-3286-77*) PROVIDER=azure ;;
    *hetzner*) PROVIDER=hetzner ;;
    *digitalocean*) PROVIDER=digitalocean ;;
    *vultr*) PROVIDER=vultr ;;
    *linode*|*akamai*) PROVIDER=linode ;;
    *ovh*) PROVIDER=ovh ;;
    *scaleway*) PROVIDER=scaleway ;;
  esac
  if [[ -z $PROVIDER ]]; then
    if curl -fs --max-time 1 http://169.254.169.254/hetzner/v1/metadata/instance-id >/dev/null 2>&1; then PROVIDER=hetzner
    elif curl -fs --max-time 1 http://169.254.169.254/metadata/v1/id >/dev/null 2>&1; then PROVIDER=digitalocean; fi
  fi
}

provider_firewall() {
  local ports="TCP 80, 443, 7881 and UDP $DISTORTION_TURN_UDP_PORT, $SWARM_PORT, 50000-51000, 30000-40000, from anywhere (0.0.0.0/0)"
  case $PROVIDER in
    hetzner)
      say "  This is a Hetzner Cloud server."
      if command -v python3 >/dev/null; then
        ask_opt "Hetzner Cloud API token (Security → API tokens, Read & Write) to open the ports for you; Enter to skip" "${HCLOUD_TOKEN:-}" 1
        if [[ -n $REPLY ]]; then
          if hetzner_firewall "$REPLY"; then return; fi
          warn "That did not work; do it in the console instead."
        fi
      fi
      say "  Hetzner console → Firewalls: only if a firewall is applied to this server, add inbound rules for $ports." ;;
    digitalocean)
      say "  This is a DigitalOcean droplet."
      if command -v python3 >/dev/null; then
        ask_opt "DigitalOcean API token (API → Tokens, write scope) to open the ports for you; Enter to skip" "${DIGITALOCEAN_TOKEN:-}" 1
        if [[ -n $REPLY ]]; then
          if do_firewall "$REPLY"; then return; fi
          warn "That did not work; do it in the console instead."
        fi
      fi
      say "  DigitalOcean → Networking → Firewalls: only if this droplet is in one, add inbound rules for $ports." ;;
    aws) say "  ${B}This is an AWS EC2 server.${R} EC2 console → Instances → this instance → Security → its security group →"
         say "  Edit inbound rules → add $ports." ;;
    gcp) say "  ${B}This is a Google Cloud VM.${R} VPC network → Firewall → Create firewall rule: Ingress, all instances"
         say "  (or this VM's network tag), source 0.0.0.0/0, tcp:80,443,7881 and udp:$DISTORTION_TURN_UDP_PORT,$SWARM_PORT,50000-51000,30000-40000." ;;
    azure) say "  ${B}This is an Azure VM.${R} The VM → Networking → Network settings → Create port rule → Inbound:"
           say "  add $ports." ;;
    oracle) say "  ${B}This is an Oracle Cloud server.${R} Networking → Virtual cloud networks → this VCN → Security Lists"
            say "  (or the instance's Network Security Group) → Add Ingress Rules: $ports." ;;
    vultr) say "  ${B}This is a Vultr server.${R} Only if a Firewall Group is linked to it: Network → Firewall → add $ports." ;;
    linode) say "  ${B}This is a Linode/Akamai server.${R} Only if a Cloud Firewall is attached: Linodes → this Linode →"
            say "  Network → Firewalls → add $ports." ;;
    ovh|scaleway) say "  ${B}Hosting: ${PROVIDER^^}.${R} If its network firewall or security group is on, add $ports." ;;
    *) say "  ${B}If your hosting provider has its own firewall (security group), open there too:${R}"
       say "    $ports" ;;
  esac
}

# Hetzner Cloud firewalls add up: a server with none applied takes everything; with one, a firewall of our own adds
# Distortion's ports without touching the owner's rules.
hetzner_firewall() {
  local token=$1 id resp rules="" p body
  id=$(curl -fs --max-time 3 http://169.254.169.254/hetzner/v1/metadata/instance-id) || return 1
  [[ $id =~ ^[0-9]+$ ]] || return 1
  resp=$(curl -fsS --max-time 15 -H "Authorization: Bearer $token" "https://api.hetzner.cloud/v1/servers/$id") || return 1
  if [[ $(json_eval 'len(d["server"]["public_net"]["firewalls"])' <<<"$resp") == 0 ]]; then
    ok "No Hetzner Cloud firewall is applied to this server: nothing to open there"; return 0
  fi
  resp=$(curl -fsS --max-time 15 -H "Authorization: Bearer $token" "https://api.hetzner.cloud/v1/firewalls?name=distortion-$id") || return 1
  if [[ $(json_eval 'len(d["firewalls"])' <<<"$resp") != 0 ]]; then ok "The Hetzner firewall distortion-$id is already there"; return 0; fi
  for p in $(open_ports); do
    rules+="${rules:+,}{\"direction\":\"in\",\"protocol\":\"${p%%:*}\",\"port\":\"${p#*:}\",\"source_ips\":[\"0.0.0.0/0\",\"::/0\"],\"description\":\"Distortion\"}"
  done
  body="{\"name\":\"distortion-$id\",\"rules\":[$rules],\"apply_to\":[{\"type\":\"server\",\"server\":{\"id\":$id}}]}"
  curl -fsS --max-time 20 -X POST -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
    -d "$body" https://api.hetzner.cloud/v1/firewalls >/dev/null || return 1
  ok "Hetzner firewall distortion-$id created and applied to this server"
}

# A droplet in no DigitalOcean firewall takes everything; one that is gets Distortion's ports added to that firewall.
do_firewall() {
  local token=$1 id resp fid rules="" p
  id=$(curl -fs --max-time 3 http://169.254.169.254/metadata/v1/id) || return 1
  [[ $id =~ ^[0-9]+$ ]] || return 1
  resp=$(curl -fsS --max-time 15 -H "Authorization: Bearer $token" "https://api.digitalocean.com/v2/firewalls?per_page=200") || return 1
  fid=$(json_eval "next((f['id'] for f in d['firewalls'] if $id in f.get('droplet_ids', [])), '')" <<<"$resp")
  if [[ -z $fid ]]; then
    ok "No DigitalOcean firewall lists this droplet: nothing to open there (one applied by tag is not checked)"; return 0
  fi
  for p in $(open_ports); do
    rules+="${rules:+,}{\"protocol\":\"${p%%:*}\",\"ports\":\"${p#*:}\",\"sources\":{\"addresses\":[\"0.0.0.0/0\",\"::/0\"]}}"
  done
  curl -fsS --max-time 20 -X POST -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
    -d "{\"inbound_rules\":[$rules]}" "https://api.digitalocean.com/v2/firewalls/$fid/rules" >/dev/null || return 1
  ok "Distortion's ports added to DigitalOcean firewall $fid"
}

valid_tz() { [[ $1 == UTC || ( $1 =~ ^[A-Za-z0-9_+/-]+$ && -e /usr/share/zoneinfo/$1 ) ]]; }

settings() {
  step "Settings"
  ask_opt "Your email for certificate notices (optional, Enter to skip)" "$ACME_EMAIL"
  if [[ -n $REPLY ]]; then valid_email "$REPLY" || die "'$REPLY' is not an email address."; fi
  ACME_EMAIL=$REPLY

  # A server behind NAT (the first step's check) or on a DuckDNS name usually has an address that changes.
  if [[ $BEHIND_NAT == 1 || $DOMAIN_KIND == 3 ]]; then
    say "  This server's public address may change (home connection or dynamic DNS)."
    if confirm "Check it every 10 minutes and follow a change (DNS name and voice settings)?" y; then
      DISTORTION_IP_WATCH=on
      DISTORTION_DUCKDNS_NAME=$DUCKDNS_SUB; DISTORTION_DUCKDNS_TOKEN=$DUCKDNS_TOK
      DISTORTION_CLOUDFLARE_TOKEN=$CLOUDFLARE_TOKEN
      if [[ $DOMAIN_KIND == 1 && -z $CLOUDFLARE_TOKEN ]]; then
        warn "Your DNS records are not managed here: after a change, point them at the new address yourself."
      fi
    fi
  fi

  local tz
  tz=$(timedatectl show -p Timezone --value 2>/dev/null || true)
  [[ -n $tz ]] || tz=$(cat /etc/timezone 2>/dev/null || echo UTC)
  DISTORTION_AUTO_UPDATE=${AUTO_UPDATE:-}
  if [[ -z $DISTORTION_AUTO_UPDATE ]]; then
    if confirm "Install Distortion updates automatically (at night, never during a call)?" y
    then DISTORTION_AUTO_UPDATE=true; else DISTORTION_AUTO_UPDATE=false; fi
  fi
  ask "Nightly time for updates and the data backup (HH:MM)" "${UPDATE_TIME:-05:00}"
  [[ $REPLY =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die "'$REPLY' is not a time like 05:00."
  DISTORTION_UPDATE_TIME=$REPLY
  ask "Time zone for that time" "${UPDATE_TZ:-$tz}"
  valid_tz "$REPLY" || die "'$REPLY' is not a known time zone."
  DISTORTION_UPDATE_TIMEZONE=$REPLY
}

random_alnum() { head -c 1024 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | cut -c "1-$1"; }

write_env() {
  step "Writing the configuration"
  umask 077
  mkdir -p "$DS_DIR/state"
  chmod 700 "$DS_DIR" "$DS_DIR/state"
  [[ -n $LIVEKIT_KEYS ]] || LIVEKIT_KEYS="API$(random_alnum 12): $(random_alnum 48)"
  {
    echo "# Written by distortion $SCRIPT_VERSION on $(date +%Y-%m-%dT%H:%M:%S%z). Mode 600: keep it private."
    echo "# After editing, run: distortion apply"
    echo "DISTORTION_TLS=$DISTORTION_TLS"
    echo "DISTORTION_AUTO_UPDATE=$DISTORTION_AUTO_UPDATE"
    echo "DISTORTION_UPDATE_TIME=$DISTORTION_UPDATE_TIME"
    echo "DISTORTION_UPDATE_TIMEZONE=$DISTORTION_UPDATE_TIMEZONE"
    local c
    for c in "${COMPONENTS[@]}"; do echo "DISTORTION_IMAGE_$(comp_var "$c")=$(comp_ref "$c")"; done
    echo "GATEWAY_DOMAIN=$GATEWAY_DOMAIN"
    echo "LIVEKIT_DOMAIN=$LIVEKIT_DOMAIN"
    echo "TURN_DOMAIN=$TURN_DOMAIN"
    echo "ACME_EMAIL=$ACME_EMAIL"
    echo "LIVEKIT_KEYS=$LIVEKIT_KEYS"
    echo "NODE_PUBLIC_IP=$NODE_PUBLIC_IP"
    echo "RTC_INTERFACE=$RTC_INTERFACE"
    echo "RTC_BEHIND_NAT=$BEHIND_NAT"
    echo "DISTORTION_IP_WATCH=$DISTORTION_IP_WATCH"
    echo "DISTORTION_TURN_UDP_PORT=$DISTORTION_TURN_UDP_PORT"
    echo "DISTORTION_GATEWAY_BIND=$DISTORTION_GATEWAY_BIND"
    # Kept only for following an address change (distortion ipwatch); this file is readable by root alone.
    echo "DISTORTION_DUCKDNS_NAME=$DISTORTION_DUCKDNS_NAME"
    echo "DISTORTION_DUCKDNS_TOKEN=$DISTORTION_DUCKDNS_TOKEN"
    echo "DISTORTION_CLOUDFLARE_TOKEN=$DISTORTION_CLOUDFLARE_TOKEN"
    # Buffered streaming; changed with: distortion buffer on | off
    echo "DISTORTION_BUFFER=$DISTORTION_BUFFER"
    echo "DISTORTION_BUFFER_MB=$DISTORTION_BUFFER_MB"
    echo "DISTORTION_BUFFER_STREAMS=$DISTORTION_BUFFER_STREAMS"
    echo "DISTORTION_BUFFER_KBPS=$DISTORTION_BUFFER_KBPS"
  } >"$DS_DIR/.env.new"
  chmod 600 "$DS_DIR/.env.new"
  mv "$DS_DIR/.env.new" "$DS_DIR/.env"
  ok "$DS_DIR/.env"
}

summary() {
  step "Ready to install"
  local nat="" https updates
  if [[ $BEHIND_NAT == 1 ]]; then nat=" (behind NAT)"; fi
  if [[ $DISTORTION_TLS == caddy ]]; then https="by Distortion (Let's Encrypt)"; else https="by your own proxy"; fi
  if [[ $DISTORTION_AUTO_UPDATE == true ]]; then updates="automatic, $DISTORTION_UPDATE_TIME $DISTORTION_UPDATE_TIMEZONE"
  else updates="manual (backup still nightly at $DISTORTION_UPDATE_TIME)"; fi
  say "  Gateway   https://$GATEWAY_DOMAIN"
  say "  Voice     $LIVEKIT_DOMAIN"
  say "  Relay     $TURN_DOMAIN"
  say "  Server    $NODE_PUBLIC_IP on $RTC_INTERFACE$nat"
  say "  HTTPS     $https"
  say "  Updates   $updates"
  say "  Images    $DS_IMAGE_BASE/distortion-{gateway,p2p,buffer}:$DS_TAG"
  say "  Files     $DS_DIR"
  confirm "Install now?" y || die "Cancelled. Nothing was installed; $DS_DIR/.env is kept for next time."
}

# ================================================================ host tuning for calls

# The server-wide settings Distortion offers, as name|minimum|why. Values are only ever raised: a larger value the
# owner already set is kept. Measured on the small production hosts (2026-12-08/11).
TUNING=(
  "net.core.rmem_default|4194304|UDP receive buffer every socket gets; LiveKit never sets its own, and 208 KB dropped packets in calls"
  "net.core.rmem_max|8388608|largest receive buffer a program may ask for"
  "net.core.wmem_default|1048576|UDP send buffer; absorbs keyframe bursts to many listeners"
  "net.core.wmem_max|8388608|largest send buffer a program may ask for"
  "net.core.netdev_max_backlog|5000|incoming packets the network card may queue for the kernel (default 1000)"
)
# 99-zzz: applied after the VPS baseline's 99-zz-vps-udp.conf at boot, so the larger values of the two win.
TUNING_FILE=/etc/sysctl.d/99-zzz-distortion.conf

human() { # bytes -> 4 MB, else the number
  local v=$1
  if [[ $v =~ ^[0-9]+$ ]] && ((v >= 1048576 && v % 1048576 == 0)); then printf '%s MB' $((v / 1048576)); else printf '%s' "$v"; fi
}

host_tuning() {
  step "Optimising this server for calls"
  local row name want why cur new lines=() changes=0 cc avail
  printf '  %s%-34s %-12s %-12s %s%s\n' "$B" "Setting" "Now" "Distortion" "Why" "$R" >&2
  for row in "${TUNING[@]}"; do
    IFS='|' read -r name want why <<<"$row"
    cur=$(sysctl -n "$name" 2>/dev/null || true)
    if [[ -z $cur ]]; then
      printf '  %-34s %-12s %-12s %s\n' "$name" "-" "-" "not available on this host; skipped" >&2
      continue
    fi
    new=$want
    if [[ $cur =~ ^[0-9]+$ ]] && ((cur > want)); then new=$cur; fi
    if [[ $cur != "$new" ]]; then changes=$((changes + 1)); fi
    printf '  %-34s %-12s %-12s %s\n' "$name" "$(human "$cur")" "$(human "$new")" "$why" >&2
    lines+=("$name = $new")
  done
  # BBR: TCP only (signalling, TURN over TLS, the 7881 fallback). Media is UDP and untouched; measured 2026-12-11: no
  # reordering or loss under fq_codel or fq on an unsaturated link. The packet scheduler is left as it is.
  cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "?")
  modprobe tcp_bbr >/dev/null 2>&1 || true
  avail=$(cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || true)
  if [[ " $avail " == *" bbr "* ]]; then
    if [[ $cc != bbr ]]; then changes=$((changes + 1)); fi
    printf '  %-34s %-12s %-12s %s\n' "net.ipv4.tcp_congestion_control" "$cc" "bbr" "TCP sending (signalling, TURN/TLS); voice and video are UDP and unaffected" >&2
    lines+=("net.ipv4.tcp_congestion_control = bbr")
  else
    printf '  %-34s %-12s %-12s %s\n' "net.ipv4.tcp_congestion_control" "$cc" "$cc" "BBR is not available in this kernel; left as it is" >&2
  fi
  printf '  %-34s %-12s %-12s %s\n' "System journal size" "unlimited" "200 MB" "an unbounded journal once pushed a small host's load to 19" >&2
  printf '  %-34s %-12s %-12s %s\n' "Packet scheduler" "$(tc qdisc show 2>/dev/null | awk 'NR==1{print $2}')" "unchanged" "measured: fq_codel and fq keep every flow in order" >&2
  say ""
  local default=y
  if [[ ${TUNE:-} == [nN]* ]]; then default=n; fi
  if ! confirm "Apply these server-wide settings?" "$default"; then
    warn "Left as they are. Calls can drop packets under load; run 'sudo distortion tune' to apply later."
    return 0
  fi

  {
    echo "# Written by distortion: server-wide settings for calls. Values are only ever raised; 'distortion tune' rewrites it."
    printf '%s\n' "${lines[@]}"
  } >"$TUNING_FILE"
  rm -f /etc/sysctl.d/99-zz-distortion-udp.conf /etc/sysctl.d/99-zz-distortion.conf
  if [[ " $avail " == *" bbr "* ]]; then echo tcp_bbr >/etc/modules-load.d/distortion.conf; fi
  # Each value is read back: some hosts (containers such as LXC or OpenVZ) accept a write and keep the old value.
  local line key value failed=()
  for line in "${lines[@]}"; do
    key=${line%% =*}; value=${line##*= }
    sysctl -w "$key=$value" >/dev/null 2>&1 || true
    if [[ $(sysctl -n "$key" 2>/dev/null) != "$value" ]]; then failed+=("$key"); fi
  done
  if ((${#failed[@]} == 0)); then ok "Applied, and kept across reboots ($TUNING_FILE)"
  else warn "This host did not take: ${failed[*]}. It is probably a container (LXC, OpenVZ) that keeps them for its host; the rest is applied. Ask the provider, or use a KVM server."; fi

  # Docker's own logs are capped per container in compose.yml; the journal is capped here.
  if [[ -d /etc/systemd ]]; then
    mkdir -p /etc/systemd/journald.conf.d
    printf '[Journal]\nSystemMaxUse=200M\n' >/etc/systemd/journald.conf.d/50-distortion.conf
    systemctl restart systemd-journald >/dev/null 2>&1 || true
    ok "System journal capped at 200 MB"
  fi
  ok "LiveKit runs with 200 MB of reserved memory and 5x the CPU weight of the other containers"
}

# The full server baseline (`distortion optimize`, the bundled VPS optimizer) offered on the hosts it supports. Off by
# default: it changes things beyond calls. It gets the time zone chosen for Distortion's nightly run, never Moscow.
offer_baseline() {
  local version tz
  version=$(. /etc/os-release 2>/dev/null; echo "${ID:-}-${VERSION_ID:-}")
  [[ $version == ubuntu-24.04 || $version == ubuntu-26.04 ]] || return 0
  tz=${DISTORTION_UPDATE_TIMEZONE:-$(timedatectl show -p Timezone --value 2>/dev/null || echo UTC)}
  say ""
  say "  ${B}Full server baseline${R} (optional, beyond calls):"
  say "    frees the memory kdump reserves for crash dumps, adds 2 GiB swap if there is none (swappiness 10),"
  say "    caps Docker's own logs and prunes unused images daily, and sets the system time zone to $tz."
  say "    Existing swap and Docker settings are kept; replaced files are backed up in /var/backups/vps-optimize/."
  say "    Preview it any time with: sudo distortion optimize --dry-run"
  local default=n
  if [[ ${BASELINE:-} == [yY]* ]]; then default=y; fi
  if confirm "Apply the full server baseline too?" "$default"; then
    cmd_optimize --apply --timezone "$tz" || warn "The baseline stopped; see its output above. Distortion does not depend on it."
  fi
}

cmd_tune() {
  need_root
  host_tuning
  offer_baseline
}

# ================================================================ rendering (compose.yml and the two configs)

render_all() {
  mkdir -p "$DS_DIR/config"
  chmod 755 "$DS_DIR/config"
  render_livekit
  if [[ $DISTORTION_TLS == caddy ]]; then render_caddy; else rm -f "$DS_DIR/config/caddy.yaml"; fi
  render_compose
}

render_livekit() {
  local key=${LIVEKIT_KEYS%%:*} ice_lite=true
  if [[ ${RTC_BEHIND_NAT:-$BEHIND_NAT} == 1 ]]; then ice_lite=false; fi
  cat >"$DS_DIR/config/livekit.yaml.new" <<EOF
# Written by distortion; your changes are replaced. Settings live in $DS_DIR/.env.
port: 7880
rtc:
  tcp_port: 7881
  port_range_start: 50000
  port_range_end: 51000
  node_ip: $NODE_PUBLIC_IP
  use_external_ip: false
  interfaces:
    includes:
      - $RTC_INTERFACE
  congestion_control:
    enabled: true
    allow_pause: true
  allow_tcp_fallback: true
  use_ice_lite: $ice_lite
logging:
  level: info
turn:
  enabled: true
  domain: $TURN_DOMAIN
  udp_port: $DISTORTION_TURN_UDP_PORT
  # TLS for the relay is terminated in front of LiveKit (the bundled Caddy or your proxy) and arrives here decrypted.
  tls_port: 5349
  external_tls: true
webhook:
  api_key: $key
  urls:
    - http://127.0.0.1:8082/api/livekit/webhook
EOF
  chmod 644 "$DS_DIR/config/livekit.yaml.new"
  mv "$DS_DIR/config/livekit.yaml.new" "$DS_DIR/config/livekit.yaml"
}

render_caddy() {
  local acme=""
  if [[ -n $ACME_EMAIL ]]; then
    acme="    automation:
      policies:
        - issuers:
            - module: acme
              email: \"$ACME_EMAIL\""
  fi
  cat >"$DS_DIR/config/caddy.yaml.new" <<EOF
# Written by distortion; your changes are replaced. One :443 listener serves the gateway, LiveKit and TURN/TLS,
# chosen by TLS server name; :80 redirects to HTTPS and answers Let's Encrypt's HTTP challenges.
logging:
  logs:
    default:
      level: WARN
storage:
  module: file_system
  root: /data
apps:
  tls:
    certificates:
      automate:
        - "$GATEWAY_DOMAIN"
        - "$LIVEKIT_DOMAIN"
        - "$TURN_DOMAIN"
$acme
  http:
    servers:
      redirect:
        listen:
          - ":80"
        routes:
          - handle:
              - handler: static_response
                status_code: 308
                headers:
                  Location:
                    - "https://{http.request.host}{http.request.uri}"
  layer4:
    servers:
      main:
        listen:
          - ":443"
        routes:
          - match:
              - tls:
                  sni:
                    - "$TURN_DOMAIN"
            handle:
              - handler: tls
              - handler: proxy
                upstreams:
                  - dial:
                      - "127.0.0.1:5349"
          - match:
              - tls:
                  sni:
                    - "$LIVEKIT_DOMAIN"
            handle:
              - handler: tls
                connection_policies:
                  - alpn:
                      - "http/1.1"
              - handler: proxy
                upstreams:
                  - dial:
                      - "127.0.0.1:7880"
          - match:
              - tls:
                  sni:
                    - "$GATEWAY_DOMAIN"
            handle:
              - handler: tls
                connection_policies:
                  - alpn:
                      - "http/1.1"
              - handler: proxy
                upstreams:
                  - dial:
                      - "127.0.0.1:8082"
EOF
  chmod 644 "$DS_DIR/config/caddy.yaml.new"
  mv "$DS_DIR/config/caddy.yaml.new" "$DS_DIR/config/caddy.yaml"
}

render_compose() {
  # The gateway calls LiveKit's server API at the public voice name. With the bundled Caddy that name resolves, inside
  # the gateway, to this host, so the call stays on the machine instead of leaving and coming back.
  local hosts=""
  if [[ $DISTORTION_TLS == caddy ]]; then
    hosts="    extra_hosts:
      - \"$LIVEKIT_DOMAIN:host-gateway\""
  fi
  # The gateway's port on each listed address: 127.0.0.1 for the bundled Caddy and LiveKit's webhook, plus any address a
  # reverse proxy in a container reaches (DISTORTION_GATEWAY_BIND, comma-separated).
  # The release swarm: this server's own relay, which the gateway hands /relay to, is always there; the UDP port is
  # stated to others only when it is free to publish.
  local swarm_env="      P2p__Swarm__Listen: \"off\"" swarm_ports=""
  if swarm_listens; then
    swarm_env="      P2p__Swarm__Port: \"$SWARM_PORT\""
    swarm_ports="    ports:
      - \"$SWARM_PORT:6881/udp\"
"
  fi
  swarm_env+="
      P2p__Swarm__RelayListen: \"0.0.0.0:3340\"
      P2p__Swarm__RelayUrl: https://$GATEWAY_DOMAIN"
  local binds="" address
  for address in ${DISTORTION_GATEWAY_BIND//,/ }; do
    valid_ipv4 "$address" || die "DISTORTION_GATEWAY_BIND: '$address' is not an IPv4 address."
    binds+="      - \"$address:8082:8080\"
"
  done
  if [[ ",$DISTORTION_GATEWAY_BIND," != *,127.0.0.1,* ]]; then binds+="      - \"127.0.0.1:8082:8080\"
"; fi
  binds=${binds%$'\n'}
  # Buffered streaming: the gateway is pointed at the buffer, and joins its network, only while the buffer can run
  # (turned on and its image pinned). It never waits for it: with the buffer down it answers 503 for buffered shares.
  local buffer_env="" buffer_net="" buffer_service=""
  if comp_enabled buffer; then
    buffer_env="      BufferedShare__ServiceUrl: http://buffer:8097
"
    buffer_net=", buffer"
  fi
  if comp_wanted buffer; then buffer_service=$(buffer_service_yaml); fi
  cat >"$DS_DIR/compose.yml.new" <<EOF
# Written by distortion $SCRIPT_VERSION; your changes are replaced. Settings live in $DS_DIR/.env,
# image digests in $DS_DIR/state/images.env. Run: distortion apply
name: distortion

x-logging: &logging
  driver: local
  options:
    max-size: "20m"
    max-file: "5"

services:
  gateway:
    image: \${PIN_GATEWAY:?run distortion update}
    container_name: distortion-gateway
    restart: unless-stopped
    stop_grace_period: 45s
    environment:
      Storage__KeyFile: /app/secrets/db-key
      LiveKit__Url: wss://$LIVEKIT_DOMAIN
      LiveKit__Keys: \${LIVEKIT_KEYS:?}
      LiveKit__StunUrl: stun:$TURN_DOMAIN:$DISTORTION_TURN_UDP_PORT
      LiveKit__TurnUdpUrl: turn:$TURN_DOMAIN:$DISTORTION_TURN_UDP_PORT?transport=udp
      LiveKit__TurnTlsUrl: turns:$TURN_DOMAIN:443?transport=tcp
      LiveKit__TurnTtlSeconds: "300"
      Voice__RoomsFile: data/rooms.json
      Voice__TokenTtlMinutes: "30"
      Voice__PresenceTtlSeconds: "45"
      Voice__PresenceReconcileSeconds: "60"
      Auth__UsersFile: data/users.json
      Auth__SessionTokenKeyFile: /app/secrets/session-key.json
      Auth__OpaqueSetupFile: /app/secrets/opaque-setup.json
      Auth__ServerIdentityFile: /app/secrets/server-identity.json
      Auth__PublicOrigins__0: https://$GATEWAY_DOMAIN
      # While the server has no owner, only the one-time invite in this file registers the first account.
      Auth__OwnerClaimFile: /app/secrets/owner-claim
      # Once the owner exists, the one-time invite the chat key holder registers its own account with.
      Auth__KeyholderClaimFile: /app/claims/keyholder-claim
      Auth__SessionDays: "90"
      Auth__SessionIdleDays: "30"
      Auth__PasswordCheckDays: "14"
      Auth__VapidSubject: mailto:${ACME_EMAIL:-admin@$GATEWAY_DOMAIN}
      Diagnostics__LogDirectory: data/logs
      Diagnostics__MaxFileBytes: "20971520"
      Diagnostics__RetainedFiles: "10"
      Chat__RelayUrl: ws://chat-relay:4000
      Chat__DatabaseFile: data/chat.sqlite
      Chat__PublicOrigins__0: https://$GATEWAY_DOMAIN
      Chat__Keys: "true"
      Chat__Refound: "true"
      Chat__BlobMaxBytes: "20971536"
      Chat__BlobUserQuotaBytes: "524288000"
      Chat__BlobTotalQuotaBytes: "4294967296"
      Chat__BlobMinFreeBytes: "268435456"
      Discovery__Mode: relay
      Discovery__ServiceUrl: http://p2p:8090
      Discovery__ServiceStatusUrl: http://p2p:8091/internal/status
      Discovery__InternalListen: 0.0.0.0:8083
${buffer_env}      Network__TrustedProxies__0: 172.16.0.0/12
    volumes:
      - $DS_DIR/data/gateway:/app/data
      - $DS_DIR/secrets:/app/secrets
      - $DS_DIR/claims:/app/claims
$hosts
    ports:
$binds
    cap_drop: [ALL]
    security_opt: [no-new-privileges:true]
    logging: *logging
    networks: [default, chat, keyholder$buffer_net]
    depends_on: [chat-relay]

  chat-relay:
    image: \${PIN_CHAT_RELAY:?run distortion update}
    container_name: distortion-chat-relay
    restart: unless-stopped
    stop_grace_period: 45s
    environment:
      PORT: "4000"
      EVOLU_RELAY_MAX_OWNER_BYTES: 128MiB
      EVOLU_RELAY_LOG_LEVEL: warn
      NODE_OPTIONS: --max-old-space-size=128
    volumes:
      - $DS_DIR/data/relay:/app/data
    healthcheck:
      test: [CMD, wget, -qO-, http://127.0.0.1:4000/health]
      interval: 20s
      timeout: 5s
      retries: 6
      start_period: 15s
    mem_limit: 192m
    memswap_limit: 192m
    pids_limit: 128
    logging: *logging
    networks: [chat]

  p2p:
    image: \${PIN_P2P:?run distortion update}
    container_name: distortion-p2p
    restart: unless-stopped
    environment:
      P2p__OwnOrigins__0: https://$GATEWAY_DOMAIN
      P2p__DataDir: /data
      P2p__Listen: 0.0.0.0:8090
      P2p__InternalListen: 0.0.0.0:8091
      P2p__Dht__Mode: announce
      P2p__GatewayCardUrl: http://gateway:8083/internal/discovery/card
      # Client mirror (Stable desktop releases spread peer to peer): current and previous release of each platform,
      # about 0.4 GB today; older blobs are deleted on every pass.
      P2p__Updates__MaxBytes: "1073741824"
      # The release swarm (servers pass a new client on to each other by BitTorrent): at most 20 GiB sent a day.
$swarm_env
      Network__TrustedProxies__0: 172.16.0.0/12
${swarm_ports}    volumes:
      - $DS_DIR/data/p2p:/data
    read_only: true
    tmpfs:
      - /tmp:size=8m,mode=1777
    cap_drop: [ALL]
    security_opt: [no-new-privileges:true]
    mem_limit: 128m
    memswap_limit: 128m
    pids_limit: 128
    logging: *logging
    networks: [default]

  livekit:
    image: \${PIN_LIVEKIT:?run distortion update}
    container_name: distortion-livekit
    restart: unless-stopped
    stop_grace_period: 60s
    network_mode: host
    # Calls come first on a small host (measured 2026-12-08/09): memory.low keeps LiveKit's pages resident instead of
    # evicted and re-read mid-call, and cpu.weight ~5x every other container lets media go first when the host is busy.
    mem_reservation: 200m
    cpu_shares: 8192
    environment:
      LIVEKIT_KEYS: \${LIVEKIT_KEYS:?}
    command: [--config, /config/livekit.yaml]
    volumes:
      - $DS_DIR/config:/config:ro
    logging: *logging

  caddy:
    image: \${PIN_CADDY:-none}
    profiles: [tls]
    container_name: distortion-caddy
    restart: unless-stopped
    network_mode: host
    command: [run, --config, /config/caddy.yaml, --adapter, yaml]
    volumes:
      - $DS_DIR/config:/config:ro
      - $DS_DIR/data/caddy:/data
    logging: *logging

  # The chat key holder: the gateway's own image as a process of its own. It registers its own account with the
  # one-time invite the gateway leaves in claims/ once the owner exists, then keeps the public text channels' keys.
  # It never sees secrets/, and the gateway never holds chat keys.
  keyholder:
    image: \${PIN_GATEWAY:?run distortion update}
    command: [keyholder]
    container_name: distortion-keyholder
    restart: unless-stopped
    stop_grace_period: 45s
    environment:
      KEYHOLDER_GATEWAY_URL: http://gateway:8080
      KEYHOLDER_REALM_ORIGIN: https://$GATEWAY_DOMAIN
      KEYHOLDER_CLAIM_FILE: /claims/keyholder-claim
      KEYHOLDER_DATA_DIR: /app/data
    volumes:
      - $DS_DIR/data/keyholder:/app/data
      - $DS_DIR/claims:/claims:ro
    read_only: true
    tmpfs:
      - /tmp:size=16m,mode=1777
    cap_drop: [ALL]
    security_opt: [no-new-privileges:true]
    mem_limit: 192m
    memswap_limit: 192m
    pids_limit: 64
    logging: *logging
    networks: [keyholder]
    depends_on: [gateway]
$buffer_service

networks:
  default: {}
  # Gateway <-> chat relay only.
  chat:
    internal: true
  # Gateway <-> key holder only.
  keyholder:
    internal: true
  # Gateway <-> buffer only (made only while the buffer runs).
  buffer:
    internal: true
EOF
  chmod 600 "$DS_DIR/compose.yml.new"
  mv "$DS_DIR/compose.yml.new" "$DS_DIR/compose.yml"
}

prepare_dirs() {
  local d
  for d in data/gateway data/relay data/keyholder data/p2p data/caddy "$BUFFER_DIR_NAME" secrets claims snapshots state config; do
    mkdir -p "$DS_DIR/$d"
  done
  # The gateway and the key holder run as uid 1654: claims/ is the one folder they share.
  chown 1654:1654 "$DS_DIR/data/gateway" "$DS_DIR/secrets" "$DS_DIR/claims" "$DS_DIR/data/keyholder"
  chown 1000:1000 "$DS_DIR/data/relay"
  chown 10001:10001 "$DS_DIR/data/p2p"
  # The buffer (uid 10001) keeps what people share on screen in here for a few minutes: nobody else may look.
  chown 10001:10001 "$DS_DIR/$BUFFER_DIR_NAME"
  chmod 700 "$DS_DIR/secrets" "$DS_DIR/claims" "$DS_DIR/data/keyholder" "$DS_DIR/snapshots" "$DS_DIR/state" \
    "$DS_DIR/$BUFFER_DIR_NAME"
}

# ================================================================ buffered streaming (optional)

# A person who shares their screen as "Buffered" uploads it in short pieces. The buffer service keeps the last
# minutes of each share, and viewers watch about 10 seconds late: no freezes on a poor connection, and they can go
# back. It is the only part of a server that holds what people share, in a rolling window that is wiped when the
# share ends, so it runs only where the owner turned it on and the server passed the checks below.
# Sizes are whole MiB, bitrates kbit/s, windows seconds. One second of a share takes cap x 1.15 (the service's rule).
BUFFER_DIR_NAME=data/buffer
BUFFER_PROBE_MB=256       # the write test: this many MiB, written and synced, twice
BUFFER_MIN_MBS=20         # the slowest disk, in MB/s, that gets disk mode
BUFFER_BLOB_KB=4194304    # the gateway's budget for chat files (Chat__BlobTotalQuotaBytes)
BUFFER_MIRROR_KB=1048576  # the client mirror's budget (P2p__Updates__MaxBytes)
# Where the checks read; the tests point them elsewhere.
BUFFER_MEMINFO=/proc/meminfo
BUFFER_CGROUP=/sys/fs/cgroup
# What buffer_check found (see there) and what buffer_plan settled on.
BUF_FACTS=() BUF_DISK_MB=0 BUF_DISK_WHY="" BUF_RAM_MB=0 BUF_RAM_WHY="" BUF_RAM_HOLD_MB=0 BUF_HINT="" BUF_PROBE=""
BUF_MODE="" BUF_MB="" BUF_STREAMS="" BUF_KBPS="" BUF_WHY="" BUF_NOTE=""

# buffer_mb_for streams kbps seconds -> the MiB that holds it (kbit/s x 125 bytes x 1.15 = 143.75 bytes a second)
buffer_mb_for() { printf '%s' $((($1 * $2 * $3 * 14375 / 100 + 1048575) / 1048576)); }
# buffer_window_for MiB streams kbps -> the seconds each share gets, 600 at most
buffer_window_for() {
  local w=$(($1 * 1048576 * 100 / ($2 * $3 * 14375)))
  if ((w > 600)); then w=600; fi
  printf '%s' "$w"
}
# buffer_fit MiB kbps -> the most shares at once that get one minute each in that budget, 64 at most
buffer_fit() {
  local n=$(($1 * 1048576 * 100 / ($2 * 60 * 14375)))
  if ((n > 64)); then n=64; fi
  printf '%s' "$n"
}
# buffer_size MiB streams kbps -> the MiB of the longest window (10, 5, 2 or 1 minutes) that fits in that budget;
# fails when one minute does not
buffer_size() {
  local w mb
  for w in 600 300 120 60; do
    mb=$(buffer_mb_for "$2" "$3" "$w")
    if ((mb <= $1)); then printf '%s' "$mb"; return 0; fi
  done
  return 1
}
# tenths n -> 21.6, or 9 when the tenth is zero (n is the value times ten)
tenths() { if (($1 % 10 == 0)); then printf '%s' $(($1 / 10)); else printf '%s.%s' $(($1 / 10)) $(($1 % 10)); fi; }
# mb_text MiB -> 512 MiB, 1.6 GiB
mb_text() { if (($1 < 1024)); then printf '%s MiB' "$1"; else printf '%s GiB' "$(tenths $(($1 * 10 / 1024)))"; fi; }
window_text() { if (($1 % 60 == 0)); then printf '%s min' $(($1 / 60)); else printf '%s s' "$1"; fi; }
# Viewers of one share: 4 per CPU core, 12 at most (every viewer is a download the gateway passes on).
buffer_viewers() {
  local n
  n=$(($(cpu_count) * 4))
  if ((n > 12)); then n=12; fi
  printf '%s' "$n"
}
# buffer_pin -> the digest the buffer's tag points at now. Fails, silently, while the image cannot be fetched (it is
# not published yet, or the registry does not answer).
buffer_pin() { target_pin buffer 2>/dev/null; }
# buffer_gives mode MiB streams kbps -> one sentence: how far back viewers of each share can go, and what that takes
buffer_gives() {
  local shares="1 share" each="" takes
  if [[ $3 != 1 ]]; then shares="$3 shares" each=" in each"; fi
  if [[ $1 == ram ]]; then takes="up to $(mb_text $(($2 + 128))) of memory"; else takes="$(mb_text "$2") of disk"; fi
  printf '%s at once, up to %s kbit/s each: viewers can go back %s%s. That takes %s.' "$shares" "$4" \
    "$(window_text "$(buffer_window_for "$2" "$3" "$4")")" "$each" "$takes"
}
buffer_summary() {
  local where=disk shares="1 share"
  if [[ $DISTORTION_BUFFER == ram ]]; then where=memory; fi
  if [[ $DISTORTION_BUFFER_STREAMS != 1 ]]; then shares="$DISTORTION_BUFFER_STREAMS shares"; fi
  printf '%s of %s, %s at once, up to %s kbit/s, %s back' "$(mb_text "$DISTORTION_BUFFER_MB")" "$where" \
    "$shares" "$DISTORTION_BUFFER_KBPS" \
    "$(window_text "$(buffer_window_for "$DISTORTION_BUFFER_MB" "$DISTORTION_BUFFER_STREAMS" "$DISTORTION_BUFFER_KBPS")")"
}

# ---- what the checks read: one small function each

# mem_kb MemTotal|MemAvailable|SwapTotal -> kB
mem_kb() {
  if [[ ! -r $BUFFER_MEMINFO ]]; then printf '0'; return; fi
  awk -v k="$1:" '$1 == k {v = $2} END {print v + 0}' "$BUFFER_MEMINFO"
}
# cgroup_mem_max -> this machine's own memory limit in kB when it is a container that has one, else nothing
cgroup_mem_max() {
  local v
  v=$(cat "$BUFFER_CGROUP/memory.max" 2>/dev/null || true)
  if [[ $v =~ ^[0-9]+$ ]]; then printf '%s' $((v / 1024)); fi
}
# Docker bounds a container's memory through cgroup v2 and its memory controller.
cgroup_v2() { [[ -f $BUFFER_CGROUP/cgroup.controllers ]]; }
memory_controller() { grep -qw memory "$BUFFER_CGROUP/cgroup.controllers" 2>/dev/null; }
# virt_kind -> kvm, lxc, openvz, none, …
virt_kind() { systemd-detect-virt 2>/dev/null || true; }
cpu_count() { nproc 2>/dev/null || echo 1; }
# dir_fs dir -> the type of the filesystem the folder is on; dir_source dir -> the device it is on
dir_fs() { findmnt -n -o FSTYPE -T "$1" 2>/dev/null || true; }
dir_source() { findmnt -n -o SOURCE -T "$1" 2>/dev/null || true; }
dir_free_kb() { { df -Pk "$1" 2>/dev/null || true; } | awk 'NR == 2 {v = $4} END {print v + 0}'; }
# used_kb path… -> kB they take together; a path that is not there takes none
used_kb() { { du -sk "$@" 2>/dev/null || true; } | awk '{s += $1} END {print s + 0}'; }
# buffer_held_kb -> kB the running buffer holds now, as the service itself counts them; 0 when it does not answer
buffer_held_kb() {
  local json used
  json=$(buffer_status_json) || json=""
  used=$(json_number usedBytes <<<"$json")
  printf '%s' $((${used:-0} / 1024))
}
# source_is_mmc device -> 0 when it is an SD card or eMMC, or sits on one (a partition, LVM, LUKS). btrfs names its
# source with the subvolume after it (/dev/mmcblk0p2[/@]): the device is what stands before the bracket.
source_is_mmc() {
  local dev=${1%%\[*}
  if [[ ${dev##*/} == mmcblk* ]]; then return 0; fi
  [[ $(lsblk -nso NAME "$dev" 2>/dev/null || true) == *mmcblk* ]]
}
# source_rotational device -> 1 for a spinning disk, 0 for an SSD, nothing when unknown. Shown, never decides.
source_rotational() { { lsblk -nso ROTA "${1%%\[*}" 2>/dev/null || true; } | awk '{v = $1} END {print v}'; }
# Filesystems a rolling window of video does not belong on: the network, FUSE, and memory dressed as a disk.
buffer_bad_fs() {
  case $1 in
    nfs*|cifs|smb*|fuse*|9p|ceph|glusterfs|lustre|afs|ncpfs|davfs*|virtiofs|vboxsf|tmpfs|ramfs) return 0 ;;
    *) return 1 ;;
  esac
}

# write_probe dir -> MB/s the folder's disk takes: $BUFFER_PROBE_MB MiB written and synced to the disk, twice, the
# worse result. The data is one random block repeated, so a disk that compresses cannot flatter itself. It runs at
# low I/O and CPU priority. Nothing when it could not run.
# The buffer's folder belongs to the container's user, and this runs as root: it never writes to a name that user
# could have put there. It writes in a folder of its own that only root can enter, with a random name, beside the
# buffer's folder (the same filesystem), to a file made there with a random name, and never through a link. Only
# where the buffer's folder is a mount of its own does that folder go inside it. What an earlier test left behind
# (one that was killed) is deleted first, and this one's files are gone when it ends, however it ends.
write_probe() (
  local dir=$1 parent probe block file i start end ms rate worst="" pre=()
  parent=$(dirname -- "$dir")
  if [[ $(stat -c %d -- "$dir" 2>/dev/null) != "$(stat -c %d -- "$parent" 2>/dev/null)" ]]; then parent=$dir; fi
  rm -rf -- "$parent"/.buffer-probe.* 2>/dev/null || true
  probe=$(mktemp -d "$parent/.buffer-probe.XXXXXXXXXX") || exit 1
  trap 'rm -rf -- "$probe"' EXIT
  block=$(mktemp "$probe/block.XXXXXXXXXX") || exit 1
  head -c 1048576 /dev/urandom >"$block" || exit 1
  if command -v ionice >/dev/null; then pre+=(ionice -c2 -n7); fi
  if command -v nice >/dev/null; then pre+=(nice -n 19); fi
  for _ in 1 2; do
    file=$(mktemp "$probe/data.XXXXXXXXXX") || exit 1
    start=$(date +%s%N)
    for ((i = 0; i < BUFFER_PROBE_MB; i++)); do cat "$block"; done |
      "${pre[@]}" dd of="$file" bs=1M iflag=fullblock oflag=nofollow conv=fdatasync status=none 2>/dev/null || exit 1
    end=$(date +%s%N)
    ms=$(((end - start) / 1000000))
    if ((ms < 1)); then ms=1; fi
    # MiB written, as MB (1000 x 1000 bytes) a second.
    rate=$((BUFFER_PROBE_MB * 1048576 / (ms * 1000)))
    if [[ -z $worst ]] || ((rate < worst)); then worst=$rate; fi
    rm -f -- "$file"
  done
  printf '%s' "$worst"
)

# buffer_check probe fresh: reads this server and sets, for each mode, the largest budget it may have: BUF_DISK_MB
# and BUF_RAM_MB in MiB, 0 when the mode is refused, with the reason in BUF_DISK_WHY / BUF_RAM_WHY; the facts to
# show are in BUF_FACTS. A mode that cannot hold one minute of one share at the bitrate cap is refused.
#   probe 1: run the write test (never during a call); 0: the cheap checks only (the nightly run)
#   fresh 1: nothing runs here yet, so memory is counted from the total less 1 GiB for the server's own parts;
#         0: from what is available now, plus what a buffer in memory already holds
# Disk: at most half of the free space above a reserve of 2 GiB, the part of the chat files' and the client mirror's
# budgets that is not filled yet, and room for the next copy of the data. Not on an SD card or eMMC, a network or
# FUSE filesystem, a disk slower than $BUFFER_MIN_MBS MB/s, or with under 512 MiB of memory.
# Memory: at most a quarter of the memory counted on, leaving 512 MiB. Not in an OpenVZ or LXC container, and not
# where the kernel's memory controller is off while swap is on (the limit would not hold).
# BUF_RAM_HOLD_MB is the service's own rule for a buffer in memory, which is looser than the quarter a new one is
# sized by: it uses its whole budget while 512 MiB of memory stay available beside it. The nightly check asks that,
# so a buffer sized here is not reported the first night.
buffer_check() {
  local probe=$1 fresh=$2 dir="$DS_DIR/$BUFFER_DIR_NAME" kbps=${BUFFER_KBPS:-$DISTORTION_BUFFER_KBPS}
  local fs src virt cpus total avail swap limit free reserve blobs mirror snaps room need rota cg swap_text
  BUF_FACTS=() BUF_DISK_MB=0 BUF_DISK_WHY="" BUF_RAM_MB=0 BUF_RAM_WHY="" BUF_RAM_HOLD_MB=0 BUF_HINT="" BUF_PROBE=""
  if ! [[ $kbps =~ ^[1-9][0-9]{2,4}$ ]] || ((kbps < 500 || kbps > 40000)); then kbps=20000; fi
  need=$(buffer_mb_for 1 "$kbps" 60)

  fs=$(dir_fs "$dir"); src=$(dir_source "$dir"); virt=$(virt_kind); cpus=$(cpu_count)
  total=$(mem_kb MemTotal); avail=$(mem_kb MemAvailable); swap=$(mem_kb SwapTotal); limit=$(cgroup_mem_max)
  if [[ -n $limit ]] && ((limit < total)); then total=$limit; fi
  free=$(dir_free_kb "$dir")
  # What the buffer holds right now is its own room: on disk, or in memory (which is then not available).
  if [[ $fresh == 1 ]]; then avail=$((total - 1048576))
  elif comp_wanted buffer && [[ $DISTORTION_BUFFER == ram ]]; then avail=$((avail + $(buffer_held_kb))); fi
  if ((avail < 0)); then avail=0; fi
  if comp_wanted buffer && [[ $DISTORTION_BUFFER == disk ]]; then free=$((free + $(used_kb "$dir"))); fi
  blobs=$(used_kb "$DS_DIR/data/gateway/chatblobs"); mirror=$(used_kb "$DS_DIR/data/p2p")
  snaps=$(used_kb "${SNAP_DIRS[@]/#/$DS_DIR/}")
  # 2 GiB for the system, and what take_snapshot asks for the next copy of the data.
  reserve=$((2097152 + snaps * 12 / 10 + 524288))
  if ((blobs < BUFFER_BLOB_KB)); then reserve=$((reserve + BUFFER_BLOB_KB - blobs)); fi
  if ((mirror < BUFFER_MIRROR_KB)); then reserve=$((reserve + BUFFER_MIRROR_KB - mirror)); fi

  rota=$(source_rotational "$src")
  case $rota in 1) rota=", a spinning disk" ;; 0) rota=", an SSD" ;; *) rota="" ;; esac
  if cgroup_v2; then
    if memory_controller; then cg="cgroup v2"; else cg="cgroup v2 with the memory controller off"; fi
  else cg="cgroup v1"; fi
  if ((swap > 0)); then swap_text="$(mb_text $((swap / 1024))) of swap"; else swap_text="no swap"; fi
  BUF_FACTS+=("Folder      $dir (${fs:-unknown} on ${src:-an unknown device}$rota)")
  BUF_FACTS+=("Free disk   $(mb_text $((free / 1024))) free; $(mb_text $((reserve / 1024))) of that is kept for chat files, the client mirror, backups and the system")
  BUF_FACTS+=("Memory      $(mb_text $((total / 1024))), of which $(mb_text $((avail / 1024))) can be counted on; $swap_text")
  BUF_FACTS+=("System      $cpus CPU cores, virtualisation: ${virt:-unknown}, $cg")

  if ! cgroup_v2; then
    BUF_DISK_WHY="This system runs cgroup v1; Docker needs cgroup v2 to bound the buffer's memory."
    BUF_RAM_WHY=$BUF_DISK_WHY
    return 0
  fi

  room=$(((free - reserve) / 2048))
  if source_is_mmc "$src"; then
    BUF_DISK_WHY="${src:-The disk} is an SD card or eMMC: writing video to it all day wears it out."
  elif buffer_bad_fs "$fs"; then
    BUF_DISK_WHY="The folder is on $fs, which is a network, FUSE or memory filesystem."
  elif ((avail < 524288)); then
    BUF_DISK_WHY="Only $(mb_text $((avail / 1024))) of memory can be counted on; 512 MiB are needed."
  elif ((room < need)); then
    if ((room < 0)); then room=0; fi
    BUF_DISK_WHY="Half of the free disk above what is kept is $(mb_text "$room"); one minute of one share at $kbps kbit/s takes $(mb_text "$need")."
    BUF_HINT="Counted for shares of up to $kbps kbit/s. A lower cap needs less room: BUFFER_KBPS=8000, for example."
  elif [[ $probe != 1 ]]; then
    BUF_DISK_MB=$room
  elif ((free < (BUFFER_PROBE_MB + 1024) * 1024)); then
    BUF_DISK_WHY="There is too little free disk to test how fast it writes."
  elif livekit_busy; then
    BUF_DISK_WHY="A call is live, and the disk's write test does not run during a call. Try again later."
  else
    say "  Testing how fast the disk takes writes (2 x $BUFFER_PROBE_MB MiB; a few seconds) …"
    BUF_PROBE=$(write_probe "$dir") || BUF_PROBE=""
    if [[ -z $BUF_PROBE ]]; then
      BUF_DISK_WHY="The write test could not run beside $dir."
    elif ((BUF_PROBE < BUFFER_MIN_MBS)); then
      BUF_FACTS+=("Write test  $BUF_PROBE MB/s")
      BUF_DISK_WHY="The disk took $BUF_PROBE MB/s in the write test; $BUFFER_MIN_MBS MB/s are needed."
    else
      BUF_FACTS+=("Write test  $BUF_PROBE MB/s")
      BUF_DISK_MB=$room
    fi
  fi

  room=$((avail / 4))
  if ((avail - room < 524288)); then room=$((avail - 524288)); fi
  room=$((room / 1024))
  if [[ $virt == openvz || $virt == lxc* ]]; then
    BUF_RAM_WHY="This is a container ($virt): its memory is counted by the host, so a buffer in memory cannot be bounded here."
  elif ! memory_controller && ((swap > 0)); then
    BUF_RAM_WHY="The kernel's memory controller is off and swap is on: the buffer's memory limit would not hold."
    BUF_HINT="On a Raspberry Pi: add cgroup_enable=memory cgroup_memory=1 to /boot/firmware/cmdline.txt and reboot."
  else
    BUF_RAM_HOLD_MB=$(((avail - 524288) / 1024))
    if ((BUF_RAM_HOLD_MB < 0)); then BUF_RAM_HOLD_MB=0; fi
    if ((room < need)); then
      if ((room < 0)); then room=0; fi
      BUF_RAM_WHY="A quarter of the memory that can be counted on, leaving 512 MiB, is $(mb_text "$room"); one minute of one share at $kbps kbit/s takes $(mb_text "$need")."
    else
      BUF_RAM_MB=$room
    fi
  fi
}

# buffer_no strict message: a wish that cannot be met. `distortion buffer on` stops; the installer goes on without.
buffer_no() {
  if [[ $1 == 1 ]]; then die "$2"; fi
  warn "$2 Buffered streaming stays off; 'sudo distortion buffer on' asks again."
}

buffer_intro() {
  say "  People can share their screen as ${B}Buffered${R}: viewers see it about 10 seconds late, it does not freeze"
  say "  on a poor connection, and they can pause and go back a few minutes. Voice is not delayed."
  say "  For that this server keeps the last minutes of each such share (on disk or in memory), and deletes them"
  say "  when the share ends. Whoever runs the server can read them while they are there."
  say ""
}

# buffer_costs mode MiB streams kbps: what the choice gives and takes, in the operator's units.
buffer_costs() {
  local mode=$1 mb=$2 streams=$3 kbps=$4 day name=""
  # kbit/s x 125 bytes x 86400 s = kbps x 10.8 MB a day; an hour is kbps x 0.45 MB.
  day=$((streams * kbps * 108 / 1000))
  say "  ${B}What you get, and what it takes${R}"
  say "    $(buffer_gives "$mode" "$mb" "$streams" "$kbps")"
  if [[ $mode == disk ]]; then
    say "    Disk       set aside in $DS_DIR/$BUFFER_DIR_NAME; the service itself takes up to 256 MiB of memory"
    say "    Writing    up to $(tenths "$day") GB a day when shares run all 24 hours at the cap; $(tenths $((day / 6))) GB at 4 hours a day"
  else
    say "    Memory     taken from everything else while shares run; nothing is written to disk"
  fi
  say "    Traffic    each viewer downloads up to $(tenths $((kbps * 45 / 10000))) GB per hour at $(tenths $((kbps / 100))) Mbit/s"
  [[ -n $PROVIDER ]] || detect_provider
  case $PROVIDER in
    aws) name="AWS" ;;
    gcp) name="Google Cloud" ;;
    azure) name="Azure" ;;
    oracle) name="Oracle Cloud" ;;
  esac
  if [[ -n $name ]]; then
    warn "This server is at $name, where outgoing traffic is billed by the GB: every viewer's download is on your bill."
  fi
  say "    Viewers    at most $(buffer_viewers) of one share (4 per CPU core, 12 at most)"
  say "    Delay      viewers see a buffered share about 10 seconds late; the app says so to the person sharing"
}

# buffer_plan mode streams kbps: sizes the buffer for that many shares at once in what buffer_check left that mode.
# 0 with BUF_MODE, BUF_STREAMS, BUF_KBPS and BUF_MB set: the size is the longest of 10, 5, 2 and 1 minutes back that
# fits. When that many shares do not get one minute each, it takes the most that do and BUF_WHY says so. 1 with
# BUF_WHY, and nothing else changed, when a number is not valid or not even one share fits.
buffer_plan() {
  local mode=$1 streams=$2 kbps=$3 max=$BUF_DISK_MB where=disk fit
  if [[ $mode == ram ]]; then max=$BUF_RAM_MB where=memory; fi
  BUF_WHY=""
  if ! [[ $streams =~ ^[1-9][0-9]?$ ]] || ((streams > 64)); then
    BUF_WHY="Shares at once is a number from 1 to 64, not '$streams'."; return 1
  fi
  if ! [[ $kbps =~ ^[1-9][0-9]{2,4}$ ]] || ((kbps < 500 || kbps > 40000)); then
    BUF_WHY="The bitrate is a number from 500 to 40000, not '$kbps'."; return 1
  fi
  fit=$(buffer_fit "$max" "$kbps")
  if ((fit == 0)); then
    BUF_WHY="One minute of one share at $kbps kbit/s takes $(mb_text "$(buffer_mb_for 1 "$kbps" 60)"); this server has $(mb_text "$max") of $where for the buffer."
    return 1
  fi
  if ((streams > fit)); then
    BUF_WHY="One minute of each of $streams shares at $kbps kbit/s takes $(mb_text "$(buffer_mb_for "$streams" "$kbps" 60)"); this server has $(mb_text "$max") of $where for the buffer, which holds $fit at once."
    streams=$fit
  fi
  BUF_MODE=$mode BUF_STREAMS=$streams BUF_KBPS=$kbps BUF_MB=$(buffer_size "$max" "$streams" "$kbps")
}

# buffer_given MiB mode streams kbps: the size given outright (BUFFER_MB) for that choice. 0 with BUF_MB set to it,
# lowered to what ten minutes take (the service never uses more), with BUF_NOTE saying so. 1 with BUF_WHY when the
# server does not have that much, or it holds less than one minute of each share.
buffer_given() {
  local given=$1 max=$BUF_DISK_MB top
  if [[ $2 == ram ]]; then max=$BUF_RAM_MB; fi
  BUF_NOTE=""
  top=$(buffer_mb_for "$3" "$4" 600)
  if ((given > top)); then
    BUF_NOTE="BUFFER_MB=$given is more than the 10 minutes back viewers can go at most; the buffer gets $(mb_text "$top")."
    given=$top
  fi
  if ((given > max)); then BUF_WHY="BUFFER_MB=$1 is more than this server has for it ($(mb_text "$max"))."; return 1; fi
  if (($(buffer_window_for "$given" "$3" "$4") < 60)); then
    BUF_WHY="BUFFER_MB=$1 holds less than one minute of $3 shares at $4 kbit/s."; return 1
  fi
  BUF_MB=$given
}

# buffer_prompt strict -> 0 with BUF_MODE, BUF_MB, BUF_STREAMS and BUF_KBPS chosen; 1 when it stays off.
# Shows what buffer_check found and what is offered: two shares at once (fewer where two do not get a minute each),
# with how far back viewers of each can go and the disk or memory that takes. Then it asks: on or not (the installer;
# the default is yes), where, how many shares at once, the bitrate cap. How far back follows from the answers and is
# shown before the last question. Every question has a default and an environment variable (BUFFER, BUFFER_STREAMS,
# BUFFER_KBPS; BUFFER_MB gives the size outright).
#   strict 1 (`distortion buffer on`): an answer that does not fit stops the command
#   strict 0 (the installer): it warns and the install goes on without the feature
buffer_prompt() {
  local strict=$1 want=${BUFFER:-} unattended=0 line mode=disk streams kbps given=${BUFFER_MB:-} noted=""
  if [[ $ASSUME_YES == 1 || $HAVE_TTY == 0 ]]; then unattended=1; fi
  case $want in
    ""|disk|ram) ;;
    off) return 1 ;;
    *) buffer_no "$strict" "BUFFER is off, disk or ram; '$want' is none of them."; return 1 ;;
  esac
  if [[ -n $given ]] && ! [[ $given =~ ^[1-9][0-9]{0,8}$ ]]; then
    buffer_no "$strict" "BUFFER_MB is a number of MiB, not '$given'."; return 1
  fi

  say "  ${B}This server${R}"
  for line in "${BUF_FACTS[@]}"; do say "    $line"; done
  if ((BUF_DISK_MB > 0)); then ok "On disk: yes, up to $(mb_text "$BUF_DISK_MB")"; else warn "On disk: no. $BUF_DISK_WHY"; fi
  if ((BUF_RAM_MB > 0)); then ok "In memory: yes, up to $(mb_text "$BUF_RAM_MB")"; else warn "In memory: no. $BUF_RAM_WHY"; fi
  if [[ -n $BUF_HINT ]]; then say "    $BUF_HINT"; fi
  if ((BUF_DISK_MB == 0 && BUF_RAM_MB == 0)); then
    buffer_no "$strict" "This server does not support buffered streaming."
    return 1
  fi
  if [[ $want == disk ]] && ((BUF_DISK_MB == 0)); then buffer_no "$strict" "BUFFER=disk does not fit this server."; return 1; fi
  if [[ $want == ram ]] && ((BUF_RAM_MB == 0)); then buffer_no "$strict" "BUFFER=ram does not fit this server."; return 1; fi

  # What is offered: on disk where the disk passed (or where it was before), for two shares at once or the number
  # given. A number given outright that does not fit is a wish that cannot be met; the default is only lowered.
  if ((BUF_DISK_MB == 0)) || { [[ ${want:-$DISTORTION_BUFFER} == ram ]] && ((BUF_RAM_MB > 0)); }; then mode=ram; fi
  # The numbers of the last time are the defaults; where .env does not hold valid ones, 2 shares and 20 Mbit/s.
  streams=$DISTORTION_BUFFER_STREAMS kbps=$DISTORTION_BUFFER_KBPS
  if ! [[ $streams =~ ^[1-9][0-9]?$ ]] || ((streams > 64)); then streams=2; fi
  if ! [[ $kbps =~ ^[1-9][0-9]{2,4}$ ]] || ((kbps < 500 || kbps > 40000)); then kbps=20000; fi
  streams=${BUFFER_STREAMS:-$streams} kbps=${BUFFER_KBPS:-$kbps}
  if ! buffer_plan "$mode" "$streams" "$kbps"; then buffer_no "$strict" "$BUF_WHY"; return 1; fi
  if [[ -n $BUF_WHY && -n ${BUFFER_STREAMS:-} ]]; then buffer_no "$strict" "BUFFER_STREAMS=$streams does not fit. $BUF_WHY"; return 1; fi
  say "  ${B}Offered${R}"
  if [[ -n $BUF_WHY ]]; then warn "$BUF_WHY"; fi
  # With the size given outright where it fits what is offered; it is checked for good after the questions.
  if [[ -n $given ]] && buffer_given "$given" "$BUF_MODE" "$BUF_STREAMS" "$BUF_KBPS" && [[ -n $BUF_NOTE ]]; then
    noted=$BUF_NOTE
    say "    $BUF_NOTE"
  fi
  say "    $(buffer_gives "$BUF_MODE" "$BUF_MB" "$BUF_STREAMS" "$BUF_KBPS")"
  if [[ $strict == 0 ]]; then confirm "Turn buffered streaming on?" y || return 1; fi

  if ((BUF_DISK_MB > 0 && BUF_RAM_MB > 0)); then
    if [[ $mode == disk ]]; then line=1; else line=2; fi
    choose "Where should the buffer live?" "$line" \
      "On disk (recommended: memory stays free for calls)" \
      "In memory (nothing is written to disk; the memory is taken from everything else)"
    if [[ $REPLY == 1 ]]; then line=disk; else line=ram; fi
    if [[ $line != "$mode" ]]; then
      # The other place has its own room: the number offered is counted again for it.
      mode=$line
      if buffer_plan "$mode" "$streams" "$kbps" && [[ -n $BUF_WHY ]]; then warn "$BUF_WHY"; fi
    fi
  fi
  streams=$BUF_STREAMS
  while :; do
    ask "Buffered shares at once (they divide the buffer between them)" "$streams"; streams=$REPLY
    ask "Highest bitrate of one share, in kbit/s (500 to 40000)" "$kbps"; kbps=$REPLY
    if buffer_plan "$mode" "$streams" "$kbps" && [[ -z $BUF_WHY ]]; then break; fi
    if [[ $unattended == 1 ]]; then buffer_no "$strict" "$BUF_WHY"; return 1; fi
    # Asked again, starting from the last numbers that fit.
    warn "$BUF_WHY"
    streams=$BUF_STREAMS kbps=$BUF_KBPS
  done

  if [[ -n $given ]]; then
    # The size given outright: how far back follows from it.
    if ! buffer_given "$given" "$BUF_MODE" "$BUF_STREAMS" "$BUF_KBPS"; then buffer_no "$strict" "$BUF_WHY"; return 1; fi
    if [[ -n $BUF_NOTE && $BUF_NOTE != "$noted" ]]; then say "  $BUF_NOTE"; fi
  fi

  buffer_costs "$BUF_MODE" "$BUF_MB" "$BUF_STREAMS" "$BUF_KBPS"
  confirm "Use these settings?" y || return 1
}

buffer_save() {
  set_env_key DISTORTION_BUFFER_MB "$BUF_MB"
  set_env_key DISTORTION_BUFFER_STREAMS "$BUF_STREAMS"
  set_env_key DISTORTION_BUFFER_KBPS "$BUF_KBPS"
  set_env_key DISTORTION_BUFFER "$BUF_MODE"
}

# buffer_offer live: the installer's step, after prepare_dirs made the folder the checks read. The image is
# looked up first: while it cannot be fetched nothing is offered, in one line. A server that passes the checks is
# offered the feature with yes as the default; unattended (--yes) that default is taken, BUFFER=off declines it. An
# install that is picked up again keeps what was chosen. Nothing in here stops the install.
#   live 0 (a new server): the choice is written, and the buffer starts with everything else
#   live 1 (the installer run again on a server that has it off): the buffer is started here, as `buffer on` does
buffer_offer() {
  local live=${1:-0} pin
  step "Buffered streaming (optional)"
  if comp_wanted buffer; then ok "Chosen before: $(buffer_summary)"; return 0; fi
  if [[ ${BUFFER:-} == off ]]; then
    say "  Off. 'sudo distortion buffer on' checks this server and turns it on later."
    return 0
  fi
  if ! pin=$(buffer_pin); then
    say "  This server's installer cannot fetch the buffer yet ($(comp_ref buffer)), so buffered streaming stays off; 'sudo distortion buffer on' turns it on later."
    return 0
  fi
  if quarantined "$pin"; then
    say "  The newest buffer image did not start on this server before, so buffered streaming stays off until a newer one is published."
    return 0
  fi
  buffer_intro
  buffer_check 1 $((1 - live))
  buffer_prompt 0 || return 0
  if [[ $live == 1 ]]; then
    buffer_start "$pin" || warn "$BUF_WHY 'sudo distortion buffer on' tries again."
    return 0
  fi
  buffer_save
  ok "Buffered streaming: $(buffer_summary)"
}

# The buffer's part of compose.yml. It is under the profile `buffer`, which dc turns on only when the image is
# pinned; it has no port on the host and no way out: its network is internal and shared with the gateway alone.
buffer_service_yaml() {
  local mb=$DISTORTION_BUFFER_MB store limit min_free
  if [[ $DISTORTION_BUFFER == ram ]]; then
    # The window lives in a memory disk of exactly the budget; the limit adds the service's own 128 MiB.
    store="    tmpfs:
      - /data:size=${mb}m,uid=10001,gid=10001,mode=0700"
    limit=$((mb + 128))
    min_free=536870912
  else
    store="    volumes:
      - $DS_DIR/$BUFFER_DIR_NAME:/data"
    limit=256
    min_free=1073741824
  fi
  cat <<EOF

  # Buffered streaming: the last minutes of each buffered share, wiped when it ends and at every start. It holds no
  # secret, reads no media and keeps nothing; the gateway alone talks to it.
  buffer:
    image: \${PIN_BUFFER:-none}
    profiles: [buffer]
    container_name: distortion-buffer
    restart: unless-stopped
    environment:
      Buffer__Listen: 0.0.0.0:8097
      Buffer__Dir: /data
      Buffer__Mode: $DISTORTION_BUFFER
      Buffer__Bytes: "$((mb * 1048576))"
      Buffer__MaxStreams: "$DISTORTION_BUFFER_STREAMS"
      Buffer__MaxKbps: "$DISTORTION_BUFFER_KBPS"
      Buffer__MaxViewersPerShare: "$(buffer_viewers)"
      Buffer__MinFreeBytes: "$min_free"
$store
    read_only: true
    cap_drop: [ALL]
    security_opt: [no-new-privileges:true]
    healthcheck:
      test: [CMD, /usr/local/bin/distortion-buffer, healthcheck]
      interval: 15s
      timeout: 3s
      retries: 3
      start_period: 10s
    # Calls come first: a thirty-second of LiveKit's CPU weight, and memory that cannot grow past its limit.
    cpu_shares: 256
    mem_limit: ${limit}m
    memswap_limit: ${limit}m
    pids_limit: 64
    logging: *logging
    networks: [buffer]
EOF
}

# buffer_wait seconds -> 0 once the buffer's own health check passes
buffer_wait() {
  local t
  for ((t = 0; t < $1; t += 5)); do
    if container_ok distortion-buffer; then return 0; fi
    sleep 5
  done
  return 1
}

# buffer_status_json -> the service's /internal/status. It has no port on the host, so the request is made inside
# its own container, with the shell the image has.
buffer_status_json() {
  timeout 10 docker exec distortion-buffer bash -c \
    'exec 3<>/dev/tcp/127.0.0.1/8097 && printf "GET /internal/status HTTP/1.0\r\nHost: buffer\r\n\r\n" >&3 && cat <&3' 2>/dev/null |
    tr -d '\r' | tail -n 1
}
json_text() { { grep -o "\"$1\":\"[^\"]*\"" || true; } | awk -F'"' 'NR == 1 {print $4}'; }
json_number() { { grep -o "\"$1\":[0-9][0-9]*" || true; } | awk -F: 'NR == 1 {print $2}'; }

# buffer_state -> one line: "ok, …" when it takes shares, else what is wrong
buffer_state() {
  local json state window
  if [[ -z $(comp_pin buffer) ]]; then printf 'off for now: its image is not here yet (distortion update gets it)'; return; fi
  if [[ $(docker inspect -f '{{.State.Status}}' distortion-buffer 2>/dev/null) != running ]]; then
    printf 'not running (docker logs distortion-buffer)'; return
  fi
  json=$(buffer_status_json) || json=""
  state=$(json_text state <<<"$json")
  case $state in
    ok)
      window=$(json_number windowSeconds <<<"$json")
      printf 'ok, a share started now gets %s' "$(window_text "${window:-0}")" ;;
    refusing) printf 'refusing new shares: %s' "$(json_text reason <<<"$json")" ;;
    *) printf 'running, but its status did not answer' ;;
  esac
}

buffer_show() {
  step "Buffered streaming"
  if ! comp_wanted buffer; then
    if [[ $DISTORTION_BUFFER == disk || $DISTORTION_BUFFER == ram ]]; then
      warn "Off: the DISTORTION_BUFFER_ values in $DS_DIR/.env are not valid."
    fi
    say "  Off. 'sudo distortion buffer on' checks this server and turns it on."
    return 0
  fi
  local state json used where="on disk, in $DS_DIR/$BUFFER_DIR_NAME"
  if [[ $DISTORTION_BUFFER == ram ]]; then where="in memory"; fi
  say "  Mode      $where"
  say "  Budget    $(mb_text "$DISTORTION_BUFFER_MB")"
  say "  Shares    $DISTORTION_BUFFER_STREAMS at once, up to $DISTORTION_BUFFER_KBPS kbit/s each, at most $(buffer_viewers) viewers of one"
  say "  Window    $(window_text "$(buffer_window_for "$DISTORTION_BUFFER_MB" "$DISTORTION_BUFFER_STREAMS" "$DISTORTION_BUFFER_KBPS")") back; viewers are about 10 seconds behind"
  state=$(buffer_state)
  if [[ $state == ok* ]]; then
    ok "The service: $state"
    json=$(buffer_status_json) || json=""
    used=$(json_number usedBytes <<<"$json")
    say "  In use    $(mb_text $((${used:-0} / 1048576)))"
  else
    warn "The service: $state"
  fi
  if [[ $DISTORTION_TLS == external ]]; then
    say ""
    say "  ${B}Your reverse proxy must accept request bodies of 16 MiB on $GATEWAY_DOMAIN${R} (the pieces of a share are"
    say "  uploaded through it). nginx: client_max_body_size 16m; Caddy and Traefik have no limit unless you set one."
    say "  With a smaller limit buffered shares start and then show gaps."
  fi
}

# buffer_tidy: what a buffer on disk left behind is deleted once nothing is kept there any more: the buffer is off,
# or in memory. (The service empties its folder only when it starts on it.)
buffer_tidy() {
  local dir="$DS_DIR/$BUFFER_DIR_NAME"
  if comp_wanted buffer && [[ $DISTORTION_BUFFER == disk ]]; then return 0; fi
  [[ -d $dir ]] || return 0
  find "$dir" -mindepth 1 -delete 2>/dev/null || true
}

# buffer_remove: the container, what it held, the setting and the pin; then the gateway without the buffer.
buffer_remove() {
  local c
  # shellcheck disable=SC2034 # read through write_pins' name reference
  local -A pins=()
  docker rm -f distortion-buffer >/dev/null 2>&1 || true
  rm -rf -- "${DS_DIR:?}/$BUFFER_DIR_NAME"
  set_env_key DISTORTION_BUFFER off
  for c in "${COMPONENTS[@]}"; do pins[$c]=$(comp_pin "$c"); done
  pins[buffer]=""
  write_pins pins
  load_pins
  render_all
  prepare_dirs
  required_up --remove-orphans >/dev/null 2>&1 || true
  docker network rm distortion_buffer >/dev/null 2>&1 || true
}

# buffer_start pin: turns the buffer on with what buffer_prompt chose, on a server that runs. The image first: the
# setting is written only once the buffer can really run. 0 when it is on. 1, with the reason in BUF_WHY, when the
# image could not be downloaded (nothing was changed) or the buffer did not start (it is removed again): the server
# runs as before either way.
buffer_start() {
  local pin=$1 c
  # shellcheck disable=SC2034 # read through write_pins' name reference
  local -A pins=()
  step "Downloading"
  if ! pull "$pin"; then BUF_WHY="Could not download $pin. Nothing was changed."; return 1; fi
  ok "buffer"
  for c in "${COMPONENTS[@]}"; do pins[$c]=$(comp_pin "$c"); done
  pins[buffer]=$pin
  write_pins pins
  load_pins
  buffer_save
  render_all
  step "Starting"
  # The gateway first (it is pointed at the buffer), then the buffer on its own: nothing it does stops the gateway.
  required_up --remove-orphans >/dev/null 2>&1 || true
  if ! optional_up || ! buffer_wait 60; then
    say "  The buffer's last lines:"
    docker logs --tail 20 distortion-buffer 2>&1 | sed 's/^/    /' >&2 || true
    buffer_remove
    history_log "buffered streaming: the buffer did not start; turned off again"
    BUF_WHY="The buffer did not start, so buffered streaming is off again. The server runs as before."
    return 1
  fi
  buffer_tidy
  wait_healthy 120 || warn "Not every service is healthy yet: $(unhealthy_list)"
  ok "Buffered streaming is on: $(buffer_summary)"
  history_log "buffered streaming on: $(buffer_summary)"
  if [[ $DISTORTION_TLS == external ]]; then
    warn "Your reverse proxy must accept request bodies of 16 MiB on $GATEWAY_DOMAIN (nginx: client_max_body_size 16m)."
  fi
  say "  People are offered Buffered in the app once they sign in again or restart it."
}

buffer_on() {
  lock_or_die
  step "Buffered streaming"
  if [[ $NOW == 0 ]] && livekit_busy; then
    die "A call is live. Turning buffered streaming on restarts the gateway, and the disk's write test never runs during a call: try again when it has ended. 'distortion buffer on --now' goes on anyway, but can then only offer memory mode."
  fi
  # The image is looked up before anything is tested or asked.
  local pin
  pin=$(buffer_pin) || die "This server's installer cannot fetch the buffer yet ($(comp_ref buffer)). Nothing was changed."
  if quarantined "$pin"; then
    die "The newest buffer image did not start on this server after an update; wait for a newer one. Nothing was changed."
  fi
  prepare_dirs
  buffer_intro
  buffer_check 1 0
  if ! buffer_prompt 1; then say "  Nothing was changed."; return 0; fi
  buffer_start "$pin" || die "$BUF_WHY"
}

buffer_off() {
  lock_or_die
  step "Buffered streaming"
  if ! comp_wanted buffer && ! docker inspect distortion-buffer >/dev/null 2>&1; then ok "Already off"; return 0; fi
  if comp_enabled buffer && [[ $NOW == 0 ]] && livekit_busy; then
    die "A call is live. Turning buffered streaming off restarts the gateway; 'distortion buffer off --now' does it anyway."
  fi
  buffer_remove
  wait_healthy 120 || warn "Not every service is healthy yet: $(unhealthy_list)"
  ok "Buffered streaming is off; the buffer and what it held are removed"
  history_log "buffered streaming off"
}

cmd_buffer() { # on|off|status
  require_installed
  case ${1:-status} in
    on) buffer_on ;;
    off) buffer_off ;;
    status) buffer_show ;;
    *) die "Usage: distortion buffer on | off | status" ;;
  esac
}

# buffer_nightly: the nightly run cannot ask. It repeats the cheap checks (no write test) and writes one line in the
# history when the budget that was chosen no longer fits this server, once, until it fits again: on disk when it is
# more than a new buffer would get, in memory when the service can no longer use all of it. It never changes the
# setting: the service itself lowers what it uses and refuses new shares when the room is gone.
buffer_nightly() {
  comp_wanted buffer || return 0
  local max why mark="$DS_DIR/state/buffer-does-not-fit"
  buffer_check 0 0
  # On disk: the room a new buffer would get. In memory: the service's own rule (see buffer_check).
  if [[ $DISTORTION_BUFFER == disk ]]; then max=$BUF_DISK_MB why=$BUF_DISK_WHY
  else
    max=$BUF_RAM_HOLD_MB why=""
    if ((max == 0)); then why=$BUF_RAM_WHY; fi
  fi
  if ((DISTORTION_BUFFER_MB <= max)); then rm -f "$mark"; return 0; fi
  [[ ! -e $mark ]] || return 0
  : >"$mark"
  history_log "buffered streaming: the budget ($(mb_text "$DISTORTION_BUFFER_MB"), $DISTORTION_BUFFER) no longer fits this server (${why:-it has $(mb_text "$max") for it now}); 'distortion buffer on' chooses again"
}

# ================================================================ self install and the nightly timer

install_self() {
  local src=${BASH_SOURCE[0]:-} tmp
  if [[ -n $src && -f $src ]]; then
    if [[ $(readlink -f "$src") != "$DS_BIN" ]]; then install -m 0755 "$src" "$DS_BIN"; fi
  else
    # Run through curl|bash: the script is not on disk, so fetch the same file.
    tmp=$(mktemp)
    curl -fsSL "$SCRIPT_URL" -o "$tmp" || { rm -f "$tmp"; die "Could not download $SCRIPT_URL"; }
    bash -n "$tmp" || { rm -f "$tmp"; die "The downloaded script is damaged."; }
    install -m 0755 "$tmp" "$DS_BIN"
    rm -f "$tmp"
  fi
  ok "Command installed: distortion"
}

install_timer() {
  local cal="*-*-* $DISTORTION_UPDATE_TIME:00 $DISTORTION_UPDATE_TIMEZONE"
  if command -v systemd-analyze >/dev/null; then
    systemd-analyze calendar "$cal" >/dev/null 2>&1 || cal="*-*-* $DISTORTION_UPDATE_TIME:00"
  fi
  cat >/etc/systemd/system/distortion-nightly.service <<EOF
[Unit]
Description=Distortion nightly backup and update
Wants=network-online.target
After=network-online.target docker.service

[Service]
Type=oneshot
ExecStart=$DS_BIN nightly
TimeoutStartSec=4h
Nice=10
IOSchedulingClass=idle
EOF
  cat >/etc/systemd/system/distortion-nightly.timer <<EOF
[Unit]
Description=Distortion nightly backup and update

[Timer]
OnCalendar=$cal
RandomizedDelaySec=10min
Persistent=true

[Install]
WantedBy=timers.target
EOF
  if [[ $DISTORTION_IP_WATCH == on ]]; then
    cat >/etc/systemd/system/distortion-ipwatch.service <<EOF
[Unit]
Description=Distortion: follow a change of this server's public address
Wants=network-online.target
After=network-online.target docker.service

[Service]
Type=oneshot
ExecStart=$DS_BIN ipwatch
TimeoutStartSec=5min
EOF
    cat >/etc/systemd/system/distortion-ipwatch.timer <<EOF
[Unit]
Description=Distortion: check this server's public address

[Timer]
OnBootSec=2min
OnUnitActiveSec=10min

[Install]
WantedBy=timers.target
EOF
  else
    systemctl disable --now distortion-ipwatch.timer >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/distortion-ipwatch.service /etc/systemd/system/distortion-ipwatch.timer
  fi
  systemctl daemon-reload
  systemctl enable --now distortion-nightly.timer >/dev/null 2>&1
  ok "Nightly at $DISTORTION_UPDATE_TIME $DISTORTION_UPDATE_TIMEZONE (systemd timer distortion-nightly)"
  if [[ $DISTORTION_IP_WATCH == on ]]; then
    systemctl enable --now distortion-ipwatch.timer >/dev/null 2>&1
    ok "Public address checked every 10 minutes (systemd timer distortion-ipwatch)"
  fi
}

# ================================================================ commands: ipwatch, export-keys

# What LiveKit was last started with (it reads node_ip at start only).
livekit_ip_file() { printf '%s' "$DS_DIR/state/livekit-ip"; }
mark_livekit_ip() { printf '%s\n' "$NODE_PUBLIC_IP" >"$(livekit_ip_file)"; }

cmd_ipwatch() {
  require_installed
  lock_or_die
  local now running answer
  now=$(public_ip) || return 0
  if [[ $now != "$NODE_PUBLIC_IP" ]]; then
    history_log "public address changed: $NODE_PUBLIC_IP -> $now"
    if [[ -n $DISTORTION_DUCKDNS_NAME && -n $DISTORTION_DUCKDNS_TOKEN ]]; then
      answer=$(curl -fsS --max-time 10 "https://www.duckdns.org/update?domains=$DISTORTION_DUCKDNS_NAME&token=$DISTORTION_DUCKDNS_TOKEN&ip=$now" || true)
      if [[ $answer == OK ]]; then history_log "DuckDNS $DISTORTION_DUCKDNS_NAME.duckdns.org -> $now"
      else history_log "DuckDNS update failed (${answer:-no answer})"; fi
    fi
    set_env_key NODE_PUBLIC_IP "$now"
    if [[ -n $DISTORTION_CLOUDFLARE_TOKEN ]] && command -v python3 >/dev/null; then
      CLOUDFLARE_TOKEN=$DISTORTION_CLOUDFLARE_TOKEN
      if cloudflare_set_records 2>/dev/null; then history_log "Cloudflare records -> $now"
      else history_log "Cloudflare update failed"; fi
    fi
    render_livekit
  fi
  running=$(cat "$(livekit_ip_file)" 2>/dev/null || true)
  [[ $running != "$NODE_PUBLIC_IP" ]] || return 0
  # LiveKit announces its address to every caller: restart it on the new one, but never during a call.
  if livekit_busy; then history_log "LiveKit moves to $NODE_PUBLIC_IP after the current call"; return 0; fi
  docker restart distortion-livekit >/dev/null
  mark_livekit_ip
  history_log "LiveKit restarted on $NODE_PUBLIC_IP"
}

cmd_export_keys() {
  require_installed
  command -v openssl >/dev/null || die "openssl is needed: apt-get install -y openssl"
  step "Export the server's keys"
  say "  This makes one password-protected file with $DS_DIR/secrets/ (database key, sign-in keys, the server's"
  say "  identity) and your settings. Keep it away from this server: with it, a new server can take over"
  say "  this one's data and identity; without it, a lost server cannot be rebuilt."
  ask_secret "Password for the file (12 characters or more)" ""
  local pass=$REPLY out
  ((${#pass} >= 12)) || die "Use 12 characters or more."
  ask_secret "The same password again" ""
  [[ $REPLY == "$pass" ]] || die "The passwords differ."
  out="/root/distortion-keys-$GATEWAY_DOMAIN-$(date +%Y%m%d).tar.enc"
  umask 077
  # secrets/: the server's keys; data/keyholder: the key holder's account and channel keys; .env: the settings.
  tar -C "$DS_DIR" -cf - secrets data/keyholder .env |
    openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -salt -pass fd:4 -out "$out" 4<<<"$pass"
  chmod 600 "$out"
  ok "$out"
  say ""
  say "  Copy it to your computer, then delete it here:"
  say "    scp root@$NODE_PUBLIC_IP:$out ."
  say "    sudo rm $out"
  say "  To restore on a new server (before installing there):"
  say "    sudo mkdir -p $DS_DIR && openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -in FILE | sudo tar -x -C $DS_DIR"
}

# ================================================================ commands: update, nightly, rollback, backup

lock_or_die() {
  mkdir -p "$DS_DIR/state"
  exec 9>"$DS_DIR/state/lock"
  flock -n 9 || die "Another distortion command is running (an update or a backup). Try again later."
}

require_installed() {
  need_root
  installed || die "Distortion is not installed in $DS_DIR. Install it with: curl -fsSL $SCRIPT_URL | sudo bash"
  load_env
  load_pins
}

# do_update mode: manual|nightly|check -> 0 up to date or updated, 1 failed (rolled back)
do_update() {
  # changed: the parts every server runs; extra: the optional ones, which are handled on their own.
  local mode=$1 c target cur changed=() extra=() kept=() snap
  local -A next=() was=()
  for c in "${COMPONENTS[@]}"; do next[$c]=$(comp_pin "$c"); was[$c]=${next[$c]}; done

  step "Checking Docker Hub for new images"
  while IFS= read -r c; do
    if ! target=$(target_pin "$c"); then warn "$c: could not read $(comp_ref "$c")"; continue; fi
    cur=$(comp_pin "$c")
    if [[ $target == "$cur" ]]; then ok "$c: up to date"
    elif quarantined "$target"; then warn "$c: ${target##*@sha256:} failed here before; skipped until a newer image"
    else
      ok "$c: new image ${target##*:} (was ${cur##*:})"; next[$c]=$target
      if comp_optional "$c"; then extra+=("$c"); else changed+=("$c"); fi
    fi
  done < <(wanted_components)

  if ((${#changed[@]} + ${#extra[@]} == 0)); then say "  Nothing to update."; return 0; fi
  if [[ $mode == check ]]; then say "  Run 'distortion update' to install."; return 0; fi

  if [[ $NOW == 0 ]] && livekit_busy; then
    if [[ $mode == nightly ]]; then
      wait_idle 120 || { history_log "update postponed: a call was live for 2 hours"; warn "A call stayed live for 2 hours; trying tomorrow."; return 0; }
    else
      die "A call is live right now. Run 'distortion update --now' to update anyway (it drops the call)."
    fi
  fi

  step "Downloading"
  for c in "${changed[@]}"; do
    pull "${next[$c]}" || die "Could not download ${next[$c]}. Nothing was changed."
    ok "$c"
  done
  for c in "${extra[@]}"; do
    if pull "${next[$c]}"; then ok "$c"; kept+=("$c")
    else warn "$c: could not download ${next[$c]}; it stays as it is until the next update."; next[$c]=${was[$c]}; fi
  done
  extra=("${kept[@]}")

  if ((${#changed[@]} == 0)); then
    if ((${#extra[@]} == 0)); then say "  Nothing to update."; return 0; fi
    # Only an optional part changed. It holds nothing to copy, and nothing else gets a new image: compose restarts
    # that part alone (and the gateway, the first time, to point it at the part). The pins of the last full update
    # stay as they are for 'distortion rollback'.
    step "Updating"
    write_pins next
    load_pins
    render_all
    required_up --remove-orphans >/dev/null 2>&1 || true
    optional_up || true
    settle_optional was "${extra[@]}"
    wait_healthy 120 || warn "Not every service is healthy after the update: $(unhealthy_list)"
    docker image prune -f >/dev/null 2>&1 || true
    return 0
  fi

  step "Updating"
  stop_writers
  if ! snap=$(take_snapshot pre-update 3); then
    stack_up >/dev/null 2>&1 || true
    die "No copy of the data could be made, so nothing was changed. Free some disk space."
  fi
  ok "Data copied to $snap"
  cp -p "$DS_DIR/state/images.env" "$DS_DIR/state/images.prev.env"
  write_pins next
  load_pins
  render_all
  # The parts every server runs go first and are judged alone: an optional part keeps running as it is meanwhile, and
  # gets its turn only once they are healthy. Whatever it does then, they are not taken back or skipped for it.
  required_up --remove-orphans >/dev/null 2>&1 || true

  if wait_healthy 300; then
    ok "Updated: ${changed[*]}"
    history_log "updated ${changed[*]}: $(for c in "${changed[@]}"; do printf '%s ' "${next[$c]##*:}"; done)"
    optional_up || true
    if ((${#extra[@]} > 0)); then settle_optional was "${extra[@]}"; fi
    # One that kept its image and still cannot be started is dropped.
    stack_up --remove-orphans >/dev/null 2>&1 || true
    docker image prune -f >/dev/null 2>&1 || true
    return 0
  fi

  warn "The new version did not become healthy (${changed[*]}; not ready: $(unhealthy_list)). Going back."
  for c in "${changed[@]}"; do echo "${next[$c]}" >>"$DS_DIR/state/quarantine"; done
  history_log "update failed, rolled back: ${changed[*]}"
  # An optional part's new image was not tried on its own: going back, it counts as never installed.
  for c in "${extra[@]}"; do printf -v "PIN_$(comp_var "$c")" '%s' "${was[$c]}"; done
  roll_back "$snap"
  return 1
}

# settle_optional name-of-the-previous-pins component…: an optional part that just got a new image is checked on its
# own, for a minute. One that does not become healthy goes back to its previous image, or off when it had none, and
# that digest is skipped from then on. Nothing else is touched.
settle_optional() {
  local -n _so_was=$1
  shift
  local c t good failed=()
  # shellcheck disable=SC2034 # read through write_pins' name reference
  local -A pins=()
  for c in "$@"; do
    good=0
    for ((t = 0; t < 60; t += 5)); do
      if container_ok "distortion-$c"; then good=1; break; fi
      sleep 5
    done
    if [[ $good == 1 ]]; then
      ok "Updated: $c"
      history_log "updated $c: $(comp_pin "$c" | sed 's/.*://')"
      continue
    fi
    printf '%s\n' "$(comp_pin "$c")" >>"$DS_DIR/state/quarantine"
    if [[ -n ${_so_was[$c]:-} ]]; then
      warn "$c did not become healthy with its new image; it goes back to the previous one."
      history_log "update of $c failed: back on its previous image"
    else
      warn "$c did not become healthy; it stays off until a newer image is published."
      history_log "$c did not start: off until a newer image"
    fi
    failed+=("$c")
  done
  ((${#failed[@]} > 0)) || return 0
  for c in "${COMPONENTS[@]}"; do pins[$c]=$(comp_pin "$c"); done
  for c in "${failed[@]}"; do pins[$c]=${_so_was[$c]:-}; done
  write_pins pins
  load_pins
  render_all
  for c in "${failed[@]}"; do
    if [[ -z ${_so_was[$c]:-} ]]; then docker rm -f "distortion-$c" >/dev/null 2>&1 || true; fi
  done
  stack_up --remove-orphans >/dev/null 2>&1 || true
}

# keep_optional_pins name-of-the-pins-before: after the earlier pins came back. An optional part they do not name
# (it was turned on since) keeps the image it ran, unless that image failed here; without one it is off, and says so.
# The profile is never left on without a pin: comp_enabled reads the pin.
keep_optional_pins() {
  local -n _ko_before=$1
  local c rewrite=0
  # shellcheck disable=SC2034 # read through write_pins' name reference
  local -A pins=()
  for c in "${COMPONENTS[@]}"; do pins[$c]=$(comp_pin "$c"); done
  for c in "${OPTIONAL[@]}"; do
    if ! comp_wanted "$c" || [[ -n ${pins[$c]} ]]; then continue; fi
    if [[ -n ${_ko_before[$c]:-} ]] && ! quarantined "${_ko_before[$c]}"; then
      pins[$c]=${_ko_before[$c]}; rewrite=1
    else
      warn "$c has no image to go back to: it is off until the next update finds one."
      history_log "$c: off after going back (no image); the next update turns it on"
      docker rm -f "distortion-$c" >/dev/null 2>&1 || true
    fi
  done
  if [[ $rewrite == 1 ]]; then write_pins pins; load_pins; fi
}

roll_back() { # snapshot
  local c
  local -A before=()
  # shellcheck disable=SC2034 # read through keep_optional_pins' name reference
  for c in "${OPTIONAL[@]}"; do before[$c]=$(comp_pin "$c"); done
  stop_writers
  restore_snapshot "$1"
  mv "$DS_DIR/state/images.prev.env" "$DS_DIR/state/images.env"
  load_pins
  keep_optional_pins before
  render_all
  stack_up --remove-orphans >/dev/null 2>&1 || true
  if wait_healthy 300; then ok "Back on the previous version, with the data from before the update."
  else warn "The previous version is not healthy either. See: distortion status, and docker logs distortion-gateway"; fi
}

do_backup() { # kind keep
  local snap
  stop_writers
  if snap=$(take_snapshot "$1" "$2"); then ok "Data copied to $snap"; history_log "backup $snap"
  else warn "Backup skipped."; fi
  stack_up >/dev/null 2>&1 || true
  wait_healthy 180 || warn "Not every service is healthy after the backup: $(unhealthy_list)"
}

cmd_update() {
  require_installed
  refresh_script "${DS_ARGS[@]}"
  lock_or_die
  apply_script_changes
  do_update manual || die "The update failed and the server went back to the previous version. See: distortion status"
  local mirror
  if mirror=$(mirror_fetch); then ok "Client mirror: asked its peers for new clients now ($mirror)"
  else warn "Client mirror: this p2p version cannot be asked to fetch now; it checks its peers every 5 minutes"; fi
}

cmd_check() {
  require_installed
  do_update check
}

cmd_nightly() {
  require_installed
  if [[ $DISTORTION_AUTO_UPDATE == true ]]; then refresh_script "${DS_ARGS[@]}"; fi
  lock_or_die
  history_log "nightly start"
  if livekit_busy && ! wait_idle 120; then
    history_log "nightly skipped: a call was live for 2 hours"
    return 0
  fi
  do_backup nightly 7
  if [[ $DISTORTION_AUTO_UPDATE == true ]]; then
    apply_script_changes
    do_update nightly || true
    mirror_fetch >/dev/null || true
  fi
  buffer_nightly || true
  history_log "nightly done"
}

cmd_backup() {
  require_installed
  lock_or_die
  if [[ $NOW == 0 ]] && livekit_busy; then die "A call is live; a backup stops the server for a few seconds. Use --now to do it anyway."; fi
  step "Backing up the data (a few seconds of downtime)"
  do_backup manual 5
}

cmd_rollback() {
  require_installed
  lock_or_die
  [[ -f $DS_DIR/state/images.prev.env ]] || die "There is no earlier version to go back to."
  local snap
  snap=$(find "$DS_DIR/snapshots" -maxdepth 1 -name 'pre-update-*.tar' -printf '%T@ %f\n' 2>/dev/null | sort -rn | cut -d' ' -f2- | head -n1)
  [[ -n $snap ]] || die "There is no copy of the data from before the last update."
  step "Go back to the version before the last update"
  say "  The data returns to $snap: anything written since that update is lost."
  confirm "Go back?" n || exit 0
  # The images being left are skipped by later updates until a newer one is published. Not an optional part's: it
  # is checked on its own after every update, and going back is not its fault.
  local c pin
  while IFS= read -r c; do
    pin=$(comp_pin "$c")
    if [[ -n $pin ]]; then printf '%s\n' "$pin" >>"$DS_DIR/state/quarantine"; fi
  done < <(required_components)
  history_log "manual rollback to $snap"
  roll_back "$DS_DIR/snapshots/$snap"
}

# ================================================================ commands: autoupdate, apply, self-update


cmd_autoupdate() { # on|off|time HH:MM [TZ]
  require_installed
  case ${1:-} in
    on) set_env_key DISTORTION_AUTO_UPDATE true; ok "Automatic updates on" ;;
    off) set_env_key DISTORTION_AUTO_UPDATE false; ok "Automatic updates off (the nightly backup stays)" ;;
    time)
      [[ ${2:-} =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die "Usage: distortion autoupdate time HH:MM [Time/Zone]"
      set_env_key DISTORTION_UPDATE_TIME "$2"
      if [[ -n ${3:-} ]]; then valid_tz "$3" || die "'$3' is not a known time zone."; set_env_key DISTORTION_UPDATE_TIMEZONE "$3"; fi
      install_timer ;;
    *) say "  Automatic updates: $DISTORTION_AUTO_UPDATE, nightly at $DISTORTION_UPDATE_TIME $DISTORTION_UPDATE_TIMEZONE"
       say "  Usage: distortion autoupdate on | off | time HH:MM [Time/Zone]" ;;
  esac
}

cmd_apply() {
  require_installed
  lock_or_die
  step "Applying $DS_DIR/.env"
  render_all
  prepare_dirs
  open_swarm_port || true
  stack_up --remove-orphans
  docker restart distortion-livekit >/dev/null 2>&1 || true
  mark_livekit_ip
  install_timer
  if wait_healthy 300; then ok "All services healthy"; else warn "Not ready: $(unhealthy_list)"; fi
}

cmd_self_update() {
  need_root
  local tmp ver
  tmp=$(mktemp)
  curl -fsSL "$SCRIPT_URL" -o "$tmp" || { rm -f "$tmp"; die "Could not download $SCRIPT_URL"; }
  bash -n "$tmp" || { rm -f "$tmp"; die "The downloaded script is damaged; nothing changed."; }
  ver=$(grep -m1 '^SCRIPT_VERSION=' "$tmp" | cut -d'"' -f2)
  say "  Installed: $SCRIPT_VERSION    Available: ${ver:-unknown}"
  if [[ $ver == "$SCRIPT_VERSION" ]] && cmp -s "$tmp" "$DS_BIN"; then rm -f "$tmp"; ok "Already the newest script"; return; fi
  confirm "Replace $DS_BIN with it?" y || { rm -f "$tmp"; exit 0; }
  install -m 0755 "$tmp" "$DS_BIN"
  rm -f "$tmp"
  ok "Updated. Run 'distortion apply' to rewrite the configuration with it."
}

# refresh_script command...: before the nightly run and `distortion update`, take the newest script (a fix or a new
# setting then reaches every server without anyone logging in) and run the same command with it. Only a different
# script that passes `bash -n` replaces this one; any failure keeps this one and goes on. DISTORTION_SELF_UPDATE=false
# in .env turns it off.
refresh_script() {
  [[ ${DISTORTION_SELF_UPDATE:-true} != false && ${DS_REEXEC:-0} != 1 ]] || return 0
  local tmp ver
  tmp=$(mktemp) || return 0
  if ! curl -fsSL --max-time 60 "$SCRIPT_URL" -o "$tmp" 2>/dev/null || ! bash -n "$tmp" 2>/dev/null \
    || cmp -s "$tmp" "$DS_BIN"; then
    rm -f "$tmp"; return 0
  fi
  ver=$(grep -m1 '^SCRIPT_VERSION=' "$tmp" | cut -d'"' -f2)
  if [[ -z $ver ]]; then rm -f "$tmp"; return 0; fi
  install -m 0755 "$tmp" "$DS_BIN"
  rm -f "$tmp"
  history_log "script updated: $SCRIPT_VERSION -> $ver"
  ok "The distortion script updated itself ($SCRIPT_VERSION -> $ver); continuing with the new one"
  DS_REEXEC=1 exec "$DS_BIN" "$@"
}

# apply_script_changes: after refresh_script, the new script's configuration (compose file, timer) is written and
# what changed is restarted, as `distortion apply` does; the caller holds the lock and has waited for no live call.
apply_script_changes() {
  [[ ${DS_REEXEC:-0} == 1 ]] || return 0
  rewrite_configuration
}
# rewrite_configuration: this script's configuration over the one an earlier script wrote. An optional part that
# does not start with it is dropped, with a warning; it never stops the command.
rewrite_configuration() {
  render_all
  prepare_dirs
  open_swarm_port || true
  stack_up --remove-orphans >/dev/null
  install_timer >/dev/null 2>&1 || true
  history_log "configuration rewritten by script $SCRIPT_VERSION"
}

# mirror_fetch: ask the p2p service to look for new desktop clients now (it also does every five minutes) and print
# a one-line summary of what it holds. Fails on a p2p image older than this command.
mirror_fetch() {
  local answer
  # An older binary takes an unknown word as "start", which would open its store a second time: ask only one that
  # knows the command. The compiler does not keep the command's own name as plain text in the binary; the internal
  # route the command calls is kept, and only a binary with the command has that route.
  docker exec distortion-p2p grep -qa /internal/updates/pass /usr/local/bin/distortion-p2p 2>/dev/null || return 1
  answer=$(docker exec distortion-p2p /usr/local/bin/distortion-p2p updates-check 2>/dev/null) || return 1
  printf '%s' "$answer" | awk '
    { s = $0 }
    END {
      configured = (s ~ /"configured":true/) ? "release key built in" : "NO release key: mirroring is off"
      line = configured
      n = split("windows linux", p, " ")
      for (i = 1; i <= n; i++) {
        if (match(s, "\"" p[i] "\":\\{[^}]*\\}")) {
          r = substr(s, RSTART, RLENGTH); c = r; sub(/.*"complete":/, "", c); sub(/[,}].*/, "", c); gsub(/"/, "", c)
          line = line ", " p[i] " " (c == "null" ? "downloading" : c)
        } else line = line ", " p[i] " none yet"
      }
      if (match(s, /"bytes":[0-9]+/)) line = line ", " int(substr(s, RSTART + 8, RLENGTH - 8) / 1048576) " MiB held"
      print line
    }'
}

# ================================================================ commands: status, uninstall

# reach_checks: the call ports, tried through this server's own public address. That catches a closed local firewall
# (ufw, iptables) or a service not listening. A provider's firewall is often skipped on the way back in ("hairpin"),
# so only a check from another computer can prove the ports are open to the world; the text says so.
reach_checks() {
  local ip=${NODE_PUBLIC_IP:-} port answer
  [[ -n $ip ]] || return 0
  say "  ${B}Call ports, tried from this server through $ip${R}"
  for port in 443 7881; do
    if timeout 4 bash -c "exec 9<>/dev/tcp/$ip/$port" 2>/dev/null; then ok "TCP $port open"
    else warn "TCP $port did not answer: check this server's firewall and the provider's"; fi
  done
  if command -v python3 >/dev/null; then
    # A STUN binding request: LiveKit's TURN server answers it on its UDP port.
    answer=$(timeout 6 python3 - "$ip" "$DISTORTION_TURN_UDP_PORT" <<'PY' 2>/dev/null || true
import os, socket, struct, sys
tid = os.urandom(12)
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(4)
s.sendto(struct.pack("!HHI", 1, 0, 0x2112A442) + tid, (sys.argv[1], int(sys.argv[2])))
data, _ = s.recvfrom(2048)
print("ok" if data[:2] == b"\x01\x01" and data[8:20] == tid else "bad")
PY
)
    if [[ $answer == ok ]]; then ok "UDP $DISTORTION_TURN_UDP_PORT answers STUN (voice can flow over UDP)"
    else warn "UDP $DISTORTION_TURN_UDP_PORT did not answer STUN: open UDP $DISTORTION_TURN_UDP_PORT, 50000-51000 and 30000-40000"; fi
  fi
  # The release swarm: not needed for calls. Its relay goes through the gateway's HTTPS name (a plain request is
  # answered 426: it wants a WebSocket); UDP $SWARM_PORT only makes transfers direct, and cannot be tried from here.
  local relay
  relay=$(curl -s -o /dev/null -w '%{http_code}' --max-time 6 "https://$GATEWAY_DOMAIN/relay" 2>/dev/null || true)
  case $relay in
    426) ok "The swarm's relay answers on https://$GATEWAY_DOMAIN/relay (servers and desktop clients pass new versions on through it)" ;;
    404) say "  ${DIM}The swarm's relay is not there yet (an older gateway image: 'distortion update'). New desktop clients still arrive over HTTPS.${R}" ;;
    *) warn "The swarm's relay did not answer on https://$GATEWAY_DOMAIN/relay ($relay). With your own proxy, let WebSocket upgrades through for /relay. New desktop clients still arrive over HTTPS." ;;
  esac
  if ! docker port distortion-p2p "$SWARM_PORT/udp" 2>/dev/null | grep -q .; then
    say "  ${DIM}UDP $SWARM_PORT is not published (in use by something else, or an older configuration: run 'distortion apply'): transfers go through the relay.${R}"
  fi
  say "  ${DIM}From inside, a provider's firewall can stay unnoticed. To be sure, test a call from another network.${R}"
}

public_checks() {
  [[ $DISTORTION_TLS == caddy ]] || return 0
  # These go out to the public address and back; some providers do not allow that from inside.
  if curl -fsS --max-time 5 "https://$GATEWAY_DOMAIN/readyz" >/dev/null 2>&1; then ok "https://$GATEWAY_DOMAIN answers"
  else warn "https://$GATEWAY_DOMAIN does not answer from here (check from another computer too)"; fi
  if curl -fsS --max-time 5 "https://$LIVEKIT_DOMAIN/" >/dev/null 2>&1; then ok "https://$LIVEKIT_DOMAIN answers"
  else warn "https://$LIVEKIT_DOMAIN does not answer from here"; fi
  # TURN over TLS answers no HTTP: what counts is that the TLS handshake completed with a valid certificate.
  local rc=0 handshake
  handshake=$(curl -s -o /dev/null --max-time 5 -w '%{time_appconnect}' "https://$TURN_DOMAIN/" 2>/dev/null) || rc=$?
  if [[ $handshake != "" && $handshake != 0 && $handshake != 0.000000 ]]; then ok "Relay TLS works at $TURN_DOMAIN:443"
  else
    case $rc in
      35|51|58|60) warn "The relay's certificate is not ready at $TURN_DOMAIN:443 yet" ;;
      *) warn "Could not reach $TURN_DOMAIN:443 (firewall?)" ;;
    esac
  fi
}

cmd_status() {
  require_installed
  step "Distortion at $DS_DIR (script $SCRIPT_VERSION)"
  say "  Gateway https://$GATEWAY_DOMAIN    voice $LIVEKIT_DOMAIN    relay $TURN_DOMAIN"
  say "  Automatic updates: $DISTORTION_AUTO_UPDATE, nightly at $DISTORTION_UPDATE_TIME $DISTORTION_UPDATE_TIMEZONE"
  local next
  next=$(systemctl show distortion-nightly.timer -p NextElapseUSecRealtime --value 2>/dev/null || true)
  if [[ -n $next ]]; then say "  Next nightly run: $next"; fi
  say ""
  local c pin
  while IFS= read -r c; do
    pin=$(comp_pin "$c")
    pin=${pin##*sha256:}
    if container_ok "distortion-$c"; then ok "$(printf '%-11s' "$c") ${pin:0:12}"
    else warn "$(printf '%-11s' "$c") not healthy  ${pin:0:12}"; fi
  done < <(enabled_components)
  if [[ $(docker inspect -f '{{.State.Health.Status}}' distortion-keyholder 2>/dev/null) == healthy ]]; then
    ok "$(printf '%-11s' keyholder) $(keyholder_state)"
  else
    warn "$(printf '%-11s' keyholder) $(keyholder_state)"
  fi
  say ""
  if curl -fsS --max-time 5 http://127.0.0.1:8082/readyz >/dev/null 2>&1; then ok "Gateway ready"; else warn "Gateway not ready"; fi
  if comp_wanted buffer; then
    local buffer
    buffer=$(buffer_state)
    if [[ $buffer == ok* ]]; then ok "Buffered streaming: $(buffer_summary); $buffer"
    else warn "Buffered streaming: $(buffer_summary); $buffer"; fi
  elif [[ $DISTORTION_BUFFER == disk || $DISTORTION_BUFFER == ram ]]; then
    warn "Buffered streaming: off, the DISTORTION_BUFFER_ values in $DS_DIR/.env are not valid; 'sudo distortion buffer on' chooses again"
  fi
  local mirror
  if mirror=$(mirror_fetch); then ok "Client mirror: $mirror    (page: https://$GATEWAY_DOMAIN/download)"
  else warn "Client mirror: not answering (an older p2p image, or p2p is down)"; fi
  local code
  code=$(owner_code)
  if [[ -n $code ]]; then
    warn "No owner yet. Owner invite (works once): https://$GATEWAY_DOMAIN/invite#t=$code"
  fi
  public_checks
  reach_checks
  if [[ -f $DS_DIR/state/history.log ]]; then
    say ""; say "  ${B}Recent events${R}"
    tail -n 6 "$DS_DIR/state/history.log" | sed 's/^/    /' >&2
  fi
}

cmd_uninstall() {
  need_root
  load_env || true
  step "Uninstall Distortion"
  confirm "Stop and remove the Distortion containers, the nightly timer and the distortion command?" n || exit 0
  systemctl disable --now distortion-nightly.timer distortion-ipwatch.timer >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/distortion-nightly.service /etc/systemd/system/distortion-nightly.timer \
    /etc/systemd/system/distortion-ipwatch.service /etc/systemd/system/distortion-ipwatch.timer
  systemctl daemon-reload >/dev/null 2>&1 || true
  if [[ -f $DS_DIR/compose.yml && -f $DS_DIR/state/images.env ]]; then
    DS_ALL_PROFILES=1 dc down --remove-orphans >/dev/null 2>&1 || true
  fi
  local ids
  ids=$(docker ps -aq --filter "label=com.docker.compose.project=distortion" 2>/dev/null || true)
  # shellcheck disable=SC2086 # one id per word
  [[ -z $ids ]] || docker rm -f $ids >/dev/null
  rm -f "$DS_BIN" /etc/sysctl.d/99-zz-distortion-udp.conf /etc/sysctl.d/99-zz-distortion.conf /etc/sysctl.d/99-zzz-distortion.conf /etc/modules-load.d/distortion.conf /etc/systemd/journald.conf.d/50-distortion.conf
  ok "Containers, timer and command removed"
  [[ -d $DS_DIR ]] || return 0
  say ""
  say "  ${B}$DS_DIR still holds all accounts, messages, backups and the server's keys.${R}"
  say "  Deleting it cannot be undone."
  if [[ $HAVE_TTY == 1 && -n ${GATEWAY_DOMAIN:-} ]]; then
    ask "To delete it too, type the gateway name ($GATEWAY_DOMAIN); anything else keeps it" ""
    if [[ $REPLY == "$GATEWAY_DOMAIN" ]]; then rm -rf -- "${DS_DIR:?}"; ok "Deleted $DS_DIR"; return; fi
  fi
  ok "Kept $DS_DIR"
}

# ================================================================ install

owner_code() { # the owner invite while the server has no owner, else nothing
  local f="$DS_DIR/secrets/owner-claim"
  if [[ -s $f ]]; then tr -d '[:space:]' <"$f"; fi
}

show_claim() {
  local i code=""
  for ((i = 0; i < 15; i++)); do
    code=$(owner_code)
    if [[ -n $code ]]; then break; fi
    sleep 2
  done
  step "Make yourself the owner"
  if [[ -n $code ]]; then
    say "  Your one-time owner invite:"
    say ""
    say "    ${B}${GRN}https://$GATEWAY_DOMAIN/invite#t=$code${R}"
    say ""
    say "  Open it in a browser on your computer: it opens the Distortion app (or shows how to get it) and"
    say "  creates your account as the server's owner. In the app you can also add the server"
    say "  ${B}https://$GATEWAY_DOMAIN${R} yourself and paste this as the invite code:  ${B}$code${R}"
    say "  It works once, and until it is used nobody else can register. Lost it? Run: distortion status"
  else
    say "  1. Install the Distortion app on your computer."
    say "  2. Add a server:  ${B}https://$GATEWAY_DOMAIN${R}"
    say "  3. Create your account."
    warn "This gateway version has no owner invite: the first account created becomes the owner."
    warn "Create yours right now, before anyone else finds the server."
  fi
  say "  Once you are the owner, the chat key holder sets itself up within a minute: it registers its own"
  say "  service account (\"keys\") and keeps the text channels' keys, so new members can read them at once."
  say "  ${B}sudo distortion status${R} shows when it is ready."
}

closing() {
  step "Done"
  say "  ${B}Back up the server's keys now:  sudo distortion export-keys${R}"
  say "  It makes one password-protected file of $DS_DIR/secrets/ (database key, sign-in keys, the server's"
  say "  identity) to copy to your computer. The nightly data copies never include them, and without them"
  say "  nothing can be recovered."
  say ""
  if [[ $DISTORTION_TLS == external ]]; then
    say "  ${B}Your proxy must route, on port 443 by server name (SNI):${R}"
    say "    $GATEWAY_DOMAIN → http://127.0.0.1:8082   (HTTP/1.1 and WebSockets)"
    say "    $LIVEKIT_DOMAIN → http://127.0.0.1:7880   (HTTP/1.1 and WebSockets)"
    say "    $TURN_DOMAIN → TLS terminated, then raw TCP to 127.0.0.1:5349"
    if comp_wanted buffer; then
      say "  Buffered streaming: it must also accept request bodies of 16 MiB on $GATEWAY_DOMAIN."
    fi
    say ""
  fi
  say "  distortion status      what is running"
  say "  distortion update      update now (also runs nightly when automatic updates are on)"
  say "  distortion help        every command"
  say "  To list your server publicly, open Server settings → Discovery in the app."
}

first_pins() {
  step "Downloading Distortion"
  # shellcheck disable=SC2034 # read through write_pins' name reference
  local -A pins=()
  local c pin
  load_pins
  while IFS= read -r c; do
    pin=$(comp_pin "$c")
    if comp_optional "$c"; then
      # Without its image the part is off, and the server installs as if it had not been asked for.
      if [[ -z $pin ]] && ! pin=$(target_pin "$c"); then
        warn "$c: $(comp_ref "$c") is not published yet. It stays off; an update turns it on once it is."
        continue
      fi
      if ! pull "$pin"; then
        warn "$c: could not download $pin. It stays off; an update tries again."
        continue
      fi
      # shellcheck disable=SC2034
      pins[$c]=$pin
      ok "$c"
      continue
    fi
    if [[ -z $pin ]]; then
      pin=$(target_pin "$c") ||
        die "$(comp_ref "$c") is not published on Docker Hub yet. Nothing was started; your answers are saved in $DS_DIR/.env and are reused when you run this again."
    fi
    if ! pull "$pin"; then
      if [[ $(uname -m) != x86_64 ]]; then
        die "Could not download $pin for arm64: this build may not have an arm64 image yet. Nothing was started; run this again later."
      fi
      die "Could not download $pin"
    fi
    # shellcheck disable=SC2034
    pins[$c]=$pin
    ok "$c"
  done < <(wanted_components)
  write_pins pins
  load_pins
}

# first_start: the new server's parts, then, on its own, the buffer where it was chosen. A buffer that cannot be started, or does
# not become healthy within a minute, is removed again as `distortion buffer on` does: the install goes on without it.
first_start() {
  step "Starting"
  required_up --remove-orphans
  mark_livekit_ip
  if wait_healthy 300; then ok "All services healthy"
  else warn "Not ready after 5 minutes: $(unhealthy_list). See: distortion status"; fi
  comp_enabled buffer || return 0
  if optional_up && buffer_wait 60; then ok "Buffered streaming is on ($(buffer_summary))"; return 0; fi
  say "  The buffer's last lines:"
  docker logs --tail 20 distortion-buffer 2>&1 | sed 's/^/    /' >&2 || true
  buffer_remove
  history_log "buffered streaming: the buffer did not start; turned off again"
  warn "The buffer did not start, so buffered streaming is off. The rest of the server is not affected; 'sudo distortion buffer on' tries again."
}

# install_again: the installer run on a server that is installed. That is how a server gets what a newer script
# brings: this script becomes the distortion command, its configuration is written and what changed is restarted (as
# `distortion update` does after the script changed), and buffered streaming is offered where it is off. The images
# stay as they are: `distortion update` gets new ones. Running it twice changes nothing the second time.
install_again() {
  if [[ $NOW == 0 ]] && livekit_busy; then
    die "A call is live, and this restarts what the new script changes. Run it again when the call has ended, or add --now (it can drop the call). Nothing was changed."
  fi
  lock_or_die
  step "Bringing this server up to script $SCRIPT_VERSION"
  install_self
  rewrite_configuration
  ok "Configuration written; what changed was restarted"
  if wait_healthy 300; then ok "All services healthy"
  else warn "Not ready after 5 minutes: $(unhealthy_list). See: distortion status"; fi
  if ! comp_wanted buffer; then buffer_offer 1; fi
  cmd_status
  say ""
  say "  New images: distortion update    Commands: distortion help"
}

cmd_install() {
  preflight

  if installed; then
    load_env; load_pins
    ok "Distortion is already installed in $DS_DIR"
    install_again
    return
  fi

  install_docker

  local resume=0
  if [[ -f $DS_DIR/.env ]] && load_env && [[ -n $GATEWAY_DOMAIN ]]; then
    step "An earlier installation was not finished"
    say "  Gateway $GATEWAY_DOMAIN, voice $LIVEKIT_DOMAIN, relay $TURN_DOMAIN"
    if confirm "Continue with these settings?" y; then
      resume=1
      BEHIND_NAT=${RTC_BEHIND_NAT:-0}
    else
      GATEWAY_DOMAIN="" LIVEKIT_DOMAIN="" TURN_DOMAIN="" LIVEKIT_KEYS=""
    fi
  fi

  if [[ $resume == 0 ]]; then
    detect_network
    choose_tls
    check_ports
    choose_domains
    firewall
    settings
    summary
    write_env
    load_env
  fi

  lock_or_die
  host_tuning
  offer_baseline
  prepare_dirs
  buffer_offer
  first_pins
  render_all
  first_start
  history_log "installed"
  install_self
  install_timer
  public_checks
  reach_checks
  show_claim
  closing
}

# Download the self-contained VPS optimizer without requiring a Distortion install.
# Its arguments are separate from the application installer's options.
cmd_optimize() (
  set -Eeuo pipefail
  if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    cat <<'HELP'
Usage: distortion optimize [--dry-run | --apply] [options]
Ubuntu 24.04/26.04 systemd hosts. Default: preview; no Distortion installation needed.
  --swap-gib 1..32       Swap creation size (default 2 GiB; preserve existing swap)
  --timezone ZONE        Timezone (default Europe/Moscow)
  --keep-kdump           Preserve kernel crash dumps and reserved memory
  --nonlocal-bind        Allow binding before a VPN address exists (edge hosts)
  --upgrade-day 0..6     Opt into weekly full OS upgrades at 05:00 (Sunday=0)
  --allow-auto-reboot    Allow the weekly job to reboot when needed (opt-in)
The installer never reboots or restarts Docker. Config files are backed up.
HELP
    return
  fi
  need_root
  command -v curl >/dev/null || die "curl is required."
  command -v sha256sum >/dev/null || die "sha256sum is required."
  local tmp
  tmp=$(mktemp)
  trap 'rm -f -- "$tmp"' EXIT
  curl -fsSL --connect-timeout 15 --max-time 120 "$OPTIMIZER_URL" -o "$tmp" || die "Could not download $OPTIMIZER_URL"
  printf '%s  %s\n' "$OPTIMIZER_SHA256" "$tmp" | sha256sum --check --status ||
    die "The downloaded optimizer does not match this installer. Download the latest install.sh and try again."
  bash -n "$tmp" || die "The downloaded optimizer is damaged; nothing changed."
  bash "$tmp" "$@"
)

usage() {
  cat >&2 <<EOF
Distortion self-host ($SCRIPT_VERSION)

Install:   curl -fsSL $SCRIPT_URL | sudo bash
           On a server that is installed, the same command brings it up to this script: it replaces the distortion
           command, writes the new configuration and offers buffered streaming where it is off.

After installing (as root):
  distortion status              what runs, image versions, recent events
  distortion check               is there an update?
  distortion update [--now]      update now; --now even during a call
  distortion rollback            back to the version before the last update, with its data
  distortion backup [--now]      copy the data now (a few seconds of downtime)
  distortion export-keys         a password-protected copy of the server's keys, to keep elsewhere
  distortion tune                show and apply the server-wide network settings for calls
  distortion ipwatch             follow a change of the public address (run by a timer when turned on)
  distortion autoupdate on|off|time HH:MM [Zone]
  distortion buffer on|off|status
                                 buffered streaming: check this server and turn it on, turn it off, or show it;
                                 on and off restart the gateway, so they refuse during a call unless --now
  distortion apply               rewrite the configuration from $DS_DIR/.env and restart what changed
  distortion self-update         get the newest version of this script
  distortion optimize [options]  preview/apply VPS tuning (see optimize --help)
  distortion uninstall           remove (keeps your data unless you confirm)

Options:  --yes   take every default and the answers given as environment variables (see README)
EOF
}

main() {
  if [[ ${1:-} == optimize ]]; then shift; cmd_optimize "$@"; return; fi
  DS_ARGS=("$@")
  local cmd=install arg rest=()
  for arg in "$@"; do
    case $arg in
      -y|--yes) ASSUME_YES=1 ;;
      --now) NOW=1 ;;
      -h|--help|help) usage; return ;;
      install|status|check|update|nightly|rollback|backup|autoupdate|apply|self-update|uninstall|ipwatch|export-keys|tune|buffer)
        if [[ ${#rest[@]} == 0 && $cmd == install && $arg != install ]]; then cmd=$arg; else rest+=("$arg"); fi ;;
      *) if [[ $cmd == autoupdate || $cmd == buffer ]]; then rest+=("$arg"); else usage; die "Unknown option: $arg"; fi ;;
    esac
  done
  trap 'on_error $LINENO' ERR
  open_tty
  case $cmd in
    install|rollback|uninstall|self-update|export-keys|tune)
      if [[ $HAVE_TTY == 0 && $ASSUME_YES == 0 ]]; then
        die "No terminal to ask questions in. Run it from a terminal, or add --yes (see README)."
      fi ;;
    buffer)
      # Only "on" asks; "off" and "status" run anywhere.
      if [[ ${rest[0]:-} == on && $HAVE_TTY == 0 && $ASSUME_YES == 0 ]]; then
        die "No terminal to ask questions in. Run it from a terminal, or add --yes (see README)."
      fi ;;
  esac
  if [[ $cmd == install ]]; then say "${B}Distortion self-host${R} ${DIM}($SCRIPT_VERSION, images :$DS_TAG → $DS_DIR)${R}"; fi
  case $cmd in
    install) cmd_install ;;
    status) cmd_status ;;
    check) cmd_check ;;
    update) cmd_update ;;
    nightly) cmd_nightly ;;
    rollback) cmd_rollback ;;
    backup) cmd_backup ;;
    autoupdate) cmd_autoupdate "${rest[@]}" ;;
    apply) cmd_apply ;;
    self-update) cmd_self_update ;;
    uninstall) cmd_uninstall ;;
    ipwatch) cmd_ipwatch ;;
    export-keys) cmd_export_keys ;;
    tune) cmd_tune ;;
    buffer) cmd_buffer "${rest[@]}" ;;
  esac
}

main "$@"
