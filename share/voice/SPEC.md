# Voice supervisor: shared spec

One spoken conversation that supervises every agent Crew can see, on every
computer. The same behaviour is built twice: in the desktop window (C++/Qt,
`src/`) and in the iPhone app (Swift, `ios/`). This file, `prompt.md` and
`cases.json` are the contract between them; change all three together.

Decision (2026-12-12): design A, a single Gemini Live session that hears,
decides, calls Crew's tools and speaks. Evaluation in `research/voice/`. The setup, tool declarations, announcement
and confirmed-answer flow below were checked against the live model
(`research/voice/raw.py`).

## Where it runs

- **Headless Supervisor on primary `crewd` (`welcome.supervisor: true`, current default):**
  Reasoning and tool execution run in one headless CLI agent (`claude`, `codex`,
  or `agy`) hosted by the primary computer's `crewd`, restricted to Crew's fleet
  tools via `crewd --mcp`.
  - **Typed messages:** Posted directly to the primary `crewd`'s shared stream
    (`stream_post` with `kind: "you"`). When voice is off, no Gemini API key is
    required; replies stream back as `r/<turnKey>` entries to every window and
    iPhone. When voice is on while bridged, typed messages still go ONLY to the
    headless Supervisor and stateless TTS reads the Supervisor's exact final
    reply aloud.
  - **Voice (pure I/O: Gemini Live STT + stateless TTS):** The headless CLI
    Supervisor is the sole reasoning and text-generation system; the voice layer
    performs zero interpretation or rewriting.
    - **Input (STT):** Gemini Live (`models/gemini-4-live`) runs with **no
      tools**, a silent-transcriber system instruction, server-side VAD
      (`automaticActivityDetection`), and `inputAudioTranscription` with
      `customVocabulary` (every agent, folder, and computer name). All audio or
      text emitted by Gemini Live is ignored and never played. When the user
      finishes speaking (`turnComplete`, or a 250 ms settle window if Gemini
      starts a discarded turn), the **raw `inputTranscription` text** is posted
      verbatim as `kind: "you"` to the primary stream.
    - **Output (Stateless TTS):** Once the headless Supervisor posts its final
      `r/<turnKey>` reply (`status: "done"` or `"error"`), the app sends that
      exact reply text to stateless streaming TTS
      (`models/gemini-3.8-flash-lite-tts:streamGenerateContent?alt=sse`,
      `responseModalities: ["AUDIO"]`, `speechConfig.voiceConfig.prebuiltVoiceConfig.voiceName`)
      and streams the returned 24 kHz mono s16le PCM directly to the speaker.
      Voice and text are two outputs of the exact same Supervisor reply; barge-in
      (`inputTranscription` or `interrupted`) cancels in-flight TTS and flushes
      playback immediately. If bridge availability changes while a Live session
      is open, the client drops its resumption handle and reconnects so setup
      always matches the active mode.
- **Standalone Gemini fallback (older primary `crewd` without `welcome.supervisor`):**
  Both apps retain the full client-side Gemini Live + SSE typed mode specified
  below so older daemons continue to work seamlessly.

## Connection

- `wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?key=<KEY>`
  (or header `x-goog-api-key: <KEY>`). Send JSON as text frames; the server
  replies with JSON in **binary** frames, so accept both.
- Model `models/gemini-4-live`. Voice configurable, default `Puck`.
- The key is the person's own (opt-in). Desktop: `GEMINI_API_KEY` in the
  environment, else `GEMINI_API_KEY=` line in `~/.config/crew/gemini.env`
  (use `QStandardPaths::GenericConfigLocation` + `crew/gemini.env`). iPhone:
  pasted into Settings, stored in the Keychain. Never log it.

### Setup (first message)

```json
{"setup": {
  "model": "models/gemini-4-live",
  "generationConfig": {"responseModalities": ["AUDIO"],
    "thinkingConfig": {"thinkingLevel": "MINIMAL"},
    "speechConfig": {"voiceConfig": {"prebuiltVoiceConfig": {"voiceName": "Puck"}}}},
  "realtimeInputConfig": {"automaticActivityDetection": {
    "startOfSpeechSensitivity": "START_SENSITIVITY_HIGH",
    "endOfSpeechSensitivity": "END_SENSITIVITY_HIGH",
    "silenceDurationMs": 350
  }},
  "systemInstruction": {"parts": [{"text": "<prompt.md>\n\n<agent roster, see below>"}]},
  "tools": [{"functionDeclarations": [ …the nine tools below, each with "behavior": "NON_BLOCKING"… ]}],
  "inputAudioTranscription": {"customVocabulary": ["crew", "auneme", …]},
  "outputAudioTranscription": {},
  "sessionResumption": {},
  "contextWindowCompression": {"slidingWindow": {}}
}}
```

Always set the language: `generationConfig.speechConfig.languageCode` and
`inputAudioTranscription.languageCodes: [<same>]`: the one the person chose
in settings, else the device's preferred language as BCP-47 (`en-US` when unknown; not its region, or
American English on a device in the UK comes out British), and add a last
line to the system instruction: `Always speak English (en-US), and expect the person to speak
it too.` Left to guess from a quiet microphone, the model has answered in
Korean.

Wait for `{"setupComplete": {}}` before sending audio.

Roster appended to the system instruction, refreshed on reconnect:
`Agents right now: crew (Claude Code, ~/Work/crew, on omarchy): working; auneme (Codex, …): needs you: "Allow Bash(rm -rf build)?"`.

Vocabulary (`customVocabulary`, keep ≤100): every agent name, folder
basename and computer name. Tested: names are what speech recognition gets
wrong without it ("Aonim", "Morris", "socks").

### Audio in

16 kHz, mono, signed 16-bit little-endian PCM, chunks of 20–100 ms:

```json
{"realtimeInput": {"audio": {"mimeType": "audio/pcm;rate=16000", "data": "<base64>"}}}
```

Automatic voice activity detection stays on (the default): the person just
talks. On mute or pause send `{"realtimeInput": {"audioStreamEnd": true}}`.

### Server messages

- `serverContent.modelTurn.parts[].inlineData` with `mimeType`
  `audio/pcm;rate=24000`: play it (24 kHz mono s16le), queued in order.
- `serverContent.outputTranscription.text`: what the supervisor is saying.
  Append to the transcript.
- `serverContent.inputTranscription.text`: what the person said. Append.
- `serverContent.interrupted: true`: the person talked over it. Stop
  playback at once and drop queued audio.
- `serverContent.turnComplete` / `generationComplete`: turn ended.
- `toolCall.functionCalls[]` `{id, name, args}`: run the tool, reply with
  `{"toolResponse": {"functionResponses": [{"id", "name", "response": {…}, "scheduling": "WHEN_IDLE"}]}}`.
- `toolCallCancellation.ids[]`: drop those calls if not yet done.
- `sessionResumptionUpdate.newHandle` (when `resumable`): keep the latest.
- `goAway`: the server will close soon. Reconnect with
  `"sessionResumption": {"handle": "<latest>"}` in setup, then carry on
  streaming. Do the same on any unexpected close (back off 1, 2, 4… s, max 30).
- Empty `{}` messages happen; ignore them.

The reply to a tool call arrives as a new turn after the `toolResponse`; don't
treat the `turnComplete` before it as the end of the exchange.

## Tools

All take agent references as spoken: resolve them with the matching rules
below. On no match return `{"error": "no agent called X", "agents": [names]}`;
on ambiguity `{"error": "which one?", "candidates": ["monorepo on omarchy", "monorepo on devbox"]}`.

1. `list_agents()` → `{"agents": [{"name", "agent" ("Claude Code"|"Codex"|"agy"), "folder", "computer", "state", "question"?, "focused": bool, "screen_tail"?: "<last ~8 non-blank lines when already cached locally>"}], "computers": [{"name", "connected": bool, "recent": [paths]}]}`.
   `state` is one of `needs you`, `working`, `done`, `idle`, `not started`,
   `exited`, `unreachable`, from the session's phase/activity. `question` is
   the activity message when it needs you. `screen_tail` is populated
   synchronously from already-attached screens (zero RPC overhead) so status
   briefings rarely need a follow-up `read`.
2. `read(agent, lines?)` → `{"name", "state", "question"?, "screen": "<last N non-blank lines of the visible screen, default 40, max 120, right-trimmed>"}`.
3. `say(agent, text)` → types `text` into the agent as a bracketed paste
   (`ESC[200~ … ESC[201~` when the terminal has bracketed paste on, else
   plain), then Enter (`\r`) as a separate write. Refuses with
   `{"needs_confirmation": true, "readback": "…"}` if `text` is destructive
   (below) and `confirmed` isn't true. Returns `{"ok": true}`.
4. `answer(agent?, request, choice, confirmed?)` submits one offered option.
   Take the request ID and choices from the same `observation.request` in
   `read` or `list_agents`. Read back destructive choices first. Missing,
   changed or unsupported prompts require manual review. Never retry an
   ambiguous submission. Success means input was submitted, not completed.
5. `focus(agent)` → shows that agent (desktop: makes it current; iPhone:
   navigates to it). Returns `{"ok": true}`.
6. `close(agent, confirmed?)` → stops the agent and takes it off the list.
   Always destructive: unless `confirmed` is true, close nothing and return
   `{"needs_confirmation": true, "readback": "Close <name> on <computer>? It stops the agent and takes it off the list."}`.
   Returns `{"ok": true}`.
7. `create(agent, folder?, computer?, name?, skip_permissions?, confirmed?)` →
   starts a new agent (`claude`, `codex`, or `agy`) in `folder` on `computer`
   (omitted: focused agent's computer if connected, else the only connected
   computer). Bare project names in `folder` match against that computer's
   `recent` folders; empty is home. If `skip_permissions` is true and
   `confirmed` isn't true, start nothing and return
   `{"needs_confirmation": true, "readback": "Start <Agent> in <folder> on <computer> with permission prompts off?"}`.
   Returns `{"ok": true, "name", "agent", "folder", "computer"}`.
8. `config(action, target?, key?, value?)` → reads (`action: "get"`) or updates
   (`action: "set"`) Crew's flat configuration for `desktop`, `ios`, or `all`
   (get only). Keys are dotted paths like `display.fontSize`, `voice.voice`,
   `voice.language`, or `voice.bargeIn`. Changes apply live and sync through
   the Hub. Returns `{"ok": true, "config" | "value": ...}` or `{"error": "..."}`.
9. `notify_user(message, title?, target?)` → sends a push notification to the
   user's desktop and/or phone (`target`: `all` default, `desktop`, or `phone`).
   Use sparingly — ONLY when the user explicitly asked to be notified.
   Returns `{"ok": true, "id", "target", ...}` or `{"error": "..."}`.

Declarations, given to the model verbatim (both apps):

```json
[
 {"name": "list_agents", "behavior": "NON_BLOCKING", "description": "List every agent Crew can see, on every computer, with its state and any question it's waiting on, plus connected computers and their recent folders.", "parameters": {"type": "OBJECT", "properties": {}}},
 {"name": "read", "behavior": "NON_BLOCKING", "description": "Read the end of an agent's terminal screen, to see what it is doing or asking.", "parameters": {"type": "OBJECT", "properties": {"agent": {"type": "STRING", "description": "The agent, as the person said it."}, "lines": {"type": "INTEGER", "description": "How many lines from the bottom, default 40."}}, "required": ["agent"]}},
 {"name": "say", "behavior": "NON_BLOCKING", "description": "Send an instruction or message to an agent, as if typed and submitted.", "parameters": {"type": "OBJECT", "properties": {"agent": {"type": "STRING"}, "text": {"type": "STRING", "description": "What to send, in the person's words."}, "confirmed": {"type": "BOOLEAN", "description": "True only after the person said yes to your read-back of a destructive instruction."}}, "required": ["agent", "text"]}},
 {"name": "answer", "behavior": "NON_BLOCKING", "description": "Answer the question or permission prompt an agent is waiting on.", "parameters": {"type": "OBJECT", "properties": {"agent": {"type": "STRING", "description": "Omit for the agent that asked most recently."}, "request": {"type": "STRING", "description": "Exact observation.request.id returned by read or list_agents for the question the user answered."}, "choice": {"type": "STRING", "description": "An offered choice from observation.request.choices. Never infer a number."}, "confirmed": {"type": "BOOLEAN", "description": "True only after the person said yes to your read-back of a destructive action."}}, "required": ["request", "choice"]}},
 {"name": "focus", "behavior": "NON_BLOCKING", "description": "Show an agent on screen; it becomes the one 'it' refers to.", "parameters": {"type": "OBJECT", "properties": {"agent": {"type": "STRING"}}, "required": ["agent"]}},
 {"name": "close", "behavior": "NON_BLOCKING", "description": "Close an agent: stop it and take it off the list. Always read it back and wait for a yes first.", "parameters": {"type": "OBJECT", "properties": {"agent": {"type": "STRING"}, "confirmed": {"type": "BOOLEAN", "description": "True only after the person said yes to your read-back."}}, "required": ["agent"]}},
 {"name": "create", "behavior": "NON_BLOCKING", "description": "Start a new agent (claude, codex, or agy) in a folder on a computer.", "parameters": {"type": "OBJECT", "properties": {"agent": {"type": "STRING", "description": "claude (Claude Code), codex (Codex), or agy (Antigravity)."}, "folder": {"type": "STRING", "description": "Folder path on that computer (e.g. ~/Work/crew), or a project name from its recent folders; empty for home."}, "computer": {"type": "STRING", "description": "Computer name; omit to use the focused or only connected computer."}, "name": {"type": "STRING", "description": "Optional display name for the agent; defaults to the folder's name."}, "skip_permissions": {"type": "BOOLEAN", "description": "Run without permission prompts. Only set true after the person confirms your read-back."}, "confirmed": {"type": "BOOLEAN", "description": "True only after the person said yes to your read-back of starting with skip_permissions."}}, "required": ["agent"]}},
 {"name": "config", "behavior": "NON_BLOCKING", "description": "Read or update Crew configuration for desktop or ios (e.g. display.fontSize, voice.voice, voice.language, voice.bargeIn). Changes apply live and sync across devices.", "parameters": {"type": "OBJECT", "properties": {"action": {"type": "STRING", "description": "get or set."}, "target": {"type": "STRING", "description": "desktop, ios, or all (for get)."}, "key": {"type": "STRING", "description": "Dotted setting key such as display.fontSize, voice.voice, voice.language, or voice.bargeIn."}, "value": {"type": "STRING", "description": "New value when action is set (e.g. 16, Kore, da-DK, true)."}}, "required": ["action"]}},
 {"name": "notify_user", "behavior": "NON_BLOCKING", "description": "Send a push notification to the user's desktop and/or phone. Use SPARINGLY — ONLY when the user explicitly asked to be notified (for example, 'ping me when this finishes'). Never send unsolicited notifications.", "parameters": {"type": "OBJECT", "properties": {"message": {"type": "STRING", "description": "Short, self-contained notification body (1-2 sentences)."}, "title": {"type": "STRING", "description": "Optional concise title; defaults to 'Crew Supervisor'."}, "target": {"type": "STRING", "description": "Where to deliver: all (default), desktop, or phone."}}, "required": ["message"]}}
]
```

### Matching spoken names

Normalise: lowercase, drop a leading "the" and trailing " agent", remove
spaces, hyphens, underscores and dots. Then, in order:
1. exact id;
2. `name@computer` or `name on computer`: match both parts;
3. normalised equality with the agent's name or folder basename;
4. the same after dropping a trailing `s` on either side;
5. edit distance ≤ 2 on normalised names of length ≥ 5 (≤ 1 if shorter).
At the first step with any hit: one hit → it; several → ambiguous. `cases.json`
`match` must pass.

### Destructive

Case-insensitive, on the command or question text: `rm ` with `-r`, `-f` or
`-rf`/`-fr`; `push` with `--force`, `-f` or `--force-with-lease`;
`reset --hard`; `clean -f…`; `branch -D`; `drop (table|database|schema)`;
`delete` / `destroy` / `truncate` as a word in kubectl/terraform/SQL or alone
at the start; `overwrite`; `npm publish` / `cargo publish` / `twine upload`.
`cases.json` `destructive` must pass. False positives are fine (one extra
read-back); false negatives aren't.

## Typed messages

The person can type to the supervisor as well as talk, in the same session;
voice is a mode of it, not the whole of it.

- **When voice is off:** typed turns stream over HTTPS SSE against a fast text
  model (`models/gemini-3.5-flash-lite:streamGenerateContent?alt=sse`,
  `thinkingConfig.thinkingLevel: "MINIMAL"`, same nine tool declarations
  without Live-only `"behavior": "NON_BLOCKING"`), refreshing the agent roster
  in `systemInstruction` on every turn so replies complete in ~1 s instead of
  being paced at 1× spoken audio speed. Recent transcript turns carry over
  when switching between typed and voice modes.
- **When voice is on (or Live fallback):** a typed message goes as a Live turn
  of its own:

```json
{"clientContent": {"turns": [{"role": "user", "parts": [{"text": "Close @hetzner"}]}], "turnComplete": true}}
```

`@name` mentions an agent. When the text has any, add a last line naming
each one found, so a name with spaces or a near-miss can't be misread:
`[crew] @hetzner is the agent Hetzner (Claude Code, ~, on hetzner).` A mention
is the longest agent name right after the `@` (case ignored), else the word
after it matched as a spoken name is. Screen attachment on typed sends uses a
150 ms timeout so slow remote reads never block dispatch.

## Announcements and screen awareness

Watch every session's state and rendered output:

- **Announcements:** When an agent enters `needs you`, or goes from `working` to
  `done`, queue an announcement.
  - **Voice on (Live):** Deliver it when the supervisor is not speaking and the
    person hasn't spoken for 1.5 s, attaching the last ~25 non-blank lines of
    that agent's screen (via `crewd` `peek` or local scrollback + screen) so the
    supervisor immediately knows what finished or what choices are shown. When a
    fresh voice session connects and any agent is already in `needs you`, seed
    an announcement for it immediately so waiting agents are never missed.
  - **Voice off (typed panel open or active chat):** Immediately post the
    concise notice line into the transcript; for `needs you`, also peek the
    screen tail (150 ms timeout) and run a fast streaming text summary so the
    supervisor proactively surfaces the prompt and choices without opening a
    Live WebSocket. Opening the panel also posts notices for any already-waiting
    agents not yet noticed.

  ```json
  {"clientContent": {"turns": [{"role": "user", "parts": [{"text": "[crew] auneme needs you: Allow Bash(rm -rf build)?\n\n[crew] Current screen of auneme (on omarchy):\n..."}]}], "turnComplete": true}}
  ```

  `needs you` goes before `done`. Collapse repeats for the same agent. Don't
  announce the agent the person is talking to right then about a change their
  own instruction just caused within 3 s (they know).
- **User turn context:** When the person types a message, attach the last ~30
  non-blank lines of the `@mentioned` (or focused) agent's screen if it changed
  since last sent (bounded by a 150 ms screen-read timeout).
- **Silent debounced screen updates:** While the Live session is active, watch
  the focused agent and any agent recently acted on. After rendered output
  settles for ~2.5 s (or ~0.3 s after switching focus), send a bounded screen
  tail (up to 15 lines / ~1,200 chars) with `"turnComplete": false` so the
  supervisor stays current without speaking unprompted. Throttle repeated
  silent pushes for the same agent (10 s cooldown, max 3 pushes between user
  turns) so long builds don't bloat the Live context window.

## States the UI shows

`off` → `connecting` → `listening` ⇄ `speaking` (supervisor audio playing) /
`thinking` (tool running or waiting for a reply), plus `error: <reason>`
(no key, bad key, no mic permission, network). Mute keeps the session but
stops sending audio.

## Audio routes

- **iPhone:** `AVAudioSession` category `.playAndRecord`, mode `.voiceChat`
  (echo cancellation), options `.allowBluetoothHFP`, `.allowBluetoothA2DP`,
  `.defaultToSpeaker`; `UIBackgroundModes: audio` so it keeps going when
  locked. Resample to 16 kHz with `AVAudioConverter`. Handle route changes and
  interruptions (calls): pause, then resume.
- **Desktop:** Qt Multimedia `QAudioSource` (16 kHz mono Int16, or convert)
  and `QAudioSink` (24 kHz). No echo cancellation in Qt: while the supervisor
  is speaking, don't send mic audio unless "barge-in" is on (default off on
  speakers; headphones users turn it on). Qt WebSockets for the connection.

## Testing without a microphone

Both apps accept a WAV file in place of the mic (desktop: env
`CREW_VOICE_INPUT=/path/file.wav`; iPhone: a debug-only launch argument),
streamed in real time, so the whole loop can be exercised against the real
model with a recording. Unit tests use a fake server, not the network.
