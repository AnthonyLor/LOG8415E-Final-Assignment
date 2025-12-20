#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INV="$ROOT_DIR/scripts/inventory.json"

# Load .env if present
if [ -f "$ROOT_DIR/.env" ]; then
  set -a
  source "$ROOT_DIR/.env"
  set +a
fi

: "${SSH_KEY_PATH:?Set SSH_KEY_PATH in .env (path to your .pem)}"
: "${GATEKEEPER_TOKEN:?Set GATEKEEPER_TOKEN in .env}"

PYTHON_BIN="python3"
if command -v python >/dev/null 2>&1; then
  PYTHON_BIN="python"
fi

if [ ! -f "$INV" ]; then
  echo "Missing $INV. Run boto_up.py first."
  exit 1
fi

read -r GK_PUBLIC_IP GK_PORT PROXY_IP PROXY_PORT < <("$PYTHON_BIN" - <<PY
import json
with open("$INV") as f:
    inv = json.load(f)
print(
    inv["nodes"]["gatekeeper"]["public_ip"],
    inv["ports"]["gatekeeper"],
    inv["nodes"]["proxy"]["private_ip"],
    inv["ports"]["proxy"],
)
PY
)

echo "=============================================="
echo "Deploy Gatekeeper"
echo "=============================================="
echo "Gatekeeper public: $GK_PUBLIC_IP"
echo "Proxy private:     $PROXY_IP:$PROXY_PORT"
echo "Gatekeeper port:   $GK_PORT"
echo "=============================================="

GK="ubuntu@${GK_PUBLIC_IP}"

# SSH options as an array (safe with spaces in SSH_KEY_PATH)
SSH_OPTS=(
  -i "$SSH_KEY_PATH"
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o ConnectTimeout=15
  -o ServerAliveInterval=10
  -o ServerAliveCountMax=3
)

# rsync needs a single string for -e, so we quote the key path safely.
RSYNC_RSH="ssh -i '$(printf "%s" "$SSH_KEY_PATH" | sed "s/'/'\\\\''/g")' -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15"

echo "[1/6] Uploading gatekeeper/ to Gatekeeper instance..."
if [ ! -d "$ROOT_DIR/gatekeeper" ]; then
  echo "Missing folder: $ROOT_DIR/gatekeeper"
  echo "Create it and put gatekeeper_server.py + requirements.txt inside."
  exit 1
fi
rsync -az --delete -e "$RSYNC_RSH" "$ROOT_DIR/gatekeeper/" "$GK:~/gatekeeper/"

echo "[2/6] Write /home/ubuntu/.env on Gatekeeper (token + proxy target)..."
# IMPORTANT: systemd loads EnvironmentFile=-/home/ubuntu/.env
ssh "${SSH_OPTS[@]}" "$GK" bash -s -- "$GATEKEEPER_TOKEN" "$PROXY_IP" "$PROXY_PORT" <<'REMOTE'
set -euo pipefail
TOKEN="$1"
PROXY_IP="$2"
PROXY_PORT="$3"

cat > /home/ubuntu/.env <<EOF
# Gatekeeper runtime config
GATEKEEPER_TOKEN=${TOKEN}
PROXY_HOST=${PROXY_IP}
PROXY_PORT=${PROXY_PORT}
EOF

chmod 600 /home/ubuntu/.env
chown ubuntu:ubuntu /home/ubuntu/.env

echo "✅ Wrote /home/ubuntu/.env (chmod 600)"
REMOTE

echo "[3/6] Verify files uploaded..."
ssh "${SSH_OPTS[@]}" "$GK" "set -e; ls -la ~/gatekeeper; echo '---'; find ~/gatekeeper -maxdepth 2 -type f -print"

echo "[4/6] Installing Python deps on Gatekeeper (venv)..."
ssh "${SSH_OPTS[@]}" "$GK" bash -s <<'REMOTE'
set -euo pipefail
cd ~/gatekeeper

sudo apt-get update -y
sudo apt-get install -y python3-venv python3-pip

python3 -m venv .venv
. .venv/bin/activate
pip install --upgrade pip

if [ -f requirements.txt ]; then
  pip install -r requirements.txt
else
  echo "No requirements.txt found"
  exit 1
fi

echo "Python: $(python --version)"
echo "Pip:    $(pip --version)"
REMOTE

echo "[5/6] Writing systemd service..."
ssh "${SSH_OPTS[@]}" "$GK" bash -s -- "$GK_PORT" <<'REMOTE'
set -euo pipefail
GK_PORT="$1"

# Basic sanity checks
test -f /home/ubuntu/gatekeeper/gatekeeper_server.py || {
  echo "ERROR: /home/ubuntu/gatekeeper/gatekeeper_server.py not found"
  exit 1
}
test -f /home/ubuntu/.env || {
  echo "ERROR: /home/ubuntu/.env not found"
  exit 1
}

sudo tee /etc/systemd/system/gatekeeper.service >/dev/null <<EOF
[Unit]
Description=Gatekeeper Server
After=network-online.target
Wants=network-online.target

[Service]
User=ubuntu
WorkingDirectory=/home/ubuntu/gatekeeper
Environment=GATEKEEPER_PORT=${GK_PORT}
EnvironmentFile=-/home/ubuntu/.env
ExecStart=/home/ubuntu/gatekeeper/.venv/bin/python /home/ubuntu/gatekeeper/gatekeeper_server.py
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable gatekeeper
sudo systemctl restart gatekeeper
REMOTE

echo "[6/6] Status + health checks..."
ssh "${SSH_OPTS[@]}" "$GK" "sudo systemctl --no-pager --full status gatekeeper | sed -n '1,28p' || true"

if ! ssh "${SSH_OPTS[@]}" "$GK" "systemctl is-active --quiet gatekeeper"; then
  echo
  echo "❌ gatekeeper.service is not running. Recent logs:"
  ssh "${SSH_OPTS[@]}" "$GK" "sudo journalctl -u gatekeeper -n 120 --no-pager || true"
  exit 1
fi

# Local check on the instance
ssh "${SSH_OPTS[@]}" "$GK" "curl -fsS http://127.0.0.1:${GK_PORT}/health && echo"

echo "Public check (from your laptop): http://${GK_PUBLIC_IP}:${GK_PORT}/health"
curl -fsS "http://${GK_PUBLIC_IP}:${GK_PORT}/health" >/dev/null 2>&1 && echo "✅ Public health check OK" || echo "⚠️ Public health check failed (may be SG/firewall). Local check passed."

echo "✅ Gatekeeper deployed."
