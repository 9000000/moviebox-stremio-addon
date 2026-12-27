#!/data/data/com.termux/files/usr/bin/bash
set -euo pipefail

REPO="${ADDON_REPO:-Boss17536/moviebox-stremio-addon}"
INSTALL_DIR="${ADDON_DIR:-$HOME/moviebox-stremio-addon}"
BIND_ADDR="0.0.0.0"
if [ "${LOCAL_ONLY:-0}" = "1" ]; then
  BIND_ADDR="127.0.0.1"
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

echo "[*] Acquiring Termux wake lock..."
termux-wake-lock 2>/dev/null || echo "[!] termux-wake-lock unavailable (continuing)"

echo "[*] Installing minimal dependencies (curl, tar, openssl-tool)..."
pkg update -y >/dev/null 2>&1 || true
pkg install -y curl tar openssl-tool >/dev/null

mkdir -p "${INSTALL_DIR}/data"
cd "${INSTALL_DIR}"

echo "[*] Stopping any existing addon instance..."
pkill -f "${INSTALL_DIR}/moviebox-stremio-addon" 2>/dev/null || true
if command -v tmux >/dev/null 2>&1; then
  tmux kill-session -t moviebox-addon 2>/dev/null || true
fi

echo "[*] Downloading latest Android aarch64 release from ${DOWNLOAD_URL}..."
curl -fSL "${DOWNLOAD_URL}" -o "${ASSET}"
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
  RUNNER="tmux session 'moviebox-addon' (attach: tmux attach -t moviebox-addon)"
else
  nohup "${INSTALL_DIR}/moviebox-stremio-addon" >> "${INSTALL_DIR}/addon.log" 2>&1 &
  RUNNER="nohup background process (PID $!)"
fi

LAN_IP="$(detect_lan_ip)"
echo ""
echo "============================================================"
echo " Running via ${RUNNER} (listening on ${BIND_ADDR}:7000)"
echo " This Phone URL    : http://127.0.0.1:7000/${SECRET_KEY}/manifest.json"
if [ -n "${LAN_IP}" ] && [ "${BIND_ADDR}" = "0.0.0.0" ]; then
  echo " Home Wi-Fi / LAN  : http://${LAN_IP}:7000/${SECRET_KEY}/manifest.json"
fi
echo " Health Check      : http://127.0.0.1:7000/${SECRET_KEY}/health"
echo " Logs              : tail -f ${INSTALL_DIR}/addon.log"
echo " Tip: Run 'tailscale funnel 7000' for HTTPS access on TVs."
echo "============================================================"
