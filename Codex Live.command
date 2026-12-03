#!/bin/bash
set -euo pipefail
PORT="${CODEX_LIVE_PORT:-18923}"
URL="http://127.0.0.1:${PORT}"
if curl -sSf --max-time 1 "${URL}/api/ping" >/dev/null 2>&1; then
  open "${URL}"
  exit 0
fi
exec /opt/homebrew/bin/python3 /Users/liang/Desktop/antigravity-codex-mcp/run_server.py --live --port "${PORT}" --open
