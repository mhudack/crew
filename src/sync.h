#pragma once

#include <QJsonArray>
#include <QJsonObject>
#include <QObject>
#include <QPointer>
#include <QString>
#include <QTimer>
#include <QUrl>

#include <functional>

class QNetworkAccessManager;
class QNetworkReply;
class QTcpServer;

// Syncs the user's ordered list of computers with a Crew hub over HTTPS.
// Keeps the hub URL, bearer token, email, and last-seen directory cached in
// sync.json (0600) so the window works offline and reconciles on startup,
// every three minutes, and whenever the window returns to the foreground.
class SyncClient : public QObject {
    Q_OBJECT
    Q_PROPERTY(QString hubUrl READ hubUrl NOTIFY stateChanged)
    Q_PROPERTY(QString email READ email NOTIFY stateChanged)
    Q_PROPERTY(bool signedIn READ isSignedIn NOTIFY stateChanged)
    Q_PROPERTY(bool signingIn READ isSigningIn NOTIFY stateChanged)
    Q_PROPERTY(bool syncing READ isSyncing NOTIFY stateChanged)
    Q_PROPERTY(QString error READ error NOTIFY stateChanged)
    Q_PROPERTY(int version READ version NOTIFY directoryChanged)
    Q_PROPERTY(bool hasDirectory READ hasDirectory NOTIFY directoryChanged)

public:
    explicit SyncClient(const QString &configFile, QObject *parent = nullptr);
    ~SyncClient() override;

    QString hubUrl() const { return m_hubUrl; }
    QString email() const { return m_email; }
    QString token() const { return m_token; }
    bool isSignedIn() const { return !m_hubUrl.isEmpty() && !m_token.isEmpty(); }
    bool isSigningIn() const { return m_signingIn; }
    bool isSyncing() const { return m_fetchInFlight || m_putInFlight; }
    QString error() const { return m_error; }
    int version() const { return m_serverVersion; }
    bool hasDirectory() const { return m_hasDirectory; }
    QJsonArray computers() const { return m_computers; }
    int configVersion() const { return m_configServerVersion; }
    bool hasConfig() const { return m_hasConfig; }
    QJsonObject config() const { return m_config; }
    QString configFile() const { return m_configFile; }

    // Starts the browser sign-in flow using a temporary localhost callback
    // server. Returns a validation error, or empty when the browser was opened.
    Q_INVOKABLE QString startBrowserSignIn(const QString &hubUrl);
    Q_INVOKABLE void cancelSignIn();
    // Direct bearer token configuration (for personal v0 hubs before Access).
    Q_INVOKABLE QString configureToken(const QString &hubUrl, const QString &token);
    Q_INVOKABLE void signOut();
    Q_INVOKABLE void syncNow();

    // Handles a custom URL scheme callback (crew://auth?code=...&state=...).
    bool handleCallbackUrl(const QUrl &url);

    // Queues a directory mutation, applies it optimistically, and pushes it to
    // the hub with optimistic concurrency retry on 409 Conflict.
    using Mutation = std::function<QJsonArray(const QJsonArray &)>;
    using ConfigMutation = std::function<QJsonObject(const QJsonObject &)>;
    using Callback = std::function<void(bool ok, const QString &error)>;
    void mutate(Mutation transform, Callback done = {});
    void mutateConfig(ConfigMutation transform, Callback done = {});
    void fetchConfig();
    void addComputer(const QString &id, const QString &name, const QString &address, Callback done = {});
    void removeComputer(const QString &id, Callback done = {});
    void renameComputer(const QString &id, const QString &name, Callback done = {});
    void moveComputer(const QString &id, int toIndex, Callback done = {});
    void replaceComputers(const QJsonArray &computers, Callback done = {});
    // Relays a push notification through the Sync Hub (`POST /v1/notify`) to
    // registered mobile devices. Deduplicated server-side by `id`.
    void sendPushNotification(const QJsonObject &payload, Callback done = {});

    // Test hooks.
    void setUrlOpener(std::function<bool(const QUrl &)> opener) { m_urlOpener = std::move(opener); }
    void setPollInterval(int ms);
    quint16 authPort() const;
    QUrl lastAuthUrl() const { return m_lastAuthUrl; }

    // Discovery and validation helpers (cross-platform, unit-testable).
    static QString normalizeHubUrl(const QString &url, QString *error = nullptr);
    static QString resolveSshAlias(const QString &alias);
    static QString parseSshConfigOutput(const QString &output, const QString &fallbackHost = {});
    static bool isLocalOnlyHost(const QString &host);
    static QString suggestSelfAddress();
    static QString parseTailscaleStatus(const QByteArray &json, const QString &user);
    static QString defaultComputerName();
    static QString derivedComputerName(const QString &address);

signals:
    void stateChanged();
    void directoryChanged();
    void configChanged();
    void signedOut();

private:
    struct PendingMutation {
        Mutation apply;
        Callback done;
        int retries = 0;
    };
    struct PendingConfigMutation {
        ConfigMutation apply;
        Callback done;
        int retries = 0;
    };

    void load();
    void save();
    void recomputeComputers();
    void flushMutations();
    void startPut(const QJsonArray &candidate);
    void recomputeConfig();
    void flushConfigMutations();
    void startConfigPut(const QJsonObject &candidate);
    void handleLoopbackConnection();
    void exchangeCode(const QString &hubUrl, const QString &code);
    void stopAuthServer();
    void updatePolling();

    QString m_configFile;
    QString m_hubUrl, m_token, m_email, m_error;
    int m_serverVersion = 0;
    bool m_hasDirectory = false;
    QJsonArray m_serverComputers;
    QJsonArray m_computers;
    int m_configServerVersion = 0;
    bool m_hasConfig = false;
    QJsonObject m_serverConfig;
    QJsonObject m_config;

    QNetworkAccessManager *m_network = nullptr;
    QPointer<QNetworkReply> m_fetchReply;
    QPointer<QNetworkReply> m_putReply;
    QPointer<QNetworkReply> m_configFetchReply;
    QPointer<QNetworkReply> m_configPutReply;
    QPointer<QNetworkReply> m_exchangeReply;
    bool m_fetchInFlight = false;
    bool m_putInFlight = false;
    bool m_configFetchInFlight = false;
    bool m_configPutInFlight = false;
    QList<PendingMutation> m_mutations;
    QList<PendingConfigMutation> m_configMutations;

    // Browser sign-in state.
    bool m_signingIn = false;
    QString m_pendingHubUrl, m_authState;
    QUrl m_lastAuthUrl;
    QPointer<QTcpServer> m_authServer;
    QTimer m_authTimeout;
    std::function<bool(const QUrl &)> m_urlOpener;

    QTimer m_pollTimer;
};
