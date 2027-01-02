# Distortion self-host

Run your own Distortion server (voice, video and end-to-end encrypted chat) on one Linux machine with a single command. It keeps itself updated.

> **Status: preview.** Things still change between versions. For a test server that follows development builds every
> night, add `DS_TAG=develop`:
> `curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/refs/tags/servers/install.sh | sudo DS_TAG=develop bash`.

## Install

On a fresh Ubuntu or Debian server:

```sh
curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/refs/tags/servers/install.sh | sudo bash
```

The script guides you step by step:
1. Checks the server, and installs Docker if it's missing.
2. Finds your public IP address and helps you pick domain names. It waits until the names work.
3. Opens the firewall and tunes the server for calls.
4. Writes the configuration, downloads Distortion and starts it.
5. Installs the `distortion` command and a nightly timer for backups and updates.
6. Shows you how to become the server's owner.

Prefer to read the script before running it?

```sh
curl -fsSLO https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/refs/tags/servers/install.sh
less install.sh
sudo bash install.sh
```

## VPS optimizations

You can tune an Ubuntu **24.04 or 26.04 systemd VPS** without installing
Distortion. Preview the changes first:

```sh
curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/refs/tags/servers/install.sh | sudo bash -s -- optimize --dry-run
```

Apply the baseline:

```sh
curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/refs/tags/servers/install.sh | sudo bash -s -- optimize --apply
```

This removes unused kdump/crashkernel memory reservation, creates 2 GiB swap if
none is configured, sets swappiness to 10, enables BBR/fq when supported, sets the
timezone to Europe/Moscow, caps the system journal, and configures Docker log
rotation and daily image retention when Docker is installed. It preserves
existing swap and custom Docker settings. UDP socket buffers are configured
permanently: receive default at least **4 MiB**, receive/send maximums at least
**4 MiB**, with larger existing values preserved. These settings apply immediately
and at boot through `/etc/sysctl.d/99-zz-vps-udp.conf`. Existing sockets generally
need to reopen before a changed default applies; an application restart can be
scheduled later. Other timezones use `--timezone UTC`
(or another installed zone). Use `--keep-kdump` if you need kernel crash dumps.
Removing an active crashkernel reservation requires a later manual reboot.

Weekly full OS updates are optional. To schedule them at 05:00 on Sunday and
allow that job to reboot when needed, add `--upgrade-day 0 --allow-auto-reboot`.
Choose different days for redundant servers. Without those flags the current OS
update schedule is preserved. `--nonlocal-bind` is an additional opt-in for VPN
edges that must bind an address before the VPN starts. See every option with
`bash install.sh optimize --help`, or `sudo distortion optimize --help` after
installing Distortion.

The optimizer backs up replaced configuration under
`/var/backups/vps-optimize/`. The installer itself never reboots or restarts
Docker. New Docker logging defaults require a planned daemon restart and
container recreation. Failed runs can leave partial changes; review the output
and backups before retrying. Kernel/package/service operations were tested with
container fixtures, not a live VPS reboot.

The self-contained [vps-optimize.sh](vps-optimize.sh) is also directly downloadable;
`install.sh optimize` verifies its SHA256 before execution. This is separate from
Distortion's automatic tuning for calls and its nightly application updates.

## What you need

- A server with its own public IPv4 address: a VPS, a dedicated server, or a home machine with port forwarding.
- Ubuntu 22.04 or 24.04, or Debian 12 or 13, on x86_64 (amd64) or arm64 (aarch64): for example Oracle Cloud Ampere, Hetzner CAX, AWS Graviton or a Raspberry Pi 4/5 with a 64-bit OS.
- At least 2 GB of memory and 10 GB of free disk.
- Three domain names pointing at the server, or one of the free options below.
- Optionally, an email address for certificate notices.

## Domain names

Distortion uses three names, for example:

| Name | Used for |
|---|---|
| `gateway.example.com` | The address people add in the Distortion app |
| `livekit.example.com` | Voice and video |
| `turn.example.com` | A relay for people behind strict firewalls |

The script offers three ways to get them:

- **Your own names** (recommended): type the gateway's name. The script fills in the other two after its pattern (`chat-gateway.example.com` gives `chat-livekit.example.com` and `chat-turn.example.com`), and you can edit them. Create three `A` records pointing at the server's IP. A dynamic-DNS name of your own works the same way.
  - **DNS at Cloudflare:** the script notices and offers to create the records itself. Paste an API token made with the "Edit zone DNS" template.
  - **Cloudflare's proxy:** it has to be off ("DNS only", grey cloud), because voice can't pass through it. The script tells you when a name still goes through the proxy.
- **sslip.io**: free names made from your IP, with nothing to set up. Good for trying Distortion out. Because the names are shared, certificates can hit Let's Encrypt's weekly limits.
- **DuckDNS**: a free `yourname.duckdns.org`. Create the name on duckdns.org first and give the installer that name (not your email). The token is optional: with it, the script sets the address of the name for you, now and (if you let it) whenever the address changes. Without it, set the address on duckdns.org yourself. The server uses `gateway.yourname.duckdns.org` and so on.

If a name points somewhere else, the script tells you which address it found and what to change it to.

## Ports

The script opens these on the server itself, in `ufw`, or in `iptables` on images that block everything (Oracle Cloud's Ubuntu does).

Your hosting provider's own firewall is outside the server, so the script handles it by provider:
- **Hetzner Cloud and DigitalOcean:** paste an API token and it adds the rules for you, only where a cloud firewall applies to the server.
- **AWS, Google Cloud, Azure, Oracle Cloud, Vultr, Linode, OVH and Scaleway:** it recognises the provider and prints the exact console steps.

| Port | Protocol | Used for |
|---|---|---|
| 80, 443 | TCP | HTTPS, certificates, and the relay over TLS |
| 7881 | TCP | Voice when UDP is blocked |
| 6881 | UDP | New desktop clients, passed between servers and apps directly (optional: closed, they go through the server's own relay on 443) |
| 3478 | UDP | Relay |
| 50000–51000 | UDP | Voice and video |
| 30000–40000 | UDP | Relay traffic |

## After installing

1. **Become the owner.** The installer prints a one-time owner invite, `https://gateway.…/invite#t=…`. Open it on your computer: it opens the Distortion app and creates your account as the owner. You can also add the server in the app and paste the code part as the invite code. Until the invite is used, nobody else can register. If you lose it, `sudo distortion status` shows it again. A restart before you use it makes a new one.
2. **The chat key holder sets itself up.** Within a minute of your registration it registers its own service account (`keys`) with a one-time invite the server gives it, and from then on keeps the public text channels' encryption keys. New members can read the channels at once, even when nobody else is online. `sudo distortion status` shows when it's ready. It runs from the gateway's own image, holds the keys in its own process and folder, and never sees the server's `secrets/`. You don't need to do anything.
3. **Back up the keys.** Run `sudo distortion export-keys`. It makes one password-protected file of `/opt/distortion/secrets/` (the database key, the sign-in keys and the server's identity), the key holder's account and your settings, and shows the `scp` command to copy it to your computer. Without these keys nothing can be recovered, and the nightly data copies deliberately leave them out.
4. **Optional: list your server publicly.** In the app, open Server settings → Discovery.

## Updates and backups

Each night at the time you chose, the server:

1. **Asks for the script that servers follow:** the one that the tag `servers` of this repository names. If it is another one than the server has, that one takes over the run. Set `DISTORTION_SELF_UPDATE=false` in `/opt/distortion/.env` to keep the script you have.
2. **Waits until no call is live**, for up to 2 hours. If a call is still going after that, it tries again the next night. The same holds for a call that starts later in the run: nothing is restarted while it lasts.
3. **Copies the data** to `/opt/distortion/snapshots/`. This takes a few seconds of downtime, and the last 7 copies are kept.
4. **Starts what a newer script brings:** its configuration, together with the chat relay, LiveKit and Caddy, which it names by version and digest. New settings reach every server this way, without anyone logging in.
5. **Checks Docker Hub** for the other parts: the gateway (which the key holder also runs), p2p, external-integrations and the buffer (where buffered streaming is on) follow their `:main` tag. New images are downloaded first and started after another copy of the data.
6. **Checks every part after each of these two changes.** When one that worked before isn't healthy within 5 minutes, everything from before the change comes back: the images, the configuration, the `distortion` command, and the data from just before it. That script or image is skipped from then on, and the next one that is published is installed. A part that was already down before doesn't count.

`distortion update` does the same at once, without the nightly copy. A run that is cut off, by a reboot for example, is ended by the next one or when the server starts again: the server never stays halfway.

The server runs every image pinned by its digest, so nothing changes between updates. You can see the pins with `distortion status`. What ran before the last update is kept in `/opt/distortion/state/previous/`, and `distortion rollback` goes back to it.

`main` may be ahead of the tag `servers`. Every change is [tested on real Ubuntu servers](.github/workflows/server.yml) first, and a person moves the tag.

### The desktop client download

Every server is also a download page and update source for the Distortion desktop app: `https://<your gateway>/download`. The p2p service keeps the current and previous Stable release of each platform (at most 1 GiB; about 0.4 GB today) and deletes older ones. New releases are pushed by the project's CI to a few servers and spread from server to server every few minutes. Only files signed by the project's release key are kept, so a server never needs or holds a secret. `distortion update` and the nightly run ask p2p to look for a new client at once; `distortion status` shows what it holds.

## Home servers and changing addresses

If the first check finds the server behind NAT (a home router), or you pick a DuckDNS name, the script offers to watch the public address every 10 minutes. When the address changes, it:
- updates DuckDNS, or your Cloudflare records if you gave a token;
- rewrites LiveKit's address;
- restarts LiveKit once no call is live.

The tokens it needs stay in `/opt/distortion/.env`, readable by root only.

## Tuned for calls

The installer offers server-wide settings for calls. It shows each one with its current value, the new value and why, and applies them with one confirmation. Values are only ever raised; a larger value you already set is kept.

| Setting | Distortion | Why |
|---|---|---|
| `net.core.rmem_default` | 4 MB | The UDP receive buffer every socket gets. LiveKit never sets its own, and 208 KB dropped packets in calls |
| `net.core.rmem_max` | 8 MB | The largest receive buffer a program may ask for |
| `net.core.wmem_default` | 1 MB | The UDP send buffer: absorbs keyframe bursts to many listeners |
| `net.core.wmem_max` | 8 MB | The largest send buffer a program may ask for |
| `net.core.netdev_max_backlog` | 5000 | Incoming packets the network card may queue for the kernel (default 1000) |
| `net.ipv4.tcp_congestion_control` | `bbr` | TCP only (signalling, TURN over TLS). Voice and video are UDP and unaffected |
| Packet scheduler | unchanged | Measured: `fq_codel` and `fq` keep every flow's packets in order |

They're written to `/etc/sysctl.d/99-zzz-distortion.conf`, applied at once and kept across reboots. Each value is read back: container-based VPSes (LXC, OpenVZ) can silently refuse them, and the script says so. Run `sudo distortion tune` to see or apply them again later.

On Ubuntu 24.04 and 26.04 the installer also offers the **full server baseline** (`distortion optimize`, described above), off by default. It frees kdump's reserved memory, adds 2 GiB swap if there's none, caps Docker's logs and sets the time zone you chose for the nightly run.

Also part of every install:
- **Reserved memory for LiveKit.** It gets 200 MB reserved, so the system doesn't push it out of memory during a call.
- **CPU priority for LiveKit.** It gets about 5× the CPU weight of the other containers, so media goes first when the server is busy.
- **Lost packets are sent again.** LiveKit keeps the last second of each video, up to 4,000 packets, which is enough for a sharp screen share too. What a viewer's connection loses is sent once more from there.
- **Capped logs.** Each container's logs and the system journal (200 MB) have size limits.
- **No downloads during calls.** Updates only download while no call is live.

## Buffered streaming (optional)

Normally a screen share is real time: on a poor connection it freezes. A person can instead share as **Buffered**. Viewers then see the screen with a short delay, which the person sharing chooses. It doesn't freeze, and they can rewind. Voice is not delayed.

For this the server runs one more small service, the buffer. It keeps the streams in a part of the disk that you dedicate to it. A stream keeps everything until the space is needed; then its oldest pieces go, and streams that run at the same time share the space. A stream's pieces are deleted when it ends. They are encrypted on the computer of the person sharing, and the server doesn't hold the key: it stores only pieces it can't read.

**The installer offers it at the end, once the server runs.** It asks one question:

```
Buffered streams are kept on / (92 GiB free). How much of it may they use, in GiB?
```

It proposes half of the free space, in whole GiB. Press Enter to take that, or type another amount from 1 to what is free. To install without the feature, start the installer with `BUFFER=off`; `sudo distortion buffer off` turns it off afterwards. "Free" is what is free on the disk that holds `/opt/distortion/data/buffer`, above a reserve: 2 GiB, the room chat files and the desktop client mirror may still fill, and room for the next data copy. On a new server that reserve is about 7.5 GiB.

A server qualifies when 1 GiB is free in that sense. That holds one minute of three streams at the highest bitrate, 30 Mbit/s. With less, the installer says:

> This server is not qualified for buffered streaming: it does not have enough free disk space. Free some space and run the installer again to add buffered streaming.

There is nothing to set for the number of streams, their bitrate or how far back viewers can go. The app chooses the bitrate, up to 30 Mbit/s. How far back viewers can go is what the dedicated space holds at that moment. A new stream is turned away only when one minute of every running stream would no longer fit.

**Memory is measured, not asked.** With everything else running, the installer takes 80 % of the memory nothing uses as the buffer's limit: at most the disk you dedicated plus 256 MiB, and never under 256 MiB. It is a ceiling, not a reservation. Most of it is the system's cache of what viewers read, which other programs get back when they need it. A part of it, 32 to 128 MiB, holds pieces that have arrived and aren't written to the disk yet. Where the limit is under 640 MiB the installer says that buffered streams will mostly be read from disk and may skip when the disk is slow, and turns the feature on all the same.

**Some servers are not offered it.**
- The installer offers nothing, and says nothing, where the disk is one streams don't belong on: an SD card or eMMC (constant writing wears them out), a network, FUSE or memory filesystem, or a disk that writes under 20 MB/s. It measures that by writing 256 MiB twice, never during a call; a disk that is far too slow is given up on after 18 seconds.
- It says so in one line where the system runs cgroup v1, where the server is an OpenVZ or LXC container (the buffer's memory can't be bounded there), or while a call is live (run the installer again after the call).

`sudo distortion buffer on` runs the same checks at any later time and always says why it refused.

An [unattended install](#unattended-install) (`--yes`) turns the feature on with the proposed amount where the server qualifies, unless you set `BUFFER=off`.

**A server that is already installed gets the feature by running the install command again.** It replaces the `distortion` command with the new script, writes that script's configuration, starts the versions of the chat relay, LiveKit and Caddy that it names, and then makes the same offer if buffered streaming is off. It asks nothing else, leaves Distortion's own images as they are and keeps every setting; where buffered streaming is already on, it leaves it alone. It refuses while a call is live unless you add `--now`. Running it twice is safe.

Nothing about the buffer ever stops an install, an update or a rollback: the buffer is started on its own, after everything else, and one that doesn't start is turned off again with a warning.

| Command | What it does |
|---|---|
| `distortion buffer on` | Check the server, ask the question above and turn the feature on. Run it again to change the amount of disk; the memory is measured again |
| `distortion buffer off` | Turn it off and delete the buffer's container and everything it held |
| `distortion buffer status` | The disk dedicated and in use, the memory limit, each stream that runs or finishes, whether the service takes new streams, and how the disk keeps up |

`on` and `off` restart the gateway, so they refuse while a call is live. `off --now` goes on anyway. `on` never runs during a call, because the disk's write test doesn't. The buffer has no port of its own: apps reach it through the gateway, and nothing new has to be opened in a firewall.

`distortion buffer status` looks like this:

```
  Disk space  46 GiB dedicated in /opt/distortion/data/buffer, 1.2 GiB in use
  Memory      up to 4.7 GiB; up to 128 MiB of it wait to be written to the disk
  ✓ The service: ok
  Streams     1 running, 1 finishing
    running    512 MiB, 3 min stored
    finishing  100 MiB, 45 s stored
  Disk: 3 MiB waiting to be written, the oldest for 2 s; slowest write in the last minute 41 ms.
```

A stream that finishes takes no new video: its viewers watch what is stored to the end. The last line shows how far the disk is behind. The server never makes an upload wait for the disk. When the disk falls so far behind that the waiting pieces no longer fit in memory, the oldest of them are dropped, and the status adds: "The disk did not keep up: N parts of streams were lost since the service started. Viewers who were behind saw them skip." Viewers near the live moment don't notice, because they have read those pieces from memory already. When writes fail outright, it adds "N writes to the disk failed since the service started." After five failed writes in a row the service takes no new streams until a write succeeds, and the status shows "refusing new streams: the disk refuses writes". `distortion status` has one line: "Buffered streaming: 46 GiB of disk, 1.2 GiB in use, 2 streams; ok".

The buffer is updated with the rest of the server, but on its own terms: if its new image doesn't start, only the buffer goes back to its previous one, and the server's update stands. A new buffer image restarts the buffer, which ends the streams that run at that moment; the app of the person sharing starts a new stream by itself. Each night the server checks that the disk you dedicated is still no more than what is free for it. If it is more, it writes a line to the update history and leaves your setting alone. The service itself uses less while the disk is fuller, and takes no new streams when the room is gone.

## Traffic limits (optional)

Many hosting providers, and many home connections, limit the traffic of a month. A Distortion server can use a lot of it: screen shares in high quality, buffered streams, and new versions of the app that servers pass on to each other. You can give the server two limits, and it counts its own traffic against them:

| Limit | When it is reached | Until |
|---|---|---|
| **Daily** (by default a tenth of the monthly one) | Calls go on as usual. Screen shares are limited to 720p at 30 fps, and the server stops passing new app versions on to other servers. People see a notice on the server's page with the time it ends, how much of the month is used and the monthly limit | The next day |
| **Monthly** (your provider's limit) | At 98 % of it the server goes on **standby**: no calls, no chat, nothing is sent. The app tells people that the server is on standby and until when. Accounts and messages are kept | Your provider's month starts again |

The daily limit is there so that a few busy days don't use up the whole month.

**The installer asks at the end, once the server runs.** It recognises the larger hosting providers and suggests their usual monthly limit. Check the number against your own plan: plans differ, and the suggestion is only a starting point.

```
==> Traffic limits (optional)
  Hetzner Cloud includes 20 TB a month in Europe; in Ashburn, Hillsboro and Singapore 0.5 to 8 TB, by plan ...
  Your provider's monthly traffic limit, such as 500 GB or 2 TB (none: no limit): 20 TB
  Daily limit, which keeps some of the month for its last days (none: no daily limit): 2 TB
  Day of the month your provider's month starts on (1-28): 1
```

Sizes are whole gigabytes or terabytes (`500 GB`, `2 TB`, `1.5 TB`); `none` leaves a limit out. For a provider the installer does not recognise, and for a home connection, it also asks what the provider counts: both directions (the safe answer) or outgoing traffic only.

How it counts:

- Once a minute the server reads the traffic counters of its public network interface. That is all traffic of the machine on that interface, not only Distortion's. Counting starts when you set the limits: what the server used earlier in the month is not known to it.
- A day and a month are counted in the time zone of the nightly update. The month starts on the day you gave.
- Standby begins at 98 %, not 100 %: up to a minute passes between two readings, and your provider may round differently. If your provider's bill matters to the last gigabyte, set the monthly limit a little lower.
- Other servers on the same account share one allowance at some providers (DigitalOcean, Vultr, Akamai). This server only knows its own traffic: give it its share.

```sh
sudo distortion traffic status   # what was used today and this month, and what holds now
sudo distortion traffic set      # ask again: change or add the limits
sudo distortion traffic off      # no limits; a server on standby starts again
```

The app shows it too: Server statistics → Members says how much is left until each limit and when it starts again, to whoever may see the members' usage (admins, unless you changed it).

`distortion status` shows the same line. Raising the monthly limit with `traffic set` ends a standby at once.

## Commands

After installing, run these as root (`sudo`):

| Command | What it does |
|---|---|
| `distortion status` | What is running, image versions, the next nightly run, recent events |
| `distortion check` | Whether an update is available |
| `distortion update` | Update now. If a call is live, it refuses unless you add `--now` |
| `distortion rollback` | Go back to the version before the last update: its images, its configuration and its `distortion` command, and the data from just before it where the update copied the data. What is left behind is skipped from then on. It asks first, unless you add `--yes`. If a call is live, it refuses unless you add `--now` |
| `distortion backup` | Copy the data now (a few seconds of downtime) |
| `distortion export-keys` | A password-protected copy of the server's keys, to keep on another computer |
| `distortion tune` | Show and apply the server-wide network settings for calls, and offer the full server baseline |
| `distortion ipwatch` | Follow a change of the public address. A timer runs it when address watching is on |
| `distortion autoupdate on` / `off` / `time 04:30 Europe/Berlin` | Turn automatic updates on or off, or change the nightly time. Backups keep running either way |
| `distortion buffer on` / `off` / `status` | Buffered streaming: check the server and turn it on or change how much disk it may use, turn it off, or show it (see above) |
| `distortion traffic status` / `set` / `off` | Traffic limits: show what was used and what holds now, ask for the limits again, or remove them (see above) |
| `distortion apply` | Rewrite the configuration from `/opt/distortion/.env` and restart what changed. If a part that worked before doesn't work with it, the configuration of before comes back; `.env` stays as you wrote it. If a call is live, it refuses unless you add `--now` |
| `distortion self-update` | Get the script that servers follow now, with its configuration (the nightly run and `distortion update` do this on their own) |
| `distortion uninstall` | Remove Distortion. Your data is kept unless you confirm by typing the gateway name; with `--yes` it asks nothing and keeps the data. To remove everything, see [Uninstall](#uninstall) |

If an installation stops halfway, run the install command again. It continues where it stopped and doesn't ask everything again. On a server that is fully installed, the install command brings it up to the newest script instead: it replaces the `distortion` command, writes the new configuration, restarts what changed, and offers [buffered streaming](#buffered-streaming-optional) where it is off and [traffic limits](#traffic-limits-optional) where it has not asked before.

## Uninstall

To remove Distortion and all of its data from a server:

```
curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/refs/tags/servers/uninstall.sh | sudo bash
```

It asks you to type `delete` first. This cannot be undone: every account, message, file, backup and the server's keys are deleted. For a run without questions, add `-s -- --yes` after `bash`.

What it removes:

- the Distortion containers, their networks and their images;
- `/opt/distortion` with everything in it;
- the `distortion` command and its timers;
- the network and journal settings the installer wrote (the values in memory go back to the system's defaults at the next reboot);
- the firewall rules (ufw or iptables) the installer added itself. A port that was already open before the install stays open. Servers installed before 2026-12-30 have no record of this, so their firewall is left as it is and the script lists the ports to close by hand.

What it leaves:

- Docker;
- the optional full server baseline (swap, kdump, time zone);
- your hosting provider's firewall (for example the Hetzner firewall `distortion-<id>`) and your DNS records.

## Using your own reverse proxy

If the server already runs a web server on ports 80/443, choose "My own reverse proxy" during installation. Then configure your proxy to route port 443 by server name (SNI):

| Name | Goes to |
|---|---|
| gateway name | `http://127.0.0.1:8082` (HTTP/1.1 and WebSockets) |
| voice name | `http://127.0.0.1:7880` (HTTP/1.1 and WebSockets) |
| relay name | TLS terminated by your proxy, then raw TCP to `127.0.0.1:5349` |

The relay route has to be a raw TCP (layer-4) route, not an HTTP route. In nginx that means a `stream` block with `ssl_preread`; in Caddy it means the layer4 module.

With buffered streaming on, your proxy must also accept request bodies of 16 MiB on the gateway name, because the pieces of a stream are uploaded through it. In nginx that is `client_max_body_size 16m;`. Caddy and Traefik have no limit unless you set one. With a smaller limit, buffered streams start and then show gaps. `distortion buffer status` reminds you of this.

## Kubernetes

The Helm chart in [k8s/helm/distortion](k8s/helm/distortion/README.md) runs one or many servers in a cluster. Each is one
pod with everything in it, and has its own address, owner, accounts and disk:

```sh
helm install distortion oci://ghcr.io/toughspirit8/charts/distortion \
  --set domain=example.com --set replicas=10 --set tls.secretName=wildcard-example-com
```

It needs amd64 nodes, a wildcard DNS record and a wildcard certificate. The guide covers voice ports, load balancers,
updates and going back.

## Unattended install

Give the answers as environment variables and add `--yes`:

```sh
curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/refs/tags/servers/install.sh | sudo \
  DOMAIN_MODE=own GATEWAY_DOMAIN=gateway.example.com ACME_EMAIL=you@example.com \
  bash -s -- --yes
```

| Variable | Meaning |
|---|---|
| `DOMAIN_MODE` | `own`, `sslip` or `duckdns` |
| `GATEWAY_DOMAIN` | The gateway's name for `own`. The other two follow its pattern unless set below |
| `DUCKDNS_NAME`, `DUCKDNS_TOKEN` | For `duckdns`. The token is optional: without it, point the name at the server yourself first |
| `GATEWAY_DOMAIN`, `LIVEKIT_DOMAIN`, `TURN_DOMAIN` | Set the three names exactly |
| `ACME_EMAIL` | Your email (optional) |
| `CLOUDFLARE_API_TOKEN` | Create the DNS records at Cloudflare |
| `HCLOUD_TOKEN`, `DIGITALOCEAN_TOKEN` | Open the ports in the Hetzner Cloud or DigitalOcean firewall |
| `TURN_UDP_PORT` | The relay's UDP port, default 3478. Use another where something else owns 3478 (e.g. a NetBird host) |
| `GATEWAY_BIND` | Extra addresses the gateway's port 8082 is published on, comma-separated (127.0.0.1 is always included), e.g. a Docker bridge address your reverse proxy container reaches |
| `TUNE`, `BASELINE` | `no`/`yes`: apply the call settings (default yes) and the full server baseline (default no) |
| `BUFFER` | Buffered streaming: `on` or `off`. Without it, `--yes` turns the feature on where the server qualifies. `BUFFER=off` declines. A server that doesn't qualify installs without it |
| `BUFFER_GB` | The disk buffered streams may use, in whole GiB, from 1 to what is free (default: half of what is free). An amount out of that range leaves the feature off, and the installer says why |
| `BUFFER_MEM_MB` | The buffer's memory limit in MiB, 256 or more, in place of 80 % of the memory that is unused. It is still lowered to the disk amount plus 256 MiB |
| `TRAFFIC_MONTH_GB` | Your provider's monthly traffic limit, such as `500`, `"500 GB"` or `"2 TB"`. Without it, `--yes` sets no traffic limits |
| `TRAFFIC_DAY_GB` | The daily limit (default: a tenth of the monthly one); `none` for no daily limit |
| `TRAFFIC_COUNT` | `out` (outgoing traffic only) or `both`. Default: `out` for a hosting provider the installer recognises, else `both` |
| `TRAFFIC_RESET_DAY` | The day of the month your provider's month starts on, 1 to 28 (default 1) |
| `TLS_MODE` | `caddy` (default: Distortion handles HTTPS) or `external` (your proxy) |
| `AUTO_UPDATE` | `true` (default) or `false` |
| `UPDATE_TIME`, `UPDATE_TZ` | Nightly time, e.g. `05:00` and `Europe/Berlin` |
| `NODE_PUBLIC_IP`, `RTC_INTERFACE` | Override the detected IP address and network interface |
| `DS_IMAGE_BASE`, `DS_TAG` | Where Distortion's own images come from (default `docker.io/toughspirit` and `main`). `DS_TAG=develop` makes a test server that follows development builds |

## Files

| Path | What |
|---|---|
| `/opt/distortion/.env` | Your settings (private). After editing, run `distortion apply` |
| `/opt/distortion/secrets/` | The server's keys. Back them up offline |
| `/opt/distortion/data/` | Accounts, messages, files |
| `/opt/distortion/data/buffer/` | Buffered streaming: the encrypted pieces of the streams that run. A stream's pieces go when it ends, and everything at every start; never backed up |
| `/opt/distortion/snapshots/` | Nightly and pre-update copies of the data |
| `/opt/distortion/state/` | Image pins, the script whose configuration runs (`script`), what ran before the last update (`previous/`), update history (`history.log`), skipped images and scripts (`quarantine`), the traffic counted so far, the firewall rules the installer added (`firewall`) |
| `/opt/distortion/traffic/` | Traffic limits: what holds now and what was counted, for the gateway and the release service to read |
| `/opt/distortion/compose.yml`, `config/` | Generated by the script; your changes are replaced |

## Troubleshooting

- **"… is not published on Docker Hub yet"**: Docker Hub didn't answer, or has no image with the tag in `DS_TAG`. Your answers are saved in `/opt/distortion/.env`; run the install command again.
- **Certificates fail**: check that all three names point at the server, that port 80 is open, and that no CDN proxy sits in front of them.
- **Calls connect but there is no sound**: the UDP ports are closed in your provider's firewall.
- **The server is behind a home router**: forward every port in the table above to the server, using the same port numbers.
- **An update went wrong**: run `distortion status` and look at the recent events. `distortion rollback` goes back one version.

## Licence

Not chosen yet. Until a licence is added here, all rights are reserved.
