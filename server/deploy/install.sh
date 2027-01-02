#!/usr/bin/env bash
# CellBridge Self-Hosted Relay — One-Command Production Installer (Docker Compose)
set -euo pipefail

INSTALL_DIR="${CELLBRIDGE_INSTALL_DIR:-/opt/cellbridge}"
PUBLIC_IP="${CELLBRIDGE_PUBLIC_IP:-}"
PUBLIC_HOST="${CELLBRIDGE_PUBLIC_HOST:-}"
PUSH_RELAY_URL="${CELLBRIDGE_PUSH_RELAY_URL:-}"

echo "========================================================"
echo " CellBridge Self-Hosted Relay — Quick Installer         "
echo "========================================================"

if ! command -v docker >/dev/null 2>&1; then
  echo "[!] Docker is not installed. Install Docker first: https://docs.docker.com/engine/install/"
  exit 1
fi

if [ -z "$PUBLIC_IP" ]; then
  PUBLIC_IP="$(curl -4 -fsSL --max-time 5 https://api.ipify.org 2>/dev/null || curl -4 -fsSL --max-time 5 https://ifconfig.me 2>/dev/null || echo "127.0.0.1")"
fi

echo "[*] Target Directory : $INSTALL_DIR"
echo "[*] Detected Public IP: $PUBLIC_IP"
mkdir -p "$INSTALL_DIR"

cat > "$INSTALL_DIR/.env" <<EOF
CELLBRIDGE_PUBLIC_IP=${PUBLIC_IP}
CELLBRIDGE_PUBLIC_HOST=${PUBLIC_HOST}
CELLBRIDGE_PUSH_RELAY_URL=${PUSH_RELAY_URL}
# Node-local call diagnostics. Set 0 to stop collecting.
CELLBRIDGE_DIAGNOSTIC_DAYS=${CELLBRIDGE_DIAGNOSTIC_DAYS:-7}
# Empty prefers QUIC on UDP 3480 after WSS authentication. Set off for WSS only.
CELLBRIDGE_PEER_QUIC_LISTEN=${CELLBRIDGE_PEER_QUIC_LISTEN:-}
EOF
chmod 0600 "$INSTALL_DIR/.env"

cat > "$INSTALL_DIR/docker-compose.yml" <<'EOF'
services:
  cellbridge-server:
    image: ${CELLBRIDGE_IMAGE:-ghcr.io/cellbridge/cellbridge-server:latest}
    container_name: cellbridge-server
    restart: unless-stopped
    env_file:
      - .env
    environment:
      CELLBRIDGE_DATA_DIR: "/data"
      CELLBRIDGE_AUTO_INIT: "true"
      CELLBRIDGE_LISTEN: ":8443"
      CELLBRIDGE_TURN_LISTEN: "0.0.0.0:3478"
      CELLBRIDGE_RTC_UDP_LISTEN: "0.0.0.0:3479"
      CELLBRIDGE_TURN_MIN_PORT: "49152"
      CELLBRIDGE_TURN_MAX_PORT: "49252"
    ports:
      - "8443:8443/tcp"
      - "3478:3478/udp"
      - "3479:3479/udp"
      # Peers prefer QUIC after WSS authentication. Single nodes need no mapping.
      # Allow only the other node's IPv4 address before publishing on both hosts.
      # - "3480:3480/udp"
      - "49152-49252:49152-49252/udp"
    volumes:
      - cellbridge_data:/data

volumes:
  cellbridge_data:
EOF

echo "[*] Starting CellBridge container..."
(cd "$INSTALL_DIR" && docker compose up -d)

echo "[*] Waiting for CellBridge TLS 1.3 signaling engine to become ready..."
for _ in $(seq 1 15); do
  if docker exec cellbridge-server /usr/local/bin/cellbridge-server healthcheck >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

echo ""
echo "[+] Generating fresh 30-minute OTA Pairing Code & Terminal QR for iPhone (App Store) & Android Gateway:"
BANNER="$(docker exec cellbridge-server /usr/local/bin/cellbridge-server enroll --host "${PUBLIC_HOST:-$PUBLIC_IP}")"
echo "$BANNER"
echo "[i] Ensure firewall allows: 8443/tcp, 3478/udp, 3479/udp, and 49152-49252/udp."
