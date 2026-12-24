# Pixl

[Open Pixl](https://page.pixl.xin/) · [Rule data](https://github.com/MetaCubeX/meta-rules-dat)

Choose **Deploy** to set up a new server or **Convert** to host the converter yourself or generate a subscription online. You can switch languages and themes. Review the SSH access and storage notice before continuing.

## Deployment

Use Node.js 22 and install dependencies in `panel/`. Choose a unique Worker name, configure the corresponding Turnstile site key in `[vars]` and restrict the widget to the panel hostname. Bind an R2 bucket as `SUBS` for online links. Set `SUB_BASE` in `[vars]` to the HTTPS origin used for the panel and subscriptions. Configure a 90-day R2 expiration policy for the `s/` prefix. Do not share the production bucket with development deployments.

```sh
npm install
npx wrangler deploy
npx wrangler secret put TICKET_KEY
npx wrangler secret put TURNSTILE_SECRET
npx wrangler secret put PANEL_TOKEN
```

Use an independent random 32-byte key for tickets. The operator token is optional in public mode. Store server-side secrets in Workers secrets only. Set `PUBLIC_MODE` to `0` for an operator-only instance. SSH deployment requires an account with administrative access. Test changes on a disposable machine before use.

## Data and limits

SSH passwords and private keys are used for the current job. The encrypted ticket stays in page memory for up to six hours. The remote process can continue after the page closes. Remote logs and generated subscriptions may include node credentials. Restrict access and avoid sharing links or logs. QR codes are generated locally with [qrcode-generator](https://github.com/kazuhikoarase/qrcode-generator), MIT, Kazuhiko Arase.

Online conversion stores generated profiles and node credentials in R2 for 90 days. Anyone with the subscription link can access those profiles. Revocation is available in the original tab while its separate revocation proof remains available. Clearing the page is different from revoking a link. Public defaults per IP per day are 5 deployments, 12 diagnostic jobs and 30 conversion attempts. Daily counters reset at midnight UTC+8.

## Client profiles

The URL format is `/sub/<64 lowercase letters and numbers>` for online conversion or `/<64 lowercase letters and numbers>` on your server. Use `?target=clash`, `?target=singbox` or `?target=b64` to choose a format. Shadowrocket needs the subscription for nodes and `/RuleGlobal.conf` appended to the subscription for rules. `/Shadowrocket.conf` remains the legacy profile. The new lists are served from `mirror.pixl.xin/rules/shadowrocket/`. The default Clash and sing-box routing order and DNS policies are preserved.

The panel runs only the packaged installation and diagnostic scripts. The setup launchers verify SHA-256 before extraction. When repackaging, update the pinned digest before publishing the matching launcher. The operator must secure the distribution origin independently.
