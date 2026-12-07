# gateway/Dockerfile — Workforce's own gateway: Caddy with two plugins, the one image every install runs (Workforce
# issue 519: production moved off stock caddy 2.8.4, which has no rate limits).
#
#   - github.com/caddy-dns/duckdns: the test environment gets real Let's Encrypt certificates through the DuckDNS API
#     (TLS_MODE=dns01, environments-design.md §4): no inbound internet, no router port-forward, no A record needed for
#     issuance; Tailscale provides reachability instead. Unused by the other Caddyfiles.
#   - github.com/mholt/caddy-ratelimit: the per-address limits every Caddyfile switches on with
#     GATEWAY_PER_ADDRESS_LIMITS=on (bin/gateway-limits.sh; RUNBOOK §7a, "Flood limits at the gateway").
#
# Caddy 2.10: the duckdns plugin requires it (v0.5.0 needs caddy >= 2.10, go >= 1.24 — 2.8.4 builds fatal). Built and
# published by .github/workflows/build-gateway.yml as ghcr.io/<owner>/workforce-deploy-gateway; installs run it by the
# digest pinned in bin/lib/common.sh (GATEWAY_OWN_IMAGE), never by its tag.
# Both images pinned by digest and each plugin by a released version (Workforce issues 53 and 519), so a rebuild makes
# the same gateway.
FROM caddy:2.10.2-builder@sha256:01668408cc26e2e00c9d067c30cb43b2ba14ad1f2808beda55503cb2a31f59dc AS builder
ENV GOTOOLCHAIN=auto
RUN xcaddy build \
    --with github.com/caddy-dns/duckdns@v0.5.0 \
    --with github.com/mholt/caddy-ratelimit@v0.1.0

FROM caddy:2.10.2@sha256:c3d7ee5d2b11f9dc54f947f68a734c84e9c9666c92c88a7f30b9cba5da182adb
COPY --from=builder /usr/bin/caddy /usr/bin/caddy
