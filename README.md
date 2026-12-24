# one-click-vps-deploy — sing-box / Hysteria2 / VLESS+Reality deployment toolkit

> Three scripts and a web panel for running a self-hosted proxy stack: VPS node deployment, subscription conversion, PVE VM creation, and a browser panel. No dependencies beyond the target's own tools. Works on the listed distros. Every credential is generated on the target at deploy time; the repository contains no keys.

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![ci](https://github.com/kottregrossmeyer-lab/one-click-vps-deploy/actions/workflows/ci.yml/badge.svg)](https://github.com/kottregrossmeyer-lab/one-click-vps-deploy/actions/workflows/ci.yml)

## What's inside

The repository has three scripts and a web panel:

| # | Script | Purpose |
|---|--------|---------|
| 1 | `subconverter/setup.sh` | Subscription conversion service (sing-box / Clash / v2rayN) |
| 2 | `hy2-bundle/hy2.sh` | One-click VPS node deployment (Hysteria2 / VLESS+Reality) |
| 3 | `nexus.sh` | One-click PVE virtual machine creation |
| 4 | `panel/` | Web UI: connect to a VPS from the browser and run the scripts in this repository (Cloudflare Worker, no local environment required) |

Supported systems: Debian 12/13, Ubuntu 20.04–24.04, RHEL 9 / Rocky 9 / AlmaLinux 9 (amd64 / arm64).

---

## 1. Subscription conversion (subconverter)

Converts VLESS / Hysteria2 node links into subscription configs for common clients and returns the right format based on the client User-Agent:

- **sing-box** (JSON) / **Clash / Mihomo** (YAML) / **v2rayN** (Base64) / **Shadowrocket rule config**
- Menu-based node selection: VLESS only / HY2 only / both / **auto-detect** (reads `/etc/sing-box/config.json`)
- Hysteria2 **port hopping** support (e.g. `20000-30000`) with automatic `hop_interval`
- **Two routing modes**: the default hard-coded domain table, or append `?mode=rules` to use the rule-set mode (domain routing is delegated to a self-hosted rule set that follows upstream updates; no local hard-coded domain list)
- HTTP + HTTPS endpoints; real certificate (certbot) or self-signed certificate
- Zero Python dependencies (system python3 + nginx); no Node.js required
- Pass node links on the command line to skip the interactive menu
- On completion it prints the subscription URL, the `?mode=rules` URL, and the Shadowrocket rule-config URL (**it stays silent if detection fails**, so deployment is not affected)

```bash
curl -fsSL -o /tmp/setup.sh https://mirror.pixl.xin/download/setup.sh && sudo bash /tmp/setup.sh
# On images/containers without sudo and where you are already root, drop the trailing sudo:
# the script checks its own privileges and tells you to use `su -` if neither root nor sudo is available.
```

### Client usage (including Shadowrocket)

After deployment the script prints a subscription URL with a **random path** (to resist scanning). Below, `<sub>` refers to that URL:

| Client | Which URL | Notes |
|--------|-----------|-------|
| sing-box / SFI / SFA / SFM | `<sub>` | Returns JSON based on UA; append `&router=1` for the router build (`auto_redirect`; do not add `stack`, which was deprecated in sing-box 1.15 and removed in 1.17) |
| Clash / Mihomo / Stash / Clash Verge | `<sub>` | Returns YAML based on UA |
| v2rayN and other generic clients | `<sub>` | Returns a Base64 subscription (VLESS + Hysteria2) |
| **Shadowrocket · node subscription** | `<sub>` | **Use this one to import nodes**: Hysteria2 must be imported as a URI subscription (the `.conf` node line cannot express port hopping or authentication semantics) |
| **Shadowrocket · rule config** | `<sub>/RuleGlobal.conf` | Routing profile with mirrored rule lists |

**Correct Shadowrocket setup = two URLs**: the node subscription uses `<sub>`, the rule config uses `<sub>/RuleGlobal.conf`.
(Shadowrocket uses the last URL segment as the config name; import the two separately so they do not overwrite each other. Do not use the `.conf` URL as a node subscription.)

**To use rule-set routing**: replace `<sub>` in both URLs with `<sub>?mode=rules`. The nodes are identical; only the routing rules come from the rule set.

**IPv6 is off by default**: the deployed node has no IPv6 address, so the generated config disables v6 (DNS returns empty AAAA, the v6 route is rejected, `dns.strategy: ipv4_only`, and Clash gets `ipv6: false`). If v6 is left enabled, clients can resolve real v6 addresses and bypass the tunnel, which looks like "connected but nothing loads". **If your node is dual-stack (the domain has AAAA records), append `?v6=on`**; it applies to both sing-box and Clash.

**Running sing-box on a router (OpenWrt / iStoreOS / soft router) requires `&router=1`**: the router build adds `"auto_redirect": true` to the tun inbound (everything else is byte-for-byte identical), which redirects traffic from other LAN devices into the tun. Without it, only the router itself uses the proxy.

> If you edit the config by hand, add this line to `inbounds[].tun`: `"auto_redirect": true`.
> Do **not** add a `stack` field. It was deprecated in 1.15 and removed in 1.17; a config with it will not start on 1.17. `auto_redirect` only requires Linux + `auto_route`, not `stack`.
> Listable fields such as `dns_address` are serialized as a scalar when they have a single item (`"dns_address": "172.19.0.2"`, not an array). When editing by hand, align with the output of `sing-box format`.

## 2. VPS node deployment (hy2.sh)

Deploys a sing-box node on a fresh VPS with an interactive protocol choice:

- **Hysteria2** (UDP + port hopping) or **VLESS + Reality** (TCP, no certificate)
- Certificate: self-signed for direct IP access (no application), or automatic Let's Encrypt for a domain (DNS pre-check + certbot)
- SSH hardening: disable root password login / optional public-key injection
- Generates a share link on completion; import it into the subscription conversion service in one step
- Adds 1 GB of swap automatically to prevent OOM on small VPS instances
- Supports Debian / Ubuntu / Rocky / AlmaLinux, amd64 / arm64

```bash
curl -fsSL -o /tmp/hy2.sh https://mirror.pixl.xin/bundle/hy2.sh && sudo bash /tmp/hy2.sh
```

## 3. PVE VM creation (nexus.sh)

Creates a new virtual machine (QEMU/KVM) on a PVE host:

- Detects the image OS (Debian / RedHat family) and configures package repositories
- Interactive choice of network bridge, static IP / DHCP
- Sets the root password, creates a sudo / wheel user, optional SSH public-key injection
- Grows the system disk only (never shrinks); supports multiple distributions

```bash
curl -fsSL -o /tmp/nexus.sh https://mirror.pixl.xin/download/nexus.sh && sudo bash /tmp/nexus.sh
```

## 4. Web panel (panel/)

If you do not want a terminal, or you are on a phone: open <https://page.pixl.xin>, enter the IP / port / account (or a private key), choose a script and run it. Logs stream back live, and the panel extracts the subscription URLs, labels their purpose, and lets you copy them.

- Runs on Cloudflare Workers; **nothing needs to be installed locally**, and it works in a mobile browser
- Only runs the two scripts above (node deployment / subscription conversion); the script URLs are fixed on the server, and the panel cannot execute arbitrary commands
- SSH credentials stay in the current page as a short-lived encrypted ticket. Reloading clears the connection. Online conversion hosts node profiles for 90 days.
- The public instance allows 5 runs per IP per day (self-host it to change quotas/tokens in `wrangler.toml`)

Self-host:

```bash
cd panel
npm install
npx wrangler deploy
npx wrangler secret put TICKET_KEY         # openssl rand -hex 32
npx wrangler secret put TURNSTILE_SECRET   # configure your own site key first
```

For details (public/private mode, quotas, custom domain, limitations), see [panel/README.md](panel/README.md).

## Security notes

- **This repository contains no keys, passwords, or credentials.** All passwords, node secrets, and certificates are generated on the target at deploy time (`openssl rand` / `certbot`).
- `mirror.pixl.xin` is a public distribution endpoint and requires no authentication.
- Note: Let's Encrypt limits issuance to 5 certificates per IP per 7 days; repeated reinstall tests can hit the rate limit (the script falls back to a self-signed certificate).
- Read the source before you run any one-click script.

## Contributing

For feature requests or bug fixes, read [CONTRIBUTING.md](CONTRIBUTING.md) first. Use the standard fork + pull request flow; PRs run syntax checks and secret scanning (`.github/workflows/ci.yml`) and must pass before merging.

## License

[MIT](LICENSE) © 2026 kottregrossmeyer-lab
