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

echo "Gatekeeper: $GK_PUBLIC_IP"
echo "Proxy:      $PROXY_IP"
echo "Manager:    $MANAGER_IP"
echo "Workers:    $W1_IP, $W2_IP"
echo "Strategy:   $PROXY_STRATEGY"
echo "Proxy port: $PROXY_PORT"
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
  echo "SSH agent not running. Do:"
  echo "  eval \"\$(ssh-agent -s)\""
  echo "  ssh-add \"$SSH_KEY_PATH\""
  exit 1
fi

GK="ubuntu@${GK_PUBLIC_IP}"

echo "==[1/3] Installing dependencies on PROXY (mysql client, python) =="
ssh -A "${SSH_COMMON[@]}" "$GK" bash -s -- "$PROXY_IP" <<'REMOTE'
set -euo pipefail
PROXY_IP="$1"
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "ubuntu@$PROXY_IP" bash -s <<'EOS'
set -euo pipefail
sudo apt-get update -y
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y python3 mysql-client iputils-ping
EOS
REMOTE

echo "==[2/3] Copying proxy server code to PROXY =="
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
EOS
rm -f "$TMP_REMOTE"
REMOTE

echo "==[3/3] Creating systemd service and starting Proxy =="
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

sudo tee /etc/systemd/system/log8415-proxy.service >/dev/null <<UNIT
[Unit]
Description=LOG8415E Proxy Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
Environment=MYSQL_MANAGER_IP=${MANAGER_IP}
Environment=MYSQL_WORKERS_IPS=${W1_IP},${W2_IP}
Environment=MYSQL_USER=${MYSQL_USER}
Environment=MYSQL_PASSWORD=${MYSQL_PASSWORD}
Environment=MYSQL_DB=${MYSQL_DB}
Environment=PROXY_PORT=${PROXY_PORT}
Environment=PROXY_STRATEGY=${PROXY_STRATEGY}
ExecStart=/usr/bin/python3 /usr/local/bin/proxy_server.py
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
UNIT

sudo systemctl daemon-reload
sudo systemctl enable log8415-proxy.service
sudo systemctl restart log8415-proxy.service

echo "Proxy service status:"
sudo systemctl --no-pager --full status log8415-proxy.service | head -n 30
EOS
REMOTE

echo
echo " Proxy deployed and running on private IP: $PROXY_IP:$PROXY_PORT"
echo "   Strategy: $PROXY_STRATEGY"
echo "   (Gatekeeper should be configured to forward validated queries to this proxy)"
