#include "sync.h"

#include <QCoreApplication>
#include <QDesktopServices>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QGuiApplication>
#include <QHostAddress>
#include <QJsonDocument>
#include <QJsonObject>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QNetworkRequest>
#include <QProcess>
#include <QRandomGenerator>
#include <QRegularExpression>
#include <QSaveFile>
#include <QStandardPaths>
#include <QSysInfo>
#include <QTcpServer>
#include <QTcpSocket>
#include <QUrlQuery>

#include <algorithm>

namespace {

constexpr int defaultPollMs = 3 * 60 * 1000;
constexpr int authTimeoutMs = 5 * 60 * 1000;
constexpr int maxConflictRetries = 3;

QString randomHex(int bytes) {
    QByteArray raw(bytes, '\0');
    auto *rng = QRandomGenerator::system();
    for (int i = 0; i < bytes; ++i)
        raw[i] = char(rng->bounded(256));
    return QString::fromLatin1(raw.toHex());
}

void writeHttpResponse(QTcpSocket *socket, int status, const QByteArray &statusText, const QByteArray &body) {
    const QByteArray response = "HTTP/1.1 " + QByteArray::number(status) + " " + statusText
        + "\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: " + QByteArray::number(body.size())
        + "\r\nConnection: close\r\n\r\n" + body;
    socket->write(response);
    socket->flush();
    socket->disconnectFromHost();
}

QString extractHostFromAddress(const QString &address) {
    QString host = address.trimmed();
    const qsizetype at = host.lastIndexOf('@');
    if (at >= 0)
        host = host.mid(at + 1);
    if (host.startsWith('[')) {
        const qsizetype close = host.indexOf(']');
        if (close > 1)
            return host.mid(1, close - 1);
    }
    if (host.count(':') == 1)
        host = host.left(host.indexOf(':'));
    return host;
}

} // namespace

SyncClient::SyncClient(const QString &configFile, QObject *parent)
    : QObject(parent), m_configFile(configFile), m_network(new QNetworkAccessManager(this)) {
    m_urlOpener = [](const QUrl &url) { return QDesktopServices::openUrl(url); };

    m_pollTimer.setInterval(defaultPollMs);
    connect(&m_pollTimer, &QTimer::timeout, this, &SyncClient::syncNow);

    m_authTimeout.setSingleShot(true);
    m_authTimeout.setInterval(authTimeoutMs);
    connect(&m_authTimeout, &QTimer::timeout, this, [this] {
        if (!m_signingIn)
            return;
        stopAuthServer();
        m_signingIn = false;
        m_error = tr("Sign-in timed out.");
        emit stateChanged();
    });

    if (qGuiApp) {
        connect(qGuiApp, &QGuiApplication::applicationStateChanged, this, [this](Qt::ApplicationState state) {
            if (state == Qt::ApplicationActive && isSignedIn())
                syncNow();
        });
    }

    load();
    updatePolling();
    if (isSignedIn())
        QTimer::singleShot(0, this, &SyncClient::syncNow);
}

SyncClient::~SyncClient() { stopAuthServer(); }

void SyncClient::setPollInterval(int ms) {
    m_pollTimer.setInterval(qMax(50, ms));
    updatePolling();
}

quint16 SyncClient::authPort() const { return m_authServer ? m_authServer->serverPort() : 0; }

QString SyncClient::normalizeHubUrl(const QString &url, QString *error) {
    const QString trimmed = url.trimmed();
    if (trimmed.isEmpty()) {
        if (error)
            *error = tr("Enter your hub's URL.");
        return {};
    }
    QUrl parsed(trimmed);
    if (!parsed.isValid() || (parsed.scheme() != QLatin1String("https") && parsed.scheme() != QLatin1String("http"))
        || parsed.host().isEmpty()) {
        if (error)
            *error = tr("Enter a valid http:// or https:// URL.");
        return {};
    }
    QString normalized = parsed.toString(QUrl::RemoveQuery | QUrl::RemoveFragment);
    while (normalized.endsWith('/'))
        normalized.chop(1);
    return normalized;
}

QString SyncClient::startBrowserSignIn(const QString &hubUrl) {
    QString validationError;
    const QString normalized = normalizeHubUrl(hubUrl, &validationError);
    if (normalized.isEmpty())
        return validationError;

    cancelSignIn();

    auto *server = new QTcpServer(this);
    if (!server->listen(QHostAddress::LocalHost, 0)) {
        delete server;
        return tr("Couldn't start the local sign-in listener.");
    }
    m_authServer = server;
    connect(server, &QTcpServer::newConnection, this, &SyncClient::handleLoopbackConnection);

    m_pendingHubUrl = normalized;
    m_authState = randomHex(16);
    m_signingIn = true;
    m_error.clear();

    const QString redirectUri = QStringLiteral("http://127.0.0.1:%1/callback").arg(server->serverPort());
    QUrl loginUrl(normalized + QStringLiteral("/auth/login"));
    QUrlQuery query;
    query.addQueryItem(QStringLiteral("redirect_uri"), redirectUri);
    query.addQueryItem(QStringLiteral("state"), m_authState);
    loginUrl.setQuery(query);
    m_lastAuthUrl = loginUrl;

    m_authTimeout.start();
    emit stateChanged();

    if (m_urlOpener && !m_urlOpener(loginUrl)) {
        stopAuthServer();
        m_signingIn = false;
        m_error = tr("Couldn't open the browser.");
        emit stateChanged();
        return m_error;
    }
    return {};
}

void SyncClient::cancelSignIn() {
    stopAuthServer();
    if (m_exchangeReply) {
        m_exchangeReply->disconnect(this);
        m_exchangeReply->abort();
        m_exchangeReply->deleteLater();
        m_exchangeReply = nullptr;
    }
    const bool was = m_signingIn;
    m_signingIn = false;
    m_pendingHubUrl.clear();
    m_authState.clear();
    if (was)
        emit stateChanged();
}

void SyncClient::stopAuthServer() {
    m_authTimeout.stop();
    if (m_authServer) {
        m_authServer->close();
        m_authServer->deleteLater();
        m_authServer = nullptr;
    }
}

void SyncClient::handleLoopbackConnection() {
    while (m_authServer && m_authServer->hasPendingConnections()) {
        QTcpSocket *socket = m_authServer->nextPendingConnection();
        auto buffer = std::make_shared<QByteArray>();
        connect(socket, &QTcpSocket::disconnected, socket, &QObject::deleteLater);
        connect(socket, &QTcpSocket::readyRead, this, [this, socket, buffer] {
            buffer->append(socket->readAll());
            if (buffer->size() > 16384) {
                writeHttpResponse(socket, 400, "Bad Request", "Bad request");
                return;
            }
            const qsizetype headerEnd = buffer->indexOf("\r\n\r\n");
            if (headerEnd < 0)
                return;
            const QByteArray firstLine = buffer->left(buffer->indexOf("\r\n"));
            const QList<QByteArray> parts = firstLine.split(' ');
            if (parts.size() < 2 || parts[0] != "GET") {
                writeHttpResponse(socket, 405, "Method Not Allowed", "Method not allowed");
                return;
            }
            const QUrl target = QUrl::fromEncoded("http://127.0.0.1" + parts[1]);
            if (target.path() != QLatin1String("/callback")) {
                writeHttpResponse(socket, 404, "Not Found", "Not found");
                return;
            }
            const QUrlQuery query(target);
            const QString code = query.queryItemValue(QStringLiteral("code"), QUrl::FullyDecoded);
            const QString state = query.queryItemValue(QStringLiteral("state"), QUrl::FullyDecoded);
            if (!m_signingIn || state.isEmpty() || state != m_authState || code.isEmpty()) {
                writeHttpResponse(
                    socket, 400, "Bad Request",
                    "<!doctype html><html><body style=\"font-family:system-ui;padding:40px;text-align:center\">"
                    "<h2>Sign-in failed</h2><p>Invalid or expired sign-in callback.</p></body></html>");
                stopAuthServer();
                m_signingIn = false;
                m_error = tr("Sign-in callback wasn't valid.");
                emit stateChanged();
                return;
            }
            writeHttpResponse(
                socket, 200, "OK",
                "<!doctype html><html><body style=\"font-family:system-ui;padding:40px;text-align:center\">"
                "<h2>Signed in to Crew</h2><p>You can close this tab.</p></body></html>");
            const QString hub = m_pendingHubUrl;
            stopAuthServer();
            m_authState.clear();
            exchangeCode(hub, code);
        });
    }
}

bool SyncClient::handleCallbackUrl(const QUrl &url) {
    if (url.scheme() != QLatin1String("crew") || url.host() != QLatin1String("auth"))
        return false;
    const QUrlQuery query(url);
    const QString code = query.queryItemValue(QStringLiteral("code"), QUrl::FullyDecoded);
    const QString state = query.queryItemValue(QStringLiteral("state"), QUrl::FullyDecoded);
    if (!m_signingIn || state.isEmpty() || state != m_authState || code.isEmpty()) {
        m_error = tr("Sign-in callback wasn't valid.");
        m_signingIn = false;
        stopAuthServer();
        emit stateChanged();
        return false;
    }
    const QString hub = m_pendingHubUrl;
    stopAuthServer();
    m_authState.clear();
    exchangeCode(hub, code);
    return true;
}

void SyncClient::exchangeCode(const QString &hubUrl, const QString &code) {
    QNetworkRequest request(QUrl(hubUrl + QStringLiteral("/v1/auth/exchange")));
    request.setHeader(QNetworkRequest::ContentTypeHeader, QStringLiteral("application/json"));
    const QJsonObject payload{{QStringLiteral("code"), code},
                              {QStringLiteral("label"), QSysInfo::machineHostName()}};
    QNetworkReply *reply = m_network->post(request, QJsonDocument(payload).toJson(QJsonDocument::Compact));
    m_exchangeReply = reply;
    connect(reply, &QNetworkReply::finished, this, [this, reply, hubUrl] {
        reply->deleteLater();
        if (reply != m_exchangeReply)
            return;
        m_exchangeReply = nullptr;
        const int status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        const QByteArray body = reply->readAll();
        if (reply->error() != QNetworkReply::NoError || status < 200 || status >= 300) {
            m_signingIn = false;
            const QString serverMsg = QJsonDocument::fromJson(body).object().value(QStringLiteral("error")).toString();
            m_error = !serverMsg.isEmpty() ? serverMsg
                : status > 0               ? tr("Sign-in failed (HTTP %1).").arg(status)
                                           : reply->errorString();
            emit stateChanged();
            return;
        }
        const QJsonObject obj = QJsonDocument::fromJson(body).object();
        const QString token = obj.value(QStringLiteral("token")).toString().trimmed();
        const QString email = obj.value(QStringLiteral("email")).toString().trimmed();
        if (token.isEmpty()) {
            m_signingIn = false;
            m_error = tr("The hub didn't return a token.");
            emit stateChanged();
            return;
        }
        const bool accountChanged = m_hubUrl != hubUrl || (!email.isEmpty() && m_email != email);
        m_hubUrl = hubUrl;
        m_token = token;
        m_email = email;
        m_signingIn = false;
        m_pendingHubUrl.clear();
        m_error.clear();
        if (accountChanged) {
            m_serverVersion = 0;
            m_hasDirectory = false;
            m_serverComputers = {};
            m_computers = {};
        }
        save();
        updatePolling();
        emit stateChanged();
        if (accountChanged)
            emit directoryChanged();
        syncNow();
    });
}

QString SyncClient::configureToken(const QString &hubUrl, const QString &token) {
    QString validationError;
    const QString normalized = normalizeHubUrl(hubUrl, &validationError);
    if (normalized.isEmpty())
        return validationError;
    const QString cleanToken = token.trimmed();
    if (cleanToken.isEmpty() || cleanToken.contains(QRegularExpression(QStringLiteral("\\s"))))
        return tr("That doesn't look like a token.");

    cancelSignIn();
    const bool changed = m_hubUrl != normalized || m_token != cleanToken;
    m_hubUrl = normalized;
    m_token = cleanToken;
    if (changed) {
        m_email.clear();
        m_serverVersion = 0;
        m_hasDirectory = false;
        m_serverComputers = {};
        m_computers = {};
    }
    m_error.clear();
    save();
    updatePolling();
    emit stateChanged();
    if (changed)
        emit directoryChanged();
    syncNow();
    return {};
}

void SyncClient::signOut() {
    cancelSignIn();
    if (m_fetchReply) {
        m_fetchReply->disconnect(this);
        m_fetchReply->abort();
        m_fetchReply->deleteLater();
        m_fetchReply = nullptr;
        m_fetchInFlight = false;
    }
    if (m_putReply) {
        m_putReply->disconnect(this);
        m_putReply->abort();
        m_putReply->deleteLater();
        m_putReply = nullptr;
        m_putInFlight = false;
    }
    if (m_configFetchReply) {
        m_configFetchReply->disconnect(this);
        m_configFetchReply->abort();
        m_configFetchReply->deleteLater();
        m_configFetchReply = nullptr;
        m_configFetchInFlight = false;
    }
    if (m_configPutReply) {
        m_configPutReply->disconnect(this);
        m_configPutReply->abort();
        m_configPutReply->deleteLater();
        m_configPutReply = nullptr;
        m_configPutInFlight = false;
    }
    const auto pending = std::exchange(m_mutations, {});
    for (const auto &m : pending)
        if (m.done)
            m.done(false, tr("Signed out."));
    const auto pendingCfg = std::exchange(m_configMutations, {});
    for (const auto &m : pendingCfg)
        if (m.done)
            m.done(false, tr("Signed out."));

    if (!m_hubUrl.isEmpty() && !m_token.isEmpty()) {
        QNetworkRequest request(QUrl(m_hubUrl + QStringLiteral("/v1/auth/logout")));
        request.setRawHeader("Authorization", "Bearer " + m_token.toUtf8());
        QNetworkReply *reply = m_network->post(request, QByteArray());
        connect(reply, &QNetworkReply::finished, reply, &QObject::deleteLater);
    }

    m_token.clear();
    m_email.clear();
    m_error.clear();
    m_serverVersion = 0;
    m_hasDirectory = false;
    m_serverComputers = {};
    m_computers = {};
    m_configServerVersion = 0;
    m_hasConfig = false;
    m_serverConfig = {};
    m_config = {};
    updatePolling();
    save();
    emit stateChanged();
    emit directoryChanged();
    emit configChanged();
    emit signedOut();
}

void SyncClient::syncNow() {
    if (!isSignedIn())
        return;
    fetchConfig();
    if (m_fetchInFlight)
        return;
    m_fetchInFlight = true;
    emit stateChanged();

    QNetworkRequest request(QUrl(m_hubUrl + QStringLiteral("/v1/directory")));
    request.setRawHeader("Authorization", "Bearer " + m_token.toUtf8());
    QNetworkReply *reply = m_network->get(request);
    m_fetchReply = reply;

    connect(reply, &QNetworkReply::finished, this, [this, reply] {
        reply->deleteLater();
        if (reply != m_fetchReply)
            return;
        m_fetchReply = nullptr;
        m_fetchInFlight = false;

        const int status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        const QByteArray body = reply->readAll();
        if (reply->error() != QNetworkReply::NoError || status < 200 || status >= 300) {
            if (status == 401)
                m_error = tr("Session expired. Sign in again.");
            else if (status > 0)
                m_error = tr("Couldn't sync (HTTP %1).").arg(status);
            else
                m_error = reply->errorString();
            emit stateChanged();
            return;
        }

        const QJsonObject obj = QJsonDocument::fromJson(body).object();
        // If a PUT is currently in flight, skip overwriting server state with
        // an older GET response.
        if (!m_putInFlight) {
            const int version = obj.value(QStringLiteral("version")).toInt(0);
            const QJsonArray computers = obj.value(QStringLiteral("computers")).toArray();
            if (const QString email = obj.value(QStringLiteral("email")).toString().trimmed();
                !email.isEmpty() && email != m_email)
                m_email = email;
            const bool changed = !m_hasDirectory || version != m_serverVersion || computers != m_serverComputers;
            m_serverVersion = version;
            m_serverComputers = computers;
            m_hasDirectory = true;
            m_error.clear();
            recomputeComputers();
            save();
            if (changed)
                emit directoryChanged();
        } else {
            m_error.clear();
        }
        emit stateChanged();
        flushMutations();
    });
}

void SyncClient::mutate(Mutation transform, Callback done) {
    if (!isSignedIn()) {
        if (done)
            done(false, tr("Not signed in."));
        return;
    }
    m_mutations.append(PendingMutation{std::move(transform), std::move(done), 0});
    recomputeComputers();
    emit directoryChanged();
    if (!m_putInFlight) {
        if (!m_hasDirectory)
            syncNow();
        else
            flushMutations();
    }
}

void SyncClient::addComputer(const QString &id, const QString &name, const QString &address, Callback done) {
    mutate(
        [id, name, address](const QJsonArray &current) {
            QJsonArray next;
            bool updated = false;
            for (const QJsonValue &val : current) {
                QJsonObject obj = val.toObject();
                if (obj.value(QStringLiteral("id")).toString() == id) {
                    obj.insert(QStringLiteral("name"), name);
                    obj.insert(QStringLiteral("address"), address);
                    updated = true;
                }
                next.append(obj);
            }
            if (!updated) {
                next.append(QJsonObject{{QStringLiteral("id"), id},
                                        {QStringLiteral("name"), name},
                                        {QStringLiteral("address"), address}});
            }
            return next;
        },
        std::move(done));
}

void SyncClient::removeComputer(const QString &id, Callback done) {
    mutate(
        [id](const QJsonArray &current) {
            QJsonArray next;
            for (const QJsonValue &val : current)
                if (val.toObject().value(QStringLiteral("id")).toString() != id)
                    next.append(val);
            return next;
        },
        std::move(done));
}

void SyncClient::renameComputer(const QString &id, const QString &name, Callback done) {
    mutate(
        [id, name](const QJsonArray &current) {
            QJsonArray next;
            for (const QJsonValue &val : current) {
                QJsonObject obj = val.toObject();
                if (obj.value(QStringLiteral("id")).toString() == id)
                    obj.insert(QStringLiteral("name"), name);
                next.append(obj);
            }
            return next;
        },
        std::move(done));
}

void SyncClient::moveComputer(const QString &id, int toIndex, Callback done) {
    mutate(
        [id, toIndex](const QJsonArray &current) {
            QList<QJsonValue> items;
            int from = -1;
            for (int i = 0; i < current.size(); ++i) {
                items.append(current.at(i));
                if (current.at(i).toObject().value(QStringLiteral("id")).toString() == id)
                    from = i;
            }
            if (from < 0 || items.size() <= 1)
                return current;
            const int target = qBound(0, toIndex, int(items.size()) - 1);
            if (from == target)
                return current;
            const QJsonValue moved = items.takeAt(from);
            items.insert(target, moved);
            QJsonArray next;
            for (const QJsonValue &val : items)
                next.append(val);
            return next;
        },
        std::move(done));
}

void SyncClient::replaceComputers(const QJsonArray &computers, Callback done) {
    mutate(
        [computers](const QJsonArray &current) {
            if (current.isEmpty())
                return computers;
            // On conflict with a non-empty server list, append any computers
            // not already present by id or address.
            QJsonArray merged = current;
            for (const QJsonValue &val : computers) {
                const QJsonObject obj = val.toObject();
                const QString id = obj.value(QStringLiteral("id")).toString();
                const QString addr = obj.value(QStringLiteral("address")).toString();
                bool exists = false;
                for (const QJsonValue &existing : merged) {
                    const QJsonObject e = existing.toObject();
                    if ((!id.isEmpty() && e.value(QStringLiteral("id")).toString() == id)
                        || (!addr.isEmpty() && e.value(QStringLiteral("address")).toString() == addr)) {
                        exists = true;
                        break;
                    }
                }
                if (!exists)
                    merged.append(obj);
            }
            return merged;
        },
        std::move(done));
}

void SyncClient::recomputeComputers() {
    QJsonArray list = m_serverComputers;
    for (const PendingMutation &m : std::as_const(m_mutations))
        list = m.apply(list);
    m_computers = list;
}

void SyncClient::flushMutations() {
    if (m_putInFlight || m_mutations.isEmpty() || !isSignedIn())
        return;
    const QJsonArray candidate = m_mutations.first().apply(m_serverComputers);
    startPut(candidate);
}

void SyncClient::startPut(const QJsonArray &candidate) {
    m_putInFlight = true;
    emit stateChanged();

    const int sentVersion = m_serverVersion;
    QNetworkRequest request(QUrl(m_hubUrl + QStringLiteral("/v1/directory")));
    request.setRawHeader("Authorization", "Bearer " + m_token.toUtf8());
    request.setHeader(QNetworkRequest::ContentTypeHeader, QStringLiteral("application/json"));
    const QJsonObject payload{{QStringLiteral("version"), sentVersion},
                              {QStringLiteral("computers"), candidate}};
    QNetworkReply *reply = m_network->put(request, QJsonDocument(payload).toJson(QJsonDocument::Compact));
    m_putReply = reply;

    connect(reply, &QNetworkReply::finished, this, [this, reply, sentVersion, candidate] {
        reply->deleteLater();
        if (reply != m_putReply)
            return;
        m_putReply = nullptr;
        m_putInFlight = false;

        const int status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        const QByteArray body = reply->readAll();

        if (status == 409 && !m_mutations.isEmpty()) {
            const QJsonObject obj = QJsonDocument::fromJson(body).object();
            const bool hasServerState = obj.contains(QStringLiteral("version")) && obj.contains(QStringLiteral("computers"));
            if (hasServerState) {
                m_serverVersion = obj.value(QStringLiteral("version")).toInt(m_serverVersion);
                m_serverComputers = obj.value(QStringLiteral("computers")).toArray();
                m_hasDirectory = true;
            }
            PendingMutation &head = m_mutations.first();
            if (head.retries < maxConflictRetries) {
                ++head.retries;
                if (hasServerState) {
                    recomputeComputers();
                    emit directoryChanged();
                    flushMutations();
                } else {
                    syncNow();
                }
                return;
            }
            const PendingMutation failed = m_mutations.takeFirst();
            m_error = tr("Couldn't save changes after repeated conflicts.");
            recomputeComputers();
            save();
            emit directoryChanged();
            emit stateChanged();
            if (failed.done)
                failed.done(false, m_error);
            flushMutations();
            return;
        }

        if (reply->error() != QNetworkReply::NoError || status < 200 || status >= 300) {
            const PendingMutation failed = m_mutations.isEmpty() ? PendingMutation{} : m_mutations.takeFirst();
            if (status == 401)
                m_error = tr("Session expired. Sign in again.");
            else if (status > 0)
                m_error = tr("Couldn't save changes (HTTP %1).").arg(status);
            else
                m_error = reply->errorString();
            recomputeComputers();
            emit directoryChanged();
            emit stateChanged();
            if (failed.done)
                failed.done(false, m_error);
            flushMutations();
            return;
        }

        const QJsonObject obj = QJsonDocument::fromJson(body).object();
        m_serverVersion = obj.contains(QStringLiteral("version")) ? obj.value(QStringLiteral("version")).toInt()
                                                                  : sentVersion + 1;
        m_serverComputers = obj.value(QStringLiteral("computers")).isArray()
            ? obj.value(QStringLiteral("computers")).toArray()
            : candidate;
        m_hasDirectory = true;
        m_error.clear();

        const PendingMutation completed = m_mutations.isEmpty() ? PendingMutation{} : m_mutations.takeFirst();
        recomputeComputers();
        save();
        emit directoryChanged();
        emit stateChanged();
        if (completed.done)
            completed.done(true, {});
        flushMutations();
    });
}

void SyncClient::fetchConfig() {
    if (!isSignedIn() || m_configFetchInFlight)
        return;
    m_configFetchInFlight = true;

    QNetworkRequest request(QUrl(m_hubUrl + QStringLiteral("/v1/config")));
    request.setRawHeader("Authorization", "Bearer " + m_token.toUtf8());
    QNetworkReply *reply = m_network->get(request);
    m_configFetchReply = reply;

    connect(reply, &QNetworkReply::finished, this, [this, reply] {
        reply->deleteLater();
        if (reply != m_configFetchReply)
            return;
        m_configFetchReply = nullptr;
        m_configFetchInFlight = false;

        const int status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        const QByteArray body = reply->readAll();
        // Older hubs without /v1/config return 404; treat silently.
        if (reply->error() != QNetworkReply::NoError || status < 200 || status >= 300)
            return;

        const QJsonObject obj = QJsonDocument::fromJson(body).object();
        if (!m_configPutInFlight) {
            const int version = obj.value(QStringLiteral("version")).toInt(0);
            const QJsonObject cfg = obj.value(QStringLiteral("config")).toObject();
            const bool changed = !m_hasConfig || version != m_configServerVersion || cfg != m_serverConfig;
            m_configServerVersion = version;
            m_serverConfig = cfg;
            m_hasConfig = true;
            recomputeConfig();
            save();
            if (changed)
                emit configChanged();
        }
        flushConfigMutations();
    });
}

void SyncClient::mutateConfig(ConfigMutation transform, Callback done) {
    if (!isSignedIn()) {
        if (done)
            done(false, tr("Not signed in."));
        return;
    }
    m_configMutations.append(PendingConfigMutation{std::move(transform), std::move(done), 0});
    recomputeConfig();
    if (!m_configPutInFlight) {
        if (!m_hasConfig)
            fetchConfig();
        else
            flushConfigMutations();
    }
}

void SyncClient::recomputeConfig() {
    QJsonObject cfg = m_serverConfig;
    for (const PendingConfigMutation &m : std::as_const(m_configMutations))
        cfg = m.apply(cfg);
    m_config = cfg;
}

void SyncClient::flushConfigMutations() {
    if (m_configPutInFlight || m_configMutations.isEmpty() || !isSignedIn())
        return;
    const QJsonObject candidate = m_configMutations.first().apply(m_serverConfig);
    startConfigPut(candidate);
}

void SyncClient::startConfigPut(const QJsonObject &candidate) {
    m_configPutInFlight = true;

    const int sentVersion = m_configServerVersion;
    QNetworkRequest request(QUrl(m_hubUrl + QStringLiteral("/v1/config")));
    request.setRawHeader("Authorization", "Bearer " + m_token.toUtf8());
    request.setHeader(QNetworkRequest::ContentTypeHeader, QStringLiteral("application/json"));
    const QJsonObject payload{{QStringLiteral("version"), sentVersion},
                              {QStringLiteral("config"), candidate}};
    QNetworkReply *reply = m_network->put(request, QJsonDocument(payload).toJson(QJsonDocument::Compact));
    m_configPutReply = reply;

    connect(reply, &QNetworkReply::finished, this, [this, reply, sentVersion, candidate] {
        reply->deleteLater();
        if (reply != m_configPutReply)
            return;
        m_configPutReply = nullptr;
        m_configPutInFlight = false;

        const int status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        const QByteArray body = reply->readAll();

        if (status == 409 && !m_configMutations.isEmpty()) {
            const QJsonObject obj = QJsonDocument::fromJson(body).object();
            const bool hasServerState = obj.contains(QStringLiteral("version")) && obj.contains(QStringLiteral("config"));
            if (hasServerState) {
                m_configServerVersion = obj.value(QStringLiteral("version")).toInt(m_configServerVersion);
                m_serverConfig = obj.value(QStringLiteral("config")).toObject();
                m_hasConfig = true;
            }
            PendingConfigMutation &head = m_configMutations.first();
            if (head.retries < maxConflictRetries) {
                ++head.retries;
                if (hasServerState) {
                    recomputeConfig();
                    emit configChanged();
                    flushConfigMutations();
                } else {
                    fetchConfig();
                }
                return;
            }
            const PendingConfigMutation failed = m_configMutations.takeFirst();
            recomputeConfig();
            save();
            emit configChanged();
            if (failed.done)
                failed.done(false, tr("Couldn't save changes after repeated conflicts."));
            flushConfigMutations();
            return;
        }

        if (reply->error() != QNetworkReply::NoError || status < 200 || status >= 300) {
            const PendingConfigMutation failed = m_configMutations.isEmpty() ? PendingConfigMutation{} : m_configMutations.takeFirst();
            recomputeConfig();
            if (failed.done)
                failed.done(false, status > 0 ? tr("Couldn't save changes (HTTP %1).").arg(status) : reply->errorString());
            flushConfigMutations();
            return;
        }

        const QJsonObject obj = QJsonDocument::fromJson(body).object();
        m_configServerVersion = obj.contains(QStringLiteral("version")) ? obj.value(QStringLiteral("version")).toInt()
                                                                        : sentVersion + 1;
        m_serverConfig = obj.value(QStringLiteral("config")).isObject()
            ? obj.value(QStringLiteral("config")).toObject()
            : candidate;
        m_hasConfig = true;

        const PendingConfigMutation completed = m_configMutations.isEmpty() ? PendingConfigMutation{} : m_configMutations.takeFirst();
        recomputeConfig();
        save();
        emit configChanged();
        if (completed.done)
            completed.done(true, {});
        flushConfigMutations();
    });
}

void SyncClient::updatePolling() {
    if (isSignedIn()) {
        if (!m_pollTimer.isActive())
            m_pollTimer.start();
    } else {
        m_pollTimer.stop();
    }
}

void SyncClient::load() {
    if (m_configFile.isEmpty())
        return;
    QFile file(m_configFile);
    if (!file.open(QIODevice::ReadOnly))
        return;
    const QJsonObject obj = QJsonDocument::fromJson(file.readAll()).object();
    m_hubUrl = obj.value(QStringLiteral("hubUrl")).toString().trimmed();
    while (m_hubUrl.endsWith('/'))
        m_hubUrl.chop(1);
    m_token = obj.value(QStringLiteral("token")).toString().trimmed();
    m_email = obj.value(QStringLiteral("email")).toString().trimmed();
    if (obj.contains(QStringLiteral("version")) || obj.contains(QStringLiteral("computers"))) {
        m_serverVersion = obj.value(QStringLiteral("version")).toInt(0);
        m_serverComputers = obj.value(QStringLiteral("computers")).toArray();
        m_hasDirectory = !m_serverComputers.isEmpty() || m_serverVersion > 0;
        m_computers = m_serverComputers;
    }
    if (obj.contains(QStringLiteral("configVersion")) || obj.contains(QStringLiteral("config"))) {
        m_configServerVersion = obj.value(QStringLiteral("configVersion")).toInt(0);
        m_serverConfig = obj.value(QStringLiteral("config")).toObject();
        m_hasConfig = !m_serverConfig.isEmpty() || m_configServerVersion > 0;
        m_config = m_serverConfig;
    }
}

void SyncClient::save() {
    if (m_configFile.isEmpty())
        return;
    QDir().mkpath(QFileInfo(m_configFile).path());
    QJsonObject obj;
    if (!m_hubUrl.isEmpty())
        obj.insert(QStringLiteral("hubUrl"), m_hubUrl);
    if (!m_token.isEmpty())
        obj.insert(QStringLiteral("token"), m_token);
    if (!m_email.isEmpty())
        obj.insert(QStringLiteral("email"), m_email);
    if (m_hasDirectory) {
        obj.insert(QStringLiteral("version"), m_serverVersion);
        obj.insert(QStringLiteral("computers"), m_serverComputers);
    }
    if (m_hasConfig) {
        obj.insert(QStringLiteral("configVersion"), m_configServerVersion);
        obj.insert(QStringLiteral("config"), m_serverConfig);
    }
    QSaveFile file(m_configFile);
    file.setDirectWriteFallback(false);
    if (!file.open(QIODevice::WriteOnly))
        return;
    file.setPermissions(QFileDevice::ReadOwner | QFileDevice::WriteOwner);
    file.write(QJsonDocument(obj).toJson());
    if (file.commit())
        QFile::setPermissions(m_configFile, QFileDevice::ReadOwner | QFileDevice::WriteOwner);
}

bool SyncClient::isLocalOnlyHost(const QString &host) {
    const QString h = host.trimmed().toLower();
    return h.isEmpty() || h == QLatin1String("10.0.2.2") || h == QLatin1String("127.0.0.1")
        || h == QLatin1String("::1") || h == QLatin1String("localhost") || h.endsWith(QLatin1String(".localhost"));
}

QString SyncClient::parseSshConfigOutput(const QString &output, const QString &fallbackHost) {
    QString user, hostname, port;
    for (const QString &rawLine : output.split('\n', Qt::SkipEmptyParts)) {
        const QString line = rawLine.trimmed();
        const qsizetype sp = line.indexOf(' ');
        if (sp <= 0)
            continue;
        const QString key = line.left(sp).toLower();
        const QString value = line.mid(sp + 1).trimmed();
        if (key == QLatin1String("hostname") && hostname.isEmpty())
            hostname = value;
        else if (key == QLatin1String("user") && user.isEmpty())
            user = value;
        else if (key == QLatin1String("port") && port.isEmpty())
            port = value;
    }
    if (hostname.isEmpty())
        hostname = fallbackHost;
    if (isLocalOnlyHost(hostname))
        return {};
    QString hostPart = hostname;
    if (hostPart.contains(':') && !hostPart.startsWith('['))
        hostPart = QStringLiteral("[%1]").arg(hostPart);
    QString result = user.isEmpty() ? hostPart : QStringLiteral("%1@%2").arg(user, hostPart);
    if (!port.isEmpty() && port != QLatin1String("22"))
        result += ':' + port;
    return result;
}

QString SyncClient::resolveSshAlias(const QString &alias) {
    const QString clean = alias.trimmed();
    if (clean.isEmpty())
        return {};
    QProcess ssh;
    ssh.start(qEnvironmentVariable("CREW_SSH", QStringLiteral("ssh")), {QStringLiteral("-G"), QStringLiteral("--"), clean});
    if (ssh.waitForFinished(3000) && ssh.exitStatus() == QProcess::NormalExit && ssh.exitCode() == 0) {
        const QString output = QString::fromUtf8(ssh.readAllStandardOutput());
        if (!output.trimmed().isEmpty())
            return parseSshConfigOutput(output, extractHostFromAddress(clean));
    }
    // Fallback if ssh -G is unavailable: keep direct addresses unless local-only.
    return isLocalOnlyHost(extractHostFromAddress(clean)) ? QString() : clean;
}

QString SyncClient::parseTailscaleStatus(const QByteArray &json, const QString &user) {
    const QJsonObject root = QJsonDocument::fromJson(json).object();
    const QJsonObject self = root.value(QStringLiteral("Self")).toObject();
    QString dns = self.value(QStringLiteral("DNSName")).toString().trimmed();
    while (dns.endsWith('.'))
        dns.chop(1);
    if (dns.isEmpty())
        return {};
    const QString cleanUser = user.trimmed();
    return cleanUser.isEmpty() ? dns : QStringLiteral("%1@%2").arg(cleanUser, dns);
}

QString SyncClient::suggestSelfAddress() {
    QString program = qEnvironmentVariable("CREW_TAILSCALE");
    if (program.isEmpty())
        program = QStandardPaths::findExecutable(QStringLiteral("tailscale"));
#ifdef Q_OS_MACOS
    if (program.isEmpty()) {
        for (const QString &candidate :
             {QStringLiteral("/Applications/Tailscale.app/Contents/MacOS/Tailscale"),
              QStringLiteral("/opt/homebrew/bin/tailscale"),
              QStringLiteral("/usr/local/bin/tailscale")}) {
            if (QFileInfo(candidate).isExecutable()) {
                program = candidate;
                break;
            }
        }
    }
#endif
    if (program.isEmpty())
        return {};
    QProcess proc;
    proc.start(program, {QStringLiteral("status"), QStringLiteral("--json")});
    if (!proc.waitForFinished(2000) || proc.exitStatus() != QProcess::NormalExit || proc.exitCode() != 0)
        return {};
    QString user = qEnvironmentVariable("USER");
    if (user.isEmpty())
        user = qEnvironmentVariable("LOGNAME");
    return parseTailscaleStatus(proc.readAllStandardOutput(), user);
}

QString SyncClient::defaultComputerName() {
    QString name = QSysInfo::machineHostName().trimmed();
    if (name.endsWith(QLatin1String(".local"), Qt::CaseInsensitive))
        name.chop(6);
    return name.isEmpty() ? QStringLiteral("This computer") : name;
}

QString SyncClient::derivedComputerName(const QString &address) {
    QString host = extractHostFromAddress(address);
    const qsizetype dot = host.indexOf('.');
    if (dot > 0)
        host = host.left(dot);
    return host.isEmpty() ? address.trimmed() : host;
}

void SyncClient::sendPushNotification(const QJsonObject &payload, Callback done) {
    if (!isSignedIn()) {
        if (done)
            done(false, tr("Not signed in."));
        return;
    }
    QNetworkRequest request(QUrl(m_hubUrl + QStringLiteral("/v1/notify")));
    request.setRawHeader("Authorization", "Bearer " + m_token.toUtf8());
    request.setHeader(QNetworkRequest::ContentTypeHeader, QStringLiteral("application/json"));
    QNetworkReply *reply = m_network->post(request, QJsonDocument(payload).toJson(QJsonDocument::Compact));
    connect(reply, &QNetworkReply::finished, this, [reply, done = std::move(done)] {
        reply->deleteLater();
        const int status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        const QByteArray body = reply->readAll();
        if (reply->error() != QNetworkReply::NoError || status < 200 || status >= 300) {
            QString err = QJsonDocument::fromJson(body).object().value(QStringLiteral("error")).toString();
            if (err.isEmpty())
                err = status > 0 ? tr("Push notification failed (HTTP %1).").arg(status) : reply->errorString();
            if (done)
                done(false, err);
            return;
        }
        if (done)
            done(true, {});
    });
}
