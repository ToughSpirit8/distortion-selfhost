#!/usr/bin/env bash
# shellcheck disable=SC1091 # /etc/os-release is read on the server, not at lint time
# Distortion self-host installer.
#
#   curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/main/install.sh | sudo bash
#   curl -fsSL …/install.sh | sudo bash -s -- status
#   curl -fsSL …/install.sh | sudo bash -s -- uninstall
#
# It guides you through running your own Distortion server on one Linux x64 host: checks,
# Docker, network, domain names, firewall, settings, then hands over to the Distortion updater,
# which installs the release and keeps it updated.
#
# What this script expects from a published release (the contract with the gateway repository):
#   - docker.io/toughspirit/distortion-gateway:<branch> carries the self-host bundle and the label
#     io.distortion.updater=<updater image>@sha256:<digest>
#   - that updater image accepts: bootstrap <gateway image> | status
#     (inside its controller container: /app/distortion-updater status); bootstrap is safe to run
#     again: an unfinished bootstrap resumes with the release it recorded, whatever the tag says now
#   - the stack reads /opt/distortion/.env (written below); COMPOSE_PROFILES=tls starts the bundled
#     Caddy (Let's Encrypt with ACME_EMAIL for the three names, TURN/TLS by SNI on :443)
#   - the gateway writes a one-time owner claim code to /opt/distortion/secrets/owner-claim
#     while the server has no owner
#
# The whole script is inside main(), called on the last line, so a partial download runs nothing.

set -Eeuo pipefail

DS_REPO="${DS_REPO:-docker.io/toughspirit/distortion-gateway}"
DS_BRANCH="${DS_BRANCH:-main}"
DS_DIR="${DS_DIR:-/opt/distortion}"
UPDATER_LABEL="io.distortion.updater"
SCRIPT_URL="https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/main/install.sh"

ASSUME_YES=0
HAVE_TTY=0

# ---------------------------------------------------------------- output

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
  say "Run the same command again: the script picks up where it stopped."
}

# ---------------------------------------------------------------- input (always from the terminal: under curl|bash, stdin is this script)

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
  local def=${2:-y} hint
  [[ $def == y ]] && hint="Y/n" || hint="y/N"
  if [[ $ASSUME_YES == 1 || $HAVE_TTY == 0 ]]; then [[ $def == y ]]; return; fi
  while :; do
    printf '%s  %s [%s]: %s' "$B" "$1" "$hint" "$R" >&2
    local ans; IFS= read -r ans <&3 || die "No input."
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
    [[ $REPLY =~ ^[0-9]+$ ]] && ((REPLY >= 1 && REPLY <= $#)) && return
    [[ $ASSUME_YES == 1 ]] && die "Invalid choice: $REPLY"
  done
}

# ---------------------------------------------------------------- checks

valid_ipv4() { [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
valid_domain() { [[ ${#1} -le 253 && $1 =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]$ ]]; }
valid_email() { [[ $1 =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]]; }

port_busy() { # tcp|udp port
  local flag=-t; [[ $1 == udp ]] && flag=-u
  ss -H -l -n "$flag" "sport = :$2" 2>/dev/null | grep -q .
}

installed() { [[ -f $DS_DIR/state/installed.json ]]; }

preflight() {
  step "Checking this server"
  [[ $EUID -eq 0 ]] || die "Run it as root:  curl -fsSL $SCRIPT_URL | sudo bash"
  [[ $(uname -s) == Linux ]] || die "Distortion runs on Linux."
  [[ $(uname -m) == x86_64 ]] || die "Only x86_64 (amd64) servers are supported for now; this one is $(uname -m)."

  local id="" like="" pretty=""
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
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

  for tool in curl ss ip awk; do
    command -v "$tool" >/dev/null || die "'$tool' is missing. On Debian/Ubuntu: apt-get install -y curl iproute2 gawk"
  done

  local mem_kb disk_kb
  mem_kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
  if ((mem_kb < 1800000)); then warn "Only $((mem_kb / 1024)) MB of memory; 2 GB or more is recommended."
  else ok "Memory: $((mem_kb / 1024)) MB"; fi
  mkdir -p "$(dirname "$DS_DIR")"
  disk_kb=$(df -Pk "$(dirname "$DS_DIR")" | awk 'NR == 2 {print $4}')
  if ((disk_kb < 10000000)); then warn "Only $((disk_kb / 1048576)) GB free under $(dirname "$DS_DIR"); 10 GB or more is recommended."
  else ok "Free disk: $((disk_kb / 1048576)) GB"; fi
}

# ---------------------------------------------------------------- docker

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
  # shellcheck disable=SC1091
  id=$(. /etc/os-release; echo "$ID")
  # shellcheck disable=SC1091
  codename=$(. /etc/os-release; echo "${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}")
  if [[ $id != ubuntu && $id != debian ]]; then
    # A derivative (Mint, Pop!_OS, …): Docker's repository of the system it is built on.
    # shellcheck disable=SC1091
    if [[ -n $(. /etc/os-release; echo "${UBUNTU_CODENAME:-}") ]]; then id=ubuntu; else id=debian; fi
  fi
  [[ -n $codename ]] || die "Cannot tell this system's release name for Docker's repository."

  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl >/dev/null
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL "https://download.docker.com/linux/$id/gpg" -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/%s %s stable\n' \
    "$(dpkg --print-architecture)" "$id" "$codename" >/etc/apt/sources.list.d/docker.list
  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null
  systemctl enable --now docker >/dev/null 2>&1 || true
  docker info >/dev/null 2>&1 || die "Docker was installed but does not start. See: journalctl -u docker"
  ok "$(docker --version)"
}

# ---------------------------------------------------------------- network

PUBLIC_IP="" RTC_INTERFACE="${RTC_INTERFACE:-}" BEHIND_NAT=0

detect_network() {
  step "Network"
  local u ip=""
  for u in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
    ip=$(curl -4 -fsS --max-time 6 "$u" 2>/dev/null | tr -d '[:space:]') || ip=""
    valid_ipv4 "$ip" && break
    ip=""
  done
  local dev
  dev=$(ip -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')

  ask "Public IPv4 address of this server" "${NODE_PUBLIC_IP:-$ip}"
  valid_ipv4 "$REPLY" || die "'$REPLY' is not an IPv4 address."
  PUBLIC_IP=$REPLY
  ask "Network interface that carries it" "${RTC_INTERFACE:-${dev:-eth0}}"
  [[ $REPLY =~ ^[A-Za-z0-9_.:-]+$ ]] || die "'$REPLY' is not an interface name."
  RTC_INTERFACE=$REPLY

  if ip -4 -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -qx "$PUBLIC_IP"; then
    ok "$PUBLIC_IP is on $RTC_INTERFACE"
  else
    BEHIND_NAT=1
    warn "$PUBLIC_IP is not on any interface of this machine: it is behind NAT (a home router or a cloud with private addresses)."
    say "    Calls need every port below forwarded from $PUBLIC_IP to this machine, with the same numbers."
    say "    Cloud servers (AWS, GCP, Oracle, …) do this when the ports are open in the provider's firewall."
    confirm "Continue?" y || exit 1
  fi
}

# ---------------------------------------------------------------- domains

GATEWAY_DOMAIN="${GATEWAY_DOMAIN:-}" LIVEKIT_DOMAIN="${LIVEKIT_DOMAIN:-}" TURN_DOMAIN="${TURN_DOMAIN:-}"

resolve_a() { # name -> A records, one per line (asks Cloudflare's public DNS, so local caches do not lie)
  curl -fsS --max-time 6 -H 'accept: application/dns-json' \
    "https://cloudflare-dns.com/dns-query?name=$1&type=A" 2>/dev/null |
    grep -o '"data":"[0-9.]*"' | cut -d'"' -f4 || true
}

dns_ready() {
  local name all=0 got
  for name in "$GATEWAY_DOMAIN" "$LIVEKIT_DOMAIN" "$TURN_DOMAIN"; do
    got=$(resolve_a "$name" | tr '\n' ' ')
    if grep -qw "$PUBLIC_IP" <<<"$got"; then ok "$name → $PUBLIC_IP"
    else warn "$name → ${got:-nothing yet}"; all=1; fi
  done
  return $all
}

wait_dns() {
  say "  Checking that all three names point at $PUBLIC_IP …"
  local tries=0
  until dns_ready; do
    tries=$((tries + 1))
    if [[ $ASSUME_YES == 1 || $HAVE_TTY == 0 ]]; then
      ((tries < 30)) || die "The names still do not point at $PUBLIC_IP after 5 minutes."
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
  say "  Your server needs three names that point at $PUBLIC_IP:"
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

  local base="" dashed kind=$REPLY
  case $kind in
    1)
      ask "Your domain (e.g. example.com; the names become gateway.example.com, …)" "${BASE_DOMAIN:-}"
      base=${REPLY,,}; valid_domain "$base" || die "'$base' is not a domain name."
      ;;
    2)
      dashed=${PUBLIC_IP//./-}
      base="$dashed.sslip.io"
      warn "sslip.io names are shared by many people: certificates can hit Let's Encrypt's weekly limits."
      warn "Fine to try Distortion; use your own domain for a server people rely on."
      ;;
    3)
      ask "Your DuckDNS name, without .duckdns.org" "${DUCKDNS_NAME:-}"
      local sub=${REPLY,,}; sub=${sub%.duckdns.org}
      [[ $sub =~ ^[a-z0-9-]+$ ]] || die "'$sub' is not a DuckDNS name."
      ask_secret "Your DuckDNS token (shown on duckdns.org after you sign in)" "${DUCKDNS_TOKEN:-}"
      local token=$REPLY answer
      answer=$(curl -fsS --max-time 10 "https://www.duckdns.org/update?domains=$sub&token=$token&ip=$PUBLIC_IP" || true)
      [[ $answer == OK ]] || die "DuckDNS refused the update (answer: '${answer:-none}'). Check the name and the token."
      ok "$sub.duckdns.org now points at $PUBLIC_IP (the token is not saved; run this again if your IP changes)"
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
  local n
  for n in "$GATEWAY_DOMAIN" "$LIVEKIT_DOMAIN" "$TURN_DOMAIN"; do valid_domain "$n" || die "'$n' is not a domain name."; done
  [[ $GATEWAY_DOMAIN != "$LIVEKIT_DOMAIN" && $GATEWAY_DOMAIN != "$TURN_DOMAIN" && $LIVEKIT_DOMAIN != "$TURN_DOMAIN" ]] ||
    die "The three names must be different."

  if [[ $kind == 1 ]]; then
    say ""
    say "  Create these DNS records at your domain provider (type A, value $PUBLIC_IP):"
    say "    $GATEWAY_DOMAIN"
    say "    $LIVEKIT_DOMAIN"
    say "    $TURN_DOMAIN"
    say "  Turn off any proxying (e.g. Cloudflare's orange cloud): voice cannot pass through it."
  fi
  wait_dns
}

# ---------------------------------------------------------------- TLS, firewall, settings

TLS_MODE="${TLS_MODE:-}"

choose_tls() {
  step "HTTPS"
  local def=1
  if port_busy tcp 80 || port_busy tcp 443; then
    warn "Something on this server already uses port 80 or 443."
    def=2
  fi
  case $TLS_MODE in caddy) def=1 ;; external) def=2 ;; esac
  choose "Who handles HTTPS?" "$def" \
    "Distortion does (recommended: free certificates from Let's Encrypt, nothing else to set up)" \
    "My own reverse proxy already does (you add three routes yourself)"
  if [[ $REPLY == 1 ]]; then
    TLS_MODE=caddy
    if port_busy tcp 80 || port_busy tcp 443; then
      die "Ports 80/443 are in use. Stop what uses them ($(ss -H -ltnp 'sport = :443' 'or sport = :80' 2>/dev/null | grep -o 'users:(("[^"]*' | cut -d'"' -f2 | sort -u | tr '\n' ' ')) or choose your own proxy."
    fi
  else
    TLS_MODE=external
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
      local r; for r in "${FIREWALL_RULES[@]}"; do ufw allow "$r" >/dev/null; done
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

ACME_EMAIL="${ACME_EMAIL:-}" AUTO_UPDATE="${AUTO_UPDATE:-}" UPDATE_TIME="${UPDATE_TIME:-}" UPDATE_TZ="${UPDATE_TZ:-}"

settings() {
  step "Settings"
  ask "Your email (for certificate notices and the web-push contact)" "$ACME_EMAIL"
  valid_email "$REPLY" || die "'$REPLY' is not an email address."
  ACME_EMAIL=$REPLY

  local tz
  tz=$(timedatectl show -p Timezone --value 2>/dev/null || true)
  [[ -n $tz ]] || tz=$(cat /etc/timezone 2>/dev/null || echo UTC)
  if [[ -z $AUTO_UPDATE ]]; then
    if confirm "Install Distortion updates automatically (each night, with a 5-minute notice to people online)?" y
    then AUTO_UPDATE=true; else AUTO_UPDATE=false; fi
  fi
  if [[ $AUTO_UPDATE == true ]]; then
    ask "Time to check for updates (HH:MM)" "${UPDATE_TIME:-05:00}"
    [[ $REPLY =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die "'$REPLY' is not a time like 05:00."
    UPDATE_TIME=$REPLY
    ask "Time zone for that time" "${UPDATE_TZ:-$tz}"
    [[ -e /usr/share/zoneinfo/$REPLY || $REPLY == UTC ]] || die "'$REPLY' is not a known time zone."
    UPDATE_TZ=$REPLY
  else
    UPDATE_TIME=${UPDATE_TIME:-05:00}; UPDATE_TZ=${UPDATE_TZ:-$tz}
  fi
}

random_alnum() { head -c 1024 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | cut -c "1-$1"; }

write_env() {
  step "Writing the configuration"
  umask 077
  mkdir -p "$DS_DIR"
  chmod 700 "$DS_DIR"
  local key secret
  key="API$(random_alnum 12)"
  secret=$(random_alnum 48)
  {
    echo "# Written by distortion-selfhost install.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ)."
    echo "# Keep this file private (mode 600). The updater and the stack read it."
    echo "DISTORTION_INSTALL_DIR=$DS_DIR"
    echo "DISTORTION_UPDATE_REPOSITORY=$DS_REPO"
    echo "DISTORTION_UPDATE_BRANCH=$DS_BRANCH"
    echo "DISTORTION_AUTO_UPDATE=$AUTO_UPDATE"
    echo "DISTORTION_UPDATE_TIME=$UPDATE_TIME"
    echo "DISTORTION_UPDATE_TIMEZONE=$UPDATE_TZ"
    if [[ $TLS_MODE == caddy ]]; then echo "COMPOSE_PROFILES=tls"; fi
    echo "GATEWAY_DOMAIN=$GATEWAY_DOMAIN"
    echo "LIVEKIT_DOMAIN=$LIVEKIT_DOMAIN"
    echo "TURN_DOMAIN=$TURN_DOMAIN"
    echo "ACME_EMAIL=$ACME_EMAIL"
    echo "VAPID_SUBJECT=mailto:$ACME_EMAIL"
    echo "LIVEKIT_KEYS=$key: $secret"
    echo "NODE_PUBLIC_IP=$PUBLIC_IP"
    echo "RTC_INTERFACE=$RTC_INTERFACE"
    echo "RTC_PORT_RANGE_START=50000"
    echo "RTC_PORT_RANGE_END=51000"
    echo "TURN_UDP_PORT=3478"
  } >"$DS_DIR/.env.new"
  chmod 600 "$DS_DIR/.env.new"
  mv "$DS_DIR/.env.new" "$DS_DIR/.env"
  ok "$DS_DIR/.env"
}

summary() {
  step "Ready to install"
  say "  Gateway   https://$GATEWAY_DOMAIN"
  say "  Voice     $LIVEKIT_DOMAIN"
  say "  Relay     $TURN_DOMAIN"
  local nat=""
  if [[ $BEHIND_NAT == 1 ]]; then nat=" (behind NAT)"; fi
  say "  Server    $PUBLIC_IP on $RTC_INTERFACE$nat"
  say "  HTTPS     $([[ $TLS_MODE == caddy ]] && echo 'by Distortion (Let'"'"'s Encrypt)' || echo 'by your own proxy')"
  say "  Updates   $([[ $AUTO_UPDATE == true ]] && echo "automatic, $UPDATE_TIME $UPDATE_TZ" || echo 'manual')"
  say "  Files     $DS_DIR"
  confirm "Install now?" y || die "Cancelled. Nothing was installed; $DS_DIR/.env is kept for next time."
}

# ---------------------------------------------------------------- release

UPDATER_IMAGE=""

find_release() {
  step "Fetching the Distortion release"
  docker pull -q "$DS_REPO:$DS_BRANCH" >/dev/null 2>&1 ||
    die "No Distortion release is published at $DS_REPO:$DS_BRANCH yet. Nothing was installed; your answers are saved in $DS_DIR/.env and are reused when you run this again."
  UPDATER_IMAGE=$(docker image inspect --format "{{ index .Config.Labels \"$UPDATER_LABEL\" }}" "$DS_REPO:$DS_BRANCH" 2>/dev/null || true)
  [[ $UPDATER_IMAGE == *@sha256:* ]] ||
    die "$DS_REPO:$DS_BRANCH is not a self-host release (it has no $UPDATER_LABEL label). Try again after the next release."
  ok "$DS_REPO:$DS_BRANCH"
  ok "Updater $UPDATER_IMAGE"
}

run_updater() { # bootstrap <image>
  docker run --rm --network host \
    --env-file "$DS_DIR/.env" \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v "$DS_DIR:$DS_DIR" \
    "$UPDATER_IMAGE" "$@"
}

# ---------------------------------------------------------------- after install

gateway_url() { [[ $TLS_MODE == caddy ]] && echo "https://$GATEWAY_DOMAIN" || echo "http://127.0.0.1:8082"; }

wait_ready() {
  step "Waiting for the server to start"
  local url i
  url="$(gateway_url)/readyz"
  for ((i = 0; i < 60; i++)); do
    if curl -fsS --max-time 5 "$url" >/dev/null 2>&1; then ok "Gateway answers at $url"; break; fi
    if ((i % 6 == 0)); then say "  … still starting (certificates can take a minute)"; fi
    sleep 5
  done
  ((i < 60)) || warn "The gateway did not answer at $url within 5 minutes. See: $0 status"

  [[ $TLS_MODE == caddy ]] || return 0
  # These checks go out to the public address and back; some providers do not allow that from inside.
  if curl -fsS --max-time 5 "https://$LIVEKIT_DOMAIN/" >/dev/null 2>&1; then ok "Voice answers at https://$LIVEKIT_DOMAIN"
  else warn "Voice did not answer at https://$LIVEKIT_DOMAIN (check it from another computer too)"; fi
  local rc=0
  curl -s -o /dev/null --max-time 5 "https://$TURN_DOMAIN/" 2>/dev/null || rc=$?
  case $rc in
    35|51|58|60) warn "The relay's certificate is not ready at $TURN_DOMAIN:443 yet" ;;
    6|7|28) warn "Could not reach $TURN_DOMAIN:443 (firewall?)" ;;
    *) ok "Relay TLS works at $TURN_DOMAIN:443" ;;
  esac
}

show_claim() {
  local f="$DS_DIR/secrets/owner-claim" i code=""
  for ((i = 0; i < 30; i++)); do
    if [[ -s $f ]]; then code=$(tr -d '[:space:]' <"$f"); break; fi
    sleep 2
  done
  step "Make yourself the owner"
  say "  1. Install the Distortion app on your computer."
  say "  2. Add a server:  ${B}https://$GATEWAY_DOMAIN${R}"
  say "  3. Create your account."
  if [[ -n $code ]]; then
    say "     When it asks for the owner code, enter:  ${B}${GRN}$code${R}"
    say "     The code works once. Until it is used, nobody else can become the owner."
  else
    warn "This release has no owner code: the first account created becomes the owner."
    warn "Create yours right now, before anyone else finds the server."
  fi
}

closing() {
  step "Done"
  say "  ${B}Back up these files somewhere safe, away from this server:${R}"
  say "    $DS_DIR/secrets/   (database key, sign-in keys, the server's identity)"
  say "  Losing them means losing every account and message; daily backups of the data"
  say "  are kept in $DS_DIR/backups/ but never include these keys."
  say ""
  if [[ $TLS_MODE == external ]]; then
    say "  ${B}Your proxy must route, on port 443 by server name (SNI):${R}"
    say "    $GATEWAY_DOMAIN → http://127.0.0.1:8082   (HTTP/1.1 and WebSockets)"
    say "    $LIVEKIT_DOMAIN → http://127.0.0.1:7880   (HTTP/1.1 and WebSockets)"
    say "    $TURN_DOMAIN → TLS terminated, then raw TCP to 127.0.0.1:5349"
    say ""
  fi
  say "  Status:     curl -fsSL $SCRIPT_URL | sudo bash -s -- status"
  say "  Files:      $DS_DIR"
  say "  To list it publicly, open Server settings → Discovery in the app."
}

# ---------------------------------------------------------------- commands

load_env() {
  [[ -f $DS_DIR/.env ]] || return 1
  local line k v
  while IFS= read -r line; do
    [[ $line =~ ^([A-Z_]+)=(.*)$ ]] || continue
    k=${BASH_REMATCH[1]}; v=${BASH_REMATCH[2]}
    case $k in
      GATEWAY_DOMAIN|LIVEKIT_DOMAIN|TURN_DOMAIN|ACME_EMAIL) printf -v "$k" '%s' "$v" ;;
      NODE_PUBLIC_IP) PUBLIC_IP=$v ;;
      RTC_INTERFACE) RTC_INTERFACE=$v ;;
      DISTORTION_AUTO_UPDATE) AUTO_UPDATE=$v ;;
      DISTORTION_UPDATE_TIME) UPDATE_TIME=$v ;;
      DISTORTION_UPDATE_TIMEZONE) UPDATE_TZ=$v ;;
      COMPOSE_PROFILES) if [[ $v == *tls* ]]; then TLS_MODE=caddy; fi ;;
    esac
  done <"$DS_DIR/.env"
  [[ -n $TLS_MODE ]] || TLS_MODE=external
}

cmd_status() {
  [[ $EUID -eq 0 ]] || die "Run it as root (sudo)."
  load_env || die "Distortion is not installed here ($DS_DIR/.env is missing)."
  step "Distortion at $DS_DIR"
  if installed; then ok "Installed"; else warn "Installation not finished: run the installer again to continue."; fi
  say ""
  docker ps -a --filter "label=com.docker.compose.project=distortion" \
    --filter "label=com.docker.compose.project=distortion-updater" \
    --format 'table {{.Names}}\t{{.Status}}' 2>/dev/null || warn "Docker is not available."
  say ""
  if curl -fsS --max-time 5 "$(gateway_url)/readyz" >/dev/null 2>&1; then ok "Gateway ready at $(gateway_url)"
  else warn "Gateway not ready at $(gateway_url)"; fi
  local cid
  cid=$(docker ps -q --filter "label=com.docker.compose.project=distortion-updater" 2>/dev/null | head -n1)
  if [[ -n $cid ]]; then
    say ""; docker exec "$cid" /app/distortion-updater status || true
  fi
}

cmd_uninstall() {
  [[ $EUID -eq 0 ]] || die "Run it as root (sudo)."
  load_env || true
  step "Uninstall Distortion"
  confirm "Stop and remove the Distortion containers?" n || exit 0
  local p ids
  for p in distortion-updater distortion; do
    ids=$(docker ps -aq --filter "label=com.docker.compose.project=$p" 2>/dev/null || true)
    # shellcheck disable=SC2086 # one id per word
    [[ -z $ids ]] || docker rm -f $ids >/dev/null
    ids=$(docker network ls -q --filter "label=com.docker.compose.project=$p" 2>/dev/null || true)
    # shellcheck disable=SC2086
    [[ -z $ids ]] || docker network rm $ids >/dev/null 2>&1 || true
  done
  ok "Containers removed"
  [[ -d $DS_DIR ]] || return 0
  say ""
  say "  ${B}$DS_DIR still holds all accounts, messages, backups and the server's keys.${R}"
  say "  Deleting it cannot be undone."
  if [[ $HAVE_TTY == 1 && -n ${GATEWAY_DOMAIN:-} ]]; then
    ask "To delete it too, type the gateway name ($GATEWAY_DOMAIN); anything else keeps it" ""
    if [[ $REPLY == "$GATEWAY_DOMAIN" ]]; then rm -rf -- "$DS_DIR"; ok "Deleted $DS_DIR"; return; fi
  fi
  ok "Kept $DS_DIR"
}

cmd_install() {
  preflight

  if installed; then
    load_env || true
    ok "Distortion is already installed in $DS_DIR"
    cmd_status
    return
  fi

  install_docker

  if [[ -f $DS_DIR/.env ]] && load_env && [[ -n $GATEWAY_DOMAIN ]]; then
    step "An earlier installation was not finished"
    say "  Gateway $GATEWAY_DOMAIN, voice $LIVEKIT_DOMAIN, relay $TURN_DOMAIN"
    if confirm "Continue with these settings?" y; then
      find_release
      step "Installing"
      run_updater bootstrap "$DS_REPO:$DS_BRANCH"
      wait_ready; show_claim; closing
      return
    fi
    GATEWAY_DOMAIN="" LIVEKIT_DOMAIN="" TURN_DOMAIN="" TLS_MODE=""
  fi

  detect_network
  choose_tls
  check_ports
  choose_domains
  firewall
  settings
  summary
  write_env
  find_release
  step "Installing (this downloads about 1 GB the first time)"
  run_updater bootstrap "$DS_REPO:$DS_BRANCH"
  ok "Installed"
  wait_ready
  show_claim
  closing
}

usage() {
  cat >&2 <<EOF
Distortion self-host installer

  curl -fsSL $SCRIPT_URL | sudo bash                    install (guided)
  curl -fsSL $SCRIPT_URL | sudo bash -s -- status       show what is running
  curl -fsSL $SCRIPT_URL | sudo bash -s -- uninstall    remove (keeps your data unless you confirm)

Options:  --yes   take every default and the answers given as environment variables (see README)
EOF
}

main() {
  local cmd=install arg
  for arg in "$@"; do
    case $arg in
      install|status|uninstall) cmd=$arg ;;
      -y|--yes) ASSUME_YES=1 ;;
      -h|--help|help) usage; return ;;
      *) usage; die "Unknown option: $arg" ;;
    esac
  done
  trap 'on_error $LINENO' ERR
  open_tty
  say "${B}Distortion self-host${R} ${DIM}($DS_REPO:$DS_BRANCH → $DS_DIR)${R}"
  if [[ $cmd != status && $HAVE_TTY == 0 && $ASSUME_YES == 0 ]]; then
    die "No terminal to ask questions in. Run it from a terminal, or add --yes with the answers as environment variables (see README)."
  fi
  case $cmd in
    install) cmd_install ;;
    status) cmd_status ;;
    uninstall) cmd_uninstall ;;
  esac
}

main "$@"
