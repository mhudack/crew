#include "updater.h"

#include "config.h"

#include <QCoreApplication>
#include <QDesktopServices>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonDocument>
#include <QJsonObject>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QNetworkRequest>
#include <QProcess>
#include <QProcessEnvironment>
#include <QRegularExpression>
#include <QStandardPaths>
#include <QSysInfo>
#include <QTemporaryDir>

#include <array>
#include <cstdio>

#ifndef CREW_VERSION
#define CREW_VERSION "0.4.0"
#endif
#ifndef CREW_GIT_SHA
#define CREW_GIT_SHA ""
#endif
#ifndef CREW_BUILD_NUMBER
#define CREW_BUILD_NUMBER 0
#endif
#ifndef CREW_BUILD_CHANNEL
#define CREW_BUILD_CHANNEL "stable"
#endif

namespace {

constexpr qint64 maxDownloadBytes = 512LL * 1024 * 1024;
constexpr int edgeCheckIntervalMs = 5 * 60 * 1000;
constexpr int stableCheckIntervalMs = 4 * 60 * 60 * 1000;

bool allowedUpdateUrl(const QUrl &url) {
    if (!url.isValid())
        return false;
    if (url.scheme() == QLatin1String("https"))
        return !url.host().isEmpty();
    if (url.scheme() == QLatin1String("http")) {
        const QString h = url.host();
        return h == QLatin1String("127.0.0.1") || h == QLatin1String("localhost") || h == QLatin1String("::1");
    }
    return false;
}

bool validSha256Hex(const QString &hex) {
    static const QRegularExpression re(QStringLiteral("^[0-9a-fA-F]{64}$"));
    return re.match(hex).hasMatch();
}

std::array<int, 3> parseSemver(const QString &raw) {
    QString s = raw.trimmed();
    if (s.startsWith(QLatin1Char('v')) || s.startsWith(QLatin1Char('V')))
        s.remove(0, 1);
    const int dash = s.indexOf(QLatin1Char('-'));
    if (dash >= 0)
        s = s.left(dash);
    const int plus = s.indexOf(QLatin1Char('+'));
    if (plus >= 0)
        s = s.left(plus);
    const QStringList parts = s.split(QLatin1Char('.'));
    std::array<int, 3> out{0, 0, 0};
    for (int i = 0; i < 3 && i < parts.size(); ++i)
        out[i] = parts[i].toInt();
    return out;
}

QString normalizeChannel(const QString &raw) {
    const QString lowered = raw.trimmed().toLower();
    return lowered == QLatin1String("edge") ? QStringLiteral("edge") : QStringLiteral("stable");
}

QString formatVersionLabel(const QString &version, const QString &commit, int build, const QString &channel) {
    QString label = version.isEmpty() ? QStringLiteral("0.0.0") : version;
    QStringList extras;
    if (!commit.isEmpty())
        extras << commit.left(7);
    if (channel == QLatin1String("edge") && build > 0)
        extras << QStringLiteral("#%1").arg(build);
    if (!extras.isEmpty())
        label += QStringLiteral(" (%1)").arg(extras.join(QStringLiteral(" · ")));
    return label;
}

#ifdef Q_OS_MACOS
QString findEnclosingAppBundle(const QString &binaryDir) {
    QDir dir(binaryDir);
    while (true) {
        if (dir.dirName().endsWith(QLatin1String(".app"), Qt::CaseInsensitive))
            return dir.absolutePath();
        if (!dir.cdUp())
            break;
    }
    return {};
}
#endif

QString shellQuote(const QString &s) {
    QString escaped = s;
    escaped.replace(QLatin1Char('\''), QStringLiteral("'\\''"));
    return QLatin1Char('\'') + escaped + QLatin1Char('\'');
}

} // namespace

QString Updater::detectPlatformKey() {
    const QString arch = QSysInfo::currentCpuArchitecture().toLower();
    const bool arm64 = arch.contains(QLatin1String("arm64")) || arch.contains(QLatin1String("aarch64"));
#ifdef Q_OS_MACOS
    return arm64 ? QStringLiteral("macos-arm64") : QStringLiteral("macos-x86_64");
#else
    return arm64 ? QStringLiteral("linux-arm64") : QStringLiteral("linux-x86_64");
#endif
}

QString Updater::describePlatform(const QString &key) {
    if (key == QLatin1String("macos-arm64"))
        return QStringLiteral("macOS (Apple Silicon)");
    if (key == QLatin1String("macos-x86_64"))
        return QStringLiteral("macOS (Intel)");
    if (key == QLatin1String("linux-arm64"))
        return QStringLiteral("Linux (arm64)");
    if (key == QLatin1String("linux-x86_64"))
        return QStringLiteral("Linux (x86_64)");
    return key;
}

int Updater::compareSemver(const QString &a, const QString &b) {
    const auto va = parseSemver(a);
    const auto vb = parseSemver(b);
    for (int i = 0; i < 3; ++i) {
        if (va[i] != vb[i])
            return va[i] < vb[i] ? -1 : 1;
    }
    return 0;
}

Updater::Options Updater::fromEnvironment(ConfigStore *config) {
    Options options;
    options.config = config;
    options.currentVersion = QStringLiteral(CREW_VERSION);
    options.currentCommit = QStringLiteral(CREW_GIT_SHA);
    options.currentBuild = CREW_BUILD_NUMBER;
    options.buildChannel = normalizeChannel(QStringLiteral(CREW_BUILD_CHANNEL));
    options.platformKey = detectPlatformKey();
    const QString base = qEnvironmentVariable("CREW_UPDATE_URL").trimmed();
    if (!base.isEmpty()) {
        const QString trimmedBase = base.endsWith(QLatin1Char('/')) ? base.left(base.size() - 1) : base;
        options.stableManifestUrl = trimmedBase + QStringLiteral("/stable.json");
        options.edgeManifestUrl = trimmedBase + QStringLiteral("/edge.json");
    } else {
        options.stableManifestUrl =
            QStringLiteral("https://github.com/mhudack/crew/releases/latest/download/stable.json");
        options.edgeManifestUrl =
            QStringLiteral("https://github.com/mhudack/crew/releases/download/edge/edge.json");
    }
    options.cacheDir = QStandardPaths::writableLocation(QStandardPaths::GenericCacheLocation)
        + QStringLiteral("/crew/updates");
    options.autoSchedule = !qEnvironmentVariableIsSet("OMARCHY_LOOK_SCREENSHOT")
        && !qEnvironmentVariableIsSet("CREW_NO_AUTO_UPDATE");
    return options;
}

Updater::Updater(const Options &options, QObject *parent) : QObject(parent), m_options(options) {
    if (m_options.currentVersion.isEmpty())
        m_options.currentVersion = QStringLiteral(CREW_VERSION);
    if (m_options.buildChannel.isEmpty())
        m_options.buildChannel = normalizeChannel(QStringLiteral(CREW_BUILD_CHANNEL));
    if (m_options.platformKey.isEmpty())
        m_options.platformKey = detectPlatformKey();
    if (m_options.cacheDir.isEmpty()) {
        m_options.cacheDir = QStandardPaths::writableLocation(QStandardPaths::GenericCacheLocation)
            + QStringLiteral("/crew/updates");
    }

    if (m_options.config) {
        m_channel = m_options.config->updateChannel();
        m_autoCheck = m_options.config->autoCheckUpdates();
        connect(m_options.config, &ConfigStore::desktopChanged, this, &Updater::applyConfigFromStore);
    } else {
        m_channel = m_options.buildChannel;
        m_autoCheck = true;
    }

    detectInstallTarget();

    m_startupTimer.setSingleShot(true);
    m_startupTimer.setInterval(5000);
    connect(&m_startupTimer, &QTimer::timeout, this, [this] {
        if (m_autoCheck)
            check(false);
    });

    connect(&m_pollTimer, &QTimer::timeout, this, [this] {
        if (m_autoCheck)
            check(false);
    });

    if (m_options.autoSchedule && m_autoCheck && m_canAutoInstall && m_options.currentBuild > 0) {
        m_startupTimer.start();
        rescheduleTimer();
    }
}

Updater::~Updater() {
    abortActiveRequests();
}

QString Updater::currentLabel() const {
    return formatVersionLabel(m_options.currentVersion, m_options.currentCommit, m_options.currentBuild,
                              m_options.buildChannel);
}

QString Updater::availableLabel() const {
    if (m_availableVersion.isEmpty() && m_availableCommit.isEmpty())
        return {};
    return formatVersionLabel(m_availableVersion, m_availableCommit, m_availableBuild, m_channel);
}

bool Updater::updateAvailable() const {
    return m_state == QLatin1String("available") || m_state == QLatin1String("downloading")
        || m_state == QLatin1String("ready") || m_state == QLatin1String("installing");
}

void Updater::setChannel(const QString &channel) {
    const QString normalized = normalizeChannel(channel);
    if (normalized == m_channel)
        return;
    m_channel = normalized;
    if (m_options.config)
        m_options.config->setUpdateChannel(normalized);
    emit channelChanged();
    rescheduleTimer();
    if (m_options.autoSchedule)
        check(true);
}

void Updater::setAutoCheck(bool enabled) {
    if (enabled == m_autoCheck)
        return;
    m_autoCheck = enabled;
    if (m_options.config)
        m_options.config->setAutoCheckUpdates(enabled);
    emit autoCheckChanged();
    rescheduleTimer();
}

void Updater::applyConfigFromStore() {
    if (!m_options.config)
        return;
    const QString nextChannel = m_options.config->updateChannel();
    if (nextChannel != m_channel) {
        m_channel = nextChannel;
        emit channelChanged();
        rescheduleTimer();
    }
    const bool nextAuto = m_options.config->autoCheckUpdates();
    if (nextAuto != m_autoCheck) {
        m_autoCheck = nextAuto;
        emit autoCheckChanged();
        rescheduleTimer();
    }
}

void Updater::rescheduleTimer() {
    if (!m_options.autoSchedule || !m_autoCheck || !m_canAutoInstall || m_options.currentBuild <= 0) {
        m_startupTimer.stop();
        m_pollTimer.stop();
        return;
    }
    const int interval = m_channel == QLatin1String("edge") ? edgeCheckIntervalMs : stableCheckIntervalMs;
    if (m_pollTimer.interval() != interval || !m_pollTimer.isActive())
        m_pollTimer.start(interval);
}

void Updater::detectInstallTarget() {
    m_installTarget.clear();
    m_canAutoInstall = false;
    m_installHint.clear();

    if (!m_options.targetPathOverride.isEmpty()) {
        const QFileInfo info(m_options.targetPathOverride);
        const QFileInfo parentInfo(info.absolutePath());
        m_installTarget = info.absoluteFilePath();
        m_canAutoInstall = parentInfo.exists() && parentInfo.isWritable() && (!info.exists() || info.isWritable());
        if (!m_canAutoInstall)
            m_installHint = tr("Crew can't write to %1. Download the release manually.").arg(m_installTarget);
        return;
    }

#ifdef Q_OS_MACOS
    const QString bundle = findEnclosingAppBundle(QCoreApplication::applicationDirPath());
    if (bundle.isEmpty()) {
        m_installHint = tr("Download the release to update this build.");
        return;
    }
    if (bundle.contains(QLatin1String("/AppTranslocation/"))) {
        m_installHint = tr("Move Crew.app into Applications to enable one-click updates.");
        return;
    }
    const QFileInfo bundleInfo(bundle);
    const QFileInfo parentInfo(bundleInfo.absolutePath());
    if (!parentInfo.isWritable() || !bundleInfo.isWritable()) {
        m_installHint = tr("Move Crew.app to a writable Applications folder to enable one-click updates.");
        return;
    }
    m_installTarget = bundle;
    m_canAutoInstall = true;
#else
    const QString appImage = qEnvironmentVariable("APPIMAGE").trimmed();
    if (appImage.isEmpty()) {
        // Leave local dev builds (CREW_BUILD_NUMBER == 0) and distro/package-manager
        // installs alone — only self-contained AppImages auto-update in place.
        m_installHint = m_options.currentBuild == 0
            ? tr("Local build — updates are managed manually. Use the AppImage for in-app updates.")
            : tr("Updates are managed by your package manager. Use the AppImage for in-app updates.");
        return;
    }
    const QFileInfo info(appImage);
    const QFileInfo parentInfo(info.absolutePath());
    if (!info.exists() || !info.isWritable() || !parentInfo.isWritable()) {
        m_installHint = tr("This AppImage isn't writable. Download the release manually.");
        return;
    }
    m_installTarget = info.absoluteFilePath();
    m_canAutoInstall = true;
#endif
}

QUrl Updater::manifestUrlForChannel(const QString &channel) const {
    return QUrl(channel == QLatin1String("edge") ? m_options.edgeManifestUrl : m_options.stableManifestUrl);
}

bool Updater::isManifestNewer(const QString &manifestChannel, const QString &version, const QString &commit,
                              int build) const {
    const QString targetChannel = normalizeChannel(manifestChannel.isEmpty() ? m_channel : manifestChannel);
    const QString curCommit = m_options.currentCommit.left(7).toLower();
    const QString newCommit = commit.left(7).toLower();
    const int semverCmp = compareSemver(version, m_options.currentVersion);

    if (targetChannel == QLatin1String("edge")) {
        if (!newCommit.isEmpty() && !curCommit.isEmpty()) {
            if (newCommit == curCommit)
                return false;
            if (m_options.buildChannel == QLatin1String("edge") && m_options.currentBuild > 0 && build > 0)
                return build > m_options.currentBuild;
            return true;
        }
        if (m_options.currentBuild > 0 && build > 0)
            return build > m_options.currentBuild;
        return semverCmp > 0;
    }

    // Stable channel.
    if (semverCmp > 0)
        return true;
    if (semverCmp < 0)
        return m_options.buildChannel == QLatin1String("edge");
    if (m_options.buildChannel == QLatin1String("edge") && !newCommit.isEmpty() && newCommit != curCommit)
        return true;
    if (m_options.currentBuild > 0 && build > 0)
        return build > m_options.currentBuild;
    return false;
}

void Updater::setState(const QString &state, const QString &error) {
    if (m_state == state && m_error == error)
        return;
    m_state = state;
    m_error = error;
    emit stateChanged();
}

void Updater::abortActiveRequests() {
    if (m_checkReply) {
        m_checkReply->disconnect(this);
        m_checkReply->abort();
        m_checkReply->deleteLater();
        m_checkReply = nullptr;
    }
    if (m_downloadReply) {
        m_downloadReply->disconnect(this);
        m_downloadReply->abort();
        m_downloadReply->deleteLater();
        m_downloadReply = nullptr;
    }
    if (m_downloadFile) {
        m_downloadFile->cancelWriting();
        m_downloadFile.reset();
    }
    m_downloadHash.reset();
}

void Updater::check(bool userInitiated) {
    if (m_state == QLatin1String("downloading") || m_state == QLatin1String("installing"))
        return;
    const QUrl url = manifestUrlForChannel(m_channel);
    if (!allowedUpdateUrl(url)) {
        if (userInitiated)
            setState(QStringLiteral("error"), tr("Invalid update server URL."));
        return;
    }

    if (m_checkReply) {
        m_checkReply->disconnect(this);
        m_checkReply->abort();
        m_checkReply->deleteLater();
        m_checkReply = nullptr;
    }

    m_userInitiated = userInitiated;
    if (userInitiated || !updateAvailable())
        setState(QStringLiteral("checking"));

    if (!m_nam)
        m_nam = new QNetworkAccessManager(this);

    QNetworkRequest req(url);
    req.setAttribute(QNetworkRequest::RedirectPolicyAttribute, QNetworkRequest::NoLessSafeRedirectPolicy);
    req.setRawHeader("Accept", "application/json");
    req.setRawHeader("User-Agent", QByteArray("Crew/") + m_options.currentVersion.toUtf8());
    req.setTransferTimeout(15000);

    QNetworkReply *reply = m_nam->get(req);
    m_checkReply = reply;
    const QString checkedChannel = m_channel;

    connect(reply, &QNetworkReply::finished, this, [this, reply, checkedChannel] {
        reply->deleteLater();
        if (m_checkReply == reply)
            m_checkReply = nullptr;
        if (checkedChannel != m_channel)
            return;

        const int status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        if (reply->error() != QNetworkReply::NoError) {
            if (status == 404) {
                setState(QStringLiteral("upToDate"));
                return;
            }
            if (m_userInitiated)
                setState(QStringLiteral("error"), tr("Couldn't check for updates: %1").arg(reply->errorString()));
            else if (m_state == QLatin1String("checking"))
                setState(QStringLiteral("idle"));
            return;
        }

        QJsonParseError parseError;
        const QJsonDocument doc = QJsonDocument::fromJson(reply->readAll(), &parseError);
        if (parseError.error != QJsonParseError::NoError || !doc.isObject()) {
            if (m_userInitiated)
                setState(QStringLiteral("error"), tr("Update manifest wasn't valid JSON."));
            else if (m_state == QLatin1String("checking"))
                setState(QStringLiteral("idle"));
            return;
        }

        const QJsonObject obj = doc.object();
        const QString version = obj.value(QStringLiteral("version")).toString().trimmed();
        const QString commit = obj.value(QStringLiteral("commit")).toString().trimmed();
        const int build = obj.value(QStringLiteral("build")).toInt(0);
        const QString notes = obj.value(QStringLiteral("notes")).toString().trimmed();
        const QString releaseUrl = obj.value(QStringLiteral("releaseUrl")).toString().trimmed();
        const QString manifestChannel = obj.value(QStringLiteral("channel")).toString(checkedChannel);
        const QJsonObject assets = obj.value(QStringLiteral("assets")).toObject();
        const QJsonObject asset = assets.value(m_options.platformKey).toObject();

        if (!isManifestNewer(manifestChannel, version, commit, build)) {
            m_availableVersion.clear();
            m_availableCommit.clear();
            m_availableBuild = 0;
            m_releaseNotes.clear();
            m_releaseUrl = releaseUrl;
            m_assetUrl.clear();
            m_assetSha256.clear();
            m_assetSize = 0;
            m_stagedPath.clear();
            setState(QStringLiteral("upToDate"));
            return;
        }

        const QString assetUrl = asset.value(QStringLiteral("url")).toString().trimmed();
        const QString assetSha = asset.value(QStringLiteral("sha256")).toString().trimmed().toLower();
        const qint64 assetSize = asset.value(QStringLiteral("size")).toInteger(0);

        if (assetUrl.isEmpty() || !allowedUpdateUrl(QUrl(assetUrl))) {
            if (m_userInitiated)
                setState(QStringLiteral("error"), tr("No package for %1 in this release yet.").arg(platformLabel()));
            else if (m_state == QLatin1String("checking"))
                setState(QStringLiteral("idle"));
            return;
        }

        // Preserve already-staged file if this exact asset was already downloaded and verified.
        const bool sameStaged = !m_stagedPath.isEmpty() && QFileInfo::exists(m_stagedPath)
            && !assetSha.isEmpty() && assetSha == m_assetSha256;

        m_availableVersion = version;
        m_availableCommit = commit;
        m_availableBuild = build;
        m_releaseNotes = notes;
        m_releaseUrl = releaseUrl.isEmpty() ? assetUrl : releaseUrl;
        m_assetUrl = assetUrl;
        m_assetSha256 = assetSha;
        m_assetSize = assetSize;
        if (!sameStaged)
            m_stagedPath.clear();

        setState(sameStaged ? QStringLiteral("ready") : QStringLiteral("available"));
    });
}

void Updater::download() {
    startDownload(false);
}

void Updater::downloadAndInstall() {
    if (!m_canAutoInstall) {
        openReleasePage();
        return;
    }
    if (m_state == QLatin1String("ready") && !m_stagedPath.isEmpty() && QFileInfo::exists(m_stagedPath)) {
        installAndRestart();
        return;
    }
    startDownload(true);
}

void Updater::startDownload(bool installWhenReady) {
    if (m_state == QLatin1String("downloading") || m_state == QLatin1String("installing"))
        return;
    const QUrl url(m_assetUrl);
    if (!allowedUpdateUrl(url)) {
        setState(QStringLiteral("error"), tr("Invalid update download URL."));
        return;
    }
    if (!validSha256Hex(m_assetSha256)) {
        setState(QStringLiteral("error"), tr("Update manifest is missing a valid SHA-256 checksum."));
        return;
    }
    if (m_assetSize > maxDownloadBytes) {
        setState(QStringLiteral("error"), tr("Update archive is unexpectedly large."));
        return;
    }

    QDir().mkpath(m_options.cacheDir);
    const QString fileName = QFileInfo(url.path()).fileName().isEmpty()
        ? QStringLiteral("crew-update.bin")
        : QFileInfo(url.path()).fileName();
    const QString destPath = m_options.cacheDir + QLatin1Char('/') + fileName;

    auto file = std::make_unique<QSaveFile>(destPath);
    file->setDirectWriteFallback(false);
    if (!file->open(QIODevice::WriteOnly)) {
        setState(QStringLiteral("error"), tr("Couldn't write %1.").arg(destPath));
        return;
    }

    m_downloadFile = std::move(file);
    m_downloadHash = std::make_unique<QCryptographicHash>(QCryptographicHash::Sha256);
    m_installAfterDownload = installWhenReady;
    m_progress = 0.0;
    emit progressChanged();
    setState(QStringLiteral("downloading"));

    if (!m_nam)
        m_nam = new QNetworkAccessManager(this);

    QNetworkRequest req(url);
    req.setAttribute(QNetworkRequest::RedirectPolicyAttribute, QNetworkRequest::NoLessSafeRedirectPolicy);
    req.setRawHeader("User-Agent", QByteArray("Crew/") + m_options.currentVersion.toUtf8());
    req.setTransferTimeout(120000);

    QNetworkReply *reply = m_nam->get(req);
    m_downloadReply = reply;

    connect(reply, &QNetworkReply::readyRead, this, [this, reply] {
        if (!m_downloadFile || !m_downloadHash)
            return;
        const QByteArray chunk = reply->readAll();
        if (chunk.isEmpty())
            return;
        if (m_downloadFile->size() + chunk.size() > maxDownloadBytes) {
            reply->abort();
            return;
        }
        m_downloadFile->write(chunk);
        m_downloadHash->addData(chunk);
    });

    connect(reply, &QNetworkReply::downloadProgress, this, [this](qint64 received, qint64 total) {
        const qint64 denom = total > 0 ? total : m_assetSize;
        if (denom > 0) {
            m_progress = qBound(0.0, qreal(received) / qreal(denom), 1.0);
            emit progressChanged();
        }
    });

    connect(reply, &QNetworkReply::finished, this, [this, reply, destPath] {
        reply->deleteLater();
        if (m_downloadReply == reply)
            m_downloadReply = nullptr;

        if (reply->error() != QNetworkReply::NoError || !m_downloadFile || !m_downloadHash) {
            if (m_downloadFile) {
                m_downloadFile->cancelWriting();
                m_downloadFile.reset();
            }
            m_downloadHash.reset();
            setState(QStringLiteral("error"), tr("Couldn't download update: %1").arg(reply->errorString()));
            return;
        }

        const QByteArray tail = reply->readAll();
        if (!tail.isEmpty()) {
            m_downloadFile->write(tail);
            m_downloadHash->addData(tail);
        }

        const QString actualSha = QString::fromLatin1(m_downloadHash->result().toHex()).toLower();
        m_downloadHash.reset();

        if (actualSha != m_assetSha256) {
            m_downloadFile->cancelWriting();
            m_downloadFile.reset();
            setState(QStringLiteral("error"), tr("Update checksum didn't match; aborted."));
            return;
        }

        if (!m_downloadFile->commit()) {
            m_downloadFile.reset();
            setState(QStringLiteral("error"), tr("Couldn't save downloaded update."));
            return;
        }
        m_downloadFile.reset();

        m_stagedPath = destPath;
        m_progress = 1.0;
        emit progressChanged();
        setState(QStringLiteral("ready"));

        if (m_installAfterDownload)
            installAndRestart();
    });
}

void Updater::installAndRestart() {
    if (!m_canAutoInstall) {
        openReleasePage();
        return;
    }
    if (m_stagedPath.isEmpty() || !QFileInfo::exists(m_stagedPath)) {
        setState(QStringLiteral("error"), tr("No downloaded update to install."));
        return;
    }

    setState(QStringLiteral("installing"));
    if (!applyStagedUpdate())
        return;

    if (m_options.quitHandler)
        m_options.quitHandler();
    else if (m_options.relaunchAfterInstall)
        QCoreApplication::quit();
}

bool Updater::applyStagedUpdate() {
#ifdef Q_OS_MACOS
    return applyMacAppUpdate();
#else
    return applyLinuxAppImageUpdate();
#endif
}

bool Updater::applyMacAppUpdate() {
    const QString stagingRoot = m_options.cacheDir + QStringLiteral("/stage-")
        + QString::number(QCoreApplication::applicationPid());
    QDir(stagingRoot).removeRecursively();
    if (!QDir().mkpath(stagingRoot)) {
        setState(QStringLiteral("error"), tr("Couldn't create update staging folder."));
        return false;
    }

    // Extract Crew.app preserving symlinks, permissions, and signatures.
    QProcess ditto;
    ditto.start(QStringLiteral("/usr/bin/ditto"), {QStringLiteral("-x"), QStringLiteral("-k"), m_stagedPath, stagingRoot});
    if (!ditto.waitForFinished(60000) || ditto.exitCode() != 0) {
        QDir(stagingRoot).removeRecursively();
        setState(QStringLiteral("error"), tr("Couldn't unpack the update archive."));
        return false;
    }

    const QString stagedApp = stagingRoot + QStringLiteral("/Crew.app");
    if (!QFileInfo::exists(stagedApp + QStringLiteral("/Contents/MacOS/Crew"))) {
        QDir(stagingRoot).removeRecursively();
        setState(QStringLiteral("error"), tr("Update archive didn't contain Crew.app."));
        return false;
    }

    // Strip any quarantine attribute and verify signature before swapping.
    QProcess::execute(QStringLiteral("/usr/bin/xattr"), {QStringLiteral("-dr"), QStringLiteral("com.apple.quarantine"), stagedApp});
    QProcess verify;
    verify.start(QStringLiteral("/usr/bin/codesign"), {QStringLiteral("--verify"), QStringLiteral("--deep"), stagedApp});
    if (!verify.waitForFinished(30000) || verify.exitCode() != 0) {
        QDir(stagingRoot).removeRecursively();
        setState(QStringLiteral("error"), tr("Update signature verification failed."));
        return false;
    }

    const QString backupApp = m_installTarget + QStringLiteral(".previous");
    const qint64 pid = QCoreApplication::applicationPid();

    if (!m_options.relaunchAfterInstall) {
        // Direct swap for tests without spawning a detached relauncher.
        QDir(backupApp).removeRecursively();
        if (QFileInfo::exists(m_installTarget) && !QDir().rename(m_installTarget, backupApp)) {
            QDir(stagingRoot).removeRecursively();
            setState(QStringLiteral("error"), tr("Couldn't replace Crew.app."));
            return false;
        }
        if (!QDir().rename(stagedApp, m_installTarget)) {
            if (QFileInfo::exists(backupApp))
                QDir().rename(backupApp, m_installTarget);
            QDir(stagingRoot).removeRecursively();
            setState(QStringLiteral("error"), tr("Couldn't move updated Crew.app into place."));
            return false;
        }
        QDir(backupApp).removeRecursively();
        QDir(stagingRoot).removeRecursively();
        return true;
    }

    // Detached helper waits for this process to exit, atomically swaps the bundle,
    // rolls back on failure, and relaunches Crew.app (crewd keeps running).
    const QString script = QStringLiteral(
        "pid=%1; target=%2; staged=%3; backup=%4; stage_root=%5; "
        "i=0; while kill -0 \"$pid\" 2>/dev/null && [ \"$i\" -lt 100 ]; do sleep 0.1; i=$((i+1)); done; "
        "rm -rf \"$backup\"; "
        "if [ -e \"$target\" ]; then mv \"$target\" \"$backup\" || exit 1; fi; "
        "if mv \"$staged\" \"$target\"; then "
        "  rm -rf \"$backup\" \"$stage_root\"; "
        "  open -n \"$target\"; "
        "else "
        "  [ -e \"$backup\" ] && mv \"$backup\" \"$target\"; "
        "  rm -rf \"$stage_root\"; "
        "  exit 1; "
        "fi")
                               .arg(pid)
                               .arg(shellQuote(m_installTarget), shellQuote(stagedApp), shellQuote(backupApp),
                                    shellQuote(stagingRoot));

    if (!QProcess::startDetached(QStringLiteral("/bin/sh"), {QStringLiteral("-c"), script})) {
        QDir(stagingRoot).removeRecursively();
        setState(QStringLiteral("error"), tr("Couldn't launch the update installer."));
        return false;
    }
    return true;
}

QProcessEnvironment Updater::cleanedRelaunchEnvironment(const QProcessEnvironment &source) {
    QProcessEnvironment env = source;
    const QString oldAppDir = env.value(QStringLiteral("APPDIR"));
    if (!oldAppDir.isEmpty()) {
        const auto stripPrefix = [&oldAppDir](const QString &listVal) {
            QStringList kept;
            for (const QString &entry : listVal.split(QLatin1Char(':'), Qt::SkipEmptyParts)) {
                if (entry == oldAppDir || entry.startsWith(oldAppDir + QLatin1Char('/')))
                    continue;
                kept << entry;
            }
            return kept.join(QLatin1Char(':'));
        };
        for (const char *var : {"PATH", "LD_LIBRARY_PATH"}) {
            const QString key = QString::fromLatin1(var);
            if (!env.contains(key))
                continue;
            const QString cleaned = stripPrefix(env.value(key));
            if (cleaned.isEmpty())
                env.remove(key);
            else
                env.insert(key, cleaned);
        }
        for (const char *var : {"QT_PLUGIN_PATH", "QML2_IMPORT_PATH", "QML_IMPORT_PATH"}) {
            const QString key = QString::fromLatin1(var);
            const QString val = env.value(key);
            if (val == oldAppDir || val.startsWith(oldAppDir + QLatin1Char('/')))
                env.remove(key);
        }
    }
    env.remove(QStringLiteral("APPIMAGE"));
    env.remove(QStringLiteral("APPDIR"));
    env.remove(QStringLiteral("ARGV0"));
    env.remove(QStringLiteral("OWD"));
    return env;
}

bool Updater::applyLinuxAppImageUpdate() {
    const QFileInfo targetInfo(m_installTarget);
    const QString siblingTmp = targetInfo.absolutePath() + QStringLiteral("/.crew-update-%1.tmp")
                                   .arg(QCoreApplication::applicationPid());
    QFile::remove(siblingTmp);

    if (!QFile::copy(m_stagedPath, siblingTmp)) {
        setState(QStringLiteral("error"), tr("Couldn't stage the updated AppImage."));
        return false;
    }
    if (!QFile::setPermissions(siblingTmp,
                               QFileDevice::ReadOwner | QFileDevice::WriteOwner | QFileDevice::ExeOwner
                                   | QFileDevice::ReadGroup | QFileDevice::ExeGroup
                                   | QFileDevice::ReadOther | QFileDevice::ExeOther)) {
        QFile::remove(siblingTmp);
        setState(QStringLiteral("error"), tr("Couldn't mark the updated AppImage executable."));
        return false;
    }

    // POSIX rename() atomically replaces the target even while the old binary/AppImage is mapped.
    if (::rename(QFile::encodeName(siblingTmp).constData(), QFile::encodeName(m_installTarget).constData()) != 0) {
        QFile::remove(siblingTmp);
        setState(QStringLiteral("error"), tr("Couldn't replace %1.").arg(m_installTarget));
        return false;
    }

    QFile::remove(m_stagedPath);

    if (m_options.relaunchAfterInstall) {
        QProcess proc;
        proc.setProgram(m_installTarget);
        QProcessEnvironment env = cleanedRelaunchEnvironment(QProcessEnvironment::systemEnvironment());
        // If FUSE isn't accessible in this environment, extract-and-run so the AppImage still launches.
        const QFileInfo fuse(QStringLiteral("/dev/fuse"));
        if (!fuse.exists() || !fuse.isReadable() || !fuse.isWritable())
            env.insert(QStringLiteral("APPIMAGE_EXTRACT_AND_RUN"), QStringLiteral("1"));
        proc.setProcessEnvironment(env);
        if (!proc.startDetached()) {
            setState(QStringLiteral("error"), tr("Updated, but couldn't relaunch Crew automatically."));
            return false;
        }
    }
    return true;
}

void Updater::openReleasePage() const {
    const QUrl url(m_releaseUrl.isEmpty() ? QStringLiteral("https://github.com/mhudack/crew/releases") : m_releaseUrl);
    if (allowedUpdateUrl(url))
        QDesktopServices::openUrl(url);
}
