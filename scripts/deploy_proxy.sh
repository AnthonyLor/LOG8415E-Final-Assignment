#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INV="$ROOT_DIR/scripts/inventory.json"
PROXY_SRC="$ROOT_DIR/proxy/proxy_server.py"

# Load .env if present
if [ -f "$ROOT_DIR/.env" ]; then
  set -a
  source "$ROOT_DIR/.env"
  set +a
fi

: "${SSH_KEY_PATH:?Set SSH_KEY_PATH in .env (path to your .pem)}"
: "${MYSQL_USER:?Set MYSQL_USER in .env}"
: "${MYSQL_PASSWORD:?Set MYSQL_PASSWORD in .env}"

MYSQL_DB="${MYSQL_DB:-sakila}"
PROXY_PORT="${PROXY_PORT:-9000}"
PROXY_STRATEGY="${PROXY_STRATEGY:-random}"  # direct | random | customized

# Pick python
PYTHON_BIN="python3"
if command -v python >/dev/null 2>&1; then
  PYTHON_BIN="python"
fi

if [ ! -f "$INV" ]; then
  echo "Missing $INV. Run boto_up.py first."
  exit 1
fi

if [ ! -f "$PROXY_SRC" ]; then
  echo "Missing $PROXY_SRC. Create proxy/proxy_server.py first."
  exit 1
fi

# Extract IPs (no jq)
read -r GK_PUBLIC_IP PROXY_IP MANAGER_IP W1_IP W2_IP < <("$PYTHON_BIN" - <<PY
import json
with open("$INV") as f:
    inv = json.load(f)

print(
    inv["nodes"]["gatekeeper"]["public_ip"],
    inv["nodes"]["proxy"]["private_ip"],
    inv["nodes"]["mysql_manager"]["private_ip"],
    inv["nodes"]["mysql_workers"][0]["private_ip"],
    inv["nodes"]["mysql_workers"][1]["private_ip"],
)
PY
)

echo "=============================================="
echo "Deploy HTTP Proxy"
echo "=============================================="
echo "Gatekeeper: $GK_PUBLIC_IP"
echo "Proxy:      $PROXY_IP"
echo "Manager:    $MANAGER_IP"
echo "Workers:    $W1_IP, $W2_IP"
echo "Strategy:   $PROXY_STRATEGY"
echo "Proxy port: $PROXY_PORT"
echo "=============================================="
echo

# SSH options
SSH_COMMON=(
  -i "$SSH_KEY_PATH"
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o ConnectTimeout=10
  -o ServerAliveInterval=10
  -o ServerAliveCountMax=3
)

if [ -z "${SSH_AUTH_SOCK:-}" ]; then
  echo "  SSH agent not running. Starting it..."
  eval "$(ssh-agent -s)"
  ssh-add "$SSH_KEY_PATH"
fi

GK="ubuntu@${GK_PUBLIC_IP}"

echo "[1/5] Installing dependencies on PROXY (mysql client, python, Flask)..."
ssh -A "${SSH_COMMON[@]}" "$GK" bash -s -- "$PROXY_IP" <<'REMOTE'
set -euo pipefail
PROXY_IP="$1"
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "ubuntu@$PROXY_IP" bash -s <<'EOS'
set -euo pipefail
echo "Updating package list..."
sudo apt-get update -y

echo "Installing mysql-client, python3, pip..."
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y python3 python3-pip mysql-client iputils-ping

echo "Installing Flask..."
sudo pip3 install flask

echo " Dependencies installed"
EOS
REMOTE

echo
echo "[2/5] Copying proxy server code to PROXY..."
# Copy via gatekeeper hop: scp local->gatekeeper, then gatekeeper->proxy
TMP_REMOTE="/tmp/proxy_server.py.$RANDOM"
scp "${SSH_COMMON[@]}" "$PROXY_SRC" "$GK:$TMP_REMOTE" >/dev/null

ssh -A "${SSH_COMMON[@]}" "$GK" bash -s -- "$PROXY_IP" "$TMP_REMOTE" <<'REMOTE'
set -euo pipefail
PROXY_IP="$1"
TMP_REMOTE="$2"
scp -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$TMP_REMOTE" "ubuntu@$PROXY_IP:/home/ubuntu/proxy_server.py"
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "ubuntu@$PROXY_IP" bash -s <<'EOS'
set -euo pipefail
sudo install -m 0755 /home/ubuntu/proxy_server.py /usr/local/bin/proxy_server.py
echo " Proxy code installed"
EOS
rm -f "$TMP_REMOTE"
REMOTE

echo
echo "[3/5] Creating .env file on PROXY..."
ssh -A "${SSH_COMMON[@]}" "$GK" bash -s -- \
  "$PROXY_IP" "$MANAGER_IP" "$W1_IP" "$W2_IP" \
  "$MYSQL_USER" "$MYSQL_PASSWORD" "$MYSQL_DB" \
  "$PROXY_PORT" "$PROXY_STRATEGY" <<'REMOTE'
set -euo pipefail

PROXY_IP="$1"
MANAGER_IP="$2"
W1_IP="$3"
W2_IP="$4"
MYSQL_USER="$5"
MYSQL_PASSWORD="$6"
MYSQL_DB="$7"
PROXY_PORT="$8"
PROXY_STRATEGY="$9"

ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "ubuntu@$PROXY_IP" bash -s -- \
  "$MANAGER_IP" "$W1_IP" "$W2_IP" "$MYSQL_USER" "$MYSQL_PASSWORD" "$MYSQL_DB" "$PROXY_PORT" "$PROXY_STRATEGY" <<'EOS'
set -euo pipefail

MANAGER_IP="$1"
W1_IP="$2"
W2_IP="$3"
MYSQL_USER="$4"
MYSQL_PASSWORD="$5"
MYSQL_DB="$6"
PROXY_PORT="$7"
PROXY_STRATEGY="$8"

# Create .env file
cat > /home/ubuntu/.env <<ENVFILE
MYSQL_MANAGER_IP=${MANAGER_IP}
MYSQL_WORKERS_IPS=${W1_IP},${W2_IP}
MYSQL_USER=${MYSQL_USER}
MYSQL_PASSWORD=${MYSQL_PASSWORD}
MYSQL_DB=${MYSQL_DB}
PROXY_PORT=${PROXY_PORT}
PROXY_STRATEGY=${PROXY_STRATEGY}
ENVFILE

chmod 600 /home/ubuntu/.env
echo " .env file created"
EOS
REMOTE

echo
echo "[4/5] Creating systemd service for HTTP Proxy..."
ssh -A "${SSH_COMMON[@]}" "$GK" bash -s -- "$PROXY_IP" <<'REMOTE'
set -euo pipefail
PROXY_IP="$1"

ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "ubuntu@$PROXY_IP" bash -s <<'EOS'
set -euo pipefail

sudo tee /etc/systemd/system/log8415e-proxy.service >/dev/null <<'UNIT'
[Unit]
Description=LOG8415E HTTP Proxy Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=/home/ubuntu
EnvironmentFile=/home/ubuntu/.env
ExecStart=/usr/bin/python3 /usr/local/bin/proxy_server.py
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
UNIT

sudo systemctl daemon-reload
sudo systemctl enable log8415e-proxy.service
sudo systemctl restart log8415e-proxy.service

sleep 2

echo "Proxy service status:"
sudo systemctl --no-pager --full status log8415e-proxy.service | head -n 20
EOS
REMOTE

echo
echo "[5/5] Testing HTTP Proxy..."
ssh -A "${SSH_COMMON[@]}" "$GK" bash -s -- "$PROXY_IP" "$PROXY_PORT" <<'REMOTE'
set -euo pipefail
PROXY_IP="$1"
PROXY_PORT="$2"

echo "Testing /health endpoint..."
curl -fsS "http://${PROXY_IP}:${PROXY_PORT}/health" && echo
echo " Health check passed"

echo
echo "Testing /query endpoint with simple SELECT..."
curl -fsS -X POST "http://${PROXY_IP}:${PROXY_PORT}/query" \
  -H "Content-Type: application/json" \
  --data '{"sql":"SELECT 1 AS test"}' && echo
echo " Query endpoint responding"
REMOTE

echo
echo "=============================================="
echo " HTTP Proxy deployed successfully!"
echo "=============================================="
echo "Proxy is running on: $PROXY_IP:$PROXY_PORT"
echo "Strategy: $PROXY_STRATEGY"
echo "Manager: $MANAGER_IP"
echo "Workers: $W1_IP, $W2_IP"
echo
echo "Note: Strategy can be changed by:"
echo "  1. SSH to proxy via gatekeeper"
echo "  2. Edit /home/ubuntu/.env"
echo "  3. Restart service: sudo systemctl restart log8415e-proxy.service"