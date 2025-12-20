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

: "${SSH_KEY_PATH:?Set SSH_KEY_PATH in .env (path to your .pem)}"

# Pick python
PYTHON_BIN="python3"
if command -v python >/dev/null 2>&1; then
  PYTHON_BIN="python"
fi

if [ ! -f "$INV" ]; then
  echo "Missing $INV. Run boto_up.py first."
  exit 1
fi

# MySQL credentials
MYSQL_USER="${MYSQL_USER:-USER}"
MYSQL_PASSWORD="${MYSQL_PASSWORD:-PASSWORD}"
MYSQL_DB="${MYSQL_DB:-sakila}"

# Replication credentials (can also be put in .env)
REPL_USER="${REPL_USER:-repl}"
REPL_PASSWORD="${REPL_PASSWORD:-replpass}"

# ---------
# Extract IPs from inventory.json (NO jq)
# ---------
read -r GK_PUBLIC_IP MANAGER_IP WORKER1_IP WORKER2_IP < <("$PYTHON_BIN" - <<PY
import json
with open("$INV") as f:
    inv = json.load(f)

print(
    inv["nodes"]["gatekeeper"]["public_ip"],
    inv["nodes"]["mysql_manager"]["private_ip"],
    inv["nodes"]["mysql_workers"][0]["private_ip"],
    inv["nodes"]["mysql_workers"][1]["private_ip"],
)
PY
)

echo "Gatekeeper (jump): $GK_PUBLIC_IP"
echo "Manager:           $MANAGER_IP"
echo "Worker1:           $WORKER1_IP"
echo "Worker2:           $WORKER2_IP"
echo
echo "MySQL credentials:"
echo "  user=$MYSQL_USER  password=$MYSQL_PASSWORD  db=$MYSQL_DB"
echo "Replication user:"
echo "  user=$REPL_USER  password=$REPL_PASSWORD"
echo

# Agent forwarding so gatekeeper can SSH into private nodes.
if [ -z "${SSH_AUTH_SOCK:-}" ]; then
  echo "SSH agent not running. Do:"
  echo "  eval \"\$(ssh-agent -s)\""
  echo "  ssh-add \"$SSH_KEY_PATH\""
  exit 1
fi

SSH_COMMON=(-i "$SSH_KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null)
GK="ubuntu@${GK_PUBLIC_IP}"

ssh -A "${SSH_COMMON[@]}" "$GK" bash -s -- \
  "$MANAGER_IP" "$WORKER1_IP" "$WORKER2_IP" \
  "$MYSQL_USER" "$MYSQL_PASSWORD" "$MYSQL_DB" \
  "$REPL_USER" "$REPL_PASSWORD" <<'REMOTE'
set -euo pipefail

MANAGER_IP="$1"
WORKER1_IP="$2"
WORKER2_IP="$3"
MYSQL_USER="$4"
MYSQL_PASSWORD="$5"
MYSQL_DB="$6"
REPL_USER="$7"
REPL_PASSWORD="$8"

SSH_INNER=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null)

# -----------------------------
# Common: install MySQL, open bind, create app user
# -----------------------------
install_mysql_common() {
  local host="$1"
  echo "=================================================="
  echo "Installing/configuring MySQL on $host"
  echo "=================================================="

  ssh "${SSH_INNER[@]}" "ubuntu@$host" bash -s -- "$MYSQL_USER" "$MYSQL_PASSWORD" <<'EOS'
set -euo pipefail
MYSQL_USER="$1"
MYSQL_PASSWORD="$2"

sudo apt-get update -y
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y mysql-server curl unzip sysbench

sudo systemctl enable mysql
sudo systemctl restart mysql

# Allow connections inside VPC
sudo sed -i 's/^\s*bind-address\s*=.*/bind-address = 0.0.0.0/' /etc/mysql/mysql.conf.d/mysqld.cnf
sudo systemctl restart mysql

# Create DB user/password for proxy/app/sysbench access
sudo mysql -e "CREATE USER IF NOT EXISTS '${MYSQL_USER}'@'%' IDENTIFIED BY '${MYSQL_PASSWORD}';"
sudo mysql -e "GRANT ALL PRIVILEGES ON *.* TO '${MYSQL_USER}'@'%' WITH GRANT OPTION;"
sudo mysql -e "FLUSH PRIVILEGES;"

echo "✅ MySQL ready on $(hostname)"
EOS
}

# -----------------------------
# Manager: enable binlog + GTID + create repl user (mysql 8)
# Also set require_secure_transport=OFF to avoid "Authentication requires secure connection"
# (safe here because traffic stays inside your VPC; for production you'd use TLS instead)
# -----------------------------
configure_manager_replication() {
  local host="$1"

  echo "=================================================="
  echo "Configuring MANAGER replication settings on $host"
  echo "=================================================="

  ssh "${SSH_INNER[@]}" "ubuntu@$host" bash -s -- "$REPL_USER" "$REPL_PASSWORD" <<'EOS'
set -euo pipefail
REPL_USER="$1"
REPL_PASSWORD="$2"
CFG="/etc/mysql/mysql.conf.d/mysqld.cnf"

# Replication settings
sudo grep -qE '^\s*server-id\s*=' "$CFG" || echo "server-id = 1" | sudo tee -a "$CFG" >/dev/null
sudo grep -qE '^\s*log_bin\s*=' "$CFG"   || echo "log_bin = mysql-bin" | sudo tee -a "$CFG" >/dev/null
sudo grep -qE '^\s*binlog_format\s*=' "$CFG" || echo "binlog_format = ROW" | sudo tee -a "$CFG" >/dev/null

# GTID for AUTO_POSITION replication
sudo grep -qE '^\s*gtid_mode\s*=' "$CFG" || echo "gtid_mode = ON" | sudo tee -a "$CFG" >/dev/null
sudo grep -qE '^\s*enforce_gtid_consistency\s*=' "$CFG" || echo "enforce_gtid_consistency = ON" | sudo tee -a "$CFG" >/dev/null
sudo grep -qE '^\s*log_slave_updates\s*=' "$CFG" || echo "log_slave_updates = ON" | sudo tee -a "$CFG" >/dev/null

# Make it easier for replication over plain TCP inside VPC (otherwise caching_sha2_password may demand TLS)
sudo grep -qE '^\s*require_secure_transport\s*=' "$CFG" || echo "require_secure_transport = OFF" | sudo tee -a "$CFG" >/dev/null

sudo systemctl restart mysql

# Replication user:
# Use mysql_native_password to avoid caching_sha2_password TLS requirement on some setups.
sudo mysql -e "CREATE USER IF NOT EXISTS '${REPL_USER}'@'%' IDENTIFIED WITH mysql_native_password BY '${REPL_PASSWORD}';"
sudo mysql -e "ALTER USER '${REPL_USER}'@'%' IDENTIFIED WITH mysql_native_password BY '${REPL_PASSWORD}';"
sudo mysql -e "GRANT REPLICATION SLAVE ON *.* TO '${REPL_USER}'@'%';"
sudo mysql -e "FLUSH PRIVILEGES;"

# Show key variables
sudo mysql -e "SHOW VARIABLES LIKE 'log_bin'; SHOW VARIABLES LIKE 'server_id'; SHOW VARIABLES LIKE 'gtid_mode'; SHOW VARIABLES LIKE 'require_secure_transport';" || true
echo "✅ Manager replication config applied on $(hostname)"
EOS
}

# -----------------------------
# Workers: server-id + GTID + read-only
# -----------------------------
configure_worker_replication() {
  local host="$1"
  local sid="$2"

  echo "=================================================="
  echo "Configuring WORKER replication settings on $host (server-id=$sid)"
  echo "=================================================="

  ssh "${SSH_INNER[@]}" "ubuntu@$host" bash -s -- "$sid" <<'EOS'
set -euo pipefail
SID="$1"
CFG="/etc/mysql/mysql.conf.d/mysqld.cnf"

# server-id must be unique
if sudo grep -qE '^\s*server-id\s*=' "$CFG"; then
  sudo sed -i "s/^\s*server-id\s*=.*/server-id = ${SID}/" "$CFG"
else
  echo "server-id = ${SID}" | sudo tee -a "$CFG" >/dev/null
fi

# GTID settings for AUTO_POSITION
sudo grep -qE '^\s*gtid_mode\s*=' "$CFG" || echo "gtid_mode = ON" | sudo tee -a "$CFG" >/dev/null
sudo grep -qE '^\s*enforce_gtid_consistency\s*=' "$CFG" || echo "enforce_gtid_consistency = ON" | sudo tee -a "$CFG" >/dev/null
sudo grep -qE '^\s*log_slave_updates\s*=' "$CFG" || echo "log_slave_updates = ON" | sudo tee -a "$CFG" >/dev/null
sudo grep -qE '^\s*relay_log\s*=' "$CFG" || echo "relay_log = relay-bin" | sudo tee -a "$CFG" >/dev/null

# Replicas should be read-only
sudo grep -qE '^\s*read_only\s*=' "$CFG" || echo "read_only = ON" | sudo tee -a "$CFG" >/dev/null
sudo grep -qE '^\s*super_read_only\s*=' "$CFG" || echo "super_read_only = ON" | sudo tee -a "$CFG" >/dev/null

sudo systemctl restart mysql
echo "✅ Worker replication config applied on $(hostname)"
EOS

  echo "=================================================="
  echo "Starting replication on WORKER $host -> MANAGER $MANAGER_IP"
  echo "=================================================="

  ssh "${SSH_INNER[@]}" "ubuntu@$host" bash -s -- "$MANAGER_IP" "$REPL_USER" "$REPL_PASSWORD" <<'EOS'
set -euo pipefail
MANAGER_IP="$1"
REPL_USER="$2"
REPL_PASSWORD="$3"

sudo mysql -e "STOP REPLICA;" || true
sudo mysql -e "RESET REPLICA ALL;" || true

sudo mysql -e "CHANGE REPLICATION SOURCE TO
  SOURCE_HOST='${MANAGER_IP}',
  SOURCE_USER='${REPL_USER}',
  SOURCE_PASSWORD='${REPL_PASSWORD}',
  SOURCE_AUTO_POSITION=1;"

sudo mysql -e "START REPLICA;"

sudo mysql -e "SHOW REPLICA STATUS\G" | egrep -i 'Replica_IO_Running|Replica_SQL_Running|Last_IO_Error|Last_SQL_Error|Source_Host' || true
EOS
}

# -----------------------------
# Load Sakila on manager ONLY (replicates to workers)
# -----------------------------
load_sakila_on_manager() {
  local host="$1"
  echo "=================================================="
  echo "Loading Sakila on MANAGER $host (will replicate to workers)"
  echo "=================================================="

  ssh "${SSH_INNER[@]}" "ubuntu@$host" bash -s -- "$MYSQL_DB" <<'EOS'
set -euo pipefail
MYSQL_DB="$1"

TMPDIR="$(mktemp -d)"
cd "$TMPDIR"
curl -fsSL -o sakila-db.zip "https://downloads.mysql.com/docs/sakila-db.zip"
unzip -o sakila-db.zip

sudo mysql -e "DROP DATABASE IF EXISTS ${MYSQL_DB}; CREATE DATABASE ${MYSQL_DB};"
sudo mysql "${MYSQL_DB}" < sakila-db/sakila-schema.sql
sudo mysql "${MYSQL_DB}" < sakila-db/sakila-data.sql

sudo mysql -N -e "SELECT COUNT(*) FROM ${MYSQL_DB}.actor;" | awk '{print "Sakila actor rows on manager:", $1}'
EOS
}

verify_workers_have_sakila() {
  for host in "$WORKER1_IP" "$WORKER2_IP"; do
    echo "=================================================="
    echo "Verifying Sakila on WORKER $host"
    echo "=================================================="
    ssh "${SSH_INNER[@]}" "ubuntu@$host" bash -s -- "$MYSQL_DB" <<'EOS'
set -euo pipefail
MYSQL_DB="$1"
sudo mysql -N -e "SELECT COUNT(*) FROM ${MYSQL_DB}.actor;" | awk '{print "Sakila actor rows on worker:", $1}'
EOS
  done
}

# -----------------------------
# Sysbench: PREPARE only on manager (writes), RUN on all (reads)
# -----------------------------
sysbench_prepare_on_manager() {
  local host="$1"
  echo "=================================================="
  echo "Sysbench PREPARE on MANAGER $host (creates/fills sbtest1)"
  echo "=================================================="

  ssh "${SSH_INNER[@]}" "ubuntu@$host" bash -s -- "$MYSQL_USER" "$MYSQL_PASSWORD" "$MYSQL_DB" <<'EOS'
set -euo pipefail
MYSQL_USER="$1"
MYSQL_PASSWORD="$2"
MYSQL_DB="$3"

# Clean old table so re-runs are predictable
sudo mysql -e "DROP TABLE IF EXISTS ${MYSQL_DB}.sbtest1;" || true

sudo sysbench /usr/share/sysbench/oltp_read_only.lua \
  --mysql-db="${MYSQL_DB}" \
  --mysql-user="${MYSQL_USER}" \
  --mysql-password="${MYSQL_PASSWORD}" \
  prepare

echo "✅ Sysbench prepare completed on $(hostname)"
EOS
}

sysbench_run_readonly() {
  local host="$1"
  echo "=================================================="
  echo "Sysbench RUN (read-only) on $host"
  echo "=================================================="

  ssh "${SSH_INNER[@]}" "ubuntu@$host" bash -s -- "$MYSQL_USER" "$MYSQL_PASSWORD" "$MYSQL_DB" <<'EOS'
set -euo pipefail
MYSQL_USER="$1"
MYSQL_PASSWORD="$2"
MYSQL_DB="$3"

sudo sysbench /usr/share/sysbench/oltp_read_only.lua \
  --mysql-db="${MYSQL_DB}" \
  --mysql-user="${MYSQL_USER}" \
  --mysql-password="${MYSQL_PASSWORD}" \
  run

echo "✅ Sysbench run completed on $(hostname)"
EOS
}

# -----------------------------
# Run sequence
# -----------------------------
install_mysql_common "$MANAGER_IP"
install_mysql_common "$WORKER1_IP"
install_mysql_common "$WORKER2_IP"

configure_manager_replication "$MANAGER_IP"
configure_worker_replication "$WORKER1_IP" "2"
configure_worker_replication "$WORKER2_IP" "3"

# Load data after replication is up so it propagates
load_sakila_on_manager "$MANAGER_IP"
verify_workers_have_sakila

# Sysbench: prepare only on manager, then run on all
sysbench_prepare_on_manager "$MANAGER_IP"
sleep 2
sysbench_run_readonly "$MANAGER_IP"
sysbench_run_readonly "$WORKER1_IP"
sysbench_run_readonly "$WORKER2_IP"

echo "✅ All 3 nodes configured (MySQL + Sakila replicated + sysbench)."
REMOTE
