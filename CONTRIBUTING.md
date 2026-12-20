# Contributing

This repository contains three independent one-click scripts:

- `subconverter/` — subscription conversion service (pure Python + nginx)
- `hy2-bundle/` — one-click VPS node deployment (sing-box, Hysteria2 / VLESS+Reality)
- `nexus.sh` — PVE VM creation script

## Workflow

Standard GitHub flow: fork → change → pull request.

1. Fork the repository to your own account.
2. Create a branch, make your changes, and push them to your fork.
3. Open a PR against upstream explaining what changed, why, and how you verified it.

PRs run syntax checks and secret scanning (`.github/workflows/ci.yml`) automatically and will not merge if they fail.

## Hard rule: never commit secrets

This is a public repository. Every password, private key, and certificate must be generated on the target at deploy time. The following files must never be committed, and CI will block them:

- `*.pem` `*.key` `*.crt` `*.p12` `*.pfx`
- `.env` and any environment-variable files
- `id_ed25519*`, `authorized_keys`, and other SSH private keys / authorization files

## How to verify

Before opening a PR, test on a clean system:

- Bash: run `bash -n <script>` for syntax; the script must install successfully on at least one of Debian 12 / Ubuntu 22.04+ / Rocky 9 / Alma 9.
- Subscription conversion: `python3 -m py_compile subconverter/server.py`; the generated sing-box config must pass `sing-box check`.
- Node script: run it on a fresh VPS and install both Hysteria2 and VLESS+Reality.
- If you changed any URL or download address, grep the whole repository for stale links and old domains.

## Style

- Do not overuse `set -e` in bash; keep interactive prompts plain ASCII to avoid terminal mojibake.
- Keep scripts self-contained and free of non-standard external tools; Python must use the standard library only.
- Chinese prompts, English code.
- Do not change things for the sake of changing them; make sure a PR actually solves the problem.
