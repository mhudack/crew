#include "host.h"

#include "session.h"
#include "sshkey.h"
#include "wire.h"

#include <QCborArray>
#include <QDateTime>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QRegularExpression>
#include <QLocalSocket>
#include <QProcess>
#include <QUuid>

#include <memory>

namespace {

// Tries again after half a second, then less often, up to every 10 seconds
// so flaky mobile/tethered links recover quickly without waiting half a minute.
constexpr int retryLongest = 10 * 1000;
constexpr int stalledConnectAgeMs = 2000;

} // namespace

Host::Host(const QString &key, const QStringList &command, const QStringList &installCommand, QObject *parent)
    : QObject(parent), m_key(key), m_local(key == QLatin1String("local")), m_command(command),
      m_installCommand(installCommand) {
    m_retry.setSingleShot(true);
    connect(&m_retry, &QTimer::timeout, this, &Host::connectTo);

    m_connectTimer.setSingleShot(true);
    connect(&m_connectTimer, &QTimer::timeout, this, [this] {
        if ((m_process || m_socket) && !connected())
            lost(tr("Timed out connecting to %1.").arg(name()));
    });

    connect(&m_heartbeatTimer, &QTimer::timeout, this, [this] {
        if (!connected() || !m_supportsPing || isLocal() || m_pongTimer.isActive())
            return;
        if (qAbs(QDateTime::currentMSecsSinceEpoch() - m_lastActivityMs) >= m_heartbeatIntervalMs)
            sendPing();
    });

    m_pongTimer.setSingleShot(true);
    connect(&m_pongTimer, &QTimer::timeout, this, [this] {
        if (connected())
            lost(tr("Connection to %1 timed out.").arg(name()));
    });
}

Host *Host::overSocket(const QString &key, const QString &socketPath, QObject *parent) {
    auto *host = new Host(key, {}, {}, parent);
    host->m_socketPath = socketPath;
    return host;
}

Host::~Host() {
    if (m_installer) {
        m_installer->disconnect(this);
        m_installer->kill();
        m_installer->waitForFinished(500);
    }
    // The relay goes once its stdin closes; ssh with it.
    if (m_process) {
        m_process->disconnect(this);
        m_process->closeWriteChannel();
        if (!m_process->waitForFinished(500))
            m_process->kill();
        m_process->waitForFinished(500);
    }
}

void Host::start() { connectTo(); }

void Host::setConnectTimeoutMs(int ms) {
    m_connectTimeoutMs = ms;
    if (m_connectTimer.isActive()) {
        if (ms > 0)
            m_connectTimer.start(ms);
        else
            m_connectTimer.stop();
    }
}

void Host::setHeartbeatMs(int intervalMs, int timeoutMs) {
    m_heartbeatIntervalMs = intervalMs;
    m_pongTimeoutMs = timeoutMs;
    if (connected() && m_supportsPing && !isLocal() && intervalMs > 0 && timeoutMs > 0) {
        m_heartbeatTimer.start(intervalMs);
    } else {
        m_heartbeatTimer.stop();
        m_pongTimer.stop();
    }
}

void Host::retry() {
    if (m_installer)
        return;
    m_dismissed = false;
    m_retryDelay = 500;
    m_incompatible = false;
    m_authFailed = false;
    m_missing = false;
    m_retry.stop();
    // Tear down any stuck or wedged transport so "Try again" always forces a
    // clean reconnect instead of silently no-oping behind a hung ssh process.
    if (m_process || m_socket)
        teardownTransport();
    setStatus(QStringLiteral("connecting"), {});
    connectTo();
}

void Host::nudge(bool networkChanged) {
    if (m_installer || m_incompatible || m_authFailed || installable())
        return;
    if (!m_process && !m_socket && !connected()) {
        m_retry.stop();
        m_retryDelay = 500;
        connectTo();
        return;
    }
    if ((m_process || m_socket) && !connected()) {
        if (networkChanged && m_connectStartedMs > 0
            && QDateTime::currentMSecsSinceEpoch() - m_connectStartedMs >= stalledConnectAgeMs) {
            retry();
        }
        return;
    }
    if (connected() && m_supportsPing && !isLocal() && !m_pongTimer.isActive())
        sendPing();
}

void Host::sendPing() {
    if (!m_channel || !connected() || !m_supportsPing)
        return;
    m_channel->send(QCborMap{{QStringLiteral("t"), QStringLiteral("ping")}});
    if (m_pongTimeoutMs > 0)
        m_pongTimer.start(m_pongTimeoutMs);
}

void Host::dismiss() {
    if (m_dismissed)
        return;
    m_dismissed = true;
    emit stateChanged();
}

bool Host::installable() const {
    return (m_missing || m_incompatible) && !m_installCommand.isEmpty() && !m_installer;
}

void Host::install() {
    if (m_installer || m_installCommand.isEmpty())
        return;
    m_dismissed = false;
    QFile bundle(":/crewd-bundle.tar.gz");
    if (!bundle.open(QIODevice::ReadOnly))
        return;
    m_retry.stop();
    if (m_process || m_socket)
        lost(m_error);
    m_retry.stop();

    // The bundle unpacks in a folder of its own there, and its installer
    // runs from it. The command is the same whatever the login shell is.
    const QString remote = QStringLiteral("sh -c 'd=$(mktemp -d \"${TMPDIR:-/tmp}/crewd.XXXXXX\") && cd \"$d\" "
                                          "&& tar xzf - && exec sh crewd/install.sh%1'")
                               .arg(m_incompatible ? QStringLiteral(" replace") : QString());

    m_installOutput.clear();
    m_installErrors.clear();
    m_progress = tr("Sending crewd to %1…").arg(name());
    m_installer = new QProcess(this);
    connect(m_installer, &QProcess::readyReadStandardOutput, this, [this] {
        m_installOutput += QString::fromUtf8(m_installer->readAllStandardOutput());
        // Its latest step, as the window words it.
        const QStringList lines = m_installOutput.split('\n', Qt::SkipEmptyParts);
        for (const QString &line : lines) {
            if (line == "crew: building")
                m_progress = tr("Building crewd on %1…").arg(name());
            else if (line == "crew: installing")
                m_progress = tr("Installing crewd on %1…").arg(name());
        }
        emit stateChanged();
    });
    connect(m_installer, &QProcess::readyReadStandardError, this, [this] {
        m_installErrors += QString::fromUtf8(m_installer->readAllStandardError());
        if (m_installErrors.size() > 8192)
            m_installErrors = m_installErrors.right(8192);
    });
    connect(m_installer, &QProcess::finished, this, [this](int exitCode, QProcess::ExitStatus status) {
        installFinished(status == QProcess::NormalExit ? exitCode : -1);
    });
    connect(m_installer, &QProcess::errorOccurred, this, [this](QProcess::ProcessError error) {
        if (error == QProcess::FailedToStart)
            installFinished(-1);
    });
    setStatus(QStringLiteral("installing"), {});
    m_installer->start(m_installCommand.value(0), m_installCommand.mid(1) << remote);
    m_installer->write(bundle.readAll());
    m_installer->closeWriteChannel();
}

void Host::installFinished(int exitCode) {
    if (!m_installer)
        return;
    m_installer->disconnect(this);
    m_installer->deleteLater();
    m_installer = nullptr;
    m_progress.clear();
    m_installWhenMissing = false;
    if (exitCode == 0 && m_installOutput.contains("crew: done")) {
        m_missing = false;
        m_incompatible = false;
        setStatus(QStringLiteral("connecting"));
        retry();
        return;
    }
    QString reason;
    static const QRegularExpression noCompiler("^crew: no-compiler (.*)$", QRegularExpression::MultilineOption);
    if (const QRegularExpressionMatch match = noCompiler.match(m_installOutput); match.hasMatch()) {
        reason = tr("Crew has no ready-made crewd for %1 (%2), and there's no C++ compiler there to build one. "
                    "Install one there, then install crewd again.")
                     .arg(name(), match.captured(1).trimmed());
    } else {
        const QStringList said = m_installErrors.split('\n', Qt::SkipEmptyParts);
        reason = tr("Couldn't install crewd on %1. %2").arg(name(), said.isEmpty() ? QString() : said.last().trimmed());
    }
    setStatus(QStringLiteral("offline"), reason.trimmed());
}

QString Host::name() const {
    if (!m_displayName.isEmpty())
        return m_displayName;
    if (!isLocal())
        return !m_address.isEmpty() ? m_address : m_key;
    return m_hostName.isEmpty() ? tr("This computer") : m_hostName;
}

void Host::setDisplayName(const QString &name) {
    const QString trimmed = name.trimmed();
    if (trimmed == m_displayName)
        return;
    m_displayName = trimmed;
    emit nameChanged();
}

void Host::setAddress(const QString &address) {
    if (address == m_address)
        return;
    m_address = address;
    emit addressChanged();
    if (m_displayName.isEmpty())
        emit nameChanged();
}

void Host::setDirectoryId(const QString &id) {
    if (id == m_directoryId)
        return;
    m_directoryId = id;
    emit directoryIdChanged();
}

QStringList Host::recentDirectories() const {
    QStringList shown;
    for (const QString &path : m_recent)
        shown << displayPath(path);
    return shown;
}

Session *Host::session(const QString &id) const {
    for (Session *session : m_sessions)
        if (session->id() == id)
            return session;
    return nullptr;
}

QString Host::displayPath(const QString &path) const {
    const QString home = m_home.isEmpty() && isLocal() ? QDir::homePath() : m_home;
    if (home.isEmpty())
        return path;
    if (path == home)
        return QStringLiteral("~");
    if (path.startsWith(home + '/'))
        return '~' + path.mid(home.size());
    return path;
}

void Host::setStatus(const QString &status, const QString &error) {
    if (status == m_status && error == m_error)
        return;
    const bool was = connected();
    m_status = status;
    m_error = error;
    if (connected())
        m_dismissed = false;
    emit stateChanged();
    if (was != connected())
        for (Session *session : std::as_const(m_sessions))
            session->setReachable(connected());
}

void Host::connectTo() {
    if (m_process || m_socket)
        return;
    m_connectStartedMs = QDateTime::currentMSecsSinceEpoch();
    setStatus(QStringLiteral("connecting"), m_error);
    m_stderr.clear();
    if (m_connectTimeoutMs > 0)
        m_connectTimer.start(m_connectTimeoutMs);
    if (!m_socketPath.isEmpty()) {
        m_socket = new QLocalSocket(this);
        connect(m_socket, &QLocalSocket::connected, this, [this] { attachDevice(m_socket); });
        connect(m_socket, &QLocalSocket::disconnected, this, [this] { lost({}); });
        connect(m_socket, &QLocalSocket::errorOccurred, this, [this] {
            if (m_socket && m_socket->state() != QLocalSocket::ConnectedState)
                lost(m_socket->errorString());
        });
        m_socket->connectToServer(m_socketPath);
        return;
    }
    m_process = new QProcess(this);
    m_process->setReadChannel(QProcess::StandardOutput);
    connect(m_process, &QProcess::readyReadStandardError, this, [this] {
        m_stderr += QString::fromLocal8Bit(m_process->readAllStandardError());
        if (m_stderr.size() > 4096)
            m_stderr = m_stderr.right(4096);
    });
    connect(m_process, &QProcess::started, this, [this] { attachDevice(m_process); });
    connect(m_process, &QProcess::errorOccurred, this, [this](QProcess::ProcessError error) {
        if (error == QProcess::FailedToStart)
            lost(tr("Couldn't run %1.").arg(m_command.value(0)));
    });
    connect(m_process, &QProcess::finished, this, [this] { lost({}); });
    m_process->start(m_command.value(0), m_command.mid(1));
}

void Host::teardownTransport() {
    m_connectTimer.stop();
    m_heartbeatTimer.stop();
    m_pongTimer.stop();
    m_connectStartedMs = 0;
    m_supportsPing = false;

    if (m_channel) {
        m_channel->disconnect(this);
        m_channel->deleteLater();
        m_channel = nullptr;
    }
    if (m_process) {
        QProcess *old = std::exchange(m_process, nullptr);
        old->disconnect(this);
        if (old->state() != QProcess::NotRunning) {
            connect(old, &QProcess::finished, old, &QObject::deleteLater);
            QTimer::singleShot(5000, old, &QObject::deleteLater);
            old->kill();
        } else {
            old->deleteLater();
        }
    }
    if (m_socket) {
        m_socket->disconnect(this);
        m_socket->abort();
        m_socket->deleteLater();
        m_socket = nullptr;
    }
    const auto requests = std::exchange(m_requests, {});
    for (const auto &reply : requests)
        reply({{"lost", true}});
    if (m_fleetWatchActive) {
        m_fleetWatchActive = false;
        if (m_fleetWatchHandler)
            m_fleetWatchHandler(false);
    }
    if (!m_messages.isEmpty()) {
        m_messages = {};
        emit messagesChanged();
    }
}

void Host::attachDevice(QIODevice *device) {
    m_channel = new Channel(device, this);
    connect(m_channel, &Channel::received, this, &Host::received);
    connect(m_channel, &Channel::garbled, this, [this] {
        lost(isLocal() ? tr("crewd answered with something Crew can't read.")
                       : tr("Something on %1 answered in crewd's place. Is the shell printing a greeting?").arg(m_key));
    });
    QCborMap hello{{"t", "hello"}, {"v", wire::protocolVersion}};
    if (m_configHandler)
        hello.insert(QStringLiteral("config"), true);
    if (m_fleetHandler || m_fleetWatchHandler)
        hello.insert(QStringLiteral("fleet"), true);
    if (m_handlesMessages)
        hello.insert(QStringLiteral("messages"), true);
    if (m_handlesActions)
        hello.insert(QStringLiteral("actions"), true);
    hello.insert(QStringLiteral("stream"), true);
    m_channel->send(hello);
}

void Host::lost(const QString &why) {
    if (!m_process && !m_socket)
        return;
    QString reason = why;
    if (reason.isEmpty()) {
        // What ssh or the shell said, as the last thing it said.
        QStringList said = m_stderr.split('\n', Qt::SkipEmptyParts);
        while (!said.isEmpty() && said.last().trimmed().isEmpty())
            said.removeLast();
        const QString last = said.isEmpty() ? QString() : said.last().trimmed();
        if (!m_local && SshKey::isAuthError(m_stderr)) {
            m_authFailed = true;
            m_missing = false;
            reason = tr("%1 didn't accept this computer's SSH key.").arg(name());
        } else if (last.contains("crewd") && (last.contains("not found") || last.contains("No such file"))) {
            m_authFailed = false;
            reason = tr("crewd isn't installed on %1.").arg(name());
            m_missing = true;
        } else if (!last.isEmpty()) {
            m_authFailed = false;
            reason = last;
        } else {
            m_authFailed = false;
            reason = isLocal() ? tr("crewd stopped.") : tr("The connection dropped.");
        }
    } else {
        m_authFailed = false;
    }
    if (m_incompatible)
        reason = m_error;

    teardownTransport();
    setStatus(QStringLiteral("offline"), reason);

    // A computer just added gets crewd without asking; otherwise the window
    // offers to install it, and doesn't keep trying meanwhile.
    if (m_missing && m_installWhenMissing && !m_installCommand.isEmpty()) {
        install();
        return;
    }
    if (!m_incompatible && !installable() && !m_authFailed) {
        m_retry.start(m_retryDelay);
        m_retryDelay = qMin(retryLongest, m_retryDelay * 2);
    }
}

void Host::send(const QCborMap &message) {
    if (m_channel && connected())
        m_channel->send(message);
}

void Host::answer(const QString &id, const QString &requestId, const QString &choice, std::function<void(bool)> done) {
    request({{"t", "answer"}, {"id", id}, {"request", requestId}, {"choice", choice}},
            [done](const QCborMap &reply) { done(reply.value("ok").toBool()); });
}

void Host::peek(const QString &id, int lines, std::function<void(const QStringList &)> done) {
    request({{"t", "peek"}, {"id", id}, {"lines", qBound(1, lines, 200)}}, [done](const QCborMap &reply) {
        QStringList out;
        for (const QCborValue &value : reply.value("lines").toArray())
            out << value.toString();
        done(out);
    });
}

namespace {

QString sanitizeMediaExt(const QString &ext) {
    QString safeExt = ext.trimmed().toLower();
    if (safeExt == QLatin1String("jpeg"))
        safeExt = QStringLiteral("jpg");
    if (safeExt == QLatin1String("png") || safeExt == QLatin1String("jpg")
        || safeExt == QLatin1String("webp") || safeExt == QLatin1String("gif")
        || safeExt == QLatin1String("mp4") || safeExt == QLatin1String("mov")
        || safeExt == QLatin1String("webm") || safeExt == QLatin1String("m4v")
        || safeExt == QLatin1String("mkv")) {
        return safeExt;
    }
    return QStringLiteral("png");
}

bool isVideoExt(const QString &ext) {
    const QString e = ext.trimmed().toLower();
    return e == QLatin1String("mp4") || e == QLatin1String("mov")
        || e == QLatin1String("webm") || e == QLatin1String("m4v")
        || e == QLatin1String("mkv");
}

} // namespace

void Host::pasteImage(const QString &sessionId, const QByteArray &data, const QString &ext) {
    constexpr qsizetype kImageLimit = 32 * 1024 * 1024;
    if (data.isEmpty() || data.size() > kImageLimit || !connected())
        return;
    const QString safeExt = sanitizeMediaExt(ext);

    // Local computer: write straight to temp dir and bracketed-paste the path,
    // so screenshot paste works immediately even with an older running crewd.
    if (m_local) {
        const QString tmpDir = QDir::tempPath();
        const QDateTime cutoff = QDateTime::currentDateTimeUtc().addDays(-1);
        for (const QFileInfo &info : QDir(tmpDir).entryInfoList({QStringLiteral("crew-paste-*")}, QDir::Files)) {
            if (info.lastModified().toUTC() < cutoff)
                QFile::remove(info.absoluteFilePath());
        }
        const QString name = QStringLiteral("crew-paste-%1.%2")
            .arg(QUuid::createUuid().toString(QUuid::WithoutBraces), safeExt);
        const QString path = QDir(tmpDir).filePath(name);
        QFile file(path);
        if (!file.open(QIODevice::WriteOnly | QIODevice::NewOnly))
            return;
        file.setPermissions(QFileDevice::ReadOwner | QFileDevice::WriteOwner);
        if (file.write(data) != data.size()) {
            file.close();
            QFile::remove(path);
            return;
        }
        file.close();
        if (Session *s = session(sessionId); s && s->running())
            s->paste(path);
        return;
    }

    // Remote computer with crewd pasteImage support: send over the existing CBOR pipe.
    if (m_supportsPasteImage) {
        request({{"t", "pasteImage"}, {"id", sessionId}, {"data", data}, {"ext", safeExt}},
                [](const QCborMap &) {});
        return;
    }

    // Fallback for remote computers running an older crewd: upload via ssh.
    if (m_installCommand.isEmpty())
        return;
    auto *proc = new QProcess(this);
    auto *timer = new QTimer(proc);
    timer->setSingleShot(true);
    timer->setInterval(30000);
    connect(timer, &QTimer::timeout, proc, [proc] {
        if (proc->state() != QProcess::NotRunning)
            proc->kill();
    });
    const QString script = QStringLiteral(
        "sh -c 'd=\"${TMPDIR:-/tmp}\"; d=\"${d%/}\"; "
        "f=$(mktemp \"$d/crew-paste-XXXXXX\") || exit 1; "
        "dst=\"$f.%1\"; mv \"$f\" \"$dst\" && chmod 600 \"$dst\" && cat > \"$dst\" && printf \"%s\" \"$dst\"'")
        .arg(safeExt);
    QStringList args = m_installCommand.mid(1);
    args << script;
    connect(proc, &QProcess::started, proc, [proc, data] {
        proc->write(data);
        proc->closeWriteChannel();
    });
    connect(proc, &QProcess::finished, this, [this, proc, sessionId](int code, QProcess::ExitStatus status) {
        const QString remotePath = QString::fromUtf8(proc->readAllStandardOutput()).trimmed();
        proc->deleteLater();
        if (status == QProcess::NormalExit && code == 0 && !remotePath.isEmpty()) {
            if (Session *s = session(sessionId); s && s->running())
                s->paste(remotePath);
        }
    });
    connect(proc, &QProcess::errorOccurred, this, [proc](QProcess::ProcessError) {
        if (proc->state() == QProcess::NotRunning)
            proc->deleteLater();
    });
    timer->start();
    proc->start(m_installCommand.first(), args);
}

void Host::pasteMediaFile(const QString &sessionId, const QString &filePath) {
    constexpr qint64 kMediaLimit = 256LL * 1024 * 1024;
    constexpr qint64 kChunkBytes = 512 * 1024;
    if (!connected() || filePath.isEmpty())
        return;
    const QFileInfo info(filePath);
    if (!info.isFile() || info.size() <= 0 || info.size() > kMediaLimit)
        return;
    const QString safeExt = sanitizeMediaExt(info.suffix());

    if (m_local) {
        if (Session *s = session(sessionId); s && s->running())
            s->paste(info.absoluteFilePath());
        return;
    }

    // Remote computer with crewd chunked uploadMedia support: stream 512 KiB
    // chunks sequentially over the existing CBOR pipe so large videos never
    // spike RAM or exceed crewd's frame limit.
    if (m_supportsUploadMedia) {
        auto file = std::make_shared<QFile>(info.absoluteFilePath());
        if (!file->open(QIODevice::ReadOnly))
            return;
        request({{"t", "uploadStart"}, {"id", sessionId}, {"ext", safeExt}},
                [this, file, kChunkBytes](const QCborMap &reply) {
                    const QString uploadId = reply.value("uploadId").toString();
                    if (uploadId.isEmpty() || !reply.value("error").toString().isEmpty()) {
                        file->close();
                        return;
                    }
                    auto sendNext = std::make_shared<std::function<void()>>();
                    *sendNext = [this, file, uploadId, kChunkBytes, sendNext]() {
                        if (!connected()) {
                            file->close();
                            return;
                        }
                        const QByteArray chunk = file->read(kChunkBytes);
                        if (chunk.isEmpty()) {
                            file->close();
                            request({{"t", "uploadFinish"}, {"uploadId", uploadId}},
                                    [](const QCborMap &) {});
                            return;
                        }
                        request({{"t", "uploadChunk"}, {"uploadId", uploadId}, {"data", chunk}},
                                [this, file, uploadId, sendNext](const QCborMap &chunkReply) {
                                    if (chunkReply.value("lost").toBool()
                                        || !chunkReply.value("error").toString().isEmpty()) {
                                        file->close();
                                        if (connected())
                                            send({{"t", "uploadCancel"}, {"uploadId", uploadId}});
                                        return;
                                    }
                                    (*sendNext)();
                                });
                    };
                    (*sendNext)();
                });
        return;
    }

    // Older remote crewd without uploadMedia: small images still use pasteImage.
    if (!isVideoExt(safeExt) && info.size() <= 32 * 1024 * 1024 && m_supportsPasteImage) {
        QFile file(info.absoluteFilePath());
        if (file.open(QIODevice::ReadOnly)) {
            const QByteArray bytes = file.readAll();
            if (!bytes.isEmpty())
                pasteImage(sessionId, bytes, safeExt);
        }
        return;
    }

    // Fallback for remote computers running an older crewd: stream via ssh.
    if (m_installCommand.isEmpty())
        return;
    auto file = std::make_shared<QFile>(info.absoluteFilePath());
    if (!file->open(QIODevice::ReadOnly))
        return;
    auto *proc = new QProcess(this);
    auto *timer = new QTimer(proc);
    timer->setSingleShot(true);
    timer->setInterval(120000);
    connect(timer, &QTimer::timeout, proc, [proc] {
        if (proc->state() != QProcess::NotRunning)
            proc->kill();
    });
    const QString script = QStringLiteral(
        "sh -c 'd=\"${TMPDIR:-/tmp}\"; d=\"${d%/}\"; "
        "f=$(mktemp \"$d/crew-paste-XXXXXX\") || exit 1; "
        "dst=\"$f.%1\"; mv \"$f\" \"$dst\" && chmod 600 \"$dst\" && cat > \"$dst\" && printf \"%s\" \"$dst\"'")
        .arg(safeExt);
    QStringList args = m_installCommand.mid(1);
    args << script;
    auto pump = [proc, file, kChunkBytes]() {
        if (!file->isOpen())
            return;
        while (proc->bytesToWrite() < kChunkBytes * 2) {
            const QByteArray chunk = file->read(kChunkBytes);
            if (chunk.isEmpty()) {
                file->close();
                proc->closeWriteChannel();
                return;
            }
            if (proc->write(chunk) < 0) {
                file->close();
                return;
            }
        }
    };
    connect(proc, &QProcess::started, proc, pump);
    connect(proc, &QProcess::bytesWritten, proc, [pump](qint64) { pump(); });
    connect(proc, &QProcess::finished, this, [this, proc, file, sessionId](int code, QProcess::ExitStatus status) {
        file->close();
        const QString remotePath = QString::fromUtf8(proc->readAllStandardOutput()).trimmed();
        proc->deleteLater();
        if (status == QProcess::NormalExit && code == 0 && !remotePath.isEmpty()) {
            if (Session *s = session(sessionId); s && s->running())
                s->paste(remotePath);
        }
    });
    connect(proc, &QProcess::errorOccurred, this, [proc, file](QProcess::ProcessError) {
        file->close();
        if (proc->state() == QProcess::NotRunning)
            proc->deleteLater();
    });
    timer->start();
    proc->start(m_installCommand.first(), args);
}

void Host::request(QCborMap message, const std::function<void(const QCborMap &)> &reply) {
    if (!m_channel || !connected()) {
        reply({{"lost", true}});
        return;
    }
    const qint64 id = m_nextRequest++;
    message.insert(QStringLiteral("r"), id);
    m_requests.insert(id, reply);
    m_channel->send(message);
}

void Host::applyList(const QCborArray &list) {
    QList<Session *> sessions;
    QHash<QString, QCborMap> metas;
    for (const QCborValue &value : list) {
        const QCborMap meta = value.toMap();
        const QString id = meta.value("id").toString();
        if (id.isEmpty())
            continue;
        Session *session = this->session(id);
        if (!session) {
            session = new Session(this, id, this);
            connect(session, &Session::stateChanged, this, [this, session] { emit sessionChanged(session); });
            connect(session, &Session::blocked, this, [this, session] { emit sessionBlocked(session); });
        }
        session->apply(meta);
        sessions << session;
        metas.insert(id, meta);
    }
    QList<Session *> gone;
    for (Session *session : std::as_const(m_sessions))
        if (!sessions.contains(session))
            gone << session;
    m_sessions = sessions;
    m_meta = metas;
    emit sessionsChanged();
    // Gone once the window has let go of them.
    for (Session *session : gone)
        session->deleteLater();
}

QCborArray Host::seen() const {
    QCborArray list;
    for (Session *session : m_sessions)
        if (m_meta.contains(session->id())) {
            // Offline restoration never carries live requests or hook text.
            auto meta = m_meta.value(session->id());
            meta.remove(QStringLiteral("observation"));
            meta.remove(QStringLiteral("msg"));
            list.append(meta);
        }
    return list;
}

void Host::seed(const QCborArray &list) {
    if (connected() || !m_sessions.isEmpty())
        return;
    applyList(list);
}

void Host::received(const QCborMap &message) {
    m_lastActivityMs = QDateTime::currentMSecsSinceEpoch();
    if (m_pongTimer.isActive())
        m_pongTimer.stop();

    const QString type = message.value("t").toString();
    if (type == "pong")
        return;
    if (type == "welcome") {
        m_connectTimer.stop();
        m_hostName = message.value("host").toString();
        m_home = message.value("home").toString();
        m_supportsMessages = message.value("messages").toBool();
        m_supportsActions = message.value("actions").toBool();
        m_supportsStream = message.value("stream").toBool();
        m_supportsSupervisor = message.value("supervisor").toBool();
        m_supportsPeek = message.value("peek").toBool();
        m_supportsPasteImage = message.value("pasteImage").toBool();
        m_supportsUploadMedia = message.value("uploadMedia").toBool();
        m_supportsPing = message.value("ping").toBool();
        const QString crewdId = message.value("id").toString();
        m_retryDelay = 500;
        m_missing = false;
        m_authFailed = false;
        if (crewdId != m_crewdId) {
            m_crewdId = crewdId;
            emit crewdIdChanged();
        }
        emit nameChanged();
        setStatus(QStringLiteral("connected"));
        if (m_supportsPing && !isLocal() && m_heartbeatIntervalMs > 0 && m_pongTimeoutMs > 0)
            m_heartbeatTimer.start(m_heartbeatIntervalMs);
        for (Session *session : std::as_const(m_sessions))
            session->reattach();
    } else if (type == "incompatible") {
        m_incompatible = true;
        m_error = tr("crewd there is a different version from this window's. Updating it stops the agents running "
                     "there.");
        lost(m_error);
    } else if (type == "sessions") {
        QStringList recent;
        for (const QCborValue &value : message.value("recent").toArray())
            recent << value.toString();
        if (recent != m_recent) {
            m_recent = recent;
            emit recentDirectoriesChanged();
        }
        applyList(message.value("list").toArray());
    } else if (type == "meta") {
        const QString id = message.value("id").toString();
        if (Session *session = this->session(id)) {
            QCborMap &meta = m_meta[id];
            for (auto it = message.begin(); it != message.end(); ++it)
                if (it.key().toString() != QLatin1String("t"))
                    meta.insert(it.key(), it.value());
            session->apply(message);
            emit sessionMetaUpdated(session);
        }
    } else if (type == "snapshot") {
        if (Session *session = this->session(message.value("id").toString()))
            session->applySnapshot(message);
    } else if (type == "update") {
        if (Session *session = this->session(message.value("id").toString()))
            session->applyUpdate(message);
    } else if (type == "bell") {
        if (Session *session = this->session(message.value("id").toString()))
            session->ring();
    } else if (type == "reply") {
        if (const auto reply = m_requests.take(message.value("r").toInteger()))
            reply(message);
    } else if (type == "config_req" && m_configHandler) {
        QCborMap res = m_configHandler(message);
        res.insert(QStringLiteral("t"), QStringLiteral("config_res"));
        res.insert(QStringLiteral("r"), message.value("r"));
        send(res);
    } else if (type == "agent_send_req") {
        emit agentSendRequest(message);
    } else if (type == "fleet_action_req") {
        emit fleetActionRequest(message);
    } else if (type == "notify") {
        emit notificationReceived(message);
    } else if (type == "stream") {
        QStringList seen;
        for (const QCborValue &key : message.value("seen").toArray())
            seen << key.toString();
        emit streamReceived(message.value("list").toArray(), message.value("reset").toBool(), seen);
    } else if (type == "supervisor_status") {
        const QString st = message.value("state").toString();
        const QString err = message.value("error").toString();
        if (st != m_supervisorState || err != m_supervisorError) {
            m_supervisorState = st;
            m_supervisorError = err;
            emit supervisorStatusChanged();
        }
    } else if (type == "messages") {
        m_messages = message.value("list").toArray();
        emit messagesChanged();
    } else if (type == "fleet_req" && m_fleetHandler) {
        QCborMap res = m_fleetHandler();
        res.insert(QStringLiteral("t"), QStringLiteral("fleet_res"));
        res.insert(QStringLiteral("r"), message.value("r"));
        res.insert(QStringLiteral("ok"), true);
        send(res);
    } else if (type == "fleet_watch") {
        m_fleetWatchActive = message.value("active").toBool();
        if (m_fleetWatchHandler)
            m_fleetWatchHandler(m_fleetWatchActive);
    }
}
