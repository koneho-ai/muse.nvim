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

## Status: real link by default, mock offline fallback

The panel and the editor loop work end-to-end, and the real Muse link
is the default path in pure Lua (`lua/muse/link/`): Noise XX
handshake, encrypted transport, control stream, chat + subscribe, and
the `nvim.*` / `system.*` / `file.*` / `device.health` commands Muse
can invoke. On startup (with a UI attached) the plugin connects the
link in the background, so `:MuseAsk` sends to your real Muse; the
offline mock daemon (`:MuseMockStart`, `:MuseAsk` then goes to the
mock) is the fallback when there is no link — for example in this VM,
whose egress proxy blocks `api.muse.ai` / `hatch.metaaivm.com`, so the
VM terminal panel is mock-only and real chat happens on backpack (see
"Install on backpack"). The mock daemon answers with a small
rule-based agent that drives Neovim over msgpack-RPC.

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
- Prompt: type, `<CR>` sends, `q` closes. Prompts send only your words —
  no editor context is attached to the message. When Muse needs to know
  about the editor (current file, buffers, diagnostics), it asks for it
  through the editor commands below, so the chat stays clean.
  `:MuseContext` shows the context snapshot on demand. Panel buffers
  (`muse://…`) are never counted as user buffers, and context always
  refers to the file you were editing, not the prompt.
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

On startup (with a UI attached) the plugin connects the link in the
background, so the panel is live whenever you open it with `:MuseOpen`
or `:MuseToggle`. Headless runs never auto-connect. Opt out with
`setup({ auto_link = false })` and start it by hand with
`:MuseLinkStart`. With no credentials in `~/.muse/` it says so in one
line instead of connecting; with no network to `api.muse.ai` it fails
gracefully and the mock (`:MuseMockStart`) still works.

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

Validated end to end on backpack 2026-12-15 (Fedora 42): plain `nvim`
opens the panel with the link connected, one live message wrote a song
into the open buffer (buffer-only, never `:w`), and the reply arrived
in the panel and in the "Neovim panel" side chat. No bridge daemon —
the plugin talks to Muse directly over the pure-Lua link client.

```sh
# on backpack:
# Neovim 0.13.0, user-local (the distro 0.11.5 stays installed; the
# ~/.local/bin symlink shadows it — ~/.local/bin is already on PATH):
curl -sL -o /tmp/nvim-linux-x86_64.tar.gz \
  https://github.com/neovim/neovim/releases/download/v0.13.0/nvim-linux-x86_64.tar.gz
tar xzf /tmp/nvim-linux-x86_64.tar.gz -C /tmp
rm -rf ~/.local/nvim && mv /tmp/nvim-linux-x86_64 ~/.local/nvim
ln -sf ~/.local/nvim/bin/nvim ~/.local/bin/nvim
nvim --version  # NVIM v0.13.0

git clone https://github.com/koneho-ai/muse.nvim ~/code/muse.nvim
mkdir -p ~/.local/share/nvim/site/pack/muse/start
ln -s ~/code/muse.nvim ~/.local/share/nvim/site/pack/muse/start/muse.nvim
# route panel chats to the dedicated "Neovim panel" side chat:
echo 'export MUSE_SESSION_ID=e48b7997-ba5f-420b-80c3-bb4f5b04e733' >> ~/.bashrc
```

Credentials live in `~/.muse/` (`pairing.json`, `identity.json`,
`sdk_token`, dir 0700 / files 0600), exactly as the SDK lays them
out; the plugin never prints token values. If they are not there yet,
pair once on backpack with `musegadget pair` (BLE pairing via the
phone app — Python-only, see "Real Muse link"), then restart the link.

Backpack's system libcurl (8.11.1) already has working WebSocket
support (`curl -V` lists `ws`/`wss`, verified by `test_ws.lua`), so no
repo-local `.deps/curl` build is needed there. The `.deps/` build
(`tools/build-libcurl-ws.sh`) is only for this VM, whose system
libcurl was built without WebSocket support.

Launch (in a terminal on backpack — a tmux session keeps it alive):

```sh
tmux new-session -s muse-nvim 'nvim'
# inside nvim:
:MuseOpen
```

Then type in the prompt at the bottom and `<CR>` to send. Panel chats
go to the dedicated "Neovim panel" side chat, and Muse can write into
the open buffer (buffer-only unless you `:w`).

> Consequence of removing the bridge: the VM terminal panel can only
> use the mock (`:MuseMockStart`). The VM egress proxy blocks
> `api.muse.ai` and `hatch.metaaivm.com`, so the link cannot connect
> from this VM — it fails gracefully with one line, and real chat
> happens on backpack. There is no workaround kept alive for the VM
> path; do not re-add one.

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
`ws.lua` (WebSocket over libcurl FFI — the system libcurl on some
machines has no WebSocket support, so it loads the repo-local build at
`.deps/curl/` when present, built by `tools/build-libcurl-ws.sh`;
backpack's system libcurl already supports `ws`/`wss`), `api.lua`
(fetch_vms / token refresh / state files), `turn.lua` (one request
followed through the chat events), `executor.lua` (the commands),
`client.lua` (LinkSession), `service.lua` (reconnect/backoff loop).
Tests: `tests/link/test_turn.lua`, `tests/link/test_executor.lua`,
`tests/link/test_e2e_fakevm.lua` + `tests/link/fake_vm.py` (full
encrypted round-trip against a socket-based Python fake VM;
`tests/link/run_e2e.sh` — it also asserts the side-chat session id is
passed to both `send_chat` and `subscribe_chat`).

### Side-chat routing

Panel chats go to a dedicated side chat, never the main chat, when
`MUSE_SESSION_ID` is set (on backpack: the "Neovim panel" chat id in
`~/.bashrc`). The plugin passes the id to `send_chat` and
`subscribe_chat`, and the turn adopts the canonical session id from
the acknowledgement — never preset it on the turn, or the reply events
get filtered out when the two differ (seen live in the web gadget's
`VoiceBridge`). The subscription is scoped to that chat: an unfiltered
one streams the main chat and starves the turn. No value means the main
chat, as before. To change the chat: edit the env var and restart nvim.
Only one instance of the gadget identity may ever be connected at once:
the VM copy of the credentials (`~/.muse/`) stays dormant — the VM
panel is mock-only (see "Install on backpack").

## Files

- `lua/muse/init.lua` — setup, commands, sending prompts (link by
  default, mock daemon over HTTP `POST /say` as fallback)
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
  fake-VM end-to-end test (`tests/link/run_e2e.sh`, with side-chat
  session-id checks)
