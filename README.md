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

## What you need

- A server with its own public IPv4 address: a VPS, a dedicated server, or a home machine with port forwarding.
- Ubuntu 22.04 or 24.04, or Debian 12 or 13, on x86_64 (amd64).
- At least 2 GB of memory and 10 GB of free disk.
- Three domain names pointing at the server, or one of the free options below.
- An email address, for certificate notices.

## Domain names

Distortion uses three names, for example:

| Name | Used for |
|---|---|
| `gateway.example.com` | The address people add in the Distortion app |
| `livekit.example.com` | Voice and video |
| `turn.example.com` | A relay for people behind strict firewalls |

The script offers four ways to get them:

- **Your own domain** (recommended): create three `A` records pointing at the server's IP. If you use Cloudflare, turn its proxy off (grey cloud), because voice can't pass through it.
- **sslip.io**: free names made from your IP, with nothing to set up. Good for trying Distortion out. Because the names are shared, certificates can hit Let's Encrypt's weekly limits.
- **DuckDNS**: a free `yourname.duckdns.org`. You need a duckdns.org account and its token. The script sets the IP for you and uses `gateway.yourname.duckdns.org` and so on.
- **Another dynamic-DNS name**: any service whose subdomains (`*.yourname`) also point at your server.

## Ports

Open these in your hosting provider's firewall. If `ufw` is active on the server, the script opens them there for you.

| Port | Protocol | Used for |
|---|---|---|
| 80, 443 | TCP | HTTPS, certificates, and the relay over TLS |
| 7881 | TCP | Voice when UDP is blocked |
| 3478 | UDP | Relay |
| 50000–51000 | UDP | Voice and video |
| 30000–40000 | UDP | Relay traffic |

## After installing

1. **Become the owner.** The installer prints a one-time owner invite, `https://gateway.…/invite#t=…`. Open it on your computer: it opens the Distortion app and creates your account as the owner. You can also add the server in the app and paste the code part as the invite code. Until the invite is used, nobody else can register. If you lose it, `sudo distortion status` shows it again. A restart before you use it makes a new one.
2. **Set up the chat key holder.** Create a second account in the app for it, not your own (for example with the login `keys`). Then run `sudo distortion keyholder` and enter that login and password. The key holder stays online and keeps the public text channels readable on new devices.
3. **Back up the keys.** Copy `/opt/distortion/secrets/` somewhere safe, away from the server. It holds the database key, the sign-in keys and the server's identity. Without it nothing can be recovered. The nightly data copies deliberately leave these keys out.
4. **Optional: list your server publicly.** In the app, open Server settings → Discovery.

## Updates and backups

Each night at the time you chose, the server:

1. **Waits until no call is live**, for up to 2 hours. If a call is still going after that, it tries again the next night.
2. **Copies the data** to `/opt/distortion/snapshots/`. This takes a few seconds of downtime, and the last 7 copies are kept.
3. **Checks Docker Hub** for each part of Distortion. The gateway, p2p and key holder follow their `:main` tag. The chat relay, LiveKit and Caddy stay at the fixed versions production runs, and move when the script names newer ones.
4. **If a part has a new image:** it downloads it first, copies the data again, restarts, and checks every service.
5. **If the new version isn't healthy within 5 minutes:** it puts back the previous images and the data from just before the update, and skips that image from then on. It installs the next image that is published.

The server runs every image pinned by its digest, so nothing changes between updates. You can see the pins with `distortion status`.

## Tuned for calls

The installer applies the fixes measured on small production servers:

- **Bigger UDP buffers.** `net.core.rmem_default` is raised to 4 MB, in `/etc/sysctl.d/99-zz-distortion-udp.conf`. LiveKit takes the system default buffer size, and 208 KB dropped packets when traffic jumped.
- **Reserved memory for LiveKit.** It gets 200 MB reserved, so the system doesn't push it out of memory during a call.
- **CPU priority for LiveKit.** It gets about 5× the CPU weight of the other containers, so media goes first when the server is busy.
- **Capped logs.** Each container's logs and the system journal (200 MB) have size limits.
- **No downloads during calls.** Updates only download while no call is live.

## Commands

After installing, run these as root (`sudo`):

| Command | What it does |
|---|---|
| `distortion status` | What is running, image versions, the next nightly run, recent events |
| `distortion check` | Whether an update is available |
| `distortion update` | Update now. If a call is live, it refuses unless you add `--now` |
| `distortion rollback` | Go back to the version before the last update, with its data |
| `distortion backup` | Copy the data now (a few seconds of downtime) |
| `distortion keyholder` | Set up the chat key holder account |
| `distortion autoupdate on` / `off` / `time 04:30 Europe/Berlin` | Turn automatic updates on or off, or change the nightly time. Backups keep running either way |
| `distortion apply` | Rewrite the configuration from `/opt/distortion/.env` and restart what changed |
| `distortion self-update` | Get the newest version of this script, then run `distortion apply` |
| `distortion uninstall` | Remove Distortion. Your data is kept unless you confirm by typing the gateway name |

If an installation stops halfway, run the install command again. It continues where it stopped and doesn't ask everything again.

## Using your own reverse proxy

If the server already runs a web server on ports 80/443, choose "My own reverse proxy" during installation. Then configure your proxy to route port 443 by server name (SNI):

| Name | Goes to |
|---|---|
| gateway name | `http://127.0.0.1:8082` (HTTP/1.1 and WebSockets) |
| voice name | `http://127.0.0.1:7880` (HTTP/1.1 and WebSockets) |
| relay name | TLS terminated by your proxy, then raw TCP to `127.0.0.1:5349` |

The relay route has to be a raw TCP (layer-4) route, not an HTTP route. In nginx that means a `stream` block with `ssl_preread`; in Caddy it means the layer4 module.

## Unattended install

Give the answers as environment variables and add `--yes`:

```sh
curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/main/install.sh | sudo \
  DOMAIN_MODE=own BASE_DOMAIN=example.com ACME_EMAIL=you@example.com \
  bash -s -- --yes
```

| Variable | Meaning |
|---|---|
| `DOMAIN_MODE` | `own`, `sslip`, `duckdns` or `other` |
| `BASE_DOMAIN` | Base name for `own` and `other` |
| `DUCKDNS_NAME`, `DUCKDNS_TOKEN` | For `duckdns` |
| `GATEWAY_DOMAIN`, `LIVEKIT_DOMAIN`, `TURN_DOMAIN` | Set the three names exactly |
| `ACME_EMAIL` | Your email |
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
