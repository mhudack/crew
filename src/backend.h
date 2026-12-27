#pragma once

#include <QJsonObject>
#include <QObject>
#include <QPointer>
#include <QSet>
#include <QStringList>
#include <QTimer>
#include <QVariantList>

#include <functional>

#include "config.h"
#include "host.h"
#include "session.h"
#include "sshkey.h"
#include "streammodel.h"
#include "sync.h"

class QProcess;
class Voice;

// The window's side: every computer's agents in one list down the sidebar,
// which one is shown, and what the window remembers between runs. The agents
// themselves run in crewd, one on each computer, and outlive the window.
class Backend : public QObject {
    Q_OBJECT
    Q_PROPERTY(QList<QObject *> sessions READ sessions NOTIFY sessionsChanged)
    Q_PROPERTY(int current READ current WRITE setCurrent NOTIFY currentChanged)
    Q_PROPERTY(QObject *currentSession READ currentSession NOTIFY currentChanged)
    Q_PROPERTY(int runningCount READ runningCount NOTIFY runningChanged)
    Q_PROPERTY(int fontSize READ fontSize WRITE setFontSize NOTIFY fontSizeChanged)
    Q_PROPERTY(qreal scrollSpeed READ scrollSpeed WRITE setScrollSpeed NOTIFY scrollSpeedChanged)
    Q_PROPERTY(QString tabLayout READ tabLayout WRITE setTabLayout NOTIFY tabLayoutChanged)
    Q_PROPERTY(bool supervisorOpen READ supervisorOpen WRITE setSupervisorOpen NOTIFY supervisorOpenChanged)
    Q_PROPERTY(QString lastAgent READ lastAgent NOTIFY lastAgentChanged)
    // Whether a message one agent sends another (`crewd --send`) waits for
    // the person to approve it. It's told to every computer's crewd.
    // What's waiting for the person to decide, on every computer: messages
    // between agents, and agents' questions Crew recognized (a permission
    // prompt, a yes/no or a menu). Each a map with `kind` "message" or
    // "question".
    Q_PROPERTY(QVariantList approvals READ approvals NOTIFY approvalsChanged)
    // The Supervisor panel's stream, besides what was said: agents that
    // finished, need you or failed (`kind` "event"), and every decision
    // (`kind` "decision", with `state` open, queued, or how it ended), each
    // with `at`, when it happened, in Unix milliseconds. Oldest first.
    Q_PROPERTY(QVariantList feed READ feed NOTIFY feedChanged)
    // What the panel shows: the feed and what's still being said here, as
    // rows kept by who they are (see StreamModel).
    Q_PROPERTY(StreamModel *stream READ streamModel CONSTANT)
    // How wide the Supervisor panel is, in pixels; remembered.
    Q_PROPERTY(int supervisorWidth READ supervisorWidth WRITE setSupervisorWidth NOTIFY supervisorWidthChanged)
    // Where the Supervisor's history is kept: a computer's id from the synced
    // list, or empty for this computer; its name; and whether it's there
    // ("connected", "offline", or "old" for a crewd that can't keep it).
    Q_PROPERTY(QString supervisorPrimary READ supervisorPrimary WRITE setSupervisorPrimary NOTIFY historyChanged)
    Q_PROPERTY(QString supervisorAgent READ supervisorAgent WRITE setSupervisorAgent NOTIFY historyChanged)
    Q_PROPERTY(QString supervisorModel READ supervisorModel WRITE setSupervisorModel NOTIFY historyChanged)
    Q_PROPERTY(QString supervisorState READ supervisorState NOTIFY historyChanged)
    Q_PROPERTY(QString supervisorError READ supervisorError NOTIFY historyChanged)
    Q_PROPERTY(QString historyComputer READ historyComputer NOTIFY historyChanged)
    Q_PROPERTY(QString historyState READ historyState NOTIFY historyChanged)
    Q_PROPERTY(bool askBeforeAgentMessages READ askBeforeAgentMessages WRITE setAskBeforeAgentMessages
                   NOTIFY askBeforeAgentMessagesChanged)
    Q_PROPERTY(QList<QObject *> hosts READ hosts NOTIFY hostsChanged)
    // The computer the last agent was started on.
    Q_PROPERTY(QString lastHost READ lastHost NOTIFY lastHostChanged)
    // True when synced to an empty hub (version 0) and local computers exist to upload.
    Q_PROPERTY(bool canMigrate READ canMigrate NOTIFY syncStateChanged)
    // True when synced and this computer's crewd id isn't in the directory yet.
    Q_PROPERTY(bool needsSelfAdd READ needsSelfAdd NOTIFY syncStateChanged)
    Q_PROPERTY(QString localCrewdId READ localCrewdId NOTIFY syncStateChanged)
    // Online Tailscale peers not yet added to Crew; empty when Tailscale isn't
    // available or running.
    Q_PROPERTY(QVariantList tailscaleHosts READ tailscaleHosts NOTIFY tailscaleHostsChanged)
    // This computer's SSH public key, and scripted commands to authorize it on
    // remote computers (especially right after syncing a new install).
    Q_PROPERTY(bool hasSshKey READ hasSshKey NOTIFY sshKeyChanged)
    Q_PROPERTY(QString sshPublicKey READ sshPublicKey NOTIFY sshKeyChanged)
    Q_PROPERTY(QString sshKeyPath READ sshKeyPath NOTIFY sshKeyChanged)
    Q_PROPERTY(QString sshKeyError READ sshKeyError NOTIFY sshKeyChanged)
    Q_PROPERTY(QString sshRemoteCommand READ sshRemoteCommand NOTIFY sshKeyChanged)
    Q_PROPERTY(int authFailedHostCount READ authFailedHostCount NOTIFY sshSetupChanged)
    Q_PROPERTY(QStringList authFailedHostNames READ authFailedHostNames NOTIFY sshSetupChanged)
    Q_PROPERTY(QString sshSetupScript READ sshSetupScript NOTIFY sshSetupChanged)
    Q_PROPERTY(int sshSetupTargetCount READ sshSetupTargetCount NOTIFY sshSetupChanged)

public:
    // Tests and look mode reach this computer's crewd over its socket;
    // normally the window runs `crewd --stdio`, which starts crewd if it
    // isn't running.
    explicit Backend(const QString &stateDirectory = {}, const QString &localSocket = {}, QObject *parent = nullptr);
    ~Backend() override;

    QList<QObject *> sessions() const;
    int current() const { return m_current; }
    void setCurrent(int index);
    QObject *currentSession() const;
    int runningCount() const;
    int fontSize() const { return m_fontSize; }
    void setFontSize(int size);
    qreal scrollSpeed() const { return m_scrollSpeed; }
    void setScrollSpeed(qreal speed);
    QString tabLayout() const { return m_tabLayout; }
    void setTabLayout(const QString &layout);
    bool supervisorOpen() const { return m_supervisorOpen; }
    void setSupervisorOpen(bool open);
    QString lastAgent() const { return m_lastAgent; }
    bool askBeforeAgentMessages() const { return m_askBeforeAgentMessages; }
    QVariantList approvals() const;
    QVariantList feed() const { return m_feed; }
    StreamModel *streamModel() { return &m_stream; }
    int supervisorWidth() const { return m_supervisorWidth; }
    QString supervisorPrimary() const;
    void setSupervisorPrimary(const QString &id);
    QString supervisorAgent() const;
    void setSupervisorAgent(const QString &agent);
    QString supervisorModel() const;
    void setSupervisorModel(const QString &model);
    QString supervisorState() const;
    QString supervisorError() const;
    QString historyComputer() const;
    QString historyState() const;
    // For everyone, on the computer that keeps it.
    Q_INVOKABLE void clearSupervisorHistory();
    // The conversation in the stream, for the Supervisor to carry on from,
    // whichever device it was on.
    void attachVoice(Voice *voice);
    void setSupervisorWidth(int width);
    // Sends (or declines, or cancels) a message between agents.
    Q_INVOKABLE void approveMessage(const QString &hostKey, const QString &id, bool ok);
    // Approves or declines a destructive action proposed by the Supervisor.
    Q_INVOKABLE void approveAction(const QString &hostKey, const QString &id, bool ok);
    // Picks one of the choices an agent's question offered.
    Q_INVOKABLE void answerQuestion(const QString &hostKey, const QString &sessionId, const QString &requestId,
                                    const QString &choice);
    Q_INVOKABLE void showAgent(const QString &hostKey, const QString &sessionId);
    void setAskBeforeAgentMessages(bool ask);
    QList<QObject *> hosts() const;
    QString lastHost() const { return m_lastHost; }
    SyncClient *sync() const { return m_sync; }
    ConfigStore *config() const { return m_config; }
    bool canMigrate() const { return m_canMigrate; }
    bool needsSelfAdd() const { return m_needsSelfAdd; }
    QString localCrewdId() const { return m_localCrewdId; }
    QVariantList tailscaleHosts() const;
    Q_INVOKABLE void refreshTailscaleHosts();
    bool hasSshKey() const { return m_sshKey.valid(); }
    QString sshPublicKey() const { return m_sshKey.publicKey; }
    QString sshKeyPath() const { return m_sshKey.displayPath; }
    QString sshKeyError() const { return m_sshKeyError; }
    QString sshRemoteCommand() const;
    int authFailedHostCount() const;
    QStringList authFailedHostNames() const;
    QString sshSetupScript() const;
    int sshSetupTargetCount() const;
    Q_INVOKABLE QString sshCopyIdCommand(const QString &hostKey) const;
    Q_INVOKABLE QString generateSshKey();
    Q_INVOKABLE void refreshSshKey();
    Q_INVOKABLE void retryAuthFailedHosts();

    // Starts an agent in a folder on a computer, and shows it once it's
    // there. `created` says what's wrong, or nothing when it started.
    Q_INVOKABLE void create(const QString &host, const QString &agent, const QString &directory,
                            const QString &name = {}, bool skipPermissions = false);
    // Same as `create`, with a direct completion callback (for the Supervisor).
    void createAgent(const QString &host, const QString &agent, const QString &directory, const QString &name,
                     bool skipPermissions, std::function<void(const QString &error, const QString &createdName)> done);
    // Asks for the folders a partly typed path could go on to; `completed`
    // brings them.
    Q_INVOKABLE void complete(const QString &host, const QString &partial);
    Q_INVOKABLE void close(int index);
    Q_INVOKABLE void restart(int index);
    Q_INVOKABLE void rename(int index, const QString &name);
    // Within one computer's agents: one can't move to another computer.
    Q_INVOKABLE void move(int from, int to);
    // Puts text on the clipboard.
    Q_INVOKABLE void copy(const QString &text);
    Q_INVOKABLE void next();
    Q_INVOKABLE void previous();

    // Another computer, reached with ssh: an alias from ~/.ssh/config or
    // user@host. Returns what's wrong, or nothing.
    Q_INVOKABLE QString addHost(const QString &destination);
    Q_INVOKABLE void removeHost(const QString &key);
    Q_INVOKABLE void renameHost(const QString &key, const QString &name);
    Q_INVOKABLE void moveHost(const QString &key, int to);
    Q_INVOKABLE QString addThisComputer(const QString &name, const QString &address);
    Q_INVOKABLE QString migrateLocalHosts();
    Q_INVOKABLE QString suggestSelfAddress() const;
    Q_INVOKABLE QString defaultComputerName() const;
    Q_INVOKABLE QObject *host(const QString &key) const;
    // The command that reaches crewd on another computer.
    static QStringList sshCommand(const QString &destination);
    // What sshCommand runs there, in the person's login shell.
    static QString remoteCommand();
    // ssh to it, for a command of the caller's.
    static QStringList ssh(const QString &destination);

    Session *session(int index) const { return m_sessions.value(index); }

    Q_INVOKABLE QVariantList markdownBlocks(const QString &text, const QString &accentColor,
                                            const QString &codeBg, const QString &codeFg,
                                            const QString &monoFamily) const;
    Q_INVOKABLE QString markdownInline(const QString &text, const QString &accentColor,
                                       const QString &codeBg, const QString &codeFg,
                                       const QString &monoFamily) const;
    Q_INVOKABLE void copyToClipboard(const QString &text) const;
    Q_INVOKABLE bool openLink(const QString &url) const;

    // Delivers a push notification to desktop (native macOS / Linux notify-send)
    // and/or phone (via Sync Hub APNs), deduplicated by `id`.
    QJsonObject notifyUser(const QString &title, const QString &body, const QString &target = QStringLiteral("all"),
                           const QString &agentName = {}, const QString &agentId = {},
                           const QString &computer = {}, const QString &id = {});
    using NotificationHandler = std::function<void(const QString &id, const QString &title, const QString &body,
                                                   const QString &target, const QString &agentName,
                                                   const QString &agentId, const QString &computer)>;
    void setNotificationHandler(NotificationHandler handler) { m_notificationHandler = std::move(handler); }

signals:
    void sessionsChanged();
    void currentChanged();
    void runningChanged();
    void fontSizeChanged();
    void scrollSpeedChanged();
    void tabLayoutChanged();
    void supervisorOpenChanged();
    void lastAgentChanged();
    void askBeforeAgentMessagesChanged();
    void approvalsChanged();
    void feedChanged();
    void historyChanged();
    void supervisorWidthChanged();
    // An answer didn't go through: the question had changed or gone.
    void approvalFailed(const QString &reason);
    void hostsChanged();
    void lastHostChanged();
    void syncStateChanged();
    void tailscaleHostsChanged();
    void sshKeyChanged();
    void sshSetupChanged();
    void created(const QString &error);
    // An agent has just begun to wait for the user.
    void blocked(QObject *session);
    void notificationDispatched(const QString &id, const QString &title, const QString &body,
                                const QString &target, const QString &agentName, const QString &computer);
    void completed(const QString &host, const QString &partial, const QStringList &folders);

private:
    void handleAgentSend(Host *source, const QCborMap &message);
    void handleFleetAction(Host *source, const QCborMap &message);
    void handleNotification(Host *source, const QCborMap &message);
    QList<Session *> matchSessions(const QString &spec, const QString &computer = {},
                                   const Host *excludeHost = nullptr, const QString &excludeId = {}) const;
    QCborArray fleetComputersCbor() const;
    void sendMessagePolicy(Host *host);
    void notePhase(Session *session);
    void syncDecisions();
    void post(QVariantMap entry);
    struct PendingReply {
        std::function<void(const QString &)> onReply;
        std::function<void(const QString &)> onProgress;
    };
    QString postSupervisorPrompt(const QString &text, std::function<void(const QString &)> onReply = {},
                                 std::function<void(const QString &)> onProgress = {});
    Host *primaryHost() const;
    // Takes an entry into the stream here: by key, as the primary does.
    bool apply(QVariantMap entry);
    void streamArrived(Host *host, const QCborArray &entries, bool reset, const QStringList &seen = {});
    void sendOutbox();
    void primaryMayHaveChanged();
    void syncSupervisorConfig();
    void loadStreamCache();
    void saveStreamCache();
    void streamChanged();
    void rebuildStream();
    QString crewdOf(const QString &hostKey) const;
    void resolve(const QString &key, const QString &state, const QString &detail = {});
    Host *addHostObject(Host *host);
    Host *hostByKey(const QString &key) const;
    void connectHostSignals(Host *host);
    void nudgeRemoteHosts(bool networkChanged = false);
    void rebuild();
    void load();
    void save();
    void select(Session *session);
    void reconcileDirectory();
    void restoreLocalHosts();
    void updateSyncFlags();
    QList<SshKey::RemoteTarget> sshSetupTargets() const;
    void updateSshSetup();
    void readLocalCrewdIdFromDisk(const QString &stateDirectory);
    QCborMap fleetAgentInfo(const Session *session) const;
    QCborArray fleetAgentsCbor() const;
    void setHostFleetWatch(Host *host, bool active);
    void publishFleetDiff();

    QString m_stateFile, m_legacyFile;
    SyncClient *m_sync = nullptr;
    ConfigStore *m_config = nullptr;
    Host *m_localHost = nullptr;
    QString m_localCrewdId;
    bool m_localIdTimedOut = false;
    QTimer m_localIdFallback;
    bool m_canMigrate = false;
    bool m_needsSelfAdd = false;
    QStringList m_localConfigHosts;
    QSet<QString> m_justAddedIds;
    QList<Host *> m_hosts;
    QSet<Host *> m_fleetWatchers;
    QHash<QString, QCborMap> m_fleetTracked;
    QList<Session *> m_sessions;
    // Free-form cross-computer session order ("<hostKey>/<sessionId>"),
    // shared by the vertical sidebar and horizontal tab bar, persisted in window.json.
    QStringList m_tabOrder;
    int m_current = -1;
    QPointer<Session> m_shown;
    // Shown once it turns up: what was shown last time, or one just started.
    QString m_pendingHost, m_pendingId;
    int m_pendingIndex = -1;
    int m_fontSize = 14;
    qreal m_scrollSpeed = 1.0;
    QString m_tabLayout = QStringLiteral("vertical");
    bool m_supervisorOpen = false;
    bool m_askBeforeAgentMessages = true;
    int m_supervisorWidth = 340;
    QVariantList m_feed;
    // Posted while the primary was away, sent when it's back.
    QVariantList m_outbox;
    QString m_deviceId;
    QString m_streamPrimary;
    QTimer m_saveStreamCache;
    QPointer<Voice> m_voice;
    StreamModel m_stream;
    QTimer m_rebuildStream;
    QHash<QString, PendingReply> m_pendingReplies;
    QHash<Host *, qint64> m_connectedAt;
    qint64 m_nextPost = 0;
    // Each agent's phase as last seen, by "<host>/<id>", for its events.
    QHash<QString, QString> m_phases;
    // When each agent that's working started, for whether "finished" is news.
    QHash<QString, qint64> m_workingSince;
    // How each decision decided here ended, by its key, until it's gone.
    QHash<QString, QVariantMap> m_resolutions;
    bool m_decisionsPending = false;
    QString m_lastAgent = QStringLiteral("claude");
    QString m_lastHost = QStringLiteral("local");
    // Other computers' agents as last seen, by computer: from window.json.
    QJsonObject m_seen;
    QTimer m_saveLater;
    QVariantList m_tailscaleHosts;
    QProcess *m_tailscaleProcess = nullptr;
    QTimer m_tailscaleTimeout;
    SshKey::LocalKey m_sshKey;
    QString m_sshKeyError;
    QStringList m_seenNotificationIds;
    NotificationHandler m_notificationHandler;
};
