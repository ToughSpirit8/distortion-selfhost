# Distortion self-host

Run your own Distortion server (voice, video and end-to-end encrypted chat) on one Linux machine with a single command. It keeps itself updated.

> **Status: preview.** Only development builds are published so far. To try them, add `DS_TAG=develop`:
> `curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/main/install.sh | sudo DS_TAG=develop bash`.
> Such a test server follows development builds every night. Without `DS_TAG`, the installer stops with
> "… is not published on Docker Hub yet" until the first release, and keeps your answers for the next run.

## Install

On a fresh Ubuntu or Debian server:

```sh
curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/main/install.sh | sudo bash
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
curl -fsSLO https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/main/install.sh
less install.sh
sudo bash install.sh
```

## VPS optimizations

You can tune an Ubuntu **24.04 or 26.04 systemd VPS** without installing
Distortion. Preview the changes first:

```sh
curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/main/install.sh | sudo bash -s -- optimize --dry-run
```

Apply the baseline:

```sh
curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/main/install.sh | sudo bash -s -- optimize --apply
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
- **DuckDNS**: a free `yourname.duckdns.org`. You need a duckdns.org account and its token. The script sets the IP for you and uses `gateway.yourname.duckdns.org` and so on.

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

0. **Updates this script** when GitHub has a different version that passes a syntax check, then carries on with the new one and rewrites the configuration from it (as `distortion apply` would). New settings reach every server this way, without anyone logging in. Set `DISTORTION_SELF_UPDATE=false` in `/opt/distortion/.env` to turn it off. `distortion update` does the same.
1. **Waits until no call is live**, for up to 2 hours. If a call is still going after that, it tries again the next night.
2. **Copies the data** to `/opt/distortion/snapshots/`. This takes a few seconds of downtime, and the last 7 copies are kept.
3. **Checks Docker Hub** for each part of Distortion. The gateway (which the key holder also runs), p2p and the buffer (where buffered streaming is on) follow their `:main` tag. The chat relay, LiveKit and Caddy stay at the fixed versions production runs, and move when the script names newer ones.
4. **If a part has a new image:** it downloads it first, copies the data again, restarts, and checks every service.
5. **If the new version isn't healthy within 5 minutes:** it puts back the previous images and the data from just before the update, and skips that image from then on. It installs the next image that is published.

The server runs every image pinned by its digest, so nothing changes between updates. You can see the pins with `distortion status`.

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
- **Capped logs.** Each container's logs and the system journal (200 MB) have size limits.
- **No downloads during calls.** Updates only download while no call is live.

## Buffered streaming (optional)

Normally a screen share is real time: on a poor connection it freezes. A person can instead share as **Buffered**. Viewers then see the screen about 10 seconds late, it doesn't freeze, and they can pause and go back a few minutes. Voice is not delayed. The app tells the person sharing about the delay when they pick it.

For this the server runs one more small service, the buffer. It keeps the last 1 to 10 minutes of each buffered share and deletes them when the share ends. Nothing else on a Distortion server stores what people share, so the installer asks before turning it on. Whoever runs the server can read a share's last minutes while they are there.

Not every server can do it. The installer checks yours and offers the feature only if it passes. The answer it suggests is yes, and before you answer it shows how much disk or memory the buffer will take. An [unattended install](#unattended-install) (`--yes`) takes that yes with the defaults below, unless you set `BUFFER=off`.

**A server that is already installed gets the feature by running the install command again.** It replaces the `distortion` command with the new script, writes that script's configuration and restarts what changed, and then makes the same offer if buffered streaming is off. It asks nothing else, changes no image and keeps every setting; where buffered streaming is already on, it leaves it alone. It refuses while a call is live unless you add `--now`. Running it twice is safe. `sudo distortion buffer on` runs the same checks and asks the same questions at any later time.

The installer looks up the buffer's image first. While it can't be fetched, it says so in one line, offers nothing and installs the server without the feature. Nothing about the buffer ever stops an install, an update or a rollback: the buffer is started on its own, after everything else, and one that doesn't start is turned off again with a warning.

**On disk** (the default) the server needs:
- free disk space. The buffer gets at most half of what is free above a reserve: 2 GiB, the room chat files and the desktop client mirror may still fill, and room for the next data copy. On a fresh install that reserve is about 7.5 GiB, so a 10 GB disk doesn't qualify;
- a real disk: not an SD card or eMMC (constant writing wears them out), and not a network or FUSE filesystem;
- a disk that writes at least 20 MB/s. The installer measures it by writing 256 MiB twice, never during a call;
- 512 MiB of available memory.

**In memory** nothing is written to disk. The server needs:
- spare memory. The buffer gets at most a quarter of it and always leaves 512 MiB. A fresh install counts the total less 1 GiB; a running server counts what is available now;
- not to be an OpenVZ or LXC container;
- the kernel's memory controller on, or no swap. A Raspberry Pi has it off by default: add `cgroup_enable=memory cgroup_memory=1` to `/boot/firmware/cmdline.txt` and reboot.

Both need cgroup v2, which every supported system has. A server that can't hold one minute of one share either way doesn't support the feature, and its users aren't offered Buffered.

**You choose how many buffered shares may run at once.** The installer suggests 2. From your number and the highest bitrate of one share (default 20 Mbit/s) it works out how far back viewers of each share can go, and prints that with the disk or memory it takes, for example:

```
2 shares at once, up to 20000 kbit/s each: viewers can go back 10 min in each. That takes 3.2 GiB of disk.
```

It takes the longest of 10, 5, 2 and 1 minutes that fits the room your server has for the buffer. One second of a share takes its bitrate times 1.15, so:

| Viewers can go back | 1 share at 20 Mbit/s | 2 shares at 20 Mbit/s |
|---|---|---|
| 1 minute | 165 MiB | 330 MiB |
| 2 minutes | 330 MiB | 659 MiB |
| 5 minutes | 823 MiB | 1.6 GiB |
| 10 minutes | 1.6 GiB | 3.2 GiB |

Sizes are in MiB and GiB (1 GiB is 1024 MiB). In memory mode the service's own 128 MiB come on top. If your server can't give 2 shares one minute each, the installer suggests the largest number it can, and says why. More shares at once mean less time to go back for each; a lower bitrate means more.

Before you confirm, the installer shows what your choice costs:
- **Writing.** On disk, one share that runs all day at 20 Mbit/s writes up to 216 GB a day; 4 hours a day is 36 GB.
- **Traffic.** Each viewer downloads up to 9 GB per hour at 20 Mbit/s. On AWS, Google Cloud, Azure and Oracle Cloud outgoing traffic is billed, and the installer says so.
- **Viewers.** At most 4 per CPU core watch one share, and never more than 12.

| Command | What it does |
|---|---|
| `distortion buffer on` | Check the server, ask the questions above and turn the feature on. Run it again to change the settings |
| `distortion buffer off` | Turn it off and delete the buffer's container and everything it held |
| `distortion buffer status` | The settings, and whether the service takes new shares |

`on` and `off` restart the gateway, so they refuse while a call is live unless you add `--now`. The disk's write test never runs during a call, so `on --now` during one can only offer memory mode. The buffer has no port of its own: apps reach it through the gateway, and nothing new has to be opened in a firewall.

The buffer is updated with the rest of the server, but on its own terms: if its new image doesn't start, only the buffer goes back to its previous one, and the server's update stands. Each night the server checks again that the chosen size still fits: on disk, that it is no more than a new buffer would get; in memory, that 512 MiB stay available beside it, which is the service's own rule. If it doesn't fit, it writes a line to the update history and leaves your setting alone. The service itself stops taking new shares when the room is gone.

## Commands

After installing, run these as root (`sudo`):

| Command | What it does |
|---|---|
| `distortion status` | What is running, image versions, the next nightly run, recent events |
| `distortion check` | Whether an update is available |
| `distortion update` | Update now. If a call is live, it refuses unless you add `--now` |
| `distortion rollback` | Go back to the version before the last update, with its data |
| `distortion backup` | Copy the data now (a few seconds of downtime) |
| `distortion export-keys` | A password-protected copy of the server's keys, to keep on another computer |
| `distortion tune` | Show and apply the server-wide network settings for calls, and offer the full server baseline |
| `distortion ipwatch` | Follow a change of the public address. A timer runs it when address watching is on |
| `distortion autoupdate on` / `off` / `time 04:30 Europe/Berlin` | Turn automatic updates on or off, or change the nightly time. Backups keep running either way |
| `distortion buffer on` / `off` / `status` | Buffered streaming: check the server and turn it on, turn it off, or show it (see above) |
| `distortion apply` | Rewrite the configuration from `/opt/distortion/.env` and restart what changed |
| `distortion self-update` | Get the newest version of this script, then run `distortion apply` (the nightly run and `distortion update` do this on their own) |
| `distortion uninstall` | Remove Distortion. Your data is kept unless you confirm by typing the gateway name |

If an installation stops halfway, run the install command again. It continues where it stopped and doesn't ask everything again. On a server that is fully installed, the install command brings it up to the newest script instead: it replaces the `distortion` command, writes the new configuration, restarts what changed and offers [buffered streaming](#buffered-streaming-optional) where it is off.

## Using your own reverse proxy

If the server already runs a web server on ports 80/443, choose "My own reverse proxy" during installation. Then configure your proxy to route port 443 by server name (SNI):

| Name | Goes to |
|---|---|
| gateway name | `http://127.0.0.1:8082` (HTTP/1.1 and WebSockets) |
| voice name | `http://127.0.0.1:7880` (HTTP/1.1 and WebSockets) |
| relay name | TLS terminated by your proxy, then raw TCP to `127.0.0.1:5349` |

The relay route has to be a raw TCP (layer-4) route, not an HTTP route. In nginx that means a `stream` block with `ssl_preread`; in Caddy it means the layer4 module.

With buffered streaming on, your proxy must also accept request bodies of 16 MiB on the gateway name, because the pieces of a share are uploaded through it. In nginx that is `client_max_body_size 16m;`. Caddy and Traefik have no limit unless you set one. With a smaller limit, buffered shares start and then show gaps. `distortion buffer status` reminds you of this.

## Unattended install

Give the answers as environment variables and add `--yes`:

```sh
curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/main/install.sh | sudo \
  DOMAIN_MODE=own GATEWAY_DOMAIN=gateway.example.com ACME_EMAIL=you@example.com \
  bash -s -- --yes
```

| Variable | Meaning |
|---|---|
| `DOMAIN_MODE` | `own`, `sslip` or `duckdns` |
| `GATEWAY_DOMAIN` | The gateway's name for `own`. The other two follow its pattern unless set below |
| `DUCKDNS_NAME`, `DUCKDNS_TOKEN` | For `duckdns` |
| `GATEWAY_DOMAIN`, `LIVEKIT_DOMAIN`, `TURN_DOMAIN` | Set the three names exactly |
| `ACME_EMAIL` | Your email (optional) |
| `CLOUDFLARE_API_TOKEN` | Create the DNS records at Cloudflare |
| `HCLOUD_TOKEN`, `DIGITALOCEAN_TOKEN` | Open the ports in the Hetzner Cloud or DigitalOcean firewall |
| `TURN_UDP_PORT` | The relay's UDP port, default 3478. Use another where something else owns 3478 (e.g. a NetBird host) |
| `GATEWAY_BIND` | Extra addresses the gateway's port 8082 is published on, comma-separated (127.0.0.1 is always included), e.g. a Docker bridge address your reverse proxy container reaches |
| `TUNE`, `BASELINE` | `no`/`yes`: apply the call settings (default yes) and the full server baseline (default no) |
| `BUFFER` | Buffered streaming: `disk`, `ram` or `off`. Without it, `--yes` turns the feature on where the server passes the checks, on disk if the disk passes and in memory otherwise, with the defaults below. `BUFFER=off` declines. A server that fails the checks, or can't fetch the buffer's image yet, installs without it |
| `BUFFER_STREAMS` | Buffered shares at once, 1 to 64 (default 2, or the largest number that gets one minute each where 2 don't fit). A number you give that doesn't fit leaves the feature off |
| `BUFFER_KBPS` | The highest bitrate of one buffered share in kbit/s, 500 to 40000 (default 20000) |
| `BUFFER_MB` | The buffer's size in MiB (default: what the longest of 10, 5, 2 and 1 minutes back takes that fits). How far back viewers can go follows from it; it must hold at least one minute of each share, and more than 10 minutes' worth is lowered to that |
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
| `/opt/distortion/data/buffer/` | Buffered streaming on disk: the last minutes of running shares. Emptied when a share ends and at every start, never backed up |
| `/opt/distortion/snapshots/` | Nightly and pre-update copies of the data |
| `/opt/distortion/state/` | Image pins, update history (`history.log`), skipped images |
| `/opt/distortion/compose.yml`, `config/` | Generated by the script; your changes are replaced |

## Troubleshooting

- **"… is not published on Docker Hub yet"**: see Status above. Your answers are saved in `/opt/distortion/.env`.
- **Certificates fail**: check that all three names point at the server, that port 80 is open, and that no CDN proxy sits in front of them.
- **Calls connect but there is no sound**: the UDP ports are closed in your provider's firewall.
- **The server is behind a home router**: forward every port in the table above to the server, using the same port numbers.
- **An update went wrong**: run `distortion status` and look at the recent events. `distortion rollback` goes back one version.

## Licence

Not chosen yet. Until a licence is added here, all rights are reserved.
