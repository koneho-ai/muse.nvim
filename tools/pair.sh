#!/bin/sh
# Pair this Linux machine with the Muse app over Bluetooth (BLE).
#
# Usage: tools/pair.sh [--force] [--timeout SECONDS]
#
# Builds a venv with --system-site-packages (so the BlueZ D-Bus
# bindings, python3-dbus / python3-gi, are visible) and runs the
# pairing CLI in app/musegadget/pair_cli.py. Needs Linux with
# Bluetooth and D-Bus, plus an SDK token from https://gadgets.muse.ai
# in ~/.muse/sdk_token or $MUSEGADGET_SDK_TOKEN (see the CLI's help).
# The venv lives in $MUSE_PAIR_VENV or ~/.local/share/muse-pair-venv.
set -eu

REPO="$(cd "$(dirname "$0")/.." && pwd)"
VENV="${MUSE_PAIR_VENV:-$HOME/.local/share/muse-pair-venv}"

if [ ! -x "$VENV/bin/python" ]; then
  python3 -m venv --system-site-packages "$VENV"
  "$VENV/bin/pip" install -q -r "$REPO/app/requirements.txt"
fi

PYTHONPATH="$REPO/app${PYTHONPATH:+:$PYTHONPATH}" exec "$VENV/bin/python" -m musegadget.pair_cli "$@"
