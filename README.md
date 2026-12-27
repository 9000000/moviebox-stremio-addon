# MovieBox Private Stremio Addon

[![Rust](https://img.shields.io/badge/Rust-1.85%2B-orange?logo=rust)](https://www.rust-lang.org/)
[![Docker](https://img.shields.io/badge/Docker-Alpine%20Multi--Stage-2496ED?logo=docker)](https://www.docker.com/)
[![Deploy to Render](https://img.shields.io/badge/Deploy-Render%20Free%20Tier-46E3B7?logo=render)](https://render.com/)

A blazing-fast, English-first Stremio & Nuvio addon written in Rust (`axum 0.8` + `tokio` + `reqwest` + `dashmap` + `rusqlite`), featuring zero-buffer HLS streaming, sub-second aggressive early-exit discovery, `bingeGroup` auto-failover, zero-egress `DIRECT_LINK_MODE`, and remote auto-healing domain rotation.

## Features

- **Zero-Buffer Zero-Copy HLS Proxy:** Streams segments straight via `axum::body::Body::from_stream` with full HTTP `Range` / `Content-Range` pass-through, concurrent playlist coalescing, and a global semaphore RAM guard for low-RAM devices (Termux / Render Free Tier).
- **Sub-Second Discovery (800ms Soft-Grace + Aggressive Early-Exit):** Races all enabled providers inside a `JoinSet`. Any verified `1080p+` English HLS/MP4 hit arriving in `< 800ms` immediately aborts pending stragglers; other `1080p+` hits arm an 800ms grace window.
- **Persistent HTTP/2 Keep-Alive Handshakes:** Reuses a warm HTTP/2 connection pool across API discovery, `HEAD` probes, and HLS manifests while keeping multi-socket HTTP/1.1 workers for parallel MP4/MKV Range ring-buffer fetches.
- **Auto-Healing Remote Config:** Polls an optional raw GitHub Gist JSON URL (`REMOTE_CONFIG_URL`) at startup and every 12 hours to swap rotated upstream domains into live `HostPool` memory without restarts or recompiles.
- **Global English-First Matrix + Netflix Auto-Failover:** Ranks confirmed English/Dual-Audio (`+1000`) above Original (`+800`) and Unknown (`+500`), sorts English subtitles first, and emits `moviebox-addon|{type}|{imdb_id}[|{season}|{episode}]` in `behaviorHints.bingeGroup`.
- **Zero-Egress `DIRECT_LINK_MODE`:** Optional mode for free-tier cloud hosts that emits only open CDN links requiring no `Referer`, `Origin`, or `Cookie` headers and disables `/play/` and `/hls/` egress.
- **Multi-Provider Stack:** MovieBox (updated mobile BFF signing), Kari (`MovySX`/`VidGold`), Vidora (Prism + placeholder/`< 1KB` filter), Aniwatch-API v2 (`+1000` anime tier), Miruro (SvelteKit `__data.json`), Dramachi, 4KHDHub (`.dad`/`.fans` failover), SuperEmbed, SmashyStream, plus optional toggles for Consumet, Embed.su/VidSrc, Videasy, and Catflix.
- **Real-Time Observability:** `/{SECRET_KEY}/health` exposes per-provider `hitRate`, `p50LatencyMs`, `p95LatencyMs`, `errorCounts` (`http403`, `http502`, `timeouts`), breaker cooldown state, host pool health, and remote config sync status.

## Install on Stremio via Render (Free Tier)

1. Push this repository to GitHub (private or public).
2. Create a **New Web Service** on [Render](https://render.com/) -> **Docker** runtime -> select your repo.
3. Add the minimum environment variables in Render:
   - `SECRET_KEY` — random URL-safe token (16+ chars, e.g. `openssl rand -hex 32`)
   - `BIND_ADDR=0.0.0.0`
   - `DIRECT_LINK_MODE=true` *(recommended on free-tier bandwidth caps; set `false` for full proxy mode)*
   - `REMOTE_CONFIG_URL=https://gist.githubusercontent.com/<user>/<id>/raw/config.json` *(optional)*
   - `ANIWATCH_API_URLS=https://your-aniwatch-api.example.com` *(optional self-hosted Aniwatch v2)*
4. Deploy. Once live, install in Stremio using:
   ```text
   https://<your-service>.onrender.com/<SECRET_KEY>/manifest.json
   ```
5. Monitor upstream health at:
   ```text
   https://<your-service>.onrender.com/<SECRET_KEY>/health
   ```

> **Note:** On Render Free Tier, `DIRECT_LINK_MODE=true` keeps egress near zero by filtering out hotlink-locked streams that require `Referer`/`Origin`/`Cookie`. For full proxied support across hotlink-locked CDNs, self-host with Docker or a VPS.

## Self-Hosting

### `docker-compose.yml`

```yaml
services:
  moviebox-addon:
    build:
      context: .
      dockerfile: Dockerfile
    container_name: moviebox-stremio-addon
    restart: unless-stopped
    env_file:
      - .env
    environment:
      BIND_ADDR: "0.0.0.0"
      PORT: "7000"
      SQLITE_PATH: "/app/data/moviebox_addon.db"
    ports:
      - "127.0.0.1:7000:7000"
    volumes:
      - addon_data:/app/data
    read_only: true
    tmpfs:
      - /tmp
    security_opt:
      - no-new-privileges:true
    mem_limit: 256m

volumes:
  addon_data:
```

Run with:

```bash
cp .env.example .env
# Edit .env with a strong SECRET_KEY
docker compose up -d --build
```

### `.env.example` (Key Toggles)

```dotenv
SECRET_KEY=change_me_to_random_hex
BIND_ADDR=0.0.0.0
PORT=7000

# Zero-Egress Mode (true for free PaaS; false for full zero-copy HLS/Range proxy)
DIRECT_LINK_MODE=false

# Remote Config Auto-Heal (raw GitHub Gist JSON polled at startup & every 12h)
# REMOTE_CONFIG_URL=https://gist.githubusercontent.com/<user>/<id>/raw/config.json

# Proxy & Discovery Tuning
HLS_MAX_CONCURRENT_SEGS=8
SOFT_GRACE_MS=800
PROVIDER_COOLDOWN_SECS=60
PREFERRED_AUDIO=en,original
HINDI_ONLY=false
PREWARM_TOP_STREAM=true

# Providers
ENABLE_4KHDHUB=true
FOURKHDHUB_URLS=https://4khdhub.dad,https://4khdhub.fans
ENABLE_DRAMACHI=true
ENABLE_OLLYEMBED=true
ENABLE_KARI_UPSTREAM=true
ENABLE_VIDORA=true
ENABLE_SUPEREMBED=true
ENABLE_SMASHYSTREAM=true
ENABLE_ANIWATCH=true
# ANIWATCH_API_URLS=https://your-aniwatch-api.example.com
ENABLE_MIRURO=true

# PoW / bot-gated or DMCA-blocked providers (disabled by default)
ENABLE_CONSUMET=false
ENABLE_EMBED_SU=false
ENABLE_VIDEASY=false
ENABLE_CATFLIX=false
```

### Remote Config JSON Format (GitHub Gist)

```json
{
  "fourkhdhub_urls": ["https://4khdhub.dad", "https://4khdhub.fans"],
  "aniwatch_urls": ["https://your-aniwatch-api.example.com"],
  "smashystream_urls": ["https://embed.smashystream.com"]
}
```

## Development & Tests

```bash
cargo test --all-targets
```

See [`.env.example`](.env.example) for the complete list of environment variables and tuning knobs.
