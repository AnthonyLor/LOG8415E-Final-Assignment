#!/usr/bin/env python3
"""
proxy_server.py — LOG8415E Proxy Pattern

- Listens on PROXY_PORT (default 9000)
- Receives ONE SQL query per request (newline-terminated or until socket EOF)
- Decides READ vs WRITE:
  - WRITE -> manager
  - READ  -> worker (depending on strategy)

Forwarding strategies (env PROXY_STRATEGY):
- direct     : send EVERYTHING to manager
- random     : READ -> random worker, WRITE -> manager
- customized : READ -> worker with lowest ping time, WRITE -> manager

Uses mysql CLI (no python mysql deps):
  mysql --protocol=TCP -h <host> -u <user> -p<pass> -D <db> -e "<query>"
"""

import os
import random
import socket
import subprocess
import threading
from typing import Optional, Tuple, List


def is_read_query(sql: str) -> bool:
    s = sql.strip().lower()
    if not s:
        return True
    return s.startswith(("select", "show", "describe", "desc", "explain"))


def run_mysql_query(host: str, user: str, password: str, db: str, sql: str) -> Tuple[int, str]:
    """
    Execute SQL via mysql CLI and return (exit_code, combined_output).
    """
    cmd = [
        "mysql",
        "--protocol=TCP",
        "-h", host,
        "-u", user,
        f"-p{password}",
        "-D", db,
        "-e", sql,
    ]
    p = subprocess.run(cmd, capture_output=True, text=True)
    out = (p.stdout or "") + (p.stderr or "")
    return p.returncode, out


def ping_ms(host: str) -> Optional[float]:
    """
    Returns average ping time in ms for 1 packet, or None if unreachable.
    Linux ping output typically includes: time=XX ms
    """
    try:
        p = subprocess.run(
            ["ping", "-c", "1", "-W", "1", host],
            capture_output=True,
            text=True,
            timeout=3,
        )
        if p.returncode != 0:
            return None
        txt = p.stdout
        idx = txt.find("time=")
        if idx == -1:
            return None
        rest = txt[idx + 5 :]
        val = rest.split()[0]
        return float(val)
    except Exception:
        return None


def pick_worker(strategy: str, workers: List[str]) -> str:
    if not workers:
        raise RuntimeError("No workers configured")

    if strategy == "random":
        return random.choice(workers)

    if strategy == "customized":
        best = None
        best_ms = None
        for w in workers:
            ms = ping_ms(w)
            if ms is None:
                continue
            if best_ms is None or ms < best_ms:
                best_ms = ms
                best = w
        return best if best is not None else random.choice(workers)
    
    # default fallback
    return random.choice(workers)


def handle_client(
    conn: socket.socket,
    addr,
    *,
    manager: str,
    workers: List[str],
    user: str,
    password: str,
    db: str,
    strategy: str,
) -> None:
    try:
        conn.settimeout(30)
        data = b""
        while True:
            chunk = conn.recv(4096)
            if not chunk:
                break
            data += chunk
            if b"\n" in chunk:
                break

        sql = data.decode("utf-8", errors="replace").strip()
        if not sql:
            conn.sendall(b"ERROR: empty query\n")
            return

        # Decide routing
        route_host = manager
        if strategy == "direct":
            route_host = manager
        else:
            if is_read_query(sql):
                route_host = pick_worker(strategy, workers)
            else:
                route_host = manager

        rc, out = run_mysql_query(route_host, user, password, db, sql)

        # Response format: status line + output
        header = f"ROUTED_TO={route_host} EXIT_CODE={rc}\n"
        conn.sendall(header.encode("utf-8"))
        conn.sendall(out.encode("utf-8", errors="replace"))
    except Exception as e:
        msg = f"ERROR: {type(e).__name__}: {e}\n"
        try:
            conn.sendall(msg.encode("utf-8"))
        except Exception:
            pass
    finally:
        try:
            conn.close()
        except Exception:
            pass


def main() -> None:
    listen_host = os.environ.get("PROXY_LISTEN_HOST", "0.0.0.0")
    listen_port = int(os.environ.get("PROXY_PORT", "9000"))

    manager = os.environ["MYSQL_MANAGER_IP"]
    workers_raw = os.environ.get("MYSQL_WORKERS_IPS", "")
    workers = [w.strip() for w in workers_raw.split(",") if w.strip()]

    user = os.environ.get("MYSQL_USER", "USER")
    password = os.environ.get("MYSQL_PASSWORD", "PASSWORD")
    db = os.environ.get("MYSQL_DB", "sakila")

    strategy = os.environ.get("PROXY_STRATEGY", "random").strip().lower()
    if strategy not in {"direct", "random", "customized"}:
        raise SystemExit("PROXY_STRATEGY must be one of: direct, random, customized")

    print("======================================")
    print("Proxy server starting")
    print(f"Listening: {listen_host}:{listen_port}")
    print(f"Strategy : {strategy}")
    print(f"Manager  : {manager}")
    print(f"Workers  : {workers}")
    print("======================================", flush=True)

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((listen_host, listen_port))
    srv.listen(128)

    while True:
        conn, addr = srv.accept()
        t = threading.Thread(
            target=handle_client,
            args=(conn, addr),
            kwargs=dict(
                manager=manager,
                workers=workers,
                user=user,
                password=password,
                db=db,
                strategy=strategy,
            ),
            daemon=True,
        )
        t.start()


if __name__ == "__main__":
    main()
