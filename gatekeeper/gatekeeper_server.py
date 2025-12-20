#!/usr/bin/env python3
"""
Gatekeeper server (public-facing)
- Auth via token in header
- Basic SQL safety checks (block common injection/destructive patterns)
- Forward validated SQL to Proxy (trusted host) over private network

Expected request:
POST /query
Headers:
  X-Auth-Token: <token>
Body (JSON):
  {"sql": "<your query>"}

Response:
- Returns Proxy response as-is (status, headers, body) with minimal wrapping.
"""

from __future__ import annotations

import os
import re
import sys
from typing import Any, Dict, Tuple

import requests
from flask import Flask, jsonify, request, Response

app = Flask(__name__)

# -----------------------------
# Config via env
# -----------------------------
GATEKEEPER_PORT = int(os.environ.get("GATEKEEPER_PORT", "8080"))
PROXY_HOST = os.environ.get("PROXY_HOST", "").strip()
PROXY_PORT = int(os.environ.get("PROXY_PORT", "9000"))
AUTH_TOKEN = os.environ.get("GATEKEEPER_TOKEN", "").strip()

PROXY_URL = f"http://{PROXY_HOST}:{PROXY_PORT}/query"


# -----------------------------
# SQL safety checks (heuristic)
# -----------------------------
# We keep this intentionally simple for the assignment:
# - Only allow single statement
# - Deny obvious destructive/admin/file functions
# - Deny comment tokens commonly used in injection
# - Allow only SELECT/INSERT/UPDATE/DELETE at the start
#

DENY_PATTERNS = [
    r"--",            # inline comment
    r"/\*",           # block comment start
    r"\*/",           # block comment end
    r";",             # multiple statements (we treat any semicolon as suspicious)
    r"\bDROP\b",
    r"\bTRUNCATE\b",
    r"\bALTER\b",
    r"\bCREATE\b",
    r"\bGRANT\b",
    r"\bREVOKE\b",
    r"\bSHUTDOWN\b",
    r"\bLOAD_FILE\b",
    r"\bINTO\s+OUTFILE\b",
    r"\bINTO\s+DUMPFILE\b",
    r"\bxp_cmdshell\b",
]

ALLOW_START = re.compile(r"^\s*(SELECT|INSERT|UPDATE|DELETE)\b", re.IGNORECASE)


def normalize_sql(sql: str) -> str:
    # normalize whitespace for easier scanning
    return re.sub(r"\s+", " ", sql).strip()


def is_sql_safe(sql: str) -> Tuple[bool, str]:
    s = normalize_sql(sql)

    if not s:
        return False, "Empty SQL."

    # Must start with allowed verbs
    if not ALLOW_START.match(s):
        return False, "Only SELECT/INSERT/UPDATE/DELETE are allowed."

    # Deny obvious patterns
    for pat in DENY_PATTERNS:
        if re.search(pat, s, flags=re.IGNORECASE):
            return False, f"Blocked by rule: {pat}"

    # Special case: DELETE without WHERE is often "delete all"
    if re.match(r"^\s*DELETE\b", s, flags=re.IGNORECASE) and re.search(r"\bWHERE\b", s, flags=re.IGNORECASE) is None:
        return False, "DELETE requires a WHERE clause."

    # Special case: UPDATE without WHERE (can nuke everything)
    if re.match(r"^\s*UPDATE\b", s, flags=re.IGNORECASE) and re.search(r"\bWHERE\b", s, flags=re.IGNORECASE) is None:
        return False, "UPDATE requires a WHERE clause."

    return True, "OK"


# -----------------------------
# Auth
# -----------------------------
def require_token() -> Tuple[bool, str]:
    if not AUTH_TOKEN:
        # If you forgot to set it, fail closed.
        return False, "Server is missing GATEKEEPER_TOKEN configuration."

    provided = request.headers.get("X-Auth-Token", "").strip()
    if not provided:
        return False, "Missing X-Auth-Token header."
    if provided != AUTH_TOKEN:
        return False, "Invalid token."
    return True, "OK"


# -----------------------------
# Routes
# -----------------------------
@app.get("/health")
def health() -> Dict[str, Any]:
    return {
        "status": "ok",
        "proxy": PROXY_URL if PROXY_HOST else "(missing PROXY_HOST)",
    }


@app.post("/query")
def query() -> Response:
    ok, msg = require_token()
    if not ok:
        return jsonify({"error": msg}), 401

    if not request.is_json:
        return jsonify({"error": "Expected JSON body like {'sql': '...'}"}), 400

    body = request.get_json(silent=True) or {}
    sql = str(body.get("sql", "")).strip()

    safe, why = is_sql_safe(sql)
    if not safe:
        return jsonify({"error": "Rejected query", "reason": why}), 400

    if not PROXY_HOST:
        return jsonify({"error": "Server missing PROXY_HOST env var"}), 500

    # Forward to proxy
    try:
        upstream = requests.post(
            PROXY_URL,
            json={"sql": sql},
            timeout=15,
        )
    except requests.RequestException as e:
        return jsonify({"error": "Could not reach proxy", "details": str(e)}), 502

    # Return proxy response (preserve body + status + some headers)
    # We preserve ROUTED_TO if your proxy returns it.
    resp = Response(upstream.content, status=upstream.status_code)
    for h in ["Content-Type", "ROUTED_TO"]:
        if h in upstream.headers:
            resp.headers[h] = upstream.headers[h]
    return resp


def main() -> None:
    if not PROXY_HOST:
        print("ERROR: PROXY_HOST is not set (needs proxy private IP).", file=sys.stderr)
    if not AUTH_TOKEN:
        print("ERROR: GATEKEEPER_TOKEN is not set (fail-closed).", file=sys.stderr)

    app.run(host="0.0.0.0", port=GATEKEEPER_PORT)


if __name__ == "__main__":
    main()
