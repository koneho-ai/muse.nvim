#!/bin/sh
# End-to-end link test: Lua LinkSession against the Python fake VM.
# Usage: tests/link/run_e2e.sh   (run from the repo root)
# Exits nonzero if the test fails. Starts/stops its own fake VM and uses
# only fake credentials (fake-vm / fake-token).
set -eu
cd "$(dirname "$0")/../.."

PY=.verify-venv/bin/python
NVIM=/opt/nvim/bin/nvim
SDK_SRC="$HOME/workspace/gadgets/muse-gadget-sdk/linux/src"

TMPDIR=$(mktemp -d)
REPORT="$TMPDIR/report.json"
echo '{"register_ok":false,"invoke_ok":false,"chat_ok":false,"subscribe_ok":false}' > "$REPORT"
# Side-chat session id, asserted by the fake VM on both chat endpoints and
# passed by the client to send_chat/subscribe_chat (see below).
FAKEVM_SESSION_ID=test-side-chat-e2e \
PYTHONPATH="$SDK_SRC" "$PY" tests/link/fake_vm.py --report "$REPORT" > /tmp/muse_fakevm.port 2>/tmp/muse_fakevm.err &
VM_PID=$!
trap 'kill $VM_PID 2>/dev/null || true; rm -rf "$TMPDIR"' EXIT
sleep 1
if ! kill -0 $VM_PID 2>/dev/null; then
  echo "fake VM failed to start:"
  cat /tmp/muse_fakevm.err
  exit 1
fi

echo "== e2e fake VM =="
# Side-chat session id: the client must pass it to send_chat and
# subscribe_chat, and the fake VM asserts it on both endpoints.
FAKEVM_SESSION_ID=test-side-chat-e2e \
MUSE_FAKEVM_SESSION_ID=test-side-chat-e2e \
MUSE_FAKEVM_PORT=$(cat /tmp/muse_fakevm.port) \
MUSE_FAKEVM_REPORT="$REPORT" \
  timeout 60 "$NVIM" --headless -u NONE --noplugin \
    -c "luafile tests/link/test_e2e_fakevm.lua" -c "qa"
RC=$?
kill $VM_PID 2>/dev/null || true
rm -rf "$TMPDIR"
trap - EXIT

if [ "$RC" -ne 0 ]; then
  echo "run_e2e: FAILED (rc=$RC)"
  exit 1
fi
echo "run_e2e: all PASS"
