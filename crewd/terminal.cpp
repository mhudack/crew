#include "terminal.h"

#include "inspector.h"
#include "system.h"

#include <algorithm>
#include <cerrno>
#include <csignal>
#include <cstring>
#include <fcntl.h>
#ifdef __APPLE__
#if __has_include(<util.h>)
#include <util.h>
#else
// The SDK zig cross-compiles with leaves out util.h; forkpty is in libSystem.
#include <termios.h>
extern "C" int forkpty(int *, char *, struct termios *, struct winsize *);
#endif
#else
#include <pty.h>
#endif
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

namespace crewd {

namespace {

// Lines kept above the screen, per agent.
constexpr size_t scrollbackLimit = 10000;

// Output this soon after a key press is the agent echoing what was typed,
// not the agent working.
constexpr auto echoWindow = std::chrono::milliseconds(400);

// How long an agent has to be silent to count as done and waiting.
constexpr int quietMs = 1500;

// The environment an agent starts with: crewd's own, as a terminal's, and
// what crewd adds for it.
std::vector<std::string> agentEnvironment(const std::vector<std::string> &extra) {
    std::vector<std::string> entries;
    std::vector<std::string> overridden = {"AGY_CLI_OSC7501"};
    for (const std::string &entry : extra)
        overridden.push_back(entry.substr(0, entry.find('=')));
    for (char **entry = environ; entry && *entry; ++entry) {
        const std::string text = *entry;
        const std::string name = text.substr(0, text.find('='));
        // Crew sets these three. The others are set when crewd itself was
        // started from an agent; a child agent would take them to mean it is
        // running nested inside another.
        if (name == "TERM" || name == "COLORTERM" || name == "TERM_PROGRAM" || name == "CLAUDECODE"
            || name == "CLAUDE_CODE_ENTRYPOINT" || name == "ANTIGRAVITY_AGENT"
            || name == "ANTIGRAVITY_CONVERSATION_ID" || name == "ANTIGRAVITY_ROOT_CONVERSATION_ID"
            || name == "ANTIGRAVITY_TRAJECTORY_ID" || name == "ANTIGRAVITY_LS_ADDRESS"
            || name == "ANTIGRAVITY_CSRF_TOKEN" || name == "ANTIGRAVITY_SOURCE_METADATA"
            || name == "ANTIGRAVITY_PROJECT_ID" || name == "ANTIGRAVITY_AGENTAPI_EXE"
            || name == "ANTIGRAVITY_LS_VERSION"
            || std::find(overridden.begin(), overridden.end(), name) != overridden.end())
            continue;
        entries.push_back(text);
    }
    entries.push_back("TERM=xterm-256color");
    entries.push_back("COLORTERM=truecolor");
    entries.push_back("TERM_PROGRAM=crew");
    // Antigravity reports what it's doing over OSC 7501 for sure with this.
    entries.push_back("AGY_CLI_OSC7501=on");
    entries.insert(entries.end(), extra.begin(), extra.end());
    return entries;
}

// The OSC an agent reports what it's doing with, and asks whether the
// terminal understands it (Program Status Protocol).
constexpr int statusOsc = 7501;
// How much of what an agent says about its state is kept, in characters.
constexpr size_t messageLimit = 200;

std::string decodeBase64(const std::string &text) {
    std::string out;
    uint32_t bits = 0;
    int count = 0;
    for (const char c : text) {
        int value;
        if (c >= 'A' && c <= 'Z')
            value = c - 'A';
        else if (c >= 'a' && c <= 'z')
            value = c - 'a' + 26;
        else if (c >= '0' && c <= '9')
            value = c - '0' + 52;
        else if (c == '+' || c == '-')
            value = 62;
        else if (c == '/' || c == '_')
            value = 63;
        else
            continue;
        bits = bits << 6 | uint32_t(value);
        count += 6;
        if (count >= 8) {
            count -= 8;
            out += char((bits >> count) & 0xff);
        }
    }
    return out;
}

// A message for one line: control characters become spaces, it's trimmed,
// and at most messageLimit characters of it are kept, whole ones.
std::string cleanMessage(const std::string &text) {
    std::string clean;
    for (const char c : text)
        clean += (static_cast<unsigned char>(c) < 0x20 || c == 0x7f) ? ' ' : c;
    clean = trimmed(clean);
    size_t characters = 0;
    for (size_t i = 0; i < clean.size(); ++i) {
        if ((static_cast<unsigned char>(clean[i]) & 0xc0) == 0x80)
            continue;
        if (++characters > messageLimit) {
            clean.resize(i);
            return trimmed(clean) + "…";
        }
    }
    return clean;
}

// Free-text answer for an "Other" / "Type something" prompt choice: single
// line, no control characters, bounded to a reasonable size.
std::string sanitizeAnswerText(const std::string &text) {
    std::string clean;
    clean.reserve(std::min<size_t>(text.size(), 4000));
    for (const char c : text) {
        const unsigned char u = static_cast<unsigned char>(c);
        if (c == '\r' || c == '\n' || c == '\t') {
            clean += ' ';
        } else if (u >= 0x20 && u != 0x7f) {
            clean += c;
        }
    }
    clean = trimmed(clean);
    if (clean.size() > 4000) {
        size_t cut = 4000;
        while (cut > 0 && (static_cast<unsigned char>(clean[cut]) & 0xc0) == 0x80)
            --cut;
        clean.resize(cut);
        clean = trimmed(clean);
    }
    return clean;
}

// Whether a title starts with a Braille character (U+2800 to U+28FF), the
// spinner Codex shows there while it works.
bool startsWithBraille(const std::string &title) {
    return title.size() >= 3 && static_cast<unsigned char>(title[0]) == 0xe2
        && (static_cast<unsigned char>(title[1]) & 0xfc) == 0xa0;
}

} // namespace

Terminal::Terminal(std::string id, std::string agent, std::string directory)
    : m_id(std::move(id)), m_agent(std::move(agent)), m_directory(std::move(directory)) {
    m_name = fileName(m_directory);
    if (m_name.empty())
        m_name = m_directory;

    m_vt = vterm_new(m_rows, m_cols);
    vterm_set_utf8(m_vt, 1);
    vterm_output_set_callback(m_vt, &Terminal::onOutput, this);
    m_screen = vterm_obtain_screen(m_vt);

    static const VTermScreenCallbacks callbacks = [] {
        VTermScreenCallbacks c;
        std::memset(&c, 0, sizeof c);
        c.damage = &Terminal::onDamage;
        c.movecursor = &Terminal::onMoveCursor;
        c.settermprop = &Terminal::onTermProp;
        c.bell = &Terminal::onBell;
        c.sb_pushline = &Terminal::onPushLine;
        c.sb_popline = &Terminal::onPopLine;
        c.sb_clear = &Terminal::onClearScrollback;
        return c;
    }();
    vterm_screen_set_callbacks(m_screen, &callbacks, this);
    // libvterm leaves OSC 7501 to whoever hosts it.
    static const VTermStateFallbacks fallbacks = [] {
        VTermStateFallbacks f;
        std::memset(&f, 0, sizeof f);
        f.osc = &Terminal::onOsc;
        return f;
    }();
    vterm_screen_set_unrecognised_fallbacks(m_screen, &fallbacks, this);
    vterm_screen_set_damage_merge(m_screen, VTERM_DAMAGE_SCROLL);
    vterm_screen_enable_altscreen(m_screen, 1);
    vterm_screen_enable_reflow(m_screen, true);
    vterm_screen_reset(m_screen, 1);

    m_settle.setSingleShot(true);
    m_settle.setCallback([this] { observeScreen(); });
    m_inspect.setSingleShot(true);
    m_inspect.setCallback([this] { inspectLiveScreen(); });
    m_reconcile.setSingleShot(true);
    m_reconcile.setCallback([this] { reconcileActivity(); });
    m_answerFollowUp.setSingleShot(true);
    m_answerFollowUp.setCallback([this] {
        if (!running() || m_master < 0 || m_answerFollowUpBytes.empty()) {
            m_answerFollowUpBytes.clear();
            return;
        }
        const std::string payload = std::move(m_answerFollowUpBytes);
        m_answerFollowUpBytes.clear();
        m_lastInput = std::chrono::steady_clock::now();
        const bool sent = ::write(m_master, payload.data(), payload.size()) == ssize_t(payload.size());
        m_observer.submitted(sent);
        if (sent && m_awaitingNextQuestion && m_activity == "blocked" && m_kind == "question")
            m_settle.start(250);
    });
    m_quiet.setSingleShot(true);
    m_quiet.setInterval(quietMs);
    m_quiet.setCallback([this] {
        setBusy(false);
        if (m_viewers == 0)
            markForAttention();
    });

    m_reapRetry.setInterval(200);
    m_reapRetry.setCallback([this] { reap(); });
    m_kill.setSingleShot(true);
}

Terminal::~Terminal() {
    if (m_watch)
        Loop::instance().unwatch(m_watch);
    if (m_pid > 0) {
        ::kill(-m_pid, SIGHUP);
        ::waitpid(m_pid, nullptr, WNOHANG);
    }
    if (m_master >= 0)
        ::close(m_master);
    vterm_free(m_vt);
}

void Terminal::setName(const std::string &name) {
    const std::string clean = trimmed(name);
    if (clean.empty() || clean == m_name)
        return;
    m_name = clean;
    fire(on.name);
}

void Terminal::addViewer() {
    ++m_viewers;
    if (m_attention) {
        m_attention = false;
        fire(on.attention);
    }
}

void Terminal::removeViewer() { m_viewers = std::max(0, m_viewers - 1); }

void Terminal::markForAttention() {
    if (m_attention)
        return;
    m_attention = true;
    fire(on.attention);
}

void Terminal::attach(int rows, int cols) {
    resize(rows, cols);
    if (!m_started)
        start();
}

void Terminal::start() {
    if (m_pid > 0 || m_command.empty())
        return;

    // Everything the child needs is made before the fork: after it, only
    // async-signal-safe calls are allowed.
    std::vector<std::string> environment = agentEnvironment(m_environment);
    std::vector<char *> envp, argv;
    for (std::string &entry : environment)
        envp.push_back(entry.data());
    envp.push_back(nullptr);
    std::vector<std::string> command = m_command;
    for (std::string &arg : command)
        argv.push_back(arg.data());
    argv.push_back(nullptr);
    const std::string directory = m_directory;

    struct winsize size {};
    size.ws_row = static_cast<unsigned short>(m_rows);
    size.ws_col = static_cast<unsigned short>(m_cols);

    int master = -1;
    const pid_t pid = ::forkpty(&master, nullptr, nullptr, &size);
    if (pid < 0) {
        m_problem = CantStart;
        m_problemDetail = std::strerror(errno);
        m_started = true;
        fire(on.state);
        return;
    }
    if (pid == 0) {
        if (::chdir(directory.c_str()) != 0)
            _exit(126);
        // execvp looks the program up on this PATH; macOS has no execvpe.
        environ = envp.data();
        ::execvp(argv[0], argv.data());
        _exit(127);
    }

    m_master = master;
    m_pid = pid;
    // A new run may be another version of the agent: it says again how it
    // reports, if it does.
    m_signalled = m_reported = false;
    m_reports.clear();
    m_ambiguous = m_manualInput = m_awaitingNextQuestion = false;
    m_answeredVisible.clear();
    m_answerFollowUp.stop();
    m_answerFollowUpBytes.clear();
    m_activeReport.clear();
    m_possibleDraft = false;
    m_statusText.clear();
    m_hookStatus.clear();
    m_bgTasks = 0;
    m_awaitingReply = false;
    m_lastActivityAt = nowMs();
    m_inspect.stop();
    m_reconcile.stop();
    m_observer.transition("started", {}, "process");
    m_oscBuffer.clear();
    m_started = true;
    m_problem = NoProblem;
    m_problemDetail.clear();
    m_exitCode = 0;
    ::fcntl(m_master, F_SETFL, ::fcntl(m_master, F_GETFL) | O_NONBLOCK);
    ::fcntl(m_master, F_SETFD, FD_CLOEXEC);
    m_watch = Loop::instance().watch(m_master, [this] { readOutput(); }, [this] { flushInput(); });
    Loop::instance().setWritable(m_watch, !m_pending.empty());
    fire(on.state);
}

void Terminal::stop() {
    m_answerFollowUp.stop();
    m_answerFollowUpBytes.clear();
    m_awaitingNextQuestion = false;
    m_answeredVisible.clear();
    if (m_pid <= 0)
        return;
    // forkpty makes the child a session leader, so this reaches everything it
    // started in its terminal too.
    ::kill(-m_pid, SIGHUP);
    const pid_t pid = m_pid;
    m_kill.setCallback([this, pid] {
        if (m_pid == pid)
            ::kill(-pid, SIGKILL);
    });
    m_kill.start(3000);
}

void Terminal::resize(int rows, int cols) {
    rows = std::max(2, rows);
    cols = std::max(10, cols);
    if (rows == m_rows && cols == m_cols)
        return;
    m_rows = rows;
    m_cols = cols;
    vterm_set_size(m_vt, rows, cols);
    vterm_screen_flush_damage(m_screen);
    if (m_master >= 0) {
        struct winsize size {};
        size.ws_row = static_cast<unsigned short>(rows);
        size.ws_col = static_cast<unsigned short>(cols);
        ::ioctl(m_master, TIOCSWINSZ, &size);
    }
    fire(on.resized);
}

void Terminal::noteInput() {
    m_lastInput = std::chrono::steady_clock::now();
    m_answerFollowUp.stop();
    m_answerFollowUpBytes.clear();
    m_awaitingNextQuestion = false;
    m_answeredVisible.clear();
    if (m_activity == "blocked") {
        m_manualInput = true;
        m_settle.stop();
        if (m_observer.invalidate())
            fire(on.activity);
    }
}

void Terminal::observeScreen() {
    if (m_activity != "blocked" || m_manualInput || m_ambiguous || m_answerFollowUp.active())
        return;
    const auto visible = visibleTail();
    if (m_awaitingNextQuestion) {
        if (visible == m_answeredVisible)
            return;
        m_awaitingNextQuestion = false;
        m_answeredVisible.clear();
        m_observer.rearmForNextQuestion();
    }
    if (m_observer.observe(visible))
        fire(on.activity);
}

void Terminal::inspectLiveScreen() {
    if (!running())
        return;
    const ScreenInspection insp = inspectScreen(m_agent, visibleTail());

    // Reconcile stuck working/idle states against the live CLI prompt footer.
    if (m_activity == "working" && insp.inferredActivity == "idle") {
        if (!m_reconcile.active())
            m_reconcile.start(2500);
    } else {
        m_reconcile.stop();
        if (insp.inferredActivity == "working" && (m_activity == "idle" || m_activity == "done") && !m_manualInput) {
            if (!insp.statusText.empty())
                m_statusText = insp.statusText;
            m_bgTasks = insp.bgTasks;
            setActivity("working");
            return;
        }
    }

    std::string nextStatus;
    if (m_activity == "blocked") {
        nextStatus = m_message;
        if (nextStatus.empty())
            nextStatus = m_observer.snapshot()["request"]["question"].toString();
        if (nextStatus.empty())
            nextStatus = insp.statusText;
    } else if (m_activity == "working") {
        if (!insp.statusText.empty())
            nextStatus = insp.statusText;
        else if (!m_hookStatus.empty())
            nextStatus = m_hookStatus;
        else
            nextStatus = m_message;
    } else {
        // Done / idle: prefer the latest substantive line on screen (avoids stale
        // window titles or empty agy titles), falling back to OSC 7501 done message.
        nextStatus = !insp.statusText.empty() ? insp.statusText : m_message;
    }

    const int nextBg = insp.bgTasks;
    const bool nextAwaiting = (m_activity != "working" && m_activity != "blocked") && insp.awaitingReply;
    const bool statusChanged = nextStatus != m_statusText;
    if (statusChanged || nextBg != m_bgTasks || nextAwaiting != m_awaitingReply) {
        m_statusText = std::move(nextStatus);
        m_bgTasks = nextBg;
        m_awaitingReply = nextAwaiting;
        if (statusChanged)
            m_lastActivityAt = nowMs();
        fire(on.activity);
    }
}

void Terminal::reconcileActivity() {
    if (!running() || m_activity != "working")
        return;
    if (std::chrono::steady_clock::now() - m_lastOutput < std::chrono::milliseconds(2000)) {
        m_reconcile.start(1500);
        return;
    }
    const ScreenInspection insp = inspectScreen(m_agent, visibleTail());
    if (insp.inferredActivity != "idle")
        return;
    // Clear stale working entries in m_reports so subsequent OSC clears don't
    // resurrect an already-finished turn.
    for (auto it = m_reports.begin(); it != m_reports.end();) {
        if (it->second.state == "working")
            it = m_reports.erase(it);
        else
            ++it;
    }
    if (!m_activeReport.empty() && !m_reports.count(m_activeReport))
        m_activeReport.clear();
    m_bgTasks = insp.bgTasks;
    m_awaitingReply = insp.awaitingReply;
    const std::string summary = !insp.statusText.empty() ? insp.statusText : m_message;
    m_statusText = summary;
    setActivity("done", {}, summary);
}

Value Terminal::promptFixture() const {
    return m_observer.fixture(visibleTail());
}

std::vector<std::string> Terminal::visibleTail() const {
    std::vector<std::string> visible;
    // Read the rendered grid only. Never interpret old scrollback as a prompt.
    for (int row = std::max(0, m_rows - 32); row < m_rows; ++row) {
        const int line = scrollbackLines() + row;
        auto str = trimmed(text(line, 0, line, m_cols - 1));
        if (!str.empty())
            visible.push_back(std::move(str));
    }
    return visible;
}

bool Terminal::answer(const std::string &request, const std::string &choice, const std::string &text) {
    if (!running() || !m_observer.pending() || request.empty())
        return false;
    // Drain output already waiting in the PTY even if the socket fired first.
    readOutput();
    if (!running() || m_settle.active() || m_manualInput || !m_pending.empty() || m_answerFollowUp.active())
        return false;
    observeScreen();
    std::string cleanText;
    if (!text.empty()) {
        cleanText = sanitizeAnswerText(text);
        if (cleanText.empty() || !m_observer.isFreeTextChoice(request, choice))
            return false;
    }
    const bool wasQuestion = m_activity == "blocked" && m_kind == "question";
    const auto priorVisible = wasQuestion ? visibleTail() : std::vector<std::string>{};
    const auto bytes = m_observer.take(request, choice);
    if (bytes.empty())
        return false;
    // Never queue an approval behind a slow PTY. It might reach a later
    // prompt. Consume the request even if the write fails.
    if (wasQuestion) {
        m_lastInput = std::chrono::steady_clock::now();
        m_settle.stop();
        m_awaitingNextQuestion = true;
        m_answeredVisible = priorVisible;
    } else {
        noteInput();
    }
    const bool sent = ::write(m_master, bytes.data(), bytes.size()) == ssize_t(bytes.size());
    m_observer.submitted(sent);
    if (sent && !cleanText.empty()) {
        m_answerFollowUpBytes = cleanText + "\r";
        m_answerFollowUp.start(100);
    } else if (sent && wasQuestion) {
        m_settle.start(250);
    }
    fire(on.activity);
    return sent;
}

void Terminal::key(VTermKey key, VTermModifier mod) {
    noteInput();
    // Don't type another agent's message into a line someone is editing.
    m_possibleDraft = key != VTERM_KEY_ENTER || mod != VTERM_MOD_NONE;
    vterm_keyboard_key(m_vt, key, mod);
}

void Terminal::character(uint32_t c, VTermModifier mod) {
    noteInput();
    m_possibleDraft = true;
    vterm_keyboard_unichar(m_vt, c, mod);
}

void Terminal::writeRaw(const std::string &bytes) {
    noteInput();
    if (!bytes.empty())
        m_possibleDraft = bytes.back() != '\r' && bytes.back() != '\n';
    onOutput(bytes.data(), bytes.size(), this);
}

bool Terminal::readyForMessage() const {
    if (!running() || m_activity == "working" || m_activity == "blocked" || busy() ||
        m_observer.pending() || !m_pending.empty())
        return false;
    if (!m_possibleDraft)
        return true;

    // Backspace, Escape and navigation can leave the draft flag set forever.
    // Let agy echo the last key before trusting its empty, single-line editor.
    // Match the whole frame above the status footer, never a '>' in history.
    if (m_agent != "agy" || (m_activity != "idle" && m_activity != "done") ||
        m_rows < 4 || std::chrono::steady_clock::now() - m_lastInput < echoWindow)
        return false;
    const int footer = scrollbackLines() + m_rows - 1;
    const auto row = [&](int line) { return text(line, 0, line, m_cols - 1); };
    if (row(footer - 2) != ">")
        return false;
    std::string rule;
    for (int col = 0; col < m_cols; ++col)
        rule += "─";
    return row(footer - 3) == rule && row(footer - 1) == rule;
}

bool Terminal::sendMessage(const std::string &text) {
    if (text.empty() || text.find_first_of("\r\n") != std::string::npos)
        return false;
    readOutput();
    if (!readyForMessage())
        return false;
    paste(text);
    key(VTERM_KEY_ENTER, VTERM_MOD_NONE);
    return true;
}

void Terminal::paste(const std::string &text) {
    noteInput();
    m_possibleDraft = true;
    // Lines end in a carriage return, as typed.
    std::string normalized;
    normalized.reserve(text.size());
    for (size_t i = 0; i < text.size(); ++i) {
        if (text[i] == '\r' && i + 1 < text.size() && text[i + 1] == '\n')
            continue;
        normalized += text[i] == '\n' ? '\r' : text[i];
    }
    vterm_keyboard_start_paste(m_vt);
    onOutput(normalized.data(), normalized.size(), this);
    vterm_keyboard_end_paste(m_vt);
}

void Terminal::mouseMove(int row, int col, VTermModifier mod) { vterm_mouse_move(m_vt, row, col, mod); }

void Terminal::mouseButton(int button, bool pressed, VTermModifier mod) {
    noteInput();
    vterm_mouse_button(m_vt, button, pressed, mod);
}

Cells Terminal::screenRow(int row) const {
    Cells cells(static_cast<size_t>(m_cols));
    for (int col = 0; col < m_cols; ++col)
        if (!vterm_screen_get_cell(m_screen, VTermPos{row, col}, &cells[size_t(col)]))
            cells[size_t(col)] = blankCell();
    return cells;
}

VTermScreenCell Terminal::cell(int line, int col) const {
    const int scrollback = int(m_scrollback.size());
    if (line < scrollback) {
        const Cells &row = m_scrollback[size_t(line)];
        return col < int(row.size()) ? row[size_t(col)] : blankCell();
    }
    VTermScreenCell cell;
    if (!vterm_screen_get_cell(m_screen, VTermPos{line - scrollback, col}, &cell))
        return blankCell();
    return cell;
}

std::string Terminal::text(int fromLine, int fromCol, int toLine, int toCol) const {
    std::string all;
    for (int line = fromLine; line <= toLine; ++line) {
        const int first = line == fromLine ? fromCol : 0;
        const int last = line == toLine ? toCol : m_cols - 1;
        std::string text;
        for (int col = first; col <= last; ++col) {
            const VTermScreenCell c = cell(line, col);
            // The right half of a wide character holds no character of its own.
            if (c.chars[0] == uint32_t(-1))
                continue;
            if (c.chars[0] == 0) {
                text += ' ';
                continue;
            }
            for (int i = 0; i < VTERM_MAX_CHARS_PER_CELL && c.chars[i]; ++i)
                appendUtf8(text, c.chars[i]);
            if (c.width > 1)
                col += c.width - 1;
        }
        while (!text.empty() && text.back() == ' ')
            text.pop_back();
        if (line > fromLine)
            all += '\n';
        all += text;
    }
    return all;
}

void Terminal::feed(const std::string &bytes) {
    vterm_input_write(m_vt, bytes.data(), bytes.size());
    vterm_screen_flush_damage(m_screen);
}

void Terminal::readOutput() {
    char buffer[65536];
    bool any = false;
    for (;;) {
        const ssize_t n = ::read(m_master, buffer, sizeof buffer);
        if (n > 0) {
            vterm_input_write(m_vt, buffer, size_t(n));
            any = true;
            continue;
        }
        if (n < 0 && errno == EINTR)
            continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
            break;
        // EOF, or EIO once nothing holds the terminal open: the agent is gone.
        Loop::instance().setReadable(m_watch, false);
        Loop::instance().setWritable(m_watch, false);
        reap();
        if (m_pid > 0)
            m_reapRetry.start();
        break;
    }
    if (any) {
        m_lastOutput = std::chrono::steady_clock::now();
        vterm_screen_flush_damage(m_screen);
        noteOutput();
    }
}

void Terminal::flushInput() {
    while (!m_pending.empty() && m_master >= 0) {
        const ssize_t n = ::write(m_master, m_pending.data(), m_pending.size());
        if (n > 0) {
            m_pending.erase(0, size_t(n));
            continue;
        }
        if (n < 0 && errno == EINTR)
            continue;
        break;
    }
    if (m_watch)
        Loop::instance().setWritable(m_watch, !m_pending.empty() && m_master >= 0);
}

void Terminal::reap() {
    if (m_pid <= 0)
        return;
    int status = 0;
    const pid_t result = ::waitpid(m_pid, &status, WNOHANG);
    if (result == 0)
        return;
    m_reapRetry.stop();
    finish(result == m_pid ? status : 0);
}

void Terminal::finish(int status) {
    m_pid = 0;
    m_kill.stop();
    if (WIFEXITED(status))
        m_exitCode = WEXITSTATUS(status);
    else if (WIFSIGNALED(status))
        m_exitCode = 128 + WTERMSIG(status);
    if (m_exitCode == 126) {
        m_problem = NoFolder;
    } else if (m_exitCode == 127) {
        m_problem = NotInstalled;
        m_problemDetail = m_command.empty() ? std::string() : m_command[0];
    }
    if (m_watch) {
        Loop::instance().unwatch(m_watch);
        m_watch = 0;
    }
    ::close(m_master);
    m_master = -1;
    m_pending.clear();
    m_answerFollowUp.stop();
    m_answerFollowUpBytes.clear();
    m_awaitingNextQuestion = false;
    m_answeredVisible.clear();
    m_quiet.stop();
    m_inspect.stop();
    m_reconcile.stop();
    m_signalled = m_reported = false;
    m_statusText.clear();
    m_hookStatus.clear();
    m_bgTasks = 0;
    m_awaitingReply = false;
    m_lastActivityAt = nowMs();
    setActivity({});
    m_observer.transition("exited", {}, "process");
    setBusy(false);
    fire(on.state);
}

void Terminal::noteOutput() {
    // An agent that says what it's doing needn't be guessed at.
    if (m_signalled)
        return;
    if (std::chrono::steady_clock::now() - m_lastInput < echoWindow)
        return;
    setBusy(true);
    m_quiet.start();
}

void Terminal::setActivity(const std::string &activity, const std::string &kind, const std::string &message,
                           bool failed, bool newRecord) {
    if (!activity.empty()) {
        m_signalled = true;
        m_quiet.stop();
    }
    const bool blocked = activity == "blocked";
    const std::string newKind = blocked ? kind : std::string();
    if (!newRecord && activity == m_activity && newKind == m_kind && message == m_message && failed == m_failed)
        return;
    m_settle.stop();
    m_answerFollowUp.stop();
    m_answerFollowUpBytes.clear();
    m_reconcile.stop();
    m_manualInput = false;
    m_awaitingNextQuestion = false;
    m_answeredVisible.clear();
    const auto source = m_reported ? "osc7501" : m_agent == "codex" ? "title" : "hook";
    m_observer.transition(failed ? "error" : activity, newKind, source);
    if (blocked)
        m_settle.start(150);
    const bool finished = activity == "done" && m_activity != "done";
    m_activity = activity;
    m_kind = newKind;
    m_message = message;
    m_failed = failed;
    if (activity != "working")
        m_hookStatus.clear();
    if (activity == "working" || activity == "blocked")
        m_awaitingReply = false;
    if (!message.empty())
        m_statusText = message;
    else if (activity == "working" && !m_hookStatus.empty())
        m_statusText = m_hookStatus;
    m_lastActivityAt = nowMs();
    if (running() && !activity.empty())
        m_inspect.start(350);
    if (m_signalled || activity.empty())
        m_busy = activity == "working";
    if (finished && m_viewers == 0)
        markForAttention();
    fire(on.activity);
}

// One report: state=…[:kind=…][:app=…][:msg=<base64>], replacing the last.
void Terminal::report(const std::string &payload) {
    std::string state, kind, message, id;
    size_t start = 0;
    while (start <= payload.size()) {
        size_t end = payload.find(':', start);
        if (end == std::string::npos)
            end = payload.size();
        const std::string field = payload.substr(start, end - start);
        const size_t equals = field.find('=');
        const std::string key = field.substr(0, equals);
        const std::string value = equals == std::string::npos ? std::string() : field.substr(equals + 1);
        if (key == "state")
            state = value;
        else if (key == "id")
            id = value;
        else if (key == "kind")
            kind = value;
        else if (key == "msg")
            message = cleanMessage(decodeBase64(value));
        start = end + 1;
    }
    if (state != "clear" && state != "blocked" && state != "working" && state != "done" &&
        state != "error" && state != "idle")
        return;
    if (kind != "question" && kind != "auth" && kind != "permission")
        kind.clear();
    if (id.size() > 128 || (!m_reports.count(id) && m_reports.size() >= 64))
        return;
    if (state == "clear")
        m_reports.erase(id);
    else
        m_reports[id] = {state, kind, message};
    // A sibling finishing cannot clear another task's question.
    auto priority = [](const std::string &s) {
        return s == "blocked" ? 5 : s == "error" ? 4 : s == "working" ? 3 : s == "done" ? 2 : 1;
    };
    auto best = m_reports.find(m_activeReport);
    for (auto it = m_reports.begin(); it != m_reports.end(); ++it)
        if (best == m_reports.end() || priority(it->second.state) > priority(best->second.state))
            best = it;
    const bool ambiguous = std::count_if(m_reports.begin(), m_reports.end(), [](const auto &r) {
        return r.second.state == "blocked";
    }) > 1;
    const bool changedScope = ambiguous != m_ambiguous;
    m_ambiguous = ambiguous;
    const auto previous = m_activeReport;
    m_activeReport = best == m_reports.end() ? "" : best->first;
    if (best != m_reports.end()) {
        state = best->second.state;
        kind = best->second.kind;
        message = best->second.message;
    }
    const bool newRecord = !m_reported || changedScope || previous != m_activeReport;
    m_reported = true;
    m_signalled = true;
    m_quiet.stop();
    if (state == "error")
        setActivity("done", kind, message, true, newRecord);
    else if (state == "working" || state == "blocked" || state == "done" || state == "idle")
        setActivity(state, kind, message, false, newRecord);
    else if (state == "clear")
        setActivity({});
}

void Terminal::hook(const std::string &state, const std::string &kind, const std::string &summary,
                    const std::string &tool) {
    if (!running() || m_agent != "claude")
        return;
    bool hookUpdatedStatus = false;
    if (state == "working" && !summary.empty()) {
        const std::string clean = cleanMessage(summary);
        if (!clean.empty() && clean != m_hookStatus) {
            m_hookStatus = clean;
            if (m_activity == "working" || !m_reported) {
                m_statusText = clean;
                m_lastActivityAt = nowMs();
                hookUpdatedStatus = true;
            }
        }
    }
    if (!tool.empty()) {
        m_observer.tool(tool);
        if (m_reported || state == m_activity) {
            fire(on.activity);
            hookUpdatedStatus = false;
        }
    }
    if (m_reported) {
        if (hookUpdatedStatus)
            fire(on.activity);
        return;
    }
    if (state == "working" || state == "blocked" || state == "done" || state == "idle") {
        // A generic notification can arrive after a more specific permission hook.
        if (state == "blocked" && state == m_activity && kind == m_kind && summary.empty())
            return;
        setActivity(state, kind, state == "blocked" ? cleanMessage(summary) : std::string());
        if (hookUpdatedStatus && state == m_activity)
            fire(on.activity);
    }
}

// Codex says in its title when it's working or waiting for an answer; that
// counts until it reports over OSC 7501.
void Terminal::titleSignal() {
    if (m_reported || m_agent != "codex")
        return;
    if (startsWith(m_title, "[ . ] Action Required") || startsWith(m_title, "[ ! ] Action Required"))
        setActivity("blocked", "permission");
    else if (startsWithBraille(m_title))
        setActivity("working");
    else if (m_activity == "working")
        setActivity("done");
    else if (m_activity == "blocked")
        setActivity("idle");
}

void Terminal::setBusy(bool busy) {
    if (busy == m_busy)
        return;
    m_busy = busy;
    fire(on.busy);
}

int Terminal::onDamage(VTermRect rect, void *user) {
    auto *self = static_cast<Terminal *>(user);
    if (self->m_activity == "blocked" && !self->m_manualInput && !self->m_answerFollowUp.active())
        self->m_settle.start(150);
    if (self->running())
        self->m_inspect.start(350);
    if (self->on.rows)
        self->on.rows(rect.start_row, rect.end_row);
    return 1;
}

int Terminal::onMoveCursor(VTermPos pos, VTermPos, int visible, void *user) {
    auto *self = static_cast<Terminal *>(user);
    self->m_cursor = pos;
    self->m_cursorVisible = visible;
    fire(self->on.cursor);
    return 1;
}

int Terminal::onTermProp(VTermProp prop, VTermValue *value, void *user) {
    auto *self = static_cast<Terminal *>(user);
    switch (prop) {
    case VTERM_PROP_TITLE: {
        if (value->string.initial)
            self->m_titleBuffer.clear();
        self->m_titleBuffer.append(value->string.str, value->string.len);
        if (value->string.final && self->m_titleBuffer != self->m_title) {
            self->m_title = self->m_titleBuffer;
            self->titleSignal();
            fire(self->on.title);
        }
        return 1;
    }
    case VTERM_PROP_CURSORVISIBLE:
        self->m_cursorVisible = value->boolean;
        break;
    case VTERM_PROP_ALTSCREEN:
        self->m_altScreen = value->boolean;
        break;
    case VTERM_PROP_MOUSE:
        self->m_mouseMode = value->number;
        break;
    default:
        return 1;
    }
    fire(self->on.cursor);
    return 1;
}

int Terminal::onBell(void *user) {
    auto *self = static_cast<Terminal *>(user);
    if (self->m_viewers == 0)
        self->markForAttention();
    fire(self->on.bell);
    return 1;
}

int Terminal::onPushLine(int cols, const VTermScreenCell *cells, void *user) {
    auto *self = static_cast<Terminal *>(user);
    Cells line(cells, cells + cols);
    // Trailing blanks take no memory in a long scrollback.
    while (!line.empty() && line.back().chars[0] == 0 && VTERM_COLOR_IS_DEFAULT_BG(&line.back().bg))
        line.pop_back();
    self->m_scrollback.push_back(std::move(line));
    if (self->m_scrollback.size() > scrollbackLimit)
        self->m_scrollback.pop_front();
    if (self->on.pushed)
        self->on.pushed(self->m_scrollback.back());
    return 1;
}

int Terminal::onPopLine(int cols, VTermScreenCell *cells, void *user) {
    auto *self = static_cast<Terminal *>(user);
    if (self->m_scrollback.empty())
        return 0;
    const Cells line = std::move(self->m_scrollback.back());
    self->m_scrollback.pop_back();
    for (int col = 0; col < cols; ++col)
        cells[col] = col < int(line.size()) ? line[size_t(col)] : blankCell();
    fire(self->on.popped);
    return 1;
}

int Terminal::onClearScrollback(void *user) {
    auto *self = static_cast<Terminal *>(user);
    self->m_scrollback.clear();
    fire(self->on.cleared);
    return 1;
}

int Terminal::onOsc(int command, VTermStringFragment frag, void *user) {
    if (command != statusOsc)
        return 0;
    auto *self = static_cast<Terminal *>(user);
    if (frag.initial)
        self->m_oscBuffer.clear();
    // Reports are short; anything longer isn't one.
    if (self->m_oscBuffer.size() < 64 * 1024)
        self->m_oscBuffer.append(frag.str, frag.len);
    if (!frag.final)
        return 1;
    const std::string payload = std::move(self->m_oscBuffer);
    self->m_oscBuffer.clear();
    if (payload == "?") {
        // Yes, this terminal understands it.
        static const std::string answer = "\x1b]7501;?\x1b\\";
        onOutput(answer.data(), answer.size(), self);
    } else {
        self->report(payload);
    }
    return 1;
}

void Terminal::onOutput(const char *bytes, size_t length, void *user) {
    auto *self = static_cast<Terminal *>(user);
    if (self->m_master < 0)
        return;
    self->m_pending.append(bytes, length);
    self->flushInput();
}

} // namespace crewd
