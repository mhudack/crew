#pragma once

#include <chrono>
#include <deque>
#include <functional>
#include <map>
#include <string>
#include <sys/types.h>
#include <vector>

#include "loop.h"
#include "observer.h"
#include "rows.h"

namespace crewd {

// One agent in one folder: its process on a pseudo-terminal, and the screen
// libvterm keeps for it. It lives in crewd rather than the window, so an
// agent keeps working, and keeps its screen and scrollback, while no window
// is open at all. Windows see it through the rows it says have changed.
class Terminal {
public:
    // Why an agent isn't running, beyond its exit code. The window words it.
    enum Problem { NoProblem = 0, CantStart = 1, NoFolder = 2, NotInstalled = 3 };

    // What happens to it, for whoever shows it. Each may be left empty.
    struct Events {
        std::function<void()> name, title, state, busy, attention;
        // What the agent says it's doing changed: activity, kind, message or
        // failure (busy follows it, without its own event).
        std::function<void()> activity;
        // Rows of the screen that have changed, from `from` up to `to`.
        std::function<void(int from, int to)> rows;
        // The cursor moved, or the agent changed a mode: the cursor's
        // visibility, the alternate screen, or the mouse.
        std::function<void()> cursor;
        std::function<void()> resized;
        // A line scrolled off the top into the scrollback, the newest one
        // came back, or all of it was cleared.
        std::function<void(const Cells &line)> pushed;
        std::function<void()> popped, cleared;
        std::function<void()> bell;
    };
    Events on;

    Terminal(std::string id, std::string agent, std::string directory);
    ~Terminal();
    Terminal(const Terminal &) = delete;
    Terminal &operator=(const Terminal &) = delete;

    const std::string &id() const { return m_id; }
    const std::string &agent() const { return m_agent; }
    const std::string &directory() const { return m_directory; }
    const std::string &name() const { return m_name; }
    void setName(const std::string &name);
    const std::string &title() const { return m_title; }
    // Whether the agent runs with --dangerously-skip-permissions: it does
    // whatever it decides to without asking first. Set when it's created.
    bool skipPermissions() const { return m_skipPermissions; }
    void setSkipPermissions(bool skip) { m_skipPermissions = skip; }
    // The agent's own id for its conversation, when Crew can't choose it up
    // front and has to learn it (Codex).
    const std::string &conversation() const { return m_conversation; }
    void setConversation(const std::string &id) { m_conversation = id; }
    bool started() const { return m_started; }
    bool running() const { return m_pid > 0; }
    int exitCode() const { return m_exitCode; }
    Problem problem() const { return m_problem; }
    // What the problem is about: the system's error, or the missing program.
    const std::string &problemDetail() const { return m_problemDetail; }
    bool busy() const { return m_busy; }
    bool attention() const { return m_attention; }

    // What the agent itself says it's doing, from its OSC 7501 reports, from
    // Claude Code's hooks, or from Codex's title: "working", "blocked",
    // "done", "idle", or "" when it hasn't said or isn't running. While it
    // has said nothing at all, busy is guessed from its output instead.
    const std::string &activity() const { return m_activity; }
    // Why it's blocked: "permission", "question", "auth", or "".
    const std::string &kind() const { return m_kind; }
    // What it says about it, decoded and trimmed; "" when nothing.
    const std::string &message() const { return m_message; }
    // Its last report was an error; until the next one.
    bool failed() const { return m_failed; }
    // Concise live 1-line summary of what the agent is currently doing or
    // its latest substantive reply/question (from screen inspection, hooks,
    // or OSC 7501 messages).
    const std::string &statusText() const { return m_statusText; }
    // Running background tasks reported by the CLI (e.g. agy "2 task(s)").
    int bgTasks() const { return m_bgTasks; }
    // True when the agent is at its prompt and its last reply asks a question.
    bool awaitingReply() const { return m_awaitingReply; }
    // Unix epoch milliseconds of the last meaningful activity/status change.
    int64_t lastActivityAt() const { return m_lastActivityAt; }
    // Immediately inspect the rendered screen (also triggered on damage settle).
    void inspectNow() { inspectLiveScreen(); }
    // A Claude Code hook said this ("working", "blocked", "done" or "idle").
    // Only counts while the agent hasn't reported over OSC 7501, which is
    // first-hand and quicker.
    void hook(const std::string &state, const std::string &kind, const std::string &summary = {},
              const std::string &tool = {});
    Value promptFixture() const;
    std::vector<std::string> visibleTail() const;
    void restoreHistory(const Value &history) { m_observer.restoreHistory(history); }
    const Observer &observer() const { return m_observer; }
    bool answer(const std::string &request, const std::string &choice, const std::string &text = {});

    // Set in the agent's environment as well as crewd's own, NAME=value.
    void setEnvironment(const std::vector<std::string> &entries) { m_environment = entries; }

    // How many windows show this agent: output while none does marks it for
    // attention once the agent goes quiet, and a window showing it clears that.
    void addViewer();
    void removeViewer();

    // The command is run as given; the Daemon decides what it is (normally
    // the user's login shell running the agent, so it gets the user's PATH).
    void setCommand(const std::vector<std::string> &command) { m_command = command; }
    const std::vector<std::string> &command() const { return m_command; }

    // Starts the process at this size, once; later calls only resize.
    void attach(int rows, int cols);
    void start();
    void stop();
    void resize(int rows, int cols);

    // Input, as the window hands it over.
    void key(VTermKey key, VTermModifier mod);
    void character(uint32_t c, VTermModifier mod);
    void writeRaw(const std::string &bytes);
    void paste(const std::string &text);
    // Types a message from another agent and presses Enter, if the agent is
    // idle with nothing half typed and no question pending. One line.
    bool sendMessage(const std::string &text);
    void mouseMove(int row, int col, VTermModifier mod);
    void mouseButton(int button, bool pressed, VTermModifier mod);
    int mouseMode() const { return m_mouseMode; }
    bool altScreen() const { return m_altScreen; }

    // What a window paints. Line 0 is the oldest line of scrollback; the
    // screen's rows follow it.
    int rows() const { return m_rows; }
    int cols() const { return m_cols; }
    int scrollbackLines() const { return int(m_scrollback.size()); }
    VTermScreenCell cell(int line, int col) const;
    // One line of scrollback, as it was pushed, or a row of the screen.
    const Cells &scrollbackLine(int line) const { return m_scrollback[size_t(line)]; }
    Cells screenRow(int row) const;
    VTermPos cursor() const { return m_cursor; }
    bool cursorVisible() const { return m_cursorVisible; }
    // The text from one place to another, a line of text to a row.
    std::string text(int fromLine, int fromCol, int toLine, int toCol) const;

    // Feeds bytes as if the process wrote them; the tests use it.
    void feed(const std::string &bytes);

private:
    static int onDamage(VTermRect rect, void *user);
    static int onMoveCursor(VTermPos pos, VTermPos old, int visible, void *user);
    static int onTermProp(VTermProp prop, VTermValue *value, void *user);
    static int onBell(void *user);
    static int onPushLine(int cols, const VTermScreenCell *cells, void *user);
    static int onPopLine(int cols, VTermScreenCell *cells, void *user);
    static int onClearScrollback(void *user);
    static void onOutput(const char *bytes, size_t length, void *user);
    static int onOsc(int command, VTermStringFragment frag, void *user);

    static void fire(const std::function<void()> &event) {
        if (event)
            event();
    }
    void readOutput();
    bool readyForMessage() const;
    void flushInput();
    void reap();
    void finish(int status);
    void noteInput();
    void noteOutput();
    void setBusy(bool busy);
    void markForAttention();
    void report(const std::string &payload);
    void titleSignal();
    void setActivity(const std::string &activity, const std::string &kind = {}, const std::string &message = {},
                     bool failed = false, bool newRecord = false);

    std::string m_id, m_agent, m_directory, m_name, m_title, m_titleBuffer, m_problemDetail;
    Problem m_problem = NoProblem;
    std::vector<std::string> m_command, m_environment;
    VTerm *m_vt = nullptr;
    VTermScreen *m_screen = nullptr;
    int m_rows = 24, m_cols = 80;
    VTermPos m_cursor{0, 0};
    bool m_cursorVisible = true;
    bool m_altScreen = false;
    int m_mouseMode = VTERM_PROP_MOUSE_NONE;
    std::deque<Cells> m_scrollback;

    int m_master = -1;
    pid_t m_pid = 0;
    bool m_started = false;
    int m_exitCode = 0;
    Loop::Id m_watch = 0;
    std::string m_pending;
    Timer m_reapRetry, m_kill;

    bool m_skipPermissions = false;
    std::string m_conversation;
    int m_viewers = 0;
    bool m_busy = false;
    bool m_attention = false;
    Timer m_quiet, m_settle, m_answerFollowUp, m_inspect, m_reconcile;
    std::string m_answerFollowUpBytes;
    bool m_possibleDraft = false;
    Observer m_observer;
    bool m_manualInput = false, m_ambiguous = false, m_awaitingNextQuestion = false;
    std::vector<std::string> m_answeredVisible;
    void observeScreen();
    void inspectLiveScreen();
    void reconcileActivity();
    struct Report { std::string state, kind, message; };
    std::map<std::string, Report> m_reports;
    std::string m_activeReport;
    std::string m_activity, m_kind, m_message, m_oscBuffer;
    std::string m_statusText, m_hookStatus;
    int m_bgTasks = 0;
    bool m_awaitingReply = false;
    int64_t m_lastActivityAt = 0;
    bool m_failed = false;
    // Since it started: whether it has said what it's doing in any way, and
    // whether over OSC 7501.
    bool m_signalled = false, m_reported = false;
    std::chrono::steady_clock::time_point m_lastInput{};
    std::chrono::steady_clock::time_point m_lastOutput{};
};

} // namespace crewd
