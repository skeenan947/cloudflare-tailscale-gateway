# One image: tailscaled + tailscale CLI from the official image, plus the
# static caddy binary from the official caddy image. No caddy plugins.
# Tags are pinned by digest; bump both together when updating.
FROM caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0 AS caddy

FROM tailscale/tailscale:v1.106.4@sha256:f35eb2bb8142b452a8f3bd04b163406200c3a28cb11437b539efdec9bad23a9c

COPY --from=caddy /usr/bin/caddy /usr/local/bin/caddy
COPY entrypoint.sh /usr/local/bin/gateway-entrypoint
COPY Caddyfile /etc/caddy/Caddyfile

# Caddy and the tailscaled socket live on tmpfs so the root fs can be read-only
# and the container can run as a non-root user.
ENV XDG_CONFIG_HOME=/tmp/caddy/config \
    XDG_DATA_HOME=/tmp/caddy/data \
    TS_SOCKET=/tmp/tailscale/tailscaled.sock \
    TS_STATE_DIR=/var/lib/tailscale

RUN chmod 0755 /usr/local/bin/gateway-entrypoint && caddy version

ENTRYPOINT ["/usr/local/bin/gateway-entrypoint"]
