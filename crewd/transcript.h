#pragma once

#include "value.h"

#include <cstdint>
#include <deque>
#include <string>
#include <vector>

namespace crewd {

// Tails an agent's on-disk JSONL transcript (Claude Code, Codex, or
// Antigravity) and normalizes it into a bounded, uniform sequence of items
// suitable for non-terminal mobile/desktop session views.
//
// Plain C++17 + POSIX only; zero external dependencies, macOS + Linux safe.
class TranscriptStream {
public:
    struct Config {
        std::string agent;         // "claude", "codex", or "agy"
        std::string directory;     // agent's working directory
        std::string conversation;  // agent conversation/session id (may be empty initially)
        std::string terminalId;    // fallback Claude session id when conversation is empty
        std::string homeDir;       // user's home directory
        std::string claudeHome;    // override for ~/.claude (CLAUDE_CONFIG_DIR)
        std::vector<std::string> codexFolders; // e.g. ~/.codex/sessions, ~/.codex/archived_sessions
        std::string agyDataDir;    // e.g. ~/.gemini/antigravity-cli
        int maxItems = 250;
    };

    struct PollResult {
        bool changed = false;
        bool reset = false;
        bool available = false;
        std::string source;
        Value::List added;
    };

    explicit TranscriptStream(Config config);

    void setConversation(const std::string &conversation);
    void setMaxItems(int maxItems);

    bool available() const { return m_available; }
    const std::string &source() const { return m_source; }
    const std::string &resolvedPath() const { return m_path; }

    // Checks the backing file for new complete JSONL lines and normalizes them.
    PollResult poll();

    // Returns a `transcript_snapshot` payload map (without `t` / `id`).
    Value snapshotData(int limit) const;

    // Directly parse a block of JSONL text for unit tests or offline inspection.
    static Value::List parseText(const std::string &agent, const std::string &text, int maxItems = 250);

private:
    bool resolvePath();
    void resetState();
    void feedLine(const std::string &line, Value::List *out);
    void parseClaude(const Value &obj, Value::List *out);
    void parseCodex(const Value &obj, Value::List *out);
    void parseAgy(const Value &obj, Value::List *out);
    void appendItem(Value item, Value::List *out);

    Config m_config;
    std::string m_source;
    std::string m_path;
    bool m_available = false;
    int64_t m_offset = 0;
    int64_t m_lastMtime = -1;
    int64_t m_lastSize = -1;
    int64_t m_seq = 0;
    std::string m_lastUserText;
    // FIFO queue of synthetic tool call ids + names for Agy GENERIC tool results.
    std::deque<std::pair<std::string, std::string>> m_pendingAgyTools;
    std::deque<Value> m_items;
};

} // namespace crewd
