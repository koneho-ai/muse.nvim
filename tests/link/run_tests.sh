#!/bin/sh
# Run the muse.link test suites (ws + api) against local stub servers.
# Usage: tests/link/run_tests.sh   (run from the repo root)
# Exits nonzero if any suite fails. Starts/stops its own servers and
# uses a fresh temp state dir with fake credentials only.
set -eu
cd "$(dirname "$0")/../.."

PY=.verify-venv/bin/python
NVIM=/opt/nvim/bin/nvim

echo "== ws tests =="
"$PY" tests/link/echo_server.py > /tmp/muse_ws_echo.port 2>/tmp/muse_ws_echo.err &
ECHO_PID=$!
"$PY" tests/link/echo_server.py --quiet > /tmp/muse_ws_quiet.port 2>/tmp/muse_ws_quiet.err &
QUIET_PID=$!
trap 'kill $ECHO_PID $QUIET_PID 2>/dev/null || true' EXIT
sleep 1
MUSE_WS_TEST_PORT=$(cat /tmp/muse_ws_echo.port) \
MUSE_WS_QUIET_PORT=$(cat /tmp/muse_ws_quiet.port) \
  "$NVIM" --headless -u NONE --noplugin \
    -c "luafile tests/link/test_ws.lua" -c "qa"
WS_RC=$?
kill $ECHO_PID $QUIET_PID 2>/dev/null || true
trap - EXIT

echo "== httpstream tests =="
"$NVIM" --headless -u NONE --noplugin \
  -c "luafile tests/link/test_httpstream.lua" -c "qa"
HTTP_RC=$?

echo "== executor tests =="
"$NVIM" --headless -u NONE --noplugin -c "set rtp+=." \
  -c "luafile tests/link/test_executor.lua" -c "qa"
EXEC_RC=$?

echo "== api tests =="
TMPDIR=$(mktemp -d)
REPORT="$TMPDIR/report.json"
"$PY" tests/link/stub_api.py --report "$REPORT" > /tmp/muse_api_stub.port 2>/tmp/muse_api_stub.err &
STUB_PID=$!
trap 'kill $STUB_PID 2>/dev/null || true; rm -rf "$TMPDIR"' EXIT
sleep 1
MUSE_API_TEST_DIR="$TMPDIR" \
MUSE_API_STUB_PORT=$(cat /tmp/muse_api_stub.port) \
MUSE_API_REPORT="$REPORT" \
  "$NVIM" --headless -u NONE --noplugin \
    -c "luafile tests/link/test_api.lua" -c "qa"
API_RC=$?
kill $STUB_PID 2>/dev/null || true
rm -rf "$TMPDIR"
trap - EXIT

if [ "$WS_RC" -ne 0 ] || [ "$HTTP_RC" -ne 0 ] || [ "$EXEC_RC" -ne 0 ] || [ "$API_RC" -ne 0 ]; then
  echo "run_tests: FAILED (ws=$WS_RC httpstream=$HTTP_RC executor=$EXEC_RC api=$API_RC)"
  exit 1
fi
echo "run_tests: all PASS"
