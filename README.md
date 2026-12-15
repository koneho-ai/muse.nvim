# muse.nvim — talk to Muse from a side panel inside Neovim

A side panel in Neovim: Koneho's avatar on top, the chat in the middle,
a prompt at the bottom. You talk to Muse there, and Muse can see and
drive the editor — list, read and write buffers, open files, move the
cursor, run Ex commands, check diagnostics.

```
┌──────────────────────────┬────────────────────────────────────┐
│ hello from the fixture   │  Koneho · mock connected           │
│ second line              │   ▄▄  ▄▄   <- avatar, half-block   │
│ third line               │   ▄▄▄▄▄▄▄  pixel art, animated     │
│                          │  ───────────────────────────────  │
│                          │  You                               │
│                          │    list buffers                    │
│                          │  Koneho                            │
│                          │    Open buffers (1):               │
│                          │    * [1] fixture.txt — 3 lines     │
│                          │  ───────────────────────────────  │
│                          │  list buffers|  <- prompt, <CR>    │
└──────────────────────────┴────────────────────────────────────┘
```

## Status: mock by default, real link available

The panel and the editor loop work end-to-end in this VM with a mock
daemon, and the real Muse link is implemented alongside it in pure Lua
(`lua/muse/link/`): Noise XX handshake, encrypted transport, control
stream, chat + subscribe, and the `nvim.*` / `system.*` / `file.*` /
`device.health` commands Muse can invoke. By default `:MuseAsk` still
goes to the mock daemon; `:MuseLinkStart` connects to your real Muse
(see "Real Muse link" below) and `:MuseAsk` then sends over the link
instead. The plugin talks to a local daemon over HTTP (`POST /say`),
and the mock daemon answers with a small rule-based agent that drives
Neovim over msgpack-RPC.

What works now (tested headless + live in tmux, Neovim 0.13.0):

- `:MuseToggle` / `:MuseOpen` / `:MuseClose` — right-hand panel, three
  stacked windows: avatar (top), chat (middle), prompt (bottom, insert mode)
- Avatar: Jolly, Muse's default avatar, sampled from the gadget SDK's
  `esp32/avatar/jollybot.gif` (`tools/sprite/build_sprite_jolly.py` →
  `lua/muse/sprite.lua`, 56×59 art pixels, 23 colours, base36-encoded).
  Downscaled with `▄`/`▀` half-blocks and truecolour highlights to
  28×15 terminal cells. Seven animated states — idle, listening,
  thinking (purple dots appearing), speaking (mouth open/closed),
  happy (arms up, hearts), sleeping (Zzz), error (X eyes, flat mouth)
  — preview with `:MuseFace <state>`, or `:MuseFace` with no argument
  to list them. The old Koneho v2 sprite is kept as
  `lua/muse/sprite_koneho.lua`. Clip: `docs/clip.mp4` (recorded with
  `tools/record_clip.py`; it also cycles the states at the end).
  See `design/sprite-jolly-states.png` and
  `design/sprite-jolly-terminal-preview.png`.
- Chat: `You` / `Koneho` messages, streaming-safe (the last assistant
  message is replaced in place, not re-appended)
- Prompt: type, `<CR>` sends, `q` closes. Every prompt carries editor
  context: cwd, current file + cursor, open buffers, current file
  content (truncated to 4000 chars / 80 lines), diagnostics summary.
  Panel buffers (`muse://…`) are never counted as user buffers, and
  context always refers to the file you were editing, not the prompt.
- Editor commands (via the daemon, buffer-only unless you `:w`):
  `list_buffers`, `read_buffer`, `write_buffer` (replace/append),
  `open_file`, `get_cursor`, `set_cursor`, `exec`, `diagnostics`,
  `get_context` — see `POST /nvim/<command>` in `app/mock_muse.py`

## Install (on your machine)

Neovim 0.10+ (0.13.0 tested). The plugin is plain Lua, no dependencies. A 21-second clip of the panel in action is in `docs/clip.mp4` — list buffers, append to the buffer, then a tour of the avatar states.

> If the VM is ever replaced, `/opt/nvim` goes with it and plain `nvim` falls back to the distro 0.9.5. Reinstall 0.13.0 from the GitHub release tarball (`nvim-linux-x86_64.tar.gz` → `/opt/nvim`, symlink `/usr/local/bin/nvim`) and the plugin just works again. On an old Neovim the plugin now says so plainly instead of crashing — `muse.nvim needs Neovim 0.10+, found 0.9.5 — reinstall 0.13` — and loads nothing.

Install it as a regular plugin — no launcher script, plain `nvim` just works:

```sh
mkdir -p ~/.local/share/nvim/site/pack/muse/start
ln -s /path/to/muse.nvim ~/.local/share/nvim/site/pack/muse/start/muse.nvim
```

```vim
-- lazy.nvim
{ dir = "~/code/muse.nvim", config = function()
    require("muse").setup({ width = 48 })
end }
-- or: add the repo to 'runtimepath' and call require("muse").setup()
```

On startup (with a UI attached) the plugin connects the bridge in the
background, so the panel is live whenever you open it with `:MuseOpen`
or `:MuseToggle`. Headless runs never auto-connect. Opt out with
`setup({ auto_bridge = false })` and start it by hand with
`:MuseBridgeStart`.

Mock daemon (for now):

```sh
python3 -m venv .venv && .venv/bin/pip install pynvim
# inside Neovim:
:MuseMockStart    " starts app/mock_muse.py on :8322, attached to this nvim
:MuseToggle       " open the panel, type in the prompt, <CR> to send
```

Try: `list buffers`, `read the current buffer`,
`append hello to the current buffer`, `go to line 5`, `diagnostics`,
`open <path>`.

## Install on backpack (Alan's Fedora machine)

Validated end to end on backpack 2026-12-15 (Fedora 42, distro
Neovim 0.11.5 — new enough, `vim.uv` and `vim.system` both present, so
no 0.13.0 download needed): `:MuseOpen` shows the panel with the
bridge connected, one live message wrote a song into the open buffer
(buffer-only, never `:w`), and the reply arrived in the panel. The
bridge daemon runs there in tmux session `muse-bridge` on port 8323;
on the machine itself the plugin talks to it over plain
`http://127.0.0.1:8323` — no tunnel proxy involved. The plugin's
default is the tailnet address (`http://100.100.10.10:8323`, proxy
added for that host), which is wrong on backpack itself, so set:

```sh
# on backpack:
git clone https://github.com/koneho-ai/muse.nvim ~/code/muse.nvim
mkdir -p ~/.local/share/nvim/site/pack/muse/start
ln -s ~/code/muse.nvim ~/.local/share/nvim/site/pack/muse/start/muse.nvim
echo 'export MUSE_BRIDGE_URL=http://127.0.0.1:8323' >> ~/.bashrc
```

Launch (in a terminal on backpack — a tmux session keeps it alive):

```sh
tmux new-session -s muse-nvim 'nvim'
# inside nvim:
:MuseOpen
```

Then type in the prompt at the bottom and `<CR>` to send. Panel chats
go to the dedicated "Neovim panel" side chat, and Muse can write into
the open buffer (buffer-only unless you `:w`).

If the bridge daemon is ever down (`curl http://127.0.0.1:8323/healthz`
should return `{"ok": true, ...}`), restart it in its tmux session:

```sh
tmux new-session -d -s muse-bridge 'cd /home/alan/koneho/muse-bridge && MUSE_BRIDGE_STATE_DIR=/home/alan/koneho/musegadget-state /home/alan/koneho/muse-gadget-linux/.venv/bin/python muse_bridge.py >> /home/alan/koneho/muse-bridge/bridge.log 2>&1'
```

Do not build the repo-local libcurl (`.deps/`) on backpack — it is only
for the in-VM link client (`:MuseLinkStart`); bridge mode does not need
it. And do not run `:MuseLinkStart` on backpack: the bridge is the path.

## Real Muse link

No Python daemon: the plugin itself is the gadget. It speaks the same
Noise protocol as the Linux SDK client (`musegadget`), in pure Lua +
FFI, and registers as a `homehub` device — so the real Muse can drive
the editor with the same `nvim.*` commands the mock speaks, plus
`system.run`, `file.read` / `file.write` and `device.health`.

```vim
:MuseLinkStart   " connect: reads ~/.muse/pairing.json + identity.json
:MuseLinkStop    " disconnect
```

Credentials live in `~/.muse/` (`pairing.json`, `identity.json`,
`sdk_token`), exactly as the SDK lays them out; the plugin never prints
token values. Pairing itself still needs the Muse phone app over BLE —
that flow is Python-only (see below). Once paired, the link needs no
Python at all: it fetches VMs, rotates the device token (3 h), runs the
Noise handshake, registers, answers `link.invoke`, and streams chat
replies into the panel with the avatar following Muse's activity
(thinking → talking → idle).

What still needs Python: BLE re-pairing only. If the pairing is ever
removed (the Muse unpairs the device, or a token refresh is rejected
with 401), pair again with the SDK's `musegadget pair` and restart the
link. Voice replies (`stream_tts`) are implemented in the client but
not wired to any speaker — Neovim has no speaker; play audio on the
host with `mpv`/`afplay` when that lands.

Files: `lua/muse/link/` — `crypto.lua`, `noise.lua`, `proto.lua`,
`envelope.lua`, `framing.lua`, `transport.lua` (Noise + framing layers),
`ws.lua` (WebSocket over libcurl FFI — the system libcurl has no
WebSocket support, so it loads the repo-local build at
`.deps/curl/`, built by `tools/build-libcurl-ws.sh`), `api.lua`
(fetch_vms / token refresh / state files), `turn.lua` (one request
followed through the chat events), `executor.lua` (the commands),
`client.lua` (LinkSession), `service.lua` (reconnect/backoff loop).
Tests: `tests/link/test_turn.lua`, `tests/link/test_executor.lua`,
`tests/link/test_e2e_fakevm.lua` + `tests/link/fake_vm.py` (full
encrypted round-trip against a socket-based Python fake VM;
`tests/link/run_e2e.sh`).

## Bridge via backpack

The in-VM link above cannot reach the real Muse from a VM whose
egress proxy blocks `api.muse.ai` (this VM: the proxy answers 403 to
CONNECT, direct egress fails — the Python SDK fails identically, so it
is a network rule, not a code bug). The bridge runs the link where
the internet is open — backpack — and the plugin here talks to it over
the tailnet. Backpack cannot initiate connections into this VM, so all
traffic is VM-initiated.

Architecture:

```
Neovim (this VM) --HTTP via tailnet tunnel proxy--> bridge daemon (backpack :8323)
                                                      --Noise--> real Muse
```

The daemon (`bridge/muse_bridge.py`, Python, stdlib + `musegadget`)
runs the SDK `Service` with an executor that registers ONLY the 9
`nvim.*` commands — no `system.run`, `file.read`, `file.write`, or
`device.health`, so Muse gets no shell or filesystem on backpack.
When Muse invokes an `nvim.*` command, the daemon queues it and
blocks until the plugin returns a result. The plugin long-polls the
queue, executes through the same `executor.lua` dispatch (buffer-only
writes, shell blocked), and posts results back. `/say` sends a chat
message through the link and waits for the turn to settle (SDK
`MuseTurn`), returning the reply text plus the invokes completed
during the turn.

```vim
:MuseBridgeStart  " connect via backpack (plugin polls the invoke queue)
:MuseBridgeStop   " disconnect
```

Start the daemon on backpack first (tmux `muse-bridge`, credentials
already in `/home/alan/koneho/musegadget-state/`):

```sh
cd /home/alan/koneho/muse-bridge
MUSE_BRIDGE_STATE_DIR=/home/alan/koneho/musegadget-state \
  /home/alan/koneho/muse-gadget-linux/.venv/bin/python muse_bridge.py \
  >> /home/alan/koneho/muse-bridge/bridge.log 2>&1
```

Check it with `curl --proxy <tunnel proxy> http://100.100.10.10:8323/healthz`
(`{"mode": "bridge", "registered": true, "nvim_attached": true}` once
the plugin is polling). The tunnel proxy is `http://hatch-egress-proxy:3130`
— the :3130 tunnel proxy needs no credentials, only the host. The plugin
resolves it as `MUSE_TUNNEL_PROXY` override, else the host of `HTTPS_PROXY`,
else the `hatch-egress-proxy` fallback (the terminal shell carries no proxy
env vars at all, so the fallback is what makes the panel work there); any
userinfo is always stripped and the value is never logged.

`bridge_status()` means reachable, not just started: `off` / `connecting` /
`on` / `unreachable`. `:MuseBridgeStart` verifies `/healthz` from the shell
first (retrying briefly while the daemon starts up) and only then reports
`on`; if the daemon is down the status is `unreachable`, the panel says so,
and a failed send names the cause ("No route to the bridge daemon …")
instead of a bare "No daemon". The invoke poller marks the bridge down
after a few consecutive failed polls and recovers on its own when the
daemon comes back.

One live identity: never run the in-VM link (`:MuseLinkStart`) and
the bridge at the same time — each refuses to start while the other
runs, and only one instance of the gadget identity may ever be connected.
The VM copy of the credentials (`~/.muse/`) stays dormant while the
bridge runs.

Tests: `tests/bridge/` — stub-bridge unit suite
(`tests/bridge/run_bridge_tests.sh`) and the joint end-to-end
(`tests/bridge/run_e2e.sh`: plugin ↔ daemon ↔ fake VM, register +
invoke + chat + subscribe, all green).

### Side-chat routing

Panel chats go to a dedicated side chat, never the main chat. The
daemon reads the target chat id at startup from
`MUSE_BRIDGE_SESSION_ID` (wins) or `session.json` next to
`muse_bridge.py` (`{"session_id": "<chat id>"}` or a bare id); no
value means the main chat, as before. It passes the id to
`send_chat` and `subscribe_chat`, and the turn adopts the canonical
session id from the acknowledgement — never preset it on the turn,
or the reply events get filtered out when the two differ (seen live
in the web gadget's `VoiceBridge`). The subscription is scoped to
that chat: an unfiltered one streams the main chat and starves the
turn. `/healthz` reports `"side_chat": true` when one is configured.
To change the chat: edit `session.json` (or the env var) on backpack
and restart the `muse-bridge` tmux session.

## Files

- `lua/muse/init.lua` — setup, commands, sending prompts (`POST /say`)
- `lua/muse/panel.lua` — the three-window layout, chat rendering, avatar timer
- `lua/muse/avatar.lua` — sprite → half-block renderer
- `lua/muse/sprite.lua` — Koneho sprite, generated from
  `muse-gadget-web/web/pixels.js` (frames: base, breathe, blink, talk, think)
- `lua/muse/context.lua` — editor context snapshot (buffers, cursor, diagnostics)
- `lua/muse/link/` — the real Muse link (pure Lua + FFI): Noise
  handshake, encrypted transport, WebSocket, device API, turn tracking,
  command executor, session + reconnect service (see "Real Muse link")
- `plugin/muse.lua` — auto-load, no auto-open
- `app/mock_muse.py` — mock daemon: HTTP `/say` + `/nvim/<command>`, RPC via pynvim
- `app/musegadget/` — vendored Linux SDK client (reference for the
  link protocol; the plugin re-implements it in Lua)
- `tests/test_panel.py` — headless test: panel, avatar, context, mock
  daemon, write-buffer, full `:MuseAsk` round-trip
  (`python3 -m venv .venv && .venv/bin/pip install pynvim && .venv/bin/python tests/test_panel.py`)
- `tests/link/` — link-layer tests: crypto/noise/proto/transport/ws/api
  (`tests/link/run_tests.sh`), turn + executor unit tests, and the
  fake-VM end-to-end test (`tests/link/run_e2e.sh`)
- `bridge/muse_bridge.py` — backpack bridge daemon: SDK Service with an
  nvim-only executor + HTTP shim on :8323 (`/healthz`, `/say`,
  `/invoke-queue`, `/invoke-result`); see "Bridge via backpack"
- `tests/bridge/` — bridge tests: stub-bridge suite
  (`tests/bridge/run_bridge_tests.sh`) and the joint end-to-end
  (`tests/bridge/run_e2e.sh`)
