#!/bin/sh
# Prepares one server before its containers start (the init container "setup"): its folders and LiveKit key on its
# volume, a copy of its data when the version changed, and the configuration that depends on the server's number.
set -eu
umask 077

DATA=/data     # the server's volume
RUN=/run/distortion # in memory: what the gateway and LiveKit read at their start

say() { echo "setup: $*"; }
die() { echo "setup: ERROR: $*" >&2; exit 1; }

servers=$(cat /setup/servers)
[ "$ORDINAL" -lt "$servers" ] ||
  die "this release has $servers servers, so number $ORDINAL has no address or ports. Change replicas with helm upgrade, not with kubectl scale."

touch "$DATA/.write-test" 2>/dev/null && rm -f "$DATA/.write-test" ||
  die "the volume cannot be written by user $(id -u). Its storage class must honour fsGroup, or give the volume to user 1654."
mkdir -p "$DATA/gateway" "$DATA/secrets" "$DATA/relay" "$DATA/keyholder" "$DATA/p2p" "$DATA/gifs" "$DATA/gifs-keys" "$DATA/copies"

# ---------------------------------------------------------------- copies and restore

# The databases, the settings files and the keys: everything a gateway of another version may change. Left out: files
# that are only added and removed (chat files, GIFs), logs, and what p2p downloads again.
SKIP="chatblobs logs snapshots bug-reports"

copy_data() { # name
  set --  "$1" gateway secrets relay keyholder
  name=$1; shift
  excluded=""
  for s in $SKIP; do excluded="$excluded --exclude=gateway/$s"; done
  # shellcheck disable=SC2086 # a list of options
  if ! tar -C "$DATA" $excluded -cf "$DATA/copies/$name.part" "$@"; then
    rm -f "$DATA/copies/$name.part"
    die "the copy of the data before the update could not be written (is the volume full?). Nothing was changed."
  fi
  mv "$DATA/copies/$name.part" "$DATA/copies/$name.tar"
  say "copied the data to copies/$name.tar"
  # Kept: the three newest, and everything of the last 14 days. Going back and forth between versions makes a copy each
  # time, and must not push out the only one an older version can still read.
  recent=$(date -u -d '14 days ago' +%Y%m%d)
  # shellcheck disable=SC2010 # the names are dates
  ls -1 "$DATA/copies" | grep '\.tar$' | sort -r | tail -n +4 | while read -r old; do
    [ "${old%%-*}" -ge "$recent" ] || rm -f "$DATA/copies/$old"
  done
}

# Puts the unpacked copy in place. It is copied, not moved, and what SKIP names stays where it is, so a pod stopped in
# the middle does all of it again at its next start and loses nothing.
finish_restore() {
  for d in gateway secrets relay keyholder; do
    mkdir -p "$DATA/$d"
    for entry in "$DATA/$d"/* "$DATA/$d"/.[!.]*; do
      [ "$d" = gateway ] && case " $SKIP " in *" ${entry##*/} "*) continue ;; esac
      rm -rf "$entry"
    done
    cp -a "$DATA/restoring/$d/." "$DATA/$d/" || die "restore: the data could not be put in place (is the volume full?). It continues at the next start."
  done
  mv "$DATA/restoring/name" "$DATA/restored"
  rm -rf "$DATA/restoring"
  say "restored the data from copies/$(cat "$DATA/restored").tar"
}

rm -f "$DATA"/copies/*.part
if [ -f "$DATA/restoring/name" ]; then finish_restore; fi
now=$(date -u +%Y%m%d-%H%M%S)
was=$(cat "$DATA/images" 2>/dev/null || true)
# Data of an unknown version counts as another version, never as a new server.
[ -n "$was" ] || [ -z "$(ls -A "$DATA/gateway")" ] || was=unknown

# A restore is asked for by name in the ConfigMap <release>-restore (key s<N>); each name is restored once.
wanted=$(cat "/restore/s$ORDINAL" 2>/dev/null || true)
if [ -n "$wanted" ] && [ "$wanted" != "$(cat "$DATA/restored" 2>/dev/null || true)" ]; then
  case "$wanted" in *[!0-9-]*) die "restore: '$wanted' is not the name of a copy (like 20270131-041500)" ;; esac
  [ -f "$DATA/copies/$wanted.tar" ] || die "restore: there is no copy $wanted. There are: $(ls -1 "$DATA/copies" | tr '\n' ' ')"
  tar -tf "$DATA/copies/$wanted.tar" >/dev/null || die "restore: the copy $wanted cannot be read"
  # Unpacked first, so a full volume leaves everything as it was.
  rm -rf "$DATA/restoring"; mkdir "$DATA/restoring"
  tar -C "$DATA/restoring" -xf "$DATA/copies/$wanted.tar" || { rm -rf "$DATA/restoring"; die "restore: the copy could not be unpacked (is the volume full?)"; }
  [ -n "$was" ] && copy_data "$now"
  printf '%s' "$wanted" >"$DATA/restoring/name.new"
  mv "$DATA/restoring/name.new" "$DATA/restoring/name" # from here on it is finished, whatever happens
  finish_restore
elif [ -n "$was" ] && [ "$was" != "$IMAGES" ]; then
  copy_data "$now"
fi
if [ "$was" != "$IMAGES" ]; then
  printf '%s' "$IMAGES" >"$DATA/images.new"
  mv "$DATA/images.new" "$DATA/images"
fi
say "copies on this volume: $(ls -1 "$DATA/copies" | sed 's/\.tar$//' | tr '\n' ' ')"

# ---------------------------------------------------------------- LiveKit's key: made once, known to this server only

keyfile="$DATA/secrets/livekit-key"
random() { head -c 1024 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | cut -c "1-$1"; }
if [ ! -s "$keyfile" ]; then
  printf 'API%s %s\n' "$(random 12)" "$(random 48)" >"$keyfile.new"
  mv "$keyfile.new" "$keyfile"
fi
read -r api_key api_secret <"$keyfile"
[ -n "$api_key" ] && [ -n "$api_secret" ] || die "secrets/livekit-key is damaged: delete it and a new one is made"

# ---------------------------------------------------------------- the media address and ports

rtc_udp=$((PORT_BASE + 3 * ORDINAL))
rtc_tcp=$((rtc_udp + 1))
turn_udp=$((rtc_udp + 2))

# The address the cloud gave this server's load balancer, from the Service's status.
balancer_address() {
  sa=/var/run/secrets/setup
  json=$(curl -fsS -m 10 --cacert "$sa/ca.crt" -H "Authorization: Bearer $(cat "$sa/token")" \
    "https://$KUBERNETES_SERVICE_HOST:$KUBERNETES_SERVICE_PORT/api/v1/namespaces/$(cat "$sa/namespace")/services/$MEDIA_SERVICE") || return 0
  entry=$(printf '%s' "$json" | tr -d ' \n\t' | grep -o '"loadBalancer":{"ingress":\[{[^]]*' || true)
  ip=$(printf '%s' "$entry" | sed -n 's/.*"ip":"\([0-9.]*\)".*/\1/p')
  host=$(printf '%s' "$entry" | sed -n 's/.*"hostname":"\([^"]*\)".*/\1/p')
  if [ -z "$ip" ] && [ -n "$host" ]; then ip=$(getent ahostsv4 "$host" | awk 'NR == 1 {print $1}' || true); fi
  printf '%s' "$ip"
}

address=$MEDIA_ADDRESS
if [ -z "$address" ] && [ "$MEDIA_TYPE" = LoadBalancer ]; then
  tries=0
  while address=$(balancer_address); [ -z "$address" ]; do
    tries=$((tries + 1))
    [ "$tries" -lt 60 ] || die "the Service $MEDIA_SERVICE has no address after 5 minutes. Does this cluster give addresses to LoadBalancer Services? Otherwise set media.address."
    [ "$tries" -ne 1 ] || say "waiting for the address of the Service $MEDIA_SERVICE"
    sleep 5
  done
fi

if [ -n "$address" ]; then
  say "media at $address, ports $rtc_udp/udp $rtc_tcp/tcp $turn_udp/udp"
  rtc_address="  node_ip: $address
  use_external_ip: false"
  # The relay sends to LiveKit at this address; LiveKit refuses that by itself where the address is a private one.
  relay_peers="  allow_restricted_peer_cidrs: [$address/32]"
else
  say "media at this node's public address, ports $rtc_udp/udp $rtc_tcp/tcp $turn_udp/udp"
  rtc_address="  use_external_ip: true"
  relay_peers=""
fi
turn_tls=""
if [ "$TURN_TLS" = true ]; then
  turn_tls="  domain: s$ORDINAL-turn.$DOMAIN
  tls_port: 5349
  external_tls: true"
fi

cat >"$RUN/livekit.yaml" <<EOF
port: 7880
keys:
  $api_key: $api_secret
rtc:
  tcp_port: $rtc_tcp
  udp_port: $rtc_udp
$rtc_address
  use_ice_lite: false
  allow_tcp_fallback: true
  congestion_control:
    enabled: true
    allow_pause: true
  # To send a packet again that a listener lost, LiveKit keeps the last second of each track, up to these numbers of
  # packets. A sharp screen share has some 1600 packets in a second; LiveKit's own limit for video is 500.
  packet_buffer_size_video: 4000
  packet_buffer_size_audio: 500
logging:
  level: info
turn:
  enabled: true
  udp_port: $turn_udp
  relay_range_start: 40000
  relay_range_end: 49999
$relay_peers
$turn_tls
webhook:
  api_key: $api_key
  urls:
    - http://127.0.0.1:8080/api/livekit/webhook
EOF

{
  echo "export LiveKit__ApiKey='$api_key' LiveKit__ApiSecret='$api_secret'"
  if [ -n "$address" ]; then
    echo "export LiveKit__StunUrl='stun:$address:$turn_udp' LiveKit__TurnUdpUrl='turn:$address:$turn_udp?transport=udp'"
    if [ "$TURN_TLS" = true ]; then echo "export LiveKit__TurnTlsUrl='turns:s$ORDINAL-turn.$DOMAIN:443?transport=tcp'"; fi
  fi
} >"$RUN/gateway.env"
say "server s$ORDINAL.$DOMAIN is ready to start"
