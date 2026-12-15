# Crew

**One place to run Claude Code, Codex and Antigravity across your computers. One conversation to rule them all.**

Start Codex on a server to fix a flaky test. Ask Claude Code on your Mac to review a pull request. Give Antigravity a screenshot of a layout bug. Then ask Crew, by voice or text, **“Who’s waiting on me?”**

Close your laptop and the server keeps working. When Codex needs a decision, open Crew on your iPhone. You’ll see the **same live terminal** you left at your desk. Read the question, pick an answer and let Codex carry on.

[Install](#install) · [iPhone beta](#iphone-beta) · [Supervisor](#supervisor) · [Sync](#sync) · [Keyboard shortcuts](#keyboard-shortcuts) · [Website](https://crew.hudack.com/)

![Crew on Linux with four agents in the sidebar and Claude Code running tests in the selected terminal](screenshot.png)

## Keep the tools you chose

Crew runs the actual command-line agents in your login shell. Each gets its own terminal, with your accounts, configuration, tools and slash commands. Use different agents for different jobs, or run several copies of the same one.

When a new feature lands in a CLI, you can use it in Crew that day. Type `/swarm` in Antigravity to split a job across agents, or `/persistent` in the Codex CLI alpha to turn on Persistent mode on a supported model. There’s no Crew integration to wait for.

The desktop app is native to **macOS and Linux**. You can run everything locally with just Crew and your installed agents. Remote computers, voice and sync are optional.

## See what needs you

- **Click the amber count** to show only agents waiting for you. The sidebar tells you what each one needs. Green means working. A solid accent dot marks work that finished while you were away. Red flags an error or an unreachable computer.
- **Organize by computer or by task.** Keep the grouped sidebar or choose **Settings → Display → Horizontal bar**. Drag tabs from different computers next to each other. Use the command palette to jump to an agent, rename it or start another in the same folder.
- **Show an agent what broke.** Paste a screenshot or drag an image into a desktop terminal. For a remote agent, Crew transfers the image to that computer and pastes the path there.
- **Read the output yourself.** Scroll back through a long build log with a mouse or trackpad. Crew draws the terminal on the GPU and reuses unchanged rows as you scroll.

### Terminal Intelligence

A small background service called `crewd` watches each terminal on the computer where it runs. It keeps recent activity in memory, even when no window is open. You can see which agents need you without sending their output to a model.

When Crew recognizes a yes/no prompt or a numbered menu, it shows the question with its choices as buttons in the desktop Supervisor panel. You can also answer through Supervisor or tap **Review** on iPhone. Crew checks the prompt again just before sending the key. If the choices changed or someone already answered from another device, the old reply won’t go through. You can always type directly into the terminal.

[How Crew recognizes prompts and handles stale replies](docs/observer.md)

## Supervisor

**One conversation with all your agents, across all your computers.** Open Supervisor on desktop or iPhone. Type, talk, or switch between the two mid-conversation. Use `@` to pick an agent by name.

> What changed while I was out? Which agents need a decision?

> Show me the last test failure from @api.

> @website split the table into cards on mobile. Keep the desktop layout.

> Start a new Claude Code agent in `~/work/api` on devbox and call it review.

Supervisor can read live terminal screens, brief you on recent activity, start agents, give them instructions and answer recognized prompts. It can also bring an agent to the foreground or close it. It asks for confirmation before closing an agent or carrying out actions it recognizes as destructive. Check the terminal before approving a sensitive operation.

**Gemini setup and privacy.** Add your own [Gemini API key](https://aistudio.google.com/apikey) in **Settings → Voice**. The Supervisor panel uses Gemini for typed and spoken conversations. While Supervisor is active, Google can receive your messages, microphone audio when enabled, agent names, recent activity, prompts and terminal text. Use the terminals directly if you want to keep that context out of Supervisor.

<details>
<summary>Voice, language and key storage</summary>

Choose a voice, language and accent in Settings. On desktop, turn on **Headphones** when wearing them so you can interrupt Supervisor while it speaks. On speakers, Crew pauses listening during playback to avoid hearing itself.

The desktop app reads `GEMINI_API_KEY` from its environment or `~/.config/crew/gemini.env`. The iPhone app uses the Keychain. Enter the key separately on each device.

</details>

### Agents asking each other

Agents can ask each other to do things: `crewd --send website "The API returns cards now; update the layout"`. Crew teaches them the command, finds the agent on any connected computer, and types the message in once that agent is idle, saying who it's from so the agent can reply the same way.

By default each message waits for you in the Supervisor panel: **Send** or **Decline** it there. To let them through without asking, choose **Send without asking** in **Settings → Agents**. A burst of messages from one agent, or a message for an agent running without permission prompts, still waits for you.

### Codex Supervisor

Choose **Open Codex…** in the desktop Supervisor panel for this computer. To use another connected computer, open the command palette with **Ctrl+Shift+K** or **⌘K** and choose **Open Codex Supervisor on …**. Pick a computer you trust that already has a signed-in Codex CLI and the updated `crewd`. Your Codex account covers inference. No Gemini key, separate server or additional machine is required.

Try asking *“What changed since we last spoke? Check the failing build and draft a handoff to the website agent.”*

- Crew opens one persistent Codex terminal per chosen computer. Reopen it from the palette to reconnect your desktop and its connected computers to the same conversation.
- Codex can read recent activity and terminal text, which may include sensitive information. Your normal Codex provider and settings apply. Crew runs no background model loop.
- Crew shows you the target and proposed instruction or answer before sending it. Actions require an updated target daemon and an agent with permissions enabled. Review expires after 40 seconds. Check the terminal to verify the outcome.
- With the desktop disconnected, the tools can only read the host computer’s agents. The Codex conversation is separate from Gemini voice and chat.


## Install

Install and sign in to at least one CLI on the computer where you want it to run. Check that `claude`, `codex` or `agy` works in your terminal first.

```sh
git clone https://github.com/mhudack/crew.git
cd crew
```

### Linux

You’ll need C and C++17 compilers, CMake 3.21 or later, and Qt 6 with Quick, Quick Controls, WebSockets, Multimedia and Test. Crew includes libvterm.

```sh
# Arch Linux / Omarchy
sudo pacman -S --needed base-devel cmake qt6-base qt6-declarative qt6-websockets qt6-multimedia

bin/build
cmake --install build --prefix ~/.local
~/.local/bin/crew
```

### macOS

With the Xcode command line tools and Homebrew installed, run the following from the repository root.

```sh
brew install cmake qt
CMAKE_PREFIX_PATH="$(brew --prefix qt)" bin/build
cmake --install build --prefix ~/Applications
open ~/Applications/Crew.app
```

The local build uses Homebrew’s Qt. To bundle Qt for another Mac, run `bin/package-macos`. [Successful desktop builds](https://github.com/mhudack/crew/actions/workflows/test.yml) also produce a Mac archive. These builds aren’t notarized. See [the signing script](bin/sign-macos) for microphone permissions and local signing.

### Start your first agent

1. Choose **New agent**. Pick a computer, an agent and a project folder. Give it a name you’ll remember, like `api`.
2. Give it a task. Start another agent in a different project or Git worktree so they can edit independently.
3. Quit Crew and reopen it. Both terminals are still there, including their scrollback.

**Skip permissions** is a per-agent option. It persists across restarts and lets the agent act without the usual approval prompts. For Codex it also disables the sandbox. Crew marks these agents **Auto**.

## Work from another computer

Pick **New agent → Add a computer** on desktop. Choose a detected Tailscale machine, an SSH alias from `~/.ssh/config`, or a destination like `dev@my-server`. SSH must work without an interactive password prompt. Install and sign in to the agent CLIs on that machine too.

Crew installs `crewd` in `~/.local/bin` on the remote computer over SSH without sudo. It reconnects if the network drops. Run agents on an always-on machine if you want them to work while your laptop sleeps.

| Action | Effect on your agents |
| --- | --- |
| Quit Crew or disconnect from SSH | The processes keep running on their host. Reconnect to the live terminals. |
| Put your laptop to sleep | Local work pauses. Agents on other awake computers keep running. |
| Reboot the host, stop `crewd` or update the running daemon | Running processes stop. Crew remembers the agents. Claude Code and Codex can resume saved conversations when reopened. Antigravity starts a fresh conversation. |

### iPhone beta

[Request a TestFlight invite](https://github.com/mhudack) or [build the iPhone app](ios/README.md). Add the computer from desktop first so it has `crewd`. On the phone, open **This phone’s key** and follow the instructions to authorize it on that computer.

The phone connects directly over SSH, including over Tailscale. Open a running terminal, type into it, review a pending choice or talk to Supervisor. You can also start a new agent from the phone.

### Sync

Deploy the [self-hosted Crew Sync Hub](hub/README.md#deployment) on Cloudflare Workers and D1, then connect each device in **Settings → Sync**. Add a computer once and its entry appears on your other devices. Crew also syncs desktop and iPhone preferences such as text size and voice.

The hub stores the computer directory and synced preferences. Each device still needs its own SSH access. Live sessions, terminal traffic, SSH keys and Gemini keys stay out of the hub. You can skip the hub entirely and add computers by hand.

## Keyboard shortcuts

On Mac, use **⌘** in place of **Ctrl** for Crew shortcuts. **Ctrl** still goes to the terminal. Press **F1** for the full list.

| Action | Linux | macOS |
| --- | --- | --- |
| Command palette | `Ctrl+Shift+K` | `⌘K` |
| New agent | `Ctrl+Shift+N` | `⌘⇧N` |
| Find an agent | `Ctrl+Shift+F` | `⌘⇧F` |
| Jump to agent 1–9 | `Ctrl+1…9` | `⌘1…9` |
| Type to Supervisor | `Ctrl+Shift+S` | `⌘⇧S` |
| Toggle voice | `Ctrl+Shift+Space` | `⌘⇧Space` |
| Copy or paste | `Ctrl+Shift+C / V` | `⌘C / V` |
| Settings | `Ctrl+,` | `⌘,` |

<details>
<summary>More keyboard and mouse controls</summary>

In the palette, type words in any order, like `close api`. Press Tab on an agent to see its actions. In **New agent**, Shift+Tab cycles through CLIs and Tab completes a folder.

| Key | Action |
| --- | --- |
| `Ctrl+PgUp` / `Ctrl+PgDn` | Previous or next agent |
| `Ctrl+Shift+PgUp` / `Ctrl+Shift+PgDn` | Move an agent |
| `F2` or double-click | Rename |
| `Ctrl+Shift+R` / `Ctrl+Shift+W` | Restart or close the agent |
| `Enter` | Start a stopped agent |
| `Shift+PgUp` / `Shift+PgDn` | Scroll back or forward |
| `Ctrl+=` / `Ctrl+-` / `Ctrl+0` | Increase, decrease or reset text size |
| `Ctrl+\` | Toggle the sidebar |
| `Ctrl+Q` | Quit the window and leave agents running |

On Linux, select text to copy it to the primary selection and middle-click to paste. Hold Shift to select when the agent has captured the mouse.

</details>

## Configuration and development

<details>
<summary>Configure Crew from a terminal or an agent</summary>

Edit `~/.config/crew/config.json` for desktop settings and `~/.config/crew/ios.json` for iPhone settings, or use the CLI. The desktop app watches for changes. From a remote agent, `crewd` can relay settings through a connected Crew client.

```sh
crewd --config get desktop
crewd --config set desktop display.fontSize 16
crewd --config get ios
crewd --config schema
```

The [Crew configuration skill](share/agent-skills/crew/SKILL.md) documents the settings agents can change.

</details>

<details>
<summary>Install and inspect the daemon</summary>

The desktop build uses Podman when available to bundle Linux and macOS daemons for x86-64 and ARM64. Otherwise Crew can build the daemon on the remote machine with C and C++ compilers. To build it manually without Qt, run these commands in a checkout on the host.

```sh
cmake -S . -B build-daemon -DCREW_DAEMON_ONLY=ON
cmake --build build-daemon
cmake --install build-daemon --prefix ~/.local
```

Run `crewd --observe` for a snapshot of recent activity without terminal contents. On Linux, the socket normally lives at `$XDG_RUNTIME_DIR/crew/crewd.sock`. Look in `~/.config/crew/` for `crewd.log`, `sessions.json` and the desktop’s `window.json`.

**Save active work before running `crewd --stop`.** It stops every agent on that host. Reopen Crew to start the installed daemon, or run `crewd` in the foreground for troubleshooting.

</details>

- [Desktop](src/) uses C++ and Qt Quick. [The daemon](crewd/) uses POSIX and vendored libvterm. They speak a [length-prefixed CBOR protocol](docs/protocol.md).
- [Crew for iPhone](ios/) uses SwiftUI, CrewKit and SSH. Desktop and iPhone share the [Supervisor specification](share/voice/SPEC.md).
- Run [`bin/test`](bin/test) for the desktop and daemon suite, [`bin/test-ios`](bin/test-ios) for CrewKit in a Linux container, or see the [hub tests](hub/README.md#tests--typecheck).

[MIT license](LICENSE)
