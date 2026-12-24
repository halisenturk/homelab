# Caddy + Cloudflare DNS module (not in the official image, so we build it with xcaddy).
# Why: a wildcard certificate (*.lab.example.com) from Let's Encrypt needs the DNS-01 challenge,
# so Caddy must be able to create and remove a temporary TXT record at Cloudflare.
FROM caddy:2.11.9-builder AS builder
RUN xcaddy build v2.11.9 --with github.com/caddy-dns/cloudflare@v0.2.4

FROM caddy:2.11.9
COPY --from=builder /usr/bin/caddy /usr/bin/caddy
