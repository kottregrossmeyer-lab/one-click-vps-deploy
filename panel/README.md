# VPS deployment panel (Cloudflare Worker)

Open a browser, enter a VPS IP, port, and account, pick a script, and press Run. A Cloudflare Worker connects over SSH, uploads one of the one-click scripts from this repository, runs it, and streams the log back.

No client install. Nothing needs to be preloaded on the target. It works from a phone.

![panel screenshot](./screenshot.png)

> Public instance: <https://deploy.notebase.cn> (public mode, 5 runs per IP per day)

---

## What it does

- **Two whitelisted scripts**: `hy2-bundle/hy2.sh` (VPS node deployment, default) and `subconverter/setup.sh` (subscription conversion), selected from the Service dropdown.
- **Password or private-key login**: private keys use PKCS8 PEM (`ssh-keygen -p -m PKCS8 -f key`).
- **Background run, resume later**: the job runs detached on the target; closing the page does not stop it. After a refresh the log view continues with a 6-hour ticket.
- **Live stream**: `Run + live stream` keeps one request open and returns output as it happens.
- **Dry run**: downloads the script and runs `bash -n` only. It also lists the interactive prompts in source order so you can fill in the answer box below.
- **Form-driven parameters**: the VPS deployment form lists the fields the script will ask for (protocol, port, port hopping, node name, connection method, whether to create a user, and so on), then feeds them to stdin in the script's order.
- **Result extraction**: pulls subscription URLs from the log, labels each one (HTTP/HTTPS, `?mode=rules`, Shadowrocket `.conf`), and offers a copy button. If you chose not to generate a subscription, it extracts the node share links (`vless://` / `hysteria2://`) as separate lines.
- **Bilingual UI**: English by default; the top-right dropdown switches to Chinese and remembers the choice in the browser.

## How it handles your password

- The account password is used for that one request. The Worker does not store it or write it to logs.
- To keep the job view alive after a refresh, the credential is encrypted with AES-GCM into a ticket in **your browser's** localStorage. The ticket expires after 6 hours. The key is the Worker's `TICKET_KEY`, and it is not part of the ticket.
- The panel can run only the two scripts above. It cannot execute arbitrary commands.

## Deploy (5 minutes)

Requirements: a Cloudflare account and Node 18+.

```bash
cd panel
npm install
npx wrangler deploy                      # creates the Durable Object; the migration is already in the config

npx wrangler secret put TICKET_KEY       # openssl rand -hex 32 — required for ticket encryption
npx wrangler secret put PANEL_TOKEN      # openssl rand -hex 16 — optional owner key
```

`wrangler.toml` uses `name = "vps-deploy-panel"`. If that worker name already exists in your account, change it before deploying.

Open the `*.workers.dev` URL printed by the deploy command.

**Token modes**

| Mode | How to configure | Effect |
|---|---|---|
| Public (default) | `PUBLIC_MODE = "1"` | Anyone can use it; each IP gets `DAILY_LIMIT` runs per day; the site is capped at `GLOBAL_DAILY` runs per day |
| Private | `PUBLIC_MODE = "0"` | Requires `PANEL_TOKEN` |
| Owner | Open `https://your-domain/?t=<PANEL_TOKEN>` | Recognized as the deployer and **does not consume the daily quota** (the token is stored in that browser) |

Quota is charged when parameter validation passes and SSH actually starts. Invalid parameters do not charge; a failed connection does, to prevent free probing.

## Configuration

Human verification is optional. Set `TURNSTILE_SITEKEY` and the secret `TURNSTILE_SECRET` to require a Cloudflare Turnstile check for public use; the owner token skips it. Without these, the panel behaves as before.

| Variable / binding | Description |
|---|---|
| `PUBLIC_MODE` | `"1"` public without a token; `"0"` token only |
| `DAILY_LIMIT` | Runs per IP per day, default 5 (resets at 00:00 Beijing time) |
| `GLOBAL_DAILY` | Total runs per day, default 300 |
| `SETUP_URL` / `HY2_URL` | Override the script download URLs |
| `SCRIPT_BASE` | Change the script source in one place (defaults to this repository's raw URLs) |
| `QUOTA` (DO binding) | Daily quota counter; `wrangler deploy` creates it |
| `RL_API` / `RL_START` / `RL_AUTH` | Per-minute rate limits by IP |

Custom domain (optional): uncomment `workers_dev` and `routes` in `wrangler.toml`. The domain's zone must be in the same Cloudflare account.

## Troubleshooting

| Symptom | Likely cause | What to do |
|---|---|---|
| Stops at "[2] connection method" with exit code 1 | The subscription script did not get input (the upstream prompt order changed) | Run a **dry run** and compare the prompt list; open an issue if the order changed |
| Keeps asking for a port / asks again | The port is already in use on the target (a previous install) | Pick a different HTTPS/HTTP port in the form, or stop the old service |
| Public IP is empty in the link | The machine cannot reach ipify or a similar probe | Fill in the public IP manually in the form |
| `server not configured` | `TICKET_KEY` / `PANEL_TOKEN` is missing | Run `wrangler secret put ...` and retry |
| Token has to be re-entered after redeploy | A common misconception about `wrangler deploy` | Secrets stay in Cloudflare; they are lost only if the worker is deleted and recreated |
| Quota did not reset | The day boundary is **00:00 Beijing time** | Wait until midnight, or use your own token |
| SSL error right after adding a custom domain | The certificate is still being issued | Wait 1–2 minutes |

## Security model and limits

- The panel stores no credentials, but it is an SSH egress point: in public mode anyone can use your Worker's IP to connect to arbitrary hosts. If that matters, turn off `PUBLIC_MODE` or lower `GLOBAL_DAILY`.
- **No SSH host-key verification** (trust on first use). If you care about MITM, add `hostVerifier` to `sshOpts`.
- `sudo` must be passwordless (`sudo -n`).
- Only the two scripts are allowed; their URLs are fixed on the server. A failed download is reported and nothing partial is executed.
- Temporary files on the target live in `/tmp/dp-<job id>/` and are not removed automatically, so you can inspect them later.

## Layout

```
panel/
├── src/index.js      # Worker: routing, SSH, script generation, quota, tickets
├── src/page.html     # single-page frontend (no build, no dependencies)
├── wrangler.toml
└── screenshot.png
```

MIT. Change it as you like.
