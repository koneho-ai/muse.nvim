#!/usr/bin/env python3
"""WebSocket echo server for the muse.nvim link tests.

Listens on 127.0.0.1 on an ephemeral port and prints the port on stdout.
Echoes every binary message back verbatim. In --quiet mode it accepts the
connection and sends nothing, so the client can measure its receive timeout.

Usage:
    echo_server.py [--quiet]

Only stdlib + websockets. Records nothing sensitive.
"""

import argparse
import asyncio
import sys

import websockets


async def echo_handler(websocket):
    async for message in websocket:
        # Echo binary frames verbatim; text frames are echoed too (the
        # client under test only sends binary, so this path is not exercised
        # by the tests, but keeping it makes the server honest).
        await websocket.send(message)


async def quiet_handler(websocket):
    # Accept and send nothing; just wait until the client goes away.
    try:
        async for _ in websocket:
            pass
    except websockets.exceptions.ConnectionClosed:
        pass


async def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--quiet", action="store_true",
                        help="accept connections but send nothing")
    args = parser.parse_args()

    handler = quiet_handler if args.quiet else echo_handler
    async with websockets.serve(handler, "127.0.0.1", 0) as server:
        port = server.sockets[0].getsockname()[1]
        print(port, flush=True)
        await asyncio.Future()  # run forever


if __name__ == "__main__":
    asyncio.run(main())
