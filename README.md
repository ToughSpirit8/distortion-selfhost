# Distortion self-host

Run your own Distortion server (voice, video and end-to-end encrypted chat) on one Linux machine with a single command.

> **Status: preview.** No self-host release has been published yet. Until one is, the installer
> asks its questions, saves your answers, and then stops with "No Distortion release is published
> yet". Run it again after the first release; it reuses your answers.

## Install

On a fresh Ubuntu or Debian server:

```sh
curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/main/install.sh | sudo bash
```

The script guides you step by step:

1. checks the server
2. installs Docker if it is missing
3. finds your public IP address
4. helps you pick domain names and waits until they work
5. opens the firewall
6. writes the configuration
7. installs Distortion, then shows the code that makes you the server's owner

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
- Three domain names pointing at the server. If you don't have a domain, the script can use a free name instead (see below).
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

1. **Become the owner.** Install the Distortion app, add your server (`https://gateway.…`) and create your account. Enter the one-time owner code the installer showed you. Until that code is used, nobody else can take over the server.
2. **Back up the keys.** Copy `/opt/distortion/secrets/` somewhere safe, away from the server. It holds the database key, the sign-in keys and the server's identity. Without it, nothing on the server can be recovered. The daily backups in `/opt/distortion/backups/` deliberately leave these keys out.
3. **Optional: list your server publicly.** In the app, open Server settings → Discovery.

Updates install automatically each night at the time you chose. People online get a 5-minute notice first. You can change this in the app's server settings.

## Commands

```sh
# What is running
curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/main/install.sh | sudo bash -s -- status

# Remove Distortion (your data is kept unless you confirm by typing the gateway name)
curl -fsSL https://raw.githubusercontent.com/ToughSpirit8/distortion-selfhost/main/install.sh | sudo bash -s -- uninstall
```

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
| `UPDATE_TIME`, `UPDATE_TZ` | When to check for updates, e.g. `05:00` and `Europe/Berlin` |
| `NODE_PUBLIC_IP`, `RTC_INTERFACE` | Override the detected IP address and network interface |

## Troubleshooting

- **"No Distortion release is published yet"**: see Status above. Your answers are saved in `/opt/distortion/.env`.
- **Certificates fail**: check that all three names point at the server, that port 80 is open, and that no CDN proxy sits in front of them.
- **Calls connect but there is no sound**: the UDP ports are closed in your provider's firewall.
- **The server is behind a home router**: forward every port in the table above to the server, using the same port numbers.

## Licence

Not chosen yet. Until a licence is added here, all rights are reserved.
