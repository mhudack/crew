#include "config.h"

#include "system.h"

#include <cctype>
#include <climits>
#include <cstdlib>
#include <sys/stat.h>

namespace crewd::config {

namespace {

std::vector<std::string> splitDotted(const std::string &key) {
    std::vector<std::string> parts;
    size_t start = 0;
    while (start <= key.size()) {
        const size_t dot = key.find('.', start);
        const std::string part = dot == std::string::npos ? key.substr(start) : key.substr(start, dot - start);
        if (part.empty())
            return {};
        parts.push_back(part);
        if (dot == std::string::npos)
            break;
        start = dot + 1;
    }
    return parts;
}

Value mergeObjects(const Value &base, const Value &overrideVal) {
    if (!base.isMap())
        return overrideVal.isNull() ? base : overrideVal;
    if (!overrideVal.isMap())
        return base;
    Value out = Value::map();
    for (const auto &[k, v] : base.entries()) {
        if (overrideVal.contains(k)) {
            const Value &ov = overrideVal[k];
            out.insert(k, (v.isMap() && ov.isMap()) ? mergeObjects(v, ov) : ov);
        } else {
            out.insert(k, v);
        }
    }
    for (const auto &[k, v] : overrideVal.entries()) {
        if (!base.contains(k))
            out.insert(k, v);
    }
    return out;
}

void setPath(Value &node, const std::vector<std::string> &parts, size_t index, const Value &value) {
    if (!node.isMap())
        node = Value::map();
    const std::string &part = parts[index];
    if (index + 1 == parts.size()) {
        node.insert(part, value);
        return;
    }
    Value child = node.contains(part) && node[part].isMap() ? node[part] : Value::map();
    setPath(child, parts, index + 1, value);
    node.insert(part, std::move(child));
}

bool parseIntValue(const Value &v, int64_t *out) {
    if (v.type() == Value::Int) {
        *out = v.toInt();
        return true;
    }
    if (v.type() == Value::Double) {
        const double d = v.toDouble();
        if (double(int64_t(d)) == d) {
            *out = int64_t(d);
            return true;
        }
        return false;
    }
    if (v.isString()) {
        const std::string s = trimmed(v.toString());
        if (s.empty())
            return false;
        char *end = nullptr;
        const long long parsed = std::strtoll(s.c_str(), &end, 10);
        if (end && *end == '\0') {
            *out = int64_t(parsed);
            return true;
        }
    }
    return false;
}

bool parseDoubleValue(const Value &v, double *out) {
    if (v.type() == Value::Double) {
        *out = v.toDouble();
        return true;
    }
    if (v.type() == Value::Int) {
        *out = double(v.toInt());
        return true;
    }
    if (v.isString()) {
        const std::string s = trimmed(v.toString());
        if (s.empty())
            return false;
        char *end = nullptr;
        const double parsed = std::strtod(s.c_str(), &end);
        if (end && *end == '\0') {
            *out = parsed;
            return true;
        }
    }
    return false;
}

bool parseBoolValue(const Value &v, bool *out) {
    if (v.type() == Value::Bool) {
        *out = v.toBool();
        return true;
    }
    if (v.isString()) {
        const std::string s = lowercase(trimmed(v.toString()));
        if (s == "true" || s == "1" || s == "yes" || s == "on") {
            *out = true;
            return true;
        }
        if (s == "false" || s == "0" || s == "no" || s == "off") {
            *out = false;
            return true;
        }
    }
    return false;
}

} // namespace

const std::vector<std::string> &voices() {
    static const std::vector<std::string> list = {
        "Puck", "Charon", "Kore", "Fenrir", "Aoede", "Leda", "Orus", "Zephyr",
    };
    return list;
}

std::string canonicalVoice(const std::string &name) {
    const std::string want = lowercase(trimmed(name));
    for (const std::string &voice : voices())
        if (lowercase(voice) == want)
            return voice;
    return {};
}

std::string canonicalTabs(const std::string &mode) {
    const std::string want = lowercase(trimmed(mode));
    if (want == "vertical" || want == "horizontal")
        return want;
    return {};
}

std::string canonicalUpdateChannel(const std::string &channel) {
    const std::string want = lowercase(trimmed(channel));
    if (want == "stable" || want == "edge")
        return want;
    return {};
}

std::string canonicalSupervisorAgent(const std::string &agent) {
    const std::string want = lowercase(trimmed(agent));
    if (want == "claude" || want == "codex" || want == "agy")
        return want;
    return {};
}

bool validLanguage(const std::string &code) {
    if (code.empty())
        return true;
    const size_t dash = code.find('-');
    if (dash == std::string::npos || dash < 2 || dash > 3 || code.size() != dash + 3)
        return false;
    for (size_t i = 0; i < dash; ++i)
        if (code[i] < 'a' || code[i] > 'z')
            return false;
    for (size_t i = dash + 1; i < code.size(); ++i)
        if (code[i] < 'A' || code[i] > 'Z')
            return false;
    return true;
}

bool validTarget(const std::string &target) { return target == "desktop" || target == "ios"; }

std::string filePath(const std::string &stateDir, const std::string &target) {
    return stateDir + (target == "ios" ? "/ios.json" : "/config.json");
}

Value defaults(const std::string &target) {
    if (target == "ios") {
        return Value::map({
            {"display", Value::map({{"fontSize", int64_t(13)}})},
            {"voice", Value::map({{"voice", "Puck"}, {"language", ""}})},
            {"supervisor", Value::map({{"primary", ""}, {"agent", "claude"}, {"model", ""}})},
            {"agents", Value::map({{"askBeforeMessages", true}})},
        });
    }
    return Value::map({
        {"display", Value::map({{"fontSize", int64_t(14)}, {"scrollSpeed", 1.0}, {"tabs", "vertical"}})},
        {"voice", Value::map({{"voice", "Puck"}, {"language", ""}, {"bargeIn", false}})},
        {"updates", Value::map({{"channel", "stable"}, {"autoCheck", true}})},
        {"supervisor", Value::map({{"primary", ""}, {"agent", "claude"}, {"model", ""}})},
        {"agents", Value::map({{"askBeforeMessages", true}})},
    });
}

Value mergeDefaults(const std::string &target, const Value &raw) {
    return mergeObjects(defaults(target), raw.isMap() ? raw : Value::map());
}

Value readFile(const std::string &stateDir, const std::string &target) {
    std::string text;
    if (crewd::readFile(filePath(stateDir, target), &text)) {
        bool ok = false;
        const Value parsed = Value::fromJson(text, &ok);
        if (ok && parsed.isMap())
            return mergeDefaults(target, parsed);
    }
    return defaults(target);
}

bool writeFile(const std::string &stateDir, const std::string &target, const Value &doc, std::string *error) {
    const std::string path = filePath(stateDir, target);
    if (!makePath(parentPath(path))) {
        if (error)
            *error = "couldn't create config directory";
        return false;
    }
    const Value merged = mergeDefaults(target, doc);
    if (!writeFileAtomically(path, merged.toJson() + "\n")) {
        if (error)
            *error = "couldn't write " + path;
        return false;
    }
    ::chmod(path.c_str(), 0644);
    return true;
}

bool getKey(const Value &doc, const std::string &dottedKey, Value *out) {
    const std::vector<std::string> parts = splitDotted(dottedKey);
    if (parts.empty())
        return false;
    const Value *cur = &doc;
    for (const std::string &part : parts) {
        if (!cur->isMap() || !cur->contains(part))
            return false;
        cur = &(*cur)[part];
    }
    if (out)
        *out = *cur;
    return true;
}

bool setKey(const std::string &target, Value &doc, const std::string &dottedKey, const Value &value,
            std::string *error) {
    if (!validTarget(target)) {
        if (error)
            *error = "target must be 'desktop' or 'ios'";
        return false;
    }
    const std::vector<std::string> parts = splitDotted(dottedKey);
    if (parts.empty()) {
        if (error)
            *error = "invalid config key";
        return false;
    }
    doc = mergeDefaults(target, doc);
    Value normalized = value;

    if (dottedKey == "display.fontSize") {
        int64_t size = 0;
        const int64_t minSize = target == "ios" ? 8 : 9;
        const int64_t maxSize = target == "ios" ? 22 : 32;
        if (!parseIntValue(value, &size) || size < minSize || size > maxSize) {
            if (error)
                *error = "display.fontSize must be an integer between " + std::to_string(minSize) + " and "
                       + std::to_string(maxSize);
            return false;
        }
        normalized = Value(size);
    } else if (dottedKey == "display.scrollSpeed") {
        double speed = 0.0;
        if (!parseDoubleValue(value, &speed) || speed < 0.25 || speed > 5.0) {
            if (error)
                *error = "display.scrollSpeed must be a number between 0.25 and 5.0";
            return false;
        }
        normalized = Value(speed);
    } else if (dottedKey == "display.tabs") {
        if (target != "desktop") {
            if (error)
                *error = "display.tabs is only valid for desktop config";
            return false;
        }
        const std::string canonical = value.isString() ? canonicalTabs(value.toString()) : std::string();
        if (canonical.empty()) {
            if (error)
                *error = "display.tabs must be 'vertical' or 'horizontal'";
            return false;
        }
        normalized = Value(canonical);
    } else if (dottedKey == "voice.voice") {
        const std::string canonical = value.isString() ? canonicalVoice(value.toString()) : std::string();
        if (canonical.empty()) {
            if (error)
                *error = "voice.voice must be one of: Puck, Charon, Kore, Fenrir, Aoede, Leda, Orus, Zephyr";
            return false;
        }
        normalized = Value(canonical);
    } else if (dottedKey == "voice.language") {
        if (!value.isString()) {
            if (error)
                *error = "voice.language must be empty (automatic) or a BCP-47 code like en-US or da-DK";
            return false;
        }
        const std::string code = trimmed(value.toString());
        if (!validLanguage(code)) {
            if (error)
                *error = "voice.language must be empty (automatic) or a BCP-47 code like en-US or da-DK";
            return false;
        }
        normalized = Value(code);
    } else if (dottedKey == "supervisor.primary") {
        // A computer's id from the synced list, or empty for this computer
        // (on a phone, the first in the list).
        if (!value.isString() || trimmed(value.toString()).size() > 128) {
            if (error)
                *error = "supervisor.primary must be a computer id from the synced list, or empty for this computer";
            return false;
        }
        normalized = Value(trimmed(value.toString()));
    } else if (dottedKey == "supervisor.agent") {
        const std::string canonical = value.isString() ? canonicalSupervisorAgent(value.toString()) : std::string();
        if (canonical.empty()) {
            if (error)
                *error = "supervisor.agent must be 'claude', 'codex', or 'agy'";
            return false;
        }
        normalized = Value(canonical);
    } else if (dottedKey == "supervisor.model") {
        if (!value.isString() || trimmed(value.toString()).size() > 128) {
            if (error)
                *error = "supervisor.model must be a model name (up to 128 chars) or empty for CLI default";
            return false;
        }
        normalized = Value(trimmed(value.toString()));
    } else if (dottedKey == "voice.bargeIn") {
        bool flag = false;
        if (!parseBoolValue(value, &flag)) {
            if (error)
                *error = "voice.bargeIn must be true or false";
            return false;
        }
        normalized = Value(flag);
    } else if (dottedKey == "updates.channel") {
        if (target != "desktop") {
            if (error)
                *error = "updates.channel is only valid for desktop config";
            return false;
        }
        const std::string canonical = value.isString() ? canonicalUpdateChannel(value.toString()) : std::string();
        if (canonical.empty()) {
            if (error)
                *error = "updates.channel must be 'stable' or 'edge'";
            return false;
        }
        normalized = Value(canonical);
    } else if (dottedKey == "updates.autoCheck") {
        if (target != "desktop") {
            if (error)
                *error = "updates.autoCheck is only valid for desktop config";
            return false;
        }
        bool flag = true;
        if (!parseBoolValue(value, &flag)) {
            if (error)
                *error = "updates.autoCheck must be true or false";
            return false;
        }
        normalized = Value(flag);
    } else if (dottedKey == "agents.askBeforeMessages") {
        bool flag = true;
        if (!parseBoolValue(value, &flag)) {
            if (error)
                *error = "agents.askBeforeMessages must be true or false";
            return false;
        }
        normalized = Value(flag);
    }

    setPath(doc, parts, 0, normalized);
    return true;
}

Value parseCliValue(const std::string &raw) {
    const std::string t = trimmed(raw);
    if (t.empty())
        return Value(std::string());
    if (t == "true")
        return Value(true);
    if (t == "false")
        return Value(false);
    if (t == "null")
        return Value(nullptr);
    // Explicit JSON object, array, or quoted string.
    if (t.front() == '{' || t.front() == '[' || t.front() == '"') {
        bool ok = false;
        Value parsed = Value::fromJson(t, &ok);
        if (ok)
            return parsed;
    }
    // Plain integer or decimal number.
    char *end = nullptr;
    const long long num = std::strtoll(t.c_str(), &end, 10);
    if (end && *end == '\0')
        return Value(int64_t(num));
    end = nullptr;
    const double d = std::strtod(t.c_str(), &end);
    if (end && *end == '\0')
        return Value(d);
    return Value(raw);
}

Value schema() {
    return Value::map({
        {"targets", Value::strings({"desktop", "ios"})},
        {"desktop", Value::map({
            {"file", "config.json"},
            {"keys", Value::map({
                {"display.fontSize", Value::map({{"type", "integer"}, {"min", int64_t(9)}, {"max", int64_t(32)}, {"default", int64_t(14)}})},
                {"display.scrollSpeed", Value::map({{"type", "number"}, {"min", 0.25}, {"max", 5.0}, {"default", 1.0}})},
                {"display.tabs", Value::map({{"type", "string"}, {"enum", Value::strings({"vertical", "horizontal"})}, {"default", "vertical"}})},
                {"voice.voice", Value::map({{"type", "string"}, {"enum", Value::strings(voices())}, {"default", "Puck"}})},
                {"voice.language", Value::map({{"type", "string"}, {"default", ""}, {"description", "Empty for automatic, or BCP-47 like en-US or da-DK"}})},
                {"voice.bargeIn", Value::map({{"type", "boolean"}, {"default", false}})},
                {"updates.channel", Value::map({{"type", "string"}, {"enum", Value::strings({"stable", "edge"})}, {"default", "stable"}})},
                {"updates.autoCheck", Value::map({{"type", "boolean"}, {"default", true}})},
                {"supervisor.primary", Value::map({{"type", "string"}, {"default", ""}, {"description", "Id of the computer that keeps the Supervisor's history, or empty for this computer"}})},
                {"supervisor.agent", Value::map({{"type", "string"}, {"enum", Value::strings({"claude", "codex", "agy"})}, {"default", "claude"}, {"description", "CLI running the headless Supervisor on the primary computer"}})},
                {"supervisor.model", Value::map({{"type", "string"}, {"default", ""}, {"description", "Optional model override for the Supervisor CLI, or empty for CLI default"}})},
                {"agents.askBeforeMessages", Value::map({{"type", "boolean"}, {"default", true}, {"description", "Ask for approval in Supervisor before delivering crewd --send messages between agents"}})},
            })},
        })},
        {"ios", Value::map({
            {"file", "ios.json"},
            {"keys", Value::map({
                {"display.fontSize", Value::map({{"type", "integer"}, {"min", int64_t(8)}, {"max", int64_t(22)}, {"default", int64_t(13)}})},
                {"voice.voice", Value::map({{"type", "string"}, {"enum", Value::strings(voices())}, {"default", "Puck"}})},
                {"voice.language", Value::map({{"type", "string"}, {"default", ""}, {"description", "Empty for automatic, or BCP-47 like en-US or da-DK"}})},
                {"supervisor.primary", Value::map({{"type", "string"}, {"default", ""}, {"description", "Id of the computer that keeps the Supervisor's history, or empty for the first computer"}})},
                {"supervisor.agent", Value::map({{"type", "string"}, {"enum", Value::strings({"claude", "codex", "agy"})}, {"default", "claude"}, {"description", "CLI running the headless Supervisor on the primary computer"}})},
                {"supervisor.model", Value::map({{"type", "string"}, {"default", ""}, {"description", "Optional model override for the Supervisor CLI, or empty for CLI default"}})},
                {"agents.askBeforeMessages", Value::map({{"type", "boolean"}, {"default", true}, {"description", "Ask for approval in Supervisor before delivering crewd --send messages between agents"}})},
            })},
        })},
    });
}

const char *agentSkillMarkdown() {
    return R"(---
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
)";
}

void installAgentSkill(const std::string &homeDir) {
    if (homeDir.empty())
        return;
    const std::string skillDir = homeDir + "/.agents/skills/crew";
    struct stat st{};
    if (::lstat(skillDir.c_str(), &st) == 0 && S_ISLNK(st.st_mode))
        return; // Respect user-managed symlink.
    if (!makePath(skillDir))
        return;
    const std::string skillPath = skillDir + "/SKILL.md";
    const std::string desired = agentSkillMarkdown();
    std::string current;
    if (crewd::readFile(skillPath, &current) && current == desired)
        return;
    if (writeFileAtomically(skillPath, desired))
        ::chmod(skillPath.c_str(), 0644);
}

void installAgyHook(const std::string &homeDir) {
    if (homeDir.empty())
        return;
    const std::string geminiDir = homeDir + "/.gemini";
    if (!isDirectory(geminiDir) && findExecutable("agy").empty())
        return;
    const std::string hooksPath = geminiDir + "/config/hooks.json";
    struct stat st{};
    const bool hadFile = ::lstat(hooksPath.c_str(), &st) == 0;
    if (hadFile && S_ISLNK(st.st_mode))
        return; // Respect user-managed symlink.

    Value root = Value::map();
    if (hadFile) {
        std::string current;
        if (!crewd::readFile(hooksPath, &current))
            return;
        if (!trimmed(current).empty()) {
            bool ok = false;
            Value parsed = Value::fromJson(current, &ok);
            if (!ok || !parsed.isMap())
                return; // Never clobber malformed user config.
            root = std::move(parsed);
        }
    }

    const std::string cmd =
        "if [ -n \"${CREW_HOOK:-}\" ] && [ -x \"${CREW_HOOK:-}\" ]; then \"$CREW_HOOK\" --hook-agy; else printf '{}\\n'; fi";
    const auto handler = [&] {
        return Value::array({Value::map({{"type", "command"}, {"command", cmd}, {"timeout", int64_t(5)}})});
    };
    const Value desiredCrew = Value::map({{"SessionStart", handler()}, {"PreInvocation", handler()}});
    if (root.contains("crew") && root["crew"].toCompactJson() == desiredCrew.toCompactJson())
        return;

    root.insert("crew", desiredCrew);
    if (!makePath(parentPath(hooksPath)))
        return;
    if (writeFileAtomically(hooksPath, root.toJson() + "\n"))
        ::chmod(hooksPath.c_str(), hadFile ? (st.st_mode & 0777) : 0644);
}

} // namespace crewd::config
