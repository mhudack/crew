#pragma once

#include "value.h"

#include <deque>

namespace crewd {

// Evidence for one foreground prompt. Labels are display data only. Neither
// clients nor model output get to supply the bytes written to the PTY.
class Observer {
public:
    void transition(const std::string &state, const std::string &kind, const std::string &source);
    // Allow observing a subsequent question in a multi-question prompt while
    // staying in the same blocked(question) state.
    void rearmForNextQuestion();
    // A one-off, explicitly requested structural replay sample.
    Value fixture(const std::vector<std::string> &visible) const;
    bool observe(const std::vector<std::string> &visible);
    bool invalidate();
    std::string take(const std::string &request, const std::string &choice);
    bool isFreeTextChoice(const std::string &request, const std::string &choice) const;
    Value snapshot() const;
    Value history() const;
    void restoreHistory(const Value &history);
    void submitted(bool success);
    void tool(const std::string &name);
    bool pending() const { return !m_id.empty(); }

private:
    void record(const std::string &event);
    bool parse(std::vector<std::string> lines);
    std::string m_source, m_state, m_kind, m_id, m_question;
    std::vector<std::string> m_labels, m_descriptions, m_visible;
    std::vector<bool> m_freeText;
    bool m_binary = false, m_multiSelect = false, m_consumed = false;
    int64_t m_since = 0, m_sequence = 0;
    std::deque<Value> m_events;
};

// Parse a bounded hook payload in the short-lived hook process. Never forward
// the whole event (transcript path, environment, tool input, etc.).
std::string hookSummary(const Value &event, const std::string &kind);

} // namespace crewd
