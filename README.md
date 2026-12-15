# muse.nvim — talk to Muse from a side panel inside Neovim

A side panel in Neovim: Jolly — Muse's default avatar — on top, the
chat in the middle, a prompt at the bottom. You talk to Muse there,
and Muse can see and drive the editor — list, read and write buffers,
open files, move the cursor, run Ex commands, check diagnostics.

```
┌──────────────────────────┬────────────────────────────────────┐
│ hello from the fixture   │  Muse · mock connected             │
│ second line              │   ▄▄  ▄▄   <- avatar, half-block   │
│ third line               │   ▄▄▄▄▄▄▄  pixel art, animated     │
│                          │  ───────────────────────────────  │
│                          │  You                               │
│                          │    list buffers                    │
│                          │  Muse                              │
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
VM terminal panel is mock-only and real chat happens on a Linux machine
with direct internet (see "Install on Linux"). The mock daemon answers
with a small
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
  to list them. The old bunny sprite is kept as
  `lua/muse/sprite_bunny.lua`. Clip: `docs/clip.mp4` (recorded with
  `tools/record_clip.py`; it also cycles the states at the end).
  See `design/sprite-jolly-states.png` and
  `design/sprite-jolly-terminal-preview.png`.
- Chat: `You` / `Muse` messages, streaming-safe (the last assistant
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

## Install on Linux

Validated end to end on Fedora 42: plain `nvim` opens the panel with
the link connected, one live message wrote a song into the open buffer
(buffer-only, never `:w`), and the reply arrived in the panel and in
the "Neovim panel" side chat. No bridge daemon — the plugin talks to
Muse directly over the pure-Lua link client.

```sh
# Neovim 0.13.0 (0.10+ required; the plugin refuses to load on older
# versions with one clear line instead of crashing). User-local
# install; the distro Neovim stays installed, ~/.local/bin is on PATH:
curl -sL -o /tmp/nvim-linux-x86_64.tar.gz \
  https://github.com/neovim/neovim/releases/download/v0.13.0/nvim-linux-x86_64.tar.gz
tar xzf /tmp/nvim-linux-x86_64.tar.gz -C /tmp
rm -rf ~/.local/nvim && mv /tmp/nvim-linux-x86_64 ~/.local/nvim
ln -sf ~/.local/nvim/bin/nvim ~/.local/bin/nvim
nvim --version  # NVIM v0.13.0

git clone https://github.com/koneho-ai/muse.nvim ~/code/muse.nvim
mkdir -p ~/.local/share/nvim/site/pack/muse/start
ln -s ~/code/muse.nvim ~/.local/share/nvim/site/pack/muse/start/muse.nvim
```

Credentials live in `~/.muse/` (`pairing.json`, `identity.json`,
`sdk_token`, dir 0700 / files 0600), exactly as the SDK lays them
out; the plugin never prints token values. If they are not there yet,
pair once — see "Pairing a device (Bluetooth)" below — then restart
the link.

Your system libcurl usually already has working WebSocket support
(`curl -V` lists `ws`/`wss`, verified by `test_ws.lua`), so no
repo-local `.deps/curl` build is needed. The `.deps/` build
(`tools/build-libcurl-ws.sh`) is only for machines whose system
libcurl was built without WebSocket support.

### Pairing a device (Bluetooth)

Pairing is the one step the plugin cannot do itself — Neovim has no
Bluetooth. It is a one-time, Python-only step on the machine the
plugin runs on. After pairing, the plugin needs no Python at all.

You need:

- Linux with Bluetooth (BlueZ), a BLE adapter, D-Bus running.
- Python 3.11+ with `cryptography` and the system D-Bus bindings
  (`python3-dbus`, `python3-gi`). `tools/pair.sh` builds a venv with
  `--system-site-packages` so those bindings are visible.
- An SDK token from https://gadgets.muse.ai — get one in the Muse app
  (developer mode) or on that site, and save it to
  `~/.muse/sdk_token` (mode 0600) or set `MUSEGADGET_SDK_TOKEN`.
  Never paste it into chat, and never share the files in `~/.muse/`.

```sh
tools/pair.sh            # opens Bluetooth setup for 10 minutes
tools/pair.sh --force    # pair again (replaces the pairing)
tools/pair.sh --help     # all options
```

The tool prints the BLE name to pick (something like
`MuseGadgetXXXXXX`). In the Muse app on your phone (developer mode),
add a device and pick that name; follow the prompts until the app says
the device is paired. On success it saves `~/.muse/pairing.json`
(and `~/.muse/identity.json` if this is the first identity on the
machine). Then restart the link (`:MuseLinkStart`) and open the panel
(`:MuseOpen`).

Re-pair if the pairing is ever removed (the Muse app unpairs the
device, or a token refresh is rejected with 401): run
`tools/pair.sh --force`. Only one live instance of a gadget identity
may ever be connected — do not copy `~/.muse/` to another machine.

### Route panel chats to a side chat

Panel chats go to a dedicated side chat, never the main chat — but
only when the side-chat id is configured. Without one, the plugin
refuses to send instead of falling back to the main chat.

```sh
# Option 1 — environment (e.g. in ~/.bashrc):
export MUSE_SESSION_ID=<your-side-chat-id>
# Option 2 — a file the plugin reads when the env var is missing:
printf '<your-side-chat-id>' > ~/.muse/session_id
chmod 600 ~/.muse/session_id
```

Create the side chat in the Muse app first, then use its id. The file
option matters when nvim is launched straight from tmux: a tmux
server started before the export keeps the old environment, so nvim
never sees `.bashrc` — the file is always there. Restart nvim after
changing either one.

### Launch

```sh
tmux new-session -s muse-nvim 'nvim'
# inside nvim:
:MuseOpen
```

Then type in the prompt at the bottom and `<CR>` to send. Panel chats
go to the dedicated side chat, and Muse can write into the open
buffer (buffer-only unless you `:w`).

> The VM terminal panel can only use the mock (`:MuseMockStart`). The
> VM egress proxy blocks `api.muse.ai` and `hatch.metaaivm.com`, so
> the link cannot connect from this VM — it fails gracefully with one
> line, and real chat happens on a Linux machine with direct internet.
> There is no workaround kept alive for the VM path; do not re-add one.

## Using the plugin

Open the panel with `:MuseOpen` (or `:MuseToggle`). It has three
stacked windows in a right-hand column: avatar on top, chat in the
middle, prompt at the bottom. Type in the prompt and press `<CR>` to
send; `q` in the prompt or chat closes the panel. The panel never
auto-opens.

Commands:

| Command | What it does |
| --- | --- |
| `:MuseOpen` / `:MuseClose` / `:MuseToggle` | Show / hide the panel |
| `:MuseClear` | Clear the chat |
| `:MuseAsk <text>` | Send `<text>` to Muse |
| `:MuseSend` | Send the prompt buffer |
| `:MuseContext` | Show the editor context snapshot in the panel |
| `:MuseFace <state>` | Preview one avatar state (`idle`, `listening`, `thinking`, `speaking`, `happy`, `sleeping`, `error`); no argument lists them |
| `:MuseLinkStart` / `:MuseLinkStop` | Connect / disconnect the real Muse link |
| `:MuseMockStart` / `:MuseMockStop` | Start / stop the offline mock daemon |

What Muse can do in the editor: list, read and write buffers, open
files, move the cursor, run Ex commands (`:%s/.../.../`, `:set
number`, …), check diagnostics, and read the full editor context —
all on demand, through the `nvim.*` commands. Prompts send only your
words; no editor context is attached to the message, so the chat stays
clean. Writes are **buffer-only**: nothing is saved to disk unless you
run `:w` yourself. Shell commands are blocked everywhere.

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

What still needs Python: BLE pairing only — see "Pairing a device
(Bluetooth)" above (`tools/pair.sh`). If the pairing is ever removed
(the Muse app unpairs the device, or a token refresh is rejected with
401), pair again with `tools/pair.sh --force` and restart the link.
Voice replies (`stream_tts`) are implemented in the client but not
wired to any speaker — Neovim has no speaker; play audio on the host
with `mpv`/`afplay` when that lands.

Files: `lua/muse/link/` — `crypto.lua`, `noise.lua`, `proto.lua`,
`envelope.lua`, `framing.lua`, `transport.lua` (Noise + framing layers),
`ws.lua` (WebSocket over libcurl FFI — the system libcurl on some
machines has no WebSocket support, so it loads the repo-local build at
`.deps/curl/` when present, built by `tools/build-libcurl-ws.sh`;
most system libcurls already support `ws`/`wss`), `api.lua`
(fetch_vms / token refresh / state files), `turn.lua` (one request
followed through the chat events), `executor.lua` (the commands),
`client.lua` (LinkSession), `service.lua` (reconnect/backoff loop).
Tests: `tests/link/test_turn.lua`, `tests/link/test_executor.lua`,
`tests/link/test_e2e_fakevm.lua` + `tests/link/fake_vm.py` (full
encrypted round-trip against a socket-based Python fake VM;
`tests/link/run_e2e.sh` — it also asserts the side-chat session id is
passed to both `send_chat` and `subscribe_chat`).

### Side-chat routing

Panel chats go to a dedicated side chat, never the main chat. The
side-chat id comes from `MUSE_SESSION_ID` or, when that is missing,
from `~/.muse/session_id` — see "Route panel chats to a side chat"
above. Without either one, the plugin refuses to send instead of
falling back to the main chat. The plugin passes the id to `send_chat`
and `subscribe_chat`, and the turn adopts the canonical session id
from the acknowledgement — never preset it on the turn, or the reply
events get filtered out when the two differ (seen live in the web
gadget's `VoiceBridge`). The subscription is scoped to that chat: an
unfiltered one streams the main chat and starves the turn. To change
the chat: edit the env var or the file and restart nvim. Only one
instance of the gadget identity may ever be connected at once.

## Files

- `lua/muse/init.lua` — setup, commands, sending prompts (link by
  default, mock daemon over HTTP `POST /say` as fallback)
- `lua/muse/panel.lua` — the three-window layout, chat rendering, avatar timer
- `lua/muse/avatar.lua` — sprite → half-block renderer
- `lua/muse/sprite.lua` — Jolly sprite, generated by
  `tools/sprite/build_sprite_jolly.py` from the gadget SDK's
  `esp32/avatar/jollybot.gif` (seven states: idle, listening,
  thinking, speaking, happy, sleeping, error)
- `lua/muse/sprite_bunny.lua` — the old bunny sprite, kept as a fallback
- `lua/muse/context.lua` — editor context snapshot (buffers, cursor, diagnostics)
- `lua/muse/link/` — the real Muse link (pure Lua + FFI): Noise
  handshake, encrypted transport, WebSocket, device API, turn tracking,
  command executor, session + reconnect service (see "Real Muse link")
- `plugin/muse.lua` — auto-load, no auto-open
- `app/mock_muse.py` — mock daemon: HTTP `/say` + `/nvim/<command>`, RPC via pynvim
- `app/musegadget/` — vendored Linux SDK client (reference for the
  link protocol; the plugin re-implements it in Lua)
- `app/musegadget/pair_cli.py` + `tools/pair.sh` — pair the machine
  with the Muse app over Bluetooth (see "Pairing a device")
- `tests/test_panel.py` — headless test: panel, avatar, context, mock
  daemon, write-buffer, full `:MuseAsk` round-trip
  (`python3 -m venv .venv && .venv/bin/pip install pynvim && .venv/bin/python tests/test_panel.py`)
- `tests/link/` — link-layer tests: crypto/noise/proto/transport/ws/api
  (`tests/link/run_tests.sh`), turn + executor unit tests, and the
  fake-VM end-to-end test (`tests/link/run_e2e.sh`, with side-chat
  session-id checks)
