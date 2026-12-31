#include "inspector.h"
#include "system.h"

#include <algorithm>
#include <cctype>

namespace crewd {
namespace {

constexpr size_t kMaxStatusBytes = 160;

std::string truncateUtf8(const std::string &s, size_t maxBytes) {
    if (s.size() <= maxBytes)
        return s;
    if (maxBytes <= 3)
        return {};
    size_t cut = maxBytes - 3;
    while (cut > 0 && (static_cast<unsigned char>(s[cut]) & 0xC0) == 0x80)
        --cut;
    return trimmed(s.substr(0, cut)) + "\xe2\x80\xa6";
}

std::string collapseSpaces(const std::string &raw) {
    std::string out;
    out.reserve(raw.size());
    bool space = true;
    for (char c : raw) {
        const unsigned char u = static_cast<unsigned char>(c);
        if (u < 0x20 || u == 0x7f || c == ' ' || c == '\t') {
            if (!space) {
                out += ' ';
                space = true;
            }
        } else {
            out += c;
            space = false;
        }
    }
    while (!out.empty() && out.back() == ' ')
        out.pop_back();
    return out;
}

bool isBoxRule(const std::string &line) {
    if (line.empty())
        return false;
    size_t i = 0;
    bool hasRule = false;
    while (i < line.size()) {
        const unsigned char c = static_cast<unsigned char>(line[i]);
        if (c == ' ' || c == '\t') {
            ++i;
            continue;
        }
        if (c == '-' || c == '_' || c == '=') {
            hasRule = true;
            ++i;
            continue;
        }
        // UTF-8 box drawing block U+2500..U+257F (E2 94 80..BF, E2 95 80..BF)
        if (i + 2 < line.size() && c == 0xe2
            && (static_cast<unsigned char>(line[i + 1]) == 0x94
                || static_cast<unsigned char>(line[i + 1]) == 0x95)
            && static_cast<unsigned char>(line[i + 2]) >= 0x80
            && static_cast<unsigned char>(line[i + 2]) <= 0xbf) {
            hasRule = true;
            i += 3;
            continue;
        }
        return false;
    }
    return hasRule;
}

bool startsWithBraille(const std::string &s) {
    return s.size() >= 3
        && static_cast<unsigned char>(s[0]) == 0xe2
        && (static_cast<unsigned char>(s[1]) & 0xfc) == 0xa0;
}

bool stripSpinnerPrefix(const std::string &line, std::string *restOut) {
    if (startsWithBraille(line)) {
        *restOut = trimmed(line.substr(3));
        return !restOut->empty();
    }
    // Claude Code spinners: ✻ ✢ ✶ ✳ ✽ ◐ ◓ ◑ ◒ ⠋..⠏
    for (const char *sp : {"✻ ", "✢ ", "✶ ", "✳ ", "✽ ", "◐ ", "◓ ", "◑ ", "◒ "}) {
        const std::string p(sp);
        if (startsWith(line, p)) {
            *restOut = trimmed(line.substr(p.size()));
            return !restOut->empty();
        }
    }
    return false;
}

std::string stripNoiseSuffixes(std::string s) {
    s = collapseSpaces(s);
    for (const char *suffix : {
             "(ctrl+o to expand)",
             "(ctrl+r to expand)",
             "(esc to interrupt)",
             "(esc to cancel)",
             "• esc to interrupt",
             "· esc to interrupt",
             "· esc to cancel",
             "• esc to cancel",
         }) {
        const std::string low = lowercase(s);
        const std::string needle(suffix);
        const size_t pos = low.rfind(needle);
        if (pos != std::string::npos && pos + needle.size() >= low.size() - 2) {
            s = trimmed(s.substr(0, pos));
            while (!s.empty() && (s.back() == '(' || s.back() == '-' || s.back() == ' '))
                s.pop_back();
            // Strip trailing UTF-8 middle dot · or bullet •
            if (endsWith(s, "·"))
                s = trimmed(s.substr(0, s.size() - 2));
            else if (endsWith(s, "•"))
                s = trimmed(s.substr(0, s.size() - 3));
        }
    }
    // Remove unbalanced trailing "(12s" from "Working (12s • esc to interrupt)"
    const size_t open = s.rfind('(');
    if (open != std::string::npos && s.find(')', open) == std::string::npos)
        s = trimmed(s.substr(0, open));
    return s;
}

std::string cleanActiveStep(const std::string &raw) {
    std::string s = stripNoiseSuffixes(raw);
    for (const char *prefix : {"○ ", "● ", "• ", "◦ ", "▸ "}) {
        const std::string p(prefix);
        if (startsWith(s, p)) {
            s = trimmed(s.substr(p.size()));
            break;
        }
    }
    // Tidy "Running (cmd...)" -> "Running: cmd..."
    if (startsWith(s, "Running (")) {
        s = s.substr(9);
        if (!s.empty() && s.back() == ')')
            s.pop_back();
        s = "Running: " + trimmed(s);
    } else if (startsWith(s, "Thought for ")) {
        return "Thinking…";
    }
    return truncateUtf8(s, kMaxStatusBytes);
}

bool isGenericSpinnerText(const std::string &s) {
    const std::string low = lowercase(trimmed(s));
    return low == "reading file..." || low == "reading file…"
        || low == "running command..." || low == "running command…"
        || low == "thinking..." || low == "thinking…"
        || low == "working..." || low == "working…"
        || low == "editing file..." || low == "editing file…"
        || low == "searching..." || low == "searching…";
}

bool isBgTaskRow(const std::string &line) {
    // e.g. "● [06:58:14] cd /home/dev/... running"
    std::string s = line;
    if (startsWith(s, "● "))
        s = trimmed(s.substr(4));
    else if (startsWith(s, "○ "))
        s = trimmed(s.substr(4));
    else if (startsWith(s, "• "))
        s = trimmed(s.substr(4));
    return s.size() >= 10 && s[0] == '[' && std::isdigit(static_cast<unsigned char>(s[1]))
        && s.find(']') != std::string::npos
        && (endsWith(lowercase(s), " running") || endsWith(lowercase(s), " background"));
}

int parseTaskCount(const std::string &line) {
    const std::string low = lowercase(line);
    size_t pos = low.find(" task(s)");
    if (pos == std::string::npos)
        pos = low.find(" tasks");
    if (pos == std::string::npos)
        pos = low.find(" task");
    if (pos == std::string::npos || pos == 0)
        return 0;
    size_t end = pos;
    size_t start = end;
    while (start > 0 && std::isdigit(static_cast<unsigned char>(low[start - 1])))
        --start;
    if (start == end)
        return 0;
    // Require a separator before the digit so we don't match words like "subtask".
    if (start > 0 && std::isalnum(static_cast<unsigned char>(low[start - 1])))
        return 0;
    return std::atoi(low.substr(start, end - start).c_str());
}

bool isBannerLine(const std::string &line) {
    return startsWith(line, "┃") || startsWith(line, "│ ") || startsWith(line, "└ Tip:")
        || startsWith(line, "╰") || startsWith(line, "╭");
}

bool isFooterChrome(const std::string &line) {
    const std::string low = lowercase(line);
    return low.find("? for shortcuts") != std::string::npos
        || low.find("esc to cancel") != std::string::npos
        || low.find("esc to interrupt") != std::string::npos
        || low.find("← for agents") != std::string::npos
        || low.find("shift+tab to cycle") != std::string::npos
        || low.find("bypass permissions") != std::string::npos
        || low.find("ask codex to do anything") != std::string::npos
        || low.find("· /tasks") != std::string::npos
        || low.find("f2 to view") != std::string::npos
        || low.find("gemini neon") != std::string::npos
        || low.find("gemini helium") != std::string::npos
        || low.find("gemini carbon") != std::string::npos
        || low.find("gemini hydrogen") != std::string::npos
        || startsWith(low, "gpt-")
        || startsWith(low, "auto mode:");
}

bool isPromptLine(const std::string &agent, const std::string &line) {
    if (line == ">" || line == "›" || line == "❯")
        return true;
    if (startsWith(line, "› ") || startsWith(line, "❯ "))
        return true;
    if ((agent == "agy" || agent == "claude") && startsWith(line, "> ")) {
        const std::string rest = lowercase(trimmed(line.substr(2)));
        if (rest.empty() || startsWith(rest, "auto mode:") || startsWith(rest, "type ")
            || startsWith(rest, "ask "))
            return true;
    }
    return false;
}

bool isUserEchoLine(const std::string &line) {
    return startsWith(line, "> ") || startsWith(line, "› ") || startsWith(line, "❯ ");
}

bool isToolSummaryLine(const std::string &line) {
    return startsWith(line, "○ ") || startsWith(line, "● ");
}

bool looksLikeContinuation(const std::string &prev, const std::string &curr) {
    if (prev.empty() || curr.empty())
        return false;
    if (isBoxRule(prev) || isBannerLine(prev) || isFooterChrome(prev) || isUserEchoLine(prev)
        || isToolSummaryLine(prev) || isBgTaskRow(prev))
        return false;
    // Bullets or numbered items start their own thought.
    if (startsWith(curr, "• ") || startsWith(curr, "- ") || startsWith(curr, "* ")
        || startsWith(curr, "○ ") || startsWith(curr, "● "))
        return false;
    // If previous line already ended a sentence, don't merge.
    const char last = prev.back();
    if (last == '.' || last == '!' || last == '?' || last == ':')
        return false;
    return true;
}

std::string stripLeadingBullet(std::string s) {
    for (const char *b : {"• ", "- ", "* "}) {
        const std::string p(b);
        if (startsWith(s, p)) {
            s = trimmed(s.substr(p.size()));
            break;
        }
    }
    return s;
}

std::string fileBaseName(const std::string &path) {
    std::string clean = trimmed(path);
    while (clean.size() > 1 && clean.back() == '/')
        clean.pop_back();
    const size_t slash = clean.rfind('/');
    return slash == std::string::npos ? clean : clean.substr(slash + 1);
}

} // namespace

ScreenInspection inspectScreen(const std::string &agent, const std::vector<std::string> &visible) {
    ScreenInspection out;
    if (visible.empty())
        return out;

    const int n = int(visible.size());
    int promptIdx = -1;
    bool sawCancel = false;
    bool sawShortcuts = false;
    int bgRows = 0;

    // Inspect bottom chrome (up to bottom 10 non-empty rows).
    const int footerScanStart = std::max(0, n - 10);
    for (int i = n - 1; i >= footerScanStart; --i) {
        const std::string &line = visible[size_t(i)];
        if (isBannerLine(line))
            continue;
        if (isBgTaskRow(line)) {
            ++bgRows;
            continue;
        }
        const int parsedTasks = parseTaskCount(line);
        if (parsedTasks > out.bgTasks)
            out.bgTasks = parsedTasks;

        const std::string low = lowercase(line);
        if (low.find("esc to cancel") != std::string::npos || low.find("esc to interrupt") != std::string::npos)
            sawCancel = true;
        if (low.find("? for shortcuts") != std::string::npos || low.find("← for agents") != std::string::npos
            || low.find("shift+tab to cycle") != std::string::npos
            || low.find("ask codex to do anything") != std::string::npos)
            sawShortcuts = true;

        if (promptIdx < 0 && isPromptLine(agent, line))
            promptIdx = i;
    }
    if (bgRows > out.bgTasks)
        out.bgTasks = bgRows;

    // Determine where live transcript content ends (above input box + dividers + banners).
    int contentEnd = promptIdx >= 0 ? promptIdx : n;
    while (contentEnd > 0) {
        const std::string &line = visible[size_t(contentEnd - 1)];
        if (isBoxRule(line) || isBannerLine(line) || isFooterChrome(line) || isBgTaskRow(line)) {
            --contentEnd;
            continue;
        }
        break;
    }

    // Check bottom few content rows for an active spinner or in-progress step.
    std::string spinnerText;
    std::string activeStepText;
    const int activeScanStart = std::max(0, contentEnd - 6);
    for (int i = contentEnd - 1; i >= activeScanStart; --i) {
        const std::string &line = visible[size_t(i)];
        if (isBoxRule(line) || isBannerLine(line))
            continue;
        std::string sp;
        if (spinnerText.empty() && stripSpinnerPrefix(line, &sp)) {
            spinnerText = stripNoiseSuffixes(sp);
            continue;
        }
        // In agy, open circle "○ " marks in-progress tool/thought steps; in codex, "• Working..." / "◦ ..."
        if (activeStepText.empty()
            && (startsWith(line, "○ ") || startsWith(line, "◦ ")
                || (agent == "codex" && startsWith(line, "• ")
                    && lowercase(line).find("esc to interrupt") != std::string::npos))) {
            const std::string cleaned = cleanActiveStep(line);
            if (!cleaned.empty())
                activeStepText = cleaned;
        }
    }

    // Decide ground-truth activity hint.
    if (sawCancel || !spinnerText.empty()) {
        out.inferredActivity = "working";
    } else if (promptIdx >= 0 && sawShortcuts) {
        out.inferredActivity = "idle";
    }

    if (out.inferredActivity == "working") {
        // Prefer specific active tool step over generic spinner text like "Reading file...".
        if (!activeStepText.empty() && (spinnerText.empty() || isGenericSpinnerText(spinnerText)))
            out.statusText = activeStepText;
        else if (!spinnerText.empty())
            out.statusText = truncateUtf8(spinnerText, kMaxStatusBytes);
        else if (!activeStepText.empty())
            out.statusText = activeStepText;
        return out;
    }

    // Idle / done: extract the last substantive assistant prose line above the prompt box.
    for (int i = contentEnd - 1; i >= 0; --i) {
        const std::string &line = visible[size_t(i)];
        if (line.empty() || isBoxRule(line) || isBannerLine(line) || isFooterChrome(line)
            || isBgTaskRow(line) || isUserEchoLine(line))
            continue;
        if (isToolSummaryLine(line)) {
            // Keep scanning for prose first, but remember the last tool line as fallback.
            if (out.statusText.empty())
                out.statusText = cleanActiveStep(line);
            continue;
        }

        std::string candidate = stripLeadingBullet(collapseSpaces(line));
        // Join wrapped preceding line if this line is clearly a continuation.
        if (i > 0 && looksLikeContinuation(visible[size_t(i - 1)], line)) {
            std::string prev = stripLeadingBullet(collapseSpaces(visible[size_t(i - 1)]));
            if (i > 1 && looksLikeContinuation(visible[size_t(i - 2)], visible[size_t(i - 1)])) {
                std::string prev2 = stripLeadingBullet(collapseSpaces(visible[size_t(i - 2)]));
                prev = prev2 + " " + prev;
            }
            candidate = prev + " " + candidate;
        }
        candidate = collapseSpaces(candidate);
        if (candidate.empty())
            continue;

        out.statusText = truncateUtf8(candidate, kMaxStatusBytes);
        if (out.inferredActivity == "idle" && candidate.size() >= 12 && candidate.back() == '?')
            out.awaitingReply = true;
        break;
    }

    return out;
}

std::string hookWorkingStatus(const Value &event) {
    if (!event.isMap())
        return {};
    const std::string tool = trimmed(event["tool_name"].toString());
    if (tool.empty())
        return {};
    const Value &input = event["tool_input"];
    const auto field = [&](const char *k) -> std::string {
        if (!input.isMap() || !input.contains(k))
            return {};
        return collapseSpaces(input[k].toString());
    };

    const std::string lo = lowercase(tool);
    if (lo == "bash") {
        std::string desc = field("description");
        if (desc.empty())
            desc = field("command");
        return truncateUtf8(desc.empty() ? "Running command…" : "Running: " + desc, kMaxStatusBytes);
    }
    if (lo == "edit" || lo == "write" || lo == "multiedit" || lo == "notebookedit") {
        std::string path = field("file_path");
        if (path.empty())
            path = field("notebook_path");
        const std::string base = fileBaseName(path);
        return truncateUtf8(base.empty() ? "Editing file…" : "Editing " + base, kMaxStatusBytes);
    }
    if (lo == "read") {
        const std::string base = fileBaseName(field("file_path"));
        return truncateUtf8(base.empty() ? "Reading file…" : "Reading " + base, kMaxStatusBytes);
    }
    if (lo == "grep" || lo == "glob") {
        const std::string pat = field("pattern");
        return truncateUtf8(pat.empty() ? "Searching…" : "Searching " + pat, kMaxStatusBytes);
    }
    if (lo == "websearch" || lo == "webfetch") {
        std::string q = field("query");
        if (q.empty())
            q = field("url");
        return truncateUtf8(q.empty() ? "Searching web…" : "Web: " + q, kMaxStatusBytes);
    }
    if (lo == "agent" || lo == "task") {
        const std::string desc = field("description");
        return truncateUtf8(desc.empty() ? "Running subagent…" : "Subagent: " + desc, kMaxStatusBytes);
    }
    return truncateUtf8("Using " + tool, kMaxStatusBytes);
}

} // namespace crewd
