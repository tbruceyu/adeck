# Multi-stage build for standalone adeck-gateway.
# Build from the AdeckDaemon/ workspace root:
#   docker build -f crates/adeck-gateway/Dockerfile -t adeck-gateway AdeckDaemon

FROM rust:1.85-bookworm AS builder
WORKDIR /src
COPY . .
RUN cargo build --release --locked -p adeck-gateway

FROM debian:bookworm-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && useradd -r -u 10001 -m -d /data adeck \
    && install -d -m 0700 -o adeck -g adeck /data

COPY --from=builder /src/target/release/adeck-gateway /usr/local/bin/adeck-gateway

USER adeck
WORKDIR /data
EXPOSE 5101

ENV GATEWAY_MODE=standalone \
    GATEWAY_BIND=0.0.0.0:5101 \
    GATEWAY_DATA_DIR=/data \
    GATEWAY_ALLOW_REGISTRATION=true

ENTRYPOINT ["/usr/local/bin/adeck-gateway"]
