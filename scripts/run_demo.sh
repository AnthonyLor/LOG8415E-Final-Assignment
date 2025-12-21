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

# Export env vars from .env
set -a
source ".env"
set +a

$PYTHON_BIN "$SCRIPTS_DIR/boto_up.py"

echo "=============================="
echo "STEP 2: Waiting 60s for EC2s to initialize SSH access..."
echo "=============================="
sleep 60

echo "=============================="
echo "STEP 3: Installing MySQL + Sakila + Sysbench (manager + 2 workers)"
echo "=============================="

if [ ! -f "$SCRIPTS_DIR/setup_mysql_sakila_sysbench.sh" ]; then
  echo "Missing script: $SCRIPTS_DIR/setup_mysql_sakila_sysbench.sh"
  exit 1
fi

chmod +x "$SCRIPTS_DIR/setup_mysql_sakila_sysbench.sh"
"$SCRIPTS_DIR/setup_mysql_sakila_sysbench.sh"

echo "=============================="
echo "Provisioning + DB setup completed!"
echo "=============================="

echo "=============================="
echo "STEP 4: Deploy Proxy"
echo "=============================="
chmod +x scripts/deploy_proxy.sh
scripts/deploy_proxy.sh

echo "=============================="
echo "STEP 5: Deploy Gatekeeper"
echo "=============================="
chmod +x "$SCRIPTS_DIR/deploy_gatekeeper.sh"
"$SCRIPTS_DIR/deploy_gatekeeper.sh"

echo "=============================="
echo "STEP 6: Lockdown Proxy"
echo "=============================="
chmod +x "$SCRIPTS_DIR/lockdown_proxy.sh"
"$SCRIPTS_DIR/lockdown_proxy.sh"

echo "=============================="
echo "STEP 7: Test Gatekeeper end-to-end"
echo "=============================="
chmod +x "$SCRIPTS_DIR/test_gatekeeper_e2e.sh"
"$SCRIPTS_DIR/test_gatekeeper_e2e.sh"

echo "=============================="
echo "DEPLOYMENT COMPLETED SUCCESSFULLY!"
echo "=============================="

echo "=============================="
echo "STEP 8: Benchmark"
echo "=============================="
chmod +x "$SCRIPTS_DIR/benchmark.sh"
"$SCRIPTS_DIR/benchmark.sh"

