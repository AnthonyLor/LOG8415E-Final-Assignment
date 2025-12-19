#!/bin/bash

set -e
set -o pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS_DIR="$ROOT_DIR/scripts"

echo "Starting cleanup from: $ROOT_DIR"
cd "$ROOT_DIR"

PYTHON_BIN="python"
if ! command -v "$PYTHON_BIN" &>/dev/null; then
  PYTHON_BIN="python3"
fi

echo "=============================="
echo "STEP 1: Terminating EC2 instances with boto_down.py"
echo "=============================="

if [ ! -f ".env" ]; then
  echo "Missing .env file (must contain AWS_DEFAULT_REGION and KEY_NAME)"
  exit 1
fi

# Export env vars from .env (same behavior as your old assignment)
set -a
source ".env"
set +a

$PYTHON_BIN "$SCRIPTS_DIR/boto_down.py"

echo "=============================="
echo "STEP 2: Removing local temporary files"
echo "=============================="

rm -f "$SCRIPTS_DIR/gatekeeper_ip.txt" || true
rm -f "$SCRIPTS_DIR/inventory.json" || true

echo "=============================="
echo "Cleanup completed!"
echo "=============================="
