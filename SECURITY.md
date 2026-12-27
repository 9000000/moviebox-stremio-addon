# Security & Trust Model

This document explains how `moviebox-stremio-addon` protects your local machine, how release binaries are built and verified, and what network exposure to expect.

## Built-In Security Controls

- **Constant-Time Path Authentication**: Every addon endpoint (`manifest.json`, `stream`, `subtitles`, `health`) requires your locally generated 64-character random `SECRET_KEY`, verified in constant time (`subtle::ConstantTimeEq`).
- **Signed, Expiring Stream Tokens**: Proxy URLs (`/play`, `/hls`, `/dash`, `/sub`) are signed with **HMAC-SHA256** and expire automatically.
- **SSRF Protection**: Scraped media/subtitle URLs are validated and blocked from targeting private, loopback, or link-local IP ranges.
- **Log Redaction**: Access logs automatically scrub your `SECRET_KEY` and signed tokens before printing.
- **No Telemetry, No Accounts, No Admin Rights Required**: The server stores only its local SQLite cache in `./data/` and runs under your normal user account.
- **Optional Remote Config**: `REMOTE_CONFIG_URL` is disabled by default and only active if you explicitly configure it in `.env`.

## Verifying Release Binaries

1. **Automated SHA-256 Checksum Verification**: All three installers (`install-windows.ps1`, `install-linux.sh`, `install-termux.sh`) download `SHA256SUMS.txt` from the GitHub Release, verify the downloaded binary's SHA-256 hash before extracting or running it, and immediately delete the file and abort on any mismatch.
2. **GitHub Actions Build Provenance Attestations**: Every release binary is compiled on GitHub's hosted CI runners (see `.github/workflows/release.yml`) and signed with `actions/attest-build-provenance`. You can cryptographically verify that a downloaded binary was built from this exact repository:
   ```bash
   gh attestation verify moviebox-stremio-addon-windows-x86_64.exe --repo Boss17536/moviebox-stremio-addon
   ```
3. **Build from Source**: If you prefer never to run prebuilt binaries, clone the repo and compile locally with `cargo build --release`.

## Network Exposure & Privacy Notes

- **Cloudflare Quick Tunnel (Default)**: The one-command installers start Cloudflare's official `cloudflared` to create a temporary `https://*.trycloudflare.com` URL so Stremio/Nuvio on phones and TVs can connect over HTTPS.
  - **Keep your manifest URL private**: Anyone who has your complete `https://.../<SECRET_KEY>/manifest.json` URL can query your addon and use your bandwidth. Never post your manifest URL publicly.
  - **Opt out anytime**: Set `DISABLE_TUNNEL=1` and `LOCAL_ONLY=1` before running the installer to bind strictly to `127.0.0.1:7000` with zero external exposure.
- **Third-Party Providers**: Because this is self-hosted, stream lookups and playback requests originate from your device's internet connection.

## Reporting a Vulnerability

If you discover a security issue (such as an SSRF bypass, token verification bug, or secret leak), please open a private security advisory on GitHub or report it responsibly before public disclosure.
