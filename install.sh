#!/usr/bin/env bash
# shellcheck disable=SC1091 # /etc/os-release is read on the server, not at lint time
# Distortion self-host: installer and manager.
#
#   curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/refs/tags/servers/install.sh | sudo bash
#
# Run on a server that is installed, it brings that server up to this script: the command, the configuration, and
# the offers of buffered streaming and of traffic limits where they were not answered yet.
#
# After installing, the same script is /usr/local/bin/distortion:
#   distortion status | update | check | rollback | backup | autoupdate | apply | self-update | export-keys | uninstall
#   distortion buffer on | off | status     buffered streaming (optional; only on servers that pass its checks)
#   distortion traffic status | set | off  the traffic limits of a month and a day (optional)
#
# How updates work: every component is an image on Docker Hub. Our own are followed by their tag, the others are named
# in this script by version and digest and move with it:
#   docker.io/toughspirit/distortion-{gateway,p2p,external-integrations,buffer}:main   (DS_TAG=develop for test servers); the chat key
#   holder runs the gateway's image (command keyholder) and enrols itself once the owner has registered; the buffer
#   (buffered streaming) is optional and runs only where the owner turned it on
#   evoluhq/relay, livekit/livekit-server, livekit/caddyl4: see comp_default
# The server runs each one pinned by digest (/opt/distortion/state/images.env). A systemd timer runs
# `distortion nightly` at the owner's time: when no call is live it backs up the data (a cold copy, a few
# seconds of downtime), and when a tag or this script names a new digest it pulls it, restarts, checks health, and on
# failure puts the previous images and the data copy back and skips that digest from then on.
#
# The whole script is inside functions called from the last line, so a partial download runs nothing.

set -Eeuo pipefail

# The tag `servers` says which commit servers run; `main` may be ahead of it. A script older than the tag's first one
# takes install.sh from `main`, and that one then asks the tag.
SCRIPT_VERSION="2026-12-31.1"
SCRIPT_URL="https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/refs/tags/servers/install.sh"
OPTIMIZER_URL="https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/refs/tags/servers/vps-optimize.sh"
OPTIMIZER_SHA256="9ac123d57fc48959b21ff5e68cc2c9b77dd1432acad30a7ac0251f15400f7cdc"
DS_DIR="${DS_DIR:-/opt/distortion}"
DS_BIN="/usr/local/bin/distortion"
DS_IMAGE_BASE="${DS_IMAGE_BASE:-docker.io/toughspirit}"
DS_TAG="${DS_TAG:-main}"
# file_sum file -> its SHA-256
file_sum() { sha256sum <"$1" | cut -d' ' -f1; }
# The file this script was read from, empty under curl|bash, and its sum. The sum is taken at the start: a newer script
# may take the file's place while this one still runs.
SCRIPT_FILE=${BASH_SOURCE[0]:-} SCRIPT_SUM=""
if [[ -f $SCRIPT_FILE ]]; then SCRIPT_SUM=$(file_sum "$SCRIPT_FILE"); else SCRIPT_FILE=""; fi
# The release swarm: the TCP port where other Distortion servers connect to fetch and give a new desktop client
# (BitTorrent between servers; only what the release key signed is taken or served).
SWARM_PORT=6881
# Images to pin. The chat key holder runs the gateway's image (command keyholder), so it updates with the gateway.
# external-integrations was called gifs until 2026-12-30 (image distortion-gifs): see load_pins and comp_ref.
COMPONENTS=(gateway chat-relay p2p external-integrations livekit caddy buffer)
# Parts a server works without. One that cannot be found, downloaded or started warns and stays off: it never stops
# an install, an update or a rollback, and it does not count for the server's health.
OPTIONAL=(buffer external-integrations)
# Containers that write data: stopped for a cold copy of it.
WRITERS=(gateway chat-relay p2p external-integrations keyholder)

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

# The firewall rules this script added itself, one a line: "ufw 7881/tcp" or "iptables tcp 50000:51000". A rule that
# was there before the install is never written here, so uninstall.sh closes only what Distortion opened.
firewall_record() { # ufw|iptables rule…
  local f="$DS_DIR/state/firewall" line="$*"
  mkdir -p "$DS_DIR/state"
  if ! grep -qxF -- "$line" "$f" 2>/dev/null; then printf '%s\n' "$line" >>"$f"; fi
  chmod 600 "$f"
}
firewall_forget() { # ufw|iptables rule…
  local f="$DS_DIR/state/firewall" line="$*" rest
  [[ -f $f ]] || return 0
  rest=$(grep -vxF -- "$line" "$f" || true)
  if [[ -n $rest ]]; then printf '%s\n' "$rest" >"$f"; else : >"$f"; fi
}
# ufw_has rule -> 0 when the owner's ufw rules already allow it, written the same way
ufw_has() { ufw show added 2>/dev/null | grep -qxF -- "ufw allow $1"; }

# ================================================================ input (from the terminal: under curl|bash, stdin is this script)

open_tty() {
  if { exec 3</dev/tty; } 2>/dev/null; then HAVE_TTY=1; else exec 3</dev/null; fi
}

# read_line "Question" -> REPLY: one line from the terminal with line editing (arrows, Home/End, Ctrl-A/E). The line
# starts empty: a default is shown in the question and taken on Enter, never typed in for the person to erase.
read_line() {
  local ans
  # \001 … \002 tell readline that the colour codes take no room on screen, so long answers wrap correctly.
  IFS= read -e -r -p $'\001'"$B"$'\002'"  $1: "$'\001'"$R"$'\002' ans <&3 || die "No input."
  REPLY=$ans
}

# ask "Question" "default" -> REPLY
ask() {
  local prompt=$1 def=${2-}
  if [[ $ASSUME_YES == 1 || $HAVE_TTY == 0 ]]; then
    [[ -n $def ]] || die "No terminal to ask \"$prompt\". Run it in a terminal, or give the answer as an environment variable (see README)."
    REPLY=$def; say "  $prompt: $def"; return
  fi
  read_line "$prompt${def:+ (default: $def)}"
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

# ask_opt "Question" "default" [secret] -> REPLY, which may stay empty (Enter takes the default, or skips
# where there is none; "-" answers nothing where there is one; unattended: the default)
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
    read_line "$prompt${def:+ (default: $def; - for none)}"
    if [[ $REPLY == - ]]; then REPLY=""; else REPLY=${REPLY:-$def}; fi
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
    read_line "$1 [$hint]"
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
# Buffered streaming: on or off; the disk dedicated to streams, the memory limit of the service and its write-behind
# queue, all in MiB.
DISTORTION_BUFFER=off DISTORTION_BUFFER_MB="" DISTORTION_BUFFER_MEM_MB="" DISTORTION_BUFFER_QUEUE_MB=""
# Traffic limits: the month's and the day's in whole GB (empty: none), what counts (out or both), the day of the
# month the provider's month starts on, and the interface counted (empty: RTC_INTERFACE).
DISTORTION_TRAFFIC_MONTH_GB="" DISTORTION_TRAFFIC_DAY_GB="" DISTORTION_TRAFFIC_COUNT="" DISTORTION_TRAFFIC_RESET_DAY=""
DISTORTION_TRAFFIC_IFACE=""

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
  # The name of external-integrations before 2026-12-30: a file written by an older script, or a copy of one.
  PIN_GIFS=""
  load_kv "$DS_DIR/state/images.env" || true
  PIN_EXTERNAL_INTEGRATIONS=${PIN_EXTERNAL_INTEGRATIONS:-$PIN_GIFS}
}
installed() { [[ -f $DS_DIR/.env && -f $DS_DIR/state/images.env && -f $DS_DIR/compose.yml ]]; }

# env_rewrite awk-argument…: .env as that awk program prints it, keeping mode 600. The file is replaced only by a new
# one that was written in full: every step checks itself, because some callers run where `set -e` does not apply. 1,
# with .env as it was, when it could not be written.
env_rewrite() {
  local f="$DS_DIR/.env" tmp
  tmp=$(mktemp "$DS_DIR/.env.XXXXXX") || return 1
  if ! { awk "$@" "$f" >"$tmp" && chmod 600 "$tmp" && mv "$tmp" "$f"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}

# set_env_key KEY VALUE: replace or append one line of .env, and the variable; neither when .env cannot be written.
set_env_key() {
  # shellcheck disable=SC2016 # awk's own variables
  env_rewrite -v k="$1" -v v="$2" \
    'BEGIN {done = 0} index($0, k "=") == 1 {print k "=" v; done = 1; next} {print} END {if (!done) print k "=" v}' || return 1
  printf -v "$1" '%s' "$2"
}

# ================================================================ components

comp_var() { local u=${1^^}; printf '%s' "${u//-/_}"; }

# Our own images follow DS_TAG. The relay, LiveKit and Caddy are other projects' images, named here by version and
# digest: the digest is what a server runs, the version says what it is. A newer one is a new pair, here and (relay,
# LiveKit) in k8s/helm/distortion/values.yaml.
comp_default() {
  case $1 in
    chat-relay) printf '%s' "docker.io/evoluhq/relay:4.2.14@sha256:5c3659fca1232110c0082f35ee68209f320f6b43435b01693e63fb1c52ef5dc3" ;;
    livekit) printf '%s' "docker.io/livekit/livekit-server:v1.13.5@sha256:3497163e15c48fef6e7830c78716f9e9d5edc28abf7aa90b61c86e93bbc306b1" ;;
    caddy) printf '%s' "docker.io/livekit/caddyl4:v2.11.3@sha256:9dd090159a6042a907dbff0ce9dda27a21d2a559dc7b03b60a8e6b1b60b8348e" ;;
    *) printf '%s' "$DS_IMAGE_BASE/distortion-$1:$DS_TAG" ;;
  esac
}
# image_repo name[:tag][@digest] -> name
image_repo() {
  local name=${1%%@*}
  if [[ ${name##*/} == *:* ]]; then name=${name%:*}; fi
  printf '%s' "$name"
}
# The image a part follows: what .env gives, else the default. Of a part that is named by digest above, a version of
# the same image in .env does not count (an older script wrote one there); another image is the owner's choice.
# An older script also wrote DISTORTION_IMAGE_GIFS into every .env: our own image there is read under its new name (the
# old one gets no more updates), another image is kept.
comp_ref() {
  local v default
  default=$(comp_default "$1")
  v="DISTORTION_IMAGE_$(comp_var "$1")"; v=${!v:-}
  if [[ -z $v && $1 == external-integrations ]]; then
    v=${DISTORTION_IMAGE_GIFS:-}; v=${v/distortion-gifs:/distortion-external-integrations:}
  fi
  if [[ $default == *@* && $(image_repo "$v") == "$(image_repo "$default")" ]]; then v=""; fi
  printf '%s' "${v:-$default}"
}
# env_drop_images: the lines of .env that name an image and do not count (comp_ref) go, so that the file says what holds.
env_drop_images() {
  local c v gone=""
  for c in "${COMPONENTS[@]}"; do
    v="DISTORTION_IMAGE_$(comp_var "$c")"
    if [[ -n ${!v:-} && ${!v} != "$(comp_ref "$c")" ]]; then gone+=" $v"; fi
  done
  [[ -n $gone ]] || return 0
  # shellcheck disable=SC2016 # awk's own variables
  env_rewrite -v gone="$gone " '{k = $0; sub(/=.*/, "", k)} !index(gone, " " k " ")'
}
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
# The buffer's settings as .env has them: on, and three numbers of MiB: the disk (whole GiB), the memory limit (256
# or more) and the write-behind queue (32 to 128, inside the service's own bounds). They reach arithmetic and
# compose.yml, so a line edited by hand into something else counts as off, and the installer makes its offer again.
buffer_settings_valid() {
  [[ $DISTORTION_BUFFER == on ]] || return 1
  [[ $DISTORTION_BUFFER_MB =~ ^[1-9][0-9]{3,9}$ && $DISTORTION_BUFFER_MEM_MB =~ ^[1-9][0-9]{2,6}$ &&
    $DISTORTION_BUFFER_QUEUE_MB =~ ^[1-9][0-9]{1,2}$ ]] || return 1
  ((DISTORTION_BUFFER_MB % 1024 == 0 && DISTORTION_BUFFER_MEM_MB >= 256 &&
    DISTORTION_BUFFER_QUEUE_MB >= 32 && DISTORTION_BUFFER_QUEUE_MB <= 128))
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
    external-integrations) printf 'external-integrations' ;;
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

# target_pin component -> repo@sha256:… the component's tag points at now, or the digest it is named by
target_pin() {
  local ref digest repo
  ref=$(comp_ref "$1")
  repo=$(image_repo "$ref")
  if [[ $ref == *@* ]]; then printf '%s@%s' "$repo" "${ref#*@}"; return; fi
  if digest=$(remote_digest "$ref"); then printf '%s@%s' "$repo" "$digest"; return; fi
  # Not Docker Hub, or the registry API failed: ask Docker, which pulls.
  pull "$ref" || return 1
  docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$ref" 2>/dev/null |
    grep -m1 -E "^${repo//./\\.}@sha256:[0-9a-f]{64}$" || return 1
}

# Like set_env_key: images.env is replaced only by a new file that was written in full. 1, with the file as it was,
# when it could not be.
write_pins() { # name of an associative array: component -> pin
  local -n _wp_pins=$1
  local c tmp lines=("# The images this server runs, by digest. Written by distortion; do not edit.")
  for c in "${COMPONENTS[@]}"; do
    if [[ -n ${_wp_pins[$c]:-} ]]; then lines+=("PIN_$(comp_var "$c")=${_wp_pins[$c]}"); fi
  done
  tmp=$(mktemp "$DS_DIR/state/images.XXXXXX") || return 1
  if ! { printf '%s\n' "${lines[@]}" >"$tmp" && chmod 600 "$tmp" && mv "$tmp" "$DS_DIR/state/images.env"; }; then
    rm -f -- "$tmp"
    return 1
  fi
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
required_up() { retire_gifs; DS_SKIP_OPTIONAL=1 dc up -d "$@"; }
# retire_gifs: a compose.yml that an older script wrote still has the part external-integrations under its name before
# 2026-12-30, gifs. That container is stopped and removed (its files are in data/gateway/gifs and stay) and the
# configuration is written again, so that commands by the new name find it and two never write the same files.
retire_gifs() {
  grep -qx '    container_name: distortion-gifs' "$DS_DIR/compose.yml" 2>/dev/null || return 0
  docker stop -t 30 distortion-gifs >/dev/null 2>&1 || true
  docker rm -f distortion-gifs >/dev/null 2>&1 || true
  render_all
}
# optional_up: each optional part that can run is created and started on its own. 1 when one could not be, with
# their names in OPTIONAL_FAILED; nothing else is changed. A part that fails is tried once more after 5 s: one busy
# moment of Docker must not turn it off until the next update.
OPTIONAL_FAILED=()
optional_up() {
  local c
  OPTIONAL_FAILED=()
  for c in "${OPTIONAL[@]}"; do
    comp_enabled "$c" || continue
    if dc up -d --no-deps "$c" >/dev/null 2>&1; then continue; fi
    sleep 5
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
  # A server on standby (its month's traffic limit is reached) keeps LiveKit, distortion-p2p and the buffer stopped,
  # whatever started them: an update, `distortion apply`, a rollback.
  if traffic_standby; then traffic_hold; fi
}
# start_configuration: everything is started with the configuration that this run has written. CONFIGURATION_RUNS is 1
# when that has succeeded: from then on nothing of it is left that restarts a part.
CONFIGURATION_RUNS=0
start_configuration() {
  CONFIGURATION_RUNS=0
  if stack_up --remove-orphans >/dev/null 2>&1; then CONFIGURATION_RUNS=1; fi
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

# What standby stops on purpose (traffic_held) does not count: an update on a server in standby must not roll back
# because LiveKit is down.
stack_healthy() {
  local c
  while IFS= read -r c; do
    if traffic_held "$c"; then continue; fi
    container_ok "distortion-$c" || return 1
  done < <(required_components)
  keyholder_running || return 1
  curl -fsS --max-time 5 http://127.0.0.1:8082/readyz >/dev/null 2>&1 || return 1
  if traffic_held livekit; then return 0; fi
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
  while IFS= read -r c; do
    if traffic_held "$c"; then continue; fi
    container_ok "distortion-$c" || out+=("$c")
  done < <(required_components)
  keyholder_running || out+=(keyholder)
  printf '%s' "${out[*]:-}"
}

# ================================================================ calls

b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }

# livekit_busy -> 0 when a room has someone in it. Asks LiveKit's RoomService with a 60-second token, made with the
# keys the running LiveKit was started with: .env may have been edited since.
livekit_busy() {
  command -v openssl >/dev/null || return 1
  local keys key secret now hdr pl sig out
  keys=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' distortion-livekit 2>/dev/null | sed -n 's/^LIVEKIT_KEYS=//p') || keys=""
  keys=${keys:-$LIVEKIT_KEYS} key=${keys%%:*} secret=${keys#*: }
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
  retire_gifs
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
    read_line "Press Enter to check again, or type 'skip' to continue anyway"
    if [[ ${REPLY,,} == skip ]]; then
      warn "Continuing without working DNS: HTTPS certificates will fail until the names point here."
      return
    fi
  done
}

# duckdns_name answer -> the bare name, from "name", "name.duckdns.org" or a pasted address; 1 when it is none
duckdns_name() {
  local n=${1,,}
  n=${n//[[:space:]]/}; n=${n#http://}; n=${n#https://}; n=${n%/}; n=${n%.duckdns.org}
  [[ $n =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || return 1
  printf '%s' "$n"
}
# duckdns_no message: in a terminal the question is asked again; unattended, the install stops.
duckdns_no() {
  if [[ $ASSUME_YES == 1 || $HAVE_TTY == 0 ]]; then die "$1"; fi
  warn "$1"
}

# duckdns_setup -> DUCKDNS_SUB, and DUCKDNS_TOK where a token was given. The token is optional: with it this script
# sets the name's address, without it the owner does that on duckdns.org (wait_dns checks it either way). It cannot
# create a name: DuckDNS does that only on its website. After a refusal the questions come again with the last answers
# as defaults.
duckdns_setup() {
  local sub=${DUCKDNS_NAME:-} token=${DUCKDNS_TOKEN:-} answer keep
  say "  Create the name on https://www.duckdns.org first (sign in, then \"add domain\"), or use one you have there."
  while :; do
    ask "Your DuckDNS name (e.g. myserver for myserver.duckdns.org)" "$sub"
    if ! answer=$(duckdns_name "$REPLY"); then
      duckdns_no "'$REPLY' is not a DuckDNS name: it is one from the \"domains\" list on duckdns.org, not your email."
      continue
    fi
    sub=$answer
    say ""
    say "  The DuckDNS token is optional. It is only used to set the address of $sub.duckdns.org for you:"
    say "    - now, to $NODE_PUBLIC_IP;"
    say "    - later, if this server's address changes and you let the script follow it (asked further on). Only then"
    say "      is the token saved, in $DS_DIR/.env, which only root can read."
    say "  Without it, you set the address on duckdns.org yourself. The token is shown there after you sign in."
    if [[ -n $token ]]; then keep="Enter keeps the one you gave"; else keep="Enter to go on without it"; fi
    ask_opt "DuckDNS token (optional, not shown; $keep)" "$token" 1
    token=${REPLY//[[:space:]]/}
    if [[ -z $token ]]; then
      if ! resolve_a "$sub.duckdns.org" | grep -qxF "$NODE_PUBLIC_IP"; then
        warn "Set the \"current ip\" of $sub to $NODE_PUBLIC_IP on duckdns.org now."
      fi
      break
    fi
    if [[ ! $token =~ ^[A-Za-z0-9-]+$ ]]; then token=""; duckdns_no "That is not a DuckDNS token."; continue; fi
    answer=$(curl -fsS --max-time 10 "https://www.duckdns.org/update?domains=$sub&token=$token&ip=$NODE_PUBLIC_IP" || true)
    case $answer in
      OK) ok "$sub.duckdns.org now points at $NODE_PUBLIC_IP"; break ;;
      KO)
        # The token may be the wrong part: it is asked for again, and Enter then goes on without one.
        token=""
        duckdns_no "DuckDNS refused: $sub is not in this account's \"domains\" list, or the token is wrong. Check both on duckdns.org." ;;
      *) duckdns_no "DuckDNS did not answer. Try again, or go on without the token." ;;
    esac
  done
  DUCKDNS_SUB=$sub DUCKDNS_TOK=$token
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

  local base="" kind=$REPLY n gw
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
      duckdns_setup
      base="$DUCKDNS_SUB.duckdns.org"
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
        if ufw delete allow "$SWARM_PORT/tcp" >/dev/null 2>&1; then
          firewall_forget ufw "$SWARM_PORT/tcp"
          history_log "ufw: closed TCP $SWARM_PORT (no longer used)"
        fi
      fi
      if ! ufw status 2>/dev/null | grep -qE "^$SWARM_PORT(/udp)? +ALLOW"; then
        if ufw allow "$SWARM_PORT/udp" >/dev/null 2>&1; then
          firewall_record ufw "$SWARM_PORT/udp"
          history_log "ufw: opened UDP $SWARM_PORT (release swarm)"
        fi
      fi
    fi
    return 0
  fi
  command -v iptables >/dev/null || return 0
  iptables -C INPUT -p tcp --dport 7881 -j ACCEPT 2>/dev/null || return 0
  local changed=0
  if iptables -C INPUT -p tcp --dport "$SWARM_PORT" -j ACCEPT 2>/dev/null; then
    if iptables -D INPUT -p tcp --dport "$SWARM_PORT" -j ACCEPT 2>/dev/null; then
      changed=1; firewall_forget iptables tcp "$SWARM_PORT"
    fi
  fi
  if ! iptables -C INPUT -p udp --dport "$SWARM_PORT" -j ACCEPT 2>/dev/null; then
    if iptables -I INPUT 1 -p udp --dport "$SWARM_PORT" -j ACCEPT 2>/dev/null; then
      changed=1; firewall_record iptables udp "$SWARM_PORT"
    fi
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
      # Only a rule that was not there is added and remembered: uninstall.sh closes those and no others.
      while IFS= read -r r; do
        if ufw_has "$r"; then continue; fi
        ufw allow "$r" >/dev/null
        firewall_record ufw "$r"
      done < <(firewall_rules)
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
    if iptables -C INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null; then continue; fi
    iptables -I INPUT 1 -p "$proto" --dport "$port" -j ACCEPT
    firewall_record iptables "$proto" "$port"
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
      if [[ $DOMAIN_KIND == 3 && -z $DUCKDNS_TOK ]]; then
        warn "Without the DuckDNS token the name is not moved: after a change, update it on duckdns.org yourself."
      elif [[ $DOMAIN_KIND == 1 && -z $CLOUDFLARE_TOKEN ]]; then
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
    # A part the script names by digest gets no line, so that its version comes with the script; another image does.
    local c ref
    for c in "${COMPONENTS[@]}"; do
      ref=$(comp_ref "$c")
      if [[ $ref == *@* && $ref == "$(comp_default "$c")" ]]; then continue; fi
      echo "DISTORTION_IMAGE_$(comp_var "$c")=$ref"
    done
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
    echo "DISTORTION_BUFFER_MEM_MB=$DISTORTION_BUFFER_MEM_MB"
    echo "DISTORTION_BUFFER_QUEUE_MB=$DISTORTION_BUFFER_QUEUE_MB"
    # Traffic limits; changed with: distortion traffic set | off
    echo "DISTORTION_TRAFFIC_MONTH_GB=$DISTORTION_TRAFFIC_MONTH_GB"
    echo "DISTORTION_TRAFFIC_DAY_GB=$DISTORTION_TRAFFIC_DAY_GB"
    echo "DISTORTION_TRAFFIC_COUNT=$DISTORTION_TRAFFIC_COUNT"
    echo "DISTORTION_TRAFFIC_RESET_DAY=$DISTORTION_TRAFFIC_RESET_DAY"
    echo "DISTORTION_TRAFFIC_IFACE=$DISTORTION_TRAFFIC_IFACE"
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
  say "  Images    $DS_IMAGE_BASE/distortion-{gateway,p2p,external-integrations,buffer}:$DS_TAG"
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
  env_drop_images
  mkdir -p "$DS_DIR/config"
  chmod 755 "$DS_DIR/config"
  render_livekit
  if [[ $DISTORTION_TLS == caddy ]]; then render_caddy; else rm -f "$DS_DIR/config/caddy.yaml"; fi
  render_compose
}

# write_config file mode <content: a file of the configuration is replaced only by a new one that was written in full.
# 1, with the file as it was, when it could not be: some callers run where `set -e` does not apply.
write_config() {
  local f="$DS_DIR/$1"
  if ! { cat >"$f.new" && chmod "$2" "$f.new" && mv "$f.new" "$f"; }; then
    rm -f -- "$f.new"
    return 1
  fi
}

# config_sum livekit|caddy -> the SHA-256 of its file. LiveKit and Caddy read their file only when they start, so the
# sum stands in a label of the service in compose.yml: `docker compose up` starts the part again when its file is
# another one, and leaves it alone when it is not.
config_sum() { file_sum "$DS_DIR/config/$1.yaml"; }

render_livekit() {
  local key=${LIVEKIT_KEYS%%:*} ice_lite=true
  if [[ ${RTC_BEHIND_NAT:-$BEHIND_NAT} == 1 ]]; then ice_lite=false; fi
  write_config config/livekit.yaml 644 <<EOF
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
  # To send a packet again that a listener lost, LiveKit keeps the last second of each track, up to these numbers of
  # packets. A sharp screen share has some 1600 packets in a second; LiveKit's own limit for video is 500.
  packet_buffer_size_video: 4000
  packet_buffer_size_audio: 500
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
  write_config config/caddy.yaml 644 <<EOF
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
  # (turned on and its image pinned). It never waits for it: with the buffer down it answers 503 for buffered streams.
  local buffer_env="" buffer_net="" buffer_service=""
  # GIFs, stickers and sounds from links: the gateway is pointed at the external-integrations service, and joins its
  # network (`gifs`), only while that service can run (its image is pinned). Without the service the gateway shows no
  # GIFs and works otherwise; an older gateway image ignores the line and serves GIFs itself, from the same folder.
  local gifs_env="" gifs_net="" gifs_service
  gifs_service=$(gifs_service_yaml)
  if comp_enabled external-integrations; then
    gifs_env="      Gifs__ServiceUrl: http://external-integrations:8098
"
    gifs_net=", gifs"
  fi
  if comp_enabled buffer; then
    buffer_env="      BufferedShare__ServiceUrl: http://buffer:8097
"
    buffer_net=", buffer"
  fi
  if comp_wanted buffer; then buffer_service=$(buffer_service_yaml); fi
  local livekit_sum caddy_sum=""
  livekit_sum=$(config_sum livekit) || return 1
  if [[ $DISTORTION_TLS == caddy ]]; then caddy_sum=$(config_sum caddy) || return 1; fi
  write_config compose.yml 600 <<EOF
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
      # The traffic limits (distortion traffic): what holds now, written by the host every minute.
      Traffic__StateFile: /app/traffic/state.json
${gifs_env}${buffer_env}      Network__TrustedProxies__0: 172.16.0.0/12
    volumes:
      - $DS_DIR/data/gateway:/app/data
      - $DS_DIR/secrets:/app/secrets
      - $DS_DIR/claims:/app/claims
      - $DS_DIR/$TRAFFIC_DIR_NAME:/app/traffic:ro
$hosts
    ports:
$binds
    cap_drop: [ALL]
    security_opt: [no-new-privileges:true]
    logging: *logging
    networks: [default, chat, keyholder$gifs_net$buffer_net]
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
      # The traffic limits: while one is reached the release swarm gives other servers nothing.
      P2p__TrafficStateFile: /traffic/state.json
      # Client mirror (Stable desktop releases spread peer to peer): current and previous release of each platform,
      # about 0.4 GB today; older blobs are deleted on every pass.
      P2p__Updates__MaxBytes: "1073741824"
      # The release swarm (servers pass a new client on to each other by BitTorrent): at most 20 GiB sent a day.
$swarm_env
      Network__TrustedProxies__0: 172.16.0.0/12
${swarm_ports}    volumes:
      - $DS_DIR/data/p2p:/data
      - $DS_DIR/$TRAFFIC_DIR_NAME:/traffic:ro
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

$gifs_service

  livekit:
    image: \${PIN_LIVEKIT:?run distortion update}
    container_name: distortion-livekit
    restart: unless-stopped
    stop_grace_period: 60s
    network_mode: host
    # The sum of config/livekit.yaml: LiveKit reads that file only when it starts, and another sum starts it again.
    labels:
      distortion.livekit-yaml: "$livekit_sum"
    # Calls come first on a small host: memory.low keeps LiveKit's pages resident instead of evicted and re-read
    # mid-call, and cpu.weight ~5x every other container lets media go first when the host is busy.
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
    # The sum of config/caddy.yaml, as for LiveKit.
    labels:
      distortion.caddy-yaml: "$caddy_sum"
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
  # Gateway <-> external-integrations only: the service believes whoever reaches it.
  gifs:
    internal: true
  # Gateway <-> buffer only (made only while the buffer runs).
  buffer:
    internal: true
EOF
}

# The external-integrations service: GIFs and stickers (the providers, each person's library and the shared files) and
# the download services for sounds from links. It was called gifs until 2026-12-30. Only the gateway
# reaches it (the `gifs` network); it reaches the GIF providers through `default`. Its folder is the one the
# gateway kept GIFs in, so nothing is moved and the snapshots of data/gateway keep covering it; same user (1654).
gifs_service_yaml() {
  cat <<EOF
  external-integrations:
    # PIN_GIFS: images.env as an older script left it, until the next update writes it again.
    image: \${PIN_EXTERNAL_INTEGRATIONS:-\${PIN_GIFS:-none}}
    profiles: [external-integrations]
    container_name: distortion-external-integrations
    restart: unless-stopped
    environment:
      Gifs__GifsDir: /data
      Gifs__Listen: 0.0.0.0:8098
    volumes:
      - $DS_DIR/data/gateway/gifs:/data
    read_only: true
    tmpfs:
      - /tmp:size=8m,mode=1777
    cap_drop: [ALL]
    security_opt: [no-new-privileges:true]
    mem_limit: 256m
    memswap_limit: 256m
    pids_limit: 128
    logging: *logging
    networks: [gifs, default]
EOF
}

prepare_dirs() {
  local d
  for d in data/gateway data/gateway/gifs data/relay data/keyholder data/p2p data/caddy "$BUFFER_DIR_NAME" "$TRAFFIC_DIR_NAME" secrets claims snapshots state config; do
    mkdir -p "$DS_DIR/$d"
  done
  # The gateway and the key holder run as uid 1654: claims/ is the one folder they share.
  chown 1654:1654 "$DS_DIR/data/gateway" "$DS_DIR/secrets" "$DS_DIR/claims" "$DS_DIR/data/keyholder"
  # The external-integrations service runs as the gateway's user, on the folder the gateway kept GIFs in (it
  # may hold files already).
  chown 1654:1654 "$DS_DIR/data/gateway/gifs"
  chown 1000:1000 "$DS_DIR/data/relay"
  chown 10001:10001 "$DS_DIR/data/p2p"
  # The buffer (uid 10001) keeps the encrypted pieces of buffered streams in here: nobody else may look.
  chown 10001:10001 "$DS_DIR/$BUFFER_DIR_NAME"
  # The traffic state the gateway and distortion-p2p read: root writes it, they only read (mounted read-only).
  chown 0:0 "$DS_DIR/$TRAFFIC_DIR_NAME"
  chmod 755 "$DS_DIR/$TRAFFIC_DIR_NAME"
  chmod 700 "$DS_DIR/secrets" "$DS_DIR/claims" "$DS_DIR/data/keyholder" "$DS_DIR/snapshots" "$DS_DIR/state" \
    "$DS_DIR/$BUFFER_DIR_NAME"
}

# ================================================================ buffered streaming (optional)

# A person who shares their screen as "Buffered" uploads it in short encrypted pieces. The buffer service keeps them
# in the disk space the owner dedicated to it, the oldest making room for the newest, and viewers watch with a short
# delay: no freezes on a poor connection, and they can rewind. The server holds no key to the pieces and deletes a
# stream's pieces when it ends. It runs only where the owner turned it on and the server passed the checks below.
# Disk is dedicated in whole GiB (kept in .env as MiB); memory is counted in MiB.
BUFFER_DIR_NAME=data/buffer
BUFFER_PROBE_MB=256                # the write test: this many MiB, written and synced, twice
BUFFER_MIN_MBS=20                  # the slowest disk, in MB/s, that gets the feature
BUFFER_BLOB_KB=4194304             # the gateway's budget for chat files (Chat__BlobTotalQuotaBytes)
BUFFER_MIRROR_KB=1048576           # the client mirror's budget (P2p__Updates__MaxBytes)
BUFFER_MIN_FREE_BYTES=1073741824   # the free space the service itself always leaves on the disk (Buffer__MinFreeBytes)
# Where the checks read; the tests point them elsewhere.
BUFFER_MEMINFO=/proc/meminfo
BUFFER_CGROUP=/sys/fs/cgroup
BUFFER_UNQUALIFIED="This server is not qualified for buffered streaming: it does not have enough free disk space. Free some space and run the installer again to add buffered streaming."
BUFFER_LOW_MEMORY="Little memory is free, so buffered streams will mostly be read from disk and may skip when the disk is slow."
# What buffer_check found: why not (BUF_WHY; BUF_SILENT=1 where the installer's offer says nothing), or the mount
# and the free space. What buffer_choose settled on: the GiB, the memory limit and the write-behind queue in MiB.
# What buffer_read got from the running service.
BUF_WHY="" BUF_SILENT=0 BUF_MOUNT="" BUF_FREE_GB=0 BUF_FREE_MB=0
BUF_GB="" BUF_MEM_MB="" BUF_QUEUE_MB="" BUF_MEM_LOW=0
BUF_JSON="" BUF_STATE=""

# tenths n -> 21.6, or 9 when the tenth is zero (n is the value times ten)
tenths() { if (($1 % 10 == 0)); then printf '%s' $(($1 / 10)); else printf '%s.%s' $(($1 / 10)) $(($1 % 10)); fi; }
# mb_text MiB -> 512 MiB, 1.6 GiB
mb_text() { if (($1 < 1024)); then printf '%s MiB' "$1"; else printf '%s GiB' "$(tenths $(($1 * 10 / 1024)))"; fi; }
# bytes_text bytes -> 512 MiB, 1.2 GiB
bytes_text() {
  if (($1 < 1073741824)); then printf '%s MiB' $(($1 / 1048576)); else printf '%s GiB' "$(tenths $(($1 * 10 / 1073741824)))"; fi
}
# span_text seconds -> 45 s, 12 min, 2 h 5 min
span_text() {
  if (($1 < 120)); then printf '%s s' "$1"
  elif (($1 < 7200)); then printf '%s min' $(($1 / 60))
  else printf '%s h %s min' $(($1 / 3600)) $(($1 % 3600 / 60)); fi
}
buffer_summary() {
  printf '%s GiB of disk in %s, up to %s of memory' $((DISTORTION_BUFFER_MB / 1024)) "$DS_DIR/$BUFFER_DIR_NAME" \
    "$(mb_text "$DISTORTION_BUFFER_MEM_MB")"
}

# ---- what the checks read: one small function each

# mem_kb MemAvailable -> kB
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
# Docker bounds a container's memory through cgroup v2.
cgroup_v2() { [[ -f $BUFFER_CGROUP/cgroup.controllers ]]; }
# virt_kind -> kvm, lxc, openvz, none, …
virt_kind() { systemd-detect-virt 2>/dev/null || true; }
# dir_fs dir -> the type of the filesystem the folder is on; dir_source -> its device; dir_mount -> where it is mounted
dir_fs() { findmnt -n -o FSTYPE -T "$1" 2>/dev/null || true; }
dir_source() { findmnt -n -o SOURCE -T "$1" 2>/dev/null || true; }
dir_mount() { findmnt -n -o TARGET -T "$1" 2>/dev/null || true; }
dir_free_kb() { { df -Pk "$1" 2>/dev/null || true; } | awk 'NR == 2 {v = $4} END {print v + 0}'; }
# used_kb path… -> kB they take together; a path that is not there takes none
used_kb() { { du -sk "$@" 2>/dev/null || true; } | awk '{s += $1} END {print s + 0}'; }
# source_is_mmc device -> 0 when it is an SD card or eMMC, or sits on one (a partition, LVM, LUKS). btrfs names its
# source with the subvolume after it (/dev/mmcblk0p2[/@]): the device is what stands before the bracket.
source_is_mmc() {
  local dev=${1%%\[*}
  if [[ ${dev##*/} == mmcblk* ]]; then return 0; fi
  [[ $(lsblk -nso NAME "$dev" 2>/dev/null || true) == *mmcblk* ]]
}
# Filesystems that streams do not belong on: the network, FUSE, and memory dressed as a disk.
buffer_bad_fs() {
  case $1 in
    nfs*|cifs|smb*|fuse*|9p|ceph|glusterfs|lustre|afs|ncpfs|davfs*|virtiofs|vboxsf|tmpfs|ramfs) return 0 ;;
    *) return 1 ;;
  esac
}

# probe_dir_ok device -> 0 when the folder the shell stands in is one the write test just made: root's, open to
# nobody else, empty, and on that device.
probe_dir_ok() { [[ $(stat -c '%u %a %d' . 2>/dev/null) == "0 700 $1" && -z $(ls -A . 2>/dev/null) ]]; }

# write_probe dir -> MB/s the folder's disk takes: $BUFFER_PROBE_MB MiB written and synced to the disk, twice, the
# worse result. The data is one random block repeated, so a disk that compresses cannot flatter itself. It runs at
# low I/O and CPU priority. Nothing when it could not run.
# A pass is given the time a disk at $BUFFER_MIN_MBS MB/s needs for it, and 5 s more. One that is not done by then
# is cut off: the disk is too slow whatever the rest would show, the result is what it took until then, and the
# second pass is not run. So the test never takes much longer than half a minute.
# The buffer's folder belongs to the container's user, and this runs as root: it never writes to a name that user
# could have put there. It writes in a folder of its own that only root can enter, with a random name, beside the
# buffer's folder (the same filesystem), to a file made there with a random name, and never through a link. Only
# where the buffer's folder is a mount of its own does that folder go inside it, where the container's user could
# swap the name for a link to somewhere else. So the test steps into its folder once, checks that it stands in what
# it made (probe_dir_ok) and writes by names relative to that: a name swapped afterwards leads it nowhere. What an
# earlier test left behind (one that was killed) is deleted first, and this one's files are gone when it ends,
# however it ends.
write_probe() (
  local dir=$1 parent dev probe block file i start end ms rate worst="" pre=() limit st
  parent=$(dirname -- "$dir")
  dev=$(stat -c %d -- "$dir" 2>/dev/null) || exit 1
  if [[ $dev != "$(stat -c %d -- "$parent" 2>/dev/null)" ]]; then parent=$dir; fi
  rm -rf -- "$parent"/.buffer-probe.* 2>/dev/null || true
  probe=$(mktemp -d "$parent/.buffer-probe.XXXXXXXXXX") || exit 1
  trap 'cd /; rm -rf -- "$probe"' EXIT
  cd -P -- "$probe" 2>/dev/null || exit 1
  probe_dir_ok "$dev" || exit 1
  trap 'rm -f -- ./block.* ./data.*; cd /; rm -rf -- "$probe"' EXIT
  block=$(mktemp ./block.XXXXXXXXXX) || exit 1
  head -c 1048576 /dev/urandom >"$block" || exit 1
  if command -v ionice >/dev/null; then pre+=(ionice -c2 -n7); fi
  if command -v nice >/dev/null; then pre+=(nice -n 19); fi
  limit=$((BUFFER_PROBE_MB * 1048576 / (BUFFER_MIN_MBS * 1000000) + 5))
  for _ in 1 2; do
    file=$(mktemp ./data.XXXXXXXXXX) || exit 1
    start=$(date +%s%N)
    st=0
    for ((i = 0; i < BUFFER_PROBE_MB; i++)); do cat "$block"; done 2>/dev/null |
      "${pre[@]}" timeout -k 5 "$limit" dd of="$file" bs=1M iflag=fullblock oflag=nofollow conv=fdatasync status=none 2>/dev/null || st=$?
    end=$(date +%s%N)
    ms=$(((end - start) / 1000000))
    if ((ms < 1)); then ms=1; fi
    if ((st == 124 || st == 137)); then
      # Cut off: what reached the file until then, as MB a second.
      printf '%s' $(($(stat -c %s -- "$file" 2>/dev/null || echo 0) / (ms * 1000)))
      exit 0
    fi
    ((st == 0)) || exit 1
    # MiB written, as MB (1000 x 1000 bytes) a second.
    rate=$((BUFFER_PROBE_MB * 1048576 / (ms * 1000)))
    if [[ -z $worst ]] || ((rate < worst)); then worst=$rate; fi
    rm -f -- "$file"
  done
  printf '%s' "$worst"
)

# buffer_free_kb -> the kB of the buffer's disk that streams may be given: what is free there, plus what the buffer
# holds now (its own room), less a reserve: 2 GiB for the system, the part of the chat files' and the client mirror's
# budgets that is not filled yet, and what take_snapshot asks for the next copy of the data. Negative when the
# reserve is larger than what is free.
buffer_free_kb() {
  local dir="$DS_DIR/$BUFFER_DIR_NAME" free blobs mirror snaps reserve
  free=$(dir_free_kb "$dir")
  if comp_wanted buffer; then free=$((free + $(used_kb "$dir"))); fi
  blobs=$(used_kb "$DS_DIR/data/gateway/chatblobs"); mirror=$(used_kb "$DS_DIR/data/p2p")
  snaps=$(used_kb "${SNAP_DIRS[@]/#/$DS_DIR/}")
  reserve=$((2097152 + snaps * 12 / 10 + 524288))
  if ((blobs < BUFFER_BLOB_KB)); then reserve=$((reserve + BUFFER_BLOB_KB - blobs)); fi
  if ((mirror < BUFFER_MIRROR_KB)); then reserve=$((reserve + BUFFER_MIRROR_KB - mirror)); fi
  printf '%s' $((free - reserve))
}

# buffer_check probe [quiet] -> 0 when this server may have the feature, with BUF_MOUNT (where the buffer's folder is
# mounted) and BUF_FREE_GB (the whole GiB that may be dedicated; BUF_FREE_MB the same in MiB). 1 with the reason in
# BUF_WHY when it may not; BUF_SILENT=1 marks the reasons the installer's offer does not print (a disk that streams
# do not belong on), `distortion buffer on` prints every one.
#   probe 1: run the write test (never during a call); 0: the cheap checks only (the nightly run)
#   quiet 1: the write test is not announced
# In this order: cgroup v2 (Docker bounds the buffer's memory with it); not an OpenVZ or LXC container; not an SD
# card or eMMC, a network, FUSE or memory filesystem; at least 1 GiB free above the reserve (buffer_free_kb), which
# holds one minute of three streams at the highest bitrate (776 250 000 bytes); no call live; a disk that takes
# $BUFFER_MIN_MBS MB/s.
buffer_check() {
  local probe=$1 quiet=${2:-0} dir="$DS_DIR/$BUFFER_DIR_NAME" fs src virt free rate
  BUF_WHY="" BUF_SILENT=0 BUF_MOUNT="" BUF_FREE_GB=0 BUF_FREE_MB=0
  fs=$(dir_fs "$dir"); src=$(dir_source "$dir"); virt=$(virt_kind)
  if ! cgroup_v2; then
    BUF_WHY="This system runs cgroup v1; Docker needs cgroup v2 to bound the memory of buffered streaming."
    return 1
  fi
  if [[ $virt == openvz || $virt == lxc* ]]; then
    BUF_WHY="This is a container ($virt): its memory is counted by the host, so the memory of buffered streaming cannot be bounded here."
    return 1
  fi
  if source_is_mmc "$src"; then
    BUF_SILENT=1 BUF_WHY="${src:-The disk} is an SD card or eMMC: writing streams to it all day wears it out."
    return 1
  fi
  if buffer_bad_fs "$fs"; then
    BUF_SILENT=1 BUF_WHY="$dir is on $fs, which is a network, FUSE or memory filesystem."
    return 1
  fi
  free=$(buffer_free_kb)
  if ((free > 0)); then BUF_FREE_MB=$((free / 1024)); fi
  if ((free < 1048576)); then BUF_WHY=$BUFFER_UNQUALIFIED; return 1; fi
  BUF_FREE_GB=$((free / 1048576))
  BUF_MOUNT=$(dir_mount "$dir")
  [[ -n $BUF_MOUNT ]] || BUF_MOUNT=$dir
  [[ $probe == 1 ]] || return 0
  if livekit_busy; then
    BUF_WHY="A call is live, and the disk's write test does not run during a call. Run the installer again, or 'sudo distortion buffer on', after the call."
    return 1
  fi
  if [[ $quiet != 1 ]]; then say "  Testing how fast the disk takes writes (2 x $BUFFER_PROBE_MB MiB; a few seconds) …"; fi
  rate=$(write_probe "$dir") || rate=""
  if [[ -z $rate ]]; then
    BUF_SILENT=1 BUF_WHY="The write test could not run beside $dir."
    return 1
  fi
  if ((rate < BUFFER_MIN_MBS)); then
    BUF_SILENT=1 BUF_WHY="The disk took $rate MB/s in the write test; $BUFFER_MIN_MBS MB/s are needed."
    return 1
  fi
}

# buffer_avail_mb -> the MiB of memory nothing uses now (MemAvailable), lowered to this machine's own limit where it
# is a container that has one
buffer_avail_mb() {
  local avail limit
  avail=$(mem_kb MemAvailable); limit=$(cgroup_mem_max)
  if [[ -n $limit ]] && ((limit < avail)); then avail=$limit; fi
  printf '%s' $((avail / 1024))
}

# buffer_memory unused dedicated [given]: the buffer's memory, all in whole MiB, from the memory nothing uses and the
# disk that was dedicated. Sets BUF_MEM_MB (the container's limit), BUF_QUEUE_MB (the service's write-behind queue:
# segments it has acknowledged and not yet written) and BUF_MEM_LOW (1 under 640 MiB: the caller says so).
#   base  = 80 % of the unused memory (or `given`, BUFFER_MEM_MB, in its place), at most dedicated + 256: caching
#           more than is stored is pointless
#   limit = base, at least 256
#   queue = a quarter of base, from 32 to 128. Of base, not of the limit: the queue is memory the kernel cannot take
#           back, so with 100 MiB unused it is 32 and not the 64 a quarter of the raised limit would give
# 640 = the 512 MiB that keep about 30 s of three streams in memory, plus the 128 MiB queue. Nothing is refused for
# memory: under it the feature runs with a smaller queue and reads more from the disk.
buffer_memory() {
  local base=$(($1 * 80 / 100)) top=$(($2 + 256)) queue
  if [[ -n ${3:-} ]]; then base=$3; fi
  if ((base > top)); then base=$top; fi
  queue=$((base / 4))
  if ((queue > 128)); then queue=128; fi
  if ((queue < 32)); then queue=32; fi
  if ((base < 256)); then base=256; fi
  BUF_MEM_MB=$base BUF_QUEUE_MB=$queue BUF_MEM_LOW=0
  if ((base < 640)); then BUF_MEM_LOW=1; fi
}

# buffer_no strict message: a wish that cannot be met. `distortion buffer on` stops; the installer goes on without.
buffer_no() {
  BUF_WHY=$2
  if [[ $1 == 1 ]]; then die "$2"; fi
  warn "$2 Buffered streaming stays off."
}

buffer_intro() {
  say "  Buffered streaming lets people share their screen with a short delay, so it does not freeze on a poor"
  say "  connection, and viewers can rewind. This server stores only encrypted pieces it does not hold the key to,"
  say "  and deletes them when the stream ends."
  say ""
}

buffer_gb_ok() { [[ $1 =~ ^[1-9][0-9]{0,6}$ ]] && (($1 <= BUF_FREE_GB)); }

# buffer_choose strict -> 0 with BUF_GB, BUF_MEM_MB and BUF_QUEUE_MB settled; 1, with the reason in BUF_WHY, when a
# variable does not fit. After buffer_check passed. There is one question: how much of the disk streams may use, in
# whole GiB from 1 to what is free, proposing half of it. --yes takes the proposal; BUFFER_GB answers it outright.
# The memory is measured, never asked (buffer_memory); BUFFER_MEM_MB gives it in place of the measurement.
#   strict 1 (`distortion buffer on`): a variable that does not fit stops the command
#   strict 0 (the installer): it warns and the install goes on without the feature
buffer_choose() {
  local strict=$1 given=${BUFFER_GB:-} mem=${BUFFER_MEM_MB:-} proposal=$((BUF_FREE_GB / 2)) asking=0
  BUF_WHY=""
  if ((proposal < 1)); then proposal=1; fi
  if [[ $ASSUME_YES == 0 && $HAVE_TTY == 1 ]]; then asking=1; fi
  if [[ -n $mem ]] && { ! [[ $mem =~ ^[1-9][0-9]{2,6}$ ]] || ((mem < 256)); }; then
    buffer_no "$strict" "BUFFER_MEM_MB is a number of MiB, 256 or more, not '$mem'."; return 1
  fi
  if [[ -n $given ]]; then
    if ! buffer_gb_ok "$given"; then
      buffer_no "$strict" "BUFFER_GB is a whole number of GiB from 1 to $BUF_FREE_GB (what is free on $BUF_MOUNT), not '$given'."; return 1
    fi
    BUF_GB=$given
  else
    while :; do
      ask "Buffered streams are kept on $BUF_MOUNT ($BUF_FREE_GB GiB free). How much of it may they use, in GiB?" "$proposal"
      if buffer_gb_ok "$REPLY"; then BUF_GB=$REPLY; break; fi
      if [[ $asking == 0 ]]; then buffer_no "$strict" "The amount is a whole number of GiB from 1 to $BUF_FREE_GB, not '$REPLY'."; return 1; fi
      warn "The amount is a whole number of GiB from 1 to $BUF_FREE_GB."
    done
  fi
  buffer_memory "$(buffer_avail_mb)" $((BUF_GB * 1024)) "$mem"
  if [[ $BUF_MEM_LOW == 1 ]]; then say "  $BUFFER_LOW_MEMORY"; fi
}

# buffer_save: what buffer_choose settled, into .env; "on" last, so a write that fails leaves the feature off.
buffer_save() {
  set_env_key DISTORTION_BUFFER_MB $((BUF_GB * 1024)) &&
    set_env_key DISTORTION_BUFFER_MEM_MB "$BUF_MEM_MB" &&
    set_env_key DISTORTION_BUFFER_QUEUE_MB "$BUF_QUEUE_MB" &&
    set_env_key DISTORTION_BUFFER on
}

# buffer_offer: the installer's step, once the server runs: after the first start on a new server, and when the
# installer is run again on an installed one. Where the feature is on it says so and is done; BUFFER=off declines in
# one line. A server whose disk streams do not belong on is offered nothing and told nothing; the other refusals are
# one line. Then the one question (buffer_choose), and the buffer is started as `distortion buffer on` does. A
# buffer that does not start is off again, with a warning. The installer calls it through buffer_offer_safe.
buffer_offer() {
  local title="Buffered streaming (optional)"
  if comp_wanted buffer; then step "$title"; ok "Chosen before: $(buffer_summary)"; return 0; fi
  case ${BUFFER:-} in
    ""|on) ;;
    off)
      step "$title"
      say "  Off. 'sudo distortion buffer on' checks this server and turns it on later."
      return 0 ;;
    *)
      step "$title"
      warn "BUFFER is on or off, not '$BUFFER'. Buffered streaming stays off."
      return 0 ;;
  esac
  if ! buffer_check 1 1; then
    if [[ $BUF_SILENT == 0 ]]; then step "$title"; say "  $BUF_WHY"; fi
    return 0
  fi
  step "$title"
  buffer_intro
  buffer_choose 0 || return 0
  buffer_start || warn "$BUF_WHY 'sudo distortion buffer on' tries again."
  return 0
}
# buffer_offer_safe: the offer, in a shell of its own, so that nothing in it ends the install: not a step that
# stops, and not a question that gets no answer (Ctrl-D). What it settled is read back from the files.
buffer_offer_safe() {
  (buffer_offer) || true
  load_env
  load_pins
}

# The buffer's part of compose.yml. It is under the profile `buffer`, which dc turns on only when the image is
# pinned; it has no port on the host and no way out: its network is internal and shared with the gateway alone.
# The memory limit is a ceiling, not a reservation: it holds the write-behind queue, and the kernel's cache of what
# viewers read.
buffer_service_yaml() {
  cat <<EOF

  # Buffered streaming: the encrypted pieces of the buffered streams that run, in the space dedicated to them; a
  # stream's pieces go when it ends, and everything at every start. It holds no key, reads no media; the gateway
  # alone talks to it.
  buffer:
    image: \${PIN_BUFFER:-none}
    profiles: [buffer]
    container_name: distortion-buffer
    restart: unless-stopped
    environment:
      Buffer__Listen: 0.0.0.0:8097
      Buffer__Dir: /data
      Buffer__Bytes: "$((DISTORTION_BUFFER_MB * 1048576))"
      Buffer__MinFreeBytes: "$BUFFER_MIN_FREE_BYTES"
      Buffer__WriteBehindBytes: "$((DISTORTION_BUFFER_QUEUE_MB * 1048576))"
    volumes:
      - $DS_DIR/$BUFFER_DIR_NAME:/data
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
    mem_limit: ${DISTORTION_BUFFER_MEM_MB}m
    memswap_limit: ${DISTORTION_BUFFER_MEM_MB}m
    pids_limit: 64
    logging: *logging
    networks: [buffer]
EOF
}

# buffer_wait seconds -> 0 once the buffer's own health check passes (it is ready at once: what an earlier run left
# on the disk is deleted in the background)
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
# json_text key / json_number key < json -> the first value of that key; nothing for null or a key that is not there
json_text() { { grep -o "\"$1\":\"[^\"]*\"" || true; } | awk -F'"' 'NR == 1 {print $4}'; }
json_number() { { grep -o "\"$1\":[0-9][0-9]*" || true; } | awk -F: 'NR == 1 {print $2}'; }
# The status (version 2) is one object: the service's own fields, `io` (the disk's figures, whose names are its
# own) and `streams`, a list of flat objects. buffer_json_top -> the status without the list, so that a stream's
# `state` is never read for the service's. buffer_json_streams -> one stream's object a line.
buffer_json_top() {
  local json=$BUF_JSON rest
  if [[ $json == *'"streams":['* ]]; then
    rest=${json#*\"streams\":\[}
    json="${json%%\"streams\":\[*}${rest#*\]}"
  fi
  printf '%s' "$json"
}
buffer_json_streams() {
  local json=$BUF_JSON
  [[ $json == *'"streams":['* ]] || return 0
  json=${json#*\"streams\":\[}
  { grep -o '{[^{}]*}' <<<"${json%%\]*}" || true; }
}

# buffer_read -> BUF_STATE: "ok" when the service takes new streams, else what is wrong; BUF_JSON: its status, empty
# when it gave none this script reads
buffer_read() {
  local top
  BUF_JSON=""
  if [[ -z $(comp_pin buffer) ]]; then BUF_STATE='off for now: it could not be started (distortion update tries again)'; return 0; fi
  if [[ $(docker inspect -f '{{.State.Status}}' distortion-buffer 2>/dev/null) != running ]]; then
    BUF_STATE='not running (docker logs distortion-buffer)'; return 0
  fi
  BUF_JSON=$(buffer_status_json) || BUF_JSON=""
  top=$(buffer_json_top)
  if [[ $(json_number v <<<"$top") != 2 ]]; then BUF_JSON=""; BUF_STATE='running, but its status did not answer'; return 0; fi
  case $(json_text state <<<"$top") in
    ok) BUF_STATE=ok ;;
    refusing) BUF_STATE="refusing new streams: $(json_text reason <<<"$top")" ;;
    *) BUF_JSON=""; BUF_STATE='running, but its status did not answer' ;;
  esac
}

# buffer_status_line -> the one line of `distortion status`
buffer_status_line() {
  local used streams=()
  buffer_read
  if [[ -z $BUF_JSON ]]; then
    printf 'Buffered streaming: %s GiB of disk; %s' $((DISTORTION_BUFFER_MB / 1024)) "$BUF_STATE"; return 0
  fi
  used=$(json_number usedBytes <<<"$(buffer_json_top)")
  mapfile -t streams < <(buffer_json_streams)
  printf 'Buffered streaming: %s GiB of disk, %s GiB in use, %s streams; %s' $((DISTORTION_BUFFER_MB / 1024)) \
    "$(tenths $((${used:-0} * 10 / 1073741824)))" "${#streams[@]}" "$BUF_STATE"
}

# buffer_show: `distortion buffer status`. What was dedicated, what the service says of itself, each stream, and
# the disk's figures: how far the disk is behind, and what was lost to a disk that did not keep up or refused.
buffer_show() {
  step "Buffered streaming"
  if ! comp_wanted buffer; then
    if [[ $DISTORTION_BUFFER == on ]]; then
      warn "Off: the DISTORTION_BUFFER_ values in $DS_DIR/.env are not valid."
    fi
    say "  Off. 'sudo distortion buffer on' checks this server and turns it on."
    return 0
  fi
  local top used line state bytes from to running=0 finishing=0 lines=() queue oldest slow dropped errors
  buffer_read
  top=$(buffer_json_top)
  used=$(json_number usedBytes <<<"$top")
  if [[ -n $BUF_JSON ]]; then
    say "  Disk space  $((DISTORTION_BUFFER_MB / 1024)) GiB dedicated in $DS_DIR/$BUFFER_DIR_NAME, $(bytes_text "${used:-0}") in use"
  else
    say "  Disk space  $((DISTORTION_BUFFER_MB / 1024)) GiB dedicated in $DS_DIR/$BUFFER_DIR_NAME"
  fi
  say "  Memory      up to $(mb_text "$DISTORTION_BUFFER_MEM_MB"); up to $DISTORTION_BUFFER_QUEUE_MB MiB of it wait to be written to the disk"
  if [[ $BUF_STATE == ok ]]; then ok "The service: ok"; else warn "The service: $BUF_STATE"; fi
  if [[ -n $BUF_JSON ]]; then
    while IFS= read -r line; do
      [[ -n $line ]] || continue
      state=$(json_text state <<<"$line"); bytes=$(json_number bytes <<<"$line")
      from=$(json_number storedStartUs <<<"$line"); to=$(json_number storedEndUs <<<"$line")
      if [[ $state == finishing ]]; then finishing=$((finishing + 1)); else state=running; running=$((running + 1)); fi
      lines+=("$(printf '%-10s %s, %s stored' "$state" "$(bytes_text "${bytes:-0}")" "$(span_text $(((${to:-0} - ${from:-0}) / 1000000)))")")
    done < <(buffer_json_streams)
    say "  Streams     $running running, $finishing finishing"
    for line in "${lines[@]}"; do say "    $line"; done
    queue=$(json_number queueBytes <<<"$top"); oldest=$(json_number oldestQueuedMs <<<"$top")
    slow=$(json_number writeMsMax60 <<<"$top"); dropped=$(json_number droppedSegments <<<"$top")
    errors=$(json_number writeErrors <<<"$top")
    say "  Disk: $(((${queue:-0} + 1048575) / 1048576)) MiB waiting to be written, the oldest for $((${oldest:-0} / 1000)) s; slowest write in the last minute ${slow:-0} ms."
    if ((${dropped:-0} > 0)); then
      warn "The disk did not keep up: $dropped parts of streams were lost since the service started. Viewers who were behind saw them skip."
    fi
    if ((${errors:-0} > 0)); then warn "$errors writes to the disk failed since the service started."; fi
  fi
  if [[ $DISTORTION_TLS == external ]]; then
    say ""
    say "  ${B}Your reverse proxy must accept request bodies of 16 MiB on $GATEWAY_DOMAIN${R} (the pieces of a stream are"
    say "  uploaded through it). nginx: client_max_body_size 16m; Caddy and Traefik have no limit unless you set one."
    say "  With a smaller limit buffered streams start and then show gaps."
  fi
}

# buffer_wipe: deletes what the buffer and the write test made in the buffer's folder (shares, .trash and
# .buffer-probe.*) and nothing else: the folder may be a disk of its own that holds other files.
buffer_wipe() {
  local dir="${DS_DIR:?}/$BUFFER_DIR_NAME"
  [[ -d $dir ]] || return 0
  rm -rf -- "$dir/shares" "$dir/.trash" "$dir"/.buffer-probe.* 2>/dev/null || true
}

# buffer_tidy: what the buffer left on the disk is deleted once the feature is off. (The service empties its folder
# only when it starts on it.)
buffer_tidy() {
  if comp_wanted buffer; then return 0; fi
  buffer_wipe
}

# buffer_remove: the container, what it held, the setting and the pin; then the gateway without the buffer. The
# folder stays, without what the buffer held: it may be a disk of its own mounted there, which cannot be removed,
# and nothing about the files may keep the setting from being turned off.
buffer_remove() {
  local c
  # shellcheck disable=SC2034 # read through write_pins' name reference
  local -A pins=()
  docker rm -f distortion-buffer >/dev/null 2>&1 || true
  buffer_wipe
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

# buffer_start: turns the buffer on with what buffer_choose settled, on a server that runs. The image first: the
# setting is written only once the buffer can really run. The gateway restarts once. 0 when it is on. 1, with the
# reason in BUF_WHY, when the image could not be found or downloaded (nothing was changed) or the buffer did not
# start (it is removed again): the server runs as before either way.
# A buffer that already has an image keeps it: changing the amount is not an update. Only a server without one (or
# with one that failed here) looks for the newest.
buffer_start() {
  local pin c newest
  # shellcheck disable=SC2034 # read through write_pins' name reference
  local -A pins=()
  pin=$(comp_pin buffer)
  if [[ -n $pin ]] && ! quarantined "$pin"; then
    # The image this server runs: downloaded only if Docker no longer has it.
    if ! docker image inspect "$pin" >/dev/null 2>&1 && ! pull "$pin"; then
      BUF_WHY="Could not download $pin. Nothing was changed."; return 1
    fi
  else
    step "Downloading"
    if ! pin=$(target_pin buffer 2>/dev/null); then BUF_WHY="Could not find $(comp_ref buffer). Nothing was changed."; return 1; fi
    if quarantined "$pin"; then
      BUF_WHY="The newest buffer image did not start on this server after an update; a newer one is needed. Nothing was changed."; return 1
    fi
    if ! pull "$pin"; then BUF_WHY="Could not download $pin. Nothing was changed."; return 1; fi
    ok "buffer"
  fi
  # The question and the download took time: a call that started since is not cut off by the gateway's restart.
  if [[ $NOW == 0 ]] && livekit_busy; then
    BUF_WHY="A call started meanwhile, and turning buffered streaming on restarts the gateway. Nothing was changed."
    return 1
  fi
  for c in "${COMPONENTS[@]}"; do pins[$c]=$(comp_pin "$c"); done
  pins[buffer]=$pin
  # Under the installer's offer `set -e` does not apply in here: the two writes are checked by hand. A pin without
  # the setting turns nothing on.
  if ! write_pins pins || ! buffer_save; then
    load_pins
    BUF_WHY="The settings could not be written in $DS_DIR (is the disk full?)."
    return 1
  fi
  load_pins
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
  wait_healthy 120 || warn "Not every service is healthy yet: $(unhealthy_list)"
  ok "Buffered streaming is on: $(buffer_summary)."
  history_log "buffered streaming on: $(buffer_summary)"
  if [[ $DISTORTION_TLS == external ]]; then
    warn "Your reverse proxy must accept request bodies of 16 MiB on $GATEWAY_DOMAIN (nginx: client_max_body_size 16m)."
  fi
  # Only the buffer's image is chosen here; a gateway from before buffered streaming does not offer it. A lookup
  # that fails says nothing more.
  if newest=$(target_pin gateway 2>/dev/null) && [[ $newest != "$(comp_pin gateway)" ]]; then
    warn "This server's gateway is not the newest: run 'sudo distortion update' so that it offers buffered streaming."
  else
    say "  People are offered Buffered in the app once they sign in again or restart it."
  fi
}

# buffer_on: `distortion buffer on`. The operator typed it, so every refusal says why. Run where the feature is on,
# it changes the amount of disk and measures the memory again.
buffer_on() {
  lock_or_die
  step "Buffered streaming"
  if [[ $NOW == 0 ]] && livekit_busy; then
    die "A call is live. Turning buffered streaming on restarts the gateway, and the disk's write test never runs during a call: try again when the call has ended."
  fi
  prepare_dirs
  buffer_intro
  buffer_check 1 || die "$BUF_WHY"
  buffer_choose 1
  buffer_start || die "$BUF_WHY"
}

buffer_off() {
  lock_or_die
  step "Buffered streaming"
  if ! comp_wanted buffer && ! docker inspect distortion-buffer >/dev/null 2>&1; then ok "Already off"; return 0; fi
  if [[ $NOW == 0 ]] && livekit_busy; then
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
# history when the disk that was dedicated is more than this server has for it now, once, until it fits again. It
# never changes the setting: the service itself uses less while the disk is fuller, and refuses new streams when
# the room is gone.
buffer_nightly() {
  comp_wanted buffer || return 0
  local why="" mark="$DS_DIR/state/buffer-does-not-fit"
  if buffer_check 0; then
    if ((DISTORTION_BUFFER_MB <= BUF_FREE_MB)); then rm -f "$mark"; return 0; fi
  elif [[ $BUF_WHY != "$BUFFER_UNQUALIFIED" ]]; then
    why=$BUF_WHY
  fi
  [[ ! -e $mark ]] || return 0
  : >"$mark"
  history_log "buffered streaming: the $((DISTORTION_BUFFER_MB / 1024)) GiB of disk dedicated to it no longer fit this server (${why:-it has $(mb_text "$BUF_FREE_MB") for it now}); 'distortion buffer on' chooses again"
}

# ================================================================ self install and the nightly timer

# ================================================================ traffic limits (optional)

# Many hosters, and many home connections, cap the traffic of a month; a server that streams in high quality and
# passes releases on to other servers can reach that cap. The owner may give two limits:
#   - the month's (the provider's): at TRAFFIC_STANDBY_PCT of it the server goes on standby until the provider's
#     month starts again. LiveKit, distortion-p2p and the buffer are stopped; the gateway stays up only to tell
#     clients that the server is on standby and until when.
#   - the day's (a tenth of the month's by default), which spreads the month's traffic over the month: past it
#     calls go on, a stream is held to 720p at 30 fps and the release swarm gives nothing, until the next day.
# The host counts, because LiveKit and Caddy run on the host's network: `distortion traffic tick` (a systemd timer,
# every minute) reads the public interface's counters, adds what moved to the day and the month, and writes what
# holds now, with the counts, to $DS_DIR/traffic/state.json, which the gateway and distortion-p2p read (mounted
# read-only). A state carries its own end, so a server whose timer died opens again by itself.
# Sizes are whole decimal GB (10^9 bytes), the smaller of the two units a provider may mean.
TRAFFIC_DIR_NAME=traffic
TRAFFIC_HELD=(livekit p2p buffer)   # stopped while the server is on standby
TRAFFIC_STANDBY_PCT=98              # the minute between two readings and the provider's own rounding need room
TRAFFIC_GB=1000000000
# Where the counters are read; the tests point it elsewhere.
TRAFFIC_SYS=${TRAFFIC_SYS:-/sys/class/net}
# What `traffic_load` reads and `traffic_advance` moves on: the last counters and their interface, the month and
# the day being counted with their bytes, and what holds now with its end.
TR_RX="" TR_TX="" TR_IFACE="" TR_MONTH="" TR_MONTH_BYTES=0 TR_DAY="" TR_DAY_BYTES=0 TR_STATE=normal TR_UNTIL=0 TR_UNTIL_DAY=""

# traffic_gb setting -> the whole GB it says, 0 when it says none
traffic_gb() { if [[ $1 =~ ^[1-9][0-9]{0,7}$ ]]; then printf '%s' "$1"; else printf 0; fi; }
traffic_enabled() { [[ $(traffic_gb "$DISTORTION_TRAFFIC_MONTH_GB") != 0 || $(traffic_gb "$DISTORTION_TRAFFIC_DAY_GB") != 0 ]]; }
traffic_iface() { printf '%s' "${DISTORTION_TRAFFIC_IFACE:-$RTC_INTERFACE}"; }
traffic_zone() { printf '%s' "${DISTORTION_UPDATE_TIMEZONE:-UTC}"; }
traffic_reset_day() {
  if [[ $DISTORTION_TRAFFIC_RESET_DAY =~ ^([1-9]|1[0-9]|2[0-8])$ ]]; then printf '%s' "$DISTORTION_TRAFFIC_RESET_DAY"; else printf 1; fi
}

# traffic_parse_size "500", "500 GB", "2tb", "1.5 TB", "none" -> whole GB, or none; 1 when it is no size.
traffic_parse_size() {
  local t=${1,,} whole frac unit gb
  t=${t//[[:space:]]/}
  case $t in none|no|off|unlimited|0) printf none; return 0 ;; esac
  [[ $t =~ ^([0-9]{1,8})([.,]([0-9]))?(gb|g|tb|t)?$ ]] || return 1
  whole=$((10#${BASH_REMATCH[1]})) frac=${BASH_REMATCH[3]:-0} unit=${BASH_REMATCH[4]:-gb}
  if [[ $unit == t* ]]; then
    gb=$((whole * 1000 + frac * 100))
  else
    [[ $frac == 0 ]] || return 1
    gb=$whole
  fi
  ((gb >= 1 && gb <= 10000000)) || return 1
  printf '%s' "$gb"
}

# traffic_size_text GB -> 500 GB, 2 TB, 1.5 TB
traffic_size_text() {
  if (($1 >= 1000 && $1 % 100 == 0)); then printf '%s TB' "$(tenths $(($1 / 100)))"; else printf '%s GB' "$1"; fi
}

# traffic_gb_text bytes -> 12.4 (GB, one decimal)
traffic_gb_text() { tenths $(($1 / (TRAFFIC_GB / 10))); }

# traffic_provider_defaults provider -> usual monthly GB (0: no usual limit)|out, both or ask|one line about it.
# Read from each hoster's public pages on 2026-12-27. Plans differ, so the number is only what the question
# suggests: the owner's own plan decides.
traffic_provider_defaults() {
  case $1 in
    hetzner) printf '%s' "20000|out|Hetzner Cloud includes 20 TB a month in Europe; in Ashburn, Hillsboro and Singapore 0.5 to 8 TB, by plan (Console → the server → Graphs). Outgoing traffic counts." ;;
    digitalocean) printf '%s' "1000|out|DigitalOcean includes 500 GiB to several TB a month by Droplet size, shared by the team's Droplets (Billing → Bandwidth). Outgoing traffic counts." ;;
    vultr) printf '%s' "2000|out|Vultr gives every account 2 TB a month, plus what the plan includes, shared by all instances. Outgoing traffic counts." ;;
    linode) printf '%s' "1000|out|Akamai (Linode) includes 1 TB a month or more by plan, shared by the account (Cloud Manager → the Linode → Network). Outgoing traffic counts." ;;
    oracle) printf '%s' "10000|out|Oracle Cloud includes 10 TB of outgoing traffic a month." ;;
    aws) printf '%s' "100|out|AWS includes 100 GB of outgoing traffic a month for the whole account, and bills more by the GB (a Lightsail plan includes 1 TB or more instead)." ;;
    azure) printf '%s' "100|out|Azure includes 100 GB of outgoing traffic a month, and bills more by the GB." ;;
    gcp) printf '%s' "200|out|Google Cloud includes 200 GB of outgoing traffic a month on the Standard network tier, and bills more by the GB." ;;
    ovh) printf '%s' "0|out|OVHcloud does not limit a VPS's traffic, except in Asia-Pacific (1 to 4 TB a month by plan, then 10 Mbit/s)." ;;
    scaleway) printf '%s' "0|out|Scaleway includes an Instance's traffic in its price, with no monthly limit." ;;
    *) printf '%s' "0|ask|" ;;
  esac
}

# traffic_delta previous current -> the bytes since the last reading. A counter that went down started again (a
# reboot, an interface made anew): what it shows is what moved since. No earlier reading: nothing is counted.
traffic_delta() {
  if [[ ! $1 =~ ^[0-9]+$ || ! $2 =~ ^[0-9]+$ ]]; then printf 0
  elif (($2 >= $1)); then printf '%s' $(($2 - $1))
  else printf '%s' "$2"; fi
}

# traffic_month_start epoch reset_day zone -> the first day (YYYY-MM-DD) of the provider's month that moment is in
traffic_month_start() {
  local y m d
  read -r y m d < <(TZ=$3 date -d "@$1" '+%Y %-m %-d')
  if ((d < $2)); then
    if ((m == 1)); then y=$((y - 1)) m=12; else m=$((m - 1)); fi
  fi
  printf '%04d-%02d-%02d' "$y" "$m" "$2"
}
# traffic_month_next YYYY-MM-DD -> the same day a month later (the reset day is 1 to 28: every month has it)
traffic_month_next() {
  local y=$((10#${1:0:4})) m=$((10#${1:5:2})) d=$((10#${1:8:2}))
  if ((m == 12)); then y=$((y + 1)) m=1; else m=$((m + 1)); fi
  printf '%04d-%02d-%02d' "$y" "$m" "$d"
}
# traffic_day epoch zone -> YYYY-MM-DD there; traffic_day_next YYYY-MM-DD -> the day after
traffic_day() { TZ=$2 date -d "@$1" +%F; }
traffic_day_next() { date -u -d "$1 +1 day" +%F; }
# traffic_midnight YYYY-MM-DD zone -> the epoch that day starts at there (where the clocks skip midnight: at 01:00)
traffic_midnight() { TZ=$2 date -d "$1 00:00:00" +%s 2>/dev/null || TZ=$2 date -d "$1 01:00:00" +%s; }

# traffic_state month_bytes day_bytes month_limit day_limit (bytes; a limit of 0: none) -> normal, soft or standby
traffic_state() {
  if (($3 > 0 && $1 * 100 >= $3 * TRAFFIC_STANDBY_PCT)); then printf standby
  elif (($4 > 0 && $2 >= $4)); then printf soft
  else printf normal; fi
}

# traffic_counts -> the rest of what the file says while limits are set, in every state: when this was counted, which
# direction counts, the day's bytes, limit and end, and the month's end and the bytes at which standby begins (a limit
# of 0: none). Nothing without limits, before the first reading, or when an end cannot be worked out: a file that does
# not read is no limit to its readers, so a field that failed must never get into it.
traffic_counts() {
  local now zone day_ends month_ends count=both
  if ! traffic_enabled || [[ -z $TR_DAY || -z $TR_MONTH ]]; then return 0; fi
  if [[ $DISTORTION_TRAFFIC_COUNT == out ]]; then count=out; fi
  zone=$(traffic_zone)
  now=$(traffic_now) || return 0
  day_ends=$(traffic_midnight "$(traffic_day_next "$TR_DAY")" "$zone") || return 0
  month_ends=$(traffic_midnight "$(traffic_month_next "$TR_MONTH")" "$zone") || return 0
  if [[ ! $now =~ ^[0-9]+$ || ! $day_ends =~ ^[0-9]+$ || ! $month_ends =~ ^[0-9]+$ ]]; then return 0; fi
  printf ',"at":%s,"count":"%s","dayUsed":%s,"dayLimit":%s,"dayEnds":%s,"monthStop":%s,"monthEnds":%s' \
    "$now" "$count" "$TR_DAY_BYTES" "$(($(traffic_gb "$DISTORTION_TRAFFIC_DAY_GB") * TRAFFIC_GB))" "$day_ends" \
    "$(($(traffic_gb "$DISTORTION_TRAFFIC_MONTH_GB") * TRAFFIC_GB / 100 * TRAFFIC_STANDBY_PCT))" "$month_ends"
}

# traffic_json state until untilDay monthUsed monthLimit [counts] -> the file the gateway and distortion-p2p read.
# monthUsed and monthLimit are bytes: what the month has counted and the month's limit (0: none). counts is what
# traffic_counts says; the gateway shows it to whoever may see the members' usage.
traffic_json() {
  if [[ $1 == soft || $1 == standby ]]; then
    printf '{"v":1,"state":"%s","until":%s,"untilDay":"%s","monthUsed":%s,"monthLimit":%s%s}\n' "$1" "$2" "$3" "${4:-0}" "${5:-0}" "${6:-}"
  elif [[ -n ${6:-} ]]; then
    printf '{"v":1,"state":"normal","until":0,"monthUsed":%s,"monthLimit":%s%s}\n' "${4:-0}" "${5:-0}" "$6"
  else printf '{"v":1,"state":"normal","until":0}\n'; fi
}

traffic_file() { printf '%s' "$DS_DIR/state/traffic"; }

# traffic_load: the counted state from its file into TR_*; a file that is missing or damaged starts from nothing.
# Only its own names are read, and no value is evaluated.
traffic_load() {
  TR_RX="" TR_TX="" TR_IFACE="" TR_MONTH="" TR_MONTH_BYTES=0 TR_DAY="" TR_DAY_BYTES=0 TR_STATE=normal TR_UNTIL=0 TR_UNTIL_DAY=""
  local f line
  f=$(traffic_file)
  [[ -f $f ]] || return 0
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line =~ ^(TR_(RX|TX|IFACE|MONTH|MONTH_BYTES|DAY|DAY_BYTES|STATE|UNTIL|UNTIL_DAY))=([A-Za-z0-9_.:@-]*)$ ]] || continue
    printf -v "${BASH_REMATCH[1]}" '%s' "${BASH_REMATCH[3]}"
  done <"$f"
  [[ $TR_MONTH_BYTES =~ ^[0-9]{1,18}$ ]] || TR_MONTH_BYTES=0
  [[ $TR_DAY_BYTES =~ ^[0-9]{1,18}$ ]] || TR_DAY_BYTES=0
  [[ $TR_STATE == soft || $TR_STATE == standby ]] || TR_STATE=normal
}

# traffic_store: TR_* into the file, whole or not at all.
traffic_store() {
  local f tmp
  f=$(traffic_file)
  tmp=$(mktemp "$f.XXXXXX") || return 1
  if ! { printf 'TR_RX=%s\nTR_TX=%s\nTR_IFACE=%s\nTR_MONTH=%s\nTR_MONTH_BYTES=%s\nTR_DAY=%s\nTR_DAY_BYTES=%s\nTR_STATE=%s\nTR_UNTIL=%s\nTR_UNTIL_DAY=%s\n' \
    "$TR_RX" "$TR_TX" "$TR_IFACE" "$TR_MONTH" "$TR_MONTH_BYTES" "$TR_DAY" "$TR_DAY_BYTES" "$TR_STATE" "$TR_UNTIL" "$TR_UNTIL_DAY" >"$tmp" &&
    chmod 600 "$tmp" && mv -f "$tmp" "$f"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}

# traffic_publish: what holds now and what was counted, for the gateway and distortion-p2p. The folder is root's and
# they have it read-only; the file is replaced in one step, so they never read half of one.
traffic_publish() {
  local d="$DS_DIR/$TRAFFIC_DIR_NAME" tmp counts
  counts=$(traffic_counts) || counts=""
  if ! { mkdir -p "$d" && chmod 755 "$d"; }; then return 1; fi
  tmp=$(mktemp "$d/.state.XXXXXX") || return 1
  if ! { traffic_json "$TR_STATE" "$TR_UNTIL" "$TR_UNTIL_DAY" "$TR_MONTH_BYTES" \
    "$(($(traffic_gb "$DISTORTION_TRAFFIC_MONTH_GB") * TRAFFIC_GB))" "$counts" >"$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$d/state.json"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}

# traffic_advance rx tx now iface: one reading. What moved since the last one is added to the day and the month
# that `now` is in (a new day or month starts from nothing), and TR_STATE, TR_UNTIL and TR_UNTIL_DAY say what holds.
# Counters of another interface than last time's count nothing: they are a new start.
traffic_advance() {
  local rx=$1 tx=$2 now=$3 iface=$4 zone month day d_rx=0 d_tx=0 add
  zone=$(traffic_zone)
  month=$(traffic_month_start "$now" "$(traffic_reset_day)" "$zone")
  day=$(traffic_day "$now" "$zone")
  if [[ $TR_IFACE == "$iface" ]]; then
    d_rx=$(traffic_delta "$TR_RX" "$rx")
    d_tx=$(traffic_delta "$TR_TX" "$tx")
  fi
  if [[ $DISTORTION_TRAFFIC_COUNT == out ]]; then add=$d_tx; else add=$((d_rx + d_tx)); fi
  if [[ $TR_MONTH != "$month" ]]; then TR_MONTH=$month TR_MONTH_BYTES=0; fi
  if [[ $TR_DAY != "$day" ]]; then TR_DAY=$day TR_DAY_BYTES=0; fi
  TR_MONTH_BYTES=$((TR_MONTH_BYTES + add)) TR_DAY_BYTES=$((TR_DAY_BYTES + add))
  TR_RX=$rx TR_TX=$tx TR_IFACE=$iface
  TR_STATE=$(traffic_state "$TR_MONTH_BYTES" "$TR_DAY_BYTES" \
    $(($(traffic_gb "$DISTORTION_TRAFFIC_MONTH_GB") * TRAFFIC_GB)) $(($(traffic_gb "$DISTORTION_TRAFFIC_DAY_GB") * TRAFFIC_GB)))
  case $TR_STATE in
    standby) TR_UNTIL_DAY=$(traffic_month_next "$month") ;;
    soft) TR_UNTIL_DAY=$(traffic_day_next "$day") ;;
    *) TR_UNTIL_DAY="" ;;
  esac
  if [[ -n $TR_UNTIL_DAY ]]; then TR_UNTIL=$(traffic_midnight "$TR_UNTIL_DAY" "$zone"); else TR_UNTIL=0; fi
}

# The server is on standby now, as the last reading left it.
traffic_standby() {
  traffic_enabled || return 1
  [[ $(sed -n 's/^TR_STATE=//p' "$(traffic_file)" 2>/dev/null) == standby ]]
}
# traffic_holds component -> 0 when standby stops it
traffic_holds() {
  local c
  for c in "${TRAFFIC_HELD[@]}"; do [[ $c != "$1" ]] || return 0; done
  return 1
}
# traffic_held component -> 0 when it is stopped on purpose now: it does not count for the server's health
traffic_held() { traffic_holds "$1" && traffic_standby; }
# traffic_hold: what standby stops is stopped. Run again it changes nothing; an update or `distortion apply` that
# started them is undone by it.
traffic_hold() {
  local c
  for c in "${TRAFFIC_HELD[@]}"; do
    if [[ $(docker inspect -f '{{.State.Running}}' "distortion-$c" 2>/dev/null || true) == true ]]; then
      docker stop -t 30 "distortion-$c" >/dev/null 2>&1 || true
    fi
  done
}

# traffic_enforce: the containers follow TR_STATE; the caller holds the lock. Going on standby, once: the parts
# that carry traffic stop, and the gateway is restarted so that the sockets clients had open end (it reads the state
# before its first answer and refuses every client from then on). Back from standby: everything starts again.
traffic_enforce() {
  local mark="$DS_DIR/state/traffic-standby"
  if [[ $TR_STATE == standby ]]; then
    traffic_hold
    if [[ ! -f $mark ]]; then
      docker restart distortion-gateway >/dev/null 2>&1 || true
      : >"$mark"
      history_log "traffic: on standby until $TR_UNTIL_DAY (calls, release sharing and the buffer are stopped)"
    fi
  elif [[ -f $mark ]]; then
    rm -f -- "$mark"
    if stack_up >/dev/null 2>&1; then history_log "traffic: standby is over, the server runs again"
    else history_log "traffic: standby is over, but the server did not start; see: distortion status"; fi
  fi
}

traffic_now() { date +%s; }

# traffic_tick: one reading and what follows from it. Never fails the timer: a counter that cannot be read is
# noted once and tried again the next minute. TRAFFIC_LOCKED=1: the caller holds the lock.
traffic_tick() {
  traffic_enabled || return 0
  local iface rx tx before noted="$DS_DIR/state/traffic-unread"
  iface=$(traffic_iface)
  rx=$(cat "$TRAFFIC_SYS/$iface/statistics/rx_bytes" 2>/dev/null || true)
  tx=$(cat "$TRAFFIC_SYS/$iface/statistics/tx_bytes" 2>/dev/null || true)
  if [[ ! $rx =~ ^[0-9]+$ || ! $tx =~ ^[0-9]+$ ]]; then
    if [[ ! -f $noted ]]; then
      : >"$noted"
      history_log "traffic: the counters of interface '$iface' cannot be read, so nothing is counted; set DISTORTION_TRAFFIC_IFACE in $DS_DIR/.env"
    fi
    return 0
  fi
  rm -f -- "$noted"
  traffic_load
  before=$TR_STATE
  traffic_advance "$rx" "$tx" "$(traffic_now)" "$iface"
  traffic_store || return 0
  traffic_publish || return 0
  if [[ $TR_STATE != "$before" && $TR_STATE != standby && $before != standby ]]; then
    if [[ $TR_STATE == soft ]]; then history_log "traffic: the day's limit is reached; streams at 720p30 and no release sharing until $TR_UNTIL_DAY"
    else history_log "traffic: a new day, the day's limit no longer holds"; fi
  fi
  # The containers change under the lock. While an update or a backup holds it, this minute only writes the state;
  # the next one catches up (stack_up itself stops again what standby stops).
  if [[ ${TRAFFIC_LOCKED:-0} == 1 ]]; then
    traffic_enforce
  elif { exec 8>"$DS_DIR/state/lock"; } 2>/dev/null && flock -n 8; then
    traffic_enforce
    exec 8>&-
  fi
}

# traffic_summary -> the settings in one line
traffic_summary() {
  local m d out=""
  m=$(traffic_gb "$DISTORTION_TRAFFIC_MONTH_GB") d=$(traffic_gb "$DISTORTION_TRAFFIC_DAY_GB")
  if ((m > 0)); then out="$(traffic_size_text "$m") a month, standby at $TRAFFIC_STANDBY_PCT %, month starts on day $(traffic_reset_day)"; fi
  if ((d > 0)); then out+="${out:+; }$(traffic_size_text "$d") a day"; fi
  if [[ $DISTORTION_TRAFFIC_COUNT == out ]]; then out+="; outgoing traffic of $(traffic_iface) counts"
  else out+="; traffic of $(traffic_iface) in both directions counts"; fi
  printf '%s' "$out"
}

# traffic_status_line -> what was used and what holds, in one line
traffic_status_line() {
  traffic_load
  local m d out
  m=$(traffic_gb "$DISTORTION_TRAFFIC_MONTH_GB") d=$(traffic_gb "$DISTORTION_TRAFFIC_DAY_GB")
  out="Traffic: today $(traffic_gb_text "$TR_DAY_BYTES")"
  if ((d > 0)); then out+=" of $d"; fi
  out+=" GB, this month $(traffic_gb_text "$TR_MONTH_BYTES")"
  if ((m > 0)); then out+=" of $m"; fi
  out+=" GB"
  case $TR_STATE in
    standby) out+="; ON STANDBY until $TR_UNTIL_DAY: the month's limit is reached" ;;
    soft) out+="; the day's limit is reached: streams at 720p30, no release sharing until $TR_UNTIL_DAY" ;;
    *) out+="; within the limits" ;;
  esac
  printf '%s' "$out"
}

# traffic_timer: the systemd timer of the tick, there while a limit is set and gone when none is.
traffic_timer() {
  if traffic_enabled; then
    cat >/etc/systemd/system/distortion-traffic.service <<EOF
[Unit]
Description=Distortion: count this server's traffic against its limits
After=docker.service

[Service]
Type=oneshot
ExecStart=$DS_BIN traffic tick
TimeoutStartSec=5min
EOF
    cat >/etc/systemd/system/distortion-traffic.timer <<EOF
[Unit]
Description=Distortion: count this server's traffic every minute

[Timer]
OnCalendar=minutely
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable --now distortion-traffic.timer >/dev/null 2>&1 || true
  else
    systemctl disable --now distortion-traffic.timer >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/distortion-traffic.service /etc/systemd/system/distortion-traffic.timer
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
}

# traffic_save month day count reset (month, day: whole GB or none): into .env, all or the first that fails.
traffic_save() {
  local m=$1 d=$2
  [[ $m != none ]] || m=""
  [[ $d != none ]] || d=""
  set_env_key DISTORTION_TRAFFIC_MONTH_GB "$m" &&
    set_env_key DISTORTION_TRAFFIC_DAY_GB "$d" &&
    set_env_key DISTORTION_TRAFFIC_COUNT "$3" &&
    set_env_key DISTORTION_TRAFFIC_RESET_DAY "$4"
}

# traffic_ask_size "question" default name-of-the-variable-that-gave-it -> REPLY: whole GB or none. Asked again
# until it is a size; unattended, a wrong size ends the command.
traffic_ask_size() {
  local size
  while :; do
    ask "$1" "$2"
    if size=$(traffic_parse_size "$REPLY"); then REPLY=$size; return 0; fi
    if [[ $ASSUME_YES == 1 || $HAVE_TTY == 0 ]]; then die "$3 is a size such as 500, '500 GB' or '2 TB', or none; not '$REPLY'."; fi
    warn "'$REPLY' is not a size. Examples: 500 GB, 2 TB, 1.5 TB, none."
  done
}

# traffic_choose: the questions. 0 with the limits saved in .env; 1 when the owner wants none (saved as none).
# Unattended, the answers are TRAFFIC_MONTH_GB, TRAFFIC_DAY_GB, TRAFFIC_COUNT and TRAFFIC_RESET_DAY, and without
# them there are no limits.
traffic_choose() {
  local usual count note month day reset def unattended=0
  if [[ $ASSUME_YES == 1 || $HAVE_TTY == 0 ]]; then unattended=1; fi
  [[ -n $PROVIDER ]] || detect_provider
  IFS='|' read -r usual count note <<<"$(traffic_provider_defaults "$PROVIDER")"
  say "  Many hosters and home connections limit the traffic of a month. Distortion can count this server's"
  say "  traffic and hold back before the limit is reached:"
  say "    - a daily limit: past it calls go on, but streams are limited to 720p at 30 fps and new releases are"
  say "      not passed on to other servers, until the next day;"
  say "    - the monthly limit: at $TRAFFIC_STANDBY_PCT % of it the server goes on standby (no calls, no chat) until the"
  say "      month starts again. People see why, and until when."
  if [[ -n $note ]]; then say "  $note"; fi

  if [[ -n ${TRAFFIC_MONTH_GB:-} ]]; then def=$TRAFFIC_MONTH_GB
  elif [[ $(traffic_gb "$DISTORTION_TRAFFIC_MONTH_GB") != 0 ]]; then def=$(traffic_size_text "$DISTORTION_TRAFFIC_MONTH_GB")
  elif ((unattended == 0 && usual > 0)); then def=$(traffic_size_text "$usual")
  else def=none; fi
  traffic_ask_size "Your provider's monthly traffic limit, such as 500 GB or 2 TB (none: no limit)" "$def" TRAFFIC_MONTH_GB
  month=$REPLY

  if [[ -n ${TRAFFIC_DAY_GB:-} ]]; then def=$TRAFFIC_DAY_GB
  elif [[ $(traffic_gb "$DISTORTION_TRAFFIC_DAY_GB") != 0 ]]; then def=$(traffic_size_text "$DISTORTION_TRAFFIC_DAY_GB")
  elif [[ $month != none ]]; then def=$(traffic_size_text $((month >= 10 ? month / 10 : 1)))
  else def=none; fi
  while :; do
    traffic_ask_size "Daily limit, which keeps some of the month for its last days (none: no daily limit)" "$def" TRAFFIC_DAY_GB
    day=$REPLY
    if [[ $month == none || $day == none ]] || ((day <= month)); then break; fi
    if ((unattended == 1)); then die "TRAFFIC_DAY_GB ($day GB) is more than TRAFFIC_MONTH_GB ($month GB)."; fi
    warn "A day cannot have more than the month ($(traffic_size_text "$month"))."
  done

  if [[ $month == none && $day == none ]]; then
    traffic_save none none "" "" || die "Could not write $DS_DIR/.env."
    say "  No limits. 'sudo distortion traffic set' sets them later."
    return 1
  fi

  if [[ -n ${TRAFFIC_COUNT:-} ]]; then
    [[ $TRAFFIC_COUNT == out || $TRAFFIC_COUNT == both ]] || die "TRAFFIC_COUNT is out or both, not '$TRAFFIC_COUNT'."
    count=$TRAFFIC_COUNT
  elif [[ $count == ask ]]; then
    if [[ $DISTORTION_TRAFFIC_COUNT == out ]]; then def=2; else def=1; fi
    choose "What does your provider count?" "$def" \
      "Both directions (the safe choice when you are not sure; usual for home connections)" \
      "Outgoing traffic only (usual for cloud servers)"
    if [[ $REPLY == 2 ]]; then count=out; else count=both; fi
  fi

  reset=1
  if [[ $month != none ]]; then
    ask "Day of the month your provider's month starts on (1-28)" "${TRAFFIC_RESET_DAY:-$(traffic_reset_day)}"
    [[ $REPLY =~ ^([1-9]|1[0-9]|2[0-8])$ ]] || die "'$REPLY' is not a day from 1 to 28."
    reset=$REPLY
  fi
  traffic_save "$month" "$day" "$count" "$reset" || die "Could not write $DS_DIR/.env."
  return 0
}

# traffic_start: after the limits were saved: the timer, and a first reading (which only notes the counters: counting
# starts from now). The caller holds the lock.
traffic_start() {
  traffic_timer
  TRAFFIC_LOCKED=1 traffic_tick || true
  ok "Traffic limits: $(traffic_summary)"
  say "  'sudo distortion traffic status' shows what was used; 'sudo distortion traffic set' changes the limits."
}

# traffic_offer: the installer's step, after the first start and when the installer is run again: asked once. A
# server that has limits says so; one whose owner wanted none is not asked again (`distortion traffic set` does).
traffic_offer() {
  local title="Traffic limits (optional)" asked="$DS_DIR/state/traffic-asked"
  if traffic_enabled; then step "$title"; ok "Set before: $(traffic_summary)"; return 0; fi
  [[ ! -f $asked ]] || return 0
  step "$title"
  if traffic_choose; then traffic_start; fi
  : >"$asked"
  return 0
}
# traffic_offer_safe: the offer in a shell of its own, so that nothing in it ends the install; what it settled is
# read back from the files.
traffic_offer_safe() {
  (traffic_offer) || true
  load_env
}

# traffic_off: no limits. The timer goes, the counted state goes, the gateway and distortion-p2p are told that
# nothing holds, and a server on standby starts again.
traffic_off() {
  lock_or_die
  traffic_save none none "" "" || die "Could not write $DS_DIR/.env."
  traffic_timer
  rm -f -- "$(traffic_file)" "$DS_DIR/state/traffic-unread"
  TR_STATE=normal TR_UNTIL=0 TR_UNTIL_DAY=""
  traffic_publish || true
  : >"$DS_DIR/state/traffic-asked"
  traffic_enforce
  history_log "traffic: limits turned off"
  ok "Traffic limits are off."
}

traffic_set() {
  lock_or_die
  step "Traffic limits"
  : >"$DS_DIR/state/traffic-asked"
  if traffic_choose; then
    traffic_start
    history_log "traffic: limits set ($(traffic_summary))"
  else
    traffic_timer
    TR_STATE=normal TR_UNTIL=0 TR_UNTIL_DAY=""
    traffic_publish || true
    traffic_enforce
  fi
}

traffic_show() {
  step "Traffic limits"
  if ! traffic_enabled; then say "  Off. 'sudo distortion traffic set' asks for the limits."; return 0; fi
  say "  $(traffic_summary)"
  local line
  line=$(traffic_status_line)
  if [[ $line == *"within the limits" ]]; then ok "$line"; else warn "$line"; fi
  if [[ $(systemctl is-active distortion-traffic.timer 2>/dev/null || true) != active ]]; then
    warn "The timer distortion-traffic is not running, so nothing is counted; 'sudo distortion apply' sets it up again."
  fi
}

cmd_traffic() { # status|set|off|tick
  require_installed
  case ${1:-status} in
    status) traffic_show ;;
    set) traffic_set ;;
    off) traffic_off ;;
    tick) traffic_tick ;;
    *) die "Usage: distortion traffic status | set | off" ;;
  esac
}

install_self() {
  local tmp
  if [[ -n $SCRIPT_FILE ]]; then
    if [[ $(readlink -f "$SCRIPT_FILE") != "$DS_BIN" ]]; then install -m 0755 "$SCRIPT_FILE" "$DS_BIN"; fi
  else
    # Run through curl|bash: the script is not on disk, so fetch the same file.
    tmp=$(mktemp)
    curl -fsSL "$SCRIPT_URL" -o "$tmp" || { rm -f "$tmp"; die "Could not download $SCRIPT_URL"; }
    bash -n "$tmp" || { rm -f "$tmp"; die "The downloaded script is damaged."; }
    install -m 0755 "$tmp" "$DS_BIN"
    SCRIPT_SUM=$(file_sum "$tmp")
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
  # The traffic count: there while a limit is set, gone when none is.
  traffic_timer
  if traffic_enabled; then ok "Traffic counted every minute (systemd timer distortion-traffic)"; fi
}

# ================================================================ commands: ipwatch, export-keys

cmd_ipwatch() {
  require_installed
  lock_or_die
  local now written running answer
  now=$(public_ip) || return 0
  if [[ $now != "$NODE_PUBLIC_IP" ]]; then
    history_log "public address changed: $NODE_PUBLIC_IP -> $now"
    if [[ -n $DISTORTION_DUCKDNS_NAME && -n $DISTORTION_DUCKDNS_TOKEN ]]; then
      answer=$(curl -fsS --max-time 10 "https://www.duckdns.org/update?domains=$DISTORTION_DUCKDNS_NAME&token=$DISTORTION_DUCKDNS_TOKEN&ip=$now" || true)
      if [[ $answer == OK ]]; then history_log "DuckDNS $DISTORTION_DUCKDNS_NAME.duckdns.org -> $now"
      else history_log "DuckDNS update failed (${answer:-no answer})"; fi
    fi
    # .env last: a run that stops before it does all of this again.
    NODE_PUBLIC_IP=$now
    render_all
    set_env_key NODE_PUBLIC_IP "$now"
    if [[ -n $DISTORTION_CLOUDFLARE_TOKEN ]] && command -v python3 >/dev/null; then
      CLOUDFLARE_TOKEN=$DISTORTION_CLOUDFLARE_TOKEN
      if cloudflare_set_records 2>/dev/null; then history_log "Cloudflare records -> $now"
      else history_log "Cloudflare update failed"; fi
    fi
  fi
  # LiveKit announces its address to every caller and reads it only when it starts. The label compose.yml gives it and
  # the one of the container that was started say whether that start is still due, also when a call put it off before.
  # On standby it is stopped, and starts with the new file when standby ends.
  written=$(sed -n 's/^      distortion\.livekit-yaml: "\(.*\)"$/\1/p' "$DS_DIR/compose.yml")
  running=$(docker inspect -f '{{if ne .State.Status "created"}}{{with index .Config.Labels "distortion.livekit-yaml"}}{{.}}{{end}}{{end}}' \
    distortion-livekit 2>/dev/null || true)
  if [[ $running == "$written" ]] || traffic_standby; then return 0; fi
  if livekit_busy; then history_log "LiveKit moves to $NODE_PUBLIC_IP after the current call"; return 0; fi
  dc up -d --no-deps livekit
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

# put_off manual|nightly -> 0 when a live call puts an update off, because it restarts what changes; never with --now.
# `distortion update` ends here and says how to go on. The nightly run, which has waited for the end of a call before,
# goes on without the update and tries the next night: what is put off once stays put off for the whole run, so that
# the configuration never starts without the images it came with.
PUT_OFF=0
put_off() {
  if [[ $PUT_OFF == 1 ]]; then return 0; fi
  if [[ $NOW == 1 ]] || ! livekit_busy; then return 1; fi
  if [[ $1 != nightly ]]; then die "A call is live right now. Run 'distortion update --now' to update anyway (it drops the call)."; fi
  PUT_OFF=1
  history_log "update postponed: a call is live"
  warn "A call is live; trying tomorrow."
}

# do_update mode: manual|nightly|check -> 0 up to date or updated, 1 failed (rolled back)
# New images start together with this script's configuration, so what only the new LiveKit knows is never read by the
# one before. The callers bring what is left of the configuration afterwards (apply_script_changes).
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

  if put_off "$mode"; then return 0; fi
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
  if ((${#changed[@]} + ${#extra[@]} == 0)); then say "  Nothing to update."; return 0; fi
  # The download took time: a call that started since is not cut off either.
  if put_off "$mode"; then return 0; fi
  prepare_dirs

  if ((${#changed[@]} == 0)); then
    # Only an optional part changed. It holds nothing to copy, and nothing else gets a new image: compose restarts
    # that part alone (and the gateway, the first time, to point it at the part), and what this script configures
    # differently. The pins of the last full update stay as they are for 'distortion rollback'.
    step "Updating"
    write_pins next
    load_pins
    render_all
    if required_up --remove-orphans >/dev/null 2>&1; then CONFIGURATION_RUNS=1; fi
    optional_up || CONFIGURATION_RUNS=0
    settle_optional was "${extra[@]}"
    # As after stack_up: what standby keeps stopped was started with the rest.
    if traffic_standby; then traffic_hold; fi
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
    start_configuration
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
  start_configuration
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
  start_configuration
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
  do_update manual || die "The update failed and the server went back to the previous version. See: distortion status"
  apply_script_changes manual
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
    # The backup took time: a call that started since is waited for once more.
    if livekit_busy && ! wait_idle 120; then
      history_log "update postponed: a call was live for 2 hours"
    else
      do_update nightly || true
      apply_script_changes nightly
    fi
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
  local snap refusal="A call is live, and going back restarts the server. Use --now to do it anyway."
  if [[ $NOW == 0 ]] && livekit_busy; then die "$refusal"; fi
  [[ -f $DS_DIR/state/images.prev.env ]] || die "There is no earlier version to go back to."
  snap=$(find "$DS_DIR/snapshots" -maxdepth 1 -name 'pre-update-*.tar' -printf '%T@ %f\n' 2>/dev/null | sort -rn | cut -d' ' -f2- | head -n1)
  [[ -n $snap ]] || die "There is no copy of the data from before the last update."
  step "Go back to the version before the last update"
  say "  The data returns to $snap: anything written since that update is lost."
  confirm "Go back?" n || exit 0
  # The question took time: a call that started since is not cut off either.
  if [[ $NOW == 0 ]] && livekit_busy; then die "$refusal"; fi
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
  if [[ $NOW == 0 ]] && livekit_busy; then
    die "A call is live, and this restarts what changed. Run it again when the call has ended, or add --now (it can drop the call). Nothing was changed."
  fi
  step "Applying $DS_DIR/.env"
  render_all
  prepare_dirs
  open_swarm_port || true
  stack_up --remove-orphans
  install_timer
  configuration_done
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

# apply_script_changes manual|nightly: after refresh_script, the new script's configuration (compose file, timer) is
# written and what changed is restarted, as `distortion apply` does. A run that a call put off is made up for by the
# next one: state/script still names the script before. When do_update has started the configuration, what is left
# restarts nothing and waits for no call. The caller holds the lock.
apply_script_changes() {
  if [[ ${DS_REEXEC:-0} != 1 && $(cat "$DS_DIR/state/script" 2>/dev/null) == "$(script_id)" ]]; then return 0; fi
  if [[ $CONFIGURATION_RUNS == 0 ]] && put_off "$1"; then return 0; fi
  step "Bringing this server up to script $SCRIPT_VERSION"
  rewrite_configuration
  ok "Configuration written; what changed was restarted"
}
# rewrite_configuration: this script's configuration over the one an earlier script wrote. An optional part that
# does not start with it is dropped, with a warning; it never stops the command.
rewrite_configuration() {
  if [[ $CONFIGURATION_RUNS == 0 ]]; then
    render_all
    prepare_dirs
    stack_up --remove-orphans >/dev/null
  fi
  open_swarm_port || true
  install_timer >/dev/null 2>&1 || true
  configuration_done
  history_log "configuration rewritten by script $SCRIPT_VERSION"
}
# script_id -> the script that runs, as state/script names it: its number and the sum of its file. The number is raised
# by hand, so another script can have the same one.
script_id() { printf '%s %s\n' "$SCRIPT_VERSION" "$SCRIPT_SUM"; }
# configuration_done: everything this script's configuration consists of is written and started. The files alone do
# not say so: the address watch writes them too, and starts LiveKit only.
configuration_done() { script_id >"$DS_DIR/state/script"; }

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
    if container_ok "distortion-$c"; then ok "$(printf '%-21s' "$c") ${pin:0:12}"
    else warn "$(printf '%-21s' "$c") not healthy  ${pin:0:12}"; fi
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
    buffer=$(buffer_status_line)
    if [[ $buffer == *"; ok" ]]; then ok "$buffer"; else warn "$buffer"; fi
  elif [[ $DISTORTION_BUFFER == on ]]; then
    warn "Buffered streaming: off, the DISTORTION_BUFFER_ values in $DS_DIR/.env are not valid; 'sudo distortion buffer on' chooses again"
  fi
  if traffic_enabled; then
    local traffic
    traffic=$(traffic_status_line)
    if [[ $traffic == *"within the limits" ]]; then ok "$traffic"; else warn "$traffic"; fi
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
  systemctl disable --now distortion-nightly.timer distortion-ipwatch.timer distortion-traffic.timer >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/distortion-nightly.service /etc/systemd/system/distortion-nightly.timer \
    /etc/systemd/system/distortion-ipwatch.service /etc/systemd/system/distortion-ipwatch.timer \
    /etc/systemd/system/distortion-traffic.service /etc/systemd/system/distortion-traffic.timer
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
        warn "$c: could not find $(comp_ref "$c"). It stays off; an update tries again."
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

# first_start: the new server's parts. Buffered streaming is offered after it (buffer_offer), so a new server has no
# buffer here; only an unfinished install whose .env already has it on does. That buffer is started on its own, and
# one that cannot be started, or does not become healthy within a minute, is removed again as `distortion buffer on`
# does: the install goes on without it.
first_start() {
  step "Starting"
  required_up --remove-orphans
  if wait_healthy 300; then ok "All services healthy"
  else warn "Not ready after 5 minutes: $(unhealthy_list). See: distortion status"; fi
  comp_enabled buffer || return 0
  if optional_up && buffer_wait 60; then ok "Buffered streaming is on: $(buffer_summary)."; return 0; fi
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
  buffer_offer_safe
  traffic_offer_safe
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
  first_pins
  render_all
  first_start
  history_log "installed"
  install_self
  install_timer
  configuration_done
  # Only now: with everything up the memory that is left is measured, and with the command and the nightly run in
  # place an offer that is broken off (Ctrl-C during the disk's write test) leaves a server that is whole.
  buffer_offer_safe
  traffic_offer_safe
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
           command, writes the new configuration, and offers buffered streaming where it is off and traffic
           limits where it has not asked before.

After installing (as root):
  distortion status              what runs, image versions, recent events
  distortion check               is there an update?
  distortion update [--now]      update now; --now even during a call
  distortion rollback [--now]    back to the version before the last update, with its data
  distortion backup [--now]      copy the data now (a few seconds of downtime)
  distortion export-keys         a password-protected copy of the server's keys, to keep elsewhere
  distortion tune                show and apply the server-wide network settings for calls
  distortion ipwatch             follow a change of the public address (run by a timer when turned on)
  distortion autoupdate on|off|time HH:MM [Zone]
  distortion buffer on|off|status
                                 buffered streaming: check this server and turn it on (or change how much disk
                                 it may use), turn it off, or show it; on and off restart the gateway, so they
                                 refuse during a call (off goes on with --now)
  distortion traffic status|set|off
                                 traffic limits: what was used of the day's and the month's limit; set asks for
                                 them (your provider's monthly limit, and a daily one); off removes them
  distortion apply [--now]       rewrite the configuration from $DS_DIR/.env and restart what changed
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
      install|status|check|update|nightly|rollback|backup|autoupdate|apply|self-update|uninstall|ipwatch|export-keys|tune|buffer|traffic)
        if [[ ${#rest[@]} == 0 && $cmd == install && $arg != install ]]; then cmd=$arg; else rest+=("$arg"); fi ;;
      *) if [[ $cmd == autoupdate || $cmd == buffer || $cmd == traffic ]]; then rest+=("$arg"); else usage; die "Unknown option: $arg"; fi ;;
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
    traffic)
      # Only "set" asks; "status", "off" and the timer's "tick" run anywhere.
      if [[ ${rest[0]:-} == set && $HAVE_TTY == 0 && $ASSUME_YES == 0 ]]; then
        die "No terminal to ask questions in. Run it from a terminal, or add --yes with TRAFFIC_MONTH_GB (see README)."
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
    traffic) cmd_traffic "${rest[@]}" ;;
  esac
}

main "$@"
