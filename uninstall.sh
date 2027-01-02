#!/usr/bin/env bash
# Distortion self-host: remove everything.
#
#   curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/refs/tags/servers/uninstall.sh | sudo bash
#   … | sudo bash -s -- --yes      no question
#
# Removes the containers the installer made (no other container, and no named volume), their networks and images,
# the `distortion` command and its timers, the system settings the installer wrote, the firewall rules the installer
# added itself, and /opt/distortion with all accounts,
# messages, files, backups and keys. It cannot be undone.
# Docker stays, and so do the optional server baseline, the hosting provider's firewall and the DNS records.
#
# It needs neither the `distortion` command nor a readable configuration, so it also cleans up a broken install, and
# it can be run again: what is already gone is skipped.
#
# The whole script is inside functions called from the last line, so a partial download runs nothing.

set -Eeuo pipefail

DS_DIR="${DS_DIR:-/opt/distortion}"
DS_BIN="/usr/local/bin/distortion"
PROJECT_LABEL="com.docker.compose.project=distortion"
# The container names install.sh gives (distortion-<name>).
OWN_CONTAINERS=(gateway keyholder chat-relay p2p external-integrations gifs livekit caddy buffer)
ASSUME_YES=0

if [[ -t 2 ]]; then
  B=$'\e[1m'; RED=$'\e[31m'; GRN=$'\e[32m'; YEL=$'\e[33m'; CYN=$'\e[36m'; R=$'\e[0m'
else
  B=; RED=; GRN=; YEL=; CYN=; R=
fi

say()  { printf '%s\n' "$*" >&2; }
step() { printf '\n%s==> %s%s\n' "$B$CYN" "$*" "$R" >&2; }
ok()   { printf '%s  ✓ %s%s\n' "$GRN" "$*" "$R" >&2; }
warn() { printf '%s  ! %s%s\n' "$YEL" "$*" "$R" >&2; }
die()  { printf '\n%sError: %s%s\n' "$RED$B" "$*" "$R" >&2; exit 1; }

usage() {
  say "Usage: uninstall.sh [--yes]"
  say "  Removes Distortion and all of its data from this server. --yes skips the question."
  say "  DS_DIR=/path  the folder Distortion was installed in (default /opt/distortion)"
}

# The folder that is deleted whole: an absolute path at least two levels deep, so never / or /opt.
safe_dir() { [[ $1 =~ ^/[^/]+(/[^/]+)+$ && $1 != *..* ]]; }

have_docker() { command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; }

confirm_delete() {
  say ""
  say "  ${B}This removes Distortion from this server:${R}"
  say "    the containers, networks and images; the distortion command and its timers;"
  say "    ${B}$DS_DIR with every account, message, file, backup and the server's keys.${R}"
  say "  It cannot be undone."
  if [[ $ASSUME_YES == 1 ]]; then return 0; fi
  local ans
  { exec 3</dev/tty; } 2>/dev/null || die "No terminal to ask in. Run it from a terminal, or add --yes:  … | sudo bash -s -- --yes"
  printf '%s  Type "delete" to go on: %s' "$B" "$R" >&2
  IFS= read -r ans <&3 || ans=""
  [[ $ans == delete ]] || die "Cancelled. Nothing was removed."
}

remove_timers() {
  step "Timers"
  command -v systemctl >/dev/null 2>&1 || { ok "No systemd here"; return 0; }
  local u
  systemctl disable distortion-resume.service >/dev/null 2>&1 || true
  for u in nightly ipwatch traffic resume; do
    systemctl disable --now "distortion-$u.timer" >/dev/null 2>&1 || true
    systemctl stop "distortion-$u.service" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/distortion-$u.service" "/etc/systemd/system/distortion-$u.timer"
  done
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl reset-failed "distortion-*" >/dev/null 2>&1 || true
  ok "Timers removed"
}

remove_docker() {
  step "Containers, networks and images"
  if ! have_docker; then warn "Docker is not running here: no container or image was removed."; return 0; fi
  local ids images=() img kept=0 line
  # Only what the installer made: the containers of its compose project in $DS_DIR, and its own container names in
  # case their labels are gone. Any other container stays, also one whose name starts with "distortion-".
  ids=$( {
    docker ps -aq --filter "label=$PROJECT_LABEL" --filter "label=com.docker.compose.project.working_dir=$DS_DIR"
    for img in "${OWN_CONTAINERS[@]}"; do docker ps -aq --filter "name=^/?distortion-$img\$"; done
  } 2>/dev/null | sort -u)
  # The images are noted before the containers go: what they ran, and what the pins name.
  for img in $ids; do images+=("$(docker inspect -f '{{.Image}}' "$img" 2>/dev/null || true)"); done
  # state/previous holds the pins of the version before the last update.
  while IFS= read -r line; do
    if [[ $line =~ ^PIN_[A-Z0-9_]+=(.+)$ ]]; then images+=("${BASH_REMATCH[1]}"); fi
  done < <(cat "$DS_DIR/state/images.env" "$DS_DIR/state/previous/images.env" 2>/dev/null)
  # shellcheck disable=SC2086 # one id per word
  if [[ -n $ids ]]; then docker rm -f -v $ids >/dev/null 2>&1 || true; fi
  ids=$(docker network ls -q --filter "label=$PROJECT_LABEL" 2>/dev/null || true)
  # shellcheck disable=SC2086
  if [[ -n $ids ]]; then docker network rm $ids >/dev/null 2>&1 || true; fi
  for img in $(printf '%s\n' "${images[@]:-}" | sort -u); do
    docker image inspect "$img" >/dev/null 2>&1 || continue
    docker rmi "$img" >/dev/null 2>&1 || kept=$((kept + 1))
  done
  ok "Containers, networks and images removed"
  if ((kept > 0)); then warn "$kept image(s) are used by something else on this server and were kept."; fi
}

# Only the rules install.sh wrote down as its own ($DS_DIR/state/firewall) are closed.
remove_firewall() {
  step "Firewall"
  local f="$DS_DIR/state/firewall" kind a b n=0 ipt=0
  if [[ ! -s $f ]]; then
    ok "No record of firewall rules added by the installer: the firewall is left as it is"
    say "    If you opened ports for Distortion, close them yourself: TCP 80, 443, 7881 and"
    say "    UDP 3478, 6881, 50000-51000, 30000-40000 (80 and 443 only if nothing else uses them)."
    return 0
  fi
  while read -r kind a b; do
    case $kind in
      ufw)
        [[ $a =~ ^[0-9]+(:[0-9]+)?/(tcp|udp)$ ]] || continue
        if ufw delete allow "$a" </dev/null >/dev/null 2>&1; then n=$((n + 1)); fi ;;
      iptables)
        [[ $a =~ ^(tcp|udp)$ && $b =~ ^[0-9]+(:[0-9]+)?$ ]] || continue
        if iptables -D INPUT -p "$a" --dport "$b" -j ACCEPT 2>/dev/null; then n=$((n + 1)); ipt=1; fi ;;
    esac
  done <"$f"
  if [[ $ipt == 1 ]]; then
    if command -v netfilter-persistent >/dev/null 2>&1; then netfilter-persistent save >/dev/null 2>&1 || true
    elif [[ -d /etc/iptables ]]; then iptables-save >/etc/iptables/rules.v4 2>/dev/null || true; fi
  fi
  ok "Closed $n firewall rule(s) the installer had added; ports that were open before it are untouched"
}

remove_host_files() {
  step "Command and system settings"
  rm -f "$DS_BIN" /etc/sysctl.d/99-zz-distortion-udp.conf /etc/sysctl.d/99-zz-distortion.conf \
    /etc/sysctl.d/99-zzz-distortion.conf /etc/modules-load.d/distortion.conf
  if [[ -f /etc/systemd/journald.conf.d/50-distortion.conf ]]; then
    rm -f /etc/systemd/journald.conf.d/50-distortion.conf
    systemctl restart systemd-journald >/dev/null 2>&1 || true
  fi
  ok "Removed (network settings in memory return to the system's defaults at the next reboot)"
}

remove_data() {
  step "Data"
  if [[ ! -e $DS_DIR ]]; then ok "$DS_DIR is not there"; return 0; fi
  # A folder inside that is a mount of its own (a disk given to buffered streaming) is emptied; the mount stays.
  rm -rf --one-file-system -- "${DS_DIR:?}" 2>/dev/null || true
  if [[ -e $DS_DIR ]]; then
    find "$DS_DIR" -mindepth 1 -delete 2>/dev/null || true
    rm -rf -- "${DS_DIR:?}" 2>/dev/null || true
  fi
  if [[ -e $DS_DIR ]]; then
    warn "$DS_DIR could not be removed whole (a disk is mounted inside it?). What is left:"
    find "$DS_DIR" -maxdepth 3 2>/dev/null | head -n 20 | sed 's/^/      /' >&2
  else
    ok "Deleted $DS_DIR"
  fi
}

main() {
  local arg
  for arg in "$@"; do
    case $arg in
      -y|--yes) ASSUME_YES=1 ;;
      -h|--help|help) usage; return 0 ;;
      *) usage; die "Unknown option: $arg" ;;
    esac
  done
  [[ $EUID -eq 0 ]] || die "Run it as root (sudo)."
  safe_dir "$DS_DIR" || die "DS_DIR='$DS_DIR' is not a folder this script deletes: give the full path Distortion was installed in."
  say "${B}Distortion self-host: uninstall${R}"
  confirm_delete
  remove_timers
  remove_docker
  remove_firewall
  remove_host_files
  remove_data
  step "Done"
  say "  Left on purpose: Docker; the optional server baseline (swap, kdump, time zone); your hosting provider's"
  say "  firewall (for example the Hetzner firewall distortion-<id>) and your DNS records."
}

main "$@"
