"""Pair this Linux machine with the Muse app over Bluetooth (BLE).

This is the command-line front end for ``musegadget.pair`` — the part of
pairing a gadget that the Neovim plugin cannot do, because Neovim has no
Bluetooth. Run it once on the machine the plugin runs on; after that the
plugin talks to Muse directly and needs no Python at all.

Requirements on the machine:

- Linux with Bluetooth (BlueZ) and a BLE adapter, D-Bus running.
- Python 3.11+ with ``cryptography`` and the system D-Bus bindings
  (``python3-dbus``, ``python3-gi``). ``tools/pair.sh`` builds a venv
  with ``--system-site-packages`` so those bindings are visible.
- An SDK token from https://gadgets.muse.ai — put it in
  ``~/.muse/sdk_token`` (mode 0600) or set ``MUSEGADGET_SDK_TOKEN``.
  The token is never printed.

Usage::

    tools/pair.sh                # first pairing
    tools/pair.sh --force        # pair again (replaces the pairing)

Or, with your own Python that has the dependencies::

    PYTHONPATH=app python3 -m musegadget.pair_cli

What happens: the tool opens Bluetooth setup for 10 minutes and prints
the BLE name to pick in the Muse app (developer mode, add a device).
On success it saves ``~/.muse/pairing.json`` (and ``identity.json`` if
this is the first identity on the machine). The plugin reads those
files; only one live instance of a gadget identity may ever be
connected, so do not copy them to another machine.
"""

from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path

DEFAULT_STATE_DIR = Path.home() / ".muse"
DEFAULT_TIMEOUT_S = 600


def _on_open(window) -> None:
    print()
    print("Bluetooth setup is open — pair from the Muse app now:")
    print(f"  1. On your phone, open the Muse app (developer mode) and add a device.")
    print(f"  2. Pick {window.ble_name!r} from the list of nearby devices.")
    print(f"  3. Follow the prompts in the app until it says the device is paired.")
    print()
    print(f"Setup stays open for {window.timeout_s // 60} minutes.")
    print("Press Ctrl-C to cancel.")
    print()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="pair-muse",
        description="Pair this Linux machine with the Muse app over Bluetooth.",
    )
    parser.add_argument(
        "--state-dir",
        default=str(DEFAULT_STATE_DIR),
        help="where identity/pairing/token live (default: %(default)s; "
        "overridden by $MUSEGADGET_STATE_DIR)",
    )
    parser.add_argument(
        "--force",
        action="store_true",
        help="pair again even if this machine is already paired",
    )
    parser.add_argument(
        "--timeout",
        type=int,
        default=DEFAULT_TIMEOUT_S,
        help="how long Bluetooth setup stays open, in seconds (default: %(default)s)",
    )
    args = parser.parse_args(argv)

    state_dir = Path(args.state_dir).expanduser()
    os.environ["MUSEGADGET_STATE_DIR"] = str(state_dir)
    state_dir.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(state_dir, 0o700)
    except OSError:
        pass

    from musegadget import config
    from musegadget.pair import PairOutcome, pair

    try:
        token = config.sdk_token()
    except ValueError as exc:
        print(f"SDK token problem: {exc}", file=sys.stderr)
        print("Copy a fresh token from https://gadgets.muse.ai into "
              f"{state_dir / 'sdk_token'} (mode 0600), or set $MUSEGADGET_SDK_TOKEN.",
              file=sys.stderr)
        return 2
    if not token:
        print("No SDK token found.", file=sys.stderr)
        print("Copy a token from https://gadgets.muse.ai into "
              f"{state_dir / 'sdk_token'} (mode 0600), or set $MUSEGADGET_SDK_TOKEN.",
              file=sys.stderr)
        return 2

    print(f"State dir: {state_dir}")
    try:
        result = pair(on_open=_on_open, force=args.force, timeout_s=args.timeout)
    except Exception as exc:  # e.g. no Bluetooth adapter, no D-Bus
        print(f"Pairing failed: {exc}", file=sys.stderr)
        print("Pairing needs Linux with Bluetooth (BlueZ) and D-Bus running.",
              file=sys.stderr)
        return 1

    if result.outcome is PairOutcome.PAIRED:
        print(f"Paired. Credentials saved in {state_dir} "
              f"(pairing.json, identity.json).")
        print("Restart the Neovim link (:MuseLinkStart) and open the panel (:MuseOpen).")
        return 0
    if result.outcome is PairOutcome.ALREADY_PAIRED:
        print(f"Already paired (pairing.json exists in {state_dir}).")
        print("Use --force to pair again.")
        return 0
    if result.outcome is PairOutcome.INVALID_SDK_TOKEN:
        print("SDK token problem: "
              f"{result.sdk_token_problem or 'the token was rejected'}",
              file=sys.stderr)
        print("Copy a fresh token from https://gadgets.muse.ai into "
              f"{state_dir / 'sdk_token'} (mode 0600), or set $MUSEGADGET_SDK_TOKEN.",
              file=sys.stderr)
        return 2
    # WINDOW_CLOSED
    print("Setup window closed without pairing. Run it again and pick the "
          "device in the Muse app before the window closes.", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
