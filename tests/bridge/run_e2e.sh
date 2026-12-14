#!/bin/sh
# Joint end-to-end: Neovim plugin (bridge mode, this VM) <-> bridge daemon
# (backpack) <-> Python fake VM (backpack). Run from the repo root.
# Exits 0 only if the fake VM report is all true AND the panel got
# "hello world". Uses only fake credentials; never touches the real pairing.
set -eu
cd "$(dirname "$0")/../.."

BACKPACK_DIR=/home/alan/koneho/muse-bridge
BACKPACK_VENV=/home/alan/koneho/muse-gadget-linux/.venv/bin/python
NVIM=/opt/nvim/bin/nvim
FW_PORT=2240
READY=/tmp/muse_bridge_e2e_ready
GO=/tmp/muse_bridge_e2e_go
RESULT=/tmp/muse_bridge_e2e_result.json
REPORT_BP=$BACKPACK_DIR/e2e_report.json

rm -f "$READY" "$GO" "$RESULT"

ssh_bp() {
  # One short SSH call via the forwarder (tunnel drops long calls).
  ssh -o ConnectTimeout=8 -o StrictHostKeyChecking=no -p $FW_PORT alan@127.0.0.1 "$1" < /dev/null
}

cleanup() {
  ssh_bp "tmux kill-session -t muse-bridge-e2e 2>/dev/null; tmux kill-session -t muse-fakevm-e2e 2>/dev/null; true" || true
  kill $FW_PID 2>/dev/null || true
}
trap cleanup EXIT

# --- forwarder to backpack ---
python3 ~/workspace/synology-smb/forwarder.py $FW_PORT 100.100.10.10 22 > /tmp/fw_e2e.log 2>&1 &
FW_PID=$!
sleep 2

# --- start the fake VM on backpack ---
ssh_bp "tmux kill-session -t muse-fakevm-e2e 2>/dev/null; tmux kill-session -t muse-bridge-e2e 2>/dev/null; tmux new-session -d -s muse-fakevm-e2e \"cd $BACKPACK_DIR && $BACKPACK_VENV fake_vm.py --report $REPORT_BP > fakevm_e2e.port 2> fakevm_e2e.err\""
sleep 2
FAKE_PORT=$(ssh_bp "cat $BACKPACK_DIR/fakevm_e2e.port" | tr -d ' \r\n')
echo "fake VM port: $FAKE_PORT"
case "$FAKE_PORT" in ''|*[!0-9]*) echo "fake VM did not print a port"; ssh_bp "cat $BACKPACK_DIR/fakevm_e2e.err"; exit 1;; esac

# --- start the plugin driver first, so its poller is waiting when the daemon registers ---
MUSE_BRIDGE_URL=http://100.100.10.10:8323 \
MUSE_BRIDGE_E2E_READY="$READY" MUSE_BRIDGE_E2E_GO="$GO" MUSE_BRIDGE_E2E_RESULT="$RESULT" \
  "$NVIM" --headless -n -i NONE --cmd "set rtp+=/home/hatch/workspace/muse-gadget-nvim" \
  -c "luafile tests/bridge/test_e2e.lua" > /tmp/muse_bridge_e2e_nvim.log 2>&1 &
NVIM_PID=$!

# wait for the driver to be polling
for _ in $(seq 1 30); do [ -f "$READY" ] && break; sleep 1; done
[ -f "$READY" ] || { echo "driver never became ready"; cat /tmp/muse_bridge_e2e_nvim.log; exit 1; }
echo "plugin polling"

# --- start the daemon in fake-VM mode ---
ssh_bp "tmux new-session -d -s muse-bridge-e2e \"cd $BACKPACK_DIR && MUSE_BRIDGE_FAKEVM_PORT=$FAKE_PORT MUSE_BRIDGE_STATE_DIR=$BACKPACK_DIR/fake-state $BACKPACK_VENV muse_bridge.py >> bridge-e2e.log 2>&1\""
echo "daemon started, waiting for registered..."

# wait for /healthz registered:true through the tunnel proxy (never print the proxy URL)
TUNNEL_PROXY="${HTTPS_PROXY%:*}:3130"
REGISTERED=""
for _ in $(seq 1 60); do
  REGISTERED=$(curl -s --proxy "$TUNNEL_PROXY" --max-time 5 http://100.100.10.10:8323/healthz 2>/dev/null || true)
  echo "$REGISTERED" | grep -q '"registered": true' && break
  sleep 1
done
echo "healthz: $REGISTERED"
echo "$REGISTERED" | grep -q '"registered": true' || { echo "daemon never registered"; ssh_bp "tail -n 30 $BACKPACK_DIR/bridge-e2e.log"; exit 1; }

# signal the driver to send the chat
touch "$GO"

# wait for the driver to finish (up to 150 s)
for _ in $(seq 1 150); do [ -f "$RESULT" ] && break; sleep 1; done
[ -f "$RESULT" ] || { echo "driver produced no result"; cat /tmp/muse_bridge_e2e_nvim.log; exit 1; }
wait $NVIM_PID || true
cat /tmp/muse_bridge_e2e_nvim.log
echo "result: $(cat $RESULT)"

# --- fake VM report ---
ssh_bp "cat $REPORT_BP" > /tmp/muse_bridge_e2e_report.json
echo "fake VM report: $(cat /tmp/muse_bridge_e2e_report.json)"
grep -q '"register_ok": true' /tmp/muse_bridge_e2e_report.json || { echo "register_ok false"; exit 1; }
grep -q '"invoke_ok": true' /tmp/muse_bridge_e2e_report.json || { echo "invoke_ok false"; exit 1; }
grep -q '"chat_ok": true' /tmp/muse_bridge_e2e_report.json || { echo "chat_ok false"; exit 1; }
grep -q '"subscribe_ok": true' /tmp/muse_bridge_e2e_report.json || { echo "subscribe_ok false"; exit 1; }
grep -q '"failures":0' "$RESULT" || { echo "driver reported failures"; exit 1; }
echo "run_e2e: all PASS"
