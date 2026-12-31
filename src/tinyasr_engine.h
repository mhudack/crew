#pragma once

#include <QByteArray>
#include <QJsonArray>
#include <QObject>
#include <QPointer>
#include <QString>
#include <QThread>

#include <cstdint>

class QNetworkAccessManager;
class QNetworkReply;

// Local on-device speech-to-text interface used by Voice in bridged mode,
// replacing the Gemini Live WebSocket STT path.
class LocalStt : public QObject {
    Q_OBJECT
public:
    using QObject::QObject;

    virtual void start(const QString &bcp47Language,
                       const QString &contextTitle,
                       const QString &contextDescription) = 0;
    virtual void updateContext(const QString &title, const QString &description) = 0;
    virtual void pushPcm(const QByteArray &pcm16) = 0;
    virtual void flush() = 0;
    virtual void stop() = 0;

signals:
    void ready();
    void partial(const QString &text);
    void committed(const QString &text);
    void endOfUtterance(double probability);
    void statusNotice(const QString &text);
    void failed(const QString &reason);
};

// On-device TinyASR engine (dkaraush/tinyasr + TelegramMessenger/TinyASR).
// Downloads and caches the ~32-38 MiB INT4 Zipformer pack + ~2 MiB Silero VAD
// on first use, and runs streaming VAD + transcription + end-of-turn detection
// on a dedicated worker thread.
class TinyAsrEngine : public LocalStt {
    Q_OBJECT
public:
    struct ModelPack {
        QString fileName; // e.g. "en-es-it-pt.tzf.gz"
        QString langCode; // e.g. "en"
    };

    explicit TinyAsrEngine(const QString &cacheDir = {}, const QString &baseUrl = {}, QObject *parent = nullptr);
    ~TinyAsrEngine() override;

    static bool available();
    static uint32_t libraryVersion();
    static ModelPack packForLanguage(const QString &bcp47);
    static QString joinWords(const QJsonArray &words);
    static bool gunzipFile(const QString &gzPath, const QString &dstPath, QString *error = nullptr);
    static QString defaultCacheDir();
    static QString defaultBaseUrl();

    void start(const QString &bcp47Language,
               const QString &contextTitle,
               const QString &contextDescription) override;
    void updateContext(const QString &title, const QString &description) override;
    void pushPcm(const QByteArray &pcm16) override;
    void flush() override;
    void stop() override;

private:
    class Worker;

    void abortDownload();
    void ensureNextFile();
    void openWorkerSession();

    QString m_cacheDir;
    QString m_baseUrl;
    QString m_langCode;
    QString m_asrPath;
    QString m_vadPath;
    QString m_contextTitle;
    QString m_contextDescription;
    QStringList m_pendingFiles;
    int m_lastProgressPct = -1;
    bool m_active = false;
    int m_generation = 0;

    QNetworkAccessManager *m_nam = nullptr;
    QPointer<QNetworkReply> m_reply;
    QThread m_workerThread;
    Worker *m_worker = nullptr;
};
