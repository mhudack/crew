#pragma once

#include <QCborMap>
#include <QColor>
#include <QObject>
#include <QPointer>
#include <QStringList>
#include <QVector>

#include <deque>

extern "C" {
#include <vterm.h>
}

#include "host.h"

// One agent as a window sees it: what crewd says about it, and, once the
// window has shown it, a copy of its screen and scrollback that crewd keeps
// up to date. Keys, the mouse and pastes go back to crewd, which has the
// real terminal. The agent itself runs in crewd, on this computer or another.
class Session : public QObject {
    Q_OBJECT
    Q_PROPERTY(QString id READ id CONSTANT)
    Q_PROPERTY(QString agent READ agent NOTIFY metaChanged)
    Q_PROPERTY(QString agentName READ agentName NOTIFY metaChanged)
    Q_PROPERTY(QString directory READ directory NOTIFY metaChanged)
    // The folder as the user writes it on that computer: ~ for home.
    Q_PROPERTY(QString displayDirectory READ displayDirectory NOTIFY metaChanged)
    // The same, after the computer's name when it isn't this one.
    Q_PROPERTY(QString place READ place NOTIFY metaChanged)
    Q_PROPERTY(QString name READ name NOTIFY nameChanged)
    Q_PROPERTY(QString title READ title NOTIFY titleChanged)
    Q_PROPERTY(bool skipPermissions READ skipPermissions NOTIFY metaChanged)
    Q_PROPERTY(bool started READ started NOTIFY stateChanged)
    Q_PROPERTY(bool running READ running NOTIFY stateChanged)
    Q_PROPERTY(int exitCode READ exitCode NOTIFY stateChanged)
    Q_PROPERTY(QString error READ error NOTIFY stateChanged)
    Q_PROPERTY(bool busy READ busy NOTIFY busyChanged)
    Q_PROPERTY(bool attention READ attention NOTIFY attentionChanged)
    // What the agent says it is doing, when its crewd knows: working,
    // blocked, done or idle; empty from an older crewd, or before it says.
    Q_PROPERTY(QString activity READ activity NOTIFY activityChanged)
    // Why it is blocked: permission, question or auth; empty when unknown.
    Q_PROPERTY(QString kind READ kind NOTIFY activityChanged)
    // A line from the agent about it, such as what it asks to be allowed.
    Q_PROPERTY(QString message READ message NOTIFY activityChanged)
    // Concise live 1-line summary of what the agent is currently doing or its
    // latest substantive reply/question.
    Q_PROPERTY(QString statusText READ statusText NOTIFY activityChanged)
    // Running background tasks reported by the CLI (e.g. agy "2 task(s)").
    Q_PROPERTY(int bgTasks READ bgTasks NOTIFY activityChanged)
    // True when the agent is at its prompt and its last reply asks a question.
    Q_PROPERTY(bool awaitingReply READ awaitingReply NOTIFY activityChanged)
    // Unix epoch ms of last meaningful activity/status change (0 if unknown).
    Q_PROPERTY(qint64 lastActivityAt READ lastActivityAt NOTIFY activityChanged)
    // The agent said something went wrong.
    Q_PROPERTY(bool failed READ failed NOTIFY activityChanged)
    // All of the above, as the one thing the sidebar shows: offline,
    // notStarted, failed, stopped, blocked, working, unread or idle.
    Q_PROPERTY(QString phase READ phase NOTIFY phaseChanged)
    Q_PROPERTY(QObject *host READ hostObject CONSTANT)
    Q_PROPERTY(QString hostKey READ hostKey CONSTANT)
    // Whether the window can reach the agent's crewd just now.
    Q_PROPERTY(bool reachable READ reachable NOTIFY reachableChanged)

public:
    Session(Host *host, const QString &id, QObject *parent = nullptr);

    QString id() const { return m_id; }
    QString agent() const { return m_agent; }
    QString agentName() const;
    QString directory() const { return m_directory; }
    QString displayDirectory() const;
    QString place() const;
    QString name() const { return m_name; }
    QString title() const { return m_title; }
    bool skipPermissions() const { return m_skipPermissions; }
    bool started() const { return m_started; }
    bool running() const { return m_running; }
    int exitCode() const { return m_exitCode; }
    QString error() const;
    bool busy() const { return m_busy; }
    bool attention() const { return m_attention; }
    QCborMap observation() const { return m_observation; }
    QString activity() const { return m_activity; }
    QString kind() const { return m_kind; }
    QString message() const { return m_message; }
    QString statusText() const { return m_statusText; }
    int bgTasks() const { return m_bgTasks; }
    bool awaitingReply() const { return m_awaitingReply; }
    qint64 lastActivityAt() const { return m_lastActivityAt; }
    bool failed() const { return m_failed; }
    QString phase() const { return m_phase; }
    // A title as the agent sets it, without the spinners and marks agents
    // put in front, and empty when all that's left is the agent's own name.
    static QString cleanTitle(const QString &title);
    Host *host() const { return m_host; }
    QObject *hostObject() const;
    QString hostKey() const;
    bool reachable() const;

    // What crewd says: about the agent, then its screen, all of it or what
    // has changed.
    void apply(const QCborMap &meta);
    void applySnapshot(const QCborMap &snapshot);
    void applyUpdate(const QCborMap &update);
    void ring() { emit bell(); }
    // The window lost crewd, or found it again.
    void setReachable(bool reachable);
    void reattach();

    // Whether the session is the one on screen: crewd marks an agent for
    // attention when it goes quiet while no window shows it.
    void setVisible(bool visible);
    // Watches the screen at the view's size; crewd starts the agent the
    // first time any window does.
    void attach(int rows, int cols);

    // Input, as the view hands it over.
    void key(VTermKey key, VTermModifier mod);
    void character(uint32_t c, VTermModifier mod);
    void writeRaw(const QByteArray &bytes);
    void paste(const QString &text);
    void pasteImage(const QByteArray &data, const QString &ext = QStringLiteral("png"));
    void pasteMediaFile(const QString &filePath);
    void mouseMove(int row, int col, VTermModifier mod);
    void mouseButton(int button, bool pressed, VTermModifier mod);
    bool wantsMouse() const { return m_mouseMode != VTERM_PROP_MOUSE_NONE; }
    bool altScreen() const { return m_altScreen; }

    // What the view paints. Line 0 is the oldest line of scrollback; the
    // screen's rows follow it.
    int rows() const { return m_rows; }
    int cols() const { return m_cols; }
    int scrollbackLines() const { return int(m_scrollback.size()); }
    const QVector<VTermScreenCell> *rowCells(int line) const;
    VTermScreenCell cell(int line, int col) const;
    VTermPos cursor() const { return m_cursor; }
    bool cursorVisible() const { return m_cursorVisible; }
    QColor toRgb(VTermColor color) const;
    QString text(int fromLine, int fromCol, int toLine, int toCol) const;
    // Whether a copy of the screen has arrived yet.
    bool hasScreen() const { return m_hasScreen; }

signals:
    void metaChanged();
    void nameChanged();
    void titleChanged();
    void stateChanged();
    void busyChanged();
    void attentionChanged();
    void activityChanged();
    void phaseChanged();
    // The agent has just begun to wait for the user: not on the first
    // news of it, nor when the window finds it again after losing crewd.
    void blocked();
    void reachableChanged();
    void damaged();
    // +1 when a line scrolls off the top, -1 when one comes back, 0 when
    // the scrollback is cleared or replaced.
    void scrollbackChanged(int delta);
    void bell();

private:
    void input(const QCborMap &message);
    void setSize(int rows, int cols);
    void applyCursor(const QCborMap &message);
    void updatePhase();

    QPointer<Host> m_host;
    QString m_id, m_agent, m_directory, m_name, m_title, m_problemDetail;
    QCborMap m_observation;
    QString m_activity, m_kind, m_message, m_statusText, m_phase = QStringLiteral("offline");
    int m_bgTasks = 0;
    bool m_awaitingReply = false;
    qint64 m_lastActivityAt = 0;
    bool m_failed = false, m_heard = false;
    int m_problem = 0;
    bool m_skipPermissions = false, m_started = false, m_running = false, m_busy = false, m_attention = false;
    int m_exitCode = 0;

    // The size the view would like; the screen is the size crewd's terminal
    // is, which the last window someone typed in decides.
    int m_wantRows = 0, m_wantCols = 0;
    bool m_attached = false, m_visible = false, m_hasScreen = false;

    int m_rows = 24, m_cols = 80;
    QVector<QVector<VTermScreenCell>> m_screen;
    std::deque<QVector<VTermScreenCell>> m_scrollback;
    VTermPos m_cursor{0, 0};
    bool m_cursorVisible = true;
    bool m_altScreen = false;
    int m_mouseMode = VTERM_PROP_MOUSE_NONE;
};
