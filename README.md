# MovieBox Stremio Addon

[![Rust](https://img.shields.io/badge/Rust-2021-orange?logo=rust)](https://www.rust-lang.org/)
[![Docker GHCR](https://img.shields.io/badge/Docker-GHCR%20amd64%20%7C%20arm64-2496ED?logo=docker&logoColor=white)](https://github.com/Boss17536/moviebox-stremio-addon/pkgs/container/moviebox-stremio-addon)
[![Build & Release](https://github.com/Boss17536/moviebox-stremio-addon/actions/workflows/release.yml/badge.svg)](https://github.com/Boss17536/moviebox-stremio-addon/actions/workflows/release.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

A lightweight, self-hostable Rust Stremio addon built with `axum` and `tokio`. Run it on an old laptop, Raspberry Pi, Android phone (Termux), or personal VPS for low-latency lookups, your own residential IP, and zero hosting fees.

## Features

- **Sub-Second Lookups & Stale-While-Revalidate (SWR)**: Lock-free in-memory `DashMap` RAM cache backed by SQLite, request coalescing, and automatic next-episode prewarming so binge-watching resolves in milliseconds.
- **Auto-Healing Domains**: Optional `REMOTE_CONFIG_URL` polls a JSON config at startup and every 12 hours to refresh upstream hosts without restarting your binary.
- **Netflix-Style Auto-Failover (`bingeGroup`)**: Emits consistent `behaviorHints.bingeGroup` identifiers and multi-mirror CDN candidates so Stremio automatically falls over to the next stream if a host errors out.
- **Zero-Egress Direct-Link Mode**: Toggle `DIRECT_LINK_MODE=true` for free-tier PaaS hosts to emit header-free direct CDN links with zero video bandwidth proxying, or keep `DIRECT_LINK_MODE=false` locally for the full zero-copy HLS and parallel Range ring-buffer proxy.
- **English-First Ranking & Hardened Security**: Prioritizes English/Dual-Audio and Original tracks, verifies your path `SECRET_KEY` in constant time, signs proxy URLs with HMAC-SHA256, and guards scraped URLs against SSRF.

---

## Quick Start

### 1. Docker (Recommended — Linux, macOS, Windows, VPS)

```bash
git clone https://github.com/Boss17536/moviebox-stremio-addon.git
cd moviebox-stremio-addon
cp .env.example .env

# Generate a random 64-character SECRET_KEY and save it into .env
sed -i "s/^SECRET_KEY=.*/SECRET_KEY=$(openssl rand -hex 32)/" .env

# Create data dir owned by container non-root user (UID 10001)
mkdir -p data && sudo chown 10001:10001 data

# Start the addon (add --profile autoupdate to auto-pull new releases every 6h)
docker compose up -d
```

Install in Stremio Desktop using:
```text
http://127.0.0.1:7000/<YOUR_SECRET_KEY>/manifest.json
```

### 2. Windows (One-Click PowerShell)

```powershell
irm https://raw.githubusercontent.com/Boss17536/moviebox-stremio-addon/main/scripts/install-windows.ps1 | iex
```

Downloads the latest prebuilt `.exe`, generates a random 64-character `SECRET_KEY`, writes `.env`, starts the server **and a free Cloudflare HTTPS Tunnel (`cloudflared`)** in the background, and prints your ready-to-paste **`https://...trycloudflare.com`** Stremio & Nuvio URL. Re-run the same command anytime to update without changing your `SECRET_KEY` (set `$env:DISABLE_TUNNEL='1'` to skip the tunnel).

### 3. Linux (One-Click Bash + Optional `systemd` User Service)

```bash
curl -fsSL https://raw.githubusercontent.com/Boss17536/moviebox-stremio-addon/main/scripts/install-linux.sh | bash
```

Downloads the static `x86_64-unknown-linux-musl` binary plus `cloudflared`, generates `.env`, optionally sets up `systemd --user` services, and prints your universal **`https://...trycloudflare.com`** Stremio & Nuvio URL (set `DISABLE_TUNNEL=1` to skip the tunnel).

### 4. Android (Termux)

Install [Termux from F-Droid](https://f-droid.org/packages/com.termux/) (not the outdated Play Store build), then run:

```bash
curl -fsSL https://raw.githubusercontent.com/Boss17536/moviebox-stremio-addon/main/scripts/install-termux.sh | bash
```

Acquires a wake lock, installs `cloudflared`, downloads the `aarch64-linux-android` binary, generates `.env`, keeps both the addon and HTTPS tunnel running in `tmux` (or `nohup`), and prints your universal **`https://...trycloudflare.com`** URL.

---

## Automatic HTTPS Tunnel, Home Wi-Fi (LAN) & Permanent URLs

### Built-In Cloudflare Quick Tunnel (Default — Works on Stremio & Nuvio Everywhere)

All three one-click installers automatically download and start `cloudflared` to create a free, zero-account **`https://xxxx.trycloudflare.com/<YOUR_SECRET_KEY>/manifest.json`** URL. Because it uses real **HTTPS**, it works immediately in **Stremio** (Web, Desktop, Android, Android TV, LG webOS, iOS) and **Nuvio** on any device—both on your home Wi-Fi and away from home.

- **Note on restarts**: Free Cloudflare Quick Tunnels generate a new random `trycloudflare.com` URL whenever the host device restarts. Re-run the installer (or check `tunnel.log`) to get the new URL, or use **Tailscale Funnel** below for a permanent URL that never changes.
- **Home Wi-Fi / LAN (`http://<LAN-IP>:7000`)**: The server also binds to `0.0.0.0:7000` by default, which works directly in **Nuvio** and other native HTTP clients on your home Wi-Fi (Stremio requires `https://` for non-`127.0.0.1` hosts).
- **Windows Firewall note**: If LAN HTTP clients on your Wi-Fi cannot reach port `7000`, run PowerShell as Administrator once:
  ```powershell
  New-NetFirewallRule -DisplayName "MovieBox Stremio Addon" -Direction Inbound -Protocol TCP -LocalPort 7000 -Profile Private -Action Allow
  ```

### Option A: Tailscale Funnel (Easiest — Permanent HTTPS URL)

1. Install [Tailscale](https://tailscale.com/download) on the machine running the addon and enable **Funnel** in your Tailscale admin console.
2. Expose local port `7000`:
   ```bash
   tailscale funnel 7000
   ```
3. Tailscale prints a permanent HTTPS URL like `https://<machine>.<tailnet>.ts.net`. Your Stremio install URL becomes:
   ```text
   https://<machine>.<tailnet>.ts.net/<YOUR_SECRET_KEY>/manifest.json
   ```

### Option B: Cloudflare Tunnel (`cloudflared`)

- **Quick temporary HTTPS URL (no domain needed)**:
  ```bash
  cloudflared tunnel --url http://127.0.0.1:7000
  ```
- **Permanent HTTPS URL (with your own domain)**:
  Create a tunnel in the Cloudflare Zero Trust dashboard pointing `streams.yourdomain.com` to `http://127.0.0.1:7000`, and install:
  ```text
  https://streams.yourdomain.com/<YOUR_SECRET_KEY>/manifest.json
  ```

---

## Configuration (`.env`)

See [`.env.example`](.env.example) for all options. Key toggles:

| Variable | Default | Purpose |
| :--- | :--- | :--- |
| `SECRET_KEY` | *(required)* | 16+ char URL-safe token protecting all addon routes |
| `BIND_ADDR` | `0.0.0.0` | Bind interface (`0.0.0.0` for LAN + tunnel; set `127.0.0.1` for local-only) |
| `PORT` | `7000` | HTTP listening port |
| `DIRECT_LINK_MODE` | `false` | `false` = full local proxy; `true` = zero-egress direct CDN links only |
| `REMOTE_CONFIG_URL` | *(unset)* | Optional HTTPS JSON URL polled every 12h for auto-healing host lists |
| `ANIWATCH_API_URLS` | *(unset)* | Comma-separated self-hosted `aniwatch-api` v2 URLs for 1080p HLS anime |

---

## Player & Codec Compatibility Disclaimer

Streams packaged as **`MKV`**, **`HEVC` (H.265)**, or **`EAC3` / `DTS` / `TrueHD`** are marked with `behaviorHints.notWebReady: true` (`Ext/HW` badge). They **will not play in Stremio Web's browser HTML5 player** and may fail on some Smart TV web players. Use **Stremio Desktop**, the **Stremio Android app**, or an external player (**VLC** / **mpv** / **ExoPlayer**) for full codec support.

## Disclaimer

This software is a self-hosted indexing and streaming proxy tool provided for educational and personal use. You are solely responsible for how you deploy and configure it in your jurisdiction.
