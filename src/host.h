#pragma once

#include <QCborArray>
#include <QCborMap>
#include <QHash>
#include <QObject>
#include <QPointer>
#include <QStringList>
#include <QTimer>

#include <functional>

class Channel;
class QIODevice;
class QLocalSocket;
class QProcess;
class Session;

// One computer's crewd, as a window sees it: the connection to it, the agents
// it runs, and the folders started there lately. This computer's is reached
// by running `crewd --stdio`; another's by running the same through ssh. When
// the connection drops it tries again, the agents' screens staying as they
// were meanwhile.
class Host : public QObject {
    Q_OBJECT
    // "local" for this computer; for another, how ssh reaches it (an alias
    // from ~/.ssh/config, or user@host), or its directory UUID when synced.
    Q_PROPERTY(QString key READ key CONSTANT)
    Q_PROPERTY(QString name READ name NOTIFY nameChanged)
    Q_PROPERTY(QString displayName READ displayName NOTIFY nameChanged)
    Q_PROPERTY(QString crewdId READ crewdId NOTIFY crewdIdChanged)
    Q_PROPERTY(QString address READ address NOTIFY addressChanged)
    Q_PROPERTY(QString directoryId READ directoryId NOTIFY directoryIdChanged)
    Q_PROPERTY(bool local READ isLocal CONSTANT)
    // connecting, connected, installing (crewd, there) or offline.
    Q_PROPERTY(QString status READ status NOTIFY stateChanged)
    Q_PROPERTY(bool connected READ connected NOTIFY stateChanged)
    // Why it's offline, in words for the user.
    Q_PROPERTY(QString error READ error NOTIFY stateChanged)
    Q_PROPERTY(QStringList recentDirectories READ recentDirectories NOTIFY recentDirectoriesChanged)
    Q_PROPERTY(int sessionCount READ sessionCount NOTIFY sessionsChanged)
    // crewd isn't there, or is another version, and the window can install
    // its own there: install() does.
    Q_PROPERTY(bool installable READ installable NOTIFY stateChanged)
    // Installing would replace a crewd of another version, stopping its agents.
    Q_PROPERTY(bool incompatible READ incompatible NOTIFY stateChanged)
    // The remote host rejected this computer's SSH key(s).
    Q_PROPERTY(bool authFailed READ authFailed NOTIFY stateChanged)
    // SSH destination used to reach this host (address when synced, else key).
    Q_PROPERTY(QString sshTarget READ sshTarget NOTIFY addressChanged)
    // How installing is going, in words for the user.
    Q_PROPERTY(QString progress READ progress NOTIFY stateChanged)
    // The user has put away the note saying it can't be reached. It comes
    // back once the computer has been reached again, or when they try.
    Q_PROPERTY(bool dismissed READ dismissed NOTIFY stateChanged)

public:
    // Reaches crewd by running `command` and talking over its stdin and stdout.
    // `installCommand` runs a shell command there with the window's crewd
    // bundle on its stdin: ssh, without the command; nothing for this computer.
    Host(const QString &key, const QStringList &command, const QStringList &installCommand = {},
         QObject *parent = nullptr);
    // Reaches crewd straight over its socket: the tests, and look mode.
    static Host *overSocket(const QString &key, const QString &socketPath, QObject *parent = nullptr);
    ~Host() override;

    void start();
    Q_INVOKABLE void retry();
    // Called when network reachability changes or the window becomes active:
    // wakes offline hosts out of retry backoff immediately, restarts stalled
    // connection attempts on network changes, and probes connected remote hosts.
    Q_INVOKABLE void nudge(bool networkChanged = false);
    // Puts the window's own crewd in ~/.local/bin there, and connects once
    // it's in: a ready-built one for that system when the window carries
    // one, else built there from source. It needs no root.
    Q_INVOKABLE void install();
    Q_INVOKABLE void dismiss();
    // The agents as last seen, to show while it can't be reached: what
    // seen() gave, before it has been reached this time.
    QCborArray seen() const;
    void seed(const QCborArray &list);
    // Installs crewd without asking when it turns out not to be there: for a
    // computer just added.
    void setInstallWhenMissing(bool install) { m_installWhenMissing = install; }

    QString key() const { return m_key; }
    QString name() const;
    QString displayName() const { return m_displayName; }
    void setDisplayName(const QString &name);
    QString crewdId() const { return m_crewdId; }
    QString address() const { return m_address; }
    void setAddress(const QString &address);
    QString directoryId() const { return m_directoryId; }
    void setDirectoryId(const QString &id);
    void answer(const QString &id, const QString &requestId, const QString &choice, std::function<void(bool)> done);
    bool supportsPeek() const { return m_supportsPeek; }
    bool supportsPasteImage() const { return m_supportsPasteImage; }
    bool supportsUploadMedia() const { return m_supportsUploadMedia; }
    bool supportsPing() const { return m_supportsPing; }
    // Test hooks for tuning handshake and keepalive timeouts.
    void setConnectTimeoutMs(int ms);
    void setHeartbeatMs(int intervalMs, int timeoutMs);
    // Its crewd keeps messages between agents (`crewd --send`).
    bool supportsMessages() const { return m_supportsMessages; }
    // Messages for its agents waiting for approval or for their agent to be
    // idle, as crewd last listed them.
    const QCborArray &messages() const { return m_messages; }
    // This window finds the agent a `crewd --send` there is for.
    void setHandlesMessages(bool handles) { m_handlesMessages = handles; }
    // Its crewd supports fleet-wide Supervisor actions (`fleet_action`).
    bool supportsActions() const { return m_supportsActions; }
    // This window handles relayed fleet actions (`fleet_action_req`).
    void setHandlesActions(bool handles) { m_handlesActions = handles; }
    // Its crewd can keep the Supervisor's stream, as the primary computer.
    bool supportsStream() const { return m_supportsStream; }
    // Its crewd can run the headless Supervisor CLI agent.
    bool supportsSupervisor() const { return m_supportsSupervisor; }
    QString supervisorState() const { return m_supervisorState; }
    QString supervisorError() const { return m_supervisorError; }
    void peek(const QString &id, int lines, std::function<void(const QStringList &)> done);
    // Saves a pasted screenshot on this computer (locally, via crewd pasteImage,
    // or via ssh fallback on older remote crewd) and pastes its path into the session.
    void pasteImage(const QString &sessionId, const QByteArray &data, const QString &ext = QStringLiteral("png"));
    // Uploads a local image or video file (up to 256 MiB) to a remote computer
    // in chunks and pastes its remote path into the session.
    void pasteMediaFile(const QString &sessionId, const QString &filePath);
    bool isLocal() const { return m_local; }
    QString status() const { return m_status; }
    bool connected() const { return m_status == QLatin1String("connected"); }
    QString error() const { return m_error; }
    QStringList recentDirectories() const;
    int sessionCount() const { return int(m_sessions.size()); }
    QList<Session *> sessions() const { return m_sessions; }
    Session *session(const QString &id) const;
    QStringList command() const { return m_command; }
    bool installable() const;
    bool incompatible() const { return m_incompatible; }
    bool authFailed() const { return m_authFailed; }
    QString sshTarget() const { return m_local ? QString() : (!m_address.isEmpty() ? m_address : m_key); }
    QString progress() const { return m_progress; }
    bool dismissed() const { return m_dismissed; }

    // Paths as the user writes them on that computer: ~ for its home.
    Q_INVOKABLE QString displayPath(const QString &path) const;

    // Sent once connected; dropped while it isn't.
    void send(const QCborMap &message);
    // Sends a request and calls back with crewd's reply, or with {"lost":
    // true} when the connection goes first.
    void request(QCborMap message, const std::function<void(const QCborMap &)> &reply);
    // Handler for relayed `crewd --config` requests from agents on this host.
    void setConfigHandler(std::function<QCborMap(const QCborMap &)> handler) { m_configHandler = std::move(handler); }
    // Handlers for relayed `crewd --agents` and `crewd --events` fleet subscriptions.
    void setFleetHandler(std::function<QCborMap()> handler) { m_fleetHandler = std::move(handler); }
    void setFleetWatchHandler(std::function<void(bool)> handler) { m_fleetWatchHandler = std::move(handler); }
    bool fleetWatchActive() const { return m_fleetWatchActive; }

signals:
    void agentSendRequest(const QCborMap &message);
    void fleetActionRequest(const QCborMap &message);
    void notificationReceived(const QCborMap &notification);
    void messagesChanged();
    // Entries of the Supervisor's stream; `reset` when they're all of it.
    // `seen`: keys of posts it already had.
    void streamReceived(const QCborArray &entries, bool reset, const QStringList &seen);
    void supervisorStatusChanged();
    void nameChanged();
    void crewdIdChanged();
    void addressChanged();
    void directoryIdChanged();
    void stateChanged();
    void recentDirectoriesChanged();
    // The list of agents, or their order, has changed.
    void sessionsChanged();
    // Something about one agent has changed, such as whether it runs.
    void sessionChanged(Session *session);
    // Emitted once after an incoming `meta` frame finishes applying to a session.
    void sessionMetaUpdated(Session *session);
    // One agent has just begun to wait for the user.
    void sessionBlocked(Session *session);

private:
    void connectTo();
    void teardownTransport();
    void sendPing();
    void attachDevice(QIODevice *device);
    void received(const QCborMap &message);
    void lost(const QString &why);
    void setStatus(const QString &status, const QString &error = {});
    void installFinished(int exitCode);

    QString m_key;
    bool m_local = false;
    QString m_displayName, m_crewdId, m_address, m_directoryId;
    QStringList m_command;
    QString m_socketPath;
    QProcess *m_process = nullptr;
    QLocalSocket *m_socket = nullptr;
    Channel *m_channel = nullptr;
    QString m_status = QStringLiteral("connecting");
    QString m_error, m_hostName, m_home, m_stderr;
    bool m_incompatible = false;
    bool m_authFailed = false;
    bool m_supportsMessages = false;
    bool m_handlesMessages = false;
    bool m_supportsActions = false;
    bool m_handlesActions = false;
    bool m_supportsStream = false;
    bool m_supportsSupervisor = false;
    QString m_supervisorState;
    QString m_supervisorError;
    QCborArray m_messages;
    bool m_supportsPeek = false;
    bool m_supportsPasteImage = false;
    bool m_supportsUploadMedia = false;
    bool m_supportsPing = false;
    // ssh found no crewd there.
    bool m_missing = false;
    bool m_installWhenMissing = false;
    bool m_dismissed = false;
    QStringList m_installCommand;
    QProcess *m_installer = nullptr;
    QString m_progress, m_installOutput, m_installErrors;
    QStringList m_recent;
    QList<Session *> m_sessions;
    // Each agent's meta as crewd last gave it.
    QHash<QString, QCborMap> m_meta;
    void applyList(const QCborArray &list);
    QHash<qint64, std::function<void(const QCborMap &)>> m_requests;
    std::function<QCborMap(const QCborMap &)> m_configHandler;
    std::function<QCborMap()> m_fleetHandler;
    std::function<void(bool)> m_fleetWatchHandler;
    bool m_fleetWatchActive = false;
    qint64 m_nextRequest = 1;
    QTimer m_retry;
    int m_retryDelay = 500;
    QTimer m_connectTimer;
    QTimer m_heartbeatTimer;
    QTimer m_pongTimer;
    int m_connectTimeoutMs = 15 * 1000;
    int m_heartbeatIntervalMs = 15 * 1000;
    int m_pongTimeoutMs = 10 * 1000;
    qint64 m_connectStartedMs = 0;
    qint64 m_lastActivityMs = 0;
};
