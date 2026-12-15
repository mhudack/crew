#pragma once

#include <QFileSystemWatcher>
#include <QJsonObject>
#include <QJsonValue>
#include <QObject>
#include <QPointer>
#include <QString>
#include <QTimer>

class SyncClient;

// Owns Crew's flat JSON configuration files (`config.json` for desktop and
// `ios.json` for iOS) in the config directory (`~/.config/crew` on Linux/Omarchy),
// watches them live so external edits by users or agents take effect immediately,
// and syncs both bidirectionally with the Crew Hub when signed in.
class ConfigStore : public QObject {
    Q_OBJECT
public:
    explicit ConfigStore(const QString &directory, QObject *parent = nullptr);

    QString directory() const { return m_directory; }
    QString desktopFile() const;
    QString iosFile() const;

    QJsonObject desktop() const { return m_desktop; }
    QJsonObject ios() const { return m_ios; }
    QJsonObject all() const;

    // Convenience typed accessors & setters for desktop settings UI.
    int fontSize() const;
    qreal scrollSpeed() const;
    QString tabs() const;
    QString voiceName() const;
    QString voiceLanguage() const;
    bool bargeIn() const;
    // The computer that keeps the Supervisor's history: a computer's id from
    // the synced list, or empty for this one.
    QString supervisorPrimary() const;
    QString supervisorAgent() const;
    QString supervisorModel() const;
    QString updateChannel() const;
    bool autoCheckUpdates() const;

    void setFontSize(int size);
    void setScrollSpeed(qreal speed);
    void setTabs(const QString &tabs);
    void setVoiceName(const QString &voice);
    void setVoiceLanguage(const QString &language);
    void setBargeIn(bool bargeIn);
    void setSupervisorPrimary(const QString &id);
    void setSupervisorAgent(const QString &agent);
    void setSupervisorModel(const QString &model);
    void setUpdateChannel(const QString &channel);
    void setAutoCheckUpdates(bool enabled);

    // Unified get/set entrypoint for CLI relay (`crewd --config`) and Supervisor tool.
    // Returns {ok, config?, value?, error?}.
    QJsonObject handleRequest(const QString &action, const QString &target, const QString &key = {},
                              const QJsonValue &value = {});

    // Connects bidirectional Hub config sync.
    void attachSync(SyncClient *sync);

signals:
    void desktopChanged();
    void iosChanged();

private:
    void migrateLegacyIfNeeded();
    void watchPaths();
    void reloadFromDisk();
    bool writeTarget(const QString &target, const QJsonObject &doc, bool pushToHub);
    void pushTargetToHub(const QString &target, const QJsonObject &doc);
    void applySyncedConfig();

    QString m_directory;
    QJsonObject m_desktop;
    QJsonObject m_ios;
    QFileSystemWatcher m_watcher;
    QTimer m_reloadDebounce;
    QPointer<SyncClient> m_sync;
};
