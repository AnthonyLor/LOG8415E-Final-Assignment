#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS_DIR="$ROOT_DIR/scripts"
INV="$SCRIPTS_DIR/inventory.json"

# Load .env if present
if [ -f "$ROOT_DIR/.env" ]; then
  set -a
  source "$ROOT_DIR/.env"
  set +a
fi

: "${brew install jq
:?Set SSH_KEY_PATH in .env (path to your .pem)}"

if [ ! -f "$INV" ]; then
  echo "Missing $INV. Run boto_up.py first."
  exit 1
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "jq is required. Install: brew install jq"
  exit 1
fi

# MySQL credentials (pick what you want; must match what you’ll use later)
MYSQL_USER="${MYSQL_USER:-USER}"
MYSQL_PASSWORD="${MYSQL_PASSWORD:-PASSWORD}"
MYSQL_DB="${MYSQL_DB:-sakila}"

GK_PUBLIC_IP="$(jq -r '.nodes.gatekeeper.public_ip' "$INV")"
MANAGER_IP="$(jq -r '.nodes.mysql_manager.private_ip' "$INV")"
WORKER1_IP="$(jq -r '.nodes.mysql_workers[0].private_ip' "$INV")"
WORKER2_IP="$(jq -r '.nodes.mysql_workers[1].private_ip' "$INV")"

echo "Gatekeeper (jump): $GK_PUBLIC_IP"
echo "Manager:           $MANAGER_IP"
echo "Worker1:           $WORKER1_IP"
echo "Worker2:           $WORKER2_IP"
echo
echo "MySQL credentials for sysbench:"
echo "  user=$MYSQL_USER  password=$MYSQL_PASSWORD  db=$MYSQL_DB"
echo

# We need agent forwarding so gatekeeper can SSH into private nodes without copying your key.
if [ -z "${SSH_AUTH_SOCK:-}" ]; then
  echo "SSH agent not running. Do:"
  echo "  eval \"\$(ssh-agent -s)\""
  echo "  ssh-add \"$SSH_KEY_PATH\""
  exit 1
fi

SSH_COMMON=(-i "$SSH_KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null)
GK="ubuntu@${GK_PUBLIC_IP}"

ssh -A "${SSH_COMMON[@]}" "$GK" bash -s -- "$MANAGER_IP" "$WORKER1_IP" "$WORKER2_IP" "$MYSQL_USER" "$MYSQL_PASSWORD" "$MYSQL_DB" <<'REMOTE'
set -euo pipefail

MANAGER_IP="$1"
WORKER1_IP="$2"
WORKER2_IP="$3"
MYSQL_USER="$4"
MYSQL_PASSWORD="$5"
MYSQL_DB="$6"

SSH_INNER=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null)

setup_node() {
  local host="$1"

  echo "=================================================="
  echo "Configuring MySQL + Sakila + Sysbench on $host"
  echo "=================================================="

  ssh "${SSH_INNER[@]}" "ubuntu@$host" bash -s -- "$MYSQL_USER" "$MYSQL_PASSWORD" "$MYSQL_DB" <<'EOS'
set -euo pipefail
MYSQL_USER="$1"
MYSQL_PASSWORD="$2"
MYSQL_DB="$3"

sudo apt-get update -y

# 1) Install MySQL standalone
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y mysql-server curl unzip

sudo systemctl enable mysql
sudo systemctl restart mysql

# Allow connections inside VPC
sudo sed -i 's/^\s*bind-address\s*=.*/bind-address = 0.0.0.0/' /etc/mysql/mysql.conf.d/mysqld.cnf
sudo systemctl restart mysql

# Create DB user/password for sysbench + later proxy use
sudo mysql -e "CREATE USER IF NOT EXISTS '${MYSQL_USER}'@'%' IDENTIFIED BY '${MYSQL_PASSWORD}';"
sudo mysql -e "GRANT ALL PRIVILEGES ON *.* TO '${MYSQL_USER}'@'%' WITH GRANT OPTION;"
sudo mysql -e "FLUSH PRIVILEGES;"

# 2) Install Sakila on THIS instance
# Download official sakila SQL from MySQL site
TMPDIR="$(mktemp -d)"
cd "$TMPDIR"

# MySQL provides a zip containing sakila-schema.sql and sakila-data.sql
# If this URL changes in future, replace with the latest "sakila-db.zip" link from MySQL docs.
curl -fsSL -o sakila-db.zip "https://downloads.mysql.com/docs/sakila-db.zip"
unzip -o sakila-db.zip

# Load schema + data (idempotent-ish: drop/create DB first)
sudo mysql -e "DROP DATABASE IF EXISTS ${MYSQL_DB}; CREATE DATABASE ${MYSQL_DB};"
sudo mysql "${MYSQL_DB}" < sakila-db/sakila-schema.sql
sudo mysql "${MYSQL_DB}" < sakila-db/sakila-data.sql

# Quick sanity check: show a table count
sudo mysql -N -e "SELECT COUNT(*) FROM ${MYSQL_DB}.actor;" | awk '{print "Sakila actor rows:", $1}'

# 3) Install sysbench and run prepare + run (read-only script per assignment)
sudo apt-get install -y sysbench

# Prepare
sudo sysbench /usr/share/sysbench/oltp_read_only.lua \
  --mysql-db="${MYSQL_DB}" \
  --mysql-user="${MYSQL_USER}" \
  --mysql-password="${MYSQL_PASSWORD}" \
  prepare

# Run
sudo sysbench /usr/share/sysbench/oltp_read_only.lua \
  --mysql-db="${MYSQL_DB}" \
  --mysql-user="${MYSQL_USER}" \
  --mysql-password="${MYSQL_PASSWORD}" \
  run

echo "✅ Completed on $(hostname)"
EOS
}

setup_node "$MANAGER_IP"
setup_node "$WORKER1_IP"
setup_node "$WORKER2_IP"

echo "✅ All 3 nodes configured (MySQL + Sakila + sysbench)."
REMOTE
