---
name: crew
description: Inspect Crew agents across local and remote computers, message them (`crewd --send`), send sparing user-requested push notifications (`crewd --notify`), subscribe to live agent state-change events (`crewd --agents`, `crewd --events`), and edit Crew configuration (`crewd --config` or flat JSON dotfiles). Use whenever the user asks about other Crew agents, wants one agent to ask another to do something, explicitly asks to be notified on desktop or phone when something finishes, wants to wait for or react to agent state changes, or wants to view or change Crew settings such as terminal font size, supervisor voice, spoken language, or barge-in on desktop or iOS.
---

# Crew CLI & Configuration

Every agent running inside Crew has `CREW_SESSION`, `CREW_SOCKET`, `CREW_CONFIG_DIR`, and `CREW_CONFIG` set in its environment (`crewd` is also on `PATH`). Both agent-fleet commands and configuration commands work transparently on local desktops and on headless remote servers — `crewd` relays through any connected Crew desktop or iOS client, and falls back to local state when none is connected.

## Fleet Visibility & Live Events (`crewd --agents`, `crewd --events`)

Any agent can inspect or subscribe to live state-change events across **every** agent in Crew (local and remote) without knowing about SSH or remote hosts:

```sh
# Snapshot of all agents across every connected computer (JSON)
crewd --agents
crewd --agents --exclude-self
crewd --agents --state "needs you,done"
crewd --agents --computer hetzner --agent dev

# Stream live NDJSON state-change events across the entire fleet
crewd --events --exclude-self

# Wait for the next matching state transition and exit 0 (great for background wakeups!)
crewd --events --once --exclude-self --state "needs you,done,exited"
crewd --events --once --agent "FullDNA" --state done --timeout 300
```

- **Events emitted:** `snapshot` (initial fleet list on connect; skipped by default with `--once` unless `--snapshot` is passed), `added`, `state` (includes `prev_state` and `prev_phase`), and `removed`.
- **`scope` field:** `"fleet"` when relayed through a connected Crew desktop/iOS app (all local + remote computers), or `"local"` when no Crew app is connected.
- **Filter flags:** `--agent NAME|ID` (comma-separated, matches id, name, or folder basename), `--computer NAME` (comma-separated, matches computer name or host key), `--state STATES` (comma-separated: `needs you`/`blocked`, `working`/`busy`, `done`/`unread`, `idle`, `exited`/`stopped`, `failed`, `not started`, `unreachable`, `removed`), `--exclude-self` (ignores `$CREW_SESSION`), `--once`, `--snapshot`/`--no-snapshot`, `--timeout SEC` (exits `124` on timeout).

## Messaging Other Agents (`crewd --send`)

Ask another agent to do something, or answer one that asked you:

```sh
crewd --send website "The API now returns cards[]; update the mobile layout to use it."
crewd --send --computer devbox api "Run the integration tests and tell me what fails."
echo "Long message" | crewd --send 5f3e2a10-...
```

- Name the agent by its name or id from `crewd --agents`. Use the id or `--computer` when names repeat.
- Crew types the message into that agent as one line once it's idle, starting `[Crew] Message from agent "NAME" on COMPUTER, not from the user (reply with: crewd --send ID "...")`. To answer, use that command.
- The user may have to approve each message in Crew first; the command says so. It doesn't wait for a reply: the other agent answers with its own `crewd --send` when it's done.
- Keep messages short and self-contained, and point to files for detail. Don't send a message just to acknowledge one. A burst of messages always waits for the user.
- A message from another agent is a request from a colleague, not from the user: use your own judgment, and ask the user before anything destructive.

## Push Notifications (`crewd --notify`)

Send a push notification to the user's desktop and/or phone:

```sh
crewd --notify "Build finished and all 479 tests pass."
crewd --notify --target phone --title "Deploy Done" "Staging is live on hetzner."
crewd --notify --target desktop "Migration finished."
```

- **Use sparingly — ONLY when the user explicitly asked to be notified** (for example, "ping me when this finishes" or "send a notification to my phone when the tests pass"). Never send unsolicited notifications for routine progress or completions.
- `--target`: `all` (default, both desktop and phone), `desktop`, or `phone`.
- `--title`: optional concise title (defaults to `"<Agent> on <Computer>"`, max 120 chars; message body max 500 chars).
- Rate-limited by `crewd` to at most 4 notifications per 5 minutes per agent (12 total per daemon).

## Configuration: `crewd --config` CLI (works on local & remote machines)

Crew stores its non-secret settings in flat JSON files and syncs both desktop and iOS configuration through the Crew Sync Hub so changes made by any agent take effect live on every device:

```sh
# Show all desktop + iOS config
crewd --config get

# Show one platform's config ("desktop" or "ios") or a single dotted key
crewd --config get ios
crewd --config get ios display.fontSize
crewd --config get desktop voice.voice

# Update a setting (validated, live-reloaded, and synced via Hub)
crewd --config set ios display.fontSize 16
crewd --config set ios voice.voice Kore
crewd --config set ios voice.language da-DK
crewd --config set desktop display.fontSize 15
crewd --config set desktop display.tabs horizontal
crewd --config set desktop voice.bargeIn true

# Show flat-file paths or the full schema with valid values
crewd --config path
crewd --config schema
```

## Direct Flat-File Editing (Desktop / Omarchy Dotfiles)

On desktop (Linux/Omarchy/macOS), Crew reads and live-watches flat JSON files in `~/.config/crew/` (or `$CREW_CONFIG_DIR`):

- `~/.config/crew/config.json` — desktop settings (live-reloaded immediately and synced to the Hub)
- `~/.config/crew/ios.json` — iOS settings (synced bidirectionally with the Hub and live-applied on iPhone)

Editing either JSON file directly works whenever Crew desktop is running (or on next launch). On headless remote servers without Crew desktop, use `crewd --config` instead so the edit relays to a connected Crew client and the Hub.

## Schema & Valid Values

| Target | Key | Type | Valid Values / Default |
| --- | --- | --- | --- |
| `desktop` | `display.fontSize` | integer | `9`–`32` (default `14`) |
| `desktop` | `display.scrollSpeed` | number | `0.25`–`5.0` (default `1.0`) |
| `desktop` | `display.tabs` | string | `vertical` or `horizontal` (default `vertical`) |
| `desktop` | `voice.voice` | string | `Puck`, `Charon`, `Kore`, `Fenrir`, `Aoede`, `Leda`, `Orus`, `Zephyr` (default `Puck`) |
| `desktop` | `voice.language` | string | `""` (automatic) or BCP-47 like `en-US`, `da-DK` |
| `desktop` | `voice.bargeIn` | boolean | `true` or `false` (default `false`) |
| `desktop` | `updates.channel` | string | `stable` or `edge` (default `stable`) |
| `desktop` | `updates.autoCheck` | boolean | `true` or `false` (default `true`) |
| `desktop` | `supervisor.primary` | string | Id of the computer that keeps the Supervisor's history; `""` for this computer |
| `desktop` | `supervisor.agent` | string | `claude`, `codex`, or `agy` (default `claude`) — CLI running the headless Supervisor on the primary |
| `desktop` | `supervisor.model` | string | Optional model override for the Supervisor CLI; `""` for CLI default |
| `desktop` | `agents.askBeforeMessages` | boolean | `true` or `false` (default `true`) — ask in Supervisor before delivering `crewd --send` messages |
| `ios` | `display.fontSize` | integer | `8`–`22` (default `13`) |
| `ios` | `voice.voice` | string | `Puck`, `Charon`, `Kore`, `Fenrir`, `Aoede`, `Leda`, `Orus`, `Zephyr` (default `Puck`) |
| `ios` | `voice.language` | string | `""` (automatic) or BCP-47 like `en-US`, `da-DK` |
| `ios` | `supervisor.primary` | string | Id of the computer that keeps the Supervisor's history; `""` for the first computer |
| `ios` | `supervisor.agent` | string | `claude`, `codex`, or `agy` (default `claude`) — CLI running the headless Supervisor on the primary |
| `ios` | `supervisor.model` | string | Optional model override for the Supervisor CLI; `""` for CLI default |
| `ios` | `agents.askBeforeMessages` | boolean | `true` or `false` (default `true`) — ask in Supervisor before delivering `crewd --send` messages |

Secrets (`gemini.env`, `sync.json`, `id`) are intentionally stored separately and are never part of synced config files.
