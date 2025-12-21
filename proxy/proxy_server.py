#!/usr/bin/env python3
"""
proxy_server.py — LOG8415E Proxy Pattern (HTTP version - OPTIMIZED)

- Listens on PROXY_PORT (default 9000)
- Receives HTTP POST /query with JSON: {"sql": "..."}
- Returns JSON: {"routed_to": "...", "exit_code": ..., "output": "..."}

Forwarding strategies (env PROXY_STRATEGY):
- direct     : send EVERYTHING to manager
- random     : READ -> random worker, WRITE -> manager
- customized : READ -> worker with lowest ping time (CACHED), WRITE -> manager
"""

import os
import random
import subprocess
import time
import threading
import socket
from typing import Optional, List
from flask import Flask, request, jsonify

app = Flask(__name__)

# Global config (set at startup)
MANAGER = ""
WORKERS = []
MYSQL_USER = ""
MYSQL_PASSWORD = ""
MYSQL_DB = ""
STRATEGY = ""

# Optimized ping caching for customized strategy
PING_CACHE = {}
PING_CACHE_LOCK = threading.Lock()
PING_CACHE_TTL = 5   # Refresh every 5 seconds (background refresher)
LAST_PING_TIME = 0


def is_read_query(sql: str) -> bool:
    s = sql.strip().lower()
    if not s:
        return True
    return s.startswith(("select", "show", "describe", "desc", "explain"))


def run_mysql_query(host: str, user: str, password: str, db: str, sql: str) -> tuple[int, str]:
    """Execute SQL via mysql CLI and return (exit_code, combined_output)."""
    cmd = [
        "mysql",
        "--protocol=TCP",
        "-h", host,
        "-u", user,
        f"-p{password}",
        "-D", db,
        "-e", sql,
    ]
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
    
    # Combine stdout and stderr, but filter out the password warning
    out = (p.stdout or "") + (p.stderr or "")
    # Remove the MySQL password warning line
    out = "\n".join(line for line in out.split("\n") 
                    if "Using a password on the command line interface can be insecure" not in line)
    
    return p.returncode, out


def ping_ms(host: str) -> Optional[float]:
    """Fast TCP-based probe to estimate latency to MySQL (port 3306) in ms.
    This is much faster and avoids shelling out to `ping`."""
    try:
        start = time.time()
        # short timeout; create_connection will raise on timeout/unreachable
        with socket.create_connection((host, 3306), timeout=0.25):
            pass
        return (time.time() - start) * 1000.0
    except Exception:
        return None


def ping_all_workers_parallel(workers: List[str]) -> dict[str, Optional[float]]:
    """Ping all workers in parallel to speed up the process."""
    results = {}
    threads = []
    
    def ping_worker(host):
        results[host] = ping_ms(host)
    
    # Start threads for parallel pinging
    for worker in workers:
        t = threading.Thread(target=ping_worker, args=(worker,))
        t.start()
        threads.append(t)
    
    # Wait for all pings to complete (max 1.5s each)
    for t in threads:
        t.join(timeout=0.5)
    
    return results


def refresh_ping_cache(workers: List[str]):
    """Refresh the ping cache using parallel pings."""
    global PING_CACHE, LAST_PING_TIME
    
    # Ping all workers in parallel
    results = ping_all_workers_parallel(workers)
    
    with PING_CACHE_LOCK:
        PING_CACHE = {w: ms for w, ms in results.items() if ms is not None}
        LAST_PING_TIME = time.time()
        # keep a snapshot for debugging
        # (avoid printing every refresh in production)
        # print(f"[ping] refreshed: {PING_CACHE}")


def pick_worker(strategy: str, workers: List[str]) -> str:
    global PING_CACHE, LAST_PING_TIME
    
    if not workers:
        raise RuntimeError("No workers configured")

    if strategy == "random":
        return random.choice(workers)

    if strategy == "customized":
        current_time = time.time()
        
        # Refresh cache if TTL expired or cache is empty
        with PING_CACHE_LOCK:
            needs_refresh = (current_time - LAST_PING_TIME > PING_CACHE_TTL) or not PING_CACHE
            cache_empty = not PING_CACHE

        if needs_refresh:
            if cache_empty:
                # first-time / empty cache: block once so we have values
                refresh_ping_cache(workers)
            else:
                # otherwise refresh in background to avoid blocking requests
                t = threading.Thread(target=refresh_ping_cache, args=(workers,), daemon=True)
                t.start()
        
        # Pick worker with lowest cached ping (fall back to random)
        with PING_CACHE_LOCK:
            if PING_CACHE:
                best = min(PING_CACHE, key=PING_CACHE.get)
                return best
            else:
                return random.choice(workers)
    
    return random.choice(workers)


@app.route("/health", methods=["GET"])
def health():
    with PING_CACHE_LOCK:
        cache_age = time.time() - LAST_PING_TIME if LAST_PING_TIME > 0 else None
    
    return jsonify({
        "status": "ok",
        "manager": MANAGER,
        "workers": WORKERS,
        "strategy": STRATEGY,
        "ping_cache_age_seconds": cache_age,
        "cached_pings": PING_CACHE if STRATEGY == "customized" else None
    })


@app.route("/query", methods=["POST"])
def query():
    try:
        data = request.get_json()
        if not data or "sql" not in data:
            return jsonify({"error": "Missing 'sql' field in JSON body"}), 400
        
        sql = data["sql"].strip()
        if not sql:
            return jsonify({"error": "Empty SQL query"}), 400

        # Decide routing
        route_host = MANAGER
        if STRATEGY == "direct":
            route_host = MANAGER
        else:
            if is_read_query(sql):
                route_host = pick_worker(STRATEGY, WORKERS)
            else:
                route_host = MANAGER

        # Execute query
        rc, out = run_mysql_query(route_host, MYSQL_USER, MYSQL_PASSWORD, MYSQL_DB, sql)

        return jsonify({
            "routed_to": route_host,
            "exit_code": rc,
            "output": out
        })

    except Exception as e:
        return jsonify({
            "error": f"{type(e).__name__}: {str(e)}"
        }), 500


def main():
    global MANAGER, WORKERS, MYSQL_USER, MYSQL_PASSWORD, MYSQL_DB, STRATEGY
    
    listen_host = os.environ.get("PROXY_LISTEN_HOST", "0.0.0.0")
    listen_port = int(os.environ.get("PROXY_PORT", "9000"))

    MANAGER = os.environ["MYSQL_MANAGER_IP"]
    workers_raw = os.environ.get("MYSQL_WORKERS_IPS", "")
    WORKERS = [w.strip() for w in workers_raw.split(",") if w.strip()]

    MYSQL_USER = os.environ.get("MYSQL_USER", "USER")
    MYSQL_PASSWORD = os.environ.get("MYSQL_PASSWORD", "PASSWORD")
    MYSQL_DB = os.environ.get("MYSQL_DB", "sakila")

    STRATEGY = os.environ.get("PROXY_STRATEGY", "random").strip().lower()
    if STRATEGY not in {"direct", "random", "customized"}:
        raise SystemExit("PROXY_STRATEGY must be one of: direct, random, customized")

    print("======================================")
    print("Proxy server starting (HTTP - OPTIMIZED)")
    print(f"Listening: {listen_host}:{listen_port}")
    print(f"Strategy : {STRATEGY}")
    print(f"Manager  : {MANAGER}")
    print(f"Workers  : {WORKERS}")
    print("======================================", flush=True)
    
    # Pre-warm cache for customized strategy
    if STRATEGY == "customized":
        print("Pre-warming ping cache for customized strategy...")
        refresh_ping_cache(WORKERS)
        print(f"Initial ping results: {PING_CACHE}")
        # Background refresher to avoid blocking requests on cache refresh
        def _background_refresher():
            while True:
                try:
                    time.sleep(PING_CACHE_TTL)
                    refresh_ping_cache(WORKERS)
                except Exception:
                    # keep thread alive on unexpected errors
                    time.sleep(PING_CACHE_TTL)

        t = threading.Thread(target=_background_refresher, daemon=True)
        t.start()
        print("Background ping refresher started", flush=True)
        print("======================================", flush=True)

    app.run(host=listen_host, port=listen_port, threaded=True)


if __name__ == "__main__":
    main()