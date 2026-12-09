# cloudflare-tailscale-gateway

Reach apps behind Cloudflare from your tailnet only. No Cloudflare Access, no app changes.

```
tailnet device -> https://admin.<tailnet>.ts.net -> this container -> https://app.example.com (with mTLS client cert)
everyone else  -> https://app.example.com -> Cloudflare WAF block
```

Details, testing, threat model and troubleshooting: [docs/DETAILS.md](docs/DETAILS.md).

## Setup

Replace `admin`, `app.example.com` and `you@example.com` with your own values.

```sh
cp .env.example .env    # set TS_TAILNET, ADMIN_UPSTREAM, GATEWAY_UID/GID (id -u, id -g)
mkdir -m 700 certs secrets state
```

### 1. Tailscale

1. Add to your policy file, and remove any allow-all grant:

   ```json
   "tagOwners":     { "tag:gateway": ["autogroup:admin"] },
   "autoApprovers": { "services": { "svc:admin": ["tag:gateway"] } },
   "grants": [ { "src": ["you@example.com"], "dst": ["svc:admin"], "ip": ["443", "80"] } ]
   ```

2. Admin console > Services > Define a Service: name `admin`, ports `tcp:443`, `tcp:80`.
3. Make sure MagicDNS and HTTPS certificates are on (DNS page).
4. Create an auth key tagged `tag:gateway` (not ephemeral), then:

   ```sh
   printf '%s' 'tskey-auth-...' > secrets/ts_authkey && chmod 600 secrets/ts_authkey
   ```

### 2. Cloudflare

1. Make a key and CSR:

   ```sh
   openssl ecparam -name prime256v1 -genkey -noout -out certs/admin.key
   openssl req -new -key certs/admin.key -out certs/admin.csr -subj "/CN=cf-gateway-admin"
   ```

2. SSL/TLS > Client Certificates > Create Certificate > "Use my private key and CSR". Paste the CSR, then save the certificate as `certs/admin.crt` and run `chmod 600 certs/*`. If the CSR is rejected, see [RSA fallback](docs/DETAILS.md#cloudflare-client-certificate).
3. Client Certificates > Hosts > add `app.example.com`.
4. Security > WAF > Custom rules, action **Block**:

   ```
   (http.host eq "app.example.com" and (not cf.tls_client_auth.cert_verified or cf.tls_client_auth.cert_revoked))
   ```

5. On the Worker, turn off `workers.dev` and Preview URLs (`workers_dev = false`, `preview_urls = false` in `wrangler.toml`).

### 3. App login

If the app's auth checks allowed origins (Clerk, for example), add `https://admin.<tailnet>.ts.net` to them.

### 4. Run

```sh
docker compose up -d --build
```

Or skip the build: CI publishes `ghcr.io/skeenan947/cloudflare-tailscale-gateway:main` (and `:<branch>` for PRs). Set that as `image:` and remove `build:` in `docker-compose.yml`.

Approve the host under Services > `admin` if it is not auto-approved. Then open `https://admin.<tailnet>.ts.net` from a tailnet device, and confirm the real hostname shows a Cloudflare block page off the tailnet.

## Adding an app

1. Repeat steps 1 to 3 for the new name.
2. Copy the `admin` site pair in `Caddyfile` (port `P` and `P+1000`).
3. Add `name:P` to `GATEWAY_SERVICES` and `NAME_UPSTREAM` to `.env`.
4. Run `docker compose up -d`.

## License

MIT
