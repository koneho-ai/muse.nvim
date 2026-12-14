#!/bin/sh
# Run the muse.nvim bridge-mode tests against the stub bridge daemon.
# Usage: tests/bridge/run_bridge_tests.sh   (run from the repo root)
# Exits nonzero if any case fails. Starts/stops its own stub server on
# 127.0.0.1 with HTTPS_PROXY unset, so no tunnel proxy is involved.
set -eu
cd "$(dirname "$0")/../.."

NVIM=${NVIM:-nvim}
PY=${PY:-python3}

PORT=$("$PY" -c "import socket; s=socket.socket(); s.bind(('127.0.0.1', 0)); print(s.getsockname()[1]); s.close()")
TMPDIR=$(mktemp -d)
STATE="$TMPDIR/state.json"
trap 'kill $STUB_PID 2>/dev/null || true; rm -rf "$TMPDIR"' EXIT

"$PY" tests/bridge/stub_bridge.py --port "$PORT" --state "$STATE" > "$TMPDIR/stub.log" 2>&1 &
STUB_PID=$!

# Wait for /healthz (and confirm the stub reports bridge mode).
for _ in $(seq 1 50); do
  if curl -s "http://127.0.0.1:$PORT/healthz" | grep -q '"mode": "bridge"'; then
    break
  fi
  sleep 0.1
done
curl -s "http://127.0.0.1:$PORT/healthz" | grep -q '"mode": "bridge"' \
  || { echo "run_bridge_tests: stub bridge did not come up"; cat "$TMPDIR/stub.log"; exit 1; }
echo "stub bridge up on 127.0.0.1:$PORT"

env -u HTTPS_PROXY \
  MUSE_BRIDGE_URL="http://127.0.0.1:$PORT" \
  MUSE_BRIDGE_TEST_STATE="$STATE" \
  "$NVIM" --headless -u NONE --noplugin -i NONE \
    -c "luafile tests/bridge/test_bridge_mode.lua" -c "qa"
RC=$?

kill $STUB_PID 2>/dev/null || true
trap - EXIT
rm -rf "$TMPDIR"

if [ "$RC" -ne 0 ]; then
  echo "run_bridge_tests: FAILED"
  exit 1
fi
echo "run_bridge_tests: all PASS"
