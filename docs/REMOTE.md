# nominal remote: the running chats on the phone

Every running nominal can be watched and steered from the leaf app on the owner's iPhone, without starting anything first (like `/remote-control` in Claude Code, but on by default and only through the owner's own SSH).

```
nominal (maki, one per terminal)  --named pipe / unix socket-->  `nominal remote serve`  --stdin/stdout over SSH-->  leaf
```

- No TCP port, no web service. The channel is `\\.\pipe\nominal-<pid>-<8 random hex>` on Windows (only this user, no remote clients: `reject_remote_clients`, first instance flag), a unix socket in a 0700 folder elsewhere.
- Every nominal writes `~/.nominal/remote/<pid>.json`: `{"proto":1,"pid":1,"pipe":"...","key":"<32 hex>","cwd":"...","started":<unix ms>,"version":"..."}`, user only, written with rename, removed on exit. `nominal remote off` writes `~/.nominal/remote/off`; then no channel is opened (checked at start and every few seconds).
- Nobody connected = no work beyond the waiting pipe. The terminal must never get slower or wait for a client.

## Lines
UTF-8 JSON, one object a line, at most 4 MB. Unknown fields and types are ignored on both sides. `serve` adds `"inst":<pid>` to everything it passes on and needs it on everything it gets; its own lines have no `inst`.

First line from the client on the pipe: `{"hello":1,"key":"..."}`. Wrong key or no hello within 2 s: closed.

### Engine to client (`t` = type)
| t | fields |
|---|---|
| `hello` | `proto, pid, cwd, version, cols, rows` |
| `sessions` | `list: [{id, title, status: idle|working|needs_input, attention?, focused, model, mode: build|plan, thinking?, cwd, updated_at, context, context_window, cost?, queue}]`, whole list, when something in it changed, at most 4 a second |
| `item` | `s` (session), `item`: new or replaced as a whole by its `id` |
| `delta` | `s, id, text`: append to the item's `text` (for a tool: to `output`) |
| `gone` | `s, ids`: items removed (rewind, new chat) |
| `ask` | `s, id, kind: permission|question|plan`, `title, detail?`, `options: [{key, label, danger?}]`, `questions?: [{header?, question, multi, custom, options: [{label, description?}]}]` |
| `ask_done` | `s, id`: answered anywhere, also in the terminal |
| `frame` | `seq, cols, rows, full, lines: [[y, [[text, fg, bg, attr], ...]], ...], cursor: [x, y] or null`: the terminal picture. Colours `"#rrggbb"` or null, attr bits 1 bold, 2 dim, 4 italic, 8 underline, 16 reversed. Only changed lines; full after `screen` on and after a resize |
| `workers` | `s, list`: the workers of the watched chat, see below |
| `lost` | the client was too slow, lines were dropped: it asks `history` again |
| `re` | `id, ok, error?, data?`: answer to a request |

`item`: `{id, kind: user|text|thinking|tool|note|error, text, at?, tool?: {name, title, status: pending|running|done|error, input?, output?, diff?: [[" "|"+"|"-", line], ...], movable?, parts?}}`. `text` is markdown for `text`. `output` is the last 20 kB, `input` at most 4 kB. Ids stay the same between `history` and live items.

### Client to engine (`id` = number for `re`, `do` = what)
| do | fields |
|---|---|
| `watch` | `s` or null: live items of this session (one at a time per client); null stops. `sessions` and `ask` always come |
| `history` | `s, before?, limit` (max 100): `data: {items: [...oldest first], more}` |
| `prompt` | `s, text, images?: [{mime, base64}]`: like Enter in the terminal: queued while working (a text for Claude goes into its running work), `/commands` run |
| `stop` | `s`: like Esc Esc. `background`: like Ctrl+B |
| `answer` | `s, ask, key?, text?, answers?: [[label or free text, ...] per question]` |
| `focus`, `close`, `rename {title}` | `s` |
| `new` | `prompt?`: a new chat in this terminal |
| `mode {mode}`, `model {model}`, `thinking {level}` | `s` |
| `models`, `commands` | `data`: `[{id, name, provider}]`, `[{name, description}]` |
| `spawn` | `cwd`: another nominal window for this folder, started from this one, so it appears on the desktop |
| `worker` | `s, worker`: `data: {task, steps: [text, ...], report, error?, cwd?, truncated?}`; task at most 8 kB, the last 200 steps (1000 bytes each), report at most 60 kB |
| `worker_stop` | `s, worker`: like stopping it in Alt+W; `ok:false` with the reason when it can't |
| `screen` | `on, fps` (max 30): frames of the whole terminal |
| `key` | `key`: `enter esc tab shift+tab up down left right backspace pgup pgdn f1 ctrl+x alt+x` or one character. `paste {text}` |

### Workers
The workers of a chat (those of `nominal agent`, subagents of Claude, maki's tasks), as the board and Alt+W have them: `maki/lua/nominal/workers.lua`. An older client or engine leaves out what it doesn't know; leaf shows nothing about workers while `workers` never comes.

- Each entry of `sessions` has `workers: {works, all, failed}`, left out when there are none.
- `workers`: `s, now, list: [{id, name, who, model?, effort?, family, source: agent|claude|task, state: waiting|running|done|failed|stopped, started, ended?, tools, tokens, cost?, says, stop, read_only?}]`. The whole list, oldest first, at most the newest 60; `started`, `ended` and `now` (the PC's clock when the line was made, so that a client whose clock differs can correct for it) in unix ms; `says` one line, at most 300 characters; `stop`: whether it can be stopped alone (maki's tasks only in the chat in front, else `worker_stop` says why not). Sent right after `watch` (also a repeated one, as after `lost`), then only when something in it changed, at most 2 a second; empty when there are none. Running times are counted by the client.
- `worker` is asked again while its page is open and its entry in `workers` changes.
- The engine asks the plugin only while a client is connected: twice a second while a chat is watched, else every 2 s for the counts.

### Speed
Text deltas are collected for at most 25 ms, frames only when something was drawn. Queue per client: 2 MB, then drop and send `lost`. History of 100 items under 50 ms. Goal: a token is on the phone's SSH channel within 40 ms of reaching the terminal.

## Launcher
| Command | |
|---|---|
| `nominal remote` | for people: the running terminals, one line each, and whether remote is on |
| `nominal remote serve` | the stream for leaf. First line `{"t":"serve","proto":1,"version":"...","on":true}`, then `{"t":"inst","inst":pid,"on":true|false,...file fields without pipe and key}` as terminals come and go (seen within a second), then everything they send. Ends when stdin closes. Also takes `{"id":1,"do":"spawn","cwd":"..."}` without `inst`: asks any running nominal, else starts one on the logged-in user's desktop; `{"do":"recent"}`: folders used lately |
| `nominal remote off`, `on` | |

The key and the pipe name never leave the PC.

More about `serve`, for leaf:
- `inst` on: sent once the terminal's pipe has answered. It comes again when the file's fields change (then without a new `hello`), and after a lost connection (then with a new `hello`: ask `history` and `screen` again). `inst` off: the terminal ended, hangs (takes nothing for 5 s) or remote was turned off.
- The `serve` line comes again, with the new `on`, when remote is turned off or on. While off, `spawn` and `recent` are refused.
- `recent`: `data` is a list of full paths as strings (at most 30): the folders of the running terminals first, then of earlier chats, the latest first. Only folders that exist.
- `spawn` and `recent` are answered with `re` without `inst`. `spawn` can take up to 30 s. Its `cwd` is a full path to a folder that exists.
- A request for a terminal that is gone or takes nothing gets `re` with `ok:false` and `inst`. A request without `inst` other than the two above gets `ok:false`. A line over 4 MB is dropped; from the client it also gets `{"t":"re","id":null,"ok":false,...}`. Lines that are no JSON object are dropped.

What `serve` needs from the engine: a `hello` within 3 s of the client's hello; more than one client at a time (`nominal remote` also looks in for a moment); `re` to its own `spawn` within 5 s (its ids start at 2^50; else `serve` opens the window itself). On Windows `serve` asks only terminals on the desktop (not those started over SSH).

How a window is opened without a running terminal: the folder goes into `~/.nominal/remote/spawn-<random>.req`, and the hidden command `nominal _window <file>` opens it. Over SSH on Windows that runs as a one-time Task Scheduler task with the logged-in user's interactive token (under `conhost --headless`, removed afterwards), on Linux through `systemd-run --user`.
