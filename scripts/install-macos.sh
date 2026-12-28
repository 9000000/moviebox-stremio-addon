#!/usr/bin/env bash
set -euo pipefail

REPO="${ADDON_REPO:-Boss17536/moviebox-stremio-addon}"
INSTALL_DIR="${ADDON_DIR:-$HOME/Library/Application Support/moviebox-stremio-addon}"
BIND_ADDR="0.0.0.0"
if [ "${LOCAL_ONLY:-0}" = "1" ]; then
  BIND_ADDR="127.0.0.1"
fi
ENABLE_TUNNEL="1"
if [ "${DISABLE_TUNNEL:-0}" = "1" ]; then
  ENABLE_TUNNEL="0"
fi

ARCH="$(uname -m)"
case "${ARCH}" in
  arm64|aarch64)
    ASSET="moviebox-stremio-addon-macos-arm64.tar.gz"
    CF_ARCH="arm64"
    ;;
  x86_64)
    ASSET="moviebox-stremio-addon-macos-x86_64.tar.gz"
    CF_ARCH="amd64"
    ;;
  *)
    echo "[!] Unsupported macOS architecture: ${ARCH}" >&2
    exit 1
    ;;
esac

DOWNLOAD_URL="https://github.com/${REPO}/releases/latest/download/${ASSET}"
PLIST_LABEL="com.moviebox.stremio-addon"
TUNNEL_PLIST_LABEL="com.moviebox.stremio-tunnel"
LAUNCH_AGENTS_DIR="${HOME}/Library/LaunchAgents"
PLIST_PATH="${LAUNCH_AGENTS_DIR}/${PLIST_LABEL}.plist"
TUNNEL_PLIST_PATH="${LAUNCH_AGENTS_DIR}/${TUNNEL_PLIST_LABEL}.plist"
CLOUDFLARED_BIN="${INSTALL_DIR}/cloudflared"

for cmd in curl tar shasum; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "[!] Missing required tool: $cmd" >&2
    exit 1
  fi
done

detect_lan_ip() {
  local ip=""
  ip="$(ipconfig getifaddr en0 2>/dev/null || true)"
  if [ -z "$ip" ]; then
    ip="$(ipconfig getifaddr en1 2>/dev/null || true)"
  fi
  echo "$ip"
}

wait_for_tunnel_url() {
  local logfile="$1"
  local url=""
  for _ in $(seq 1 40); do
    if [ -f "$logfile" ]; then
      url="$(grep -Eo 'https://[a-z0-9-]+\.trycloudflare\.com' "$logfile" 2>/dev/null | head -n1 || true)"
      if [ -n "$url" ]; then
        echo "$url"
        return 0
      fi
    fi
    sleep 0.5
  done
  return 1
}

mkdir -p "${INSTALL_DIR}/data"
cd "${INSTALL_DIR}"

# Stop any running LaunchAgents or background processes
if command -v launchctl >/dev/null 2>&1; then
  launchctl unload "${PLIST_PATH}" 2>/dev/null || true
  launchctl unload "${TUNNEL_PLIST_PATH}" 2>/dev/null || true
fi
pkill -f "${INSTALL_DIR}/moviebox-stremio-addon" 2>/dev/null || true
pkill -f "cloudflared tunnel --no-autoupdate --url http://127.0.0.1:7000" 2>/dev/null || true

echo "[*] Downloading latest macOS (${ARCH}) release from ${DOWNLOAD_URL}..."
curl -fSL --retry 3 --retry-delay 2 "${DOWNLOAD_URL}" -o "${ASSET}"
curl -fSL --retry 3 --retry-delay 2 "https://github.com/${REPO}/releases/latest/download/SHA256SUMS.txt" -o "SHA256SUMS.txt"

EXPECTED_HASH="$(awk -v f="${ASSET}" '$2 == f || $2 == "*"f {print tolower($1); exit}' SHA256SUMS.txt)"
if [ -z "${EXPECTED_HASH}" ]; then
  rm -f "${ASSET}" SHA256SUMS.txt
  echo "[!] SHA-256 verification failed: ${ASSET} missing from SHA256SUMS.txt. Aborting." >&2
  exit 1
fi
ACTUAL_HASH="$(shasum -a 256 "${ASSET}" | awk '{print tolower($1)}')"
rm -f SHA256SUMS.txt
if [ "${ACTUAL_HASH}" != "${EXPECTED_HASH}" ]; then
  rm -f "${ASSET}"
  echo "[!] SHA-256 mismatch! Expected ${EXPECTED_HASH}, got ${ACTUAL_HASH}. Deleted archive and aborted." >&2
  exit 1
fi
echo "[OK] SHA-256 verified: ${ACTUAL_HASH}"

tar -xzf "${ASSET}"
rm -f "${ASSET}"
chmod +x "${INSTALL_DIR}/moviebox-stremio-addon"
# Remove macOS Gatekeeper quarantine flag so the verified release binary can run cleanly
xattr -d com.apple.quarantine "${INSTALL_DIR}/moviebox-stremio-addon" 2>/dev/null || true

if [ -f "${INSTALL_DIR}/.env" ]; then
  echo "[*] Keeping existing ${INSTALL_DIR}/.env"
  if [ "${BIND_ADDR}" = "0.0.0.0" ] && grep -qE '^BIND_ADDR=127\.0\.0\.1\s*$' "${INSTALL_DIR}/.env"; then
    sed -i '' 's/^BIND_ADDR=127\.0\.0\.1$/BIND_ADDR=0.0.0.0/' "${INSTALL_DIR}/.env"
    echo "[*] Updated BIND_ADDR to 0.0.0.0 for Home Wi-Fi / LAN access"
  fi
  SECRET_KEY="$(grep -E '^SECRET_KEY=' "${INSTALL_DIR}/.env" | head -n1 | cut -d= -f2- | tr -d '\r"'\''')"
else
  if command -v openssl >/dev/null 2>&1; then
    SECRET_KEY="$(openssl rand -hex 32)"
  else
    SECRET_KEY="$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')"
  fi
  cat > "${INSTALL_DIR}/.env" <<EOF
SECRET_KEY=${SECRET_KEY}
BIND_ADDR=${BIND_ADDR}
PORT=7000
DIRECT_LINK_MODE=false
SQLITE_PATH=./data/moviebox_addon.db
RUST_LOG=info
EOF
  chmod 600 "${INSTALL_DIR}/.env"
  echo "[*] Created ${INSTALL_DIR}/.env with a new 64-char SECRET_KEY"
fi

# Download cloudflared for automatic HTTPS tunnel if enabled
CF_CMD=""
if [ "${ENABLE_TUNNEL}" = "1" ]; then
  if [ -x "${CLOUDFLARED_BIN}" ] && [ "${UPDATE_TUNNEL:-0}" != "1" ]; then
    CF_CMD="${CLOUDFLARED_BIN}"
  elif command -v cloudflared >/dev/null 2>&1; then
    CF_CMD="$(command -v cloudflared)"
  else
    CF_URL="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-darwin-${CF_ARCH}.tgz"
    echo "[*] Downloading Cloudflare Tunnel (cloudflared-darwin-${CF_ARCH}) for universal HTTPS access..."
    if curl -fSL --retry 3 --retry-delay 2 "${CF_URL}" -o "cloudflared.tgz"; then
      tar -xzf "cloudflared.tgz"
      rm -f "cloudflared.tgz"
      chmod +x "${CLOUDFLARED_BIN}"
      xattr -d com.apple.quarantine "${CLOUDFLARED_BIN}" 2>/dev/null || true
      CF_CMD="${CLOUDFLARED_BIN}"
    else
      rm -f "cloudflared.tgz"
      echo "[!] Could not download cloudflared. Continuing with local/LAN URLs only."
    fi
  fi
fi

INSTALL_LAUNCHD="${INSTALL_LAUNCHD:-}"
if [ -z "${INSTALL_LAUNCHD}" ] && [ -t 0 ]; then
  read -r -p "Install LaunchAgent to auto-start on macOS login? [Y/n] " reply
  case "${reply:-Y}" in
    [Yy]*) INSTALL_LAUNCHD="yes" ;;
    *)     INSTALL_LAUNCHD="no" ;;
  esac
fi

TUNNEL_LOG="${INSTALL_DIR}/tunnel.log"
rm -f "${TUNNEL_LOG}"

if [ "${INSTALL_LAUNCHD}" = "yes" ]; then
  mkdir -p "${LAUNCH_AGENTS_DIR}"
  cat > "${PLIST_PATH}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${PLIST_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${INSTALL_DIR}/moviebox-stremio-addon</string>
  </array>
  <key>WorkingDirectory</key>
  <string>${INSTALL_DIR}</string>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>${INSTALL_DIR}/addon.log</string>
  <key>StandardErrorPath</key>
  <string>${INSTALL_DIR}/addon.err.log</string>
</dict>
</plist>
EOF
  launchctl load -w "${PLIST_PATH}"
  echo "[*] Enabled LaunchAgent: ${PLIST_LABEL}"

  if [ -n "${CF_CMD}" ]; then
    cat > "${TUNNEL_PLIST_PATH}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${TUNNEL_PLIST_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${CF_CMD}</string>
    <string>tunnel</string>
    <string>--no-autoupdate</string>
    <string>--url</string>
    <string>http://127.0.0.1:7000</string>
    <string>--logfile</string>
    <string>${TUNNEL_LOG}</string>
  </array>
  <key>WorkingDirectory</key>
  <string>${INSTALL_DIR}</string>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>${INSTALL_DIR}/tunnel.out.log</string>
  <key>StandardErrorPath</key>
  <string>${INSTALL_DIR}/tunnel.err.log</string>
</dict>
</plist>
EOF
    launchctl load -w "${TUNNEL_PLIST_PATH}"
    echo "[*] Enabled LaunchAgent: ${TUNNEL_PLIST_LABEL}"
  fi
else
  echo "[*] Starting moviebox-stremio-addon in the background..."
  nohup "${INSTALL_DIR}/moviebox-stremio-addon" >> "${INSTALL_DIR}/addon.log" 2>&1 &
  if [ -n "${CF_CMD}" ]; then
    echo "[*] Starting Cloudflare HTTPS Tunnel (takes ~5 seconds)..."
    nohup "${CF_CMD}" tunnel --no-autoupdate --url http://127.0.0.1:7000 > "${TUNNEL_LOG}" 2>&1 &
  fi
fi

TUNNEL_URL=""
if [ -n "${CF_CMD}" ]; then
  TUNNEL_URL="$(wait_for_tunnel_url "${TUNNEL_LOG}" || true)"
fi

LAN_IP="$(detect_lan_ip)"
echo ""
echo "============================================================"
if [ -n "${TUNNEL_URL}" ]; then
  echo " [BEST] Universal HTTPS URL (Stremio & Nuvio on Mac, Phone, TV):"
  echo "   ${TUNNEL_URL}/${SECRET_KEY}/manifest.json"
  echo "   (Free Quick Tunnel URL resets on reboot; re-run script or check ${TUNNEL_LOG})"
  echo ""
elif [ "${ENABLE_TUNNEL}" = "1" ]; then
  echo " [!] Tunnel URL not ready yet. Check: ${TUNNEL_LOG}"
fi
echo " This Mac URL (Stremio/Nuvio) : http://127.0.0.1:7000/${SECRET_KEY}/manifest.json"
if [ -n "${LAN_IP}" ] && [ "${BIND_ADDR}" = "0.0.0.0" ]; then
  echo " Home Wi-Fi LAN (Nuvio/HTTP)  : http://${LAN_IP}:7000/${SECRET_KEY}/manifest.json"
fi
echo " Health Check                 : http://127.0.0.1:7000/${SECRET_KEY}/health"
echo " Logs                         : ${INSTALL_DIR}/addon.log"
echo " Remove auto-start            : launchctl unload '${PLIST_PATH}' '${TUNNEL_PLIST_PATH}' 2>/dev/null; rm -f '${PLIST_PATH}' '${TUNNEL_PLIST_PATH}'"
echo " Privacy                      : Keep your manifest URL private (it contains your SECRET_KEY)."
echo " Re-run this script anytime to update or get a fresh HTTPS URL."
echo "============================================================"
