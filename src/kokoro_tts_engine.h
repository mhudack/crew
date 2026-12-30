#pragma once

#include <QByteArray>
#include <QObject>
#include <QPointer>
#include <QString>
#include <QStringList>
#include <QThread>

#include <atomic>
#include <cstdint>

class QNetworkAccessManager;
class QNetworkReply;

// Local on-device text-to-speech interface used by Voice in bridged mode,
// replacing the stateless Gemini TTS HTTPS path.
class LocalTts : public QObject {
    Q_OBJECT
public:
    using QObject::QObject;

    virtual void synthesize(int requestId, const QString &text, const QString &voiceName, float speed = 1.0f) = 0;
    virtual void cancel() = 0;

signals:
    void audioChunk(int requestId, const QByteArray &pcm24k);
    void finished(int requestId);
    void statusNotice(const QString &text);
    void failed(int requestId, const QString &reason);
};

// On-device Kokoro-82M INT8 TTS engine powered by sherpa-onnx v2.0.4 (Apache-2.0).
// Lazily downloads and caches the Kokoro v1.0 INT8 weights + lexicon (~148 MB total)
// on first use, and streams 24 kHz mono Int16 PCM chunks from a dedicated worker thread
// with instant barge-in cancellation.
class KokoroTtsEngine : public LocalTts {
    Q_OBJECT
public:
    explicit KokoroTtsEngine(const QString &cacheDir = {}, const QString &baseUrl = {}, QObject *parent = nullptr);
    ~KokoroTtsEngine() override;

    static bool available();
    static int speakerIdForVoice(const QString &voiceName);
    static QString normalizeText(const QString &raw);
    static QByteArray floatToPcm16(const float *samples, int count);
    static QString defaultCacheDir();
    static QString defaultBaseUrl();

    void synthesize(int requestId, const QString &text, const QString &voiceName, float speed = 1.0f) override;
    void cancel() override;

private:
    class Worker;

    void abortDownload();
    void ensureNextFile();
    void dispatchToWorker();

    QString m_cacheDir;
    QString m_baseUrl;
    QString m_modelPath;
    QString m_voicesPath;
    QString m_tokensPath;
    QString m_lexiconPath;

    QStringList m_pendingFiles;
    int m_lastProgressPct = -1;

    bool m_hasPending = false;
    int m_pendingReqId = 0;
    QString m_pendingText;
    int m_pendingSid = 18;
    float m_pendingSpeed = 1.0f;

    std::atomic<int> m_activeGen{0};

    QNetworkAccessManager *m_nam = nullptr;
    QPointer<QNetworkReply> m_reply;
    QThread m_workerThread;
    Worker *m_worker = nullptr;
};
