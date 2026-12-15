#include "config.h"

#include "sync.h"
#include "../crewd/config.h"

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonDocument>

namespace {

crewd::Value toCrewdValue(const QJsonValue &val) {
    const QByteArray bytes = QJsonDocument(QJsonObject{{QStringLiteral("v"), val}}).toJson(QJsonDocument::Compact);
    bool ok = false;
    const crewd::Value parsed = crewd::Value::fromJson(bytes.toStdString(), &ok);
    return ok && parsed.isMap() ? parsed["v"] : crewd::Value();
}

QJsonObject toJsonObject(const crewd::Value &val) {
    const std::string text = val.toJson();
    return QJsonDocument::fromJson(QByteArray::fromStdString(text)).object();
}

QJsonValue toJsonValue(const crewd::Value &val) {
    const crewd::Value wrapped = crewd::Value::map({{"v", val}});
    return QJsonDocument::fromJson(QByteArray::fromStdString(wrapped.toJson())).object().value(QStringLiteral("v"));
}

bool isEmptyConfig(const QJsonObject &obj) { return obj.isEmpty(); }

} // namespace

ConfigStore::ConfigStore(const QString &directory, QObject *parent) : QObject(parent), m_directory(directory) {
    QDir().mkpath(m_directory);
    migrateLegacyIfNeeded();

    m_desktop = toJsonObject(crewd::config::readFile(m_directory.toStdString(), "desktop"));
    m_ios = toJsonObject(crewd::config::readFile(m_directory.toStdString(), "ios"));

    // Materialize both flat files on disk if missing so agents and dotfiles tools
    // can immediately discover and inspect them.
    if (!QFileInfo::exists(desktopFile()))
        crewd::config::writeFile(m_directory.toStdString(), "desktop", toCrewdValue(m_desktop));
    if (!QFileInfo::exists(iosFile()))
        crewd::config::writeFile(m_directory.toStdString(), "ios", toCrewdValue(m_ios));

    m_reloadDebounce.setSingleShot(true);
    m_reloadDebounce.setInterval(50);
    connect(&m_reloadDebounce, &QTimer::timeout, this, &ConfigStore::reloadFromDisk);
    connect(&m_watcher, &QFileSystemWatcher::directoryChanged, this, [this] { m_reloadDebounce.start(); });
    connect(&m_watcher, &QFileSystemWatcher::fileChanged, this, [this] { m_reloadDebounce.start(); });
    watchPaths();
}

QString ConfigStore::desktopFile() const {
    return QString::fromStdString(crewd::config::filePath(m_directory.toStdString(), "desktop"));
}

QString ConfigStore::iosFile() const {
    return QString::fromStdString(crewd::config::filePath(m_directory.toStdString(), "ios"));
}

QJsonObject ConfigStore::all() const {
    return QJsonObject{{QStringLiteral("desktop"), m_desktop}, {QStringLiteral("ios"), m_ios}};
}

void ConfigStore::migrateLegacyIfNeeded() {
    if (QFileInfo::exists(desktopFile()))
        return;

    crewd::Value doc = crewd::config::defaults("desktop");
    bool migrated = false;

    // Pull fontSize from legacy window.json if present.
    QFile windowFile(m_directory + QStringLiteral("/window.json"));
    if (windowFile.open(QIODevice::ReadOnly)) {
        const QJsonObject win = QJsonDocument::fromJson(windowFile.readAll()).object();
        if (win.contains(QStringLiteral("fontSize"))) {
            const int size = qBound(9, win.value(QStringLiteral("fontSize")).toInt(14), 32);
            crewd::config::setKey("desktop", doc, "display.fontSize", crewd::Value(int64_t(size)));
            migrated = true;
        }
    }

    // Pull voice settings from legacy voice.json if present.
    QFile voiceFile(m_directory + QStringLiteral("/voice.json"));
    if (voiceFile.open(QIODevice::ReadOnly)) {
        const QJsonObject v = QJsonDocument::fromJson(voiceFile.readAll()).object();
        if (v.contains(QStringLiteral("voice")))
            migrated = crewd::config::setKey("desktop", doc, "voice.voice",
                                             crewd::Value(v.value(QStringLiteral("voice")).toString().toStdString()))
                || migrated;
        if (v.contains(QStringLiteral("language")))
            migrated = crewd::config::setKey("desktop", doc, "voice.language",
                                             crewd::Value(v.value(QStringLiteral("language")).toString().toStdString()))
                || migrated;
        if (v.contains(QStringLiteral("bargeIn")))
            migrated = crewd::config::setKey("desktop", doc, "voice.bargeIn",
                                             crewd::Value(v.value(QStringLiteral("bargeIn")).toBool()))
                || migrated;
    }

    if (migrated)
        crewd::config::writeFile(m_directory.toStdString(), "desktop", doc);
}

void ConfigStore::watchPaths() {
    const QStringList want{m_directory, desktopFile(), iosFile()};
    for (const QString &path : want) {
        if (QFileInfo::exists(path) && !m_watcher.directories().contains(path) && !m_watcher.files().contains(path))
            m_watcher.addPath(path);
    }
}

void ConfigStore::reloadFromDisk() {
    watchPaths();

    const QJsonObject nextDesktop = toJsonObject(crewd::config::readFile(m_directory.toStdString(), "desktop"));
    if (nextDesktop != m_desktop) {
        m_desktop = nextDesktop;
        emit desktopChanged();
        pushTargetToHub(QStringLiteral("desktop"), m_desktop);
    }

    const QJsonObject nextIos = toJsonObject(crewd::config::readFile(m_directory.toStdString(), "ios"));
    if (nextIos != m_ios) {
        m_ios = nextIos;
        emit iosChanged();
        pushTargetToHub(QStringLiteral("ios"), m_ios);
    }
}

bool ConfigStore::writeTarget(const QString &target, const QJsonObject &doc, bool pushToHub) {
    const std::string t = target.toStdString();
    const crewd::Value merged = crewd::config::mergeDefaults(t, toCrewdValue(doc));
    const QJsonObject normalized = toJsonObject(merged);
    if (!crewd::config::writeFile(m_directory.toStdString(), t, merged))
        return false;
    watchPaths();

    if (target == QLatin1String("ios")) {
        const bool changed = normalized != m_ios;
        m_ios = normalized;
        if (changed)
            emit iosChanged();
    } else {
        const bool changed = normalized != m_desktop;
        m_desktop = normalized;
        if (changed)
            emit desktopChanged();
    }
    if (pushToHub)
        pushTargetToHub(target, normalized);
    return true;
}

void ConfigStore::pushTargetToHub(const QString &target, const QJsonObject &doc) {
    if (!m_sync || !m_sync->isSignedIn())
        return;
    m_sync->mutateConfig([target, doc](const QJsonObject &current) {
        QJsonObject next = current;
        next.insert(target, doc);
        return next;
    });
}

void ConfigStore::attachSync(SyncClient *sync) {
    if (m_sync == sync)
        return;
    if (m_sync)
        disconnect(m_sync, nullptr, this, nullptr);
    m_sync = sync;
    if (!m_sync)
        return;
    connect(m_sync, &SyncClient::configChanged, this, &ConfigStore::applySyncedConfig);
    if (m_sync->hasConfig())
        applySyncedConfig();
}

void ConfigStore::applySyncedConfig() {
    if (!m_sync || !m_sync->hasConfig())
        return;
    const QJsonObject synced = m_sync->config();
    const QJsonObject remoteDesktop = synced.value(QStringLiteral("desktop")).toObject();
    const QJsonObject remoteIos = synced.value(QStringLiteral("ios")).toObject();

    // Brand-new Hub account with no config stored yet: seed it from our local dotfiles once.
    if (m_sync->configVersion() == 0 && isEmptyConfig(remoteDesktop) && isEmptyConfig(remoteIos)) {
        const QJsonObject localDesktop = m_desktop;
        const QJsonObject localIos = m_ios;
        m_sync->mutateConfig([localDesktop, localIos](const QJsonObject &current) {
            QJsonObject next = current;
            if (isEmptyConfig(next.value(QStringLiteral("desktop")).toObject()))
                next.insert(QStringLiteral("desktop"), localDesktop);
            if (isEmptyConfig(next.value(QStringLiteral("ios")).toObject()))
                next.insert(QStringLiteral("ios"), localIos);
            return next;
        });
        return;
    }

    if (!isEmptyConfig(remoteDesktop)) {
        const QJsonObject merged = toJsonObject(crewd::config::mergeDefaults("desktop", toCrewdValue(remoteDesktop)));
        if (merged != m_desktop)
            writeTarget(QStringLiteral("desktop"), merged, false);
    }
    if (!isEmptyConfig(remoteIos)) {
        const QJsonObject merged = toJsonObject(crewd::config::mergeDefaults("ios", toCrewdValue(remoteIos)));
        if (merged != m_ios)
            writeTarget(QStringLiteral("ios"), merged, false);
    }
}

int ConfigStore::fontSize() const {
    return qBound(9, m_desktop.value(QStringLiteral("display")).toObject().value(QStringLiteral("fontSize")).toInt(14),
                  32);
}

qreal ConfigStore::scrollSpeed() const {
    return qBound(0.25,
                  m_desktop.value(QStringLiteral("display")).toObject().value(QStringLiteral("scrollSpeed")).toDouble(1.0),
                  5.0);
}

QString ConfigStore::tabs() const {
    const std::string raw =
        m_desktop.value(QStringLiteral("display")).toObject().value(QStringLiteral("tabs")).toString().toStdString();
    const std::string canonical = crewd::config::canonicalTabs(raw);
    return canonical.empty() ? QStringLiteral("vertical") : QString::fromStdString(canonical);
}

QString ConfigStore::voiceName() const {
    const std::string raw =
        m_desktop.value(QStringLiteral("voice")).toObject().value(QStringLiteral("voice")).toString().toStdString();
    const std::string canonical = crewd::config::canonicalVoice(raw);
    return canonical.empty() ? QStringLiteral("Puck") : QString::fromStdString(canonical);
}

QString ConfigStore::voiceLanguage() const {
    const QString code =
        m_desktop.value(QStringLiteral("voice")).toObject().value(QStringLiteral("language")).toString().trimmed();
    return crewd::config::validLanguage(code.toStdString()) ? code : QString();
}

bool ConfigStore::bargeIn() const {
    return m_desktop.value(QStringLiteral("voice")).toObject().value(QStringLiteral("bargeIn")).toBool(false);
}

QString ConfigStore::supervisorPrimary() const {
    return m_desktop.value(QStringLiteral("supervisor")).toObject().value(QStringLiteral("primary")).toString();
}

QString ConfigStore::supervisorAgent() const {
    const std::string raw =
        m_desktop.value(QStringLiteral("supervisor")).toObject().value(QStringLiteral("agent")).toString().toStdString();
    const std::string canonical = crewd::config::canonicalSupervisorAgent(raw);
    return canonical.empty() ? QStringLiteral("claude") : QString::fromStdString(canonical);
}

QString ConfigStore::supervisorModel() const {
    return m_desktop.value(QStringLiteral("supervisor")).toObject().value(QStringLiteral("model")).toString().trimmed();
}

QString ConfigStore::updateChannel() const {
    const std::string raw =
        m_desktop.value(QStringLiteral("updates")).toObject().value(QStringLiteral("channel")).toString().toStdString();
    const std::string canonical = crewd::config::canonicalUpdateChannel(raw);
    return canonical.empty() ? QStringLiteral("stable") : QString::fromStdString(canonical);
}

bool ConfigStore::autoCheckUpdates() const {
    return m_desktop.value(QStringLiteral("updates")).toObject().value(QStringLiteral("autoCheck")).toBool(true);
}

void ConfigStore::setFontSize(int size) {
    handleRequest(QStringLiteral("set"), QStringLiteral("desktop"), QStringLiteral("display.fontSize"),
                  qBound(9, size, 32));
}

void ConfigStore::setScrollSpeed(qreal speed) {
    handleRequest(QStringLiteral("set"), QStringLiteral("desktop"), QStringLiteral("display.scrollSpeed"),
                  qBound(0.25, speed, 5.0));
}

void ConfigStore::setTabs(const QString &tabs) {
    handleRequest(QStringLiteral("set"), QStringLiteral("desktop"), QStringLiteral("display.tabs"), tabs);
}

void ConfigStore::setVoiceName(const QString &voice) {
    handleRequest(QStringLiteral("set"), QStringLiteral("desktop"), QStringLiteral("voice.voice"), voice);
}

void ConfigStore::setVoiceLanguage(const QString &language) {
    handleRequest(QStringLiteral("set"), QStringLiteral("desktop"), QStringLiteral("voice.language"), language);
}

void ConfigStore::setBargeIn(bool bargeIn) {
    handleRequest(QStringLiteral("set"), QStringLiteral("desktop"), QStringLiteral("voice.bargeIn"), bargeIn);
}

// The phone keeps its history on the same computer.
void ConfigStore::setSupervisorPrimary(const QString &id) {
    handleRequest(QStringLiteral("set"), QStringLiteral("desktop"), QStringLiteral("supervisor.primary"), id);
    if (!id.isEmpty())
        handleRequest(QStringLiteral("set"), QStringLiteral("ios"), QStringLiteral("supervisor.primary"), id);
}

void ConfigStore::setSupervisorAgent(const QString &agent) {
    handleRequest(QStringLiteral("set"), QStringLiteral("desktop"), QStringLiteral("supervisor.agent"), agent);
    handleRequest(QStringLiteral("set"), QStringLiteral("ios"), QStringLiteral("supervisor.agent"), agent);
}

void ConfigStore::setSupervisorModel(const QString &model) {
    handleRequest(QStringLiteral("set"), QStringLiteral("desktop"), QStringLiteral("supervisor.model"), model.trimmed());
    handleRequest(QStringLiteral("set"), QStringLiteral("ios"), QStringLiteral("supervisor.model"), model.trimmed());
}

void ConfigStore::setUpdateChannel(const QString &channel) {
    handleRequest(QStringLiteral("set"), QStringLiteral("desktop"), QStringLiteral("updates.channel"), channel);
}

void ConfigStore::setAutoCheckUpdates(bool enabled) {
    handleRequest(QStringLiteral("set"), QStringLiteral("desktop"), QStringLiteral("updates.autoCheck"), enabled);
}

QJsonObject ConfigStore::handleRequest(const QString &action, const QString &target, const QString &key,
                                       const QJsonValue &value) {
    if (action == QLatin1String("get")) {
        if (target.isEmpty() || target == QLatin1String("all"))
            return QJsonObject{{QStringLiteral("ok"), true}, {QStringLiteral("config"), all()}};
        if (target != QLatin1String("desktop") && target != QLatin1String("ios"))
            return QJsonObject{{QStringLiteral("ok"), false},
                               {QStringLiteral("error"), QStringLiteral("target must be 'desktop', 'ios', or 'all'")}};
        const QJsonObject &doc = target == QLatin1String("ios") ? m_ios : m_desktop;
        if (!key.isEmpty()) {
            crewd::Value found;
            if (!crewd::config::getKey(toCrewdValue(doc), key.toStdString(), &found))
                return QJsonObject{{QStringLiteral("ok"), false},
                                   {QStringLiteral("error"),
                                    QStringLiteral("no key '%1' in %2 config").arg(key, target)}};
            return QJsonObject{{QStringLiteral("ok"), true}, {QStringLiteral("value"), toJsonValue(found)}};
        }
        return QJsonObject{{QStringLiteral("ok"), true}, {QStringLiteral("config"), doc}};
    }

    if (action == QLatin1String("set")) {
        if (target != QLatin1String("desktop") && target != QLatin1String("ios"))
            return QJsonObject{{QStringLiteral("ok"), false},
                               {QStringLiteral("error"), QStringLiteral("target must be 'desktop' or 'ios'")}};
        if (key.isEmpty())
            return QJsonObject{{QStringLiteral("ok"), false}, {QStringLiteral("error"), QStringLiteral("key is required")}};
        crewd::Value doc = toCrewdValue(target == QLatin1String("ios") ? m_ios : m_desktop);
        std::string error;
        if (!crewd::config::setKey(target.toStdString(), doc, key.toStdString(), toCrewdValue(value), &error))
            return QJsonObject{{QStringLiteral("ok"), false},
                               {QStringLiteral("error"), QString::fromStdString(error)}};
        const QJsonObject updated = toJsonObject(doc);
        if (!writeTarget(target, updated, true))
            return QJsonObject{{QStringLiteral("ok"), false},
                               {QStringLiteral("error"), QStringLiteral("couldn't write %1 config").arg(target)}};
        return QJsonObject{{QStringLiteral("ok"), true},
                           {QStringLiteral("config"), target == QLatin1String("ios") ? m_ios : m_desktop}};
    }

    return QJsonObject{{QStringLiteral("ok"), false},
                       {QStringLiteral("error"), QStringLiteral("unknown config action '%1'").arg(action)}};
}
