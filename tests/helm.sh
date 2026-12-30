#!/usr/bin/env bash
# The Helm chart: lint, renders, refusals, valid Kubernetes objects, and its setup script. Needs Docker only.
set -Eeuo pipefail
export MSYS_NO_PATHCONV=1
repo=$(cd -- "$(dirname -- "$0")/.." && { pwd -W 2>/dev/null || pwd; })
chart=$repo/k8s/helm/distortion
HELM=alpine/helm:4.1.4
KUBECONFORM=ghcr.io/yannh/kubeconform:v0.7.0
SHELLCHECK=koalaman/shellcheck:v0.10.0
work=$(mktemp -d); trap 'rm -rf -- "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
helm() { docker run --rm -v "$chart:/chart:ro" "$HELM" "$@"; }
render() { helm template d /chart --set "$1"; }
base=domain=example.com,tls.secretName=w

helm lint /chart --strict --set "$base" >/dev/null || fail lint
docker run --rm -v "$chart:/chart:ro" "$SHELLCHECK" -S warning /chart/files/setup.sh || fail shellcheck
echo 'PASS: lint'

render "$base" >"$work/one.yaml"
render "$base,replicas=50" >"$work/fifty.yaml"
render "domain=example.com,tls.issuer=le,replicas=3,media.type=LoadBalancer,turnTls=true,bufferGi=5" >"$work/balancer.yaml"
render "$base,replicas=2,media.address=203.0.113.7,resources.livekit.limits.cpu=4,extraEnv.Some__Name=x" >"$work/address.yaml"
for f in one fifty balancer address; do
  docker run --rm -i "$KUBECONFORM" -strict -kubernetes-version 1.34.0 -skip IngressRouteTCP - <"$work/$f.yaml" || fail "$f: not valid Kubernetes"
done
ports=$(grep -c 'nodePort:' "$work/fifty.yaml"); unique=$(grep 'nodePort:' "$work/fifty.yaml" | sort -u | wc -l)
[[ $ports == 150 && $unique -eq 150 ]] || fail "50 servers: $ports ports, $unique different"
# Helm keeps a release in one Secret, 1 MiB at most: the values, the chart and the rendered objects, compressed.
size=$(gzip -c "$work/fifty.yaml" | base64 | wc -c)
((size < 300000)) || fail "50 servers: the release is $size bytes"
echo 'PASS: 1 and 50 servers, load balancers, a fixed address'

# The pods of a release must not change with the number of servers, or more servers would restart the running ones.
pods() { sed -n '/^kind: StatefulSet/,/^---/p' "$1" | grep -v '^  replicas:'; }
[[ $(pods "$work/one.yaml") == "$(pods "$work/fifty.yaml")" ]] || fail "the pods change with replicas"
echo 'PASS: more servers do not restart the running ones'

# Settings over the chart's own: each name once, and numbers as they were written.
printf 'domain: example.com\ntls: {secretName: w}\nextraEnv: {Auth__SessionDays: 30, Chat__BlobTotalQuotaBytes: 10737418240, Own__Name: 1.5}\n' >"$work/v.yaml"
docker run --rm -i -v "$chart:/chart:ro" "$HELM" template d /chart -f - <"$work/v.yaml" >"$work/env.yaml"
for want in 'Auth__SessionDays, value: "30"' 'Chat__BlobTotalQuotaBytes, value: "10737418240"' 'Own__Name, value: "1.5"'; do
  [[ $(grep -c "name: ${want%%,*}," "$work/env.yaml") == 1 ]] && grep -qF "$want" "$work/env.yaml" || fail "extraEnv: $want"
done
echo 'PASS: extraEnv'

refused() { if render "$1" >/dev/null 2>"$work/err"; then fail "accepted: $1"; fi; grep -q "$2" "$work/err" || fail "$1: $(cat "$work/err")"; }
refused tls.secretName=w 'Set domain'
refused domain=example.com 'Set tls'
refused "$base,tls.issuer=le" 'only one of'
refused "$base,replicas=950" maximum
refused "$base,replicas=900,media.portBase=30100" 'NodePort range'
refused "$base,media.portBase=20000" 'NodePort range'
refused "$base,replica=5" 'replica'
refused "$base,media.type=LoadBalancer,media.portBase=4000" 'minimum'
echo 'PASS: refusals'

image=$(sed -n 's/^  gateway: //p' "$chart/values.yaml" | tr -d '\r')
docker run --rm -u 0 --entrypoint sh --tmpfs /data -v "$chart:/chart:ro" -v "$repo/tests/helm-setup.sh:/t.sh:ro" "$image" /t.sh
