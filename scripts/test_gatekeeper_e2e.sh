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
: "${GATEKEEPER_TOKEN:?Set GATEKEEPER_TOKEN in .env}"

PYTHON_BIN="python3"
if command -v python >/dev/null 2>&1; then
  PYTHON_BIN="python"
fi

if [ ! -f "$INV" ]; then
  echo "Missing $INV. Run boto_up.py first."
  exit 1
fi

read -r GK_PUBLIC_IP GK_PORT MANAGER_IP W1_IP W2_IP < <("$PYTHON_BIN" - <<PY
import json
with open("$INV") as f:
    inv = json.load(f)
print(
    inv["nodes"]["gatekeeper"]["public_ip"],
    inv["ports"]["gatekeeper"],
    inv["nodes"]["mysql_manager"]["private_ip"],
    inv["nodes"]["mysql_workers"][0]["private_ip"],
    inv["nodes"]["mysql_workers"][1]["private_ip"],
)
PY
)

BASE_URL="http://${GK_PUBLIC_IP}:${GK_PORT}"

echo "=============================================="
echo "Gatekeeper E2E Test (client -> gatekeeper -> proxy -> mysql)"
echo "=============================================="
echo "Gatekeeper: ${BASE_URL}"
echo "Manager:    ${MANAGER_IP}"
echo "Worker1:    ${W1_IP}"
echo "Worker2:    ${W2_IP}"
echo "=============================================="
echo

# Ensure curl exists locally
if ! command -v curl >/dev/null 2>&1; then
  echo "curl is required locally."
  exit 1
fi

# Optional: show service status remotely (helps debugging)
SSH_COMMON=(-i "$SSH_KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null)
echo "[0] Quick health check..."
curl -fsS "${BASE_URL}/health" | sed 's/.*/ health: &/'
echo

# Helper to call gatekeeper
gk_query() {
  local sql="$1"

  # Build JSON safely using Python
  local payload
  payload=$("$PYTHON_BIN" -c "import json, sys; print(json.dumps({'sql': sys.argv[1]}))" "$sql")

  # Make request and capture both response and status
  local response
  local http_code
  
  response=$(curl -w "\nHTTP_STATUS:%{http_code}" -X POST "${BASE_URL}/query" \
    -H "Content-Type: application/json" \
    -H "X-Auth-Token: ${GATEKEEPER_TOKEN}" \
    --data "$payload" 2>&1)
  
  http_code=$(echo "$response" | grep "HTTP_STATUS:" | cut -d: -f2)
  local body=$(echo "$response" | grep -v "HTTP_STATUS:")
  
  # If error, show details
  if [ -n "$http_code" ] && [ "$http_code" -ge 400 ]; then
    echo " HTTP $http_code Error:" >&2
    echo "SQL: $sql" >&2
    echo "Response: $body" >&2
    return 1
  fi
  
  echo "$body"
}


echo "[1] READ test (should succeed and return actor count)..."
READ_OUT="$(gk_query "SELECT COUNT(*) AS actor_count FROM sakila.actor")"
echo "$READ_OUT" | head -n 20
echo " READ ok"
echo

echo "[2] WRITE test (insert a row; should succeed)..."
# Use a safe-ish actor_id: pick MAX+1 but cap at 65535 since actor.actor_id is SMALLINT in Sakila.
# NOTE: No semicolons - gatekeeper blocks them!
NEXT_ID_OUT="$(gk_query "SELECT LEAST(MAX(actor_id)+1,65535) AS next_id FROM sakila.actor")"
NEXT_ID=$(echo "$NEXT_ID_OUT" | grep -oE '[0-9]+' | tail -n 1 | tr -d '\r')
if [ -z "${NEXT_ID}" ]; then
  echo " Could not compute next actor_id"
  echo "Raw output: $NEXT_ID_OUT"
  exit 1
fi
echo "Next actor_id: ${NEXT_ID}"

INSERT_SQL="INSERT INTO sakila.actor(actor_id, first_name, last_name, last_update) VALUES (${NEXT_ID}, 'GK', 'TEST', NOW())"
echo "Executing: $INSERT_SQL"
gk_query "$INSERT_SQL" >/dev/null
echo " WRITE ok (inserted actor_id=${NEXT_ID})"
echo

echo "[3] Replication visibility (READ should see inserted row)..."
sleep 3
COUNT_OUT="$(gk_query "SELECT COUNT(*) FROM sakila.actor WHERE actor_id=${NEXT_ID}")"
echo "$COUNT_OUT" | tail -n 5
# Expect the result table to contain "1"
if echo "$COUNT_OUT" | grep -Eq '(^|[^0-9])1([^0-9]|$)'; then
  echo " Replication visible through gatekeeper (COUNT=1)"
else
  echo "  Could not confirm COUNT=1 via output parsing. Raw output above."
  exit 1
fi
echo

echo "[4] Auth test (missing token should be 401)..."
HTTP_CODE="$(curl -sS -o /dev/null -w "%{http_code}" -X POST "${BASE_URL}/query" \
  -H "Content-Type: application/json" \
  --data '{"sql":"SELECT 1"}' || true)"
if [ "${HTTP_CODE}" = "401" ]; then
  echo " Missing token correctly rejected (401)"
else
  echo " Expected 401 for missing token, got ${HTTP_CODE}"
  exit 1
fi
echo

echo "[5] SQL safety test (DROP should be blocked with 400)..."
HTTP_CODE="$(curl -sS -o /dev/null -w "%{http_code}" -X POST "${BASE_URL}/query" \
  -H "Content-Type: application/json" \
  -H "X-Auth-Token: ${GATEKEEPER_TOKEN}" \
  --data '{"sql":"DROP TABLE sakila.actor"}' || true)"
if [ "${HTTP_CODE}" = "400" ]; then
  echo " Dangerous SQL correctly rejected (400)"
else
  echo " Expected 400 for DROP, got ${HTTP_CODE}"
  exit 1
fi
echo

echo "=============================================="
echo " SUCCESS: Gatekeeper end-to-end tests passed"
echo "=============================================="