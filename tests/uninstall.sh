#!/usr/bin/env bash
# Run in a disposable Linux container with Bash/coreutils: it deletes files as root.
set -Eeuo pipefail
[[ -f /.dockerenv && ${VPS_OPTIMIZE_TEST_CONTAINER:-} == 1 ]] || { echo 'disposable Docker test container required' >&2; exit 1; }
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

bash -n "$repo/install.sh" "$repo/uninstall.sh"
bash "$repo/uninstall.sh" --help >/dev/null 2>&1
echo 'PASS: script syntax and help'

# ---- the folder guard
(
  # shellcheck disable=SC1090
  source <(sed '$d' "$repo/uninstall.sh")
  for bad in / /opt opt/distortion "" /opt/../etc /opt/; do
    if safe_dir "$bad"; then fail "safe_dir accepts '$bad'"; fi
  done
  safe_dir /opt/distortion || fail "safe_dir refuses /opt/distortion"
  safe_dir /srv/apps/distortion || fail "safe_dir refuses a deeper path"
)
if DS_DIR=/opt bash "$repo/uninstall.sh" --yes >/dev/null 2>&1; then fail "DS_DIR=/opt was accepted"; fi
[[ -d /opt ]] || fail "/opt is gone"
echo 'PASS: only a full install path is deleted'

# ---- the installer's record of its own firewall rules
(
  export DS_DIR="$work/rec"
  # shellcheck disable=SC1090
  source <(sed '$d' "$repo/install.sh")
  f="$DS_DIR/state/firewall"
  firewall_record ufw 7881/tcp
  firewall_record ufw 7881/tcp
  firewall_record iptables udp 50000:51000
  [[ $(cat "$f") == $'ufw 7881/tcp\niptables udp 50000:51000' ]] || fail "record: $(cat "$f")"
  [[ $(stat -c %a "$f") == 600 ]] || fail "record mode"
  firewall_forget ufw 7881/tcp
  [[ $(cat "$f") == 'iptables udp 50000:51000' ]] || fail "forget: $(cat "$f")"
  firewall_forget iptables udp 50000:51000
  [[ ! -s $f ]] || fail "forget of the last line"
  firewall_forget ufw 1/tcp
)
echo 'PASS: firewall rules are recorded once and forgotten'

# ---- a whole run against stand-ins for ufw, iptables, docker and systemctl
mkdir "$work/bin"
for tool in ufw iptables docker systemctl; do
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "%s $*" >>"%s"\n' "$tool" "$work/calls" >"$work/bin/$tool"
  chmod +x "$work/bin/$tool"
done
export PATH="$work/bin:$PATH"
dir="$work/opt/distortion"
mkdir -p "$dir/state" "$dir/data/gateway" "$dir/secrets"
echo secret >"$dir/secrets/db-key"; echo users >"$dir/data/gateway/users.json"
printf 'PIN_GATEWAY=docker.io/toughspirit/distortion-gateway@sha256:abc\n' >"$dir/state/images.env"
printf 'ufw 7881/tcp\nufw 50000:51000/udp\niptables udp 6881\nufw rm -rf /\nbogus 1 2\n' >"$dir/state/firewall"
touch /usr/local/bin/distortion

# No terminal and no --yes: nothing is removed.
if DS_DIR="$dir" setsid bash "$repo/uninstall.sh" </dev/null >/dev/null 2>&1; then fail "ran without a confirmation"; fi
[[ -f $dir/secrets/db-key && -f /usr/local/bin/distortion ]] || fail "removed without a confirmation"

DS_DIR="$dir" bash "$repo/uninstall.sh" --yes >/dev/null 2>&1 || fail "uninstall --yes failed"
[[ ! -e $dir ]] || fail "$dir is still there"
[[ -d $work/opt ]] || fail "the parent folder is gone"
[[ ! -e /usr/local/bin/distortion ]] || fail "the command is still there"
grep -qxF 'ufw delete allow 7881/tcp' "$work/calls" || fail "ufw rule not closed"
grep -qxF 'ufw delete allow 50000:51000/udp' "$work/calls" || fail "ufw range not closed"
grep -qxF 'iptables -D INPUT -p udp --dport 6881 -j ACCEPT' "$work/calls" || fail "iptables rule not closed"
[[ $(grep -c '^ufw delete' "$work/calls") == 2 ]] || fail "a rule that was not recorded was closed"
if grep -q '80/tcp\|443/tcp' "$work/calls"; then fail "a port the installer did not record was touched"; fi
grep -q 'systemctl disable --now distortion-nightly.timer' "$work/calls" || fail "timer not disabled"

# Again, with everything gone, and with no record: the firewall is left alone.
: >"$work/calls"
DS_DIR="$dir" bash "$repo/uninstall.sh" --yes >/dev/null 2>&1 || fail "a second run failed"
if grep -q '^ufw\|^iptables' "$work/calls"; then fail "the firewall was changed without a record"; fi
echo 'PASS: a run deletes the data, closes only the recorded rules, and can be repeated'
