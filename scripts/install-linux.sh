#!/usr/bin/env bash
set -euo pipefail

REPO="${ADDON_REPO:-Boss17536/moviebox-stremio-addon}"
INSTALL_DIR="${ADDON_DIR:-$HOME/.local/share/moviebox-stremio-addon}"
BIND_ADDR="0.0.0.0"
if [ "${LOCAL_ONLY:-0}" = "1" ]; then
  BIND_ADDR="127.0.0.1"
fi
ASSET="moviebox-stremio-addon-linux-x86_64-musl.tar.gz"
DOWNLOAD_URL="https://github.com/${REPO}/releases/latest/download/${ASSET}"
SERVICE_NAME="moviebox-stremio-addon.service"
SERVICE_DIR="${HOME}/.config/systemd/user"

for cmd in curl tar; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "[!] Missing required tool: $cmd" >&2
    exit 1
  fi
done

detect_lan_ip() {
  local ip=""
  if command -v ip >/dev/null 2>&1; then
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}')"
  fi
  if [ -z "$ip" ] && command -v hostname >/dev/null 2>&1; then
    ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
  fi
  echo "$ip"
}

mkdir -p "${INSTALL_DIR}/data"
cd "${INSTALL_DIR}"

if command -v systemctl >/dev/null 2>&1 && systemctl --user is-active --quiet "${SERVICE_NAME}" 2>/dev/null; then
  echo "[*] Stopping running systemd user service..."
  systemctl --user stop "${SERVICE_NAME}"
fi

echo "[*] Downloading latest Linux x86_64 musl release from ${DOWNLOAD_URL}..."
curl -fSL "${DOWNLOAD_URL}" -o "${ASSET}"
tar -xzf "${ASSET}"
rm -f "${ASSET}"
chmod +x "${INSTALL_DIR}/moviebox-stremio-addon"

if [ -f "${INSTALL_DIR}/.env" ]; then
  echo "[*] Keeping existing ${INSTALL_DIR}/.env"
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

INSTALL_SERVICE="${INSTALL_SYSTEMD:-}"
if [ -z "${INSTALL_SERVICE}" ] && [ -t 0 ] && command -v systemctl >/dev/null 2>&1; then
  read -r -p "Install & enable systemd user service to run on boot? [Y/n] " reply
  case "${reply:-Y}" in
    [Yy]*) INSTALL_SERVICE="yes" ;;
    *)     INSTALL_SERVICE="no" ;;
  esac
fi

if [ "${INSTALL_SERVICE}" = "yes" ] && command -v systemctl >/dev/null 2>&1; then
  mkdir -p "${SERVICE_DIR}"
  cat > "${SERVICE_DIR}/${SERVICE_NAME}" <<EOF
[Unit]
Description=MovieBox Stremio Addon
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${INSTALL_DIR}
EnvironmentFile=${INSTALL_DIR}/.env
ExecStart=${INSTALL_DIR}/moviebox-stremio-addon
Restart=on-failure
RestartSec=3

[Install]
WantedBy=default.target
EOF
  systemctl --user daemon-reload
  systemctl --user enable --now "${SERVICE_NAME}"
  echo "[*] Enabled systemd user service: ${SERVICE_NAME}"
  echo "    (For headless VPS boot without login, run: sudo loginctl enable-linger \"$USER\")"
else
  echo "[*] Start manually with:"
  echo "    cd \"${INSTALL_DIR}\" && ./moviebox-stremio-addon"
fi

LAN_IP="$(detect_lan_ip)"
echo ""
echo "============================================================"
echo " This Machine URL   : http://127.0.0.1:7000/${SECRET_KEY}/manifest.json"
if [ -n "${LAN_IP}" ] && [ "${BIND_ADDR}" = "0.0.0.0" ]; then
  echo " Home Wi-Fi / LAN   : http://${LAN_IP}:7000/${SECRET_KEY}/manifest.json"
fi
echo " Health Check       : http://127.0.0.1:7000/${SECRET_KEY}/health"
echo " Tip: If UFW firewall is enabled, run: sudo ufw allow 7000/tcp"
echo " Re-run this script anytime to update to the latest release."
echo "============================================================"
