#pragma once

#include <QCryptographicHash>
#include <QObject>
#include <QPointer>
#include <QProcessEnvironment>
#include <QSaveFile>
#include <QString>
#include <QTimer>
#include <QUrl>

#include <functional>
#include <memory>

class ConfigStore;
class QNetworkAccessManager;
class QNetworkReply;

// Checks GitHub Releases (Stable and Edge channels), verifies SHA-256, and
// performs atomic self-updates on macOS (.app bundle) and Linux (AppImage)
// while leaving crewd and live agent terminals untouched.
class Updater : public QObject {
    Q_OBJECT
    Q_PROPERTY(QString currentVersion READ currentVersion CONSTANT)
    Q_PROPERTY(QString currentCommit READ currentCommit CONSTANT)
    Q_PROPERTY(int currentBuild READ currentBuild CONSTANT)
    Q_PROPERTY(QString buildChannel READ buildChannel CONSTANT)
    Q_PROPERTY(QString currentLabel READ currentLabel CONSTANT)
    Q_PROPERTY(QString platformKey READ platformKey CONSTANT)
    Q_PROPERTY(QString platformLabel READ platformLabel CONSTANT)

    Q_PROPERTY(QString channel READ channel WRITE setChannel NOTIFY channelChanged)
    Q_PROPERTY(bool autoCheck READ autoCheck WRITE setAutoCheck NOTIFY autoCheckChanged)

    // idle, checking, upToDate, available, downloading, ready, installing, error.
    Q_PROPERTY(QString state READ state NOTIFY stateChanged)
    Q_PROPERTY(bool updateAvailable READ updateAvailable NOTIFY stateChanged)
    Q_PROPERTY(QString availableVersion READ availableVersion NOTIFY stateChanged)
    Q_PROPERTY(QString availableCommit READ availableCommit NOTIFY stateChanged)
    Q_PROPERTY(int availableBuild READ availableBuild NOTIFY stateChanged)
    Q_PROPERTY(QString availableLabel READ availableLabel NOTIFY stateChanged)
    Q_PROPERTY(QString releaseNotes READ releaseNotes NOTIFY stateChanged)
    Q_PROPERTY(QString releaseUrl READ releaseUrl NOTIFY stateChanged)
    Q_PROPERTY(qreal downloadProgress READ downloadProgress NOTIFY progressChanged)
    Q_PROPERTY(QString error READ error NOTIFY stateChanged)
    Q_PROPERTY(bool canAutoInstall READ canAutoInstall CONSTANT)
    Q_PROPERTY(QString installHint READ installHint CONSTANT)

public:
    struct Options {
        ConfigStore *config = nullptr;
        QString currentVersion;
        QString currentCommit;
        int currentBuild = 0;
        QString buildChannel;
        QString platformKey;
        QString stableManifestUrl;
        QString edgeManifestUrl;
        QString cacheDir;
        // Override for unit tests: path to Crew.app (macOS) or Crew.AppImage (Linux).
        QString targetPathOverride;
        bool autoSchedule = true;
        bool relaunchAfterInstall = true;
        std::function<void()> quitHandler;
    };

    static Options fromEnvironment(ConfigStore *config = nullptr);
    static QString detectPlatformKey();
    static QString describePlatform(const QString &key);
    static int compareSemver(const QString &a, const QString &b);
    static QProcessEnvironment cleanedRelaunchEnvironment(const QProcessEnvironment &env);

    explicit Updater(const Options &options, QObject *parent = nullptr);
    ~Updater() override;

    QString currentVersion() const { return m_options.currentVersion; }
    QString currentCommit() const { return m_options.currentCommit; }
    int currentBuild() const { return m_options.currentBuild; }
    QString buildChannel() const { return m_options.buildChannel; }
    QString currentLabel() const;
    QString platformKey() const { return m_options.platformKey; }
    QString platformLabel() const { return describePlatform(m_options.platformKey); }

    QString channel() const { return m_channel; }
    void setChannel(const QString &channel);
    bool autoCheck() const { return m_autoCheck; }
    void setAutoCheck(bool enabled);

    QString state() const { return m_state; }
    bool updateAvailable() const;
    QString availableVersion() const { return m_availableVersion; }
    QString availableCommit() const { return m_availableCommit; }
    int availableBuild() const { return m_availableBuild; }
    QString availableLabel() const;
    QString releaseNotes() const { return m_releaseNotes; }
    QString releaseUrl() const { return m_releaseUrl; }
    qreal downloadProgress() const { return m_progress; }
    QString error() const { return m_error; }
    bool canAutoInstall() const { return m_canAutoInstall; }
    QString installHint() const { return m_installHint; }
    QString stagedPath() const { return m_stagedPath; }

    Q_INVOKABLE void check(bool userInitiated = true);
    Q_INVOKABLE void download();
    Q_INVOKABLE void downloadAndInstall();
    Q_INVOKABLE void installAndRestart();
    Q_INVOKABLE void openReleasePage() const;

signals:
    void channelChanged();
    void autoCheckChanged();
    void stateChanged();
    void progressChanged();

private:
    void applyConfigFromStore();
    void rescheduleTimer();
    void detectInstallTarget();
    QUrl manifestUrlForChannel(const QString &channel) const;
    bool isManifestNewer(const QString &manifestChannel, const QString &version, const QString &commit,
                         int build) const;
    void setState(const QString &state, const QString &error = {});
    void abortActiveRequests();
    void startDownload(bool installWhenReady);
    bool applyStagedUpdate();
    bool applyMacAppUpdate();
    bool applyLinuxAppImageUpdate();

    Options m_options;
    QNetworkAccessManager *m_nam = nullptr;
    QPointer<QNetworkReply> m_checkReply;
    QPointer<QNetworkReply> m_downloadReply;
    std::unique_ptr<QSaveFile> m_downloadFile;
    std::unique_ptr<QCryptographicHash> m_downloadHash;
    QTimer m_startupTimer;
    QTimer m_pollTimer;

    QString m_channel = QStringLiteral("stable");
    bool m_autoCheck = true;

    QString m_state = QStringLiteral("idle");
    QString m_error;
    bool m_userInitiated = false;
    bool m_installAfterDownload = false;

    QString m_availableVersion;
    QString m_availableCommit;
    int m_availableBuild = 0;
    QString m_releaseNotes;
    QString m_releaseUrl;
    QString m_assetUrl;
    QString m_assetSha256;
    qint64 m_assetSize = 0;
    qreal m_progress = 0.0;
    QString m_stagedPath;

    QString m_installTarget;
    bool m_canAutoInstall = false;
    QString m_installHint;
};
