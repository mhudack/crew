#include "tinyasr_engine.h"

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonDocument>
#include <QJsonObject>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QNetworkRequest>
#include <QStandardPaths>
#include <QUrl>
#include <QVector>

#include <zlib.h>

#if CREW_HAS_TINYASR
#include "tinyasr.h"
#endif

#ifdef Q_OS_MACOS
#include <dispatch/dispatch.h>
#include <sys/sysctl.h>
#endif

namespace {

constexpr const char *kDefaultHfBaseUrl =
    "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/";
constexpr const char *kVadGzFile = "silero_vad.onnx.gz";
constexpr const char *kVadFile = "silero_vad.onnx";

#if CREW_HAS_TINYASR && defined(Q_OS_MACOS)
void gcdParallelFor(void *, size_t n, tinyasr_task task, void *ctx) {
    dispatch_apply_f(n, DISPATCH_APPLY_AUTO, ctx, task);
}

uint32_t applePerfCores() {
    uint32_t cores = 0;
    size_t len = sizeof(cores);
    if (sysctlbyname("hw.perflevel0.physicalcpu", &cores, &len, nullptr, 0) == 0 && cores > 0)
        return qMin<uint32_t>(cores, 4);
    return uint32_t(qBound(1, QThread::idealThreadCount(), 4));
}
#endif

QString unpackStem(const QString &gzFileName) {
    return gzFileName.endsWith(QLatin1String(".gz")) ? gzFileName.chopped(3) : gzFileName;
}

} // namespace

class TinyAsrEngine::Worker : public QObject {
    Q_OBJECT
public:
    ~Worker() override { cleanup(); }

public slots:
    void openSession(int generation, const QString &asrPath, const QString &vadPath,
                     const QString &langCode, const QString &title, const QString &description) {
        freeSession();
#if CREW_HAS_TINYASR
        if (!m_models || m_loadedAsrPath != asrPath || m_loadedVadPath != vadPath) {
            freeModels();
            char err[512] = {};
            const QByteArray asrBytes = QFile::encodeName(asrPath);
            const QByteArray vadBytes = QFile::encodeName(vadPath);
            m_models = tinyasr_load_file(asrBytes.constData(), vadBytes.constData(), err, sizeof(err));
            if (!m_models) {
                emit sessionFailed(generation,
                                   QString::fromUtf8(err[0] ? err : "Failed to load TinyASR model."),
                                   true);
                return;
            }
            m_loadedAsrPath = asrPath;
            m_loadedVadPath = vadPath;
#ifdef Q_OS_MACOS
            tinyasr_set_parallel_for(m_models, gcdParallelFor, nullptr, applePerfCores());
#else
            tinyasr_set_threads(m_models, uint32_t(qBound(1, QThread::idealThreadCount(), 4)));
#endif
        }

        char err[512] = {};
        const QByteArray langBytes = langCode.toUtf8();
        m_session = tinyasr_session_new(m_models, langBytes.constData(), nullptr, 0, 0, err, sizeof(err));
        if (!m_session) {
            emit sessionFailed(generation,
                               QString::fromUtf8(err[0] ? err : "Failed to start TinyASR session."),
                               false);
            return;
        }
        m_generation = generation;
        applyContext(title, description);
        emit sessionReady(generation);
#else
        Q_UNUSED(asrPath);
        Q_UNUSED(vadPath);
        Q_UNUSED(langCode);
        Q_UNUSED(title);
        Q_UNUSED(description);
        emit sessionFailed(generation, QStringLiteral("TinyASR was not compiled into this build."), false);
#endif
    }

    void setContext(int generation, const QString &title, const QString &description) {
        if (generation != m_generation)
            return;
        applyContext(title, description);
    }

    void pushAudio(int generation, const QVector<float> &samples) {
        if (generation != m_generation || samples.isEmpty())
            return;
#if CREW_HAS_TINYASR
        if (!m_session)
            return;
        const char *raw = tinyasr_session_push(m_session, samples.constData(), size_t(samples.size()));
        handleEvents(generation, raw);
#else
        Q_UNUSED(samples);
#endif
    }

    void flushSession(int generation) {
        if (generation != m_generation)
            return;
#if CREW_HAS_TINYASR
        if (!m_session)
            return;
        const char *raw = tinyasr_session_finish(m_session);
        handleEvents(generation, raw);
#endif
    }

    void closeSession(int generation) {
        if (generation < m_generation)
            return;
        m_generation = generation;
        freeSession();
    }

    void cleanup() {
        freeSession();
        freeModels();
    }

signals:
    void sessionReady(int generation);
    void sessionFailed(int generation, const QString &reason, bool corruptModel);
    void partialText(int generation, const QString &text);
    void committedText(int generation, const QString &text);
    void endOfUtterance(int generation, double probability);

private:
    void applyContext(const QString &title, const QString &description) {
#if CREW_HAS_TINYASR
        if (!m_session)
            return;
        const QByteArray t = title.toUtf8();
        const QByteArray d = description.toUtf8();
        tinyasr_session_set_context(m_session,
                                    t.isEmpty() ? nullptr : t.constData(),
                                    d.isEmpty() ? nullptr : d.constData(),
                                    nullptr,
                                    0.0f);
#else
        Q_UNUSED(title);
        Q_UNUSED(description);
#endif
    }

    void handleEvents(int generation, const char *rawJson) {
        if (!rawJson || !rawJson[0])
            return;
        const QJsonArray events = QJsonDocument::fromJson(QByteArray(rawJson)).array();
        for (const QJsonValue &val : events) {
            const QJsonObject ev = val.toObject();
            const QString type = ev.value(QLatin1String("type")).toString();
            if (type == QLatin1String("commit")) {
                const QString text = TinyAsrEngine::joinWords(ev.value(QLatin1String("words")).toArray());
                if (!text.isEmpty())
                    emit committedText(generation, text);
            } else if (type == QLatin1String("partial")) {
                QJsonArray combined = ev.value(QLatin1String("open")).toArray();
                for (const QJsonValue &w : ev.value(QLatin1String("tail")).toArray())
                    combined.append(w);
                emit partialText(generation, TinyAsrEngine::joinWords(combined));
            } else if (type == QLatin1String("eou")) {
                emit endOfUtterance(generation, ev.value(QLatin1String("p")).toDouble());
            }
        }
    }

    void freeSession() {
#if CREW_HAS_TINYASR
        if (m_session) {
            tinyasr_session_free(m_session);
            m_session = nullptr;
        }
#endif
    }

    void freeModels() {
#if CREW_HAS_TINYASR
        if (m_models) {
            tinyasr_free(m_models);
            m_models = nullptr;
        }
#endif
        m_loadedAsrPath.clear();
        m_loadedVadPath.clear();
    }

#if CREW_HAS_TINYASR
    tinyasr_models *m_models = nullptr;
    tinyasr_session *m_session = nullptr;
#endif
    QString m_loadedAsrPath;
    QString m_loadedVadPath;
    int m_generation = 0;
};

TinyAsrEngine::TinyAsrEngine(const QString &cacheDir, const QString &baseUrl, QObject *parent)
    : LocalStt(parent),
      m_cacheDir(cacheDir.isEmpty() ? defaultCacheDir() : cacheDir),
      m_baseUrl(baseUrl.isEmpty() ? defaultBaseUrl() : baseUrl) {
    if (!m_baseUrl.endsWith('/'))
        m_baseUrl.append('/');
    m_worker = new Worker();
    m_worker->moveToThread(&m_workerThread);
    connect(&m_workerThread, &QThread::finished, m_worker, &QObject::deleteLater);
    connect(m_worker, &Worker::sessionReady, this, [this](int gen) {
        if (gen == m_generation && m_active)
            emit ready();
    });
    connect(m_worker, &Worker::sessionFailed, this, [this](int gen, const QString &reason, bool corruptModel) {
        if (corruptModel) {
            // Remove corrupt/outdated cached files so the next attempt re-downloads cleanly.
            if (!m_asrPath.isEmpty())
                QFile::remove(m_asrPath);
            if (!m_vadPath.isEmpty())
                QFile::remove(m_vadPath);
        }
        if (gen == m_generation && m_active) {
            m_active = false;
            emit failed(reason);
        }
    });
    connect(m_worker, &Worker::partialText, this, [this](int gen, const QString &text) {
        if (gen == m_generation && m_active)
            emit partial(text);
    });
    connect(m_worker, &Worker::committedText, this, [this](int gen, const QString &text) {
        if (gen == m_generation && m_active)
            emit committed(text);
    });
    connect(m_worker, &Worker::endOfUtterance, this, [this](int gen, double p) {
        if (gen == m_generation && m_active)
            emit endOfUtterance(p);
    });
    m_workerThread.setObjectName(QStringLiteral("TinyAsrWorker"));
    m_workerThread.start();
}

TinyAsrEngine::~TinyAsrEngine() {
    abortDownload();
    m_active = false;
    ++m_generation;
    if (m_workerThread.isRunning()) {
        QMetaObject::invokeMethod(m_worker, &Worker::cleanup, Qt::BlockingQueuedConnection);
        m_workerThread.quit();
        m_workerThread.wait(3000);
    }
}

bool TinyAsrEngine::available() {
#if CREW_HAS_TINYASR
    return true;
#else
    return false;
#endif
}

uint32_t TinyAsrEngine::libraryVersion() {
#if CREW_HAS_TINYASR
    return tinyasr_version();
#else
    return 0;
#endif
}

QString TinyAsrEngine::defaultCacheDir() {
    if (const QString env = qEnvironmentVariable("CREW_TINYASR_DIR").trimmed(); !env.isEmpty())
        return env;
    return QStandardPaths::writableLocation(QStandardPaths::CacheLocation) + QStringLiteral("/tinyasr");
}

QString TinyAsrEngine::defaultBaseUrl() {
    if (const QString env = qEnvironmentVariable("CREW_TINYASR_BASE_URL").trimmed(); !env.isEmpty())
        return env;
    return QString::fromLatin1(kDefaultHfBaseUrl);
}

TinyAsrEngine::ModelPack TinyAsrEngine::packForLanguage(const QString &bcp47) {
    QString primary = bcp47.trimmed().toLower();
    primary.replace('_', '-');
    const int dash = primary.indexOf('-');
    const QString lang = dash > 0 ? primary.left(dash) : primary;

    if (lang == QLatin1String("en") || lang == QLatin1String("es")
        || lang == QLatin1String("it") || lang == QLatin1String("pt"))
        return {QStringLiteral("en-es-it-pt.tzf.gz"), lang};
    if (lang == QLatin1String("fr") || lang == QLatin1String("de"))
        return {QStringLiteral("fr-de.tzf.gz"), lang};
    if (lang == QLatin1String("nl") || lang == QLatin1String("sv")
        || lang == QLatin1String("da") || lang == QLatin1String("is")
        || lang == QLatin1String("af"))
        return {QStringLiteral("nl-sv-no-da-is-af.tzf.gz"), lang};
    if (lang == QLatin1String("nb") || lang == QLatin1String("no"))
        return {QStringLiteral("nl-sv-no-da-is-af.tzf.gz"), QStringLiteral("nb")};
    if (lang == QLatin1String("nn"))
        return {QStringLiteral("nl-sv-no-da-is-af.tzf.gz"), QStringLiteral("nn")};
    if (lang == QLatin1String("pl") || lang == QLatin1String("cs") || lang == QLatin1String("sk"))
        return {QStringLiteral("pl-cs-sk.tzf.gz"), lang};
    if (lang == QLatin1String("ru") || lang == QLatin1String("uk"))
        return {QStringLiteral("en-ru-uk.tzf.gz"), lang};
    if (lang == QLatin1String("tr") || lang == QLatin1String("az"))
        return {QStringLiteral("tr-az.tzf.gz"), lang};
    if (lang == QLatin1String("hu") || lang == QLatin1String("fi") || lang == QLatin1String("et"))
        return {QStringLiteral("hu-fi-et.tzf.gz"), lang};
    if (lang == QLatin1String("ro") || lang == QLatin1String("sq"))
        return {QStringLiteral("ro-sq.tzf.gz"), lang};
    if (lang == QLatin1String("bg") || lang == QLatin1String("sr")
        || lang == QLatin1String("hr") || lang == QLatin1String("bs")
        || lang == QLatin1String("sl") || lang == QLatin1String("mk"))
        return {QStringLiteral("bg-sr-hr-bs-sl-mk.tzf.gz"), lang};
    if (lang == QLatin1String("id") || lang == QLatin1String("ms"))
        return {QStringLiteral("id-ms.tzf.gz"), lang};
    if (lang == QLatin1String("hi") || lang == QLatin1String("mr") || lang == QLatin1String("ur"))
        return {QStringLiteral("hi-mr-ur.tzf.gz"), lang};
    if (lang == QLatin1String("ja"))
        return {QStringLiteral("ja.tzf.gz"), QStringLiteral("ja")};
    if (lang == QLatin1String("ko"))
        return {QStringLiteral("ko.tzf.gz"), QStringLiteral("ko")};
    if (lang == QLatin1String("zh"))
        return {QStringLiteral("zh.tzf.gz"), QStringLiteral("zh")};
    if (lang == QLatin1String("yue"))
        return {QStringLiteral("yue.tzf.gz"), QStringLiteral("yue")};
    if (lang == QLatin1String("ar"))
        return {QStringLiteral("ar.tzf.gz"), QStringLiteral("ar")};
    if (lang == QLatin1String("he"))
        return {QStringLiteral("he.tzf.gz"), QStringLiteral("he")};
    if (lang == QLatin1String("el"))
        return {QStringLiteral("el.tzf.gz"), QStringLiteral("el")};
    if (lang == QLatin1String("vi"))
        return {QStringLiteral("vi.tzf.gz"), QStringLiteral("vi")};
    if (lang == QLatin1String("fa"))
        return {QStringLiteral("fa.tzf.gz"), QStringLiteral("fa")};
    if (lang == QLatin1String("th") || lang == QLatin1String("lo"))
        return {QStringLiteral("th-lo.tzf.gz"), lang};
    if (lang == QLatin1String("lt") || lang == QLatin1String("lv"))
        return {QStringLiteral("lt-lv.tzf.gz"), lang};
    if (lang == QLatin1String("ka") || lang == QLatin1String("hy"))
        return {QStringLiteral("ka-hy.tzf.gz"), lang};
    if (lang == QLatin1String("kk") || lang == QLatin1String("ky"))
        return {QStringLiteral("kk-ky.tzf.gz"), lang};
    if (lang == QLatin1String("ta") || lang == QLatin1String("te")
        || lang == QLatin1String("kn") || lang == QLatin1String("ml"))
        return {QStringLiteral("ta-te-kn-ml.tzf.gz"), lang};
    if (lang == QLatin1String("bn"))
        return {QStringLiteral("bn.tzf.gz"), QStringLiteral("bn")};
    if (lang == QLatin1String("be"))
        return {QStringLiteral("be.tzf.gz"), QStringLiteral("be")};
    if (lang == QLatin1String("uz"))
        return {QStringLiteral("uz.tzf.gz"), QStringLiteral("uz")};
    if (lang == QLatin1String("am"))
        return {QStringLiteral("am.tzf.gz"), QStringLiteral("am")};
    if (lang == QLatin1String("mn"))
        return {QStringLiteral("mn.tzf.gz"), QStringLiteral("mn")};
    if (lang == QLatin1String("my"))
        return {QStringLiteral("my.tzf.gz"), QStringLiteral("my")};
    if (lang == QLatin1String("tg"))
        return {QStringLiteral("tg.tzf.gz"), QStringLiteral("tg")};
    if (lang == QLatin1String("tk"))
        return {QStringLiteral("tk.tzf.gz"), QStringLiteral("tk")};

    return {QStringLiteral("en-es-it-pt.tzf.gz"), QStringLiteral("en")};
}

QString TinyAsrEngine::joinWords(const QJsonArray &words) {
    QString out;
    for (const QJsonValue &val : words) {
        const QJsonObject obj = val.toObject();
        const QString text = obj.value(QLatin1String("text")).toString();
        if (text.isEmpty())
            continue;
        const bool join = obj.value(QLatin1String("join")).toBool();
        if (!out.isEmpty() && !join && !out.endsWith('\n'))
            out.append(' ');
        out.append(text);
    }
    return out;
}

bool TinyAsrEngine::gunzipFile(const QString &gzPath, const QString &dstPath, QString *error) {
    const QByteArray srcBytes = QFile::encodeName(gzPath);
    gzFile gz = gzopen(srcBytes.constData(), "rb");
    if (!gz) {
        if (error)
            *error = QStringLiteral("Couldn't open compressed model file.");
        return false;
    }

    const QString tmpPath = dstPath + QStringLiteral(".tmp");
    QFile out(tmpPath);
    if (!out.open(QIODevice::WriteOnly | QIODevice::Truncate)) {
        gzclose(gz);
        if (error)
            *error = QStringLiteral("Couldn't write model cache file: %1").arg(out.errorString());
        return false;
    }

    QByteArray buf(65536, Qt::Uninitialized);
    while (true) {
        const int n = gzread(gz, buf.data(), unsigned(buf.size()));
        if (n < 0) {
            int errnum = 0;
            const char *msg = gzerror(gz, &errnum);
            if (error)
                *error = QStringLiteral("Couldn't decompress model: %1").arg(QString::fromUtf8(msg ? msg : "zlib error"));
            out.close();
            QFile::remove(tmpPath);
            gzclose(gz);
            return false;
        }
        if (n == 0)
            break;
        if (out.write(buf.constData(), n) != n) {
            if (error)
                *error = QStringLiteral("Couldn't write model cache: %1").arg(out.errorString());
            out.close();
            QFile::remove(tmpPath);
            gzclose(gz);
            return false;
        }
    }

    const int closeRes = gzclose(gz);
    out.flush();
    out.close();
    if (closeRes != Z_OK) {
        QFile::remove(tmpPath);
        if (error)
            *error = QStringLiteral("Compressed speech model was truncated or corrupted.");
        return false;
    }

    QFile::remove(dstPath);
    if (!QFile::rename(tmpPath, dstPath)) {
        QFile::remove(tmpPath);
        if (error)
            *error = QStringLiteral("Couldn't move speech model into cache.");
        return false;
    }
    return true;
}

void TinyAsrEngine::start(const QString &bcp47Language,
                          const QString &contextTitle,
                          const QString &contextDescription) {
    abortDownload();
    const int gen = ++m_generation;
    m_active = true;
    m_contextTitle = contextTitle;
    m_contextDescription = contextDescription;

    if (!available()) {
        m_active = false;
        emit failed(tr("TinyASR wasn't built into this copy of Crew."));
        return;
    }

    if (!QDir().mkpath(m_cacheDir)) {
        m_active = false;
        emit failed(tr("Couldn't create speech model cache directory."));
        return;
    }

    const ModelPack pack = packForLanguage(bcp47Language);
    m_langCode = pack.langCode;
    m_vadPath = QDir(m_cacheDir).filePath(QString::fromLatin1(kVadFile));
    m_asrPath = QDir(m_cacheDir).filePath(unpackStem(pack.fileName));

    m_pendingFiles.clear();
    if (!QFileInfo::exists(m_vadPath) || QFileInfo(m_vadPath).size() <= 0)
        m_pendingFiles << QString::fromLatin1(kVadGzFile);
    if (!QFileInfo::exists(m_asrPath) || QFileInfo(m_asrPath).size() <= 0)
        m_pendingFiles << pack.fileName;

    if (m_pendingFiles.isEmpty()) {
        Q_UNUSED(gen);
        openWorkerSession();
        return;
    }

    m_lastProgressPct = -1;
    emit statusNotice(tr("Downloading on-device speech model (one-time, ~34 MB)…"));
    ensureNextFile();
}

void TinyAsrEngine::updateContext(const QString &title, const QString &description) {
    m_contextTitle = title;
    m_contextDescription = description;
    if (!m_active)
        return;
    const int gen = m_generation;
    QMetaObject::invokeMethod(
        m_worker, [w = m_worker, gen, title, description] { w->setContext(gen, title, description); },
        Qt::QueuedConnection);
}

void TinyAsrEngine::pushPcm(const QByteArray &pcm16) {
    if (!m_active || pcm16.size() < 2)
        return;
    const qsizetype count = pcm16.size() / 2;
    QVector<float> samples;
    samples.resize(count);
    const auto *src = reinterpret_cast<const int16_t *>(pcm16.constData());
    for (qsizetype i = 0; i < count; ++i)
        samples[i] = float(src[i]) / 32768.0f;
    const int gen = m_generation;
    QMetaObject::invokeMethod(
        m_worker, [w = m_worker, gen, samples = std::move(samples)] { w->pushAudio(gen, samples); },
        Qt::QueuedConnection);
}

void TinyAsrEngine::flush() {
    if (!m_active)
        return;
    const int gen = m_generation;
    QMetaObject::invokeMethod(
        m_worker, [w = m_worker, gen] { w->flushSession(gen); }, Qt::QueuedConnection);
}

void TinyAsrEngine::stop() {
    abortDownload();
    m_active = false;
    const int gen = ++m_generation;
    QMetaObject::invokeMethod(
        m_worker, [w = m_worker, gen] { w->closeSession(gen); }, Qt::QueuedConnection);
}

void TinyAsrEngine::abortDownload() {
    m_pendingFiles.clear();
    if (!m_reply)
        return;
    QNetworkReply *reply = m_reply;
    m_reply = nullptr;
    reply->disconnect(this);
    reply->abort();
    reply->deleteLater();
}

void TinyAsrEngine::ensureNextFile() {
    if (!m_active)
        return;
    if (m_pendingFiles.isEmpty()) {
        openWorkerSession();
        return;
    }

    const QString gzName = m_pendingFiles.takeFirst();
    const QString dstName = unpackStem(gzName);
    const QString gzPath = QDir(m_cacheDir).filePath(gzName + QStringLiteral(".download"));
    const QString dstPath = QDir(m_cacheDir).filePath(dstName);

    if (!m_nam)
        m_nam = new QNetworkAccessManager(this);

    const QUrl url(m_baseUrl + gzName);
    QNetworkRequest req(url);
    req.setAttribute(QNetworkRequest::RedirectPolicyAttribute, QNetworkRequest::NoLessSafeRedirectPolicy);
    req.setTransferTimeout(120000);

    auto *file = new QFile(gzPath, this);
    if (!file->open(QIODevice::WriteOnly | QIODevice::Truncate)) {
        const QString err = file->errorString();
        file->deleteLater();
        m_active = false;
        emit failed(tr("Couldn't save speech model: %1").arg(err));
        return;
    }

    const int gen = m_generation;
    QNetworkReply *reply = m_nam->get(req);
    m_reply = reply;
    file->setParent(reply);

    connect(reply, &QNetworkReply::readyRead, this, [reply, file] {
        if (file->isOpen())
            file->write(reply->readAll());
    });
    connect(reply, &QNetworkReply::downloadProgress, this, [this, gen, gzName](qint64 got, qint64 total) {
        if (gen != m_generation || !m_active || total <= 0 || gzName == QLatin1String(kVadGzFile))
            return;
        const int pct = int((got * 100) / total);
        if (pct >= m_lastProgressPct + 25 && pct > 0 && pct < 100) {
            m_lastProgressPct = pct;
            emit statusNotice(tr("Downloading speech model (%1%)…").arg(pct));
        }
    });
    connect(reply, &QNetworkReply::finished, this, [this, gen, reply, file, gzPath, dstPath] {
        const bool current = (gen == m_generation && reply == m_reply);
        if (reply == m_reply)
            m_reply = nullptr;
        if (file->isOpen()) {
            file->write(reply->readAll());
            file->flush();
            file->close();
        }
        const auto netErr = reply->error();
        const QString errStr = reply->errorString();
        const int status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        reply->deleteLater();

        if (!current || !m_active) {
            QFile::remove(gzPath);
            return;
        }
        if (netErr != QNetworkReply::NoError || (status >= 400 && status != 0)) {
            QFile::remove(gzPath);
            m_active = false;
            emit failed(tr("Couldn't download speech model: %1").arg(errStr));
            return;
        }
        QString unzipErr;
        const bool ok = gunzipFile(gzPath, dstPath, &unzipErr);
        QFile::remove(gzPath);
        if (!ok) {
            m_active = false;
            emit failed(unzipErr);
            return;
        }
        ensureNextFile();
    });
}

void TinyAsrEngine::openWorkerSession() {
    if (!m_active)
        return;
    const int gen = m_generation;
    QMetaObject::invokeMethod(
        m_worker,
        [w = m_worker, gen, asr = m_asrPath, vad = m_vadPath, lang = m_langCode,
         title = m_contextTitle, desc = m_contextDescription] {
            w->openSession(gen, asr, vad, lang, title, desc);
        },
        Qt::QueuedConnection);
}

#include "tinyasr_engine.moc"
