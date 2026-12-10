#!/usr/bin/env bash
# shellcheck disable=SC1091 # /etc/os-release is read on the server, not at lint time
# Distortion self-host: installer and manager.
#
#   curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/main/install.sh | sudo bash
#
# After installing, the same script is /usr/local/bin/distortion:
#   distortion status | update | check | rollback | backup | keyholder | autoupdate | apply | self-update | uninstall
#
# How updates work: every component is an image on Docker Hub, followed by its tag:
#   docker.io/toughspirit/distortion-{gateway,p2p,keyholder}:main   (DS_TAG=develop for test servers)
#   evoluhq/relay, livekit/livekit-server, livekit/caddyl4 at the fixed versions production runs
# The server runs each one pinned by digest (/opt/distortion/state/images.env). A systemd timer runs
# `distortion nightly` at the owner's time: when no call is live it backs up the data (a cold copy, a few
# seconds of downtime), and when a tag points at a new digest it pulls it, restarts, checks health, and on
# failure puts the previous images and the data copy back and skips that digest from then on.
#
# The whole script is inside functions called from the last line, so a partial download runs nothing.

set -Eeuo pipefail

SCRIPT_VERSION="2026-12-10"
SCRIPT_URL="https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/main/install.sh"
DS_DIR="${DS_DIR:-/opt/distortion}"
DS_BIN="/usr/local/bin/distortion"
DS_IMAGE_BASE="${DS_IMAGE_BASE:-docker.io/toughspirit}"
DS_TAG="${DS_TAG:-main}"
COMPONENTS=(gateway chat-relay p2p livekit caddy keyholder)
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
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$DS_DIR/state/history.log"
}

# ================================================================ input (from the terminal: under curl|bash, stdin is this script)

open_tty() {
  if { exec 3</dev/tty; } 2>/dev/null; then HAVE_TTY=1; else exec 3</dev/null; fi
}

# ask "Question" "default" -> REPLY
ask() {
  local prompt=$1 def=${2-} ans
  if [[ $ASSUME_YES == 1 || $HAVE_TTY == 0 ]]; then
    [[ -n $def ]] || die "No terminal to ask \"$prompt\". Run it in a terminal, or give the answer as an environment variable (see README)."
    REPLY=$def; say "  $prompt: $def"; return
  fi
  if [[ -n $def ]]; then printf '%s  %s %s[%s]%s: ' "$B" "$prompt" "$DIM" "$def" "$R" >&2
  else printf '%s  %s%s: ' "$B" "$prompt" "$R" >&2; fi
  IFS= read -r ans <&3 || die "No input."
  REPLY=${ans:-$def}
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

# confirm "Question" y|n -> status
confirm() {
  local def=${2:-y} hint ans
  if [[ $def == y ]]; then hint="Y/n"; else hint="y/N"; fi
  if [[ $ASSUME_YES == 1 || $HAVE_TTY == 0 ]]; then [[ $def == y ]]; return; fi
  while :; do
    printf '%s  %s [%s]: %s' "$B" "$1" "$hint" "$R" >&2
    IFS= read -r ans <&3 || die "No input."
    ans=${ans:-$def}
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
DISTORTION_TLS="" DISTORTION_KEYHOLDER=off DISTORTION_AUTO_UPDATE="" DISTORTION_UPDATE_TIME="" DISTORTION_UPDATE_TIMEZONE=""
GATEWAY_DOMAIN="${GATEWAY_DOMAIN:-}" LIVEKIT_DOMAIN="${LIVEKIT_DOMAIN:-}" TURN_DOMAIN="${TURN_DOMAIN:-}"
ACME_EMAIL="${ACME_EMAIL:-}" LIVEKIT_KEYS="" NODE_PUBLIC_IP="${NODE_PUBLIC_IP:-}" RTC_INTERFACE="${RTC_INTERFACE:-}"
BEHIND_NAT=0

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
load_pins() { load_kv "$DS_DIR/state/images.env" || true; }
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
comp_enabled() {
  case $1 in
    caddy) [[ $DISTORTION_TLS == caddy ]] ;;
    keyholder) [[ $DISTORTION_KEYHOLDER == on ]] ;;
    *) return 0 ;;
  esac
}
enabled_components() { local c; for c in "${COMPONENTS[@]}"; do if comp_enabled "$c"; then printf '%s\n' "$c"; fi; done; }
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

# target_pin component -> repo@sha256:… the component's tag points at now
target_pin() {
  local ref digest repo
  ref=$(comp_ref "$1")
  repo=${ref%:*}
  if digest=$(remote_digest "$ref"); then printf '%s@%s' "$repo" "$digest"; return; fi
  # Not Docker Hub, or the registry API failed: ask Docker, which pulls.
  docker pull -q "$ref" >/dev/null 2>&1 || return 1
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

dc() {
  local profiles=""
  if [[ $DISTORTION_TLS == caddy ]]; then profiles=tls; fi
  if [[ $DISTORTION_KEYHOLDER == on ]]; then profiles=${profiles:+$profiles,}keyholder; fi
  COMPOSE_PROFILES=$profiles docker compose --project-name distortion --project-directory "$DS_DIR" \
    -f "$DS_DIR/compose.yml" --env-file "$DS_DIR/.env" --env-file "$DS_DIR/state/images.env" "$@"
}

container_ok() {
  local st
  st=$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$1" 2>/dev/null) || return 1
  [[ $st == "running healthy" || $st == "running none" ]]
}

stack_healthy() {
  local c
  while IFS= read -r c; do container_ok "distortion-$c" || return 1; done < <(enabled_components)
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
  while IFS= read -r c; do container_ok "distortion-$c" || out+=("$c"); done < <(enabled_components)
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
  f="$DS_DIR/snapshots/$kind-$(date -u +%Y%m%dT%H%M%SZ).tar"
  # Called inside $( ), where set -e does not apply: every step checks itself.
  tar -C "$DS_DIR" -cf "$f.part" "${dirs[@]}" || { rm -f -- "$f.part"; warn "Copying the data failed."; return 1; }
  mv "$f.part" "$f" || return 1
  # Keep the newest $keep of this kind.
  find "$DS_DIR/snapshots" -maxdepth 1 -name "$kind-*.tar" -printf '%f\n' | sort -r | tail -n +$((keep + 1)) |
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
  [[ $(uname -m) == x86_64 ]] || die "Only x86_64 (amd64) servers are supported for now; this one is $(uname -m)."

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

detect_network() {
  step "Network"
  local u ip="" dev
  for u in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
    ip=$(curl -4 -fsS --max-time 6 "$u" 2>/dev/null | tr -d '[:space:]') || ip=""
    if valid_ipv4 "$ip"; then break; fi
    ip=""
  done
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
  local name all=0 got
  for name in "$GATEWAY_DOMAIN" "$LIVEKIT_DOMAIN" "$TURN_DOMAIN"; do
    got=$(resolve_a "$name" | tr '\n' ' ')
    if grep -qw "$NODE_PUBLIC_IP" <<<"$got"; then ok "$name → $NODE_PUBLIC_IP"
    else warn "$name → ${got:-nothing yet}"; all=1; fi
  done
  return $all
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
    say "  DNS changes can take a few minutes to appear."
    ask "Press Enter to check again, or type 'skip' to continue anyway" ""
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
  case ${DOMAIN_MODE:-} in own) mode=1 ;; sslip) mode=2 ;; duckdns) mode=3 ;; other) mode=4 ;; esac
  choose "Which names will you use?" "$mode" \
    "My own domain (recommended: you create three DNS records)" \
    "A free sslip.io name made from the IP (nothing to set up)" \
    "A free DuckDNS name (you need a duckdns.org account)" \
    "Another dynamic-DNS name that answers for its subdomains (*.name)"

  local base="" kind=$REPLY sub token answer n
  case $kind in
    1)
      ask "Your domain (e.g. example.com; the names become gateway.example.com, …)" "${BASE_DOMAIN:-}"
      base=${REPLY,,}; valid_domain "$base" || die "'$base' is not a domain name."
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
    4)
      ask "The name (its subdomains must point at this server too)" "${BASE_DOMAIN:-}"
      base=${REPLY,,}; valid_domain "$base" || die "'$base' is not a domain name."
      ;;
  esac

  ask "Gateway name" "${GATEWAY_DOMAIN:-gateway.$base}"; GATEWAY_DOMAIN=${REPLY,,}
  ask "Voice name"   "${LIVEKIT_DOMAIN:-livekit.$base}"; LIVEKIT_DOMAIN=${REPLY,,}
  ask "Relay name"   "${TURN_DOMAIN:-turn.$base}";       TURN_DOMAIN=${REPLY,,}
  for n in "$GATEWAY_DOMAIN" "$LIVEKIT_DOMAIN" "$TURN_DOMAIN"; do valid_domain "$n" || die "'$n' is not a domain name."; done
  [[ $GATEWAY_DOMAIN != "$LIVEKIT_DOMAIN" && $GATEWAY_DOMAIN != "$TURN_DOMAIN" && $LIVEKIT_DOMAIN != "$TURN_DOMAIN" ]] ||
    die "The three names must be different."

  if [[ $kind == 1 ]]; then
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
  if port_busy udp 3478; then busy+=("3478/udp"); fi
  ((${#busy[@]} == 0)) || die "These ports are already in use on this server: ${busy[*]}. Distortion needs them."
  ok "The ports Distortion needs are free"
}

FIREWALL_RULES=("80/tcp" "443/tcp" "7881/tcp" "3478/udp" "50000:51000/udp" "30000:40000/udp")

firewall() {
  step "Firewall"
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q 'Status: active'; then
    say "  ufw is active. Distortion needs: ${FIREWALL_RULES[*]}"
    if confirm "Open them in ufw?" y; then
      local r
      for r in "${FIREWALL_RULES[@]}"; do ufw allow "$r" >/dev/null; done
      ok "ufw rules added"
    else
      warn "Open them yourself, or calls will not connect."
    fi
  else
    ok "No active ufw on this server"
  fi
  say "  ${B}If your hosting provider has its own firewall (security group), open there too:${R}"
  say "    TCP 80, 443, 7881    UDP 3478, 50000-51000, 30000-40000"
}

valid_tz() { [[ $1 == UTC || ( $1 =~ ^[A-Za-z0-9_+/-]+$ && -e /usr/share/zoneinfo/$1 ) ]]; }

settings() {
  step "Settings"
  ask "Your email (for certificate notices and the web-push contact)" "$ACME_EMAIL"
  valid_email "$REPLY" || die "'$REPLY' is not an email address."
  ACME_EMAIL=$REPLY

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
    echo "# Written by distortion $SCRIPT_VERSION on $(date -u +%Y-%m-%dT%H:%M:%SZ). Mode 600: keep it private."
    echo "# After editing, run: distortion apply"
    echo "DISTORTION_TLS=$DISTORTION_TLS"
    echo "DISTORTION_KEYHOLDER=$DISTORTION_KEYHOLDER"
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
  say "  Images    $DS_IMAGE_BASE/distortion-{gateway,p2p}:$DS_TAG"
  say "  Files     $DS_DIR"
  confirm "Install now?" y || die "Cancelled. Nothing was installed; $DS_DIR/.env is kept for next time."
}

# ================================================================ host tuning for calls

host_tuning() {
  step "Tuning this host for calls"
  # LiveKit never sets SO_RCVBUF, so its UDP sockets take net.core.rmem_default (208 KB by default): on a small host
  # that dropped packets whenever incoming traffic jumped (measured 2026-12-08). rmem_max is only ever raised.
  local f=/etc/sysctl.d/99-zz-distortion-udp.conf want=4194304 cur
  cur=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
  {
    echo "# Distortion: LiveKit's UDP sockets take the default receive buffer; 208 KB dropped packets in calls."
    echo "net.core.rmem_default = $want"
    if ((cur < want)); then echo "net.core.rmem_max = $want"; fi
  } >"$f"
  if sysctl -p "$f" >/dev/null 2>&1; then ok "UDP receive buffer 4 MB ($f)"
  else warn "Could not apply $f (a container host may not allow it); calls can drop packets under load."; fi

  # Docker's own logs are capped per container in compose.yml; the journal is capped here, because an unbounded one
  # (1.9 GB) once pushed a small host's load to 19.
  if [[ -d /etc/systemd ]]; then
    mkdir -p /etc/systemd/journald.conf.d
    printf '[Journal]\nSystemMaxUse=200M\n' >/etc/systemd/journald.conf.d/50-distortion.conf
    systemctl restart systemd-journald >/dev/null 2>&1 || true
    ok "System journal capped at 200 MB"
  fi
  ok "LiveKit runs with 200 MB of reserved memory and 5x the CPU weight of the other containers"
}

# ================================================================ rendering (compose.yml and the two configs)

render_all() {
  mkdir -p "$DS_DIR/config"
  chmod 755 "$DS_DIR/config"
  render_livekit
  if [[ $DISTORTION_TLS == caddy ]]; then render_caddy; else rm -f "$DS_DIR/config/caddy.yaml"; fi
  render_compose
  [[ -f $DS_DIR/keyholder.env ]] || install -m 600 /dev/null "$DS_DIR/keyholder.env"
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
  udp_port: 3478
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
    automation:
      policies:
        - issuers:
            - module: acme
              email: "$ACME_EMAIL"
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
      LiveKit__StunUrl: stun:$TURN_DOMAIN:3478
      LiveKit__TurnUdpUrl: turn:$TURN_DOMAIN:3478?transport=udp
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
      Auth__SessionDays: "90"
      Auth__SessionIdleDays: "30"
      Auth__PasswordCheckDays: "14"
      Auth__VapidSubject: mailto:$ACME_EMAIL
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
      Network__TrustedProxies__0: 172.16.0.0/12
    volumes:
      - $DS_DIR/data/gateway:/app/data
      - $DS_DIR/secrets:/app/secrets
$hosts
    ports:
      - "127.0.0.1:8082:8080"
    cap_drop: [ALL]
    security_opt: [no-new-privileges:true]
    logging: *logging
    networks: [default, chat, keyholder]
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
      Network__TrustedProxies__0: 172.16.0.0/12
    volumes:
      - $DS_DIR/data/p2p:/data
    read_only: true
    tmpfs:
      - /tmp:size=8m,mode=1777
    cap_drop: [ALL]
    security_opt: [no-new-privileges:true]
    mem_limit: 64m
    memswap_limit: 64m
    pids_limit: 64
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

  keyholder:
    image: \${PIN_KEYHOLDER:-none}
    profiles: [keyholder]
    container_name: distortion-keyholder
    restart: unless-stopped
    stop_grace_period: 45s
    env_file:
      - $DS_DIR/keyholder.env
    environment:
      KEYHOLDER_GATEWAY_URL: http://gateway:8080
      KEYHOLDER_REALM_ORIGIN: https://$GATEWAY_DOMAIN
      NODE_OPTIONS: --max-old-space-size=48 --max-semi-space-size=4
    volumes:
      - $DS_DIR/data/keyholder:/data
    read_only: true
    cap_drop: [ALL]
    security_opt: [no-new-privileges:true]
    healthcheck:
      test: [CMD, wget, -qO-, http://127.0.0.1:4010/health]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 60s
    mem_limit: 128m
    memswap_limit: 128m
    pids_limit: 64
    logging: *logging
    networks: [keyholder]

networks:
  default: {}
  # Gateway <-> chat relay only.
  chat:
    internal: true
  # Gateway <-> key holder only.
  keyholder:
    internal: true
EOF
  chmod 600 "$DS_DIR/compose.yml.new"
  mv "$DS_DIR/compose.yml.new" "$DS_DIR/compose.yml"
}

prepare_dirs() {
  local d
  for d in data/gateway data/relay data/keyholder data/p2p data/caddy secrets snapshots state config; do
    mkdir -p "$DS_DIR/$d"
  done
  chown 1654:1654 "$DS_DIR/data/gateway" "$DS_DIR/secrets"
  chown 1000:1000 "$DS_DIR/data/relay" "$DS_DIR/data/keyholder"
  chown 10001:10001 "$DS_DIR/data/p2p"
  chmod 700 "$DS_DIR/secrets" "$DS_DIR/snapshots" "$DS_DIR/state"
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
  systemctl daemon-reload
  systemctl enable --now distortion-nightly.timer >/dev/null 2>&1
  ok "Nightly at $DISTORTION_UPDATE_TIME $DISTORTION_UPDATE_TIMEZONE (systemd timer distortion-nightly)"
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
  local mode=$1 c target cur changed=() snap
  local -A next=()
  for c in "${COMPONENTS[@]}"; do next[$c]=$(comp_pin "$c"); done

  step "Checking Docker Hub for new images"
  while IFS= read -r c; do
    if ! target=$(target_pin "$c"); then warn "$c: could not read $(comp_ref "$c")"; continue; fi
    cur=$(comp_pin "$c")
    if [[ $target == "$cur" ]]; then ok "$c: up to date"
    elif quarantined "$target"; then warn "$c: ${target##*@sha256:} failed here before; skipped until a newer image"
    else ok "$c: new image ${target##*:} (was ${cur##*:})"; changed+=("$c"); next[$c]=$target; fi
  done < <(enabled_components)

  if ((${#changed[@]} == 0)); then say "  Nothing to update."; return 0; fi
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
    docker pull -q "${next[$c]}" >/dev/null || die "Could not download ${next[$c]}. Nothing was changed."
    ok "$c"
  done

  step "Updating"
  stop_writers
  if ! snap=$(take_snapshot pre-update 3); then
    dc up -d >/dev/null 2>&1 || true
    die "No copy of the data could be made, so nothing was changed. Free some disk space."
  fi
  ok "Data copied to $snap"
  cp -p "$DS_DIR/state/images.env" "$DS_DIR/state/images.prev.env"
  write_pins next
  load_pins
  render_all
  dc up -d --remove-orphans >/dev/null 2>&1 || true

  if wait_healthy 300; then
    ok "Updated: ${changed[*]}"
    history_log "updated ${changed[*]}: $(for c in "${changed[@]}"; do printf '%s ' "${next[$c]##*:}"; done)"
    docker image prune -f >/dev/null 2>&1 || true
    return 0
  fi

  warn "The new version did not become healthy (${changed[*]}; not ready: $(unhealthy_list)). Going back."
  for c in "${changed[@]}"; do echo "${next[$c]}" >>"$DS_DIR/state/quarantine"; done
  history_log "update failed, rolled back: ${changed[*]}"
  roll_back "$snap"
  return 1
}

roll_back() { # snapshot
  stop_writers
  restore_snapshot "$1"
  mv "$DS_DIR/state/images.prev.env" "$DS_DIR/state/images.env"
  load_pins
  render_all
  dc up -d --remove-orphans >/dev/null 2>&1 || true
  if wait_healthy 300; then ok "Back on the previous version, with the data from before the update."
  else warn "The previous version is not healthy either. See: distortion status, and docker logs distortion-gateway"; fi
}

do_backup() { # kind keep
  local snap
  stop_writers
  if snap=$(take_snapshot "$1" "$2"); then ok "Data copied to $snap"; history_log "backup $snap"
  else warn "Backup skipped."; fi
  dc up -d >/dev/null 2>&1 || true
  wait_healthy 180 || warn "Not every service is healthy after the backup: $(unhealthy_list)"
}

cmd_update() {
  require_installed
  lock_or_die
  do_update manual || die "The update failed and the server went back to the previous version. See: distortion status"
}

cmd_check() {
  require_installed
  do_update check
}

cmd_nightly() {
  require_installed
  lock_or_die
  history_log "nightly start"
  if livekit_busy && ! wait_idle 120; then
    history_log "nightly skipped: a call was live for 2 hours"
    return 0
  fi
  do_backup nightly 7
  if [[ $DISTORTION_AUTO_UPDATE == true ]]; then do_update nightly || true; fi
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
  snap=$(find "$DS_DIR/snapshots" -maxdepth 1 -name 'pre-update-*.tar' -printf '%f\n' 2>/dev/null | sort -r | head -n1)
  [[ -n $snap ]] || die "There is no copy of the data from before the last update."
  step "Go back to the version before the last update"
  say "  The data returns to $snap: anything written since that update is lost."
  confirm "Go back?" n || exit 0
  # The images being left are skipped by later updates until a newer one is published.
  local c pin
  while IFS= read -r c; do
    pin=$(comp_pin "$c")
    if [[ -n $pin ]]; then printf '%s\n' "$pin" >>"$DS_DIR/state/quarantine"; fi
  done < <(enabled_components)
  history_log "manual rollback to $snap"
  roll_back "$DS_DIR/snapshots/$snap"
}

# ================================================================ commands: keyholder, autoupdate, apply, self-update

cmd_keyholder() {
  require_installed
  step "Chat key holder"
  say "  The key holder is an account of your server that stays online and keeps the public text channels'"
  say "  key, so members can read them on a new device without waiting for someone else to be online."
  say "  1. In the Distortion app, create a NEW account for it (not yours), e.g. login 'keys'."
  say "  2. Enter that account's login and password here. They stay on this server ($DS_DIR/keyholder.env)."
  ask "Login of the key holder account" ""
  local login=$REPLY
  [[ $login =~ ^[A-Za-z0-9._-]{1,64}$ ]] || die "Use letters, digits, '.', '_' or '-' for the login."
  ask_secret "Its password" ""
  local pass=$REPLY
  [[ -n $pass && $pass != *"'"* && $pass != *$'\n'* ]] || die "The password must not be empty or contain a single quote (')."
  umask 077
  printf "KEYHOLDER_LOGIN=%s\nKEYHOLDER_PASSWORD='%s'\n" "$login" "$pass" >"$DS_DIR/keyholder.env"
  chmod 600 "$DS_DIR/keyholder.env"
  lock_or_die
  set_env_key DISTORTION_KEYHOLDER on
  local pin
  pin=$(target_pin keyholder) || die "Could not find the key holder image $(comp_ref keyholder)."
  docker pull -q "$pin" >/dev/null
  # shellcheck disable=SC2034 # read through write_pins' name reference
  local -A kpins=()
  local c
  for c in "${COMPONENTS[@]}"; do kpins[$c]=$(comp_pin "$c"); done
  # shellcheck disable=SC2034
  kpins[keyholder]=$pin
  write_pins kpins
  load_pins
  render_all
  dc up -d keyholder >/dev/null
  local t
  for ((t = 0; t < 120; t += 5)); do
    if container_ok distortion-keyholder; then ok "The key holder signed in and is running"; history_log "keyholder enabled"; return; fi
    sleep 5
  done
  warn "The key holder is not healthy yet. Check the login and password: docker logs distortion-keyholder"
}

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
  dc up -d --remove-orphans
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

# ================================================================ commands: status, uninstall

public_checks() {
  [[ $DISTORTION_TLS == caddy ]] || return 0
  # These go out to the public address and back; some providers do not allow that from inside.
  if curl -fsS --max-time 5 "https://$GATEWAY_DOMAIN/readyz" >/dev/null 2>&1; then ok "https://$GATEWAY_DOMAIN answers"
  else warn "https://$GATEWAY_DOMAIN does not answer from here (check from another computer too)"; fi
  if curl -fsS --max-time 5 "https://$LIVEKIT_DOMAIN/" >/dev/null 2>&1; then ok "https://$LIVEKIT_DOMAIN answers"
  else warn "https://$LIVEKIT_DOMAIN does not answer from here"; fi
  local rc=0
  curl -s -o /dev/null --max-time 5 "https://$TURN_DOMAIN/" 2>/dev/null || rc=$?
  case $rc in
    35|51|58|60) warn "The relay's certificate is not ready at $TURN_DOMAIN:443 yet" ;;
    6|7|28) warn "Could not reach $TURN_DOMAIN:443 (firewall?)" ;;
    *) ok "Relay TLS works at $TURN_DOMAIN:443" ;;
  esac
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
  if [[ $DISTORTION_KEYHOLDER != on ]]; then say "  ${DIM}keyholder   not set up (distortion keyholder)${R}"; fi
  say ""
  if curl -fsS --max-time 5 http://127.0.0.1:8082/readyz >/dev/null 2>&1; then ok "Gateway ready"; else warn "Gateway not ready"; fi
  local code
  code=$(owner_code)
  if [[ -n $code ]]; then
    warn "No owner yet. Owner invite (works once): https://$GATEWAY_DOMAIN/invite#t=$code"
  fi
  public_checks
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
  systemctl disable --now distortion-nightly.timer >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/distortion-nightly.service /etc/systemd/system/distortion-nightly.timer
  systemctl daemon-reload >/dev/null 2>&1 || true
  if [[ -f $DS_DIR/compose.yml && -f $DS_DIR/state/images.env ]]; then
    DISTORTION_KEYHOLDER=on DISTORTION_TLS=caddy dc down --remove-orphans >/dev/null 2>&1 || true
  fi
  local ids
  ids=$(docker ps -aq --filter "label=com.docker.compose.project=distortion" 2>/dev/null || true)
  # shellcheck disable=SC2086 # one id per word
  [[ -z $ids ]] || docker rm -f $ids >/dev/null
  rm -f "$DS_BIN" /etc/sysctl.d/99-zz-distortion-udp.conf /etc/systemd/journald.conf.d/50-distortion.conf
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
  say "  Then run ${B}distortion keyholder${R} to set up the chat key holder (a second, service account)."
}

closing() {
  step "Done"
  say "  ${B}Back up $DS_DIR/secrets/ somewhere safe, away from this server.${R}"
  say "  It holds the database key, the sign-in keys and the server's identity. The nightly copies in"
  say "  $DS_DIR/snapshots/ never include it, and without it nothing can be recovered."
  say ""
  if [[ $DISTORTION_TLS == external ]]; then
    say "  ${B}Your proxy must route, on port 443 by server name (SNI):${R}"
    say "    $GATEWAY_DOMAIN → http://127.0.0.1:8082   (HTTP/1.1 and WebSockets)"
    say "    $LIVEKIT_DOMAIN → http://127.0.0.1:7880   (HTTP/1.1 and WebSockets)"
    say "    $TURN_DOMAIN → TLS terminated, then raw TCP to 127.0.0.1:5349"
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
    if [[ -z $pin ]]; then
      pin=$(target_pin "$c") ||
        die "$(comp_ref "$c") is not published on Docker Hub yet. Nothing was started; your answers are saved in $DS_DIR/.env and are reused when you run this again."
    fi
    docker pull -q "$pin" >/dev/null || die "Could not download $pin"
    # shellcheck disable=SC2034
    pins[$c]=$pin
    ok "$c"
  done < <(enabled_components)
  write_pins pins
  load_pins
}

cmd_install() {
  preflight

  if installed; then
    load_env; load_pins
    ok "Distortion is already installed in $DS_DIR"
    cmd_status
    say ""
    say "  Commands: distortion help"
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
  prepare_dirs
  first_pins
  render_all
  step "Starting"
  dc up -d --remove-orphans
  if wait_healthy 300; then ok "All services healthy"
  else warn "Not ready after 5 minutes: $(unhealthy_list). See: distortion status"; fi
  history_log "installed"
  install_self
  install_timer
  public_checks
  show_claim
  closing
}

usage() {
  cat >&2 <<EOF
Distortion self-host ($SCRIPT_VERSION)

Install:   curl -fsSL $SCRIPT_URL | sudo bash

After installing (as root):
  distortion status              what runs, image versions, recent events
  distortion check               is there an update?
  distortion update [--now]      update now; --now even during a call
  distortion rollback            back to the version before the last update, with its data
  distortion backup [--now]      copy the data now (a few seconds of downtime)
  distortion keyholder           set up the chat key holder account
  distortion autoupdate on|off|time HH:MM [Zone]
  distortion apply               rewrite the configuration from $DS_DIR/.env and restart what changed
  distortion self-update         get the newest version of this script
  distortion uninstall           remove (keeps your data unless you confirm)

Options:  --yes   take every default and the answers given as environment variables (see README)
EOF
}

main() {
  local cmd=install arg rest=()
  for arg in "$@"; do
    case $arg in
      -y|--yes) ASSUME_YES=1 ;;
      --now) NOW=1 ;;
      -h|--help|help) usage; return ;;
      install|status|check|update|nightly|rollback|backup|keyholder|autoupdate|apply|self-update|uninstall)
        if [[ ${#rest[@]} == 0 && $cmd == install && $arg != install ]]; then cmd=$arg; else rest+=("$arg"); fi ;;
      *) if [[ $cmd == autoupdate ]]; then rest+=("$arg"); else usage; die "Unknown option: $arg"; fi ;;
    esac
  done
  trap 'on_error $LINENO' ERR
  open_tty
  case $cmd in
    install|rollback|keyholder|uninstall|self-update)
      if [[ $HAVE_TTY == 0 && $ASSUME_YES == 0 ]]; then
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
    keyholder) cmd_keyholder ;;
    autoupdate) cmd_autoupdate "${rest[@]}" ;;
    apply) cmd_apply ;;
    self-update) cmd_self_update ;;
    uninstall) cmd_uninstall ;;
  esac
}

main "$@"
