#!/bin/bash

set -e
set -o pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS_DIR="$ROOT_DIR/scripts"

echo "Starting deployment from: $ROOT_DIR"
cd "$ROOT_DIR"

PYTHON_BIN="python"
if ! command -v "$PYTHON_BIN" &>/dev/null; then
  PYTHON_BIN="python3"
fi

echo "=============================="
echo "STEP 1: Launching EC2 instances with boto_up.py"
echo "=============================="

if [ ! -f ".env" ]; then
  echo "Missing .env file (must contain AWS_DEFAULT_REGION and KEY_NAME)"
  exit 1
fi

# Export env vars from .env (same behavior as your old assignment)
set -a
source ".env"
set +a

$PYTHON_BIN "$SCRIPTS_DIR/boto_up.py"

echo "=============================="
echo "Provisioning completed!"
echo "=============================="

GK_IP_FILE="$SCRIPTS_DIR/gatekeeper_ip.txt"
GATEKEEPER_PORT="${GATEKEEPER_PORT:-8080}"

if [ -f "$GK_IP_FILE" ]; then
  GK_IP="$(tr -d $'\r\n' < "$GK_IP_FILE")"
  echo ""
  echo "Gatekeeper public IP:"
  echo "  http://$GK_IP:$GATEKEEPER_PORT"
  echo ""
else
  echo "Gatekeeper IP file not found ($GK_IP_FILE)."
fi
