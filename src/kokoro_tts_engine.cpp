#include "kokoro_tts_engine.h"

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QHash>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QNetworkRequest>
#include <QRegularExpression>
#include <QStandardPaths>
#include <QUrl>

#include <algorithm>
#include <cmath>
#include <cstring>

#if CREW_HAS_KOKORO_TTS
#include "sherpa-onnx/c-api/c-api.h"
#endif

namespace {

constexpr const char *kDefaultHfBaseUrl =
    "https://huggingface.co/csukuangfj/kokoro-int8-multi-lang-v1_0/resolve/main/";
constexpr const char *kTokensFile = "tokens.txt";
constexpr const char *kLexiconFile = "lexicon-us-en.txt";
constexpr const char *kVoicesFile = "voices.bin";
constexpr const char *kModelFile = "model.int8.onnx";

QString numberUnder1000(int n) {
    static const char *kOnes[] = {
        "", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen",
        "seventeen", "eighteen", "nineteen",
    };
    static const char *kTens[] = {
        "", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
    };
    QStringList parts;
    if (n >= 100) {
        parts << QString::fromLatin1(kOnes[n / 100]) << QStringLiteral("hundred");
        n %= 100;
    }
    if (n >= 20) {
        parts << QString::fromLatin1(kTens[n / 10]);
        n %= 10;
    }
    if (n > 0)
        parts << QString::fromLatin1(kOnes[n]);
    return parts.join(' ');
}

QString integerToWords(qint64 n) {
    if (n == 0)
        return QStringLiteral("zero");
    if (n < 0)
        return QStringLiteral("minus ") + integerToWords(-n);
    if (n >= 1000000000LL) {
        QStringList digits;
        for (const QChar c : QString::number(n))
            digits << integerToWords(c.digitValue());
        return digits.join(' ');
    }
    QStringList parts;
    if (n >= 1000000) {
        parts << numberUnder1000(int(n / 1000000)) << QStringLiteral("million");
        n %= 1000000;
    }
    if (n >= 1000) {
        parts << numberUnder1000(int(n / 1000)) << QStringLiteral("thousand");
        n %= 1000;
    }
    if (n > 0)
        parts << numberUnder1000(int(n));
    return parts.join(' ');
}

QString spellLetters(const QString &word) {
    QStringList out;
    out.reserve(word.size());
    for (const QChar c : word)
        out << QString(c.toLower());
    return out.join(' ');
}

QString expandNumericToken(const QString &token) {
    // Decimal number like 3.14 or 0.5
    const int dot = token.indexOf('.');
    if (dot > 0 && dot + 1 < token.size()) {
        bool okInt = false;
        const qint64 whole = token.left(dot).toLongLong(&okInt);
        const QString frac = token.mid(dot + 1);
        bool allDigits = !frac.isEmpty();
        for (const QChar c : frac) {
            if (!c.isDigit()) {
                allDigits = false;
                break;
            }
        }
        if (okInt && allDigits) {
            QStringList fracWords;
            for (const QChar c : frac)
                fracWords << integerToWords(c.digitValue());
            return integerToWords(whole) + QStringLiteral(" point ") + fracWords.join(' ');
        }
    }
    bool ok = false;
    const qint64 val = token.toLongLong(&ok);
    if (ok)
        return integerToWords(val);
    return token;
}

} // namespace

class KokoroTtsEngine::Worker : public QObject {
    Q_OBJECT
public:
    explicit Worker(std::atomic<int> *cancelGen) : m_cancelGen(cancelGen) {}
    ~Worker() override { cleanup(); }

public slots:
    void synthesize(int generation, int requestId, const QString &modelPath, const QString &voicesPath,
                    const QString &tokensPath, const QString &lexiconPath, const QString &text,
                    int sid, float speed) {
        if (m_cancelGen->load(std::memory_order_acquire) != generation)
            return;
#if CREW_HAS_KOKORO_TTS
        if (!m_tts || m_loadedModelPath != modelPath || m_loadedLexiconPath != lexiconPath) {
            freeTts();
            const QByteArray modelBytes = QFile::encodeName(modelPath);
            const QByteArray voicesBytes = QFile::encodeName(voicesPath);
            const QByteArray tokensBytes = QFile::encodeName(tokensPath);
            const QByteArray lexiconBytes = QFile::encodeName(lexiconPath);

            SherpaOnnxOfflineTtsConfig cfg;
            std::memset(&cfg, 0, sizeof(cfg));
            cfg.model.kokoro.model = modelBytes.constData();
            cfg.model.kokoro.voices = voicesBytes.constData();
            cfg.model.kokoro.tokens = tokensBytes.constData();
            cfg.model.kokoro.lexicon = lexiconBytes.constData();
            cfg.model.kokoro.length_scale = 1.0f;
            cfg.model.num_threads = qBound(1, QThread::idealThreadCount(), 4);
            cfg.model.debug = 0;
            cfg.model.provider = "cpu";
            cfg.max_num_sentences = 1;
            cfg.silence_scale = 0.2f;

            m_tts = SherpaOnnxCreateOfflineTts(&cfg);
            if (!m_tts) {
                emit synthFailed(generation, requestId, QStringLiteral("Failed to load Kokoro TTS model."), true);
                return;
            }
            m_loadedModelPath = modelPath;
            m_loadedLexiconPath = lexiconPath;
        }

        if (m_cancelGen->load(std::memory_order_acquire) != generation)
            return;

        struct CallbackState {
            Worker *self = nullptr;
            int generation = 0;
            int requestId = 0;
            bool emittedAny = false;
        };
        CallbackState state{this, generation, requestId, false};

        auto cb = [](const float *samples, int32_t n, float /*progress*/, void *arg) -> int32_t {
            auto *st = static_cast<CallbackState *>(arg);
            if (st->self->m_cancelGen->load(std::memory_order_acquire) != st->generation)
                return 0;
            if (samples && n > 0) {
                st->emittedAny = true;
                emit st->self->chunkReady(st->generation, st->requestId, KokoroTtsEngine::floatToPcm16(samples, n));
            }
            return 1;
        };

        SherpaOnnxGenerationConfig genCfg;
        std::memset(&genCfg, 0, sizeof(genCfg));
        genCfg.sid = sid;
        genCfg.speed = speed > 0.0f ? speed : 1.0f;
        genCfg.silence_scale = 0.2f;

        const QByteArray utf8 = text.toUtf8();
        const SherpaOnnxGeneratedAudio *audio =
            SherpaOnnxOfflineTtsGenerateWithConfig(m_tts, utf8.constData(), &genCfg, cb, &state);
        if (audio) {
            if (!state.emittedAny && audio->samples && audio->n > 0
                && m_cancelGen->load(std::memory_order_acquire) == generation) {
                emit chunkReady(generation, requestId, KokoroTtsEngine::floatToPcm16(audio->samples, audio->n));
            }
            SherpaOnnxDestroyOfflineTtsGeneratedAudio(audio);
        }
        if (m_cancelGen->load(std::memory_order_acquire) == generation)
            emit synthFinished(generation, requestId);
#else
        Q_UNUSED(modelPath);
        Q_UNUSED(voicesPath);
        Q_UNUSED(tokensPath);
        Q_UNUSED(lexiconPath);
        Q_UNUSED(text);
        Q_UNUSED(sid);
        Q_UNUSED(speed);
        emit synthFailed(generation, requestId, QStringLiteral("Kokoro TTS was not compiled into this build."), false);
#endif
    }

    void cleanup() { freeTts(); }

signals:
    void chunkReady(int generation, int requestId, const QByteArray &pcm24k);
    void synthFinished(int generation, int requestId);
    void synthFailed(int generation, int requestId, const QString &reason, bool corruptModel);

private:
    void freeTts() {
#if CREW_HAS_KOKORO_TTS
        if (m_tts) {
            SherpaOnnxDestroyOfflineTts(m_tts);
            m_tts = nullptr;
        }
#endif
        m_loadedModelPath.clear();
        m_loadedLexiconPath.clear();
    }

    std::atomic<int> *m_cancelGen = nullptr;
#if CREW_HAS_KOKORO_TTS
    const SherpaOnnxOfflineTts *m_tts = nullptr;
#endif
    QString m_loadedModelPath;
    QString m_loadedLexiconPath;
};

KokoroTtsEngine::KokoroTtsEngine(const QString &cacheDir, const QString &baseUrl, QObject *parent)
    : LocalTts(parent),
      m_cacheDir(cacheDir.isEmpty() ? defaultCacheDir() : cacheDir),
      m_baseUrl(baseUrl.isEmpty() ? defaultBaseUrl() : baseUrl) {
    if (!m_baseUrl.endsWith('/'))
        m_baseUrl.append('/');
    m_worker = new Worker(&m_activeGen);
    m_worker->moveToThread(&m_workerThread);
    connect(&m_workerThread, &QThread::finished, m_worker, &QObject::deleteLater);
    connect(m_worker, &Worker::chunkReady, this, [this](int gen, int reqId, const QByteArray &pcm) {
        if (gen == m_activeGen.load(std::memory_order_acquire))
            emit audioChunk(reqId, pcm);
    });
    connect(m_worker, &Worker::synthFinished, this, [this](int gen, int reqId) {
        if (gen == m_activeGen.load(std::memory_order_acquire))
            emit finished(reqId);
    });
    connect(m_worker, &Worker::synthFailed, this, [this](int gen, int reqId, const QString &reason, bool corruptModel) {
        if (corruptModel) {
            if (!m_modelPath.isEmpty())
                QFile::remove(m_modelPath);
            if (!m_voicesPath.isEmpty())
                QFile::remove(m_voicesPath);
        }
        if (gen == m_activeGen.load(std::memory_order_acquire))
            emit failed(reqId, reason);
    });
    m_workerThread.setObjectName(QStringLiteral("KokoroTtsWorker"));
    m_workerThread.start();
}

KokoroTtsEngine::~KokoroTtsEngine() {
    abortDownload();
    m_hasPending = false;
    m_activeGen.fetch_add(1, std::memory_order_release);
    if (m_workerThread.isRunning()) {
        QMetaObject::invokeMethod(m_worker, &Worker::cleanup, Qt::BlockingQueuedConnection);
        m_workerThread.quit();
        m_workerThread.wait(3000);
    }
}

bool KokoroTtsEngine::available() {
#if CREW_HAS_KOKORO_TTS
    return true;
#else
    return false;
#endif
}

QString KokoroTtsEngine::defaultCacheDir() {
    if (const QString env = qEnvironmentVariable("CREW_KOKORO_DIR").trimmed(); !env.isEmpty())
        return env;
    return QStandardPaths::writableLocation(QStandardPaths::CacheLocation) + QStringLiteral("/kokoro-v1_0");
}

QString KokoroTtsEngine::defaultBaseUrl() {
    if (const QString env = qEnvironmentVariable("CREW_KOKORO_BASE_URL").trimmed(); !env.isEmpty())
        return env;
    return QString::fromLatin1(kDefaultHfBaseUrl);
}

int KokoroTtsEngine::speakerIdForVoice(const QString &voiceName) {
    static const QHash<QString, int> kMap = {
        // Crew's built-in voice names mapped to matching Kokoro v1.0 voices
        {QStringLiteral("puck"), 18},       // am_puck
        {QStringLiteral("kore"), 5},        // af_kore
        {QStringLiteral("aoede"), 1},       // af_aoede
        {QStringLiteral("fenrir"), 14},     // am_fenrir
        {QStringLiteral("charon"), 17},     // am_onyx
        {QStringLiteral("leda"), 3},        // af_heart
        {QStringLiteral("orus"), 11},       // am_adam
        {QStringLiteral("zephyr"), 10},     // af_sky
        // Direct Kokoro v1.0 speaker names
        {QStringLiteral("af_alloy"), 0},
        {QStringLiteral("af_aoede"), 1},
        {QStringLiteral("af_bella"), 2},
        {QStringLiteral("af_heart"), 3},
        {QStringLiteral("af_jessica"), 4},
        {QStringLiteral("af_kore"), 5},
        {QStringLiteral("af_nicole"), 6},
        {QStringLiteral("af_nova"), 7},
        {QStringLiteral("af_river"), 8},
        {QStringLiteral("af_sarah"), 9},
        {QStringLiteral("af_sky"), 10},
        {QStringLiteral("am_adam"), 11},
        {QStringLiteral("am_echo"), 12},
        {QStringLiteral("am_eric"), 13},
        {QStringLiteral("am_fenrir"), 14},
        {QStringLiteral("am_liam"), 15},
        {QStringLiteral("am_michael"), 16},
        {QStringLiteral("am_onyx"), 17},
        {QStringLiteral("am_puck"), 18},
        {QStringLiteral("am_santa"), 19},
        {QStringLiteral("bf_alice"), 20},
        {QStringLiteral("bf_emma"), 21},
        {QStringLiteral("bf_isabella"), 22},
        {QStringLiteral("bf_lily"), 23},
        {QStringLiteral("bm_daniel"), 24},
        {QStringLiteral("bm_fable"), 25},
        {QStringLiteral("bm_george"), 26},
        {QStringLiteral("bm_lewis"), 27},
    };
    const QString key = voiceName.trimmed().toLower();
    if (auto it = kMap.constFind(key); it != kMap.constEnd())
        return it.value();
    return 18; // am_puck
}

QString KokoroTtsEngine::normalizeText(const QString &raw) {
    QString s = raw;
    // Fenced code blocks -> brief spoken cue.
    static const QRegularExpression reFence(QStringLiteral("```[\\s\\S]*?```"));
    s.replace(reFence, QStringLiteral(" code block in chat "));
    // Markdown links [label](url) -> label.
    static const QRegularExpression reLink(QStringLiteral("\\[([^\\]]+)\\]\\([^)]+\\)"));
    s.replace(reLink, QStringLiteral("\\1"));
    // Strip markdown punctuation / inline code / headings.
    s.replace(QStringLiteral("**"), QString());
    s.replace(QStringLiteral("__"), QString());
    s.replace(QChar('`'), QString());
    s.replace(QChar('*'), QString());
    s.replace(QChar(0x2014), QStringLiteral(", ")); // em-dash
    s.replace(QChar(0x2013), QStringLiteral(", ")); // en-dash
    s.replace(QChar(0x2018), QChar('\''));
    s.replace(QChar(0x2019), QChar('\''));
    s.replace(QChar(0x201C), QString());
    s.replace(QChar(0x201D), QString());
    s.replace(QChar(0x2026), QStringLiteral("."));

    // Strip leading heading hashes / bullet dashes.
    static const QRegularExpression reHeading(QStringLiteral("(^|\\n)\\s*#{1,6}\\s+"));
    s.replace(reHeading, QStringLiteral("\\1"));
    static const QRegularExpression reBullet(QStringLiteral("(^|\\n)\\s*[-•]\\s+"));
    s.replace(reBullet, QStringLiteral("\\1"));

    // Common symbol & currency/percentage/version patterns.
    static const QRegularExpression rePercent(QStringLiteral("(\\d+(?:\\.\\d+)?)%"));
    s.replace(rePercent, QStringLiteral("\\1 percent"));
    static const QRegularExpression reDollars(QStringLiteral("\\$(\\d+(?:\\.\\d+)?)"));
    s.replace(reDollars, QStringLiteral("\\1 dollars"));
    static const QRegularExpression reHashNum(QStringLiteral("#(\\d+)"));
    s.replace(reHashNum, QStringLiteral("number \\1"));
    static const QRegularExpression reVersion(QStringLiteral("\\bv(\\d+(?:\\.\\d+)+)\\b"));
    s.replace(reVersion, QStringLiteral("version \\1"));

    s.replace(QChar('&'), QStringLiteral(" and "));
    s.replace(QChar('+'), QStringLiteral(" plus "));
    s.replace(QChar('='), QStringLiteral(" equals "));
    s.replace(QChar('_'), QChar(' '));
    s.replace(QChar('/'), QChar(' '));
    s.replace(QChar('\\'), QChar(' '));
    s.replace(QChar('\n'), QStringLiteral(". "));

    // Known developer / Crew terms (case-insensitive word match).
    static const QList<QPair<QString, QString>> kTerms = {
        {QStringLiteral("crewd"), QStringLiteral("crew d")},
        {QStringLiteral("fulldna"), QStringLiteral("full d n a")},
        {QStringLiteral("testflight"), QStringLiteral("test flight")},
        {QStringLiteral("github"), QStringLiteral("git hub")},
        {QStringLiteral("tinyasr"), QStringLiteral("tiny a s r")},
        {QStringLiteral("macos"), QStringLiteral("mac o s")},
        {QStringLiteral("ios"), QStringLiteral("eye o s")},
        {QStringLiteral("json"), QStringLiteral("jay son")},
        {QStringLiteral("sql"), QStringLiteral("sequel")},
        {QStringLiteral("oauth"), QStringLiteral("o auth")},
        {QStringLiteral("apns"), QStringLiteral("a p n s")},
        {QStringLiteral("onnx"), QStringLiteral("on nix")},
        {QStringLiteral("cmake"), QStringLiteral("c make")},
        {QStringLiteral("xcode"), QStringLiteral("x code")},
        {QStringLiteral("swiftui"), QStringLiteral("swift u i")},
        {QStringLiteral("cpp"), QStringLiteral("c plus plus")},
    };
    for (const auto &pair : kTerms) {
        const QRegularExpression re(QStringLiteral("\\b") + pair.first + QStringLiteral("\\b"),
                                    QRegularExpression::CaseInsensitiveOption);
        s.replace(re, pair.second);
    }

    // Split camelCase boundaries (e.g. "VoiceSession" -> "Voice Session", "HTTPServer" -> "HTTP Server").
    static const QRegularExpression reCamel1(QStringLiteral("([a-z])([A-Z])"));
    s.replace(reCamel1, QStringLiteral("\\1 \\2"));
    static const QRegularExpression reCamel2(QStringLiteral("([A-Z]+)([A-Z][a-z])"));
    s.replace(reCamel2, QStringLiteral("\\1 \\2"));

    // Split letter-digit boundaries (e.g. "Qt6" -> "Qt 6", "v2" -> "v 2").
    static const QRegularExpression reAlphaNum1(QStringLiteral("([A-Za-z])(\\d)"));
    s.replace(reAlphaNum1, QStringLiteral("\\1 \\2"));
    static const QRegularExpression reAlphaNum2(QStringLiteral("(\\d)([A-Za-z])"));
    s.replace(reAlphaNum2, QStringLiteral("\\1 \\2"));

    // Expand numbers (integers and decimals) into English words.
    static const QRegularExpression reNumber(QStringLiteral("\\b\\d+(?:\\.\\d+)?\\b"));
    QString expanded;
    expanded.reserve(s.size() + 32);
    qsizetype lastPos = 0;
    auto it = reNumber.globalMatch(s);
    while (it.hasNext()) {
        const auto m = it.next();
        expanded.append(s.mid(lastPos, m.capturedStart() - lastPos));
        expanded.append(expandNumericToken(m.captured(0)));
        lastPos = m.capturedEnd();
    }
    expanded.append(s.mid(lastPos));
    s = std::move(expanded);

    // Spell out short ALL-CAPS acronyms (2-4 letters) that aren't normal words.
    static const QSet<QString> kKeepCaps = {
        QStringLiteral("OK"), QStringLiteral("NO"), QStringLiteral("US"), QStringLiteral("AM"),
        QStringLiteral("PM"), QStringLiteral("GO"), QStringLiteral("TO"), QStringLiteral("IN"),
        QStringLiteral("ON"), QStringLiteral("OF"), QStringLiteral("OR"), QStringLiteral("IF"),
        QStringLiteral("IS"), QStringLiteral("IT"), QStringLiteral("AS"), QStringLiteral("AT"),
        QStringLiteral("BY"), QStringLiteral("DO"), QStringLiteral("UP"), QStringLiteral("SO"),
        QStringLiteral("ALL"), QStringLiteral("AND"), QStringLiteral("THE"), QStringLiteral("FOR"),
        QStringLiteral("NOT"), QStringLiteral("YES"), QStringLiteral("RAM"), QStringLiteral("APP"),
        QStringLiteral("MAC"), QStringLiteral("RUN"), QStringLiteral("FIX"), QStringLiteral("NEW"),
        QStringLiteral("SET"), QStringLiteral("GET"), QStringLiteral("ADD"), QStringLiteral("END"),
        QStringLiteral("MAX"), QStringLiteral("MIN"), QStringLiteral("LOG"), QStringLiteral("DEV"),
        QStringLiteral("DONE"), QStringLiteral("PASS"), QStringLiteral("FAIL"), QStringLiteral("INFO"),
        QStringLiteral("WARN"), QStringLiteral("TEST"), QStringLiteral("SYNC"), QStringLiteral("CHAT"),
    };
    static const QRegularExpression reAcronym(QStringLiteral("\\b([A-Z]{2,4})\\b"));
    QString spelled;
    spelled.reserve(s.size() + 32);
    lastPos = 0;
    auto acIt = reAcronym.globalMatch(s);
    while (acIt.hasNext()) {
        const auto m = acIt.next();
        const QString word = m.captured(1);
        spelled.append(s.mid(lastPos, m.capturedStart() - lastPos));
        if (kKeepCaps.contains(word))
            spelled.append(word.toLower());
        else
            spelled.append(spellLetters(word));
        lastPos = m.capturedEnd();
    }
    spelled.append(s.mid(lastPos));
    s = std::move(spelled);

    // Collapse repeated spaces and punctuation.
    static const QRegularExpression reSpaces(QStringLiteral("\\s+"));
    s.replace(reSpaces, QStringLiteral(" "));
    static const QRegularExpression reDoubleDot(QStringLiteral("\\.\\s*\\."));
    s.replace(reDoubleDot, QStringLiteral("."));
    return s.trimmed();
}

QByteArray KokoroTtsEngine::floatToPcm16(const float *samples, int count) {
    if (!samples || count <= 0)
        return {};
    QByteArray out(count * 2, Qt::Uninitialized);
    auto *dst = reinterpret_cast<int16_t *>(out.data());
    for (int i = 0; i < count; ++i) {
        const float clamped = std::clamp(samples[i], -1.0f, 1.0f);
        dst[i] = static_cast<int16_t>(std::lrintf(clamped * 32767.0f));
    }
    return out;
}

void KokoroTtsEngine::synthesize(int requestId, const QString &text, const QString &voiceName, float speed) {
    abortDownload();
    m_activeGen.fetch_add(1, std::memory_order_release);

    if (!available()) {
        emit failed(requestId, tr("Kokoro TTS wasn't built into this copy of Crew."));
        return;
    }

    const QString clean = normalizeText(text);
    if (clean.isEmpty()) {
        emit finished(requestId);
        return;
    }

    if (!QDir().mkpath(m_cacheDir)) {
        emit failed(requestId, tr("Couldn't create speech synthesis cache directory."));
        return;
    }

    m_tokensPath = QDir(m_cacheDir).filePath(QString::fromLatin1(kTokensFile));
    m_lexiconPath = QDir(m_cacheDir).filePath(QString::fromLatin1(kLexiconFile));
    m_voicesPath = QDir(m_cacheDir).filePath(QString::fromLatin1(kVoicesFile));
    m_modelPath = QDir(m_cacheDir).filePath(QString::fromLatin1(kModelFile));

    m_hasPending = true;
    m_pendingReqId = requestId;
    m_pendingText = clean;
    m_pendingSid = speakerIdForVoice(voiceName);
    m_pendingSpeed = speed > 0.0f ? speed : 1.0f;

    m_pendingFiles.clear();
    const QList<QPair<QString, QString>> files = {
        {QString::fromLatin1(kTokensFile), m_tokensPath},
        {QString::fromLatin1(kLexiconFile), m_lexiconPath},
        {QString::fromLatin1(kVoicesFile), m_voicesPath},
        {QString::fromLatin1(kModelFile), m_modelPath},
    };
    for (const auto &f : files) {
        if (!QFileInfo::exists(f.second) || QFileInfo(f.second).size() <= 0)
            m_pendingFiles << f.first;
    }

    if (m_pendingFiles.isEmpty()) {
        dispatchToWorker();
        return;
    }

    m_lastProgressPct = -1;
    emit statusNotice(tr("Downloading on-device Kokoro voice model (one-time, ~148 MB)…"));
    ensureNextFile();
}

void KokoroTtsEngine::cancel() {
    abortDownload();
    m_hasPending = false;
    m_activeGen.fetch_add(1, std::memory_order_release);
}

void KokoroTtsEngine::abortDownload() {
    m_pendingFiles.clear();
    if (!m_reply)
        return;
    QNetworkReply *reply = m_reply;
    m_reply = nullptr;
    reply->disconnect(this);
    reply->abort();
    reply->deleteLater();
}

void KokoroTtsEngine::ensureNextFile() {
    if (!m_hasPending)
        return;
    if (m_pendingFiles.isEmpty()) {
        dispatchToWorker();
        return;
    }

    const QString name = m_pendingFiles.takeFirst();
    const QString dstPath = QDir(m_cacheDir).filePath(name);
    const QString tmpPath = dstPath + QStringLiteral(".download");

    if (!m_nam)
        m_nam = new QNetworkAccessManager(this);

    QNetworkRequest req(QUrl(m_baseUrl + name));
    req.setAttribute(QNetworkRequest::RedirectPolicyAttribute, QNetworkRequest::NoLessSafeRedirectPolicy);
    req.setTransferTimeout(180000);

    auto *file = new QFile(tmpPath, this);
    if (!file->open(QIODevice::WriteOnly | QIODevice::Truncate)) {
        const QString err = file->errorString();
        const int reqId = m_pendingReqId;
        file->deleteLater();
        m_hasPending = false;
        emit failed(reqId, tr("Couldn't save voice model: %1").arg(err));
        return;
    }

    const int gen = m_activeGen.load(std::memory_order_acquire);
    const int reqId = m_pendingReqId;
    QNetworkReply *reply = m_nam->get(req);
    m_reply = reply;
    file->setParent(reply);

    connect(reply, &QNetworkReply::readyRead, this, [reply, file] {
        if (file->isOpen())
            file->write(reply->readAll());
    });
    connect(reply, &QNetworkReply::downloadProgress, this, [this, gen, name](qint64 got, qint64 total) {
        if (gen != m_activeGen.load(std::memory_order_acquire) || !m_hasPending || total <= 0
            || name != QLatin1String(kModelFile))
            return;
        const int pct = int((got * 100) / total);
        if (pct >= m_lastProgressPct + 25 && pct > 0 && pct < 100) {
            m_lastProgressPct = pct;
            emit statusNotice(tr("Downloading Kokoro voice model (%1%)…").arg(pct));
        }
    });
    connect(reply, &QNetworkReply::finished, this, [this, gen, reqId, reply, file, tmpPath, dstPath] {
        const bool current = (gen == m_activeGen.load(std::memory_order_acquire) && reply == m_reply);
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

        if (!current || !m_hasPending) {
            QFile::remove(tmpPath);
            return;
        }
        if (netErr != QNetworkReply::NoError || (status >= 400 && status != 0)) {
            QFile::remove(tmpPath);
            m_hasPending = false;
            emit failed(reqId, tr("Couldn't download Kokoro voice model: %1").arg(errStr));
            return;
        }
        QFile::remove(dstPath);
        if (!QFile::rename(tmpPath, dstPath)) {
            QFile::remove(tmpPath);
            m_hasPending = false;
            emit failed(reqId, tr("Couldn't save voice model into cache."));
            return;
        }
        ensureNextFile();
    });
}

void KokoroTtsEngine::dispatchToWorker() {
    if (!m_hasPending)
        return;
    m_hasPending = false;
    const int gen = m_activeGen.load(std::memory_order_acquire);
    const int reqId = m_pendingReqId;
    const QString text = m_pendingText;
    const int sid = m_pendingSid;
    const float speed = m_pendingSpeed;
    QMetaObject::invokeMethod(
        m_worker,
        [w = m_worker, gen, reqId, model = m_modelPath, voices = m_voicesPath,
         tokens = m_tokensPath, lexicon = m_lexiconPath, text, sid, speed] {
            w->synthesize(gen, reqId, model, voices, tokens, lexicon, text, sid, speed);
        },
        Qt::QueuedConnection);
}

#include "kokoro_tts_engine.moc"
