# trackex hub image: a static musl build of trackex-hub on Alpine, run as an unprivileged user.
# Build and run it with compose.yaml (`docker compose up -d --build` from hub/); no registry.
# Both base images are pinned by digest; each is multi-architecture, so the image builds natively
# on amd64 and arm64 hosts.

FROM rust:1.100-alpine3.24@sha256:8d0e82abfdf9a38071e07cabc5afba4ddbe077631a80e4e742a760c38beadc33 AS build
RUN apk add --no-cache cmake make musl-dev
WORKDIR /src
# The base image brings rustup and the C tools; the compiler is the hub's release toolchain, whatever
# version the image itself carries.
COPY rust-toolchain.toml ./
RUN rustup toolchain install
# The declared example is copied because cargo needs it to load the manifest.
COPY Cargo.toml Cargo.lock ./
COPY src src
COPY migrations migrations
COPY examples examples
RUN cargo build --locked --release --bin trackex-hub \
    && cp target/release/trackex-hub /trackex-hub

FROM alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf
# The config lives in the volume beside the database; /etc/trackex-hub/config.toml (the hub's
# default) points at it, so `docker compose exec hub trackex-hub invite --qr` needs no --config.
RUN addgroup -S -g 10001 trackex \
    && adduser -S -D -H -u 10001 -G trackex -h /var/lib/trackex-hub -s /sbin/nologin trackex \
    && install -d -m 0700 -o trackex -g trackex /var/lib/trackex-hub \
    && install -d -m 0755 /etc/trackex-hub \
    && ln -s /var/lib/trackex-hub/config.toml /etc/trackex-hub/config.toml
COPY --from=build --chmod=0755 /trackex-hub /usr/bin/trackex-hub
COPY --chmod=0755 packaging/linux/docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
USER trackex
WORKDIR /var/lib/trackex-hub
VOLUME ["/var/lib/trackex-hub"]
EXPOSE 8443
HEALTHCHECK --interval=30s --timeout=15s --start-period=120s --retries=3 \
    CMD ["/bin/sh", "-c", "trackex-hub status | grep -q '\"running\":true'"]
ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
CMD ["serve"]
