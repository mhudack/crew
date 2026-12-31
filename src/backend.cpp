#include "backend.h"

#include <QClipboard>
#include <QCoreApplication>
#include <QDateTime>
#include <QDesktopServices>
#include <QGuiApplication>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QNetworkInformation>
#include <QProcess>
#include <QRegularExpression>
#include <QSaveFile>
#include <QStandardPaths>
#include <QUrl>
#include <QUuid>

#include "macbridge.h"
#include "markdown.h"
#include "tailscale.h"
#include "wire.h"

namespace {

bool knownAgent(const QString &agent) { return agent == "claude" || agent == "agy" || agent == "codex"; }

QString sessionOrderKey(const Session *session) {
    return session->hostKey() + QLatin1Char('/') + session->id();
}

QString fleetStateOf(const Session *session) {
    if (!session->reachable())
        return QStringLiteral("unreachable");
    if (!session->started())
        return QStringLiteral("not started");
    if (!session->running())
        return QStringLiteral("exited");
    const QString phase = session->phase(), activity = session->activity();
    if (phase == QLatin1String("blocked") || activity == QLatin1String("blocked"))
        return QStringLiteral("needs you");
    if (phase == QLatin1String("working") || activity == QLatin1String("working"))
        return QStringLiteral("working");
    if (phase == QLatin1String("unread") || activity == QLatin1String("done"))
        return QStringLiteral("done");
    return QStringLiteral("idle");
}

bool fleetAgentChanged(const QCborMap &prev, const QCborMap &next) {
    const auto str = [](const QCborMap &m, const char *k) { return m.value(QLatin1String(k)).toString(); };
    if (str(prev, "state") != str(next, "state") || str(prev, "phase") != str(next, "phase")
        || str(prev, "question") != str(next, "question") || str(prev, "kind") != str(next, "kind")
        || str(prev, "name") != str(next, "name")
        || prev.value(QLatin1String("running")).toBool() != next.value(QLatin1String("running")).toBool()
        || prev.value(QLatin1String("failed")).toBool() != next.value(QLatin1String("failed")).toBool()
        || prev.value(QLatin1String("reachable")).toBool() != next.value(QLatin1String("reachable")).toBool())
        return true;
    const QString prevReq = prev.value(QLatin1String("request")).toMap().value(QLatin1String("id")).toString();
    const QString nextReq = next.value(QLatin1String("request")).toMap().value(QLatin1String("id")).toString();
    return prevReq != nextReq;
}

// crewd beside the window when it's run from where it was built or
// installed, else whichever is on the PATH. Inside a Linux AppImage, prefer
// the synced ~/.local/bin/crewd so background daemons and hooks don't pin an
// ephemeral FUSE mount.
QString crewdProgram() {
    const QString beside = QCoreApplication::applicationDirPath() + "/crewd";
#ifndef Q_OS_MACOS
    if (!qEnvironmentVariableIsEmpty("APPIMAGE") && QFileInfo(beside).isExecutable()) {
        const QString stable = QDir::homePath() + QStringLiteral("/.local/bin/crewd");
        if (QFileInfo(stable).isExecutable())
            return stable;
    }
#endif
    return QFileInfo(beside).isExecutable() ? beside : QStringLiteral("crewd");
}

} // namespace

Backend::Backend(const QString &stateDirectory, const QString &localSocket, QObject *parent) : QObject(parent) {
    // Many changes at once make one pass over what's waiting.
    connect(this, &Backend::approvalsChanged, this, [this] {
        if (std::exchange(m_decisionsPending, true))
            return;
        QTimer::singleShot(0, this, [this] {
            m_decisionsPending = false;
            syncDecisions();
        });
    });
    const QString directory = stateDirectory.isEmpty()
        ? QStandardPaths::writableLocation(QStandardPaths::GenericConfigLocation) + "/crew"
        : stateDirectory;
    m_stateFile = directory + "/window.json";
    // Before crewd, the window kept everything in the file crewd now keeps
    // its agents in.
    m_legacyFile = directory + "/sessions.json";

    m_saveLater.setSingleShot(true);
    m_saveLater.setInterval(200);
    connect(&m_saveLater, &QTimer::timeout, this, &Backend::save);

    m_localIdFallback.setSingleShot(true);
    m_localIdFallback.setInterval(1500);
    connect(&m_localIdFallback, &QTimer::timeout, this, [this] {
        m_localIdTimedOut = true;
        reconcileDirectory();
    });

    m_tailscaleTimeout.setSingleShot(true);
    m_tailscaleTimeout.setInterval(3000);
    connect(&m_tailscaleTimeout, &QTimer::timeout, this, [this] {
        if (m_tailscaleProcess && m_tailscaleProcess->state() != QProcess::NotRunning)
            m_tailscaleProcess->kill();
    });

    readLocalCrewdIdFromDisk(stateDirectory);
    m_sync = new SyncClient(directory + "/sync.json", this);
    m_config = new ConfigStore(directory, this);
    m_config->attachSync(m_sync);
    m_fontSize = m_config->fontSize();
    m_scrollSpeed = m_config->scrollSpeed();
    m_tabLayout = m_config->tabs();
    m_askBeforeAgentMessages = m_config->askBeforeAgentMessages();
    connect(m_config, &ConfigStore::desktopChanged, this, [this] {
        const int next = m_config->fontSize();
        if (next != m_fontSize) {
            m_fontSize = next;
            emit fontSizeChanged();
        }
        const qreal nextSpeed = m_config->scrollSpeed();
        if (!qFuzzyCompare(nextSpeed, m_scrollSpeed)) {
            m_scrollSpeed = nextSpeed;
            emit scrollSpeedChanged();
        }
        const QString nextTabs = m_config->tabs();
        if (nextTabs != m_tabLayout) {
            m_tabLayout = nextTabs;
            emit tabLayoutChanged();
            rebuild();
        }
        const bool nextAsk = m_config->askBeforeAgentMessages();
        if (nextAsk != m_askBeforeAgentMessages) {
            m_askBeforeAgentMessages = nextAsk;
            emit askBeforeAgentMessagesChanged();
            for (Host *host : std::as_const(m_hosts))
                sendMessagePolicy(host);
        }
        primaryMayHaveChanged();
    });
    connect(m_sync, &SyncClient::directoryChanged, this, &Backend::reconcileDirectory);
    connect(m_sync, &SyncClient::stateChanged, this, &Backend::updateSyncFlags);
    connect(m_sync, &SyncClient::signedOut, this, &Backend::restoreLocalHosts);

    m_localHost = addHostObject(localSocket.isEmpty() ? new Host("local", {crewdProgram(), "--stdio"}, {}, this)
                                                      : Host::overSocket("local", localSocket, this));
    connect(m_localHost, &Host::crewdIdChanged, this, [this] {
        if (!m_localHost->crewdId().isEmpty() && m_localHost->crewdId() != m_localCrewdId) {
            m_localCrewdId = m_localHost->crewdId();
            m_localIdFallback.stop();
            reconcileDirectory();
            updateSyncFlags();
        }
    });
    connect(m_localHost, &Host::stateChanged, this, [this] {
        if (m_localHost->connected() && !m_localHost->crewdId().isEmpty()) {
            if (m_localHost->crewdId() != m_localCrewdId)
                m_localCrewdId = m_localHost->crewdId();
            m_localIdFallback.stop();
            reconcileDirectory();
        } else if (m_localHost->status() == QLatin1String("offline") && m_localCrewdId.isEmpty()
                   && m_sync->isSignedIn()) {
            m_localIdTimedOut = true;
            m_localIdFallback.stop();
            reconcileDirectory();
        }
    });

    m_localConfigHosts = [&] {
        QFile file(m_stateFile);
        QStringList keys;
        if (file.open(QIODevice::ReadOnly))
            for (const QJsonValue &value : QJsonDocument::fromJson(file.readAll()).object().value("hosts").toArray())
                if (const QString k = value.toString(); !k.isEmpty() && !keys.contains(k))
                    keys << k;
        return keys;
    }();

    const bool hasSyncedDirectory = m_sync->isSignedIn() && (m_sync->version() > 0 || !m_sync->computers().isEmpty());
    if (!hasSyncedDirectory) {
        for (const QString &key : std::as_const(m_localConfigHosts))
            if (!hostByKey(key))
                addHostObject(new Host(key, sshCommand(key), ssh(key), this));
    }
    load();
    if (m_deviceId.isEmpty()) {
        m_deviceId = QUuid::createUuid().toString(QUuid::WithoutBraces).left(8);
        m_saveLater.start();
    }
    m_saveStreamCache.setSingleShot(true);
    m_saveStreamCache.setInterval(1000);
    connect(&m_saveStreamCache, &QTimer::timeout, this, &Backend::saveStreamCache);
    m_rebuildStream.setSingleShot(true);
    m_rebuildStream.setInterval(0);
    connect(&m_rebuildStream, &QTimer::timeout, this, &Backend::rebuildStream);
    loadStreamCache();
    for (Host *host : std::as_const(m_hosts))
        host->start();
    // Another computer's agents as last seen, until it's reached and says
    // what it runs now.
    for (Host *host : std::as_const(m_hosts))
        if (!host->isLocal())
            host->seed(QCborArray::fromJsonArray(m_seen.value(host->key()).toArray()));

    if (m_sync->isSignedIn()) {
        if (m_localCrewdId.isEmpty())
            m_localIdFallback.start();
        reconcileDirectory();
    }
    refreshSshKey();
    updateSyncFlags();
    updateSshSetup();

    if (qGuiApp) {
        connect(qGuiApp, &QGuiApplication::applicationStateChanged, this, [this](Qt::ApplicationState state) {
            if (state == Qt::ApplicationActive)
                nudgeRemoteHosts(false);
        });
    }
#if QT_VERSION >= QT_VERSION_CHECK(6, 4, 0)
    if (QNetworkInformation::loadDefaultBackend()) {
        if (auto *net = QNetworkInformation::instance()) {
            if (net->supports(QNetworkInformation::Feature::Reachability)) {
                connect(net, &QNetworkInformation::reachabilityChanged, this,
                        [this](QNetworkInformation::Reachability reachability) {
                            if (reachability == QNetworkInformation::Reachability::Online
                                || reachability == QNetworkInformation::Reachability::Site
                                || reachability == QNetworkInformation::Reachability::Local) {
                                nudgeRemoteHosts(true);
                            }
                        });
            }
            if (net->supports(QNetworkInformation::Feature::TransportMedium)) {
                connect(net, &QNetworkInformation::transportMediumChanged, this,
                        [this](QNetworkInformation::TransportMedium) { nudgeRemoteHosts(true); });
            }
        }
    }
#endif
}

Backend::~Backend() {
    if (m_saveStreamCache.isActive())
        saveStreamCache();
    if (m_tailscaleProcess) {
        m_tailscaleProcess->disconnect(this);
        if (m_tailscaleProcess->state() != QProcess::NotRunning) {
            m_tailscaleProcess->kill();
            m_tailscaleProcess->waitForFinished(500);
        }
        delete m_tailscaleProcess;
        m_tailscaleProcess = nullptr;
    }
    if (m_saveLater.isActive())
        save();
}

QStringList Backend::ssh(const QString &destination) {
    // Support user@host:port and user@[ipv6]:port from synced directories.
    const SshKey::Target parsed = SshKey::parseDestination(destination);
    // Tests stand in for ssh. Disable ControlMaster multiplexing so a dead
    // shared control socket after a network roam can't wedge reconnects, bound
    // TCP connect to 10s (instead of Linux's ~127s SYN timeout), and detect
    // silent drops in 15s (5s x 3).
    QStringList args{qEnvironmentVariable("CREW_SSH", "ssh"),
                     "-T",
                     "-o", "BatchMode=yes",
                     "-o", "StrictHostKeyChecking=accept-new",
                     "-o", "ControlMaster=no",
                     "-o", "ControlPath=none",
                     "-o", "ConnectTimeout=10",
                     "-o", "ServerAliveInterval=5",
                     "-o", "ServerAliveCountMax=3",
                     "-o", "TCPKeepAlive=yes"};
    if (!parsed.port.isEmpty())
        args << "-p" << parsed.port;
    args << "--" << parsed.target;
    return args;
}

QStringList Backend::sshCommand(const QString &destination) {
    return ssh(destination) << remoteCommand();
}

QString Backend::remoteCommand() {
    // crewd is found where the person's own login shell ($SHELL, as a
    // terminal there would be) puts it on PATH, in ~/.local/bin where Crew
    // installs it, and inside /Applications/Crew.app on macOS. The login shell
    // is asked only for PATH, and only as a hint: a profile that fails, as one
    // written for bash fails in dash, or prints things, mustn't keep the
    // computer out of reach. The agents get their environment from crewd,
    // which starts each in a login shell. This runs in sh whatever the login
    // shell is, fish included.
    return QStringLiteral(
        "sh -c 'p=$(\"${SHELL:-sh}\" -lc env </dev/null 2>/dev/null | sed -n \"s/^PATH=//p\" | tail -n 1); "
        "[ -n \"$p\" ] && PATH=$p; PATH=\"$HOME/.local/bin:/Applications/Crew.app/Contents/MacOS:$PATH\"; export PATH; exec crewd --stdio'");
}

void Backend::nudgeRemoteHosts(bool networkChanged) {
    for (Host *host : std::as_const(m_hosts))
        if (host && !host->isLocal())
            host->nudge(networkChanged);
}

void Backend::connectHostSignals(Host *host) {
    connect(host, &Host::sessionsChanged, this, &Backend::rebuild);
    connect(host, &Host::sessionChanged, this, &Backend::runningChanged);
    connect(host, &Host::sessionMetaUpdated, this, &Backend::publishFleetDiff);
    connect(host, &Host::stateChanged, this, &Backend::publishFleetDiff);
    connect(host, &Host::nameChanged, this, &Backend::publishFleetDiff);
    connect(host, &Host::sessionBlocked, this, &Backend::blocked);
    connect(host, &Host::streamReceived, this,
            [this, host](const QCborArray &entries, bool reset, const QStringList &seen) {
                streamArrived(host, entries, reset, seen);
            });
    connect(host, &Host::stateChanged, this, [this, host] {
        if (host->connected() && !m_connectedAt.contains(host))
            m_connectedAt.insert(host, QDateTime::currentMSecsSinceEpoch());
        else if (!host->connected())
            m_connectedAt.remove(host);
        if (host == primaryHost()) {
            sendOutbox();
            emit historyChanged();
        }
    });
    connect(host, &Host::crewdIdChanged, this, &Backend::primaryMayHaveChanged);
    connect(host, &Host::directoryIdChanged, this, &Backend::primaryMayHaveChanged);
    connect(host, &QObject::destroyed, this, [this, host] {
        m_connectedAt.remove(host);
        m_fleetWatchers.remove(host);
        if (m_fleetWatchers.isEmpty())
            m_fleetTracked.clear();
    });
    host->setConfigHandler([this](const QCborMap &req) {
        const QJsonObject res = m_config->handleRequest(
            req.value(QStringLiteral("action")).toString(),
            req.value(QStringLiteral("target")).toString(),
            req.value(QStringLiteral("key")).toString(),
            req.value(QStringLiteral("value")).toJsonValue());
        return QCborValue::fromJsonValue(res).toMap();
    });
    host->setHandlesMessages(true);
    connect(host, &Host::agentSendRequest, this, [this, host](const QCborMap &message) {
        handleAgentSend(host, message);
    });
    host->setHandlesActions(true);
    connect(host, &Host::fleetActionRequest, this, [this, host](const QCborMap &message) {
        handleFleetAction(host, message);
    });
    connect(host, &Host::notificationReceived, this, [this, host](const QCborMap &message) {
        handleNotification(host, message);
    });
    connect(host, &Host::stateChanged, this, [this, host] {
        sendMessagePolicy(host);
        syncSupervisorConfig();
        if (host->authFailed() && !m_sshKey.valid())
            refreshSshKey();
        updateSshSetup();
    });
    connect(host, &Host::nameChanged, this, &Backend::updateSshSetup);
    connect(host, &Host::addressChanged, this, &Backend::updateSshSetup);
    connect(host, &Host::supervisorStatusChanged, this, &Backend::historyChanged);
    connect(host, &Host::messagesChanged, this, &Backend::approvalsChanged);
    connect(host, &Host::sessionMetaUpdated, this, &Backend::notePhase);
    connect(host, &Host::sessionMetaUpdated, this, &Backend::approvalsChanged);
    connect(host, &Host::sessionsChanged, this, &Backend::approvalsChanged);
    connect(host, &Host::stateChanged, this, &Backend::approvalsChanged);
    host->setFleetHandler([this] {
        return QCborMap{{QStringLiteral("scope"), QStringLiteral("fleet")},
                        {QStringLiteral("agents"), fleetAgentsCbor()},
                        {QStringLiteral("computers"), fleetComputersCbor()}};
    });
    host->setFleetWatchHandler([this, host](bool active) { setHostFleetWatch(host, active); });
}

QCborMap Backend::fleetAgentInfo(const Session *session) const {
    const QString state = fleetStateOf(session);
    QString question = session->message();
    if (question.isEmpty() && state == QLatin1String("needs you"))
        question = session->kind() == QLatin1String("permission") ? QStringLiteral("permission to go on")
            : session->kind() == QLatin1String("auth")            ? QStringLiteral("signing in")
                                                                  : QStringLiteral("an answer");
    QCborMap info{{QStringLiteral("id"), session->id()},
                  {QStringLiteral("host"), session->hostKey()},
                  {QStringLiteral("computer"), session->host() ? session->host()->name() : QString()},
                  {QStringLiteral("name"), session->name()},
                  {QStringLiteral("agent"), session->agent()},
                  {QStringLiteral("folder"), session->displayDirectory()},
                  {QStringLiteral("state"), state},
                  {QStringLiteral("phase"), session->phase()},
                  {QStringLiteral("activity"), session->activity()},
                  {QStringLiteral("running"), session->running()},
                  {QStringLiteral("busy"), session->busy()},
                  {QStringLiteral("attention"), session->attention()},
                  {QStringLiteral("failed"), session->failed()},
                  {QStringLiteral("reachable"), session->reachable()},
                  {QStringLiteral("focused"), session == m_shown.data()}};
    if (!session->kind().isEmpty())
        info.insert(QStringLiteral("kind"), session->kind());
    if (!question.isEmpty())
        info.insert(QStringLiteral("question"), question);
    if (!session->statusText().isEmpty())
        info.insert(QStringLiteral("status"), session->statusText());
    if (session->bgTasks() > 0)
        info.insert(QStringLiteral("bg_tasks"), session->bgTasks());
    if (session->awaitingReply())
        info.insert(QStringLiteral("awaiting_reply"), true);
    if (session->lastActivityAt() > 0)
        info.insert(QStringLiteral("last_activity_at"), session->lastActivityAt());
    if (!session->title().isEmpty())
        info.insert(QStringLiteral("title"), session->title());
    const QCborValue req = session->observation().value(QStringLiteral("request"));
    if (req.isMap())
        info.insert(QStringLiteral("request"), req);
    if (session->hasScreen() && session->cols() > 0) {
        const int total = session->scrollbackLines() + session->rows();
        QStringList tail;
        for (int line = total - 1; line >= 0 && tail.size() < 10; --line) {
            QString row = session->text(line, 0, line, session->cols() - 1);
            while (!row.isEmpty() && row.back().isSpace())
                row.chop(1);
            if (!row.trimmed().isEmpty())
                tail.prepend(row);
        }
        if (!tail.isEmpty())
            info.insert(QStringLiteral("screen_tail"), tail.join('\n'));
    }
    return info;
}

QCborArray Backend::fleetAgentsCbor() const {
    QCborArray list;
    for (const Session *session : m_sessions)
        list.append(fleetAgentInfo(session));
    return list;
}

QCborArray Backend::fleetComputersCbor() const {
    QCborArray list;
    for (const Host *host : m_hosts) {
        QCborArray recent;
        for (const QString &dir : host->recentDirectories())
            recent.append(dir);
        list.append(QCborMap{{QStringLiteral("id"), host->crewdId().isEmpty() ? host->directoryId() : host->crewdId()},
                             {QStringLiteral("key"), host->key()},
                             {QStringLiteral("name"), host->name()},
                             {QStringLiteral("local"), host->isLocal()},
                             {QStringLiteral("connected"), host->connected()},
                             {QStringLiteral("recent"), recent}});
    }
    return list;
}

void Backend::setHostFleetWatch(Host *host, bool active) {
    if (!host)
        return;
    if (active) {
        if (m_fleetWatchers.isEmpty()) {
            m_fleetTracked.clear();
            for (const Session *session : std::as_const(m_sessions))
                m_fleetTracked.insert(sessionOrderKey(session), fleetAgentInfo(session));
        }
        m_fleetWatchers.insert(host);
        host->send(QCborMap{{QStringLiteral("t"), QStringLiteral("fleet_snapshot")},
                            {QStringLiteral("agents"), fleetAgentsCbor()}});
    } else {
        m_fleetWatchers.remove(host);
        if (m_fleetWatchers.isEmpty())
            m_fleetTracked.clear();
    }
}

void Backend::publishFleetDiff() {
    if (m_fleetWatchers.isEmpty())
        return;
    QHash<QString, QCborMap> next;
    QList<QCborMap> events;
    for (const Session *session : std::as_const(m_sessions)) {
        const QString key = sessionOrderKey(session);
        const QCborMap info = fleetAgentInfo(session);
        auto prevIt = m_fleetTracked.constFind(key);
        if (prevIt == m_fleetTracked.constEnd()) {
            events.append(QCborMap{{QStringLiteral("t"), QStringLiteral("fleet_event")},
                                   {QStringLiteral("event"), QStringLiteral("added")},
                                   {QStringLiteral("agent"), info}});
        } else if (fleetAgentChanged(prevIt.value(), info)) {
            events.append(QCborMap{{QStringLiteral("t"), QStringLiteral("fleet_event")},
                                   {QStringLiteral("event"), QStringLiteral("state")},
                                   {QStringLiteral("agent"), info},
                                   {QStringLiteral("prev_state"), prevIt.value().value(QStringLiteral("state"))},
                                   {QStringLiteral("prev_phase"), prevIt.value().value(QStringLiteral("phase"))}});
        }
        next.insert(key, info);
    }
    for (auto it = m_fleetTracked.constBegin(); it != m_fleetTracked.constEnd(); ++it) {
        if (!next.contains(it.key())) {
            events.append(QCborMap{{QStringLiteral("t"), QStringLiteral("fleet_event")},
                                   {QStringLiteral("event"), QStringLiteral("removed")},
                                   {QStringLiteral("agent"), it.value()}});
        }
    }
    m_fleetTracked = std::move(next);
    if (events.isEmpty())
        return;
    for (Host *watcher : std::as_const(m_fleetWatchers)) {
        if (!watcher || !watcher->connected())
            continue;
        for (const QCborMap &event : events)
            watcher->send(event);
    }
}

Host *Backend::addHostObject(Host *host) {
    m_hosts << host;
    connectHostSignals(host);
    return host;
}

Host *Backend::hostByKey(const QString &key) const {
    for (Host *host : m_hosts)
        if (host->key() == key)
            return host;
    for (Host *host : m_hosts)
        if ((!host->directoryId().isEmpty() && host->directoryId() == key)
            || (!host->address().isEmpty() && host->address() == key)
            || (!host->crewdId().isEmpty() && host->crewdId() == key))
            return host;
    return nullptr;
}

QObject *Backend::host(const QString &key) const { return hostByKey(key); }

QList<QObject *> Backend::hosts() const {
    QList<QObject *> list;
    for (Host *host : m_hosts)
        list << host;
    return list;
}

QVariantList Backend::tailscaleHosts() const {
    auto matchesHost = [](const QString &raw, const QString &dest, const QString &ip) {
        if (raw.isEmpty())
            return false;
        QString hostPart = raw.contains(QLatin1Char('@')) ? raw.section(QLatin1Char('@'), 1) : raw;
        if (hostPart.contains(QLatin1Char(':')) && !hostPart.startsWith(QLatin1Char('['))
            && hostPart.count(QLatin1Char(':')) == 1)
            hostPart = hostPart.section(QLatin1Char(':'), 0, 0);
        const QString shortHost = hostPart.section(QLatin1Char('.'), 0, 0);
        return hostPart.compare(dest, Qt::CaseInsensitive) == 0
            || (!dest.contains(QLatin1Char('.')) && shortHost.compare(dest, Qt::CaseInsensitive) == 0)
            || (!ip.isEmpty() && hostPart.compare(ip, Qt::CaseInsensitive) == 0);
    };
    QVariantList available;
    for (const QVariant &entry : m_tailscaleHosts) {
        const QVariantMap peer = entry.toMap();
        const QString dest = peer.value(QStringLiteral("destination")).toString();
        const QString ip = peer.value(QStringLiteral("ip")).toString();
        bool alreadyAdded = false;
        for (Host *host : m_hosts) {
            if (host->isLocal())
                continue;
            if (matchesHost(host->key(), dest, ip) || matchesHost(host->address(), dest, ip)) {
                alreadyAdded = true;
                break;
            }
        }
        if (!alreadyAdded)
            available.append(entry);
    }
    return available;
}

void Backend::refreshTailscaleHosts() {
    if (m_tailscaleProcess)
        return;
    const QString program = tailscaleProgram();
    if (program.isEmpty()) {
        if (!m_tailscaleHosts.isEmpty()) {
            m_tailscaleHosts.clear();
            emit tailscaleHostsChanged();
        }
        return;
    }
    auto *process = new QProcess(this);
    m_tailscaleProcess = process;
    auto finish = [this, process](const QVariantList &hosts) {
        if (m_tailscaleProcess != process)
            return;
        m_tailscaleTimeout.stop();
        m_tailscaleProcess = nullptr;
        process->deleteLater();
        if (m_tailscaleHosts != hosts) {
            m_tailscaleHosts = hosts;
            emit tailscaleHostsChanged();
        }
    };
    connect(process, &QProcess::finished, this, [finish, process](int code, QProcess::ExitStatus status) {
        finish(status == QProcess::NormalExit && code == 0 ? parseTailscaleStatus(process->readAllStandardOutput())
                                                           : QVariantList{});
    });
    connect(process, &QProcess::errorOccurred, this, [finish, process](QProcess::ProcessError) {
        if (process->state() == QProcess::NotRunning)
            finish({});
    });
    m_tailscaleTimeout.start();
    process->start(program, {QStringLiteral("status"), QStringLiteral("--json")});
}

QString Backend::sshRemoteCommand() const {
    return SshKey::remoteAuthorizeCommand(m_sshKey.publicKey);
}

int Backend::authFailedHostCount() const {
    int count = 0;
    for (Host *host : m_hosts)
        if (!host->isLocal() && host->authFailed())
            ++count;
    return count;
}

QStringList Backend::authFailedHostNames() const {
    QStringList names;
    for (Host *host : m_hosts)
        if (!host->isLocal() && host->authFailed())
            names << host->name();
    return names;
}

QList<SshKey::RemoteTarget> Backend::sshSetupTargets() const {
    QList<SshKey::RemoteTarget> authFailed;
    QList<SshKey::RemoteTarget> allRemote;
    for (Host *host : m_hosts) {
        if (host->isLocal())
            continue;
        const QString dest = host->sshTarget();
        if (dest.isEmpty())
            continue;
        const SshKey::RemoteTarget entry{host->name(), dest};
        allRemote << entry;
        if (host->authFailed())
            authFailed << entry;
    }
    return !authFailed.isEmpty() ? authFailed : allRemote;
}

QString Backend::sshSetupScript() const {
    if (!m_sshKey.valid())
        return {};
    return SshKey::multiHostSetupScript(m_sshKey.publicKey, sshSetupTargets());
}

int Backend::sshSetupTargetCount() const { return int(sshSetupTargets().size()); }

QString Backend::sshCopyIdCommand(const QString &hostKey) const {
    Host *h = hostByKey(hostKey);
    if (!h || h->isLocal())
        return {};
    return SshKey::copyIdCommand(h->sshTarget(), m_sshKey.displayPath);
}

void Backend::refreshSshKey() {
    const SshKey::LocalKey found = SshKey::findLocalKey();
    const bool changed = found != m_sshKey || (found.valid() && !m_sshKeyError.isEmpty());
    if (!changed)
        return;
    m_sshKey = found;
    if (m_sshKey.valid())
        m_sshKeyError.clear();
    emit sshKeyChanged();
    emit sshSetupChanged();
}

QString Backend::generateSshKey() {
    QString error;
    const SshKey::LocalKey created = SshKey::generateLocalKey(&error);
    if (!created.valid()) {
        if (error != m_sshKeyError) {
            m_sshKeyError = error;
            emit sshKeyChanged();
        }
        return error;
    }
    m_sshKey = created;
    m_sshKeyError.clear();
    emit sshKeyChanged();
    emit sshSetupChanged();
    retryAuthFailedHosts();
    return {};
}

void Backend::retryAuthFailedHosts() {
    for (Host *host : std::as_const(m_hosts))
        if (!host->isLocal() && host->authFailed())
            host->retry();
}

void Backend::updateSshSetup() { emit sshSetupChanged(); }

QList<QObject *> Backend::sessions() const {
    QList<QObject *> list;
    for (Session *session : m_sessions)
        list << session;
    return list;
}

void Backend::rebuild() {
    QList<Session *> grouped;
    for (Host *host : std::as_const(m_hosts))
        grouped << host->sessions();

    QList<Session *> sessions = grouped;
    if (!m_tabOrder.isEmpty()) {
        QHash<QString, Session *> byKey;
        for (Session *s : std::as_const(grouped))
            byKey.insert(sessionOrderKey(s), s);
        sessions.clear();
        QStringList nextOrder;
        QSet<QString> placed;
        for (const QString &k : std::as_const(m_tabOrder)) {
            if (placed.contains(k))
                continue;
            if (Session *s = byKey.take(k)) {
                sessions << s;
                nextOrder << k;
                placed.insert(k);
            } else {
                const QString hostKey = k.section(QLatin1Char('/'), 0, 0);
                if (Host *h = hostByKey(hostKey); h && !h->connected()) {
                    nextOrder << k;
                    placed.insert(k);
                }
            }
        }
        for (Session *s : std::as_const(grouped)) {
            const QString k = sessionOrderKey(s);
            if (!placed.contains(k)) {
                sessions << s;
                nextOrder << k;
                placed.insert(k);
            }
        }
        m_tabOrder = nextOrder;
    }

    const int was = m_current;
    m_sessions = sessions;
    m_saveLater.start();
    emit sessionsChanged();
    emit runningChanged();

    // What was shown stays shown, wherever it is now. When it's gone, the
    // one after it moves up into its place, or the one before when it was
    // the last.
    int index = m_shown ? int(m_sessions.indexOf(m_shown.data())) : -1;
    if (index < 0 && !m_pendingId.isEmpty()) {
        if (Host *host = hostByKey(m_pendingHost); host && host->session(m_pendingId)) {
            index = int(m_sessions.indexOf(host->session(m_pendingId)));
            m_pendingId.clear();
        }
    }
    if (index < 0 && m_pendingIndex >= 0 && m_localHost && m_localHost->sessionCount() > 0) {
        index = qMin(m_pendingIndex, int(m_sessions.size()) - 1);
        m_pendingIndex = -1;
    }
    if (index < 0 && !m_sessions.isEmpty())
        index = qBound(0, was, int(m_sessions.size()) - 1);
    m_current = index;
    m_shown = m_sessions.value(index);
    emit currentChanged();
    publishFleetDiff();
}

void Backend::setCurrent(int index) {
    if (m_sessions.isEmpty())
        index = -1;
    else
        index = qBound(0, index, int(m_sessions.size()) - 1);
    if (index == m_current)
        return;
    m_current = index;
    m_shown = m_sessions.value(index);
    m_pendingId.clear();
    m_pendingIndex = -1;
    emit currentChanged();
    m_saveLater.start();
}

void Backend::select(Session *session) {
    setCurrent(int(m_sessions.indexOf(session)));
}

QObject *Backend::currentSession() const { return m_sessions.value(m_current); }

int Backend::runningCount() const {
    int count = 0;
    for (Session *session : m_sessions)
        count += session->running() ? 1 : 0;
    return count;
}

void Backend::setFontSize(int size) {
    size = qBound(9, size, 32);
    if (size == m_fontSize)
        return;
    m_fontSize = size;
    if (m_config)
        m_config->setFontSize(size);
    emit fontSizeChanged();
    m_saveLater.start();
}

void Backend::setScrollSpeed(qreal speed) {
    speed = qBound(0.25, speed, 5.0);
    if (qFuzzyCompare(speed, m_scrollSpeed))
        return;
    m_scrollSpeed = speed;
    if (m_config)
        m_config->setScrollSpeed(speed);
    emit scrollSpeedChanged();
}

void Backend::setTabLayout(const QString &layout) {
    const QString normalized = layout.trimmed().compare(QLatin1String("horizontal"), Qt::CaseInsensitive) == 0
        ? QStringLiteral("horizontal")
        : QStringLiteral("vertical");
    if (normalized == m_tabLayout)
        return;
    m_tabLayout = normalized;
    if (m_config)
        m_config->setTabs(normalized);
    emit tabLayoutChanged();
    rebuild();
}

void Backend::setSupervisorOpen(bool open) {
    if (open == m_supervisorOpen)
        return;
    m_supervisorOpen = open;
    emit supervisorOpenChanged();
    m_saveLater.start();
}

void Backend::create(const QString &hostKey, const QString &agent, const QString &directory, const QString &name,
                     bool skipPermissions) {
    createAgent(hostKey, agent, directory, name, skipPermissions,
                [this](const QString &error, const QString &) { emit created(error); });
}

void Backend::createAgent(const QString &hostKey, const QString &agent, const QString &directory, const QString &name,
                          bool skipPermissions,
                          std::function<void(const QString &error, const QString &createdName)> done) {
    Host *host = hostByKey(hostKey);
    if (!knownAgent(agent)) {
        done(tr("Crew runs Claude Code, Antigravity or Codex."), {});
        return;
    }
    if (!host || !host->connected()) {
        done(host && !host->error().isEmpty() ? host->error()
                                              : tr("Can't reach %1 just now.").arg(host ? host->name() : hostKey),
             {});
        return;
    }
    QPointer<Host> guard(host);
    host->request({{"t", "create"}, {"agent", agent}, {"dir", directory}, {"name", name}, {"skip", skipPermissions}},
                  [this, guard, agent, hostKey, name, directory, done](const QCborMap &reply) {
                      if (reply.value("lost").toBool()) {
                          done(tr("Lost the connection to %1.").arg(guard ? guard->name() : hostKey), {});
                          return;
                      }
                      if (reply.contains(QStringLiteral("problem"))) {
                          const QCborMap problem = reply.value("problem").toMap();
                          const QString code = problem.value("code").toString(), arg = problem.value("arg").toString();
                          done(code == "missing" ? tr("There's no folder at %1.").arg(arg)
                               : code == "file"  ? tr("%1 is a file, not a folder.").arg(arg)
                                                 : tr("Crew runs Claude Code, Antigravity or Codex."),
                               {});
                          return;
                      }
                      if (m_lastAgent != agent) {
                          m_lastAgent = agent;
                          emit lastAgentChanged();
                      }
                      if (m_lastHost != hostKey) {
                          m_lastHost = hostKey;
                          emit lastHostChanged();
                      }
                      m_saveLater.start();
                      const QString id = reply.value("id").toString();
                      QString createdName = name.trimmed();
                      // The list with it in has already arrived.
                      if (Session *session = guard ? guard->session(id) : nullptr) {
                          select(session);
                          if (!session->name().isEmpty())
                              createdName = session->name();
                      } else {
                          m_pendingHost = hostKey;
                          m_pendingId = id;
                      }
                      if (createdName.isEmpty())
                          createdName = QFileInfo(directory).fileName();
                      done({}, createdName);
                  });
}

void Backend::complete(const QString &hostKey, const QString &partial) {
    Host *host = hostByKey(hostKey);
    if (!host)
        return;
    host->request({{"t", "complete"}, {"partial", partial}}, [this, hostKey, partial](const QCborMap &reply) {
        QStringList folders;
        for (const QCborValue &value : reply.value("list").toArray())
            folders << value.toString();
        emit completed(hostKey, partial, folders);
    });
}

void Backend::close(int index) {
    if (Session *session = m_sessions.value(index); session && session->host())
        session->host()->send({{"t", "close"}, {"id", session->id()}});
}

void Backend::restart(int index) {
    if (Session *session = m_sessions.value(index); session && session->host())
        session->host()->send({{"t", "restart"}, {"id", session->id()}});
}

void Backend::rename(int index, const QString &name) {
    Session *session = m_sessions.value(index);
    if (session && session->host() && !name.trimmed().isEmpty())
        session->host()->send({{"t", "rename"}, {"id", session->id()}, {"name", name.trimmed()}});
}

void Backend::move(int from, int to) {
    Session *session = m_sessions.value(from);
    if (!session || !session->host() || to < 0 || to >= m_sessions.size() || from == to)
        return;
    // Free-form ordering across all computers in both sidebar and tab bar modes;
    // updates immediately without waiting on a crewd roundtrip.
    m_sessions.move(from, to);
    QStringList nextOrder;
    QSet<QString> liveKeys;
    for (Session *s : std::as_const(m_sessions)) {
        const QString k = sessionOrderKey(s);
        nextOrder << k;
        liveKeys.insert(k);
    }
    for (const QString &k : std::as_const(m_tabOrder)) {
        if (liveKeys.contains(k))
            continue;
        const QString hostKey = k.section(QLatin1Char('/'), 0, 0);
        if (Host *h = hostByKey(hostKey); h && !h->connected())
            nextOrder << k;
    }
    m_tabOrder = nextOrder;
    if (m_shown)
        m_current = int(m_sessions.indexOf(m_shown.data()));
    emit sessionsChanged();
    emit currentChanged();
    m_saveLater.start();

    // Keep per-host order in crewd aligned with the relative order here.
    int local = 0;
    for (Session *s : std::as_const(m_sessions)) {
        if (s == session)
            break;
        if (s->host() == session->host())
            ++local;
    }
    const QList<Session *> own = session->host()->sessions();
    if (own.value(local) != session)
        session->host()->send({{"t", "move"}, {"id", session->id()}, {"to", local}});
}

void Backend::copy(const QString &text) {
    if (auto *clipboard = QGuiApplication::clipboard())
        clipboard->setText(text);
}

void Backend::next() {
    if (!m_sessions.isEmpty())
        setCurrent((m_current + 1) % int(m_sessions.size()));
}

void Backend::previous() {
    if (!m_sessions.isEmpty())
        setCurrent((m_current - 1 + int(m_sessions.size())) % int(m_sessions.size()));
}

QString Backend::addHost(const QString &destination) {
    const QString key = destination.trimmed();
    if (key.isEmpty())
        return tr("Type how ssh reaches it: an alias from ~/.ssh/config, or user@host.");
    if (key.contains(QRegularExpression("\\s")) || key.startsWith('-') || key == "local")
        return tr("That isn't something ssh can reach.");
    if (hostByKey(key))
        return tr("%1 is already on the list.").arg(key);
    if (m_sync->isSignedIn()) {
        for (const QJsonValue &val : m_sync->computers()) {
            const QJsonObject obj = val.toObject();
            if (obj.value(QStringLiteral("address")).toString() == key
                || obj.value(QStringLiteral("id")).toString() == key)
                return tr("%1 is already on the list.").arg(key);
        }
        const QString id = QUuid::createUuid().toString(QUuid::WithoutBraces);
        m_justAddedIds.insert(id);
        m_sync->addComputer(id, SyncClient::derivedComputerName(key), key);
        return {};
    }
    // Just added, so crewd goes in there by itself if it isn't there yet.
    Host *host = addHostObject(new Host(key, sshCommand(key), ssh(key), this));
    host->setInstallWhenMissing(true);
    host->start();
    if (!m_localConfigHosts.contains(key))
        m_localConfigHosts << key;
    emit hostsChanged();
    emit tailscaleHostsChanged();
    updateSshSetup();
    m_saveLater.start();
    return {};
}

void Backend::removeHost(const QString &key) {
    Host *host = hostByKey(key);
    if (!host)
        return;
    if (m_sync->isSignedIn()) {
        const QString dirId = host->directoryId();
        if (!dirId.isEmpty()) {
            m_sync->removeComputer(dirId);
            return;
        }
        if (host->isLocal())
            return;
    } else if (host->isLocal()) {
        return;
    }
    m_hosts.removeOne(host);
    m_localConfigHosts.removeAll(host->key());
    if (m_lastHost == host->key() || m_lastHost == key) {
        m_lastHost = QStringLiteral("local");
        emit lastHostChanged();
    }
    emit hostsChanged();
    emit tailscaleHostsChanged();
    updateSshSetup();
    rebuild();
    host->deleteLater();
    m_saveLater.start();
}

void Backend::renameHost(const QString &key, const QString &name) {
    const QString trimmed = name.trimmed();
    Host *host = hostByKey(key);
    if (!host || trimmed.isEmpty())
        return;
    if (m_sync->isSignedIn() && !host->directoryId().isEmpty()) {
        m_sync->renameComputer(host->directoryId(), trimmed);
    } else {
        host->setDisplayName(trimmed);
    }
}

void Backend::moveHost(const QString &key, int to) {
    Host *host = hostByKey(key);
    if (!host)
        return;
    if (m_sync->isSignedIn() && !host->directoryId().isEmpty())
        m_sync->moveComputer(host->directoryId(), to);
}

QString Backend::addThisComputer(const QString &name, const QString &address) {
    if (!m_sync->isSignedIn())
        return tr("Sign in to sync first.");
    const QString cleanAddress = address.trimmed();
    if (cleanAddress.isEmpty() || cleanAddress.contains(QRegularExpression("\\s")) || cleanAddress.startsWith('-'))
        return tr("Enter how ssh reaches this computer, such as user@host.");
    QString id = m_localCrewdId;
    if (id.isEmpty() && m_localHost)
        id = m_localHost->crewdId();
    if (id.isEmpty())
        return tr("Waiting for this computer's crewd to connect.");
    const QString cleanName = name.trimmed().isEmpty() ? defaultComputerName() : name.trimmed();
    m_sync->addComputer(id, cleanName, cleanAddress);
    return {};
}

QString Backend::migrateLocalHosts() {
    if (!m_sync->isSignedIn())
        return tr("Sign in to sync first.");
    QJsonArray entries;
    QSet<QString> seenIds;
    QSet<QString> seenAddresses;

    QString selfId = m_localCrewdId;
    if (selfId.isEmpty() && m_localHost)
        selfId = m_localHost->crewdId();
    const QString selfAddress = suggestSelfAddress();
    if (!selfId.isEmpty() && !selfAddress.isEmpty()) {
        entries.append(QJsonObject{{QStringLiteral("id"), selfId},
                                   {QStringLiteral("name"), defaultComputerName()},
                                   {QStringLiteral("address"), selfAddress}});
        seenIds.insert(selfId);
        seenAddresses.insert(selfAddress);
    }

    for (const QString &alias : std::as_const(m_localConfigHosts)) {
        const QString resolved = SyncClient::resolveSshAlias(alias);
        if (resolved.isEmpty() || seenAddresses.contains(resolved))
            continue;
        QString id;
        if (Host *live = hostByKey(alias); live && !live->isLocal() && !live->crewdId().isEmpty())
            id = live->crewdId();
        if (!id.isEmpty() && id == selfId)
            continue;
        if (id.isEmpty() || seenIds.contains(id))
            id = QUuid::createUuid().toString(QUuid::WithoutBraces);
        const QString name = alias.contains('@') || alias.contains('.')
            ? SyncClient::derivedComputerName(resolved)
            : alias;
        entries.append(QJsonObject{{QStringLiteral("id"), id},
                                   {QStringLiteral("name"), name},
                                   {QStringLiteral("address"), resolved}});
        seenIds.insert(id);
        seenAddresses.insert(resolved);
    }

    if (entries.isEmpty())
        return tr("No computers with reachable addresses found. Add this computer below instead.");
    m_sync->replaceComputers(entries);
    return {};
}

QString Backend::suggestSelfAddress() const { return SyncClient::suggestSelfAddress(); }

QString Backend::defaultComputerName() const { return SyncClient::defaultComputerName(); }

void Backend::readLocalCrewdIdFromDisk(const QString &stateDirectory) {
    QStringList candidates;
    if (const QString fromEnv = qEnvironmentVariable("CREW_STATE").trimmed(); !fromEnv.isEmpty())
        candidates << fromEnv + QStringLiteral("/id");
    if (stateDirectory.isEmpty())
        candidates << QDir::homePath() + QStringLiteral("/.config/crew/id");
    else
        candidates << stateDirectory + QStringLiteral("/id");
    static const QRegularExpression uuidRe(
        QStringLiteral("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"));
    for (const QString &path : candidates) {
        QFile file(path);
        if (file.open(QIODevice::ReadOnly)) {
            const QString id = QString::fromUtf8(file.readAll()).trimmed();
            if (uuidRe.match(id).hasMatch()) {
                m_localCrewdId = id;
                return;
            }
        }
    }
}

void Backend::reconcileDirectory() {
    if (!m_sync || !m_sync->isSignedIn()) {
        updateSyncFlags();
        return;
    }
    const QJsonArray computers = m_sync->computers();
    // Before an empty brand-new hub has been populated (version 0, 0 computers),
    // keep any pre-sync window.json hosts alive so migration can read their crewd IDs.
    if (m_sync->version() == 0 && computers.isEmpty()) {
        updateSyncFlags();
        return;
    }
    // Wait until we know our own crewd ID (from disk or welcome) before opening
    // SSH connections to directory entries, so the window never SSHs to itself.
    if (m_localCrewdId.isEmpty() && m_localHost && !m_localHost->connected() && !m_localIdTimedOut) {
        if (!m_localIdFallback.isActive())
            m_localIdFallback.start();
        updateSyncFlags();
        return;
    }

    QList<Host *> nextHosts;
    QSet<QString> seenIds;
    bool foundLocal = false;

    const auto findExistingRemote = [&](const QString &id, const QString &address) -> Host * {
        for (Host *host : std::as_const(m_hosts)) {
            if (host->isLocal() || nextHosts.contains(host))
                continue;
            if (!host->directoryId().isEmpty() && host->directoryId() == id && host->address() == address)
                return host;
        }
        for (Host *host : std::as_const(m_hosts)) {
            if (host->isLocal() || nextHosts.contains(host))
                continue;
            if (host->directoryId().isEmpty() && host->key() == address)
                return host;
        }
        return nullptr;
    };

    for (const QJsonValue &val : computers) {
        const QJsonObject obj = val.toObject();
        const QString id = obj.value(QStringLiteral("id")).toString().trimmed();
        const QString name = obj.value(QStringLiteral("name")).toString().trimmed();
        const QString address = obj.value(QStringLiteral("address")).toString().trimmed();
        if (id.isEmpty() || address.isEmpty() || seenIds.contains(id))
            continue;
        seenIds.insert(id);

        if (!m_localCrewdId.isEmpty() && id == m_localCrewdId) {
            foundLocal = true;
            m_localHost->setDirectoryId(id);
            m_localHost->setDisplayName(name);
            m_localHost->setAddress(address);
            nextHosts << m_localHost;
            continue;
        }

        Host *remote = findExistingRemote(id, address);
        if (remote) {
            remote->setDirectoryId(id);
            remote->setAddress(address);
            remote->setDisplayName(name);
            nextHosts << remote;
        } else {
            remote = new Host(id, sshCommand(address), ssh(address), this);
            remote->setDirectoryId(id);
            remote->setAddress(address);
            remote->setDisplayName(name);
            connectHostSignals(remote);
            if (m_justAddedIds.remove(id) || (!m_seen.contains(id) && !m_seen.contains(address)))
                remote->setInstallWhenMissing(true);
            const QJsonArray cached = m_seen.contains(id) ? m_seen.value(id).toArray()
                                                          : m_seen.value(address).toArray();
            if (!cached.isEmpty())
                remote->seed(QCborArray::fromJsonArray(cached));
            remote->start();
            nextHosts << remote;
        }
    }

    if (!foundLocal && m_localHost) {
        m_localHost->setDirectoryId({});
        m_localHost->setDisplayName({});
        m_localHost->setAddress({});
        nextHosts.prepend(m_localHost);
    }

    QList<Host *> removed;
    for (Host *host : std::as_const(m_hosts))
        if (!nextHosts.contains(host) && !host->isLocal())
            removed << host;

    for (Host *host : removed) {
        if (host->connected() || !host->seen().isEmpty())
            m_seen.insert(host->key(), host->seen().toJsonArray());
        host->deleteLater();
    }

    if (nextHosts != m_hosts) {
        m_hosts = nextHosts;
        if (!hostByKey(m_lastHost)) {
            m_lastHost = QStringLiteral("local");
            emit lastHostChanged();
        }
        emit hostsChanged();
        emit tailscaleHostsChanged();
        updateSshSetup();
        rebuild();
    }
    updateSyncFlags();
}

void Backend::restoreLocalHosts() {
    m_localIdFallback.stop();
    if (m_localHost) {
        m_localHost->setDirectoryId({});
        m_localHost->setDisplayName({});
        m_localHost->setAddress({});
    }
    QList<Host *> nextHosts;
    if (m_localHost)
        nextHosts << m_localHost;
    for (const QString &key : std::as_const(m_localConfigHosts)) {
        Host *existing = nullptr;
        for (Host *host : std::as_const(m_hosts)) {
            if (!host->isLocal() && host->key() == key && host->directoryId().isEmpty()) {
                existing = host;
                break;
            }
        }
        if (existing) {
            nextHosts << existing;
        } else {
            auto *host = new Host(key, sshCommand(key), ssh(key), this);
            connectHostSignals(host);
            host->seed(QCborArray::fromJsonArray(m_seen.value(key).toArray()));
            host->start();
            nextHosts << host;
        }
    }
    for (Host *host : std::as_const(m_hosts))
        if (!nextHosts.contains(host) && !host->isLocal())
            host->deleteLater();
    if (nextHosts != m_hosts) {
        m_hosts = nextHosts;
        if (!hostByKey(m_lastHost)) {
            m_lastHost = QStringLiteral("local");
            emit lastHostChanged();
        }
        emit hostsChanged();
        emit tailscaleHostsChanged();
        updateSshSetup();
        rebuild();
    }
    updateSyncFlags();
}

void Backend::updateSyncFlags() {
    bool canMigrate = false;
    bool needsSelfAdd = false;
    if (m_sync && m_sync->isSignedIn() && m_sync->hasDirectory()) {
        const QJsonArray computers = m_sync->computers();
        canMigrate = m_sync->version() == 0 && computers.isEmpty()
            && (!m_localConfigHosts.isEmpty() || !m_localCrewdId.isEmpty());
        if (!m_localCrewdId.isEmpty()) {
            bool found = false;
            for (const QJsonValue &val : computers)
                if (val.toObject().value(QStringLiteral("id")).toString() == m_localCrewdId)
                    found = true;
            needsSelfAdd = !found;
        }
    }
    if (canMigrate != m_canMigrate || needsSelfAdd != m_needsSelfAdd) {
        m_canMigrate = canMigrate;
        m_needsSelfAdd = needsSelfAdd;
        emit syncStateChanged();
    }
}

void Backend::load() {
    QFile file(m_stateFile);
    QJsonObject state;
    if (file.open(QIODevice::ReadOnly)) {
        state = QJsonDocument::fromJson(file.readAll()).object();
    } else {
        // The first run since the window kept it all in one file.
        QFile legacy(m_legacyFile);
        if (legacy.open(QIODevice::ReadOnly)) {
            const QJsonObject old = QJsonDocument::fromJson(legacy.readAll()).object();
            state = old;
            m_pendingIndex = old.value("current").toInt(-1);
            m_saveLater.start();
        }
    }
    m_fontSize = m_config ? m_config->fontSize() : qBound(9, state.value("fontSize").toInt(14), 32);
    m_seen = state.value("seen").toObject();
    m_lastAgent = state.value("lastAgent").toString("claude");
    if (!knownAgent(m_lastAgent))
        m_lastAgent = QStringLiteral("claude");
    m_lastHost = state.value("lastHost").toString("local");
    if (!hostByKey(m_lastHost))
        m_lastHost = QStringLiteral("local");
    const QJsonObject current = state.value("current").toObject();
    m_pendingHost = current.value("host").toString();
    m_pendingId = current.value("id").toString();
    m_tabOrder.clear();
    for (const QJsonValue &val : state.value("tabOrder").toArray())
        if (const QString k = val.toString(); !k.isEmpty())
            m_tabOrder << k;
    m_supervisorOpen = state.value("supervisorOpen").toBool(false);
    m_askBeforeAgentMessages = m_config ? m_config->askBeforeAgentMessages()
                                        : state.value("askBeforeAgentMessages").toBool(true);
    m_supervisorWidth = qBound(260, state.value("supervisorWidth").toInt(340), 1000);
    m_deviceId = state.value("deviceId").toString();
}

void Backend::save() {
    QJsonArray remotes;
    QJsonObject seen = m_seen;
    if (m_sync && m_sync->isSignedIn()) {
        // Keep pre-sync window.json hosts intact while synced.
        for (const QString &key : std::as_const(m_localConfigHosts))
            remotes.append(key);
        for (Host *host : std::as_const(m_hosts)) {
            if (host->isLocal())
                continue;
            if (host->connected() || !host->seen().isEmpty())
                seen.insert(host->key(), host->seen().toJsonArray());
        }
    } else {
        seen = QJsonObject();
        for (Host *host : std::as_const(m_hosts)) {
            if (host->isLocal())
                continue;
            remotes.append(host->key());
            // What's known of its agents: what it said last, or what was
            // remembered when it hasn't said this time.
            if (host->connected() || !host->seen().isEmpty())
                seen.insert(host->key(), host->seen().toJsonArray());
            else if (m_seen.contains(host->key()))
                seen.insert(host->key(), m_seen.value(host->key()));
        }
    }
    QJsonObject state{{"fontSize", m_fontSize}, {"lastAgent", m_lastAgent}, {"lastHost", m_lastHost},
                      {"hosts", remotes}, {"seen", seen}, {"supervisorOpen", m_supervisorOpen},
                      {"askBeforeAgentMessages", m_askBeforeAgentMessages},
                      {"supervisorWidth", m_supervisorWidth},
                      {"deviceId", m_deviceId}};
    if (!m_tabOrder.isEmpty())
        state.insert("tabOrder", QJsonArray::fromStringList(m_tabOrder));
    if (Session *shown = m_sessions.value(m_current); shown && shown->host())
        state.insert("current", QJsonObject{{"host", shown->host()->key()}, {"id", shown->id()}});
    QDir().mkpath(QFileInfo(m_stateFile).path());
    QSaveFile file(m_stateFile);
    file.setDirectWriteFallback(false);
    if (file.open(QIODevice::WriteOnly)) {
        file.write(QJsonDocument(state).toJson());
        file.commit();
    }
}

QVariantList Backend::markdownBlocks(const QString &text, const QString &accentColor,
                                     const QString &codeBg, const QString &codeFg,
                                     const QString &monoFamily) const {
    return Markdown::parseBlocks(text, Markdown::Style{accentColor, codeBg, codeFg, monoFamily});
}

QString Backend::markdownInline(const QString &text, const QString &accentColor,
                                const QString &codeBg, const QString &codeFg,
                                const QString &monoFamily) const {
    return Markdown::inlineToHtml(text, Markdown::Style{accentColor, codeBg, codeFg, monoFamily});
}

void Backend::copyToClipboard(const QString &text) const {
    if (QClipboard *cb = QGuiApplication::clipboard())
        cb->setText(text);
}

bool Backend::openLink(const QString &url) const {
    if (!Markdown::isSafeUrl(url))
        return false;
    return QDesktopServices::openUrl(QUrl(url.trimmed()));
}

void Backend::handleNotification(Host *source, const QCborMap &message) {
    const QString id = message.value(QStringLiteral("id")).toString();
    const QString title = message.value(QStringLiteral("title")).toString();
    const QString body = message.value(QStringLiteral("body")).toString();
    const QString target = message.value(QStringLiteral("target")).toString();
    const QString from = message.value(QStringLiteral("from")).toString();
    const QString fromId = message.value(QStringLiteral("from_id")).toString();
    QString computer = message.value(QStringLiteral("computer")).toString();
    if (computer.isEmpty() && source)
        computer = source->name();
    notifyUser(title, body, target, from, fromId, computer, id);
}

QJsonObject Backend::notifyUser(const QString &title, const QString &body, const QString &target,
                                const QString &agentName, const QString &agentId,
                                const QString &computer, const QString &id) {
    const QString cleanBody = body.simplified();
    if (cleanBody.isEmpty())
        return QJsonObject{{QStringLiteral("ok"), false}, {QStringLiteral("error"), QStringLiteral("Notification message is empty.")}};
    if (cleanBody.size() > 500)
        return QJsonObject{{QStringLiteral("ok"), false}, {QStringLiteral("error"), QStringLiteral("Notification message is too long (max 500 characters).")}};

    QString resolvedTarget = target.trimmed().toLower();
    if (resolvedTarget.isEmpty())
        resolvedTarget = QStringLiteral("all");
    if (resolvedTarget != QLatin1String("all") && resolvedTarget != QLatin1String("desktop")
        && resolvedTarget != QLatin1String("phone")) {
        return QJsonObject{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("Target must be 'all', 'desktop', or 'phone'.")}};
    }

    QString resolvedTitle = title.simplified();
    if (resolvedTitle.isEmpty()) {
        if (!agentName.trimmed().isEmpty() && !computer.trimmed().isEmpty())
            resolvedTitle = QStringLiteral("%1 on %2").arg(agentName.trimmed(), computer.trimmed());
        else if (!agentName.trimmed().isEmpty())
            resolvedTitle = agentName.trimmed();
        else
            resolvedTitle = QStringLiteral("Crew Supervisor");
    }
    if (resolvedTitle.size() > 120)
        resolvedTitle = resolvedTitle.left(117) + QStringLiteral("...");

    const QString resolvedId = id.trimmed().isEmpty()
        ? QUuid::createUuid().toString(QUuid::WithoutBraces)
        : id.trimmed();
    if (m_seenNotificationIds.contains(resolvedId)) {
        return QJsonObject{{QStringLiteral("ok"), true},
                           {QStringLiteral("id"), resolvedId},
                           {QStringLiteral("target"), resolvedTarget},
                           {QStringLiteral("deduplicated"), true}};
    }
    m_seenNotificationIds.append(resolvedId);
    while (m_seenNotificationIds.size() > 200)
        m_seenNotificationIds.removeFirst();

    const bool wantDesktop = (resolvedTarget == QLatin1String("all") || resolvedTarget == QLatin1String("desktop"));
    const bool wantPhone = (resolvedTarget == QLatin1String("all") || resolvedTarget == QLatin1String("phone"));

    bool desktopSent = false;
    if (wantDesktop) {
        if (m_notificationHandler) {
            m_notificationHandler(resolvedId, resolvedTitle, cleanBody, resolvedTarget, agentName, agentId, computer);
            desktopSent = true;
        } else if (QGuiApplication::platformName() != QLatin1String("offscreen")) {
            auto activate = [self = QPointer<Backend>(this), agentId]() {
                if (!self || agentId.isEmpty())
                    return;
                for (int i = 0; i < self->m_sessions.size(); ++i) {
                    if (self->m_sessions[i] && self->m_sessions[i]->id() == agentId) {
                        self->setCurrent(i);
                        return;
                    }
                }
            };
            if (MacBridge::showNotification(resolvedId, resolvedTitle, cleanBody, std::move(activate))) {
                desktopSent = true;
            } else {
                const QString notifySend = QStandardPaths::findExecutable(QStringLiteral("notify-send"));
                if (!notifySend.isEmpty()) {
                    desktopSent = QProcess::startDetached(
                        notifySend, {QStringLiteral("-a"), QStringLiteral("Crew"),
                                     QStringLiteral("-i"), QStringLiteral("crew"),
                                     resolvedTitle, cleanBody});
                }
            }
        }
    }

    bool phoneQueued = false;
    if (wantPhone && m_sync && m_sync->isSignedIn()) {
        QJsonObject payload{{QStringLiteral("id"), resolvedId},
                            {QStringLiteral("title"), resolvedTitle},
                            {QStringLiteral("body"), cleanBody},
                            {QStringLiteral("target"), resolvedTarget}};
        if (!agentName.trimmed().isEmpty())
            payload.insert(QStringLiteral("agent"), agentName.trimmed());
        if (!agentId.trimmed().isEmpty())
            payload.insert(QStringLiteral("agent_id"), agentId.trimmed());
        if (!computer.trimmed().isEmpty())
            payload.insert(QStringLiteral("computer"), computer.trimmed());
        m_sync->sendPushNotification(payload);
        phoneQueued = true;
    }

    emit notificationDispatched(resolvedId, resolvedTitle, cleanBody, resolvedTarget, agentName, computer);
    return QJsonObject{{QStringLiteral("ok"), true},
                       {QStringLiteral("id"), resolvedId},
                       {QStringLiteral("target"), resolvedTarget},
                       {QStringLiteral("desktop"), desktopSent},
                       {QStringLiteral("phone"), phoneQueued}};
}
