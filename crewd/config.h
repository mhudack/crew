#pragma once

#include <string>
#include <vector>

#include "value.h"

namespace crewd::config {

// Returns true for "desktop" or "ios".
bool validTarget(const std::string &target);

// Flat file path inside stateDir: config.json for "desktop", ios.json for "ios".
std::string filePath(const std::string &stateDir, const std::string &target);

// Default configuration object for a target ("desktop" or "ios").
Value defaults(const std::string &target);

// Merges missing defaults into `raw` while preserving all existing and unknown keys.
Value mergeDefaults(const std::string &target, const Value &raw);

// Reads the target's flat JSON file from `stateDir` (merged with defaults).
Value readFile(const std::string &stateDir, const std::string &target);

// Atomically writes the target's flat JSON file inside `stateDir` (0644).
bool writeFile(const std::string &stateDir, const std::string &target, const Value &doc,
               std::string *error = nullptr);

// Reads a dotted key (e.g. "display.fontSize") from a config map.
bool getKey(const Value &doc, const std::string &dottedKey, Value *out);

// Validates and updates a dotted key in `doc`, preserving sibling and unknown keys.
bool setKey(const std::string &target, Value &doc, const std::string &dottedKey, const Value &value,
            std::string *error = nullptr);

// Parses a CLI value string ("16", "true", "false", JSON, or plain string).
Value parseCliValue(const std::string &raw);

// Machine-readable schema of targets, keys, types, ranges, and allowed values.
Value schema();

// Allowed Gemini Live voice names (shared across desktop and iOS).
const std::vector<std::string> &voices();

// Canonical voice name if valid (case-insensitive), or empty string.
std::string canonicalVoice(const std::string &name);

// Canonical desktop tab layout ("vertical" or "horizontal"), or empty string.
std::string canonicalTabs(const std::string &mode);

// Canonical desktop update channel ("stable" or "edge"), or empty string.
std::string canonicalUpdateChannel(const std::string &channel);

// Canonical Supervisor CLI ("claude", "codex", or "agy"), or empty string.
std::string canonicalSupervisorAgent(const std::string &agent);

// True for "" (automatic) or BCP-47 language-REGION (e.g. "en-US", "da-DK").
bool validLanguage(const std::string &code);

// Content of share/agent-skills/crew/SKILL.md, embedded so crewd can expose it
// to agents on local and headless remote machines alike.
const char *agentSkillMarkdown();

// Installs/updates `<homeDir>/.agents/skills/crew/SKILL.md` unless `crew` is a
// symlink managed elsewhere.
void installAgentSkill(const std::string &homeDir);

// Registers Crew's Antigravity (`agy`) conversation-tracking hook in
// `<homeDir>/.gemini/config/hooks.json`, preserving all existing entries.
void installAgyHook(const std::string &homeDir);

} // namespace crewd::config
