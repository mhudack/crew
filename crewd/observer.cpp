#include "observer.h"
#include "system.h"

#include <algorithm>

namespace crewd {

static bool singleLine(const std::string &s) {
    return !s.empty() && s.size() <= 400 &&
           std::none_of(s.begin(), s.end(), [](unsigned char c) { return c < 32 || c == 127; });
}

static bool isDivider(const std::string &line) {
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
        // UTF-8 box drawing block U+2500..U+257F: E2 94 80..BF or E2 95 80..BF.
        if (i + 2 < line.size() && c == 0xe2 &&
            (static_cast<unsigned char>(line[i + 1]) == 0x94 ||
             static_cast<unsigned char>(line[i + 1]) == 0x95) &&
            static_cast<unsigned char>(line[i + 2]) >= 0x80 &&
            static_cast<unsigned char>(line[i + 2]) <= 0xbf) {
            hasRule = true;
            i += 3;
            continue;
        }
        return false;
    }
    return hasRule;
}

static std::string stripFrame(std::string line) {
    line = trimmed(line);
    // Strip optional box-drawing vertical borders │ (E2 94 82) or ┃ (E2 94 83).
    const auto startsBorder = [](const std::string &s) {
        return startsWith(s, "│") || startsWith(s, "┃");
    };
    const auto endsBorder = [](const std::string &s) {
        return endsWith(s, "│") || endsWith(s, "┃");
    };
    if (startsBorder(line))
        line = trimmed(line.substr(3));
    if (endsBorder(line))
        line = trimmed(line.substr(0, line.size() - 3));
    return line;
}

static bool isFooterLine(const std::string &line) {
    const auto lower = lowercase(line);
    return lower == "esc to cancel" || startsWith(lower, "esc to cancel ") ||
           startsWith(lower, "esc to cancel ·") || lower == "esc to dismiss" ||
           startsWith(lower, "enter to confirm") || startsWith(lower, "enter to select") ||
           startsWith(lower, "enter to submit") || startsWith(lower, "enter to continue") ||
           startsWith(lower, "↑/↓ navigate") || startsWith(lower, "↑/↓ to navigate") ||
           startsWith(lower, "↑/↓ move") || startsWith(lower, "↑/↓ select") ||
           startsWith(lower, "space to toggle") || startsWith(lower, "space toggle") ||
           startsWith(lower, "tab to ") || startsWith(lower, "←/→ ") ||
           startsWith(lower, "? for shortcuts") || startsWith(lower, "← for agents") ||
           lower == "chat about this";
}

static bool isHintSubtitle(const std::string &line) {
    const auto lower = lowercase(line);
    return lower == "(select all that apply)" || lower == "select all that apply" ||
           lower == "(select all that apply.)" || lower == "choose one" ||
           lower == "choose an option" || lower == "pick one" || lower == "select one" ||
           startsWith(lower, "select one or more");
}

static bool isFreeTextLabel(const std::string &label) {
    auto lower = lowercase(trimmed(label));
    while (!lower.empty() && (lower.back() == '.' || lower.back() == ':'))
        lower.pop_back();
    if (endsWith(lower, "…"))
        lower = lower.substr(0, lower.size() - 3);
    lower = trimmed(lower);
    return lower == "other" || lower == "type something" || lower == "custom" ||
           startsWith(lower, "type something ") || startsWith(lower, "type here") ||
           startsWith(lower, "other (") || startsWith(lower, "other —") ||
           startsWith(lower, "other -");
}

struct ParsedOption {
    bool selected = false;
    bool hasCheckbox = false;
    char number = 0;
    std::string label;
};

static bool parseOptionLine(const std::string &raw, ParsedOption *out) {
    std::string row = raw;
    size_t markerLen = 0;
    if (startsWith(row, "❯ ") || startsWith(row, "› ") ||
        startsWith(row, "▸ ") || startsWith(row, "● "))
        markerLen = 4;
    else if (startsWith(row, "> "))
        markerLen = 2;
    const bool selected = markerLen > 0;
    if (selected)
        row = trimmed(row.substr(markerLen));
    if (row.size() < 4 || row[0] < '1' || row[0] > '9' ||
        (row.substr(1, 2) != ". " && row.substr(1, 2) != ") "))
        return false;
    const char num = row[0];
    std::string label = trimmed(row.substr(3));
    bool hasCheckbox = false;
    for (const char *box : {"[ ] ", "[x] ", "[X] ", "[✓] ", "☐ ", "☑ "}) {
        const std::string prefix(box);
        if (startsWith(label, prefix)) {
            hasCheckbox = true;
            label = trimmed(label.substr(prefix.size()));
            break;
        }
    }
    if (label.empty() || !singleLine(label))
        return false;
    out->selected = selected;
    out->hasCheckbox = hasCheckbox;
    out->number = num;
    out->label = std::move(label);
    return true;
}

std::string hookSummary(const Value &event, const std::string &kind) {
    if (kind != "permission" && kind != "question")
        return {};
    const auto tool = event["tool_name"].toString();
    const auto &input = event["tool_input"];
    if (kind == "question" || tool == "AskUserQuestion") {
        const auto question = input["questions"].at(0)["question"].toString();
        if (singleLine(question))
            return question;
    }
    if (kind == "permission" && singleLine(tool)) {
        const auto description = input["description"].toString();
        return "Allow " + tool + (singleLine(description) ? ": " + description : "?");
    }
    const auto message = event["message"].toString();
    return singleLine(message) ? message : std::string();
}

void Observer::record(const std::string &event) {
    // Diagnostic history is bounded and deliberately contains no
    // terminal text, questions, commands, responses or credentials.
    if (m_events.size() == 64)
        m_events.pop_front();
    m_events.push_back(Value::map({{"seq", ++m_sequence}, {"at", nowMs()}, {"event", event}, {"source", m_source}, {"kind", m_kind}}));
}

void Observer::transition(const std::string &state, const std::string &kind, const std::string &source) {
    invalidate();
    m_consumed = false;
    m_source = source;
    m_state = state;
    m_kind = kind == "permission" || kind == "question" || kind == "auth" ? kind : "";
    m_since = nowMs();
    record(state.empty() ? "clear" : state);
}

void Observer::rearmForNextQuestion() {
    if (m_state == "blocked" && m_kind == "question") {
        invalidate();
        m_consumed = false;
    }
}

bool Observer::invalidate() {
    bool changed = pending();
    m_id.clear();
    m_labels.clear();
    m_descriptions.clear();
    m_freeText.clear();
    m_question.clear();
    m_visible.clear();
    m_binary = false;
    m_multiSelect = false;
    return changed;
}

Value Observer::fixture(const std::vector<std::string> &visible) const {
    // Allowlist only layout markers, known generic labels and punctuation.
    // Keep no original words, commands, paths, numbers or IDs.
    Value rows = Value::array();
    for (auto line : visible) {
        std::string prefix;
        if (startsWith(line, "❯ ") || startsWith(line, "› ")) {
            prefix = line.substr(0, 4);
            line = trimmed(line.substr(4));
        } else if (startsWith(line, "> ")) {
            prefix = line.substr(0, 2);
            line = trimmed(line.substr(2));
        }
        if (line.size() >= 3 && line.front() >= '1' && line.front() <= '9' && line.substr(1, 2) == ". ") {
            prefix += line.substr(0, 3);
            line = trimmed(line.substr(3));
        }
        const auto lower = lowercase(line);
        if (lower == "yes" || lower == "no" || lower == "esc to cancel" ||
            lower == "enter to confirm · esc to cancel" || lower == "esc to cancel · tab to amend" ||
            startsWith(lower, "esc to cancel ") || startsWith(lower, "↑/↓ navigate") ||
            startsWith(lower, "enter to select"))
            rows.append(prefix + (startsWith(lower, "esc to cancel ") ? "esc to cancel" : lower));
        else if (endsWith(lower, "? (y/n)") || endsWith(lower, "? [y/n]"))
            rows.append(prefix + "Prompt" + lower.substr(lower.size() - 7));
        else
            rows.append(prefix + (endsWith(line, "?") ? "Prompt?" : "Text"));
    }
    return Value::map({{"name", "Captured layout"}, {"state", m_state}, {"kind", m_kind}, {"lines", rows}});
}

bool Observer::parse(std::vector<std::string> lines) {
    // Only the live tail. An example prompt higher in the viewport or a
    // question mark by itself must not create an actionable request.
    if (lines.empty())
        return false;

    // Normalize optional vertical box-frame borders on each line.
    for (auto &line : lines)
        line = stripFrame(line);
    while (!lines.empty() && lines.back().empty())
        lines.pop_back();
    if (lines.empty())
        return false;

    const auto last = lowercase(lines.back());
    if (endsWith(last, "(y/n)") || endsWith(last, "[y/n]")) {
        if (!singleLine(last) || !endsWith(trimmed(last.substr(0, last.size() - 5)), "?"))
            return false;
        m_question = lines.back();
        m_labels = {"Yes", "No"};
        m_descriptions = {"", ""};
        m_freeText = {false, false};
        m_binary = true;
        return true;
    }

    // Pop trailing interactive footer lines and horizontal rules.
    bool sawFooter = false;
    for (int popped = 0; popped < 8 && !lines.empty(); ++popped) {
        if (lines.back().empty() || isDivider(lines.back())) {
            lines.pop_back();
            continue;
        }
        if (isFooterLine(lines.back())) {
            sawFooter = true;
            lines.pop_back();
            continue;
        }
        break;
    }

    int markers = 0;
    char prevNum = 0;
    bool anyCheckbox = false;
    std::vector<std::string> pendingDesc;

    while (!lines.empty()) {
        const std::string row = lines.back();
        if (row.empty() || isDivider(row)) {
            lines.pop_back();
            continue;
        }
        ParsedOption opt;
        if (parseOptionLine(row, &opt)) {
            if (!m_labels.empty() && opt.number + 1 != prevNum)
                return false;
            prevNum = opt.number;
            if (opt.selected)
                ++markers;
            if (opt.hasCheckbox)
                anyCheckbox = true;

            std::string desc;
            if (!pendingDesc.empty()) {
                std::reverse(pendingDesc.begin(), pendingDesc.end());
                for (size_t i = 0; i < pendingDesc.size(); ++i) {
                    if (i > 0)
                        desc += " ";
                    desc += pendingDesc[i];
                }
                pendingDesc.clear();
            }
            m_labels.push_back(std::move(opt.label));
            m_descriptions.push_back(std::move(desc));
            m_freeText.push_back(isFreeTextLabel(m_labels.back()));
            lines.pop_back();
            if (opt.number == '1')
                break;
            continue;
        }

        // Non-option line inside the menu: allow short option descriptions
        // between consecutive numbered options, or below the last option when
        // an interactive TUI footer was present.
        if (!singleLine(row))
            break;
        if (m_labels.empty()) {
            if (!sawFooter || pendingDesc.size() >= 2)
                break;
        } else {
            if (pendingDesc.size() >= 3)
                break;
        }
        pendingDesc.push_back(row);
        lines.pop_back();
    }

    if (markers != 1 || m_labels.size() < 2 || prevNum != '1')
        return false;

    // Skip optional dividers and helper subtitles directly above option 1.
    while (!lines.empty() && (lines.back().empty() || isDivider(lines.back()) || isHintSubtitle(lines.back())))
        lines.pop_back();

    if (lines.empty() || !singleLine(lines.back()))
        return false;

    const bool questionEndsQ = endsWith(lines.back(), "?");
    const bool questionEndsColon = sawFooter && m_kind == "question" && endsWith(lines.back(), ":");
    if (!questionEndsQ && !questionEndsColon)
        return false;

    // Reassemble wrapped multi-line question text (up to 3 lines total).
    std::vector<std::string> qParts{lines.back()};
    lines.pop_back();
    for (int extra = 0; extra < 2 && !lines.empty(); ++extra) {
        const std::string &prev = lines.back();
        if (prev.empty() || isDivider(prev) || !singleLine(prev) ||
            endsWith(prev, "?") || endsWith(prev, ":") || endsWith(prev, ".") || endsWith(prev, "!") ||
            startsWith(prev, "[ ]") || startsWith(prev, "[x]") || startsWith(prev, "☐") ||
            startsWith(prev, "☑") || startsWith(prev, "✔"))
            break;
        // Stop before short chip/header lines (e.g. a 1-2 word category pill).
        if (prev.size() < 24 && prev.find(' ') == std::string::npos)
            break;
        qParts.push_back(prev);
        lines.pop_back();
    }
    std::reverse(qParts.begin(), qParts.end());
    std::string question;
    for (size_t i = 0; i < qParts.size(); ++i) {
        if (i > 0)
            question += " ";
        question += qParts[i];
    }
    if (!singleLine(question))
        return false;

    m_question = std::move(question);
    std::reverse(m_labels.begin(), m_labels.end());
    std::reverse(m_descriptions.begin(), m_descriptions.end());
    std::reverse(m_freeText.begin(), m_freeText.end());
    m_multiSelect = anyCheckbox;
    return true;
}

bool Observer::observe(const std::vector<std::string> &visible) {
    if (m_consumed || m_state != "blocked" || (m_kind != "permission" && m_kind != "question"))
        return false;
    if (pending() && visible == m_visible)
        return false;
    const bool changed = invalidate();
    if (!parse(visible)) {
        invalidate();
        return changed;
    }
    m_visible = visible;
    m_id = newUuid();
    return true;
}

bool Observer::isFreeTextChoice(const std::string &request, const std::string &choice) const {
    if (!pending() || request != m_id || m_binary)
        return false;
    if (choice.size() != 1 || choice[0] < '1')
        return false;
    const size_t idx = size_t(choice[0] - '1');
    return idx < m_freeText.size() && m_freeText[idx];
}

std::string Observer::take(const std::string &request, const std::string &choice) {
    if (!pending() || request != m_id)
        return {};
    std::string key;
    if (choice == "yes" || choice == "no") {
        if (m_binary)
            key = choice == "yes" ? "y" : "n";
        else
            for (size_t i = 0; i < m_labels.size(); ++i)
                if (lowercase(m_labels[i]) == choice) {
                    if (!key.empty())
                        return {};
                    key = std::to_string(i + 1);
                }
    } else if (!m_binary && choice.size() == 1 && choice[0] >= '1' && size_t(choice[0] - '1') < m_labels.size()) {
        key = choice;
    }
    if (!key.empty()) {
        m_consumed = true;
        invalidate();
    }
    return key;
}

void Observer::submitted(bool success) {
    record(success ? "submitted" : "input_failed");
}

void Observer::tool(const std::string &name) {
    // Record categories only. Tool names can be arbitrary plugin strings.
    if (name == "Bash")
        record("ran_command");
    else if (name == "Edit" || name == "Write" || name == "MultiEdit")
        record("edited");
    else if (name == "Read" || name == "Grep" || name == "Glob")
        record("inspected");
    else
        record("used_tool");
}

Value Observer::snapshot() const {
    Value view = Value::map({{"source", m_source}, {"since", m_since}, {"state", m_state}, {"kind", m_kind}});
    // Enough context for a short briefing without shipping the full log on each update.
    Value recent = Value::array();
    for (size_t i = m_events.size() > 4 ? m_events.size() - 4 : 0; i < m_events.size(); ++i)
        recent.append(m_events[i]);
    view.insert("recent", recent);
    if (pending()) {
        Value options = Value::array();
        for (size_t i = 0; i < m_labels.size(); ++i) {
            std::string choice = m_binary ? lowercase(m_labels[i]) : std::to_string(i + 1);
            Value entry = Value::map({{"choice", choice}, {"label", m_labels[i]}});
            if (i < m_descriptions.size() && !m_descriptions[i].empty())
                entry.insert("description", m_descriptions[i]);
            if (i < m_freeText.size() && m_freeText[i])
                entry.insert("freeText", true);
            options.append(std::move(entry));
        }
        Value req = Value::map({{"id", m_id}, {"question", m_question},
                                {"source", "screen"}, {"choices", options}});
        if (m_multiSelect)
            req.insert("multiSelect", true);
        view.insert("request", std::move(req));
    }
    return view;
}

// Restore only prior observations, never a prompt or a live activity state.
void Observer::restoreHistory(const Value &history) {
    for (const auto &entry : history.list()) {
        const auto seq = entry["seq"].toInt();
        if (seq <= m_sequence || seq >= INT64_MAX / 2 || !entry["event"].isString())
            continue;
        if (m_events.size() == 64)
            m_events.pop_front();
        m_sequence = seq;
        m_events.push_back(entry);
    }
}

Value Observer::history() const {
    return Value::array(Value::List(m_events.begin(), m_events.end()));
}

} // namespace crewd
