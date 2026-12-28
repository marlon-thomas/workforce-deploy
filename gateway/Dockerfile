# gateway/Dockerfile — Workforce's own gateway: Caddy with two plugins, the one image every install runs (Workforce
# issue 519: production moved off stock caddy 2.8.4, which has no rate limits).
#
#   - github.com/caddy-dns/duckdns: the test environment gets real Let's Encrypt certificates through the DuckDNS API
#     (TLS_MODE=dns01, environments-design.md §4): no inbound internet, no router port-forward, no A record needed for
#     issuance; Tailscale provides reachability instead. Unused by the other Caddyfiles.
#   - github.com/mholt/caddy-ratelimit: the per-address limits every Caddyfile switches on with
#     GATEWAY_PER_ADDRESS_LIMITS=on (bin/gateway-limits.sh; RUNBOOK §7a, "Flood limits at the gateway").
#
# Caddy 2.11.9 (the duckdns plugin needs caddy >= 2.10 and go >= 1.24; 2.8.4 builds fatal). The builder's own Go
# (1.27.5, GO-2026-7037/7038/7051/7052; that image sets GOTOOLCHAIN=local) builds it, so the builder's digest fixes the toolchain too. Built and
# published by .github/workflows/build-gateway.yml as ghcr.io/<owner>/workforce-deploy-gateway, scanned there with grype
# (--only-fixed --fail-on high); installs run it by the digest pinned in bin/lib/common.sh (GATEWAY_OWN_IMAGE), never
# by its tag.
# Both images pinned by digest, each plugin by a released version and every raised module and package by an exact
# version (Workforce issues 53 and 519), so a rebuild makes the same gateway or fails.
FROM caddy:2.11.9-builder@sha256:409a9e515de42fb07fda78ac23b0c37f75d6a039858c399cad3de5c1c97eeeeb AS builder
# Workforce issue 519: modules Caddy 2.11.9 brings in at versions with published fixes, raised in this build only, each
# to the lowest version with the fix (xcaddy's go get only ever raises a module). golang.org/x/net is named by one of
# its packages because the module's root holds none.
#   golang.org/x/net                  v0.60.0 -> v0.64.0  GO-2026-6860 (high), GO-2026-6866, GO-2026-7051 (high)
#   github.com/klauspost/compress     v1.20.1 -> v1.20.2  GO-2026-6865 (high)
#   go.opentelemetry.io/otel          v1.46.0 -> v1.47.0  GO-2026-6975
#   go.opentelemetry.io/otel/sdk      v1.46.0 -> v1.47.0  GHSA-q7gw-24fr-5p69
#   go.opentelemetry.io/otel/sdk/log  v0.22.0 -> v1.47.0  GHSA-q7gw-24fr-5p69
#   go.opentelemetry.io/otel/trace    v1.46.0 -> v1.47.0  GHSA-q7gw-24fr-5p69
# Drop a line once the Caddy pinned above brings that version or newer itself.
RUN xcaddy build \
    --with github.com/caddy-dns/duckdns@v0.5.0 \
    --with github.com/mholt/caddy-ratelimit@v0.1.0 \
    --with golang.org/x/net/http2@v0.64.0 \
    --with github.com/klauspost/compress@v1.20.2 \
    --with go.opentelemetry.io/otel@v1.47.0 \
    --with go.opentelemetry.io/otel/sdk@v1.47.0 \
    --with go.opentelemetry.io/otel/sdk/log@v1.47.0 \
    --with go.opentelemetry.io/otel/trace@v1.47.0

FROM caddy:2.11.9@sha256:4851e54a46b206517c574821bb5cc67f170d2156041e9fbc4c9193b45e84a75b
# Workforce issue 519: the Alpine 3.24 packages of that base with published fixes, raised to the exact fixed versions.
# Alpine keeps only the newest build of each, so this build fails rather than drifts once one moves on: then raise the
# pin, or drop the line once the base above carries it. Busybox stays: the scripts run sh, wget and printenv in this
# container (bin/gateway-limits.sh, bin/gateway-reload.sh). curl stays too: it has no finding with a fix.
#   busybox, busybox-binsh, ssl_client  1.37.0-r31 -> 1.37.0-r35  CVE-2026-140044 (high); r32 left the index
#   libcrypto3, libssl3                 3.5.9-r0   -> 3.5.10-r0   CVE-2026-124709, CVE-2026-107494 and others (high)
#   zlib                                1.3.2-r1   -> 1.4-r0      CVE-2026-4738 (critical)
RUN apk add --no-cache --upgrade \
    busybox=1.37.0-r35 busybox-binsh=1.37.0-r35 ssl_client=1.37.0-r35 \
    libcrypto3=3.5.10-r0 libssl3=3.5.10-r0 \
    zlib=1.4-r0
# xcaddy (XCADDY_SETCAP=1 in the builder) gives the binary cap_net_bind_service=ep, and COPY keeps it: compose.yaml's
# cap_add note.
COPY --from=builder /usr/bin/caddy /usr/bin/caddy
