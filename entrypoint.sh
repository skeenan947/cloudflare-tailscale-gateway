#!/bin/sh
# Gateway entrypoint: tailscaled + caddy + one Tailscale Service per app.
# Exits non-zero if tailscaled or caddy dies, so the container restarts.
set -eu

log() { printf '%s gateway: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }
die() { log "error: $*"; exit 1; }

: "${TS_HOSTNAME:=cf-gateway}"
: "${TS_TAGS:=tag:gateway}"
: "${TS_STATE_DIR:=/var/lib/tailscale}"
: "${TS_SOCKET:=/tmp/tailscale/tailscaled.sock}"
: "${TS_USERSPACE:=true}"
: "${TS_HTTP_REDIRECT:=true}"
: "${TS_UP_TIMEOUT:=120s}"
: "${REDIRECT_PORT_OFFSET:=1000}"
: "${CADDYFILE:=/etc/caddy/Caddyfile}"
: "${TS_AUTHKEY_FILE:=/run/secrets/ts_authkey}"
GATEWAY_SERVICES="${GATEWAY_SERVICES:-}"
TS_TAILNET="${TS_TAILNET:-}"

TS_PID=""
CADDY_PID=""
SERVICES=""
TMP_KEY=""

ts() { tailscale --socket="$TS_SOCKET" "$@"; }
# Run a long command in the background and wait, so SIGTERM is handled promptly.
bg_wait() { "$@" & wait $!; }

# ---- validate config -------------------------------------------------------
[ -n "$GATEWAY_SERVICES" ] || die "GATEWAY_SERVICES is empty (example: \"admin:8081 grafana:8082\")"
[ -n "$TS_TAILNET" ] || die "TS_TAILNET is empty (example: tail1234.ts.net)"
[ -r "$CADDYFILE" ] || die "Caddyfile not readable: $CADDYFILE"

for entry in $GATEWAY_SERVICES; do
	name=${entry%%:*}
	port=${entry#*:}
	printf '%s' "$name" | grep -Eq '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$' \
		|| die "bad service name in '$entry' (lowercase letters, digits, '-')"
	printf '%s' "$port" | grep -Eq '^[0-9]{4,5}$' || die "bad port in '$entry'"
	[ "$port" -ge 1024 ] && [ $((port + REDIRECT_PORT_OFFSET)) -le 65535 ] \
		|| die "port out of range in '$entry'"
	[ "$port" != 8079 ] && [ $((port + REDIRECT_PORT_OFFSET)) != 8079 ] \
		|| die "port 8079 is reserved for the health check ('$entry')"
	SERVICES="$SERVICES $name:$port"
done

# ---- shutdown ----------------------------------------------------------------
cleanup() {
	trap - TERM INT
	log "shutting down"
	if [ -n "$TS_PID" ] && kill -0 "$TS_PID" 2>/dev/null; then
		for entry in $SERVICES; do
			ts serve drain "svc:${entry%%:*}" >/dev/null 2>&1 || true
		done
	fi
	[ -n "$CADDY_PID" ] && kill -TERM "$CADDY_PID" 2>/dev/null || true
	[ -n "$TS_PID" ] && kill -TERM "$TS_PID" 2>/dev/null || true
	wait 2>/dev/null || true
	if [ -n "$TMP_KEY" ]; then rm -f "$TMP_KEY"; fi
	return 0
}
# shellcheck disable=SC2329 # invoked via trap
on_signal() { cleanup; exit 0; }
trap on_signal TERM INT

# ---- caddy config check (fails fast on missing certs or env) ----------------
caddy validate --config "$CADDYFILE" --adapter caddyfile >/dev/null 2>&1 \
	|| { caddy validate --config "$CADDYFILE" --adapter caddyfile || true; die "caddy validate failed"; }

# ---- tailscaled ----------------------------------------------------------------
mkdir -p "$(dirname "$TS_SOCKET")" "$TS_STATE_DIR"
if [ "$TS_USERSPACE" = "true" ]; then
	tun="userspace-networking"
else
	tun="tailscale0"
fi
log "starting tailscaled (tun=$tun)"
tailscaled --state="$TS_STATE_DIR/tailscaled.state" --statedir="$TS_STATE_DIR" \
	--socket="$TS_SOCKET" --tun="$tun" &
TS_PID=$!

i=0
until [ -S "$TS_SOCKET" ]; do
	kill -0 "$TS_PID" 2>/dev/null || die "tailscaled exited during startup"
	i=$((i + 1))
	[ "$i" -le 60 ] || die "tailscaled socket did not appear"
	sleep 0.5
done

# ---- tailscale up (declarative: --reset makes flags the full desired set) ---
# Only pass the auth key when the node is not logged in yet, so one-off keys
# work and a restart never re-authenticates.
backend_state() {
	ts status --json 2>/dev/null \
		| sed -n 's/^ *"BackendState": *"\([A-Za-z]*\)".*/\1/p' | head -n 1
}
i=0
state=$(backend_state)
while [ -z "$state" ] || [ "$state" = "NoState" ]; do
	i=$((i + 1))
	[ "$i" -le 60 ] || die "tailscaled did not report a state"
	sleep 0.5
	state=$(backend_state)
done
log "tailscaled state: $state"

key_arg=""
if [ "$state" = "NeedsLogin" ]; then
	if [ -s "$TS_AUTHKEY_FILE" ]; then
		key_arg="--auth-key=file:$TS_AUTHKEY_FILE"
	elif [ -n "${TS_AUTHKEY:-}" ]; then
		TMP_KEY=$(mktemp)
		chmod 600 "$TMP_KEY"
		printf '%s' "$TS_AUTHKEY" >"$TMP_KEY"
		key_arg="--auth-key=file:$TMP_KEY"
	else
		die "not logged in and no auth key: create $TS_AUTHKEY_FILE (Docker secret) or set TS_AUTHKEY"
	fi
fi
unset TS_AUTHKEY

log "tailscale up as $TS_HOSTNAME ($TS_TAGS)"
# shellcheck disable=SC2086 # key_arg is intentionally unquoted (may be empty)
bg_wait ts up --reset --hostname="$TS_HOSTNAME" --advertise-tags="$TS_TAGS" \
	--accept-dns=false --accept-routes=false --timeout="$TS_UP_TIMEOUT" $key_arg \
	|| die "tailscale up failed"
if [ -n "$TMP_KEY" ]; then rm -f "$TMP_KEY"; TMP_KEY=""; fi

# ---- caddy ---------------------------------------------------------------------
log "starting caddy"
caddy run --config "$CADDYFILE" --adapter caddyfile &
CADDY_PID=$!

# ---- Tailscale Services (reset first so removed apps disappear) -------------
ts serve reset || log "warning: tailscale serve reset failed"
for entry in $SERVICES; do
	name=${entry%%:*}
	port=${entry#*:}
	log "serving svc:$name https:443 -> 127.0.0.1:$port"
	ts serve --service="svc:$name" --https=443 "http://127.0.0.1:$port" \
		|| die "tailscale serve failed for svc:$name"
	if [ "$TS_HTTP_REDIRECT" = "true" ]; then
		rport=$((port + REDIRECT_PORT_OFFSET))
		log "serving svc:$name http:80 -> 127.0.0.1:$rport (redirect)"
		ts serve --service="svc:$name" --http=80 "http://127.0.0.1:$rport" \
			|| die "tailscale serve (http) failed for svc:$name"
	fi
done
ts serve status || true
log "ready"

# ---- supervise -------------------------------------------------------------------
while kill -0 "$TS_PID" 2>/dev/null && kill -0 "$CADDY_PID" 2>/dev/null; do
	sleep 2 &
	wait $! || true
done
kill -0 "$TS_PID" 2>/dev/null || log "tailscaled exited"
kill -0 "$CADDY_PID" 2>/dev/null || log "caddy exited"
cleanup
exit 1
