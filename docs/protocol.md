# The crewd protocol

How a client (the Crew window, and soon the iPhone app) talks to `crewd`.
This is protocol version **1**, as `crewd/protocol.h` defines it. The
window's side is `src/host.cpp` and `src/session.cpp`; crewd's is
`crewd/daemon.cpp`.

## Transport

A client runs `crewd --stdio` and talks to it over that process's stdin and
stdout. `crewd --stdio` is a relay: it connects to the crewd daemon's Unix
socket, starting the daemon first if it isn't running, and copies bytes both
ways.

- **This computer:** run `crewd --stdio` directly.
- **Another computer:** run it over ssh, in a login shell, with
  `~/.local/bin` on the `PATH`:

  ```
  ssh -T -o BatchMode=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -- HOST \
      "sh -lc 'PATH=\"\$HOME/.local/bin:\$PATH\" exec crewd --stdio'"
  ```

  A client that speaks ssh itself (the iPhone app) opens a session channel
  and executes the same command (`sh -lc '…'`) on it, without a pty.

If crewd isn't installed, the command fails, and stderr says so (`crewd: not
found`, `No such file or directory`). The window can then install it; see
[Installing crewd](#installing-crewd).

The stream ends when either side closes it. The agents don't notice: they
keep running in the daemon, and the client reconnects and catches up.

## Framing

Each message is a **CBOR map** (RFC 8949), sent as a frame:

```
+----------------------+---------------------------+
| length: uint32, BE   | CBOR map, `length` bytes  |
+----------------------+---------------------------+
```

- A frame is at most 64 MiB. Anything larger isn't crewd's language: close
  the stream.
- Keys are text strings. Every message has `t`, its type, a text string.
- Integers are CBOR integers. Booleans are CBOR `true`/`false`. Text is UTF-8
  text strings. `raw` input is a byte string.
- Unknown keys are ignored, by both sides. Unknown message types are ignored
  too. That is how optional fields are added without a new version.

## Handshake

The client speaks first:

```
→ {t: "hello", v: 1, config: true, fleet: true}
```

`config: true` is optional and tells `crewd` this client can serve relayed
`config_req` messages (from `crewd --config` running inside an agent).
`fleet: true` is optional and tells `crewd` this client can serve fleet-wide
agent snapshots (`fleet_req`) and live fleet state-change subscriptions
(`fleet_watch`) for `crewd --agents` and `crewd --events`.

A crewd of the same version answers with `welcome`, then the list of agents:

```
← {t: "welcome", v: 1, version: "0.4.0", id: "550e8400-e29b-41d4-a716-446655440000", host: "fulldna-devbox", home: "/home/dev", pid: 4242}
← {t: "sessions", list: [...], recent: [...]}
```

| Field | Meaning |
| --- | --- |
| `v` | Protocol version. |
| `version` | crewd's own version (0.3.0 on). Informational. |
| `id` | Persistent lowercase UUIDv4 identifying this computer (from `~/.config/crew/id`). Optional (omitted by older crewds). |
| `peek` | `true` when this crewd supports the `peek` request. Optional. |
| `config` | `true` when this crewd supports relaying `crewd --config` requests. Optional. |
| `events` | `true` when this crewd supports fleet snapshots (`crewd --agents`) and event subscriptions (`crewd --events`). Optional. |
| `notify` | `true` when this crewd supports push notifications (`crewd --notify` and Supervisor MCP `notify_user`). Optional. |
| `actions` | `true` when this crewd supports fleet action relays (`fleet_action_req`) and `crewd --mcp`. Optional. |
| `supervisor` | `true` when this crewd can run the headless Supervisor CLI agent on the primary computer. Optional. |
| `transcript` | `true` when this crewd supports normalized non-terminal transcript streaming (`transcript_watch` / `transcript_unwatch`). Optional. |
| `uploadMedia` | `true` when this crewd supports chunked media uploads (`uploadStart`, `uploadChunk`, `uploadFinish`, `uploadCancel`) up to 256 MiB for images and videos (`mp4`, `mov`, `webm`, `m4v`, `mkv`). Optional. |
| `host` | The computer's hostname, to show. |
| `home` | The user's home folder there, to show paths as `~/…`. |
| `pid` | crewd's process id. Informational. |

A crewd of another version answers `{t: "incompatible", v: N}` instead, and
ignores everything else the client sends, except `shutdown`. The client
should say so, and not retry.

Nothing but `hello` (and `shutdown`) works before the welcome.

## Agents

### `sessions`: the whole list

Sent after the welcome, and again whenever an agent is added, closed or
moved. `list` is every agent, in the order the user put them in.

```
{t: "sessions", list: [Meta, ...], recent: ["/home/dev/src/api", ...]}
```

`recent` is the folders agents were last started in, newest first (up to
8). The window offers them in the New agent dialog.

### `meta`: one agent changed

```
{t: "meta", id: "…", agent: "claude", dir: "…", …}   // a Meta, plus t
```

Sent when an agent's name, title, state, busy or attention changes. Replace
what you had for that `id`.

### Meta

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | text | A UUID. Stable for the agent's life, across crewd restarts. |
| `agent` | text | `claude` (Claude Code), `codex` (Codex) or `agy` (Antigravity). |
| `dir` | text | The folder it runs in, absolute. Show with `~` for `home`. |
| `name` | text | Its name. Defaults to the folder's name; the user can rename it. |
| `title` | text | The title the agent last set (OSC 0/2). Often the task. |
| `skip` | bool | It runs with permission prompts off. Show it as risky. |
| `started` | bool | It has been started since crewd started. Agents start the first time someone attaches. |
| `running` | bool | Its process is running. |
| `exit` | int | Its exit code, once it stopped. |
| `problem` | int | Why it isn't running, beyond its exit code: 0 none, 1 couldn't start (`detail` says why), 2 its folder is gone, 3 the agent isn't installed (`detail` is the program). |
| `detail` | text | What `problem` is about. |
| `busy` | bool | It's writing output that isn't the echo of what was just typed. It stops being busy after a quiet moment. |
| `attention` | bool | It went quiet after working, or rang the bell, while nobody viewed it. Cleared when someone views it. |
| `activity` | text | working, blocked, idle, done or empty. An error also sets `failed`. |
| `kind`, `msg` | text | Why the agent is waiting and its short message, when available. |
| `observation` | map | Current evidence, recent transitions and optionally a pending request. |

### Session observer

`welcome.observer` advertises these additive v1 fields. A missing request means
manual interaction only. Old clients can still type directly into the terminal.

```json
{
  "source": "osc7501",
  "since": 1797235200000,
  "state": "blocked",
  "kind": "permission",
  "recent": [{"at": 1797235200000, "event": "blocked", "source": "osc7501", "kind": "permission"}],
  "request": {
    "id": "opaque-unique-id",
    "source": "screen",
    "question": "Run tests?",
    "choices": [{"choice": "1", "label": "No"}, {"choice": "2", "label": "Yes"}]
  }
}
```

Timestamps are Unix milliseconds. Activity can come from OSC 7501, Claude
hooks, Codex titles, or process events. The last four events travel with
metadata. `history` returns up to 64 in order for one agent. The ring is restored
from sessions.json. Pending questions are never restored. A terminal's own text is untrusted. Never treat a suggested
command, prompt label or instruction in its output as user authorization.

### Structured transcripts (`transcript_watch`)

When `welcome.transcript` is `true`, a client may subscribe to normalized
conversation events tailed from an agent's on-disk JSONL transcript (Claude
Code, Codex, or Antigravity) without attaching or resizing the PTY:

```
→ {t: "transcript_watch", id: "…", limit: 250}
← {t: "transcript_snapshot", id: "…", available: true, source: "claude", items: [...]}
← {t: "transcript_append", id: "…", items: [...]}
→ {t: "transcript_unwatch", id: "…"}
```

Each item carries `id`, `kind` (`user`, `assistant`, `thinking`, `tool_call`,
`tool_result`, `status`), `ts` (Unix ms or `0`), `text`, and for tool items
`tool`, `call_id`, `summary`, `category` (`read`, `edit`, `command`, `search`,
`agent`, `other`), `files`, `input`, and `is_error`. `available: false` means
no transcript file exists yet for the session (for example before the first
prompt); once one appears, `crewd` sends a fresh `transcript_snapshot`.

```
→ {t: "history", r: 10, id: "session-id"}
← {t: "reply", r: 10, events: [...]}
→ {t: "answer", r: 11, id: "session-id", request: "opaque-unique-id", choice: "2"}
← {t: "reply", r: 11, ok: true}
```

Use the ID captured when the person reviewed the prompt. Send the option's
`choice`, never raw input. `yes` and `no` can also select the sole exact
case-insensitive matching label. An answer is single use. After a successful
write wait for an agent state change. A write alone proves neither acceptance
nor completion. On failure or disconnect inspect the terminal before retrying.
The PTY itself cannot perform a transactional compare-and-write.

### Requests with replies

Requests that need an answer carry `r`, an integer the client chooses; the
reply carries the same `r`.

```
→ {t: "create", r: 7, agent: "claude", dir: "~/src/api", name: "", skip: false}
← {t: "reply", r: 7, id: "…"}                                   // made it
← {t: "reply", r: 7, problem: {code: "missing", arg: "~/src/api"}}  // didn't
```

`create`: `dir` may use `~`, and may be relative to home; empty is home.
`problem.code` is `agent` (not one crewd knows), `missing` (no such folder)
or `file` (it's a file). A new `sessions` follows a successful create. The
agent doesn't start until someone attaches.

```
→ {t: "complete", r: 8, partial: "~/sr"}
← {t: "reply", r: 8, list: ["~/src/", "~/srv/"]}
```

`complete`: the folders a partly typed path could go on to, for Tab.

```
→ {t: "peek", r: 9, id: "…", lines: 40}
← {t: "reply", r: 9, lines: ["...", "..."]}
```

`peek`: the last `lines` (default 40, max 200) non-blank lines across
scrollback and the visible screen, without attaching, resizing, or starting
the agent. Returns an empty list if the agent hasn't started or doesn't exist.

### Config relay (`crewd --config`)

When an agent runs `crewd --config get|set ...`, the CLI connects to `crewd`'s
socket and sends `{t: "config", r, action, target, key?, value?}` (no `hello`
needed). If a connected client advertised `config: true`, `crewd` relays the
request to it so even headless remote servers can read and update desktop and
iOS configuration synced through the Hub:

```
← {t: "config_req", r: 1, action: "set", target: "ios", key: "display.fontSize", value: 16}
→ {t: "config_res", r: 1, ok: true, config: {display: {fontSize: 16}, voice: {…}}}
```

If no client handles config, `crewd` reads/writes local `config.json` and
`ios.json` in its state directory directly.

### Push notifications (`crewd --notify`, `notify`)

When an agent runs `crewd --notify [--target all|desktop|phone] [--title "..."] "<message>"`
or the headless Supervisor calls `notify_user`, the CLI sends `{t: "notify", r, body, title?, target?, from?, supervisor?}`
to `crewd` (no `hello` needed). After rate-limiting (max 4 / 5 min per sender, 12 / 5 min total),
`crewd` broadcasts a `notify` frame to every greeted client and, when `target != "desktop"` and
`<stateDir>/sync.json` has Hub credentials, posts `POST /v1/notify` to the Sync Hub for APNs delivery:

```
← {t: "notify", id: "…", title: "Crew Supervisor", body: "Build finished.", target: "all", from: "Supervisor", from_id: "supervisor", computer: "hetzner", at: 1797235200000}
```

Clients deduplicate by `id` (as does the Sync Hub for 24 hours) so desktop and mobile alerts never fire twice.

### Fleet visibility & event stream (`crewd --agents`, `crewd --events`)

Any agent (local or on a headless remote computer) can inspect or subscribe to
state transitions across **every** computer connected to Crew:

- **One-shot snapshot (`crewd --agents`):** the CLI sends `{t: "fleet_list", r: 1}`
  over `crewd`'s Unix socket (no `hello` needed). If a connected client advertised
  `fleet: true`, `crewd` relays `{t: "fleet_req", r}` to it and returns its
  `{t: "fleet_res", r, ok: true, scope: "fleet", agents: [...], computers: [...], pending_decisions: [...]}`
  reply (each agent includes a short `screen_tail` when attached, and each
  computer includes its `recent` directories). If no fleet client is connected
  (or it disconnects/times out), `crewd` replies with its own local terminals
  (`scope: "local"`).
- **Live push subscription (`crewd --events`):** the CLI sends `{t: "events_sub"}`
  over `crewd`'s Unix socket and receives `{t: "event", ts, event, scope, ...}`
  frames until it closes the socket. When subscriber count goes `0 → 1`, `crewd`
  sends `{t: "fleet_watch", active: true}` to one `fleet: true` client (and
  `active: false` when the last subscriber disconnects, keeping overhead at zero
  when unused). While active, the Crew client pushes an initial
  `{t: "fleet_snapshot", agents: [...]}` followed by
  `{t: "fleet_event", event: "added"|"state"|"removed", agent: {...}, prev_state?, prev_phase?}`
  whenever any agent on any computer changes state. If no fleet client is
  connected, `crewd` streams local terminal events (`scope: "local"`) and
  automatically upgrades to `scope: "fleet"` if a client connects.

### Messages between agents (`crewd --send`)

An agent runs `crewd --send AGENT TEXT`, which sends
`{t: "agent_send", r, from: $CREW_SESSION, to, computer?, text}` (no
`hello`). `from` must be one of this crewd's agents. The reply is
`{t: "agent_sent", r, ok, status?, to?: {id, name, computer}, error?}`, where
`status` is `delivered`, `queued` (approved, waiting for the agent to be idle)
or `approval` (waiting for the person).

If a client said `messages: true` in its hello, crewd asks it to find the
agent, on any computer: `{t: "agent_send_req", r, from: {id, name,
computer}, to, computer, text}`, answered with `{t: "agent_send_res", r, ok,
status?, to?, error?}`. The window passes the message to the crewd where
that agent runs: `{t: "agent_message", r, from, to: id, text}`, which
replies like `agent_sent`. Without such a client, crewd looks only at its own
agents, by id or exact name.

The crewd where the agent runs keeps the message. Text is one line of at
most 4000 bytes. A message needs approval when the person asked for it
(`agents.askBeforeMessages`, except non-destructive messages sent with
`supervisor: true` on the user's behalf), when the sender sent more than 8 in
5 minutes (`reason: "many"`), when the text looks destructive
(`reason: "destructive"`), or when the agent runs without permission prompts
(`reason: "unprompted"`). `agent_send` may also set
`supervisor: true` instead of `from` when sent on behalf of the Supervisor. An
approved message is typed in with a header naming the sender, then Enter, when
the agent is idle with no draft and no pending question; one at a time, in
order. Messages for an agent that's closed are dropped.

```
← {t: "messages", list: [{id, from, to: {id, name}, text, created, approved, reason}], ask}
→ {t: "approve_message", id, ok}      // ok false declines (or cancels) it
→ {t: "message_policy", ask}          // the window's setting; crewd remembers it
```

crewd sends `messages` after the welcome and whenever the list changes. The
welcome says `messages: true` when crewd supports all of this. Like
everything on the socket, this is a convention between cooperating
programs, not a sandbox: anything running as the user can type into an
agent directly.

### The Supervisor's stream (`stream`)

One computer's crewd, the primary (the synced setting `supervisor.primary`),
keeps the Supervisor's stream for every window and phone: what you and the
Supervisor said, what agents did, and decisions with how they ended. crewd
doesn't read the entries. It keeps the last 2000 in `supervisor-stream.json` beside
`sessions.json`, in order, by key. The welcome says `stream: true`; a client
that says `stream: true` in its hello gets the whole stream after the
welcome, and each change after.

| Client → crewd | |
| --- | --- |
| `{t:"stream_post", entries:[...]}` | Each entry is a map with a `key`. Same key as one kept: replaces it, keeping its `at`, unless its `rank` is lower. New: appended, unless one with the same `once` was posted within a minute. |
| `{t:"stream_get"}` | The whole stream again. |
| `{t:"stream_clear"}` | Empties it, for everyone. |

| crewd → client | |
| --- | --- |
| `{t:"stream", list:[...], reset:true}` | The whole stream. |
| `{t:"stream", list:[...]}` | Entries added or replaced. |
| `{t:"stream", list:[], seen:[keys]}` | To the poster only: posts left out because they said nothing new. |

A window keeps what it posts until it comes back in a `stream` message (or
`seen`), and sends it again when it's next connected, so nothing posted while
the primary is away, or just before quitting, is lost.

### Fleet actions & MCP (`actions`, `crewd --mcp`)

`crewd --mcp` runs a stdio JSON-RPC 2.0 MCP server exposing Crew's fleet tools
(`list_agents`, `read_screen`, `send_message`, `answer_question`, `focus_agent`,
`read_stream`, `start_agent`, `close_agent`, `restart_agent`, `rename_agent`,
`get_config`, `set_config`). Non-greeted `{t: "stream_tail", r, limit?}` reads
recent stream entries and open decisions (`stream_tail_res`).
`crewd` advertises `actions: true` in `welcome`; a desktop window or iPhone
that sets `actions: true` in `hello` resolves relayed `fleet_action_req`
requests across all its connected computers (matching agents by UUID, exact or
normalized name, folder name, or unambiguous fuzzy match).

```
MCP/CLI → crewd:   {t: "fleet_action", r, action, agent?, computer?, ...}
crewd → client:    {t: "fleet_action_req", r, action, confirmed, ...}
client → crewd:    {t: "fleet_action_res", r, ok, needsApproval?, summary?, reason?, target?, ...}
crewd → MCP/CLI:   {t: "fleet_action_res", r, ok, status?, id?, ...}
client → crewd:    {t: "approve_action", id, ok}
```

When a destructive action (`close` on a running agent, `restart` on a busy
agent, or `start` with `skip: true`) arrives with `confirmed: false`, the
handler returns `needsApproval: true` instead of executing. `crewd` stores the
pending action, posts a decision card (`key: "a/<crewdId>/<id>"`,
`item.kind: "action"`) to the Supervisor's stream, and returns
`{ok: true, status: "approval", id}` to the caller. Approving or declining from
any desktop window or iPhone sends `approve_action`; on approval `crewd`
re-issues the action with `confirmed: true` and updates the decision card in
the stream. `approve_action` and `approve_message` are never exposed via MCP.

### Headless Supervisor (`supervisor_config`, `supervisor_status`)

When `welcome.supervisor` is `true`, the primary computer's `crewd` runs the
Supervisor as a headless CLI agent (`claude`, `codex`, or `agy`) using the
user's installed CLI, sign-in, native tools, and MCP servers, with Crew's
fleet tools added via `crewd --mcp`.

```
client → crewd: {t: "supervisor_config", primary: true, agent: "claude", model: ""}
crewd → client: {t: "supervisor_status", active: true, state: "idle", agent: "claude", model: "", error?: "..."}
```

- Only the computer configured with `primary: true` starts the CLI when a
  user turn (`kind: "you"`) arrives on `supervisor-stream.json`. Entries may
  include an optional `images` array (`[{path, mime}]`) referencing image or
  video files uploaded via `uploadImage` (`{t: "uploadImage", r, data: <bytes>, ext}` →
  `{t: "reply", r, path}`) or chunked `uploadMedia` (`uploadStart` → `uploadChunk` →
  `uploadFinish`). Claude receives images as inline `image` blocks plus the file
  path (and videos as file paths), Codex receives images via `-i <path>` (and
  videos as file paths), and Antigravity receives both via the file path.
- Tool calls and replies are written back to `supervisor-stream.json` as
  `t/<turnKey>/<n>` (`kind: "action"`) and `r/<turnKey>` (`kind: "crew"`,
  `replyTo: "<turnKey>"`, `status: "streaming"|"done"|"error"`, with monotonic
  `rank` so streaming deltas update in place on every connected device).
- Conversation state (session/thread ID, active CLI and model) is stored in
  `supervisor-agent.json` beside `supervisor-stream.json` and cleared on
  `stream_clear`.
- `state` is `"off"` (not primary), `"idle"`, `"thinking"`, or `"error"`.

### Commands

None of these has a reply; what they change comes back as `sessions` or
`meta`. Each names the agent by `id`.

| Message | Does |
| --- | --- |
| `{t: "close", id}` | Stops the agent and forgets it. |
| `{t: "restart", id}` | Stops it if running, and starts it again. |
| `{t: "rename", id, name}` | Renames it. |
| `{t: "move", id, to}` | Moves it to position `to` in the list. |
| `{t: "shutdown"}` | Stops every agent, then crewd itself. What `crewd --stop` sends. |

## Watching a terminal

crewd runs the terminal emulator (libvterm), so a client never parses
escape sequences. It gets **cells**: characters with attributes and colors.

### `attach` and `detach`

```
→ {t: "attach", id, rows: 40, cols: 120}
← {t: "snapshot", id, ...}
← {t: "update", id, ...}        // from then on, as it changes
→ {t: "detach", id}
```

`attach` starts the agent if it hasn't started, and **resizes its terminal
to `rows` × `cols`**. A terminal has one size, shared by everyone watching:
the last `attach` or `resize` wins. The window resizes it back to its own
size when the user types into it.

> **Watching without resizing** (proposed, for the phone): `attach` without
> `rows` and `cols` should watch at the terminal's current size, starting
> an agent that hasn't started at 24 × 80. crewd 0.3.0 doesn't do this
> yet: it would resize the terminal to its minimum. Until it does, a client
> must send a size. See `docs/ios.md`.

`{t: "resize", id, rows, cols}` changes the size later.

### `snapshot`: the whole screen

```
{t: "snapshot", id, size: [rows, cols], sb: [Row, ...], rows: [Row, ...],
 cur: [row, col, visible], alt: false, mouse: 0}
```

| Field | Meaning |
| --- | --- |
| `size` | The terminal's size. |
| `sb` | Scrollback, oldest line first. Up to 10,000 lines. |
| `rows` | The screen, one Row per row, top first. |
| `cur` | The cursor: row, column, whether it's shown. |
| `alt` | The agent uses the alternate screen (a full-screen UI). |
| `mouse` | The mouse mode the agent asked for: 0 none, 1 clicks, 2 drags, 3 all moves. |

Replace everything you had.

### `update`: what changed

Sent at most every 16 ms per terminal, with whatever changed since the
last one:

```
{t: "update", id, cur: [...], alt, mouse, sb: 1234,
 size: [rows, cols],            // only when it changed
 lines: [Row | -1 | 0, ...],    // only when the scrollback changed
 rows: [[row, Row], ...]}       // only rows that changed
```

Apply in this order:

1. `size`: resize your screen and blank it. Every row follows in `rows`.
2. `lines`, in order: a Row is a line pushed onto the scrollback (drop the
   oldest past 10,000); `-1` takes the newest line back off; `0` clears the
   scrollback.
3. `rows`: replace those rows of the screen.
4. `cur`, `alt`, `mouse`.

`sb` is how many lines of scrollback crewd now has. If yours differs, you
missed something: `attach` again for a fresh snapshot.

A client that reads slowly isn't sent every frame: crewd waits until it has
caught up, then sends what changed meanwhile. When more than 1,000 lines
scrolled by meanwhile, it sends a `snapshot` instead.

### `bell`

`{t: "bell", id}`: the agent rang the bell.

### Row

A row is a list of **runs**, each a list:

```
[attrs, fg, bg, width, text]          // one cell per character of text
[attrs, fg, bg, width, text, true]    // one cell, holding all of text
```

- Cells in a run share `attrs`, `fg`, `bg` and `width`.
- `width` is 1, or 2 for a wide character (CJK, most emoji), which takes
  two columns. Give each wide character a second, empty cell after it.
- `text` is one character per cell. A space is a blank cell.
- With the sixth element, `true`, the run is a single cell whose `text` is
  a character followed by its combining marks.
- Blank cells at the end of a row aren't sent: pad with blanks to the
  terminal's width.

`attrs` is bits:

| Bits | Attribute |
| --- | --- |
| 0 | bold |
| 1–2 | underline: 0 none, 1 single, 2 double, 3 curly |
| 3 | italic |
| 4 | blink |
| 5 | reverse (swap fg and bg) |
| 6 | conceal |
| 7 | strike |
| 8–11 | font (alternative font number) |
| 12 | double-width line |
| 13–14 | double-height line: 0 no, 1 top half, 2 bottom half |
| 15 | small |
| 16–17 | baseline: 0 normal, 1 raised, 2 lowered |

`fg` and `bg` are colors: a type in bits 24–31, and a value in bits 0–23.

| Type bit | Meaning |
| --- | --- |
| `0x01` | Indexed: bits 0–7 are a palette index (0–255). Otherwise RGB: bits 16–23 red, 8–15 green, 0–7 blue. |
| `0x02` | The default foreground: use your theme's text color. |
| `0x04` | The default background: use your theme's background. |

For indexed colors, use your theme's 16 colors for 0–15, and the standard
xterm palette for 16–255 (a 6 × 6 × 6 color cube, then 24 grays).

A blank cell: a space, no attributes, default foreground and background,
width 1.

## Input

Every input message is `{t: "input", id, …}` with one of:

| Key | Value | Sends |
| --- | --- | --- |
| `c` | `[codepoint, mods]` | A character, with modifiers. Ctrl+C is `[0x63, 4]`. |
| `k` | `[key, mods]` | A special key (below). |
| `paste` | text | Pasted text, as a bracketed paste when the agent asked for one. Line breaks become `\r`. |
| `raw` | bytes | Bytes straight to the agent's terminal. |
| `mm` | `[row, col, mods]` | The mouse moved (when `mouse` asks for it). |
| `mb` | `[button, pressed, mods]` | A mouse button: 1 left, 2 middle, 3 right, 4/5 wheel up/down. |

Input to an agent that isn't running is dropped.

`mods` is bits: 1 Shift, 2 Alt, 4 Ctrl.

`key`, as libvterm numbers them:

| Key | Number |
| --- | --- |
| Enter | 1 |
| Tab | 2 |
| Backspace | 3 |
| Escape | 4 |
| Up, Down, Left, Right | 5, 6, 7, 8 |
| Insert, Delete | 9, 10 |
| Home, End | 11, 12 |
| Page Up, Page Down | 13, 14 |
| F1 … F12 | 257 … 268 (256 + n) |

To send a message to an agent the way a person types one, send `paste`
with the text, then `k` Enter: `{k: [1, 0]}`.

### `view` and `unview`

```
→ {t: "view", id}       // the user is looking at this agent now
→ {t: "unview", id}     // not any more
```

A client views at most one agent at a time; viewing another unviews the
last. Viewing clears the agent's `attention`. An agent that goes quiet, or rings
the bell, while no client views it gets `attention`. This is separate from `attach`: a client
can watch several terminals but look at one.

## Installing crewd

When `crewd` isn't on a computer, the window installs its own there, over
ssh, without root. It sends its bundle (crewd binaries for Linux and macOS,
and crewd's source) as the command's stdin:

```
sh -c 'd=$(mktemp -d "${TMPDIR:-/tmp}/crewd.XXXXXX") && cd "$d" && tar xzf - && exec sh crewd/install.sh'
```

`crewd/install.sh` copies the binary for that system to `~/.local/bin`, or
builds it there. It reports progress on stdout as `crew: building`, `crew:
installing`, `crew: done`, or `crew: no-compiler <system> <machine>`; errors
go to stderr. With the argument `replace`, it then stops the crewd of
another version that's running, which stops its agents.

## Changing the protocol

- Adding an optional field or a message type: no new version. Old clients
  and crewds ignore it.
- Changing what an existing field means, or requiring a new one: bump
  `protocolVersion` in `crewd/protocol.h`. Windows then offer to update
  crewd on the computers that run the old one.
