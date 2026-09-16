#!/usr/bin/env bash
# Runs the HermesGateway live-integration suite against a real `hermes serve`
# bound to a throwaway HERMES_HOME, then tears the server down.
#
#   apps/desktop-mac/scripts/live-gateway-test.sh
#
# Requires the repo's Python venv (see AGENTS.md) and a Swift toolchain on PATH.
set -euo pipefail

if [[ "$(uname -s)" == "Linux" ]]; then
  echo "warning: swift-corelibs-foundation URLSession has no WebSocket support on Linux;" >&2
  echo "         this suite only passes on macOS (see .github/workflows/swift-tests.yml)." >&2
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG="$(cd "$HERE/.." && pwd)"
ROOT="$(cd "$PKG/../.." && pwd)"

PYTHON="${PYTHON:-}"
if [[ -z "$PYTHON" ]]; then
  for candidate in "$ROOT/.venv/bin/python" "$ROOT/venv/bin/python"; do
    if [[ -x "$candidate" ]]; then PYTHON="$candidate"; break; fi
  done
fi
PYTHON="${PYTHON:-python3}"

WORK="$(mktemp -d)"
LOG="$WORK/serve.log"
TOKEN="$("$PYTHON" -c 'import secrets; print(secrets.token_urlsafe(24))')"

cleanup() {
  if [[ -n "${SERVE_PID:-}" ]] && kill -0 "$SERVE_PID" 2>/dev/null; then
    kill "$SERVE_PID" 2>/dev/null || true
    wait "$SERVE_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

export HERMES_HOME="$WORK/home"
mkdir -p "$HERMES_HOME"
HERMES_DASHBOARD_SESSION_TOKEN="$TOKEN" \
  "$PYTHON" -m hermes_cli.main serve --port 0 --skip-build --no-open >"$LOG" 2>&1 &
SERVE_PID=$!

PORT=""
for _ in $(seq 1 120); do
  if ! kill -0 "$SERVE_PID" 2>/dev/null; then
    echo "hermes serve exited early:" >&2
    cat "$LOG" >&2
    exit 1
  fi
  PORT="$(sed -n 's/^HERMES_BACKEND_READY port=\([0-9]*\).*/\1/p' "$LOG" | head -n1)"
  [[ -n "$PORT" ]] && break
  sleep 1
done
if [[ -z "$PORT" ]]; then
  echo "hermes serve did not report HERMES_BACKEND_READY within 120s:" >&2
  cat "$LOG" >&2
  exit 1
fi

export HERMES_GATEWAY_WS_URL="ws://127.0.0.1:${PORT}/api/ws?token=${TOKEN}"
cd "$PKG"
swift test --filter LiveGatewayIntegrationTests "$@"
