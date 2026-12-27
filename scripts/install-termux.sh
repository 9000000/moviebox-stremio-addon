#!/data/data/com.termux/files/usr/bin/bash
set -euo pipefail

main() {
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
BOOT_DIR="${HOME}/.termux/boot"
BOOT_SCRIPT="${BOOT_DIR}/moviebox-stremio-addon.sh"
START_SCRIPT="${INSTALL_DIR}/start.sh"
STOP_SCRIPT="${INSTALL_DIR}/stop.sh"
URL_FILE="${INSTALL_DIR}/current-url.txt"
TUNNEL_LOG="${INSTALL_DIR}/tunnel.log"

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
termux-wake-lock </dev/null >/dev/null 2>&1 || true

# Install only missing packages (skip slow pkg update unless install fails)
MISSING_PKGS=()
command -v curl >/dev/null 2>&1 || MISSING_PKGS+=(curl)
command -v tar >/dev/null 2>&1 || MISSING_PKGS+=(tar)
command -v openssl >/dev/null 2>&1 || MISSING_PKGS+=(openssl-tool)
command -v tmux >/dev/null 2>&1 || MISSING_PKGS+=(tmux)
if [ "${ENABLE_TUNNEL}" = "1" ] && ! command -v cloudflared >/dev/null 2>&1; then
  MISSING_PKGS+=(cloudflared)
fi

if [ "${#MISSING_PKGS[@]}" -gt 0 ]; then
  echo "[*] Installing missing packages: ${MISSING_PKGS[*]}..."
  export DEBIAN_FRONTEND=noninteractive
  if ! apt-get install -y -qq -o Dpkg::Options::="--force-confold" "${MISSING_PKGS[@]}" </dev/null >/dev/null 2>&1; then
    apt-get update -qq </dev/null >/dev/null 2>&1 || true
    apt-get install -y -qq -o Dpkg::Options::="--force-confold" "${MISSING_PKGS[@]}" </dev/null >/dev/null 2>&1 || true
  fi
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

echo "[*] Downloading latest Android aarch64 release..."
curl -fSL --connect-timeout 10 --retry 3 --retry-delay 2 "${DOWNLOAD_URL}" -o "${ASSET}"
curl -fSL --connect-timeout 10 --retry 3 --retry-delay 2 "https://github.com/${REPO}/releases/latest/download/SHA256SUMS.txt" -o "SHA256SUMS.txt"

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

# Create reusable background start & stop scripts with auto-restart watchdog
cat > "${START_SCRIPT}" <<EOF
#!/data/data/com.termux/files/usr/bin/bash
INSTALL_DIR="${INSTALL_DIR}"
TUNNEL_LOG="${TUNNEL_LOG}"
URL_FILE="${URL_FILE}"
ENABLE_TUNNEL="${ENABLE_TUNNEL}"

termux-wake-lock </dev/null >/dev/null 2>&1 || true
cd "\${INSTALL_DIR}" || exit 1

SECRET_KEY="\$(grep -E '^SECRET_KEY=' "\${INSTALL_DIR}/.env" | head -n1 | cut -d= -f2- | tr -d '\r"'\''')"

# Stop duplicates cleanly
pkill -f "\${INSTALL_DIR}/moviebox-stremio-addon" 2>/dev/null || true
pkill -f "cloudflared tunnel --no-autoupdate --url http://127.0.0.1:7000" 2>/dev/null || true
if command -v tmux >/dev/null 2>&1; then
  tmux kill-session -t moviebox-addon 2>/dev/null || true
  tmux kill-session -t moviebox-tunnel 2>/dev/null || true
  tmux new-session -d -s moviebox-addon "while true; do cd '\${INSTALL_DIR}' && ./moviebox-stremio-addon >> addon.log 2>&1; sleep 3; done"
else
  nohup bash -c "while true; do cd '\${INSTALL_DIR}' && ./moviebox-stremio-addon >> addon.log 2>&1; sleep 3; done" </dev/null >/dev/null 2>&1 &
fi

rm -f "\${TUNNEL_LOG}"
if [ "\${ENABLE_TUNNEL}" = "1" ] && command -v cloudflared >/dev/null 2>&1; then
  if command -v tmux >/dev/null 2>&1; then
    tmux new-session -d -s moviebox-tunnel "while true; do cloudflared tunnel --no-autoupdate --url http://127.0.0.1:7000 > '\${TUNNEL_LOG}' 2>&1; sleep 5; done"
  else
    nohup bash -c "while true; do cloudflared tunnel --no-autoupdate --url http://127.0.0.1:7000 > '\${TUNNEL_LOG}' 2>&1; sleep 5; done" </dev/null >/dev/null 2>&1 &
  fi
fi

# Save latest URL once tunnel is ready
(
  for _ in \$(seq 1 40); do
    if [ -f "\${TUNNEL_LOG}" ]; then
      URL="\$(grep -Eo 'https://[a-z0-9-]+\.trycloudflare\.com' "\${TUNNEL_LOG}" 2>/dev/null | head -n1 || true)"
      if [ -n "\${URL}" ]; then
        echo "\${URL}/\${SECRET_KEY}/manifest.json" > "\${URL_FILE}"
        break
      fi
    fi
    sleep 0.5
  done
) </dev/null >/dev/null 2>&1 &
EOF
chmod +x "${START_SCRIPT}"

cat > "${STOP_SCRIPT}" <<EOF
#!/data/data/com.termux/files/usr/bin/bash
INSTALL_DIR="${INSTALL_DIR}"
if command -v tmux >/dev/null 2>&1; then
  tmux kill-session -t moviebox-addon 2>/dev/null || true
  tmux kill-session -t moviebox-tunnel 2>/dev/null || true
fi
pkill -f "\${INSTALL_DIR}/moviebox-stremio-addon" 2>/dev/null || true
pkill -f "cloudflared tunnel --no-autoupdate --url http://127.0.0.1:7000" 2>/dev/null || true
echo "[OK] Stopped MovieBox Stremio Addon and tunnel."
EOF
chmod +x "${STOP_SCRIPT}"

# Automatically set up Termux:Boot script so it starts on every phone reboot
if [ "${NO_BOOT:-0}" != "1" ]; then
  mkdir -p "${BOOT_DIR}"
  cat > "${BOOT_SCRIPT}" <<EOF
#!/data/data/com.termux/files/usr/bin/bash
termux-wake-lock </dev/null >/dev/null 2>&1 || true
sleep 5
exec "${START_SCRIPT}"
EOF
  chmod +x "${BOOT_SCRIPT}"
  echo "[OK] Auto-start script saved for Termux:Boot at ${BOOT_SCRIPT}"
fi

# Add convenient shell helpers to ~/.bashrc (idempotent)
BASHRC="${HOME}/.bashrc"
if ! grep -q '# moviebox-stremio-addon helpers' "${BASHRC}" 2>/dev/null; then
  cat >> "${BASHRC}" <<EOF

# moviebox-stremio-addon helpers
alias mbstart='${START_SCRIPT}'
alias mbstop='${STOP_SCRIPT}'
alias mburl='cat ${URL_FILE} 2>/dev/null || grep -Eo "https://[a-z0-9-]+\.trycloudflare\.com" ${TUNNEL_LOG} 2>/dev/null | head -n1 | sed "s|\$|/${SECRET_KEY}/manifest.json|"'
alias mblog='tail -f ${INSTALL_DIR}/addon.log'
EOF
fi

echo "[*] Starting moviebox-stremio-addon & HTTPS tunnel in background..."
bash "${START_SCRIPT}" </dev/null

TUNNEL_URL=""
if [ "${ENABLE_TUNNEL}" = "1" ] && command -v cloudflared >/dev/null 2>&1; then
  echo "[*] Waiting for Cloudflare HTTPS Tunnel URL (~5s)..."
  TUNNEL_URL="$(wait_for_tunnel_url "${TUNNEL_LOG}" || true)"
  if [ -n "${TUNNEL_URL}" ]; then
    echo "${TUNNEL_URL}/${SECRET_KEY}/manifest.json" > "${URL_FILE}"
  fi
fi

LAN_IP="$(detect_lan_ip)"
echo ""
echo "============================================================"
if command -v tmux >/dev/null 2>&1; then
  echo " Running in tmux with auto-restart (listening on ${BIND_ADDR}:7000)"
else
  echo " Running in background with auto-restart (listening on ${BIND_ADDR}:7000)"
fi
if [ -n "${TUNNEL_URL}" ]; then
  echo ""
  echo " [BEST] Universal HTTPS URL (Stremio & Nuvio on Phone, TV, PC):"
  echo "   ${TUNNEL_URL}/${SECRET_KEY}/manifest.json"
  echo "   (Free Quick Tunnel URL resets on phone restart; run 'mburl' or re-run script)"
  echo ""
elif [ "${ENABLE_TUNNEL}" = "1" ]; then
  echo " [!] Tunnel URL not ready yet. Check: ${TUNNEL_LOG}"
fi
echo " This Phone URL (Stremio/Nuvio) : http://127.0.0.1:7000/${SECRET_KEY}/manifest.json"
if [ -n "${LAN_IP}" ] && [ "${BIND_ADDR}" = "0.0.0.0" ]; then
  echo " Home Wi-Fi LAN (Nuvio/HTTP)    : http://${LAN_IP}:7000/${SECRET_KEY}/manifest.json"
fi
echo " Health Check                   : http://127.0.0.1:7000/${SECRET_KEY}/health"
echo " Quick Commands                 : mbstart | mburl | mbstop | mblog"
echo " Termux:Boot                    : Ready! Install free 'Termux:Boot' from F-Droid & open it once"
echo "                                  so this starts automatically when your phone reboots."
echo " Stay Alive Tip                 : Android Settings -> Apps -> Termux -> Battery -> Unrestricted"
echo " Privacy                        : Keep your manifest URL private (it contains your SECRET_KEY)."
echo "============================================================"
}

main "$@"
