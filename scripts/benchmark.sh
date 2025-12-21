#!/usr/bin/env bash
# benchmark_proxy.sh — Test all 3 proxy strategies with 1000 READ + 1000 WRITE requests each
#
# Tests:
# 1. Direct strategy (all to manager)
# 2. Random strategy (reads to random worker)
# 3. Customized strategy (reads to lowest-ping worker)
#
# For each strategy:
# - Sends 1000 READ requests
# - Sends 1000 WRITE requests
# - Records routing distribution
# - Measures response times
# - Generates report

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

read -r GK_PUBLIC_IP GK_PORT PROXY_IP MANAGER_IP W1_IP W2_IP < <("$PYTHON_BIN" - <<PY
import json
with open("$INV") as f:
    inv = json.load(f)
print(
    inv["nodes"]["gatekeeper"]["public_ip"],
    inv["ports"]["gatekeeper"],
    inv["nodes"]["proxy"]["private_ip"],
    inv["nodes"]["mysql_manager"]["private_ip"],
    inv["nodes"]["mysql_workers"][0]["private_ip"],
    inv["nodes"]["mysql_workers"][1]["private_ip"],
)
PY
)

BASE_URL="http://${GK_PUBLIC_IP}:${GK_PORT}"
NUM_READS=1000
NUM_WRITES=1000

echo "=============================================="
echo "Proxy Benchmark - All Strategies"
echo "=============================================="
echo "Gatekeeper: ${BASE_URL}"
echo "Proxy:      ${PROXY_IP}"
echo "Manager:    ${MANAGER_IP}"
echo "Worker1:    ${W1_IP}"
echo "Worker2:    ${W2_IP}"
echo ""
echo "Test parameters:"
echo "  READ requests:  ${NUM_READS}"
echo "  WRITE requests: ${NUM_WRITES}"
echo "=============================================="
echo

SSH_COMMON=(-i "$SSH_KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null)

# Create results directory
RESULTS_DIR="$SCRIPTS_DIR/benchmark_results"
mkdir -p "$RESULTS_DIR"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)

# Helper function to run benchmark for a specific strategy
run_benchmark() {
  local strategy="$1"
  local results_file="$RESULTS_DIR/${strategy}_${TIMESTAMP}.json"
  
  echo ""
  echo "=============================================="
  echo "Testing Strategy: $(echo "$strategy" | tr '[:lower:]' '[:upper:]')"
  echo "=============================================="
  
  # Change proxy strategy
  echo "[1/4] Switching proxy to ${strategy} strategy..."
  ssh -A "${SSH_COMMON[@]}" "ubuntu@${GK_PUBLIC_IP}" bash -s -- "$PROXY_IP" "$strategy" <<'REMOTE'
set -euo pipefail
PROXY_IP="$1"
STRATEGY="$2"

ssh -o StrictHostKeyChecking=no "ubuntu@$PROXY_IP" bash -s -- "$STRATEGY" <<'EOS'
set -euo pipefail
STRATEGY="$1"

# Create or update .env file with new strategy
if [ -f /home/ubuntu/.env ]; then
  # Update existing PROXY_STRATEGY line or add it
  if grep -q "^PROXY_STRATEGY=" /home/ubuntu/.env; then
    sudo sed -i "s/^PROXY_STRATEGY=.*/PROXY_STRATEGY=${STRATEGY}/" /home/ubuntu/.env
  else
    echo "PROXY_STRATEGY=${STRATEGY}" | sudo tee -a /home/ubuntu/.env >/dev/null
  fi
else
  # Create new .env file
  echo "PROXY_STRATEGY=${STRATEGY}" | sudo tee /home/ubuntu/.env >/dev/null
fi

# Restart service to pick up new env
sudo systemctl restart log8415e-proxy.service

# Wait for service to be ready
sleep 5

echo "Proxy switched to ${STRATEGY} strategy"
EOS
REMOTE
  
  echo " Proxy strategy changed to: ${strategy}"
  echo ""
  
  # Run the benchmark using Python
  echo "[2/4] Running ${NUM_READS} READ requests..."
  echo "[3/4] Running ${NUM_WRITES} WRITE requests..."
  
  "$PYTHON_BIN" - "$BASE_URL" "$GATEKEEPER_TOKEN" "$NUM_READS" "$NUM_WRITES" "$MANAGER_IP" "$W1_IP" "$W2_IP" "$strategy" "$results_file" <<'PYCODE'
import sys
import json
import time
import requests
from collections import Counter
from datetime import datetime

base_url = sys.argv[1]
token = sys.argv[2]
num_reads = int(sys.argv[3])
num_writes = int(sys.argv[4])
manager_ip = sys.argv[5]
worker1_ip = sys.argv[6]
worker2_ip = sys.argv[7]
strategy = sys.argv[8]
results_file = sys.argv[9]

headers = {
    "Content-Type": "application/json",
    "X-Auth-Token": token
}

def query(sql):
    """Execute query and return (routed_to, response_time_ms, success)"""
    start = time.time()
    try:
        resp = requests.post(
            f"{base_url}/query",
            headers=headers,
            json={"sql": sql},
            timeout=10
        )
        elapsed_ms = (time.time() - start) * 1000
        
        if resp.status_code == 200:
            data = resp.json()
            return data.get("routed_to"), elapsed_ms, True
        else:
            return None, elapsed_ms, False
    except Exception as e:
        elapsed_ms = (time.time() - start) * 1000
        return None, elapsed_ms, False

print(f"Starting benchmark: {strategy} strategy")
print(f"Target: {base_url}")
print()

# READ benchmark
print(f"Executing {num_reads} READ requests...")
read_routes = []
read_times = []
read_failures = 0

for i in range(num_reads):
    if (i + 1) % 100 == 0:
        print(f"  Progress: {i + 1}/{num_reads} reads completed")
    
    route, elapsed, success = query("SELECT COUNT(*) FROM sakila.actor")
    
    if success and route:
        read_routes.append(route)
        read_times.append(elapsed)
    else:
        read_failures += 1

print(f" Completed {num_reads} READ requests")
print()

# WRITE benchmark
print(f"Executing {num_writes} WRITE requests...")
write_routes = []
write_times = []
write_failures = 0

for i in range(num_writes):
    if (i + 1) % 100 == 0:
        print(f"  Progress: {i + 1}/{num_writes} writes completed")
    
    # Insert with unique timestamp to avoid conflicts
    sql = f"INSERT INTO sakila.actor(first_name, last_name, last_update) VALUES('BENCH', 'TEST_{int(time.time()*1000000)}', NOW())"
    route, elapsed, success = query(sql)
    
    if success and route:
        write_routes.append(route)
        write_times.append(elapsed)
    else:
        write_failures += 1

print(f" Completed {num_writes} WRITE requests")
print()

# Analyze results
read_distribution = Counter(read_routes)
write_distribution = Counter(write_routes)

results = {
    "strategy": strategy,
    "timestamp": datetime.now().isoformat(),
    "configuration": {
        "manager": manager_ip,
        "worker1": worker1_ip,
        "worker2": worker2_ip,
    },
    "reads": {
        "total": num_reads,
        "successful": len(read_routes),
        "failed": read_failures,
        "distribution": dict(read_distribution),
        "response_times_ms": {
            "min": min(read_times) if read_times else 0,
            "max": max(read_times) if read_times else 0,
            "avg": sum(read_times) / len(read_times) if read_times else 0,
        }
    },
    "writes": {
        "total": num_writes,
        "successful": len(write_routes),
        "failed": write_failures,
        "distribution": dict(write_distribution),
        "response_times_ms": {
            "min": min(write_times) if write_times else 0,
            "max": max(write_times) if write_times else 0,
            "avg": sum(write_times) / len(write_times) if read_times else 0,
        }
    }
}

# Save results
with open(results_file, 'w') as f:
    json.dump(results, f, indent=2)

print("=" * 50)
print(f"Results for {strategy.upper()} strategy:")
print("=" * 50)
print(f"\nREAD Requests:")
print(f"  Total:      {results['reads']['total']}")
print(f"  Successful: {results['reads']['successful']}")
print(f"  Failed:     {results['reads']['failed']}")
print(f"\n  Routing Distribution:")
for ip, count in read_distribution.items():
    node_name = "Manager" if ip == manager_ip else ("Worker1" if ip == worker1_ip else "Worker2")
    percentage = (count / len(read_routes) * 100) if read_routes else 0
    print(f"    {node_name} ({ip}): {count} ({percentage:.1f}%)")
print(f"\n  Response Times (ms):")
print(f"    Min: {results['reads']['response_times_ms']['min']:.2f}")
print(f"    Max: {results['reads']['response_times_ms']['max']:.2f}")
print(f"    Avg: {results['reads']['response_times_ms']['avg']:.2f}")

print(f"\nWRITE Requests:")
print(f"  Total:      {results['writes']['total']}")
print(f"  Successful: {results['writes']['successful']}")
print(f"  Failed:     {results['writes']['failed']}")
print(f"\n  Routing Distribution:")
for ip, count in write_distribution.items():
    node_name = "Manager" if ip == manager_ip else ("Worker1" if ip == worker1_ip else "Worker2")
    percentage = (count / len(write_routes) * 100) if write_routes else 0
    print(f"    {node_name} ({ip}): {count} ({percentage:.1f}%)")
print(f"\n  Response Times (ms):")
print(f"    Min: {results['writes']['response_times_ms']['min']:.2f}")
print(f"    Max: {results['writes']['response_times_ms']['max']:.2f}")
print(f"    Avg: {results['writes']['response_times_ms']['avg']:.2f}")
print()

print(f"Results saved to: {results_file}")
PYCODE

  echo ""
  echo "[4/4] Benchmark complete for ${strategy} strategy"
  echo "Results saved to: ${results_file}"
}

# Run benchmarks for all three strategies
run_benchmark "customized"
run_benchmark "direct"
run_benchmark "random"

# Generate summary report
echo ""
echo "=============================================="
echo "Generating Summary Report"
echo "=============================================="

SUMMARY_FILE="$RESULTS_DIR/summary_${TIMESTAMP}.txt"

"$PYTHON_BIN" - "$RESULTS_DIR" "$TIMESTAMP" "$SUMMARY_FILE" <<'PYCODE'
import sys
import json
from pathlib import Path

results_dir = Path(sys.argv[1])
timestamp = sys.argv[2]
summary_file = sys.argv[3]

# strategies = ["direct", "random", "customized"]
strategies = ["customized", "direct", "random"]
all_results = {}

# Load all results
for strategy in strategies:
    result_file = results_dir / f"{strategy}_{timestamp}.json"
    if result_file.exists():
        with open(result_file) as f:
            all_results[strategy] = json.load(f)

# Generate summary
with open(summary_file, 'w') as f:
    f.write("=" * 80 + "\n")
    f.write("PROXY BENCHMARK SUMMARY REPORT\n")
    f.write("=" * 80 + "\n\n")
    f.write(f"Timestamp: {timestamp}\n")
    f.write(f"Total Strategies Tested: {len(all_results)}\n\n")
    
    for strategy in strategies:
        if strategy not in all_results:
            continue
        
        result = all_results[strategy]
        
        f.write("-" * 80 + "\n")
        f.write(f"Strategy: {strategy.upper()}\n")
        f.write("-" * 80 + "\n\n")
        
        # READ summary
        f.write("READ Requests:\n")
        f.write(f"  Total:      {result['reads']['total']}\n")
        f.write(f"  Successful: {result['reads']['successful']}\n")
        f.write(f"  Failed:     {result['reads']['failed']}\n")
        f.write(f"  Success Rate: {result['reads']['successful']/result['reads']['total']*100:.2f}%\n\n")
        
        f.write("  Routing Distribution:\n")
        for ip, count in result['reads']['distribution'].items():
            pct = count / result['reads']['successful'] * 100
            f.write(f"    {ip}: {count} requests ({pct:.1f}%)\n")
        
        f.write(f"\n  Response Times (ms):\n")
        f.write(f"    Min: {result['reads']['response_times_ms']['min']:.2f}\n")
        f.write(f"    Max: {result['reads']['response_times_ms']['max']:.2f}\n")
        f.write(f"    Avg: {result['reads']['response_times_ms']['avg']:.2f}\n\n")
        
        # WRITE summary
        f.write("WRITE Requests:\n")
        f.write(f"  Total:      {result['writes']['total']}\n")
        f.write(f"  Successful: {result['writes']['successful']}\n")
        f.write(f"  Failed:     {result['writes']['failed']}\n")
        f.write(f"  Success Rate: {result['writes']['successful']/result['writes']['total']*100:.2f}%\n\n")
        
        f.write("  Routing Distribution:\n")
        for ip, count in result['writes']['distribution'].items():
            pct = count / result['writes']['successful'] * 100
            f.write(f"    {ip}: {count} requests ({pct:.1f}%)\n")
        
        f.write(f"\n  Response Times (ms):\n")
        f.write(f"    Min: {result['writes']['response_times_ms']['min']:.2f}\n")
        f.write(f"    Max: {result['writes']['response_times_ms']['max']:.2f}\n")
        f.write(f"    Avg: {result['writes']['response_times_ms']['avg']:.2f}\n\n")
    
    f.write("=" * 80 + "\n")
    f.write("END OF REPORT\n")
    f.write("=" * 80 + "\n")

print(f"Summary report generated: {summary_file}")
PYCODE

cat "$SUMMARY_FILE"

echo ""
echo "=============================================="
echo " Benchmark Complete!"
echo "=============================================="
echo ""
echo "Results saved to: $RESULTS_DIR/"
echo ""
echo "Files generated:"
echo "  - direct_${TIMESTAMP}.json"
echo "  - random_${TIMESTAMP}.json"
echo "  - customized_${TIMESTAMP}.json"
echo "  - summary_${TIMESTAMP}.txt"
echo ""