#pragma once

#include "value.h"

#include <string>
#include <vector>

namespace crewd {

// Pure, local inspection of an agent's visible terminal grid (agy, claude, codex).
// Produces a concise live status line, ground-truth working/idle hint for
// reconciling stale states, background task count, and awaiting-reply signal.
struct ScreenInspection {
    // "", "working", or "idle" inferred from CLI footer/spinner chrome.
    std::string inferredActivity;
    // Live 1-line summary: current tool/step while working, or last substantive
    // assistant line when idle/done.
    std::string statusText;
    // Running background tasks reported by the CLI (e.g. agy "2 task(s)").
    int bgTasks = 0;
    // True when the agent is at its prompt and its last reply asks a question.
    bool awaitingReply = false;
};

ScreenInspection inspectScreen(const std::string &agent, const std::vector<std::string> &visible);

// Builds a concise 1-line status string from a Claude Code PreToolUse / PostToolUse
// hook JSON payload (e.g. "Running: npm test", "Editing voice.cpp").
std::string hookWorkingStatus(const Value &event);

} // namespace crewd
