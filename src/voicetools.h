#pragma once

#include <QHash>
#include <QJsonArray>
#include <QJsonObject>
#include <QList>
#include <QObject>
#include <QPointer>
#include <QStringList>

#include <functional>

class Backend;
class Session;

// What the voice supervisor knows and does about the agents, apart from the
// sound and the connection: share/voice/SPEC.md is the contract, which the
// iPhone app keeps too.
namespace voice {

// One computer as the supervisor sees it.
struct Computer {
    QString key, name;
    bool connected = false;
    QStringList recent;
};

// One agent as the supervisor sees it.
struct Agent {
    QString id, name, agent, folder, computer;
    // needs you, working, done, idle, not started, exited or unreachable.
    QString state;
    // What it waits on, when it needs you.
    QString question;
    bool focused = false;
    QJsonObject observation;
    // Short tail of the already-attached terminal screen (sync, zero RPC).
    QString screenTail;
};

// A spoken name, made comparable: lower case, without a leading "the" or a
// trailing " agent", nor spaces, hyphens, underscores or dots.
QString normalize(const QString &spoken);

// Which agent a spoken name means: its index, or the indexes of all it could
// be. Empty for none.
QList<int> match(const QString &spoken, const QList<Agent> &agents);

// Whether a command or a question deletes, overwrites, force-pushes, resets,
// drops data or publishes: the supervisor reads those back first.
bool destructive(const QString &text);

// The tools' declarations, as SPEC.md gives them (Live API and standard text API).
QJsonArray declarations();
QJsonArray textDeclarations();
// prompt.md, followed by who's there.
QString instruction(const QList<Agent> &agents);
// Names, folders and computers, for speech recognition.
QStringList vocabulary(const QList<Agent> &agents);

// How an agent's sidebar state reads to the supervisor.
QString stateOf(const Session *session);

} // namespace voice

// The agents the supervisor acts on: the window's, or a test's.
class VoiceAgents : public QObject {
    Q_OBJECT
public:
    using QObject::QObject;
    virtual QList<voice::Agent> agents() const = 0;
    // The bottom of its screen as text, one line per row; it may come later.
    virtual void screen(const QString &id, std::function<void(const QStringList &)> done) = 0;
    // Typed in as a paste, then Enter.
    virtual void say(const QString &id, const QString &text) = 0;
    // Bytes as keys pressed.
    virtual void press(const QString &id, const QByteArray &keys) = 0;
    virtual void answer(const QString &id, const QString &request, const QString &choice,
                        std::function<void(bool)> done) = 0;
    virtual void focus(const QString &id) = 0;
    // Stops it and takes it off the list.
    virtual void close(const QString &id) = 0;
    // Computers Crew knows about, with their recent folders.
    virtual QList<voice::Computer> computers() const { return {}; }
    // Starts a new agent on a computer.
    virtual void create(const QString &computerKey, const QString &agent, const QString &folder, const QString &name,
                        bool skipPermissions,
                        std::function<void(const QString &error, const QString &createdName)> done) {
        Q_UNUSED(computerKey)
        Q_UNUSED(agent)
        Q_UNUSED(folder)
        Q_UNUSED(name)
        Q_UNUSED(skipPermissions)
        done(QStringLiteral("creating agents isn't available"), {});
    }
    // Reads or updates Crew configuration (desktop or ios).
    virtual QJsonObject config(const QString &action, const QString &target, const QString &key, const QJsonValue &value) {
        Q_UNUSED(action)
        Q_UNUSED(target)
        Q_UNUSED(key)
        Q_UNUSED(value)
        return QJsonObject{{QStringLiteral("ok"), false}, {QStringLiteral("error"), QStringLiteral("config isn't available")}};
    }
    // Sends a push notification to desktop and/or phone.
    virtual QJsonObject notifyUser(const QString &title, const QString &message, const QString &target) {
        Q_UNUSED(title)
        Q_UNUSED(message)
        Q_UNUSED(target)
        return QJsonObject{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("notifications aren't available")}};
    }
    // The agent that most recently began to need the person, if any still does.
    virtual QString lastAsked() const = 0;

signals:
    // Any agent's state, name or question changed, or the list did.
    void changed();
    // An agent's rendered terminal output changed.
    void screenChanged(const QString &id);
};

// The window's agents, from every computer's crewd.
class BackendAgents : public VoiceAgents {
    Q_OBJECT
public:
    explicit BackendAgents(Backend *backend, QObject *parent = nullptr);
    QList<voice::Agent> agents() const override;
    void screen(const QString &id, std::function<void(const QStringList &)> done) override;
    void say(const QString &id, const QString &text) override;
    void press(const QString &id, const QByteArray &keys) override;
    void answer(const QString &id, const QString &request, const QString &choice,
                std::function<void(bool)> done) override;
    void focus(const QString &id) override;
    void close(const QString &id) override;
    QList<voice::Computer> computers() const override;
    void create(const QString &computerKey, const QString &agent, const QString &folder, const QString &name,
                bool skipPermissions,
                std::function<void(const QString &error, const QString &createdName)> done) override;
    QJsonObject config(const QString &action, const QString &target, const QString &key, const QJsonValue &value) override;
    QJsonObject notifyUser(const QString &title, const QString &message, const QString &target) override;
    QString lastAsked() const override;

private:
    Session *find(const QString &id) const;
    void watch();
    void sessionDamaged();

    Backend *m_backend;
    QHash<QString, qint64> m_asked;
    qint64 m_askCount = 0;
};

// Runs the tools the model calls, against the agents.
class VoiceTools : public QObject {
    Q_OBJECT
public:
    explicit VoiceTools(VoiceAgents *agents, QObject *parent = nullptr);

    // `done` gets the response for the model, and a line for the transcript
    // saying what was done (empty when nothing was).
    using Done = std::function<void(const QJsonObject &response, const QString &action)>;
    void call(const QString &name, const QJsonObject &args, const Done &done);

    // The agent the last say or answer went to, for announcements.
    QString lastActedOn() const { return m_actedOn; }

signals:
    void acted(const QString &id);

private:
    // An agent from what the person called it, or the response saying why not.
    int resolve(const QString &spoken, const QList<voice::Agent> &agents, QJsonObject *problem) const;
    void read(const QJsonObject &args, const Done &done);
    void say(const QJsonObject &args, const Done &done);
    void answer(const QJsonObject &args, const Done &done);
    void close(const QJsonObject &args, const Done &done);
    void create(const QJsonObject &args, const Done &done);
    void config(const QJsonObject &args, const Done &done);
    void notifyUser(const QJsonObject &args, const Done &done);

    VoiceAgents *m_agents;
    QString m_actedOn;
};

// Agents that start needing the person, or finish, told to the supervisor
// when it's quiet: needs-you first, one line per agent.
class VoiceAnnouncer {
public:
    // The agents as they are now; changes since the last time queue lines.
    void update(const QList<voice::Agent> &agents, qint64 now);
    // Queues announcements for agents already in "needs you" (e.g. on voice start).
    void seedWaiting(const QList<voice::Agent> &agents);
    // The person's own say or answer just went to this one.
    void acted(const QString &id, qint64 now);
    bool pending() const { return !m_queue.isEmpty(); }
    // What to tell the supervisor, and an empty queue after. If `ids` is given,
    // receives the announced agents' ids in the same priority order.
    QString take(QStringList *ids = nullptr, bool *hadNeedsYou = nullptr);
    void clear() { m_queue.clear(); }

private:
    struct Line {
        QString id, text;
        bool needsYou;
    };
    QHash<QString, QString> m_states;
    QList<Line> m_queue;
    QString m_actedId;
    qint64 m_actedAt = 0;
    bool m_seen = false;
};
