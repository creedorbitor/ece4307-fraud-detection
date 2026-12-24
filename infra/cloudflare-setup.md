# Step 4 — Zero-Trust edge with Cloudflare (WAF, DDoS, agent-based protection)

> Prerequisite: a domain whose nameservers are managed by Cloudflare (Free plan works
> for Tunnel + DDoS + custom WAF rules; Pro is recommended for Managed Rulesets and
> Bot Fight Mode). The screenshots required by the assignment are taken in the
> Cloudflare dashboard while completing these steps.

## 4.1 Add the site to Cloudflare

1. Cloudflare dashboard → **Add a site** → enter your domain → choose **Free** or **Pro**.
2. Copy the two Cloudflare nameservers into your registrar's DNS settings and wait
   until the site status is **Active**.
3. Recommended DNS records:
   - `api.<your-domain>` → **Cloudflare Tunnel** public hostname (option A, below), or
     proxied CNAME/A to the ALB DNS name (option B, lab quick-start).
   - `app.<your-domain>` → optional proxied CNAME to the S3 static website endpoint
     (or keep using the S3 website URL for the client dashboard).

## 4.2 Option A (recommended) — Cloudflare Tunnel on the Jump Server

The Tunnel gives outbound-only connectivity from the private app tier to Cloudflare:
no inbound ports on the ALB or app instances.

1. Zero Trust dashboard → **Networks → Tunnels → Create a tunnel → Cloudflared**.
2. Name it `fraud-origin`, copy the connector token command, and run it on the Jump
   Server through SSM (no SSH port required):

   ```bash
   aws ssm send-command \
     --document-name "AWS-RunShellScript" \
     --targets "Key=tag:Tier,Values=JumpServer" \
     --parameters 'commands=[
       "curl -fsSL -o /tmp/cloudflared.rpm https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-x86_64.rpm",
       "rpm -ivh /tmp/cloudflared.rpm",
       "cloudflared service install <YOUR_TUNNEL_TOKEN>",
       "systemctl enable --now cloudflared",
       "systemctl is-active cloudflared"
     ]'
   ```
3. In the tunnel's **Public Hostnames** add:
   - Subdomain `api`, domain `<your-domain>`, service `http://<APP_PRIVATE_IP>:8000`
     (the Jump Server security group is already allowed to reach the app on 8000).
4. Verify: `curl -sS https://api.<your-domain>/health` → `{"status":"ok",...}`.
5. Screenshot: **Tunnel status = Healthy** and the Public Hostname entry.

## 4.3 Option B (quick lab fallback) — Proxied DNS to the ALB

1. Add DNS record: Type `CNAME`, name `api`, target `<ALB_DNS>`, **Proxy status = Proxied**
   (orange cloud). If your ALB has no TLS certificate, set
   **SSL/TLS → Overview → Flexible** for the lab (production: ACM certificate +
   **Full (strict)**).
2. Verify `curl -sS https://api.<your-domain>/health`.
3. Lock the ALB origin to Cloudflare IP ranges only:

   ```bash
   ./infra/04-lock-origin.sh
   ```

   Then verify the ALB DNS name no longer answers directly from the internet while
   `https://api.<your-domain>/health` still works. Screenshot both results.

> If using Option A (Tunnel), you can still run `04-lock-origin.sh` and add the
> Jump Server's public IP with `--allow-admin-ip` so the Tunnel can reach the ALB —
> or point the Tunnel directly at the private app IP (recommended) and leave the ALB
> locked to Cloudflare ranges.

## 4.4 WAF (Managed Rules + custom rules)

1. **Security → WAF → Managed rules**: enable **Cloudflare Managed Ruleset** and
   **Cloudflare OWASP Core Ruleset** (Pro) — screenshot showing both **Enabled**.
2. **Security → WAF → Custom rules → Create rule**:
   - Name: `Block-SQLi-Query`
   - Expression: `(http.request.uri.query contains "'") or (http.request.uri.query contains "union select") or (http.request.uri.query contains "<script")`
   - Action: **Block**
   - Deploy.
3. Test and capture screenshot of both the curl output and **Security → Events**:

   ```bash
   curl -i "https://api.<your-domain>/v1/decisions?limit=1%27%20OR%20%271%27=%271"
   # Expect: HTTP/2 403 ... Cloudflare block page / cf-ray
   ```

## 4.5 DDoS protection

1. **Security → Settings** (or **Network**): confirm L3/L4 DDoS protection is on
   (automatic on all plans); in **Security → DDoS** ensure the HTTP DDoS managed
   ruleset is **Enabled** with sensitivity **High** (or Default). Screenshot.
2. Optional visible proof: **Overview → Quick actions → Under Attack Mode → On**,
   then open `https://api.<your-domain>/health` in a browser and screenshot the
   Cloudflare challenge / Security Events page; turn it off afterwards.
3. **Security → Events** screenshot showing mitigated/blocked events.

## 4.6 Rate limiting (anti credential-stuffing / carding)

1. **Security → WAF → Rate limiting rules → Create rule**:
   - Name: `Limit-Transactions-Per-IP`
   - Expression: `(http.request.uri.path eq "/v1/transactions")`
   - Requests: `20` per `10 seconds`, characteristics: IP
   - Action: **Block** (or Managed Challenge) for `60 seconds`.
2. Test:

   ```bash
   for i in $(seq 1 35); do
     curl -s -o /dev/null -w "%{http_code}\n" \
       -X POST https://api.<your-domain>/v1/transactions \
       -H 'Content-Type: application/json' \
       -d '{"card_token":"tok_visa_4242","amount":10,"currency":"USD","country":"US","channel":"pos","merchant_category":"grocery"}'
   done | sort | uniq -c
   ```

   Screenshot shows a mix of `200` then `403`/`429` responses and the rule in the
   dashboard.

## 4.7 Agent-based protection (Cloudflare WARP + Tunnel connector)

Cloudflare's agent-based Zero Trust protection is provided by the **Cloudflare WARP
client** (Cloudflare One agent) and the **cloudflared** tunnel connector.

1. **Zero Trust → Settings → WARP Client**: note your team domain
   (`<team-name>.cloudflareaccess.com`).
2. Install the WARP client on your admin laptop (or on the Jump Server) from
   `https://one.one.cloudflare.com/download`, log in with your team domain and email
   OTP, and confirm **Connected**:
   - laptop: `warp-cli status` → `Status update: Connected`
   - screenshot the WARP client UI / `warp-cli status` and the Zero Trust **Devices** list.
3. **Zero Trust → Access → Applications → Add a self-hosted application**:
   - Application domain: `api.<your-domain>` (or `jump.<your-domain>` via Tunnel to
     the Jump Server).
   - Policy: `Allow` if email in your team list and **Require WARP** or one-time PIN.
   - Test in an incognito browser: login allowed with OTP; without WARP/policy the
     request is redirected to the Access login page (screenshot both).
4. Confirm the Tunnel connector is healthy (**Networks → Tunnels → fraud-origin →
   Healthy**) and screenshot the Jump Server service status:
   `aws ssm send-command ... "systemctl status cloudflared --no-pager"`.

## 4.8 Final tests to capture

| Test | Command | Expected evidence |
|---|---|---|
| Normal access | `curl -sS https://api.<domain>/health` | `200` `{"status":"ok"}` |
| WAF block | SQLi query on `/v1/decisions` | `403` + Cloudflare Security Event |
| Rate limit | 35 rapid POSTs to `/v1/transactions` | later requests `403`/`429` |
| DDoS / challenge | Under Attack Mode or Security Events page | challenge page / mitigated event |
| Origin locked | `curl -m 5 http://<ALB_DNS>/health` | timeout / connection refused |
| Agent active | `warp-cli status`, Tunnel = Healthy | "Connected", "Healthy" |
