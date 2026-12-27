# Stage 1: Static musl builder
# Note: uses rust:alpine (uuid 1.29.3 / icu_* 2.4.0 / time 0.3.55 in Cargo.lock require rustc >= 1.89)
FROM rust:alpine AS builder

RUN apk add --no-cache musl-dev pkgconfig openssl-dev build-base

WORKDIR /app
COPY Cargo.toml Cargo.lock* ./

# Pre-cache dependencies cleanly
RUN mkdir -p src && echo "fn main() {}" > src/main.rs && echo "" > src/lib.rs \
    && cargo build --release || true \
    && rm -rf src

COPY src ./src
COPY tests ./tests
RUN rm -rf target/release/moviebox-stremio-addon target/release/deps/moviebox_stremio_addon* target/release/deps/libmoviebox_stremio_addon* \
    && touch src/main.rs src/lib.rs \
    && cargo build --release --bin moviebox-stremio-addon

# Stage 2: Minimal Alpine runner
FROM alpine:latest AS runtime

RUN apk add --no-cache ca-certificates curl libgcc \
    && addgroup -S -g 10001 addon \
    && adduser -S -u 10001 -G addon -h /app addon

WORKDIR /app
COPY --from=builder /app/target/release/moviebox-stremio-addon /usr/local/bin/moviebox-stremio-addon

RUN mkdir -p /app/data && chown -R addon:addon /app
USER addon

ENV BIND_ADDR=0.0.0.0
ENV PORT=7000
ENV SQLITE_PATH=/app/data/moviebox_addon.db
ENV RUST_LOG=info

# Default port hint; runtime binds dynamically to $PORT (Render/Railway/Fly compatible)
EXPOSE 7000

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD curl -fsS "http://127.0.0.1:${PORT}/${SECRET_KEY}/health" > /dev/null || exit 1

ENTRYPOINT ["/usr/local/bin/moviebox-stremio-addon"]
