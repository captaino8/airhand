# syntax=docker/dockerfile:1
FROM rust:1-slim-bookworm AS builder
WORKDIR /src
COPY account-server ./account-server
WORKDIR /src/account-server
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/src/account-server/target \
    cargo build --release \
 && cp target/release/airhand-account-server /airhand-account-server

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/*
COPY --from=builder /airhand-account-server /usr/local/bin/airhand-account-server
ENV ACCOUNT_LISTEN=0.0.0.0:4434 \
    ACCOUNT_DB=/data/account.db \
    RUST_LOG=info
VOLUME ["/data"]
EXPOSE 443/tcp 4434/tcp
ENTRYPOINT ["/usr/local/bin/airhand-account-server"]
