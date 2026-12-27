#!/data/data/com.termux/files/usr/bin/bash
set -euo pipefail

REPO="${ADDON_REPO:-Boss17536/moviebox-stremio-addon}"
INSTALL_DIR="${ADDON_DIR:-$HOME/moviebox-stremio-addon}"
BIND_ADDR="0.0.0.0"
if [ "${LOCAL_ONLY:-0}" = "1" ]; then
  BIND_ADDR="127.0.0.1"
fi
ENABLE_TUNNEL="1"
if [ "${DISABLE_TUNNEL:-0}" = "1" ]; then
  ENABLE_TUNNEL="0"
fi
ASSET="moviebox-stremio-addon-android-aarch64.tar.gz"
DOWNLOAD_URL="https://github.com/${REPO}/releases/latest/download/${ASSET}"

detect_lan_ip() {
  local ip=""
  if command -v ip >/dev/null 2>&1; then
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}')"
  fi
  if [ -z "$ip" ] && command -v ifconfig >/dev/null 2>&1; then
    ip="$(ifconfig wlan0 2>/dev/null | awk '/inet /{print $2; exit}' | sed 's/^addr://')"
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

echo "[*] Acquiring Termux wake lock..."
termux-wake-lock 2>/dev/null || echo "[!] termux-wake-lock unavailable (continuing)"

echo "[*] Installing minimal dependencies (curl, tar, openssl-tool)..."
pkg update -y >/dev/null 2>&1 || true
pkg install -y curl tar openssl-tool >/dev/null

if [ "${ENABLE_TUNNEL}" = "1" ] && ! command -v cloudflared >/dev/null 2>&1; then
  echo "[*] Installing cloudflared for universal HTTPS access..."
  pkg install -y cloudflared >/dev/null 2>&1 || echo "[!] Could not install cloudflared from pkg. Continuing with local/LAN URLs only."
fi

mkdir -p "${INSTALL_DIR}/data"
cd "${INSTALL_DIR}"

echo "[*] Stopping any existing addon/tunnel instances..."
pkill -f "${INSTALL_DIR}/moviebox-stremio-addon" 2>/dev/null || true
pkill -f "cloudflared tunnel --no-autoupdate --url http://127.0.0.1:7000" 2>/dev/null || true
if command -v tmux >/dev/null 2>&1; then
  tmux kill-session -t moviebox-addon 2>/dev/null || true
  tmux kill-session -t moviebox-tunnel 2>/dev/null || true
fi

echo "[*] Downloading latest Android aarch64 release from ${DOWNLOAD_URL}..."
curl -fSL --retry 3 --retry-delay 2 "${DOWNLOAD_URL}" -o "${ASSET}"
curl -fSL --retry 3 --retry-delay 2 "https://github.com/${REPO}/releases/latest/download/SHA256SUMS.txt" -o "SHA256SUMS.txt"

EXPECTED_HASH="$(awk -v f="${ASSET}" '$2 == f || $2 == "*"f {print tolower($1); exit}' SHA256SUMS.txt)"
if [ -z "${EXPECTED_HASH}" ]; then
  rm -f "${ASSET}" SHA256SUMS.txt
  echo "[!] SHA-256 verification failed: ${ASSET} missing from SHA256SUMS.txt. Aborting." >&2
  exit 1
fi
ACTUAL_HASH="$(sha256sum "${ASSET}" | awk '{print tolower($1)}')"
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

if [ -f "${INSTALL_DIR}/.env" ]; then
  echo "[*] Keeping existing .env"
  if [ "${BIND_ADDR}" = "0.0.0.0" ] && grep -qE '^BIND_ADDR=127\.0\.0\.1\s*$' "${INSTALL_DIR}/.env"; then
    sed -i 's/^BIND_ADDR=127\.0\.0\.1$/BIND_ADDR=0.0.0.0/' "${INSTALL_DIR}/.env"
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

if command -v tmux >/dev/null 2>&1; then
  tmux new-session -d -s moviebox-addon "cd '${INSTALL_DIR}' && exec ./moviebox-stremio-addon >> addon.log 2>&1"
  RUNNER="tmux session 'moviebox-addon'"
else
  nohup "${INSTALL_DIR}/moviebox-stremio-addon" >> "${INSTALL_DIR}/addon.log" 2>&1 &
  RUNNER="nohup background process (PID $!)"
fi

TUNNEL_LOG="${INSTALL_DIR}/tunnel.log"
TUNNEL_URL=""
if [ "${ENABLE_TUNNEL}" = "1" ] && command -v cloudflared >/dev/null 2>&1; then
  rm -f "${TUNNEL_LOG}"
  echo "[*] Starting Cloudflare HTTPS Tunnel (takes ~5 seconds)..."
  if command -v tmux >/dev/null 2>&1; then
    tmux new-session -d -s moviebox-tunnel "exec cloudflared tunnel --no-autoupdate --url http://127.0.0.1:7000 > '${TUNNEL_LOG}' 2>&1"
  else
    nohup cloudflared tunnel --no-autoupdate --url http://127.0.0.1:7000 > "${TUNNEL_LOG}" 2>&1 &
  fi
  TUNNEL_URL="$(wait_for_tunnel_url "${TUNNEL_LOG}" || true)"
fi

LAN_IP="$(detect_lan_ip)"
echo ""
echo "============================================================"
echo " Running via ${RUNNER} (listening on ${BIND_ADDR}:7000)"
if [ -n "${TUNNEL_URL}" ]; then
  echo ""
  echo " [BEST] Universal HTTPS URL (Stremio & Nuvio on Phone, TV, PC):"
  echo "   ${TUNNEL_URL}/${SECRET_KEY}/manifest.json"
  echo "   (Free Quick Tunnel URL resets on phone restart; re-run script for a fresh URL)"
  echo ""
elif [ "${ENABLE_TUNNEL}" = "1" ]; then
  echo " [!] Tunnel URL not ready yet. Check: ${TUNNEL_LOG}"
fi
echo " This Phone URL (Stremio/Nuvio) : http://127.0.0.1:7000/${SECRET_KEY}/manifest.json"
if [ -n "${LAN_IP}" ] && [ "${BIND_ADDR}" = "0.0.0.0" ]; then
  echo " Home Wi-Fi LAN (Nuvio/HTTP)    : http://${LAN_IP}:7000/${SECRET_KEY}/manifest.json"
fi
echo " Health Check                   : http://127.0.0.1:7000/${SECRET_KEY}/health"
echo " Logs                           : tail -f ${INSTALL_DIR}/addon.log"
echo " Privacy                        : Keep your manifest URL private (it contains your SECRET_KEY)."
echo "============================================================"
