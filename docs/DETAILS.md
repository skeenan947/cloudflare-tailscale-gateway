# Details

Reference for operators and agents. The [README](../README.md) has the setup steps.

Facts marked **UNVERIFIED** were not tested end to end (no real tailnet or Cloudflare zone was available when this was written).

## How it works

```
tailnet device -> https://admin.<tailnet>.ts.net (Tailscale Service svc:admin)
  -> container: tailscale serve terminates TLS -> caddy 127.0.0.1:8081
    -> https://app.example.com over the internet, presenting a Cloudflare mTLS client cert
      -> Cloudflare WAF: no verified client cert = Block
```

| File | Purpose |
| --- | --- |
| `Dockerfile` | `tailscale/tailscale:v1.106.4` + static `caddy` from `caddy:2.11.9-alpine`, pinned by digest |
| `entrypoint.sh` | tailscaled, `tailscale up`, caddy, `tailscale serve --service` per app; exits non-zero if either daemon dies |
| `Caddyfile` | per app: mTLS reverse proxy (port `P`) + short-name redirect (port `P+1000`); env placeholders only |
| `docker-compose.yml` | production launch: non-root, read-only root fs, caps dropped, no published ports |
| `compose.tun.yml` | fallback to kernel (TUN) networking |
| `.github/workflows/ci.yml` | shellcheck, build, `caddy validate`, `docker compose config`, then push to `ghcr.io/<owner>/<repo>:<branch>` (`/` becomes `-`); fork PRs are not pushed |

Entrypoint behavior:

- Auth key comes from `/run/secrets/ts_authkey` or `TS_AUTHKEY`, and is used only when the node is not logged in yet (one-off keys work; restarts never re-auth).
- `tailscale up --reset` with `--hostname`, `--advertise-tags`, `--accept-dns=false`, `--accept-routes=false`. `--reset` makes the flags the full desired state.
- `tailscale serve reset`, then per entry in `GATEWAY_SERVICES`: `--service=svc:<name> --https=443 http://127.0.0.1:<P>` and, unless `TS_HTTP_REDIRECT=false`, `--http=80 http://127.0.0.1:<P+1000>`.
- SIGTERM drains each Service, then stops caddy and tailscaled.
- Port 8079 is the Caddy health endpoint used by the compose healthcheck.
- Caddy strips `Tailscale-User-*` headers before forwarding, and rewrites `Location` redirects to the upstream host back to the ts.net name.

Config (`.env`):

| Var | Default | Notes |
| --- | --- | --- |
| `TS_TAILNET` | required | e.g. `tail1234.ts.net` |
| `GATEWAY_SERVICES` | required | `"admin:8081 grafana:8082"` |
| `<NAME>_UPSTREAM` | | referenced by the Caddyfile |
| `ADMIN_SERVICE` | `admin` | Service name of the first Caddyfile site pair |
| `TS_HOSTNAME` | `cf-gateway` | |
| `TS_TAGS` | `tag:gateway` | |
| `GATEWAY_UID` / `GATEWAY_GID` | `1000` | must own `certs/`, `secrets/`, `state/` |
| `TS_USERSPACE` | `true` | `false` needs `compose.tun.yml` |
| `TS_HTTP_REDIRECT` | `true` | |
| `REDIRECT_PORT_OFFSET` | `1000` | |

## Threat model

- **Goal:** only tailnet users granted `svc:<name>` reach the app. Everyone else gets a Cloudflare block page.
- **Trust:** Tailscale (identity, grants), Cloudflare (mTLS check, WAF rule), and the gateway host.
- **App auth still matters.** The gateway is a network filter, not authentication.
- **Gateway host compromised:** attacker gets the client cert and can reach the apps from anywhere until it is revoked. The node key belongs to a tagged node with no access unless you grant `tag:gateway` some (don't). Revoke the cert and remove the node.
- **Client cert leaked:** anyone holding it passes the rule. Revoke and reissue. Keep keys `0600` and validity short.
- **Side doors:** the rule only covers the hostname. `workers.dev`, preview URLs, or other routes to the Worker bypass it.
- **Allow-all grant:** if the Tailscale policy still has `src: ["*"], dst: ["*"]`, every tailnet member reaches the Service.
- **Rule removed or mTLS host disabled:** the app is public again. Re-run the tests below after any Cloudflare change.

## Tailscale notes

- Service hosts must use a tag identity; Tailscale v1.86+. Source: [Tailscale Services docs](https://tailscale.com/docs/features/tailscale-services).
- An OAuth client secret (`tskey-client-...`, scope `auth_keys`, tag `tag:gateway`) also works as the auth key.
- Tagged nodes do not expire by default.
- Linux clients older than 1.94 need `tailscale set --accept-routes` to reach Services.
- **UNVERIFIED:** Services in userspace networking mode. Tailscale's docs neither confirm nor rule it out. If clients can't connect while `serve status` looks right:

  ```sh
  docker compose -f docker-compose.yml -f compose.tun.yml up -d
  ```

  That runs as root with `NET_ADMIN` and `/dev/net/tun`.
- **UNVERIFIED:** MagicDNS short names (`http://admin`) for Services. The full ts.net name is the supported path.

## Cloudflare client certificate

**Plan check (UNVERIFIED for Free zones):** Cloudflare's docs say Free/Pro/Business get up to 100 active client certs per zone and only bring-your-own-CA is Enterprise. They don't state that `cf.tls_client_auth.*` works in WAF custom rules on Free. Confirm the rule saves in the dashboard.

**ECDSA vs RSA (UNVERIFIED):** Cloudflare's docs only show RSA. If the ECDSA CSR is rejected:

```sh
openssl genrsa -out certs/admin.key 2048
openssl req -new -key certs/admin.key -out certs/admin.csr -subj "/CN=cf-gateway-admin"
```

**Create via API** (needs `jq`; token with "SSL and Certificates Write"):

```sh
export CF_API_TOKEN=...   # never commit this
export CF_ZONE_ID=...
jq -n --rawfile csr certs/admin.csr '{csr: $csr, validity_days: 365}' \
  | curl -sS -X POST "https://api.cloudflare.com/client/v4/zones/$CF_ZONE_ID/client_certificates" \
      -H "Authorization: Bearer $CF_API_TOKEN" -H "Content-Type: application/json" --data @- \
  > certs/admin.response.json
jq '.success, .errors, .result.id, .result.status, .result.expires_on' certs/admin.response.json
jq -r '.result.certificate' certs/admin.response.json > certs/admin.crt
```

Keep `.result.id` for revocation.

**Inspect:**

```sh
openssl req -in certs/admin.csr -noout -text | grep -E "Subject:|Public Key Algorithm|NIST"
openssl x509 -in certs/admin.crt -noout -subject -issuer -dates -fingerprint -sha256
# cert and key match if these hashes are equal
openssl x509 -in certs/admin.crt -noout -pubkey | openssl sha256
openssl pkey -in certs/admin.key -pubout | openssl sha256
# exit 1 if it expires within 30 days
openssl x509 -in certs/admin.crt -noout -checkend 2592000
```

**Rotation:** new key + CSR, create the cert, swap files in `certs/`, `docker compose restart`, test, revoke the old one.

**Revocation:** dashboard (Client Certificates > cert > Revoke) or:

```sh
curl -sS -X DELETE "https://api.cloudflare.com/client/v4/zones/$CF_ZONE_ID/client_certificates/$CERT_ID" \
  -H "Authorization: Bearer $CF_API_TOKEN" | jq '.success, .result.status'
```

It is asynchronous (`pending_revocation`, then `revoked`). The `cert_revoked` clause blocks it once revoked.

**Several apps in one rule:** `http.host in {"a.example.com" "b.example.com"}`.

## Testing

Cloudflare side:

```sh
H=app.example.com
# before the rule: both return the app
curl -sS -o /dev/null -w '%{http_code}\n' "https://$H/"
curl -sS -o /dev/null -w '%{http_code}\n' --cert certs/admin.crt --key certs/admin.key "https://$H/"
# after the rule: 403 without cert, app with cert
curl -sS -o /dev/null -w '%{http_code}\n' "https://$H/"
curl -sS -o /dev/null -w '%{http_code}\n' --cert certs/admin.crt --key certs/admin.key "https://$H/"
# Host header with a port must also be 403 (if not, add the ":443" variant to the rule)
curl -sS -o /dev/null -w '%{http_code}\n' -H "Host: $H:443" "https://$H/"
# does Cloudflare request a client cert in the handshake?
openssl s_client -connect "$H:443" -servername "$H" -cert certs/admin.crt -key certs/admin.key </dev/null 2>/dev/null \
  | grep -A3 -i "acceptable client certificate"
```

Gateway side, from a tailnet device:

```sh
curl -sSI https://admin.<tailnet>.ts.net/
curl -sSI http://admin/          # expect 308 to the ts.net name (UNVERIFIED)
```

Off the tailnet (phone on cellular), `https://app.example.com` must show the block page.

Inside the container:

```sh
docker compose exec gateway tailscale --socket=/tmp/tailscale/tailscaled.sock status
docker compose exec gateway tailscale --socket=/tmp/tailscale/tailscaled.sock serve status --json
```

Local checks (same as CI):

```sh
shellcheck entrypoint.sh
docker build -t cf-tailscale-gateway:ci .
docker compose config --quiet
```

## App login

- The browser origin is `https://admin.<tailnet>.ts.net`; the app still sees `Host: app.example.com`.
- Auth providers that check origins (Clerk, for example) need the ts.net origin added to their allowed origins and authorized parties. **UNVERIFIED** whether every provider accepts a ts.net origin; development instances are usually more lenient than production ones.
- Absolute URLs in HTML/JS and cookies with `Domain=example.com` are not rewritten. If login loops, look there first.

**If a provider refuses the ts.net origin** (common for production instances tied to your domain), all **UNVERIFIED**:

- Tailscale split DNS for `example.com` that answers `app.example.com` with the Service's TailVIP.
- Serve the real name on the gateway with a real cert from ACME DNS-01 against Cloudflare (needs caddy-dns/cloudflare or an external ACME client; not included here).
- The gateway keeps resolving the public record (`--accept-dns=false`), so it does not loop to itself.

## Troubleshooting

| Symptom | Likely cause / fix |
| --- | --- |
| Log: `not logged in and no auth key` | `secrets/ts_authkey` empty and `./state` has no login |
| `tailscale up failed` / tags invalid | key lacks `tag:gateway`, or `tagOwners` missing |
| `caddy validate failed` | missing or unreadable `certs/<name>.crt`/`.key`, or empty `*_UPSTREAM` / `TS_TAILNET` |
| `permission denied` on `./state` | not owned by `GATEWAY_UID:GATEWAY_GID` |
| `tailscale serve failed for svc:x` | Service not defined, or node not tagged |
| Service "Pending approval" | approve the host, or fix `autoApprovers` |
| Name doesn't resolve | MagicDNS off, or old Linux client (`--accept-routes`) |
| Resolves but times out | missing grant; or userspace issue, try `compose.tun.yml` |
| TLS error on the ts.net name | HTTPS certificates off in tailnet DNS settings |
| `502` from the ts.net name | Caddy can't reach Cloudflare; check `docker compose logs` |
| Cloudflare block via the gateway | mTLS host not enabled, wrong or revoked cert |
| App reachable off the tailnet | rule not deployed, hostname typo, or a side door is open |
| Login loops | ts.net origin missing from the auth provider's allowed origins |
