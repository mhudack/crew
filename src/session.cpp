#include "session.h"

#include "host.h"
#include "wire.h"

#include <QCborArray>

namespace {

// Lines kept above the screen, as crewd keeps them.
constexpr int scrollbackLimit = 10000;

// libvterm's own palette, for the colors the theme doesn't name.
VTermScreen *palette() {
    static VTerm *vt = [] {
        VTerm *v = vterm_new(2, 2);
        vterm_obtain_screen(v);
        return v;
    }();
    return vterm_obtain_screen(vt);
}

} // namespace

Session::Session(Host *host, const QString &id, QObject *parent) : QObject(parent), m_host(host), m_id(id) {
    setSize(m_rows, m_cols);
    if (m_host)
        connect(m_host, &Host::nameChanged, this, &Session::metaChanged);
}

QString Session::agentName() const {
    if (m_agent == "claude")
        return QStringLiteral("Claude Code");
    if (m_agent == "agy")
        return QStringLiteral("Antigravity");
    if (m_agent == "codex")
        return QStringLiteral("Codex");
    return m_agent;
}

QString Session::displayDirectory() const { return m_host ? m_host->displayPath(m_directory) : m_directory; }

QString Session::place() const {
    if (!m_host || m_host->isLocal())
        return displayDirectory();
    return m_host->name() + ':' + displayDirectory();
}

QString Session::error() const {
    switch (m_problem) {
    case 1:
        return tr("Couldn't start a terminal: %1").arg(m_problemDetail);
    case 2:
        return tr("The folder %1 can't be opened.").arg(m_directory);
    case 3:
        return tr("%1 isn't installed, or isn't on the PATH.").arg(m_problemDetail);
    default:
        return {};
    }
}

QObject *Session::hostObject() const { return m_host; }
QString Session::hostKey() const { return m_host ? m_host->key() : QString(); }
bool Session::reachable() const { return m_host && m_host->connected(); }

void Session::apply(const QCborMap &meta) {
    const QString agent = meta.value("agent").toString(), directory = meta.value("dir").toString();
    const bool skip = meta.value("skip").toBool();
    if (agent != m_agent || directory != m_directory || skip != m_skipPermissions) {
        m_agent = agent;
        m_directory = directory;
        m_skipPermissions = skip;
        emit metaChanged();
    }
    if (const QString name = meta.value("name").toString(); name != m_name) {
        m_name = name;
        emit nameChanged();
    }
    if (const QString title = cleanTitle(meta.value("title").toString()); title != m_title) {
        m_title = title;
        emit titleChanged();
    }
    const bool started = meta.value("started").toBool(), running = meta.value("running").toBool();
    const int exitCode = int(meta.value("exit").toInteger()), problem = int(meta.value("problem").toInteger());
    const QString detail = meta.value("detail").toString();
    if (started != m_started || running != m_running || exitCode != m_exitCode || problem != m_problem
        || detail != m_problemDetail) {
        m_started = started;
        m_running = running;
        m_exitCode = exitCode;
        m_problem = problem;
        m_problemDetail = detail;
        emit stateChanged();
    }
    if (const bool busy = meta.value("busy").toBool(); busy != m_busy) {
        m_busy = busy;
        emit busyChanged();
    }
    if (const bool attention = meta.value("attention").toBool(); attention != m_attention) {
        m_attention = attention;
        emit attentionChanged();
    }
    QString message = meta.value("msg").toString().simplified();
    const auto observation = meta.value("observation").toMap();
    if (message.isEmpty())
        message = observation.value("request").toMap().value("question").toString().simplified();
    if (message.size() > 200)
        message = message.left(199) + QChar(0x2026);
    QString statusText = meta.value("status").toString().simplified();
    if (statusText.isEmpty())
        statusText = message;
    if (statusText.size() > 200)
        statusText = statusText.left(199) + QChar(0x2026);
    const int bgTasks = qMax(0, int(meta.value("bgTasks").toInteger()));
    const bool awaitingReply = meta.value("awaitingReply").toBool();
    const qint64 lastActivityAt = meta.value("lastActivityAt").toInteger();
    const QString activity = meta.value("activity").toString(), kind = meta.value("kind").toString();
    const bool failed = meta.value("failed").toBool();
    if (observation != m_observation || activity != m_activity || kind != m_kind || message != m_message
        || statusText != m_statusText || bgTasks != m_bgTasks || awaitingReply != m_awaitingReply
        || lastActivityAt != m_lastActivityAt || failed != m_failed) {
        m_observation = observation;
        m_activity = activity;
        m_kind = kind;
        m_message = message;
        m_statusText = statusText;
        m_bgTasks = bgTasks;
        m_awaitingReply = awaitingReply;
        m_lastActivityAt = lastActivityAt;
        m_failed = failed;
        emit activityChanged();
    }
    updatePhase();
    m_heard = true;
}

// The one thing worth knowing about the agent, most pressing first.
void Session::updatePhase() {
    const QString phase = !reachable()                                         ? QStringLiteral("offline")
        : !m_started                                                           ? QStringLiteral("notStarted")
        : m_problem || m_failed || (!m_running && m_exitCode != 0)             ? QStringLiteral("failed")
        : !m_running                                                           ? QStringLiteral("stopped")
        : m_activity == "blocked"                                              ? QStringLiteral("blocked")
        : m_activity == "working" || (m_activity.isEmpty() && m_busy)          ? QStringLiteral("working")
        : m_attention                                                          ? QStringLiteral("unread")
                                                                               : QStringLiteral("idle");
    if (phase == m_phase)
        return;
    const QString was = m_phase;
    m_phase = phase;
    emit phaseChanged();
    if (phase == "blocked" && m_heard && was != "offline")
        emit blocked();
}

QString Session::cleanTitle(const QString &title) {
    static const QStringList prefixes{QStringLiteral("[ . ] Action Required | "),
                                      QStringLiteral("[ ! ] Action Required | ")};
    // Claude Code's mark and spinners, a dot, and the braille spinners
    // Codex uses.
    const auto isMark = [](QChar c) {
        const ushort u = c.unicode();
        return c.isSpace() || u == 0x2733 || (u >= 0x25D0 && u <= 0x25D3) || u == 0x00B7 || u == 0x2022
            || (u >= 0x2800 && u <= 0x28FF);
    };
    QString rest = title;
    for (bool again = true; again;) {
        again = false;
        qsizetype i = 0;
        while (i < rest.size() && isMark(rest[i]))
            ++i;
        if (i) {
            rest = rest.mid(i);
            again = true;
        }
        for (const QString &prefix : prefixes)
            if (rest.startsWith(prefix.trimmed())) {
                rest = rest.mid(prefix.trimmed().size());
                again = true;
            }
    }
    rest = rest.trimmed();
    static const QStringList products{QStringLiteral("Claude Code"), QStringLiteral("Claude"),
                                      QStringLiteral("Codex"),       QStringLiteral("OpenAI Codex"),
                                      QStringLiteral("Antigravity"), QStringLiteral("Gemini")};
    for (const QString &product : products)
        if (rest.compare(product, Qt::CaseInsensitive) == 0)
            return {};
    return rest;
}

void Session::setSize(int rows, int cols) {
    m_rows = qMax(1, rows);
    m_cols = qMax(1, cols);
    m_screen.resize(m_rows);
    for (auto &row : m_screen) {
        row = QVector<VTermScreenCell>();
        row.fill(wire::blankCell(), m_cols);
    }
}

void Session::applyCursor(const QCborMap &message) {
    const QCborArray cursor = message.value("cur").toArray();
    m_cursor = VTermPos{int(cursor.at(0).toInteger()), int(cursor.at(1).toInteger())};
    m_cursorVisible = cursor.at(2).toBool();
    m_altScreen = message.value("alt").toBool();
    m_mouseMode = int(message.value("mouse").toInteger());
}

void Session::applySnapshot(const QCborMap &snapshot) {
    const QCborArray size = snapshot.value("size").toArray();
    setSize(int(size.at(0).toInteger()), int(size.at(1).toInteger()));
    m_scrollback.clear();
    for (const QCborValue &line : snapshot.value("sb").toArray())
        m_scrollback.push_back(wire::decodeRow(line.toArray()));
    const QCborArray rows = snapshot.value("rows").toArray();
    for (int row = 0; row < m_rows && row < rows.size(); ++row)
        m_screen[row] = wire::decodeRow(rows.at(row).toArray(), m_cols);
    applyCursor(snapshot);
    m_hasScreen = true;
    emit scrollbackChanged(0);
    emit damaged();
}

void Session::applyUpdate(const QCborMap &update) {
    if (!m_hasScreen)
        return;
    if (update.contains(QStringLiteral("size"))) {
        const QCborArray size = update.value("size").toArray();
        setSize(int(size.at(0).toInteger()), int(size.at(1).toInteger()));
    }
    for (const QCborValue &what : update.value("lines").toArray()) {
        if (what.isArray()) {
            m_scrollback.push_back(wire::decodeRow(what.toArray()));
            if (m_scrollback.size() > size_t(scrollbackLimit))
                m_scrollback.pop_front();
            emit scrollbackChanged(1);
        } else if (what.toInteger() == -1) {
            if (!m_scrollback.empty())
                m_scrollback.pop_back();
            emit scrollbackChanged(-1);
        } else {
            m_scrollback.clear();
            emit scrollbackChanged(0);
        }
    }
    for (const QCborValue &value : update.value("rows").toArray()) {
        const QCborArray entry = value.toArray();
        const int row = int(entry.at(0).toInteger());
        if (row >= 0 && row < m_rows)
            m_screen[row] = wire::decodeRow(entry.at(1).toArray(), m_cols);
    }
    applyCursor(update);
    // Out of step with crewd somehow: ask for all of it again.
    if (update.contains(QStringLiteral("sb")) && update.value("sb").toInteger() != qint64(m_scrollback.size()))
        reattach();
    emit damaged();
}

// The screen stays as it was while crewd can't be reached; watching again
// brings a fresh copy.
void Session::setReachable(bool) {
    emit reachableChanged();
    updatePhase();
}

void Session::reattach() {
    if (!m_host)
        return;
    if (m_visible)
        m_host->send({{"t", "view"}, {"id", m_id}});
    if (m_attached && m_wantRows > 0)
        m_host->send({{"t", "attach"}, {"id", m_id}, {"rows", m_wantRows}, {"cols", m_wantCols}});
}

void Session::setVisible(bool visible) {
    if (visible == m_visible || !m_host)
        return;
    m_visible = visible;
    m_host->send({{"t", visible ? "view" : "unview"}, {"id", m_id}});
}

void Session::attach(int rows, int cols) {
    if (!m_host || (m_attached && rows == m_wantRows && cols == m_wantCols))
        return;
    m_wantRows = rows;
    m_wantCols = cols;
    if (!m_attached) {
        m_attached = true;
        m_host->send({{"t", "attach"}, {"id", m_id}, {"rows", rows}, {"cols", cols}});
    } else {
        m_host->send({{"t", "resize"}, {"id", m_id}, {"rows", rows}, {"cols", cols}});
    }
}

void Session::input(const QCborMap &message) {
    if (!m_host)
        return;
    // Another window may have made the terminal its own size; typing here
    // makes it this one's again.
    if (m_hasScreen && m_wantRows > 0 && (m_wantRows != m_rows || m_wantCols != m_cols))
        m_host->send({{"t", "resize"}, {"id", m_id}, {"rows", m_wantRows}, {"cols", m_wantCols}});
    QCborMap full = message;
    full.insert(QStringLiteral("t"), QStringLiteral("input"));
    full.insert(QStringLiteral("id"), m_id);
    m_host->send(full);
}

void Session::key(VTermKey key, VTermModifier mod) { input({{"k", QCborArray{int(key), int(mod)}}}); }

void Session::character(uint32_t c, VTermModifier mod) { input({{"c", QCborArray{qint64(c), int(mod)}}}); }

void Session::writeRaw(const QByteArray &bytes) { input({{"raw", bytes}}); }

void Session::paste(const QString &text) { input({{"paste", text}}); }

void Session::pasteImage(const QByteArray &data, const QString &ext) {
    if (!m_host || !m_running || data.isEmpty())
        return;
    if (m_hasScreen && m_wantRows > 0 && (m_wantRows != m_rows || m_wantCols != m_cols))
        m_host->send({{"t", "resize"}, {"id", m_id}, {"rows", m_wantRows}, {"cols", m_wantCols}});
    m_host->pasteImage(m_id, data, ext);
}

void Session::pasteMediaFile(const QString &filePath) {
    if (!m_host || !m_running || filePath.isEmpty())
        return;
    if (m_hasScreen && m_wantRows > 0 && (m_wantRows != m_rows || m_wantCols != m_cols))
        m_host->send({{"t", "resize"}, {"id", m_id}, {"rows", m_wantRows}, {"cols", m_wantCols}});
    m_host->pasteMediaFile(m_id, filePath);
}

void Session::mouseMove(int row, int col, VTermModifier mod) {
    if (m_host)
        m_host->send({{"t", "input"}, {"id", m_id}, {"mm", QCborArray{row, col, int(mod)}}});
}

void Session::mouseButton(int button, bool pressed, VTermModifier mod) {
    input({{"mb", QCborArray{button, pressed, int(mod)}}});
}

const QVector<VTermScreenCell> *Session::rowCells(int line) const {
    const int scrollback = int(m_scrollback.size());
    if (line < 0)
        return nullptr;
    if (line < scrollback)
        return &m_scrollback[size_t(line)];
    const int row = line - scrollback;
    if (row < 0 || row >= m_rows)
        return nullptr;
    return &m_screen[row];
}

VTermScreenCell Session::cell(int line, int col) const {
    const QVector<VTermScreenCell> *row = rowCells(line);
    return row && col >= 0 && col < row->size() ? (*row)[col] : wire::blankCell();
}

QColor Session::toRgb(VTermColor color) const {
    vterm_screen_convert_color_to_rgb(palette(), &color);
    return QColor(color.rgb.red, color.rgb.green, color.rgb.blue);
}

QString Session::text(int fromLine, int fromCol, int toLine, int toCol) const {
    QStringList lines;
    for (int line = fromLine; line <= toLine; ++line) {
        const int first = line == fromLine ? fromCol : 0;
        const int last = line == toLine ? toCol : m_cols - 1;
        QString text;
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
                text += QString::fromUcs4(reinterpret_cast<const char32_t *>(&c.chars[i]), 1);
            if (c.width > 1)
                col += c.width - 1;
        }
        while (text.endsWith(' '))
            text.chop(1);
        lines << text;
    }
    return lines.join('\n');
}
