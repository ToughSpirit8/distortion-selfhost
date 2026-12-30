# Distortion on Kubernetes

A Helm chart that runs one or many Distortion servers. Each server is one pod with the whole stack in it (gateway, chat
relay, key holder, p2p, GIFs and sounds from links, LiveKit), and has its own address, owner, accounts and disk.

```sh
helm install distortion oci://ghcr.io/toughspirit8/charts/distortion \
  --set domain=example.com --set replicas=10 --set tls.secretName=wildcard-example-com
```

This makes ten separate servers, `https://s0.example.com` to `https://s9.example.com`. The notes printed after the
install say what is left to do, with a command that lists the owner invite of every new server.

From a clone of this repository, use `./k8s/helm/distortion` in place of the `oci://` address.

## What you need

- Kubernetes 1.28 or newer with **amd64 nodes**, Helm 3.14 or newer, and an ingress controller (Traefik or
  ingress-nginx).
- An ingress controller that **sees people's real addresses**: see [below](#real-addresses).
- A cluster network that **enforces NetworkPolicies** (k3s, Calico and Cilium do; plain flannel does not). Without it,
  other pods in the cluster can reach the chat relay and the key holder directly.
- One DNS record: `*.example.com` pointing at the ingress controller.
- A certificate, one of:
  - `tls.secretName`: a TLS Secret for `*.example.com` in the same namespace. Use this for more than a few servers.
  - `tls.issuer`: the name of a cert-manager ClusterIssuer. Each server gets its own certificate, and Let's Encrypt
    gives a domain 50 new ones a week.
- Per server: about 75 MB of memory when idle, a 20 GiB volume, and three ports for voice. Calls add to that. The chart
  asks the cluster for 0.1 CPU and 232 MiB a server, so 50 servers reserve about 5 CPUs and 12 GiB.

## Voice

Voice does not pass through the ingress. Server N uses three ports from `media.portBase` + 3 × N: UDP for the media, TCP
for people whose UDP is blocked, and UDP for the relay. With the defaults server 0 has 30000–30002, server 1 has
30003–30005, and fifty servers end at 30149.

**Nodes with public addresses** (a VPS with k3s): nothing to set. Open the ports in the firewall. If all traffic
arrives at one address, set it: `media.address=203.0.113.7`. That also enables direct streaming from OBS, which
needs an address known in advance.

**Nodes without public addresses:** each server gets a load balancer.

```yaml
media:
  type: LoadBalancer
```

The address is read from the load balancer, so there is nothing else to set. It is read when a pod starts: after a load
balancer's address changes, restart that server's pod. The load balancer must accept UDP and TCP on one Service. Fifty
servers mean fifty load balancers, which clouds charge for. MetalLB can put them all on one address:

```yaml
media:
  type: LoadBalancer
  annotations:
    metallb.io/allow-shared-ip: distortion
```

**People whose network allows only port 443**, and calls through a proxy, need the relay over TLS. It works with Traefik:
set `turnTls: true`. The wildcard record and certificate already cover its names, `s<N>-turn.example.com`.

## Real addresses

A server limits sign-ins and registrations per client address. If the ingress controller sees everyone at one address,
all people share one limit, and a stranger can use it up for everybody. This is how **k3s comes**. To change it, apply
this once:

```yaml
apiVersion: helm.cattle.io/v1
kind: HelmChartConfig
metadata:
  name: traefik
  namespace: kube-system
spec:
  valuesContent: |-
    service:
      spec:
        externalTrafficPolicy: Local
```

After that only the nodes that run Traefik answer on 443, so the DNS record must point at those. With other ingress
controllers, set `externalTrafficPolicy: Local` on their Service too, or use the proxy protocol of your load balancer.

The servers believe the client address named by anything in a private network (`trustedProxies`), which includes every pod
in the cluster. In a cluster shared with people you do not trust, set it to the ingress controller's own addresses.

## Values

| Value | Default | |
|---|---|---|
| `domain` | required | Server N is `s<N>.<domain>` |
| `replicas` | `1` | How many servers |
| `tls.secretName`, `tls.issuer` | one is required | See above |
| `ingressClassName` | the cluster's default | |
| `storage.size`, `storage.className` | `20Gi`, the cluster's default | One volume for each server |
| `media.type` | `NodePort` | `LoadBalancer` for nodes without public addresses |
| `media.address` | found by itself | One address for the voice of every server |
| `media.portBase` | `30000` | The first voice port |
| `media.annotations` | none | For the load balancers |
| `turnTls` | `false` | The relay over TLS, with Traefik |
| `bufferGi` | `0` (off) | Buffered streaming: GiB of node disk for each server |

[values.yaml](values.yaml) also has `trustedProxies`, `resources`, `extraEnv` and `images`, which rarely need a change.
`extraEnv` replaces the chart's own gateway settings of the same name. Two releases in one cluster need different
`media.portBase` values. Buffered streaming uses the node's own disk: leave at least 15% of it free beyond the buffers, or
Kubernetes removes pods from the full node.

## More or fewer servers

Change `replicas` with `helm upgrade`, never with `kubectl scale`: a server also needs its address and ports, and a pod
without them refuses to start. Running servers are not restarted. Removing servers takes the highest numbers first. Their
volumes stay, so a server that comes back has its accounts and messages.

`helm uninstall` keeps the volumes too. To delete everything for good, afterwards:

```sh
kubectl delete pvc -l app.kubernetes.io/instance=distortion
kubectl delete configmap distortion-restore --ignore-not-found
```

## Updates

```sh
helm upgrade distortion oci://ghcr.io/toughspirit8/charts/distortion --reset-then-reuse-values
```

Do not use `--reuse-values`: it keeps the old versions of everything.

Servers are updated one at a time, and the update stops at a server that does not come up. **Calls on a server end when it
restarts**; people reconnect after some seconds. Nothing waits for calls to end, and nothing updates by itself.

Before a server starts with another version, it copies its accounts, messages and keys to `copies/` on its volume. Copies
of the last 14 days are kept, and always the three newest. Chat files and GIFs are not in them.

### Going back

A server refuses data written by a newer version, so going back needs the copy as well. Find its name, the time the copy
was made:

```sh
kubectl logs distortion-0 -c setup | grep copies
```

Name the copy for each server that goes back, then roll back:

```sh
kubectl create configmap distortion-restore --from-literal=s0=20270131-041500 --from-literal=s1=20270131-041507
helm rollback distortion
```

What was written since the copy is replaced; the data as it was is copied first. When all servers are up, delete the
ConfigMap, so that it is not used on another volume later:

```sh
kubectl delete configmap distortion-restore
```

To go back past a change of `storage.size`, first run `kubectl delete statefulset distortion --cascade=orphan`.

## Backups

The copies above are on the same volume as the data, so they are not a backup. Back up the volumes with your cluster's
tool (VolumeSnapshots, Velero, Longhorn). A volume holds the server's keys as well as its data: whoever has a backup can
read it, so keep backups private. Without the keys nothing can be recovered.

## A larger volume

Kubernetes does not let a chart change the size of existing volumes. If your storage class can expand volumes (give the
chart version you have, from `helm list`; another one would update the servers as well):

```sh
for n in 0 1 2; do kubectl patch pvc data-distortion-$n -p '{"spec":{"resources":{"requests":{"storage":"50Gi"}}}}'; done
kubectl delete statefulset distortion --cascade=orphan   # the pods keep running
helm upgrade distortion oci://ghcr.io/toughspirit8/charts/distortion --version 0.1.0 \
  --reset-then-reuse-values --set storage.size=50Gi
```

## Good to know

- **The public server list** shows at most 8 servers of one domain, and at most 4 at one /24 network. The others work by
  address and invite.
- **Traffic limits**, waiting for quiet hours and nightly updates belong to the [single-machine installer](../../../README.md)
  and are not in the chart.
- **Slow uploads through Traefik** may be cut after 60 seconds, its default. Raise `respondingTimeouts.readTimeout` of its
  `websecure` entry point.
- **A certificate of a private authority** works only where the app's computers trust that authority. `helm test` and
  the public list do not accept it.

## When something is wrong

- `helm test distortion` checks that every server answers at its public address. It cannot check voice.
- `kubectl logs distortion-0 -c setup` shows the address and ports a server uses, or why it does not start.
- **Calls connect but there is no sound:** the voice ports are closed in a firewall, or `media.address` is wrong.
- **The pod waits in `Init`:** with `LoadBalancer`, the cluster has not given the Service an address yet.
- **`the volume cannot be written by user 1654`:** the storage class ignores `fsGroup` (some NFS and hostPath ones do).
- **A node died and its servers stay in `Terminating`:** Kubernetes waits for the node. If it is certainly off, run
  `kubectl taint node NODE node.kubernetes.io/out-of-service=nodeshutdown:NoExecute`, and the servers start elsewhere. With
  storage on the node itself (k3s `local-path`) they come back only with that node, or from a backup.
