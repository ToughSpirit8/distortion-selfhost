#!/bin/sh
# The chart's setup script: the copy before an update, a restore, and a restore that was stopped in the middle.
# Runs as root in a throwaway container of the gateway image (tests/helm.sh starts it): it writes to /data.
set -eu
[ -f /.dockerenv ] || { echo 'run it through tests/helm.sh' >&2; exit 1; }
D=/data
mkdir -p /setup /restore /run/distortion
echo 2 >/setup/servers
fail() { echo "FAIL: $*" >&2; exit 1; }
start() { # images: one start of server 1 with these versions
  ORDINAL=${N:-1} IMAGES=$1 PORT_BASE=30000 MEDIA_TYPE=NodePort MEDIA_ADDRESS=203.0.113.7 TURN_TLS=true \
    DOMAIN=example.com MEDIA_SERVICE=x sh /chart/files/setup.sh
}
restored() { # the data is as it was in the copy, and the chat files of both times are there
  [ "$(cat $D/gateway/a.db)" = old ] || fail "$1: the old data is not back"
  [ ! -e $D/gateway/later.db ] || fail "$1: newer data is left"
  [ -f $D/gateway/chatblobs/1 ] && [ -f $D/gateway/chatblobs/2 ] || fail "$1: a chat file is gone"
  [ "$(cat $D/secrets/livekit-key)" = "$key" ] || fail "$1: LiveKit's key changed"
  [ ! -e $D/restoring ] || fail "$1: the unpacked copy is left"
}

start v1 >/dev/null
key=$(cat $D/secrets/livekit-key)
mkdir -p $D/gateway/chatblobs
echo old >$D/gateway/a.db; echo 1 >$D/gateway/chatblobs/1
start v1 >/dev/null
[ -z "$(ls $D/copies)" ] || fail "a restart made a copy"
start v2 >/dev/null
name=$(basename $D/copies/*.tar .tar)
[ -f "$D/copies/$name.tar" ] || fail "no copy before an update"
echo 'PASS: one copy before an update, none at a restart'
for old in 20200101-000000 20200102-000000 20200103-000000 20200104-000000; do : >$D/copies/$old.tar; done
rm $D/images; sleep 1
start v2 >/dev/null
[ "$(ls $D/copies | wc -l)" = 3 ] && [ ! -e $D/copies/20200103-000000.tar ] && [ -f "$D/copies/$name.tar" ] || fail "copies kept: $(ls $D/copies)"
rm $D/copies/20200104-000000.tar
for v in v3 v4 v5 v2; do sleep 1; start $v >/dev/null; done
[ -f "$D/copies/$name.tar" ] || fail "a copy of today was deleted"
echo 'PASS: data of an unknown version is copied; old copies go, those of the last days stay'

echo new >$D/gateway/a.db; echo x >$D/gateway/later.db; echo 2 >$D/gateway/chatblobs/2
sleep 1 # a copy's name is its second
echo "$name" >/restore/s1
start v1 >/dev/null
restored restore
echo again >$D/gateway/later.db
start v1 >/dev/null
[ -f $D/gateway/later.db ] || fail "the same copy was restored twice"
echo 'PASS: a copy is restored, once'

mkdir $D/restoring; tar -C $D/restoring -xf "$D/copies/$name.tar"; printf %s "$name" >$D/restoring/name
rm $D/gateway/a.db $D/restored
start v1 >/dev/null
restored "interrupted restore"
echo 'PASS: an interrupted restore is finished at the next start'

if N=2 start v1 >/dev/null 2>&1; then fail "server 2 of 2 started"; fi
grep -q 'node_ip: 203.0.113.7' /run/distortion/livekit.yaml && grep -q ' udp_port: 30003' /run/distortion/livekit.yaml || fail "livekit.yaml"
echo 'PASS: the ports of server 1; a server without ports is refused'
