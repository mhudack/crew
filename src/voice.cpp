#include "voice.h"
#include "kokoro_tts_engine.h"
#include "tinyasr_engine.h"

#include <algorithm>
#include <utility>

#include <QCoreApplication>
#include <QDateTime>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QLocale>
#include <QJsonDocument>
#include <QLoggingCategory>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QNetworkRequest>
#include <QRegularExpression>
#include <QSaveFile>
#include <QStandardPaths>
#include <QWebSocket>
#include <memory>

#if QT_VERSION >= QT_VERSION_CHECK(6, 5, 0)
#if QT_CONFIG(permissions)
#include <QPermissions>
#endif
#endif

#include "config.h"
#include "voiceaudio.h"

// QT_LOGGING_RULES=crew.voice.debug=true shows the conversation and the
// tools it calls; never the key.
Q_LOGGING_CATEGORY(voiceLog, "crew.voice", QtInfoMsg)

namespace {

qint64 now() { return QDateTime::currentMSecsSinceEpoch(); }

constexpr int transcriptLimit = 200;
constexpr int bridgedSettleMs = 250;
constexpr int bridgedSettleFastMs = 60;

bool isAbbreviationBoundary(const QString &segment) {
    const QString low = segment.trimmed().toLower();
    if (low.size() < 12)
        return true;
    static const char *const abbrevs[] = {"mr.", "mrs.", "ms.", "dr.", "st.", "vs.", "e.g.", "i.e.", "etc."};
    for (const char *abbr : abbrevs) {
        const QLatin1String a(abbr);
        if (low.endsWith(a) && (low.size() == a.size() || !low[low.size() - a.size() - 1].isLetterOrNumber()))
            return true;
    }
    return false;
}

// Extracts complete sentences from a streaming reply (or the remainder on final)
// so stateless TTS can start speaking sentence 1 while later sentences still stream.
QStringList takeSpeakableSentences(const QString &fullText, qsizetype &consumed, bool isFinal) {
    QStringList out;
    if (consumed > fullText.size())
        consumed = fullText.size();
    if (isFinal) {
        const QString rest = fullText.mid(consumed).trimmed();
        consumed = fullText.size();
        if (!rest.isEmpty())
            out << rest;
        return out;
    }
    qsizetype pos = consumed;
    for (qsizetype i = consumed; i < fullText.size(); ++i) {
        const QChar ch = fullText[i];
        bool split = false;
        if (ch == '\n') {
            split = (i > pos) && !fullText.mid(pos, i - pos).trimmed().isEmpty()
                    && fullText.mid(pos, i - pos).trimmed().size() >= 12;
        } else if ((ch == '.' || ch == '!' || ch == '?') && i + 1 < fullText.size() && fullText[i + 1].isSpace()) {
            const QString candidate = fullText.mid(pos, i + 1 - pos).trimmed();
            split = !candidate.isEmpty() && (ch != '.' || !isAbbreviationBoundary(candidate));
        }
        if (split) {
            qsizetype end = i + 1;
            while (end < fullText.size() && fullText[end].isSpace())
                ++end;
            const QString sentence = fullText.mid(pos, end - pos).trimmed();
            if (!sentence.isEmpty())
                out << sentence;
            pos = end;
            i = end - 1;
        }
    }
    consumed = pos;
    return out;
}

QByteArray extractPcmBytes(const QString &mimeType, const QByteArray &raw) {
    if (raw.isEmpty())
        return {};
    const QString low = mimeType.toLower();
    if (low.startsWith(QLatin1String("audio/pcm")) || low.startsWith(QLatin1String("audio/l16")))
        return raw;
    if (low.startsWith(QLatin1String("audio/wav"))
        || (raw.size() >= 12 && raw.startsWith("RIFF") && raw.mid(8, 4) == "WAVE")) {
        const qsizetype dataPos = raw.indexOf("data", 12);
        if (dataPos >= 12 && dataPos + 8 <= raw.size())
            return raw.mid(dataPos + 8);
        return raw.size() > 44 ? raw.mid(44) : QByteArray();
    }
    return {};
}

bool validLanguage(const QString &code) {
    static const QRegularExpression withCountry("^[a-z]{2,3}-[A-Z]{2}$");
    return withCountry.match(code).hasMatch();
}

// The ones Gemini Live speaks, and Danish, Crew's other language.
const char *const spokenLanguages[] = {
    "ar-EG", "bn-IN", "da-DK", "de-DE", "en-AU", "en-GB", "en-IN", "en-US", "es-ES", "es-US",
    "fi-FI", "fr-CA", "fr-FR", "gu-IN", "hi-IN", "id-ID", "it-IT", "ja-JP", "kn-IN", "ko-KR",
    "ml-IN", "mr-IN", "nb-NO", "nl-NL", "pl-PL", "pt-BR", "ru-RU", "sv-SE", "ta-IN", "te-IN",
    "th-TH", "tr-TR", "uk-UA", "vi-VN", "zh-CN",
};

} // namespace

Voice::Options Voice::fromEnvironment() {
    Options options;
    options.url = QUrl(qEnvironmentVariable(
        "CREW_VOICE_URL",
        QStringLiteral("wss://generativelanguage.googleapis.com/ws/"
                       "google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")));
    options.textUrl = QUrl(qEnvironmentVariable(
        "CREW_TEXT_URL",
        QStringLiteral("https://generativelanguage.googleapis.com/v1beta/models/"
                       "gemini-3.5-flash-lite:streamGenerateContent?alt=sse")));
    options.ttsUrl = QUrl(qEnvironmentVariable(
        "CREW_TTS_URL",
        QStringLiteral("https://generativelanguage.googleapis.com/v1beta/models/"
                       "gemini-3.8-flash-lite-tts:streamGenerateContent?alt=sse")));
    const QString folder = QStandardPaths::writableLocation(QStandardPaths::GenericConfigLocation) + "/crew";
    options.keyFile = folder + "/gemini.env";
    options.settingsFile = folder + "/voice.json";
    options.cacheFolder = QStandardPaths::writableLocation(QStandardPaths::GenericCacheLocation) + "/crew/voices";
    options.inputFile = qEnvironmentVariable("CREW_VOICE_INPUT");
    options.localStt = TinyAsrEngine::available()
        && qEnvironmentVariable("CREW_STT").trimmed().toLower() != QLatin1String("gemini");
    options.localTts = KokoroTtsEngine::available()
        && qEnvironmentVariable("CREW_TTS").trimmed().toLower() != QLatin1String("gemini");
    return options;
}

Voice::Voice(VoiceAgents *agents, const Options &options, QObject *parent)
    : QObject(parent), m_agents(agents), m_tools(agents), m_options(options) {
    if (m_options.config) {
        m_bargeIn = m_options.config->bargeIn();
        if (const QString name = m_options.config->voiceName(); voices().contains(name))
            m_options.voiceName = name;
        if (const QString code = m_options.config->voiceLanguage(); validLanguage(code))
            m_language = code;
        connect(m_options.config, &ConfigStore::desktopChanged, this, &Voice::applyConfigFromStore);
    } else if (!m_options.settingsFile.isEmpty()) {
        QFile file(m_options.settingsFile);
        if (file.open(QIODevice::ReadOnly)) {
            const QJsonObject settings = QJsonDocument::fromJson(file.readAll()).object();
            m_bargeIn = settings.value("bargeIn").toBool();
            if (const QString name = settings.value("voice").toString(); voices().contains(name))
                m_options.voiceName = name;
            if (const QString code = settings.value("language").toString(); validLanguage(code))
                m_language = code;
        }
    }
    m_automatic = spokenLanguage(m_options.systemLanguages.isEmpty() ? QLocale::system().uiLanguages()
                                                                     : m_options.systemLanguages);
    m_announcer.update(m_agents->agents(), now());
    connect(m_agents, &VoiceAgents::changed, this, [this] {
        const QList<voice::Agent> list = m_agents->agents();
        for (const voice::Agent &agent : list)
            if (agent.state != QLatin1String("needs you"))
                m_noticedWaiting.remove(agent.id);
        m_announcer.update(list, now());
        syncBridgeMode();
        if (m_localSttActive && m_localStt && m_ready)
            updateLocalSttContext();
        if (usingSupervisorBridge()) {
            m_announcer.clear();
            return;
        }
        if (!m_on) {
            if (!m_panelOpen && m_chatHistory.isEmpty()) {
                m_announcer.clear();
                return;
            }
            if (m_announcer.pending() && !m_textBusy && !m_announcing)
                announceTyped();
            return;
        }
        for (const voice::Agent &agent : list) {
            if (agent.focused && agent.id != m_lastFocusedId) {
                m_lastFocusedId = agent.id;
                m_lastSilentAt.remove(agent.id);
                m_silentSinceTurn = 0;
                scheduleScreenUpdate(agent.id, 300);
                break;
            }
        }
    });
    connect(m_agents, &VoiceAgents::screenChanged, this, [this](const QString &id) {
        if (!m_on || id.isEmpty() || usingSupervisorBridge())
            return;
        if (id == m_lastFocusedId || id == m_tools.lastActedOn())
            scheduleScreenUpdate(id, 2500);
    });
    connect(&m_tools, &VoiceTools::acted, this, [this](const QString &id) {
        m_announcer.acted(id, now());
        if (m_on && !id.isEmpty() && !usingSupervisorBridge())
            scheduleScreenUpdate(id, 2500);
    });

    // A sample that never comes stops waiting.
    m_previewTimeout.setSingleShot(true);
    m_previewTimeout.setInterval(15000);
    connect(&m_previewTimeout, &QTimer::timeout, this, &Voice::stopPreview);

    m_retry.setSingleShot(true);
    connect(&m_retry, &QTimer::timeout, this, &Voice::connectNow);
    m_cooldown.setSingleShot(true);
    m_cooldown.setInterval(60000);
    connect(&m_cooldown, &QTimer::timeout, this, [this] {
        if (m_on && !m_voiceOn && !m_textBusy && m_calls.isEmpty())
            stop();
    });
    m_bridgedFlushTimer.setSingleShot(true);
    m_bridgedFlushTimer.setInterval(bridgedSettleMs);
    connect(&m_bridgedFlushTimer, &QTimer::timeout, this, &Voice::flushBridgedHeard);

    m_tick.setInterval(250);
    connect(&m_tick, &QTimer::timeout, this, [this] {
        syncBridgeMode();
        // A reply that never came shouldn't leave it thinking for good.
        if ((m_awaitingReply || m_expectingReply) && m_calls.isEmpty() && m_bridgedWaiting == 0 && !m_ttsBusy
            && now() - m_waitingSince > 15000) {
            m_awaitingReply = m_expectingReply = false;
            updateState();
        }
        announce();
        flushScreenUpdates();
    });
}

Voice::~Voice() {
    m_on = false;
    abortTextRequest();
    abortTtsRequest();
    dropSocket();
}

QString Voice::key() const {
    if (!m_options.key.isEmpty())
        return m_options.key;
    if (const QString fromEnvironment = qEnvironmentVariable("GEMINI_API_KEY").trimmed(); !fromEnvironment.isEmpty())
        return fromEnvironment;
    QFile file(m_options.keyFile);
    if (m_options.keyFile.isEmpty() || !file.open(QIODevice::ReadOnly))
        return {};
    for (QString line : QString::fromUtf8(file.readAll()).split('\n')) {
        line = line.trimmed();
        if (line.startsWith(QLatin1String("export ")))
            line = line.mid(7).trimmed();
        if (!line.startsWith(QLatin1String("GEMINI_API_KEY=")))
            continue;
        QString value = line.mid(15).trimmed();
        if (value.size() >= 2 && (value.front() == '"' || value.front() == '\'') && value.back() == value.front())
            value = value.mid(1, value.size() - 2);
        return value;
    }
    return {};
}

void Voice::setMuted(bool muted) {
    if (muted == m_muted)
        return;
    m_muted = muted;
    if (muted && m_ready) {
        if (m_localSttActive && m_localStt)
            m_localStt->flush();
        else
            send({{"realtimeInput", QJsonObject{{"audioStreamEnd", true}}}});
    }
    emit mutedChanged();
}

void Voice::setBargeIn(bool bargeIn) {
    if (bargeIn == m_bargeIn)
        return;
    m_bargeIn = bargeIn;
    saveSettings();
    emit bargeInChanged();
}

QStringList Voice::voices() {
    return {"Puck", "Charon", "Kore", "Fenrir", "Aoede", "Leda", "Orus", "Zephyr"};
}

void Voice::setVoiceName(const QString &name) {
    if (name == m_options.voiceName || !voices().contains(name))
        return;
    m_options.voiceName = name;
    saveSettings();
    emit voiceNameChanged();
    if (!m_on) {
        preview(name);
        return;
    }
    if (m_sessionBridged) {
        abortTtsRequest();
        if (m_speaker)
            m_speaker->flush();
        if (m_voiceOn)
            speakTts(tr("Hi, I'm %1.").arg(name));
        return;
    }
    // The voice is part of the setup, so it takes a new connection, which
    // picks the conversation up where it was.
    m_introduce = QStringLiteral("[crew] The person just gave you a new voice. Say hello in one short sentence, so "
                                 "they can hear it. Don't use any tools.");
    m_retry.stop();
    if (m_speaker)
        m_speaker->flush();
    reconnect(true);
}

void Voice::setLanguage(const QString &code) {
    if (code == m_language || (!code.isEmpty() && !validLanguage(code)))
        return;
    const QString before = speaks();
    m_language = code;
    saveSettings();
    emit languageChanged();
    if (!m_on || speaks() == before)
        return;
    if (!m_sessionBridged) {
        m_introduce = QStringLiteral("[crew] The person just changed the language. Say hello in it in one short "
                                     "sentence. Don't use any tools.");
    }
    m_retry.stop();
    if (m_speaker)
        m_speaker->flush();
    reconnect(true);
}

QString Voice::languageName(const QString &code) {
    const QLocale locale(code);
    if (locale.language() == QLocale::C)
        return code;
    // Qt calls every English "American English", which says the country
    // twice, or wrongly.
    QString language = locale.language() == QLocale::English ? QStringLiteral("English")
                                                              : QLocale(locale.language()).nativeLanguageName();
    if (!language.isEmpty())
        language[0] = language[0].toUpper();
    return QStringLiteral("%1 (%2)").arg(language, locale.nativeTerritoryName());
}

QVariantList Voice::languages() const {
    QStringList codes;
    for (const char *code : spokenLanguages)
        codes.append(QString::fromLatin1(code));
    for (const QString &code : {m_automatic, m_language})
        if (!code.isEmpty() && !codes.contains(code))
            codes.append(code);
    QList<QPair<QString, QString>> named;
    for (const QString &code : codes)
        named.append({languageName(code), code});
    std::sort(named.begin(), named.end(), [](const auto &a, const auto &b) {
        return QString::localeAwareCompare(a.first, b.first) < 0;
    });
    QVariantList list;
    for (const auto &[name, code] : named)
        list.append(QVariantMap{{"code", code}, {"name", name}});
    return list;
}

QString Voice::keySource() const {
    if (!m_options.key.isEmpty() || !qEnvironmentVariable("GEMINI_API_KEY").trimmed().isEmpty())
        return QStringLiteral("environment");
    return key().isEmpty() ? QString() : QStringLiteral("file");
}

QString Voice::saveKey(const QString &typed) {
    const QString key = typed.trimmed();
    if (key.isEmpty() || key.contains(QRegularExpression("\\s")))
        return tr("That doesn't look like a key.");
    if (m_options.keyFile.isEmpty())
        return tr("There's nowhere to keep it.");
    // Other settings in the file stay; only the key's line changes.
    QStringList lines;
    QFile old(m_options.keyFile);
    if (old.open(QIODevice::ReadOnly)) {
        for (const QString &line : QString::fromUtf8(old.readAll()).split('\n')) {
            const QString bare = line.trimmed().startsWith(QLatin1String("export "))
                                     ? line.trimmed().mid(7).trimmed() : line.trimmed();
            if (!bare.startsWith(QLatin1String("GEMINI_API_KEY=")))
                lines.append(line);
        }
        old.close();
    }
    while (!lines.isEmpty() && lines.last().trimmed().isEmpty())
        lines.removeLast();
    lines.append(QStringLiteral("GEMINI_API_KEY=") + key);
    QDir().mkpath(QFileInfo(m_options.keyFile).path());
    QSaveFile file(m_options.keyFile);
    if (!file.open(QIODevice::WriteOnly))
        return tr("Couldn't write %1.").arg(QDir::toNativeSeparators(m_options.keyFile));
    file.setPermissions(QFileDevice::ReadOwner | QFileDevice::WriteOwner);
    file.write((lines.join('\n') + '\n').toUtf8());
    if (!file.commit())
        return tr("Couldn't write %1.").arg(QDir::toNativeSeparators(m_options.keyFile));
    QFile::setPermissions(m_options.keyFile, QFileDevice::ReadOwner | QFileDevice::WriteOwner);
    // A conversation that couldn't start for want of one is cleared.
    if (m_failed && !m_on) {
        m_failed = false;
        m_error.clear();
    }
    updateState();
    emit stateChanged();
    return {};
}

QString Voice::previewFile(const QString &name) const {
    if (m_options.cacheFolder.isEmpty())
        return {};
    // The number goes up when the sentence changes, so an old one isn't played.
    return m_options.cacheFolder + "/" + name + "-" + speaks() + "-2.pcm";
}

void Voice::setPreviewing(const QString &name) {
    if (name == m_previewing)
        return;
    m_previewing = name;
    emit previewingChanged();
}

void Voice::stopPreview() {
    m_previewTimeout.stop();
    if (m_preview) {
        m_preview->disconnect(this);
        m_preview->abort();
        m_preview->deleteLater();
    }
    m_preview = nullptr;
    if (!m_speaker || !m_speaker->playing())
        setPreviewing({});
}

void Voice::preview(const QString &name) {
    if (m_on || !voices().contains(name))
        return;
    stopPreview();
    if (m_speaker)
        m_speaker->flush();
    if (m_options.audio && !m_speaker) {
        m_speaker = new Speaker(this);
        connect(m_speaker, &Speaker::playingChanged, this, [this] {
            if (!m_on && !m_speaker->playing() && !m_preview)
                setPreviewing({});
            updateState();
        });
    }
    const QString sampleKey = name + "-" + speaks();
    QByteArray sample = m_samples.value(sampleKey);
    if (sample.isEmpty()) {
        QFile file(previewFile(name));
        if (!file.fileName().isEmpty() && file.open(QIODevice::ReadOnly))
            sample = file.readAll();
    }
    if (!sample.isEmpty()) {
        m_samples.insert(sampleKey, sample);
        m_previewAudio = sample;
        if (m_speaker) {
            setPreviewing(name);
            m_speaker->play(sample);
        }
        return;
    }
    if (key().isEmpty())
        return;

    setPreviewing(name);
    m_previewAudio.clear();
    auto *socket = new QWebSocket(QString(), QWebSocketProtocol::VersionLatest, this);
    m_preview = socket;
    const QString language = speaks();
    connect(socket, &QWebSocket::connected, this, [this, socket, name, language] {
        const QString instruction =
            QStringLiteral("You give a short sample of your voice. When asked, say exactly this, warmly and "
                           "naturally, and nothing else: \"Hi, I'm %1. I'm the voice you'll talk with about your work "
                           "in Crew.\" Speak %2 (%3): in another language than English, say the same in it, keeping "
                           "the names %1 and Crew.")
                .arg(name, QLocale::languageToString(QLocale(language).language()), language);
        const QJsonObject setup{
            {"model", m_options.model},
            {"generationConfig",
             QJsonObject{{"responseModalities", QJsonArray{"AUDIO"}},
                         {"speechConfig",
                          QJsonObject{{"languageCode", language},
                                      {"voiceConfig",
                                       QJsonObject{{"prebuiltVoiceConfig", QJsonObject{{"voiceName", name}}}}}}}}},
            {"systemInstruction", QJsonObject{{"parts", QJsonArray{QJsonObject{{"text", instruction}}}}}},
            // What it said, for the debug log.
            {"outputAudioTranscription", QJsonObject{}},
        };
        socket->sendTextMessage(QString::fromUtf8(QJsonDocument(QJsonObject{{"setup", setup}}).toJson(QJsonDocument::Compact)));
    });
    const auto received = [this, socket, sampleKey, name](const QByteArray &data) {
        const QJsonObject message = QJsonDocument::fromJson(data).object();
        if (message.contains("setupComplete")) {
            const QJsonObject turn{{"turns", QJsonArray{QJsonObject{
                                                 {"role", "user"},
                                                 {"parts", QJsonArray{QJsonObject{{"text", "Introduce yourself."}}}}}}},
                                   {"turnComplete", true}};
            socket->sendTextMessage(
                QString::fromUtf8(QJsonDocument(QJsonObject{{"clientContent", turn}}).toJson(QJsonDocument::Compact)));
            return;
        }
        const QJsonObject content = message.value("serverContent").toObject();
        if (const QString said = content.value("outputTranscription").toObject().value("text").toString(); !said.isEmpty())
            qCDebug(voiceLog).noquote() << "sample of" << name << "says:" << said;
        for (const QJsonValue &part : content.value("modelTurn").toObject().value("parts").toArray()) {
            const QJsonObject inline_ = part.toObject().value("inlineData").toObject();
            if (!inline_.value("mimeType").toString().startsWith(QLatin1String("audio/pcm")))
                continue;
            const QByteArray pcm = QByteArray::fromBase64(inline_.value("data").toString().toLatin1());
            m_previewAudio += pcm;
            if (m_speaker)
                m_speaker->play(pcm);
        }
        if (content.value("turnComplete").toBool()) {
            if (!m_previewAudio.isEmpty()) {
                m_samples.insert(sampleKey, m_previewAudio);
                if (const QString path = previewFile(name); !path.isEmpty()) {
                    QDir().mkpath(QFileInfo(path).path());
                    QSaveFile file(path);
                    if (file.open(QIODevice::WriteOnly)) {
                        file.write(m_previewAudio);
                        file.commit();
                    }
                }
            }
            stopPreview();
        }
    };
    connect(socket, &QWebSocket::textMessageReceived, this, [received](const QString &text) { received(text.toUtf8()); });
    connect(socket, &QWebSocket::binaryMessageReceived, this, received);
    connect(socket, &QWebSocket::disconnected, this, [this, socket] {
        if (m_preview == socket)
            stopPreview();
    });
    QNetworkRequest request(m_options.url);
    request.setRawHeader("x-goog-api-key", key().toUtf8());
    socket->open(request);
    m_previewTimeout.start();
}

void Voice::applyConfigFromStore() {
    if (!m_options.config)
        return;
    const bool nextBargeIn = m_options.config->bargeIn();
    if (nextBargeIn != m_bargeIn) {
        m_bargeIn = nextBargeIn;
        emit bargeInChanged();
    }
    const QString nextVoice = m_options.config->voiceName();
    bool reconnectNeeded = false;
    if (nextVoice != m_options.voiceName && voices().contains(nextVoice)) {
        m_options.voiceName = nextVoice;
        emit voiceNameChanged();
        reconnectNeeded = m_on;
    }
    const QString nextLanguage = m_options.config->voiceLanguage();
    const QString beforeSpoken = speaks();
    if (nextLanguage != m_language && (nextLanguage.isEmpty() || validLanguage(nextLanguage))) {
        m_language = nextLanguage;
        emit languageChanged();
        if (m_on && speaks() != beforeSpoken)
            reconnectNeeded = true;
    }
    if (reconnectNeeded) {
        m_retry.stop();
        if (m_speaker)
            m_speaker->flush();
        reconnect(true);
    }
}

void Voice::saveSettings() const {
    if (m_options.config) {
        m_options.config->setBargeIn(m_bargeIn);
        m_options.config->setVoiceName(m_options.voiceName);
        m_options.config->setVoiceLanguage(m_language);
        return;
    }
    if (m_options.settingsFile.isEmpty())
        return;
    QDir().mkpath(QFileInfo(m_options.settingsFile).path());
    QSaveFile file(m_options.settingsFile);
    if (file.open(QIODevice::WriteOnly)) {
        QJsonObject settings{{"bargeIn", m_bargeIn}, {"voice", m_options.voiceName}};
        if (!m_language.isEmpty())
            settings.insert("language", m_language);
        file.write(QJsonDocument(settings).toJson());
        file.commit();
    }
}

void Voice::start() {
    setVoiceOn(true);
}

void Voice::warmUp() {
    m_cooldown.stop();
    if (key().isEmpty())
        return;
    const QUrl &httpUrl = usingSupervisorBridge() ? m_options.ttsUrl : m_options.textUrl;
    if (!httpUrl.isEmpty() && httpUrl.scheme() == QLatin1String("https")) {
        if (!m_nam)
            m_nam = new QNetworkAccessManager(this);
        m_nam->connectToHostEncrypted(httpUrl.host(), quint16(httpUrl.port(443)));
    }
}

void Voice::cooldown() {
    if (m_on && !m_voiceOn)
        m_cooldown.start();
}

void Voice::setPanelOpen(bool open) {
    if (open == m_panelOpen)
        return;
    m_panelOpen = open;
    emit panelOpenChanged();
    if (open) {
        warmUp();
        if (!m_on)
            noticeAlreadyWaiting();
    }
}

void Voice::noticeAlreadyWaiting() {
    if (usingSupervisorBridge())
        return;
    for (const voice::Agent &agent : m_agents->agents()) {
        if (agent.state != QLatin1String("needs you") || m_noticedWaiting.contains(agent.id))
            continue;
        m_noticedWaiting.insert(agent.id);
        const QString line = agent.question.isEmpty()
                                 ? QStringLiteral("%1 needs you").arg(agent.name)
                                 : QStringLiteral("%1 needs you: %2").arg(agent.name, agent.question);
        note("status", line);
    }
}

void Voice::setVoiceOn(bool on) {
    if (on == m_voiceOn && (!on || m_on))
        return;
    m_cooldown.stop();
    m_voiceOn = on;
    emit voiceOnChanged();
    if (on) {
        abortTextRequest();
        warmUp();
        if (!m_on)
            startSession();
        if (m_speaker && m_speaker->playing())
            m_speaker->flush();
        startInput();
    } else {
        stopInput();
        abortTtsRequest();
        m_bridgedFlushTimer.stop();
        m_bridgedActivityEnded = false;
        m_bridgedHeard.clear();
        if (m_speaker)
            m_speaker->flush();
        if (m_localSttActive) {
            m_on = false;
            m_tick.stop();
            dropSocket();
        } else if (m_ready) {
            send({{"realtimeInput", QJsonObject{{"audioStreamEnd", true}}}});
        }
        syncChatHistoryFromTranscript();
    }
    updateState();
}

QString Voice::trimScreen(const QStringList &rows, int maxLines) {
    QStringList kept;
    for (const QString &row : rows) {
        QString line = row;
        while (!line.isEmpty() && line.back().isSpace())
            line.chop(1);
        if (!line.trimmed().isEmpty())
            kept << line;
    }
    // In a tall terminal the previous answer can sit above a newer task.
    // An empty input prompt at the bottom is not a new task.
    static const QRegularExpression prompt(QStringLiteral("^[>❯›]\\s+\\S"));
    int first = qMax(0, int(kept.size()) - maxLines);
    for (int i = int(kept.size()) - 1; i > first; --i) {
        if (prompt.match(kept[i]).hasMatch()) {
            first = i;
            break;
        }
    }
    return kept.mid(first).join('\n');
}

void Voice::setSupervisorBridge(SupervisorBridge bridge, SupervisorAvailable available) {
    if (bridge) {
        m_supervisorBridge = [b = std::move(bridge)](const QString &message,
                                                     std::function<void(const QString &, bool)> update) {
            b(message, [update = std::move(update)](const QString &reply) { update(reply, true); });
        };
    } else {
        m_supervisorBridge = {};
    }
    m_supervisorAvailable = std::move(available);
}

void Voice::setSupervisorStreamBridge(SupervisorStreamBridge bridge, SupervisorAvailable available) {
    m_supervisorBridge = std::move(bridge);
    m_supervisorAvailable = std::move(available);
}

bool Voice::usingSupervisorBridge() const {
    return bool(m_supervisorBridge) && (!m_supervisorAvailable || m_supervisorAvailable());
}

void Voice::send(const QString &typed) {
    const QString text = typed.trimmed();
    if (text.isEmpty())
        return;
    m_cooldown.stop();
    m_silentSinceTurn = 0;
    const QList<voice::Agent> agents = m_agents->agents();
    QStringList mentionedIds;
    const QString baseMessage = withMentions(text, agents, &mentionedIds);
    // With the primary headless Supervisor, the CLI is the sole reasoning
    // system. Post directly to the shared stream and, when voice is on, read
    // the Supervisor's exact final reply aloud via stateless TTS.
    if (usingSupervisorBridge()) {
        if (!m_voiceOn) {
            m_supervisorBridge(baseMessage, [](const QString &, bool) {});
            return;
        }
        forwardToSupervisor(baseMessage);
        return;
    }
    note("you", text);
    m_openWho.clear();
    const bool useFastText = !m_voiceOn && !m_options.textUrl.isEmpty();
    if (!useFastText && (!m_on || m_failed))
        startSession();

    // Attach current screen tail of the first @mentioned agent (or focused
    // agent) when its rendered text changed since we last sent it.
    voice::Agent target;
    if (!mentionedIds.isEmpty()) {
        for (const voice::Agent &a : agents)
            if (a.id == mentionedIds.first()) {
                target = a;
                break;
            }
    } else {
        for (const voice::Agent &a : agents)
            if (a.focused) {
                target = a;
                break;
            }
    }

    auto dispatch = [this, useFastText, baseMessage](const QString &msg) {
        if (useFastText) {
            sendTextHttp(baseMessage, msg.mid(baseMessage.size()));
            return;
        }
        if (!m_on)
            return;
        if (m_ready)
            tell(msg);
        else
            m_outbox << msg;
    };

    if (target.id.isEmpty()) {
        dispatch(baseMessage);
        return;
    }

    // Bound screen attachment at 150 ms so slow remote reads never stall sending.
    auto fired = std::make_shared<bool>(false);
    QPointer<Voice> guard(this);
    auto finish = [this, guard, fired, target, baseMessage, dispatch, useFastText](const QStringList &rows) {
        if (!guard || *fired)
            return;
        *fired = true;
        QString message = baseMessage;
        const QString tail = trimScreen(rows, 30);
        if (!tail.isEmpty() && (useFastText || tail != m_lastSentScreen.value(target.id))) {
            m_lastSentScreen.insert(target.id, tail);
            m_dirtyScreens.remove(target.id);
            m_lastSilentAt.remove(target.id);
            message += QStringLiteral("\n\n[crew] Current screen of %1 (on %2):\n%3")
                           .arg(target.name, target.computer, tail);
        }
        dispatch(message);
    };
    QTimer::singleShot(150, this, [finish] { finish({}); });
    m_agents->screen(target.id, finish);
}

QString Voice::withMentions(const QString &text, const QList<voice::Agent> &agents, QStringList *mentionedIds) {
    QStringList lines;
    QSet<QString> seen;
    // Longest names first, so "@Crew iOS" isn't taken for an agent called Crew.
    QList<voice::Agent> byLength = agents;
    std::stable_sort(byLength.begin(), byLength.end(),
                     [](const voice::Agent &a, const voice::Agent &b) { return a.name.size() > b.name.size(); });
    static const QRegularExpression word(QStringLiteral("^[\\w.@-]+"));
    for (int at = text.indexOf('@'); at >= 0; at = text.indexOf('@', at + 1)) {
        if (at > 0 && (text[at - 1].isLetterOrNumber()))
            continue;
        const QString rest = text.mid(at + 1);
        const voice::Agent *found = nullptr;
        QString typedAs;
        for (const voice::Agent &agent : byLength) {
            if (!agent.name.isEmpty() && rest.startsWith(agent.name, Qt::CaseInsensitive)
                && (rest.size() == agent.name.size() || !rest[agent.name.size()].isLetterOrNumber())) {
                found = &agent;
                typedAs = rest.left(agent.name.size());
                break;
            }
        }
        if (!found) {
            // A word that sounds like one: "@fulldna" for "FullDNA", or "@monorepo@devbox".
            typedAs = word.match(rest).captured(0);
            while (typedAs.endsWith('.') || typedAs.endsWith('-'))
                typedAs.chop(1);
            if (const QList<int> hits = voice::match(typedAs, agents); !typedAs.isEmpty() && hits.size() == 1)
                found = &agents[hits.first()];
        }
        if (!found || seen.contains(found->id))
            continue;
        seen.insert(found->id);
        if (mentionedIds)
            *mentionedIds << found->id;
        lines << QStringLiteral("[crew] @%1 is the agent %2 (%3, %4, on %5).")
                     .arg(typedAs, found->name, found->agent, found->folder, found->computer);
    }
    return lines.isEmpty() ? text : text + "\n\n" + lines.join('\n');
}

void Voice::startSession() {
    m_on = true;
    m_failed = false;
    m_error.clear();
    m_handle.clear();
    // A sample stops for the conversation.
    stopPreview();
    if (m_speaker)
        m_speaker->flush();
    setPreviewing({});
    m_introduce.clear();
    m_backoff = 1;
    m_announcer.clear();
    m_dirtyScreens.clear();
    m_lastSentScreen.clear();
    m_lastSilentAt.clear();
    m_silentSinceTurn = 0;
    m_lastFocusedId.clear();
    m_announcing = false;
    m_sendingScreenUpdate = false;
    for (const voice::Agent &agent : m_agents->agents())
        if (agent.focused) {
            m_lastFocusedId = agent.id;
            break;
        }
    if (!useLocalStt() && key().isEmpty()) {
        fail(tr("The Supervisor needs a Gemini API key. Paste one in Settings, or put GEMINI_API_KEY=your-key in %1.")
                 .arg(QDir::toNativeSeparators(m_options.keyFile)));
        return;
    }
    if (m_options.audio && !m_speaker) {
        m_speaker = new Speaker(this);
        connect(m_speaker, &Speaker::playingChanged, this, &Voice::updateState);
    }
    if (m_speaker)
        m_speaker->warmUp();
    warmUp();
    m_tick.start();
    connectNow();
    updateState();
}

void Voice::stopInput() {
    if (m_input) {
        m_input->stop();
        m_input->deleteLater();
    }
    m_input = nullptr;
}

void Voice::startInput() {
    if (!m_on || !m_voiceOn || m_input)
        return;
    VoiceInput *input = nullptr;
    if (!m_options.inputFile.isEmpty()) {
        input = new WavInput(m_options.inputFile, this);
    } else if (m_options.audio) {
#if QT_VERSION >= QT_VERSION_CHECK(6, 5, 0)
#if QT_CONFIG(permissions)
        QMicrophonePermission microphone;
        switch (qApp->checkPermission(microphone)) {
        case Qt::PermissionStatus::Undetermined:
            qApp->requestPermission(microphone, this, [this](const QPermission &permission) {
                if (permission.status() == Qt::PermissionStatus::Granted)
                    startInput();
                else if (m_on)
                    fail(tr("Crew isn't allowed to use the microphone. Allow it in the system's privacy settings."));
            });
            return;
        case Qt::PermissionStatus::Denied:
            fail(tr("Crew isn't allowed to use the microphone. Allow it in the system's privacy settings."));
            return;
        case Qt::PermissionStatus::Granted:
            break;
        }
#endif
#endif
        input = new Microphone(this);
    } else {
        return;
    }
    connect(input, &VoiceInput::chunk, this, &Voice::hear);
    connect(input, &VoiceInput::notice, this, [this](const QString &text) { note("note", text); });
    if (!input->start()) {
        const QString why = input->error();
        delete input;
        fail(why);
        return;
    }
    m_input = input;
}

void Voice::stop() {
    m_cooldown.stop();
    abortTextRequest();
    abortTtsRequest();
    m_chatHistory = QJsonArray();
    if (!m_on) {
        m_failed = false;
        m_error.clear();
        updateState();
        return;
    }
    m_on = false;
    m_failed = false;
    m_error.clear();
    m_retry.stop();
    m_tick.stop();
    dropSocket();
    stopInput();
    m_outbox.clear();
    if (m_voiceOn) {
        m_voiceOn = false;
        emit voiceOnChanged();
    }
    if (m_speaker)
        m_speaker->flush();
    m_calls.clear();
    m_bridgedWaiting = 0;
    m_bridgedFlushTimer.stop();
    m_bridgedActivityEnded = false;
    m_bridgedHeard.clear();
    m_modelTalking = m_awaitingReply = m_expectingReply = false;
    m_announcing = m_sendingScreenUpdate = false;
    m_dirtyScreens.clear();
    m_lastSentScreen.clear();
    m_lastSilentAt.clear();
    m_silentSinceTurn = 0;
    m_lastFocusedId.clear();
    m_handle.clear();
    endTurn();
    updateState();
}

void Voice::fail(const QString &reason) {
    m_cooldown.stop();
    abortTextRequest();
    abortTtsRequest();
    m_failed = true;
    m_error = reason;
    m_retry.stop();
    m_tick.stop();
    dropSocket();
    if (m_input) {
        m_input->stop();
        m_input->deleteLater();
    }
    m_input = nullptr;
    if (m_speaker)
        m_speaker->flush();
    m_on = false;
    m_bridgedWaiting = 0;
    m_bridgedFlushTimer.stop();
    m_bridgedActivityEnded = false;
    m_bridgedHeard.clear();
    m_announcing = m_sendingScreenUpdate = false;
    m_dirtyScreens.clear();
    m_lastSentScreen.clear();
    m_lastSilentAt.clear();
    m_silentSinceTurn = 0;
    m_lastFocusedId.clear();
    if (m_voiceOn) {
        m_voiceOn = false;
        emit voiceOnChanged();
    }
    updateState();
}

void Voice::dropSocket() {
    ++m_sessionGen;
    m_ready = false;
    m_bridgedWaiting = 0;
    m_bridgedFlushTimer.stop();
    m_bridgedActivityEnded = false;
    m_bridgedHeard.clear();
    m_localSttPartial.clear();
    if (m_localSttActive && m_localStt)
        m_localStt->stop();
    m_localSttActive = false;
    if (!m_socket)
        return;
    QWebSocket *socket = m_socket;
    m_socket = nullptr;
    socket->disconnect(this);
    socket->close();
    socket->deleteLater();
}

bool Voice::useLocalStt() const {
    return usingSupervisorBridge() && (m_options.localStt || bool(m_options.makeLocalStt));
}

void Voice::triggerBridgedBargeIn() {
    if (m_ttsBusy || m_ttsPlaying || !m_ttsQueue.isEmpty() || m_activeTtsTurn > 0 || (m_speaker && m_speaker->playing())) {
        abortTtsRequest();
        if (m_speaker && m_speaker->playing())
            m_speaker->flush();
    }
}

void Voice::updateLocalSttContext() {
    if (!m_localStt)
        return;
    const QList<voice::Agent> agents = m_agents->agents();
    QStringList titles;
    QSet<QString> seen;
    for (const voice::Agent &agent : agents) {
        for (const QString &term : {agent.name, agent.computer}) {
            const QString clean = term.trimmed();
            if (!clean.isEmpty() && !seen.contains(clean.toLower())) {
                seen.insert(clean.toLower());
                titles << clean;
            }
        }
    }
    const QString description = voice::vocabulary(agents).join(QStringLiteral(", "));
    m_localStt->updateContext(titles.join(QStringLiteral(", ")), description);
}

void Voice::ensureLocalStt() {
    if (m_localStt)
        return;
    m_localStt = m_options.makeLocalStt ? m_options.makeLocalStt(this) : new TinyAsrEngine({}, {}, this);
    connect(m_localStt, &LocalStt::ready, this, [this] {
        if (!m_on || !m_localSttActive)
            return;
        m_ready = true;
        m_backoff = 1;
        m_error.clear();
        ++m_connections;
        m_introduce.clear();
        m_outbox.clear();
        updateState();
    });
    connect(m_localStt, &LocalStt::partial, this, [this](const QString &text) {
        if (!m_on || !m_localSttActive)
            return;
        m_localSttPartial = text;
        if (!text.trimmed().isEmpty()) {
            m_bridgedActivityEnded = false;
            m_bridgedFlushTimer.stop();
            triggerBridgedBargeIn();
            m_lastHeard = now();
            m_silentSinceTurn = 0;
        } else if (!m_bridgedHeard.trimmed().isEmpty() && !m_bridgedFlushTimer.isActive()) {
            m_bridgedFlushTimer.start(m_bridgedActivityEnded ? bridgedSettleFastMs : 600);
        }
        updateState();
    });
    connect(m_localStt, &LocalStt::committed, this, [this](const QString &text) {
        if (!m_on || !m_localSttActive)
            return;
        const QString clean = text.trimmed();
        if (clean.isEmpty())
            return;
        triggerBridgedBargeIn();
        if (!m_bridgedHeard.isEmpty() && !m_bridgedHeard.back().isSpace())
            m_bridgedHeard.append(' ');
        m_bridgedHeard.append(clean);
        m_localSttPartial.clear();
        m_lastHeard = now();
        m_silentSinceTurn = 0;
        m_bridgedFlushTimer.start(m_bridgedActivityEnded ? bridgedSettleFastMs : 600);
        updateState();
    });
    connect(m_localStt, &LocalStt::endOfUtterance, this, [this](double probability) {
        if (!m_on || !m_localSttActive)
            return;
        if (probability > 0.5) {
            m_bridgedActivityEnded = true;
            if (!m_bridgedHeard.trimmed().isEmpty() && m_localSttPartial.trimmed().isEmpty())
                m_bridgedFlushTimer.start(bridgedSettleFastMs);
        } else {
            m_bridgedActivityEnded = false;
            m_bridgedFlushTimer.stop();
        }
    });
    connect(m_localStt, &LocalStt::statusNotice, this, [this](const QString &text) {
        if (m_on && m_localSttActive && !text.isEmpty())
            note("note", text);
    });
    connect(m_localStt, &LocalStt::failed, this, [this](const QString &reason) {
        if (m_on && m_localSttActive)
            fail(reason);
    });
}

void Voice::connectNow() {
    if (!m_on)
        return;
    dropSocket();
    if (useLocalStt()) {
        m_sessionBridged = true;
        m_localSttActive = true;
        ensureLocalStt();
        const QList<voice::Agent> agents = m_agents->agents();
        QStringList titles;
        QSet<QString> seen;
        for (const voice::Agent &agent : agents) {
            for (const QString &term : {agent.name, agent.computer}) {
                const QString clean = term.trimmed();
                if (!clean.isEmpty() && !seen.contains(clean.toLower())) {
                    seen.insert(clean.toLower());
                    titles << clean;
                }
            }
        }
        const QString description = voice::vocabulary(agents).join(QStringLiteral(", "));
        m_localStt->start(speaks(), titles.join(QStringLiteral(", ")), description);
        updateState();
        return;
    }
    auto *socket = new QWebSocket(QString(), QWebSocketProtocol::VersionLatest, this);
    m_socket = socket;
    connect(socket, &QWebSocket::connected, this, &Voice::sendSetup);
    connect(socket, &QWebSocket::textMessageReceived, this, [this](const QString &text) { received(text.toUtf8()); });
    connect(socket, &QWebSocket::binaryMessageReceived, this, &Voice::received);
    connect(socket, &QWebSocket::disconnected, this, &Voice::closed);
    // The key goes in a header, so it's never part of a URL anyone logs.
    QNetworkRequest request(m_options.url);
    request.setRawHeader("x-goog-api-key", key().toUtf8());
    socket->open(request);
    updateState();
}

void Voice::reconnect(bool immediately) {
    dropSocket();
    m_calls.clear();
    m_bridgedWaiting = 0;
    m_modelTalking = m_awaitingReply = m_expectingReply = false;
    m_announcing = m_sendingScreenUpdate = false;
    endTurn();
    if (immediately) {
        connectNow();
    } else {
        m_retry.start(m_backoff * 1000);
        m_backoff = qMin(m_backoff * 2, 30);
    }
    updateState();
}

void Voice::closed() {
    if (!m_on || !m_socket)
        return;
    const int code = m_socket->closeCode();
    qCDebug(voiceLog) << "closed" << code << m_socket->closeReason();
    const QString reason = m_socket->closeReason().isEmpty() ? m_socket->errorString() : m_socket->closeReason();
    const bool wasReady = m_ready;
    // Turned down before it began: a key, model or setup Gemini won't take.
    // Trying again won't help, unless it was the old session it wouldn't resume.
    if (!wasReady && (code == QWebSocketProtocol::CloseCodeWrongDatatype || code == QWebSocketProtocol::CloseCodePolicyViolated)) {
        if (!m_handle.isEmpty()) {
            m_handle.clear();
            m_lastSentScreen.clear();
            reconnect(true);
            return;
        }
        fail(tr("Gemini turned the connection down: %1").arg(reason));
        return;
    }
    m_error = tr("Lost the connection to Gemini (%1). Trying again…").arg(reason);
    reconnect(false);
}

QString Voice::spokenLanguage(const QStringList &languages) {
    for (const QString &language : languages)
        if (validLanguage(language))
            return language;
    return QStringLiteral("en-US");
}

void Voice::sendSetup() {
    const QList<voice::Agent> agents = m_agents->agents();
    QJsonArray vocabulary;
    for (const QString &word : voice::vocabulary(agents))
        vocabulary.append(word);
    QJsonArray declarations;
    QString systemText;
    const QString language = speaks();
    const QString langRule = QStringLiteral("\n\nAlways speak %1 (%2), and expect the person to speak it too.")
                                 .arg(QLocale::languageToString(QLocale(language).language()), language);
    m_sessionBridged = usingSupervisorBridge();
    if (m_sessionBridged) {
        // Pure STT input layer: Gemini Live provides VAD and customVocabulary
        // inputAudioTranscription only. It gets zero tools, never reasons, and
        // any audio/text it generates is ignored; stateless TTS speaks the
        // headless CLI Supervisor's exact reply.
        systemText = QStringLiteral(
            "You are a silent speech transcriber. Never answer, converse, or explain. "
            "End each turn immediately in silence.");
    } else {
        declarations = voice::declarations();
        QString speak = QStringLiteral("\n\nNote: The roster above is only the initial snapshot when this voice session "
                                       "started. Call list_agents for current agent states unless a recent [crew] update "
                                       "just told you.") + langRule;
        if (m_handle.isEmpty()) {
            if (const QString recent = recentTranscriptContext(); !recent.isEmpty())
                speak += QStringLiteral("\n\nRecent conversation context:\n") + recent;
        }
        systemText = voice::instruction(agents) + speak;
    }
    QJsonObject resumption;
    if (!m_handle.isEmpty())
        resumption.insert("handle", m_handle);
    QJsonObject setup{
        {"model", m_options.model},
        {"generationConfig",
         QJsonObject{{"responseModalities", QJsonArray{"AUDIO"}},
                     {"thinkingConfig", QJsonObject{{"thinkingLevel", QStringLiteral("MINIMAL")}}},
                     {"speechConfig",
                      QJsonObject{{"languageCode", language},
                                  {"voiceConfig",
                                   QJsonObject{{"prebuiltVoiceConfig",
                                                QJsonObject{{"voiceName", m_options.voiceName}}}}}}}}},
        {"realtimeInputConfig",
         QJsonObject{{"automaticActivityDetection",
                      QJsonObject{{"startOfSpeechSensitivity", QStringLiteral("START_SENSITIVITY_HIGH")},
                                  {"endOfSpeechSensitivity", QStringLiteral("END_SENSITIVITY_HIGH")},
                                  {"silenceDurationMs", 350}}}}},
        {"systemInstruction", QJsonObject{{"parts", QJsonArray{QJsonObject{{"text", systemText}}}}}},
        {"inputAudioTranscription",
         QJsonObject{{"customVocabulary", vocabulary}, {"languageCodes", QJsonArray{language}}}},
        {"sessionResumption", resumption},
        {"contextWindowCompression", QJsonObject{{"slidingWindow", QJsonObject{}}}},
    };
    if (!declarations.isEmpty())
        setup.insert(QStringLiteral("tools"), QJsonArray{QJsonObject{{"functionDeclarations", declarations}}});
    if (!m_sessionBridged)
        setup.insert(QStringLiteral("outputAudioTranscription"), QJsonObject{});
    send({{"setup", setup}});
}

void Voice::send(const QJsonObject &message) {
    if (m_socket && m_socket->state() == QAbstractSocket::ConnectedState)
        m_socket->sendTextMessage(QString::fromUtf8(QJsonDocument(message).toJson(QJsonDocument::Compact)));
}

void Voice::hear(const QByteArray &pcm) {
    // A file waits while the supervisor answers, so what it says next
    // doesn't talk over it.
    if (m_input)
        m_input->setHeld(!m_bargeIn && (m_state == "speaking" || !m_calls.isEmpty() || m_bridgedWaiting > 0 || m_ttsBusy || m_awaitingReply));
    if (!m_ready || m_muted)
        return;
    // No echo cancellation: on speakers it would hear itself.
    if (m_state == "speaking" && !m_bargeIn)
        return;
    if (m_localSttActive && m_localStt) {
        m_localStt->pushPcm(pcm);
        return;
    }
    send({{"realtimeInput",
           QJsonObject{{"audio", QJsonObject{{"mimeType", "audio/pcm;rate=16000"},
                                             {"data", QString::fromLatin1(pcm.toBase64())}}}}}});
}

void Voice::received(const QByteArray &data) {
    const QJsonObject message = QJsonDocument::fromJson(data).object();
    if (message.contains("setupComplete")) {
        m_ready = true;
        m_backoff = 1;
        m_error.clear();
        ++m_connections;
        if (!m_sessionBridged) {
            if (!m_introduce.isEmpty())
                tell(std::exchange(m_introduce, QString()));
            // What was typed while it connected (standalone mode).
            for (const QString &msg : std::exchange(m_outbox, {}))
                tell(msg);
            // Surface any agents already waiting for permission/input when voice starts fresh (standalone only).
            if (!usingSupervisorBridge()) {
                if (m_voiceOn && m_handle.isEmpty())
                    m_announcer.seedWaiting(m_agents->agents());
                if (!m_lastFocusedId.isEmpty() && !m_lastSentScreen.contains(m_lastFocusedId))
                    scheduleScreenUpdate(m_lastFocusedId, 300);
            }
        } else {
            m_introduce.clear();
            m_outbox.clear();
        }
    }
    if (const QJsonObject update = message.value("sessionResumptionUpdate").toObject();
        update.value("resumable").toBool() && !update.value("newHandle").toString().isEmpty())
        m_handle = update.value("newHandle").toString();
    if (message.contains("toolCall"))
        toolCall(message.value("toolCall").toObject());
    for (const QJsonValue &id : message.value("toolCallCancellation").toObject().value("ids").toArray())
        m_calls.remove(id.toString());

    const QJsonObject content = message.value("serverContent").toObject();
    const bool bridged = m_sessionBridged || usingSupervisorBridge();
    if (bridged && message.contains("voiceActivity")) {
        const QString vaType = message.value("voiceActivity").toObject().value("type").toString();
        if (vaType == QLatin1String("ACTIVITY_START")) {
            m_bridgedActivityEnded = false;
            m_bridgedFlushTimer.stop();
            // Barge-in as soon as VAD detects the user started speaking.
            if (m_ttsBusy || m_ttsPlaying || !m_ttsQueue.isEmpty() || m_activeTtsTurn > 0 || (m_speaker && m_speaker->playing())) {
                abortTtsRequest();
                if (m_speaker && m_speaker->playing())
                    m_speaker->flush();
            }
            m_lastHeard = now();
        } else if (vaType == QLatin1String("ACTIVITY_END")) {
            // Gemini Live often stays silent without sending modelTurn or
            // turnComplete; flush the verbatim transcription after a brief
            // settle window (shorter when transcription has already arrived).
            m_bridgedActivityEnded = true;
            m_bridgedFlushTimer.start(m_bridgedHeard.trimmed().isEmpty() ? bridgedSettleMs : bridgedSettleFastMs);
        }
    }
    if (const QString heard = content.value("inputTranscription").toObject().value("text").toString(); !heard.isEmpty()) {
        if (bridged) {
            // Barge-in: user started speaking while stateless TTS or a streaming turn is active.
            if (m_ttsBusy || m_ttsPlaying || !m_ttsQueue.isEmpty() || m_activeTtsTurn > 0 || (m_speaker && m_speaker->playing())) {
                abortTtsRequest();
                if (m_speaker && m_speaker->playing())
                    m_speaker->flush();
            }
            m_bridgedHeard += heard;
            if (m_bridgedActivityEnded)
                m_bridgedFlushTimer.start(bridgedSettleFastMs);
        } else {
            note("you", heard, true);
            if (!m_modelTalking) {
                m_expectingReply = true;
                m_waitingSince = now();
            }
        }
        m_lastHeard = now();
        m_silentSinceTurn = 0;
    }
    bool sawBridgedModelOutput = false;
    for (const QJsonValue &part : content.value("modelTurn").toObject().value("parts").toArray()) {
        const QJsonObject inline_ = part.toObject().value("inlineData").toObject();
        if (!inline_.value("mimeType").toString().startsWith(QLatin1String("audio/pcm")))
            continue;
        if (bridged) {
            // Bridged mode: Gemini Live is strictly STT; never play its audio.
            sawBridgedModelOutput = true;
            continue;
        }
        const QByteArray pcm = QByteArray::fromBase64(inline_.value("data").toString().toLatin1());
        m_audioReceived += pcm.size();
        m_modelTalking = true;
        m_awaitingReply = m_expectingReply = false;
        m_lastSpoke = now();
        // Typed, its words are read, not heard.
        if (m_speaker && m_voiceOn)
            m_speaker->play(pcm);
    }
    if (const QString said = content.value("outputTranscription").toObject().value("text").toString(); !said.isEmpty()) {
        if (bridged) {
            sawBridgedModelOutput = true;
        } else {
            note("crew", said, true);
            m_awaitingReply = m_expectingReply = false;
            m_modelTalking = true;
            m_lastSpoke = now();
        }
    }
    if (bridged && sawBridgedModelOutput && !m_bridgedHeard.trimmed().isEmpty() && !m_bridgedFlushTimer.isActive()) {
        // VAD detected end-of-speech and Gemini started a discarded model turn:
        // flush the verbatim transcription after a brief settle window rather
        // than waiting for a long discarded turn to finish.
        m_bridgedFlushTimer.start(bridgedSettleFastMs);
    }
    if (content.value("interrupted").toBool()) {
        qCDebug(voiceLog) << "interrupted";
        if (bridged)
            abortTtsRequest();
        if (m_speaker)
            m_speaker->flush();
        m_modelTalking = false;
        if (!bridged)
            endTurn();
    }
    // The turn before a tool's reply ends too; the reply comes as a new one.
    if (content.value("turnComplete").toBool()) {
        qCDebug(voiceLog) << "turn complete; sound received so far:" << m_audioReceived << "bytes";
        m_modelTalking = false;
        if (bridged) {
            m_expectingReply = false;
            flushBridgedHeard();
        } else if (!m_awaitingReply) {
            m_expectingReply = false;
            endTurn();
        }
    }
    updateState();

    if (message.contains("goAway") && m_on)
        reconnect(true);
}

void Voice::toolCall(const QJsonObject &call) {
    for (const QJsonValue &value : call.value("functionCalls").toArray()) {
        const QJsonObject function = value.toObject();
        const QString id = function.value("id").toString(), name = function.value("name").toString();
        m_calls.insert(id);
        qCDebug(voiceLog).noquote() << "tool" << name
                                    << QJsonDocument(function.value("args").toObject()).toJson(QJsonDocument::Compact);
        QPointer<Voice> guard(this);
        const QPointer<QWebSocket> socket = m_socket;
        auto finishTool = [this, guard, socket, id, name](const QJsonObject &response, const QString &action) {
            // Cancelled, or the connection it came on is gone.
            if (!guard || !m_calls.remove(id) || socket != m_socket)
                return;
            if (!action.isEmpty())
                note("action", action);
            qCDebug(voiceLog).noquote()
                << "response" << name
                << QString::fromUtf8(QJsonDocument(response).toJson(QJsonDocument::Compact)).left(300);
            send({{"toolResponse",
                   QJsonObject{{"functionResponses",
                                QJsonArray{QJsonObject{{"id", id},
                                                       {"name", name},
                                                       {"response", response},
                                                       {"scheduling", "WHEN_IDLE"}}}}}}});
            m_awaitingReply = true;
            m_waitingSince = now();
            updateState();
        };
        if (m_sessionBridged || usingSupervisorBridge()) {
            // Bridged mode declares no tools; refuse any stray tool call.
            finishTool({{"error", QStringLiteral("Tools are disabled in bridged voice mode.")}}, {});
            continue;
        }
        m_tools.call(name, function.value("args").toObject(), finishTool);
    }
    updateState();
}

// Tells the supervisor what changed, once nobody's talking.
void Voice::announce() {
    if (usingSupervisorBridge()) {
        m_announcer.clear();
        return;
    }
    if (!m_ready || m_state != "listening" || m_announcing || !m_announcer.pending())
        return;
    if (now() - m_lastHeard < 1500 || now() - m_lastSpoke < 500)
        return;
    QStringList ids;
    const QString text = m_announcer.take(&ids);
    for (const QString &line : text.split('\n'))
        note("status", line.startsWith(QLatin1String("[crew] ")) ? line.mid(7) : line);
    const QList<voice::Agent> all = m_agents->agents();
    QList<voice::Agent> targets;
    QSet<QString> seen;
    for (const QString &id : std::as_const(ids)) {
        if (seen.contains(id) || targets.size() >= 4)
            continue;
        seen.insert(id);
        voice::Agent found;
        found.id = id;
        for (const voice::Agent &a : all)
            if (a.id == id) {
                found = a;
                break;
            }
        targets << found;
    }
    if (targets.isEmpty()) {
        tell(text);
        updateState();
        return;
    }
    m_announcing = true;
    auto screens = std::make_shared<QVector<QStringList>>(targets.size());
    auto remaining = std::make_shared<int>(targets.size());
    QPointer<Voice> guard(this);
    const QPointer<QWebSocket> socket = m_socket;
    for (int i = 0; i < targets.size(); ++i) {
        const QString id = targets[i].id;
        m_agents->screen(id, [this, guard, socket, text, targets, screens, remaining, i](const QStringList &rows) {
            if (!guard)
                return;
            (*screens)[i] = rows;
            if (--(*remaining) > 0)
                return;
            m_announcing = false;
            if (!m_ready || socket != m_socket)
                return;
            QString payload = text;
            for (int j = 0; j < targets.size(); ++j) {
                const voice::Agent &agent = targets[j];
                const auto request = agent.observation.value("request").toObject();
                if (agent.state == QLatin1String("needs you") && !request.isEmpty())
                    payload += QStringLiteral("\n[crew] Pending request for %1: %2").arg(
                        agent.name, QString::fromUtf8(QJsonDocument(request).toJson(QJsonDocument::Compact)));
                const QString tail = trimScreen((*screens)[j], 30);
                if (!tail.isEmpty()) {
                    m_lastSentScreen.insert(agent.id, tail);
                    m_dirtyScreens.remove(agent.id);
                    const QString label = agent.name.isEmpty() ? agent.id : agent.name;
                    const QString where = agent.computer.isEmpty() ? QString() : QStringLiteral(" (on %1)").arg(agent.computer);
                    payload += QStringLiteral("\n\n[crew] Current screen of %1%2:\n%3").arg(label, where, tail);
                }
            }
            tell(payload);
            updateState();
        });
    }
}

// Delivers announcements in typed mode (voice off) without opening a Live socket.
// Always posts an instant notice line, then runs a fast streaming summary with
// each announced agent's screen tail so both `needs you` and `done` updates say
// concisely what happened.
void Voice::announceTyped() {
    if (usingSupervisorBridge()) {
        m_announcer.clear();
        return;
    }
    if (m_textBusy || m_announcing || !m_announcer.pending())
        return;
    QStringList ids;
    const QString text = m_announcer.take(&ids);
    if (text.isEmpty())
        return;
    for (const QString &line : text.split('\n'))
        note("status", line.startsWith(QLatin1String("[crew] ")) ? line.mid(7) : line);
    const QList<voice::Agent> all = m_agents->agents();
    for (const QString &id : std::as_const(ids)) {
        for (const voice::Agent &a : all)
            if (a.id == id && a.state == QLatin1String("needs you"))
                m_noticedWaiting.insert(id);
    }
    if (m_options.textUrl.isEmpty() || key().isEmpty() || ids.isEmpty())
        return;

    QList<voice::Agent> targets;
    QSet<QString> seen;
    for (const QString &id : std::as_const(ids)) {
        if (seen.contains(id) || targets.size() >= 4)
            continue;
        seen.insert(id);
        voice::Agent found;
        found.id = id;
        for (const voice::Agent &a : all)
            if (a.id == id) {
                found = a;
                break;
            }
        targets << found;
    }
    if (targets.isEmpty())
        return;

    m_announcing = true;
    auto screens = std::make_shared<QVector<QStringList>>(targets.size());
    auto remaining = std::make_shared<int>(targets.size());
    auto fired = std::make_shared<bool>(false);
    QPointer<Voice> guard(this);
    auto finish = [this, guard, fired, text, targets, screens]() {
        if (!guard || *fired)
            return;
        *fired = true;
        m_announcing = false;
        if (m_on || m_textBusy)
            return;
        const auto live = m_agents->agents();
        QString payload = text;
        for (int i = 0; i < targets.size(); ++i) {
            const voice::Agent &agent = targets[i];
            const auto current = std::find_if(live.begin(), live.end(), [&](const auto &a) { return a.id == agent.id; });
            if (current == live.end() || current->state != agent.state || current->question != agent.question ||
                current->observation.value("request") != agent.observation.value("request")) {
                if (m_announcer.pending())
                    QTimer::singleShot(0, this, &Voice::announceTyped);
                return;
            }
            const auto request = agent.observation.value("request").toObject();
            if (agent.state == QLatin1String("needs you") && !request.isEmpty())
                payload += QStringLiteral("\n[crew] Pending request for %1: %2")
                               .arg(agent.name, QString::fromUtf8(QJsonDocument(request).toJson(QJsonDocument::Compact)));
            const QString tail = trimScreen((*screens)[i], 30);
            if (!tail.isEmpty()) {
                m_lastSentScreen.insert(agent.id, tail);
                const QString label = agent.name.isEmpty() ? agent.id : agent.name;
                const QString where = agent.computer.isEmpty() ? QString() : QStringLiteral(" (on %1)").arg(agent.computer);
                payload += QStringLiteral("\n\n[crew] Current screen of %1%2:\n%3").arg(label, where, tail);
            }
        }
        sendTextHttp(text, payload.mid(text.size()));
    };
    QTimer::singleShot(150, this, finish);
    for (int i = 0; i < targets.size(); ++i) {
        const QString id = targets[i].id;
        m_agents->screen(id, [guard, fired, screens, remaining, finish, i](const QStringList &rows) {
            if (!guard || *fired)
                return;
            (*screens)[i] = rows;
            if (--(*remaining) == 0)
                finish();
        });
    }
}

void Voice::scheduleScreenUpdate(const QString &id, qint64 delayMs) {
    if (!m_on || id.isEmpty())
        return;
    m_dirtyScreens.insert(id, now() + delayMs);
}

void Voice::flushScreenUpdates() {
    if (usingSupervisorBridge()) {
        m_dirtyScreens.clear();
        return;
    }
    if (!m_ready || m_state != "listening" || !m_calls.isEmpty() || m_awaitingReply || m_expectingReply
        || m_modelTalking || m_announcing || m_sendingScreenUpdate || m_dirtyScreens.isEmpty())
        return;
    if (m_silentSinceTurn >= 3)
        return;
    const qint64 t = now();
    QString readyId;
    for (auto it = m_dirtyScreens.constBegin(); it != m_dirtyScreens.constEnd(); ++it) {
        if (it.value() <= t) {
            const qint64 lastSent = m_lastSilentAt.value(it.key(), 0);
            if (lastSent > 0 && t - lastSent < 10000)
                continue;
            readyId = it.key();
            break;
        }
    }
    if (readyId.isEmpty())
        return;
    m_dirtyScreens.remove(readyId);

    voice::Agent target;
    for (const voice::Agent &a : m_agents->agents())
        if (a.id == readyId) {
            target = a;
            break;
        }
    if (target.id.isEmpty())
        return;

    m_sendingScreenUpdate = true;
    QPointer<Voice> guard(this);
    const QPointer<QWebSocket> socket = m_socket;
    m_agents->screen(readyId, [this, guard, socket, target](const QStringList &rows) {
        if (!guard)
            return;
        m_sendingScreenUpdate = false;
        if (!m_ready || socket != m_socket)
            return;
        QString tail = trimScreen(rows, 15);
        if (tail.size() > 1200)
            tail = tail.right(1200);
        if (tail.isEmpty() || tail == m_lastSentScreen.value(target.id))
            return;
        m_lastSentScreen.insert(target.id, tail);
        m_lastSilentAt.insert(target.id, now());
        ++m_silentSinceTurn;
        tellSilent(QStringLiteral("[crew] Screen update for %1 (on %2):\n%3").arg(target.name, target.computer, tail));
    });
}

// Says something to the supervisor as Crew, which it answers out loud.
void Voice::tell(const QString &text) {
    send({{"clientContent",
           QJsonObject{{"turns", QJsonArray{QJsonObject{{"role", "user"},
                                                        {"parts", QJsonArray{QJsonObject{{"text", text}}}}}}},
                       {"turnComplete", true}}}});
    m_awaitingReply = true;
    m_waitingSince = now();
}

// Sends background terminal context without triggering a reply.
void Voice::tellSilent(const QString &text) {
    send({{"clientContent",
           QJsonObject{{"turns", QJsonArray{QJsonObject{{"role", "user"},
                                                        {"parts", QJsonArray{QJsonObject{{"text", text}}}}}}},
                       {"turnComplete", false}}}});
}

void Voice::syncBridgeMode() {
    if (!m_on || !m_ready || !m_calls.isEmpty() || m_bridgedWaiting > 0)
        return;
    if (m_sessionBridged == usingSupervisorBridge() && m_localSttActive == useLocalStt())
        return;
    // Bridge mode changed (e.g. primary crewd connected or disconnected): drop
    // the resumption handle so setup installs the matching prompt and tools.
    abortTtsRequest();
    m_handle.clear();
    m_lastSentScreen.clear();
    m_retry.stop();
    if (m_speaker)
        m_speaker->flush();
    if (!useLocalStt() && key().isEmpty()) {
        fail(tr("The Supervisor needs a Gemini API key. Paste one in Settings, or put GEMINI_API_KEY=your-key in %1.")
                 .arg(QDir::toNativeSeparators(m_options.keyFile)));
        return;
    }
    reconnect(true);
}

void Voice::flushBridgedHeard() {
    m_bridgedFlushTimer.stop();
    m_bridgedActivityEnded = false;
    const QString heard = std::exchange(m_bridgedHeard, QString()).trimmed();
    if (heard.isEmpty() || !usingSupervisorBridge())
        return;
    forwardToSupervisor(heard);
}

void Voice::forwardToSupervisor(const QString &message) {
    const QString clean = message.trimmed();
    if (clean.isEmpty() || !usingSupervisorBridge())
        return;
    warmUp();
    QPointer<Voice> guard(this);
    const int gen = m_sessionGen;
    const int turnId = ++m_ttsTurnId;
    ++m_bridgedWaiting;
    updateState();
    m_supervisorBridge(clean, [this, guard, gen, turnId](const QString &text, bool isFinal) {
        if (!guard || gen != m_sessionGen)
            return;
        if (isFinal && m_bridgedWaiting > 0)
            --m_bridgedWaiting;
        if (!m_voiceOn || !usingSupervisorBridge()) {
            updateState();
            return;
        }
        handleSupervisorUpdate(turnId, text, isFinal);
    });
}

void Voice::handleSupervisorUpdate(int turnId, const QString &text, bool isFinal) {
    if (turnId == m_abortedTtsTurn)
        return;
    if (text.trimmed().isEmpty()) {
        updateState();
        return;
    }
    if (turnId != m_activeTtsTurn) {
        abortTtsRequest();
        if (m_speaker && m_speaker->playing())
            m_speaker->flush();
        m_activeTtsTurn = turnId;
        m_ttsSpokenLen = 0;
        m_ttsSpokenPrefix.clear();
    } else if (!m_ttsSpokenPrefix.isEmpty() && !text.startsWith(m_ttsSpokenPrefix)) {
        // Streaming reply was replaced (e.g. after a tool call reset partial text).
        abortTtsRequest();
        if (m_speaker && m_speaker->playing())
            m_speaker->flush();
        m_activeTtsTurn = turnId;
        m_ttsSpokenLen = 0;
        m_ttsSpokenPrefix.clear();
    }
    const QStringList chunks = takeSpeakableSentences(text, m_ttsSpokenLen, isFinal);
    m_ttsSpokenPrefix = text.left(m_ttsSpokenLen);
    for (const QString &chunk : chunks)
        m_ttsQueue.append(chunk);
    if (!m_ttsBusy && !m_ttsQueue.isEmpty())
        pumpTtsQueue();
    else
        updateState();
}

void Voice::abortTtsRequest() {
    ++m_ttsGen;
    if (m_activeTtsTurn > 0)
        m_abortedTtsTurn = m_activeTtsTurn;
    m_activeTtsTurn = 0;
    m_ttsBusy = false;
    m_ttsPlaying = false;
    m_ttsBuf.clear();
    m_ttsQueue.clear();
    m_ttsSpokenLen = 0;
    m_ttsSpokenPrefix.clear();
    if (m_localTts)
        m_localTts->cancel();
    if (m_ttsReply) {
        QNetworkReply *reply = m_ttsReply;
        m_ttsReply = nullptr;
        reply->disconnect(this);
        reply->abort();
        reply->deleteLater();
    }
}

bool Voice::useLocalTts() const {
    return m_options.localTts || bool(m_options.makeLocalTts);
}

void Voice::ensureLocalTts() {
    if (m_localTts)
        return;
    m_localTts = m_options.makeLocalTts ? m_options.makeLocalTts(this) : new KokoroTtsEngine({}, {}, this);
    connect(m_localTts, &LocalTts::audioChunk, this, [this](int reqId, const QByteArray &pcm) {
        if (reqId != m_ttsGen || !m_voiceOn || pcm.isEmpty())
            return;
        m_audioReceived += pcm.size();
        m_ttsPlaying = true;
        m_lastSpoke = now();
        if (m_speaker)
            m_speaker->play(pcm);
        updateState();
    });
    connect(m_localTts, &LocalTts::finished, this, [this](int reqId) {
        if (reqId != m_ttsGen)
            return;
        m_ttsBusy = false;
        if (!m_ttsQueue.isEmpty()) {
            pumpTtsQueue();
            return;
        }
        m_ttsPlaying = false;
        updateState();
    });
    connect(m_localTts, &LocalTts::statusNotice, this, [this](const QString &text) {
        if (!text.isEmpty())
            note("status", text);
    });
    connect(m_localTts, &LocalTts::failed, this, [this](int reqId, const QString &reason) {
        if (reqId != m_ttsGen)
            return;
        m_ttsQueue.clear();
        m_ttsBusy = false;
        m_ttsPlaying = false;
        qCWarning(voiceLog).noquote() << "Local TTS failed:" << reason;
        note("status", tr("Couldn't speak reply: %1").arg(reason));
        updateState();
    });
}

void Voice::speakTts(const QString &text) {
    const QString clean = text.trimmed();
    abortTtsRequest();
    if (m_speaker && m_speaker->playing())
        m_speaker->flush();
    if (clean.isEmpty()) {
        updateState();
        return;
    }
    m_ttsQueue.append(clean);
    pumpTtsQueue();
}

void Voice::pumpTtsQueue() {
    if (m_ttsBusy || m_ttsQueue.isEmpty()) {
        updateState();
        return;
    }
    if (!m_voiceOn) {
        m_ttsQueue.clear();
        updateState();
        return;
    }
    if (useLocalTts()) {
        const QString clean = m_ttsQueue.takeFirst().trimmed();
        if (clean.isEmpty()) {
            pumpTtsQueue();
            return;
        }
        ensureLocalTts();
        const int gen = ++m_ttsGen;
        m_ttsBusy = true;
        updateState();
        m_localTts->synthesize(gen, clean, m_options.voiceName);
        return;
    }
    if (m_options.ttsUrl.isEmpty() || key().isEmpty()) {
        m_ttsQueue.clear();
        updateState();
        return;
    }
    const QString clean = m_ttsQueue.takeFirst().trimmed();
    if (clean.isEmpty()) {
        pumpTtsQueue();
        return;
    }
    if (!m_nam)
        m_nam = new QNetworkAccessManager(this);
    const QJsonObject body{
        {"contents",
         QJsonArray{QJsonObject{{"role", QStringLiteral("user")},
                                {"parts", QJsonArray{QJsonObject{{"text", clean}}}}}}},
        {"generationConfig",
         QJsonObject{{"responseModalities", QJsonArray{QStringLiteral("AUDIO")}},
                     {"speechConfig",
                      QJsonObject{{"voiceConfig",
                                   QJsonObject{{"prebuiltVoiceConfig",
                                                QJsonObject{{"voiceName", m_options.voiceName}}}}}}}}},
    };
    QNetworkRequest request(m_options.ttsUrl);
    request.setRawHeader("x-goog-api-key", key().toUtf8());
    request.setHeader(QNetworkRequest::ContentTypeHeader, QByteArrayLiteral("application/json"));
    request.setTransferTimeout(25000);
    const int gen = ++m_ttsGen;
    m_ttsBuf.clear();
    m_ttsBusy = true;
    updateState();
    QNetworkReply *reply = m_nam->post(request, QJsonDocument(body).toJson(QJsonDocument::Compact));
    m_ttsReply = reply;

    connect(reply, &QNetworkReply::readyRead, this, [this, gen, reply] {
        if (gen != m_ttsGen || reply != m_ttsReply)
            return;
        m_ttsBuf.append(reply->readAll());
        const int status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        if (status < 400)
            consumeTtsSse(gen, false);
    });
    connect(reply, &QNetworkReply::finished, this, [this, gen, reply] {
        reply->deleteLater();
        if (gen != m_ttsGen || reply != m_ttsReply)
            return;
        m_ttsReply = nullptr;
        m_ttsBuf.append(reply->readAll());
        const int status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        if (reply->error() != QNetworkReply::NoError || status >= 400) {
            QString detail = reply->errorString();
            const QJsonObject errObj = QJsonDocument::fromJson(m_ttsBuf).object();
            if (const QString msg = errObj.value(QStringLiteral("error")).toObject().value(QStringLiteral("message")).toString();
                !msg.isEmpty())
                detail = msg;
            m_ttsBuf.clear();
            m_ttsQueue.clear();
            m_ttsBusy = false;
            m_ttsPlaying = false;
            if (status == 401 || status == 403) {
                fail(tr("Gemini didn't accept the API key. Check it in Settings."));
            } else {
                qCWarning(voiceLog).noquote() << "TTS failed:" << detail;
                note("status", tr("Couldn't speak reply: %1").arg(detail));
                updateState();
            }
            return;
        }
        consumeTtsSse(gen, true);
        m_ttsBuf.clear();
        m_ttsBusy = false;
        if (!m_ttsQueue.isEmpty()) {
            // Pipeline the next sentence while Speaker is still playing the current buffer.
            pumpTtsQueue();
            return;
        }
        m_ttsPlaying = false;
        updateState();
    });
}

void Voice::consumeTtsSse(int gen, bool finalChunk) {
    if (gen != m_ttsGen)
        return;
    while (!m_ttsBuf.isEmpty()) {
        const qsizetype nl = m_ttsBuf.indexOf('\n');
        if (nl < 0 && !finalChunk)
            break;
        const QByteArray line = (nl >= 0 ? m_ttsBuf.left(nl) : m_ttsBuf).trimmed();
        if (nl >= 0)
            m_ttsBuf.remove(0, nl + 1);
        else
            m_ttsBuf.clear();
        if (!line.startsWith("data:"))
            continue;
        const QByteArray payload = line.mid(5).trimmed();
        if (payload.isEmpty() || payload == "[DONE]")
            continue;
        const QJsonObject ev = QJsonDocument::fromJson(payload).object();
        const QJsonArray candidates = ev.value(QStringLiteral("candidates")).toArray();
        if (candidates.isEmpty())
            continue;
        const QJsonArray parts =
            candidates.first().toObject().value(QStringLiteral("content")).toObject().value(QStringLiteral("parts")).toArray();
        for (const QJsonValue &v : parts) {
            const QJsonObject inline_ = v.toObject().value(QStringLiteral("inlineData")).toObject();
            if (inline_.isEmpty())
                continue;
            const QByteArray raw = QByteArray::fromBase64(inline_.value(QStringLiteral("data")).toString().toLatin1());
            const QByteArray pcm = extractPcmBytes(inline_.value(QStringLiteral("mimeType")).toString(), raw);
            if (pcm.isEmpty())
                continue;
            m_audioReceived += pcm.size();
            m_ttsPlaying = true;
            m_lastSpoke = now();
            if (m_speaker && m_voiceOn)
                m_speaker->play(pcm);
            updateState();
        }
        if (nl < 0)
            break;
    }
}

void Voice::abortTextRequest() {
    ++m_textGen;
    m_textBusy = false;
    m_textBuf.clear();
    m_turnModelParts = QJsonArray();
    if (m_textReply) {
        QNetworkReply *reply = m_textReply;
        m_textReply = nullptr;
        reply->disconnect(this);
        reply->abort();
        reply->deleteLater();
    }
}

void Voice::syncChatHistoryFromTranscript() {
    QJsonArray seeded;
    const qsizetype start = qMax<qsizetype>(0, m_transcript.size() - 12);
    for (qsizetype i = start; i < m_transcript.size(); ++i) {
        const QVariantMap item = m_transcript.at(i).toMap();
        const QString who = item.value(QStringLiteral("who")).toString();
        const QString text = item.value(QStringLiteral("text")).toString().trimmed();
        if (text.isEmpty() || (who != QLatin1String("you") && who != QLatin1String("crew")))
            continue;
        const QString role = who == QLatin1String("you") ? QStringLiteral("user") : QStringLiteral("model");
        if (seeded.isEmpty() && role != QLatin1String("user"))
            continue;
        seeded.append(QJsonObject{{"role", role}, {"parts", QJsonArray{QJsonObject{{"text", text}}}}});
    }
    if (!seeded.isEmpty())
        m_chatHistory = seeded;
}

QString Voice::recentTranscriptContext() const {
    QStringList lines;
    const qsizetype start = qMax<qsizetype>(0, m_transcript.size() - 8);
    for (qsizetype i = start; i < m_transcript.size(); ++i) {
        const QVariantMap item = m_transcript.at(i).toMap();
        const QString who = item.value(QStringLiteral("who")).toString();
        const QString text = item.value(QStringLiteral("text")).toString().trimmed();
        if (text.isEmpty() || (who != QLatin1String("you") && who != QLatin1String("crew")))
            continue;
        lines << (who == QLatin1String("you") ? QStringLiteral("User: ") : QStringLiteral("Supervisor: ")) + text;
    }
    return lines.join('\n');
}

void Voice::sendTextHttp(const QString &text, const QString &context) {
    if (!useLocalStt() && key().isEmpty()) {
        fail(tr("The Supervisor needs a Gemini API key. Paste one in Settings, or put GEMINI_API_KEY=your-key in %1.")
                 .arg(QDir::toNativeSeparators(m_options.keyFile)));
        return;
    }
    abortTextRequest();
    if (m_on && !m_voiceOn) {
        m_retry.stop();
        m_tick.stop();
        dropSocket();
        m_on = false;
        m_handle.clear();
    }
    m_failed = false;
    m_error.clear();
    if (!m_nam)
        m_nam = new QNetworkAccessManager(this);
    m_chatHistory.append(QJsonObject{
        {"role", QStringLiteral("user")},
        {"parts", QJsonArray{QJsonObject{{"text", text}}}},
    });
    while (m_chatHistory.size() > 24)
        m_chatHistory.removeFirst();
    while (!m_chatHistory.isEmpty()) {
        const QJsonObject first = m_chatHistory.first().toObject();
        const QJsonArray parts = first.value(QStringLiteral("parts")).toArray();
        const bool isFuncResp = !parts.isEmpty() && parts.first().toObject().contains(QStringLiteral("functionResponse"));
        if (first.value(QStringLiteral("role")).toString() == QLatin1String("user") && !isFuncResp)
            break;
        m_chatHistory.removeFirst();
    }
    m_turnScreen = context;
    m_turnIndex = int(m_chatHistory.size()) - 1;
    m_textBusy = true;
    m_textDepth = 0;
    m_waitingSince = now();
    updateState();
    startTextRequest(m_textGen);
}

void Voice::startTextRequest(int gen) {
    if (gen != m_textGen)
        return;
    const QList<voice::Agent> agents = m_agents->agents();
    const QString language = speaks();
    QString pendingBlock;
    for (const voice::Agent &a : agents) {
        const auto req = a.observation.value("request").toObject();
        if (a.state == QLatin1String("needs you") && !req.isEmpty())
            pendingBlock += QStringLiteral("\n[crew] Pending request for %1: %2")
                                .arg(a.name, QString::fromUtf8(QJsonDocument(req).toJson(QJsonDocument::Compact)));
    }
    const QString speak = QStringLiteral("\n\nNote: The roster above is a live, authoritative snapshot captured right "
                                         "now for this turn (superseding earlier turns in this chat).%1\n\nAlways reply "
                                         "in %2 (%3).")
                              .arg(pendingBlock, QLocale::languageToString(QLocale(language).language()), language);
    // Keep the screen through tool calls within this turn only. Replaying
    // old screenshots makes a resolved prompt look current on a follow-up.
    QJsonArray contents = m_chatHistory;
    if (!m_turnScreen.isEmpty() && m_turnIndex >= 0 && m_turnIndex < contents.size()) {
        auto turn = contents.at(m_turnIndex).toObject();
        auto parts = turn.value("parts").toArray();
        auto message = parts.first().toObject();
        message.insert("text", message.value("text").toString() + m_turnScreen);
        parts[0] = message;
        turn.insert("parts", parts);
        contents[m_turnIndex] = turn;
    }
    const QJsonObject body{
        {"systemInstruction",
         QJsonObject{{"parts", QJsonArray{QJsonObject{{"text", voice::instruction(agents) + speak}}}}}},
        {"tools", QJsonArray{QJsonObject{{"functionDeclarations", voice::textDeclarations()}}}},
        {"contents", contents},
        {"generationConfig",
         QJsonObject{{"thinkingConfig", QJsonObject{{"thinkingLevel", QStringLiteral("MINIMAL")}}}}},
    };
    QNetworkRequest request(m_options.textUrl);
    request.setRawHeader("x-goog-api-key", key().toUtf8());
    request.setHeader(QNetworkRequest::ContentTypeHeader, QByteArrayLiteral("application/json"));
    request.setTransferTimeout(25000);
    m_textBuf.clear();
    m_turnModelParts = QJsonArray();
    QNetworkReply *reply = m_nam->post(request, QJsonDocument(body).toJson(QJsonDocument::Compact));
    m_textReply = reply;

    connect(reply, &QNetworkReply::readyRead, this, [this, gen, reply] {
        if (gen != m_textGen || reply != m_textReply)
            return;
        m_textBuf.append(reply->readAll());
        const int status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        if (status < 400)
            consumeTextSse(gen, false);
    });
    connect(reply, &QNetworkReply::finished, this, [this, gen, reply] {
        reply->deleteLater();
        if (gen != m_textGen || reply != m_textReply)
            return;
        m_textReply = nullptr;
        m_textBuf.append(reply->readAll());

        const int status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        if (reply->error() != QNetworkReply::NoError || (status >= 400)) {
            QString detail = reply->errorString();
            const QJsonObject errObj = QJsonDocument::fromJson(m_textBuf).object();
            if (const QString msg = errObj.value(QStringLiteral("error")).toObject().value(QStringLiteral("message")).toString();
                !msg.isEmpty())
                detail = msg;
            m_textBuf.clear();
            m_textBusy = false;
            m_failed = true;
            m_error = (status == 401 || status == 403)
                          ? tr("Gemini didn't accept the API key. Check it in Settings.")
                          : tr("Gemini request failed: %1").arg(detail);
            endTurn();
            updateState();
            return;
        }
        consumeTextSse(gen, true);

        if (!m_turnModelParts.isEmpty())
            m_chatHistory.append(QJsonObject{{"role", QStringLiteral("model")}, {"parts", m_turnModelParts}});

        QList<QJsonObject> calls;
        for (const QJsonValue &v : std::as_const(m_turnModelParts)) {
            const QJsonObject obj = v.toObject();
            if (obj.contains(QStringLiteral("functionCall")))
                calls << obj.value(QStringLiteral("functionCall")).toObject();
        }
        if (calls.isEmpty() || m_textDepth >= 6) {
            endTurn();
            m_textBusy = false;
            updateState();
            if (!m_on && !m_voiceOn && m_announcer.pending() && (m_panelOpen || !m_chatHistory.isEmpty()))
                QTimer::singleShot(0, this, [this] { announceTyped(); });
            return;
        }

        ++m_textDepth;
        auto responses = std::make_shared<QVector<QJsonObject>>(calls.size());
        auto remaining = std::make_shared<int>(calls.size());
        QPointer<Voice> guard(this);
        for (int i = 0; i < calls.size(); ++i) {
            const QString name = calls[i].value(QStringLiteral("name")).toString();
            const QJsonObject args = calls[i].value(QStringLiteral("args")).toObject();
            const QString callId = calls[i].value(QStringLiteral("id")).toString();
            qCDebug(voiceLog).noquote() << "text tool" << name << QJsonDocument(args).toJson(QJsonDocument::Compact);
            m_tools.call(name, args,
                         [this, guard, gen, i, name, callId, responses, remaining](const QJsonObject &response,
                                                                                   const QString &action) {
                             if (!guard || gen != m_textGen)
                                 return;
                             if (!action.isEmpty())
                                 note("action", action);
                             QJsonObject fr{{"name", name}, {"response", response}};
                             if (!callId.isEmpty())
                                 fr.insert(QStringLiteral("id"), callId);
                             (*responses)[i] = QJsonObject{{"functionResponse", fr}};
                             if (--(*remaining) == 0) {
                                 QJsonArray parts;
                                 for (const QJsonObject &part : *responses)
                                     parts.append(part);
                                 m_chatHistory.append(
                                     QJsonObject{{"role", QStringLiteral("user")}, {"parts", parts}});
                                 startTextRequest(gen);
                             }
                         });
        }
    });
}

void Voice::consumeTextSse(int gen, bool finalChunk) {
    if (gen != m_textGen)
        return;
    while (!m_textBuf.isEmpty()) {
        const qsizetype nl = m_textBuf.indexOf('\n');
        if (nl < 0 && !finalChunk)
            break;
        QByteArray line = (nl >= 0 ? m_textBuf.left(nl) : m_textBuf).trimmed();
        if (nl >= 0)
            m_textBuf.remove(0, nl + 1);
        else
            m_textBuf.clear();
        if (!line.startsWith("data:"))
            continue;
        const QByteArray payload = line.mid(5).trimmed();
        if (payload.isEmpty() || payload == "[DONE]")
            continue;
        const QJsonObject ev = QJsonDocument::fromJson(payload).object();
        const QJsonArray candidates = ev.value(QStringLiteral("candidates")).toArray();
        if (candidates.isEmpty())
            continue;
        const QJsonArray parts =
            candidates.first().toObject().value(QStringLiteral("content")).toObject().value(QStringLiteral("parts")).toArray();
        for (const QJsonValue &v : parts) {
            const QJsonObject part = v.toObject();
            // Merge plain text chunks without signatures so history stays compact;
            // preserve functionCall and thoughtSignature parts verbatim.
            if (part.contains(QStringLiteral("text")) && !part.value(QStringLiteral("thought")).toBool()
                && !part.contains(QStringLiteral("thoughtSignature"))) {
                const QString text = part.value(QStringLiteral("text")).toString();
                if (!text.isEmpty())
                    note("crew", text, true);
                if (!m_turnModelParts.isEmpty()) {
                    QJsonObject last = m_turnModelParts.last().toObject();
                    if (last.contains(QStringLiteral("text")) && !last.value(QStringLiteral("thought")).toBool()
                        && !last.contains(QStringLiteral("thoughtSignature"))) {
                        last[QStringLiteral("text")] = last.value(QStringLiteral("text")).toString() + text;
                        m_turnModelParts.last() = last;
                        continue;
                    }
                }
                m_turnModelParts.append(part);
            } else {
                if (part.contains(QStringLiteral("text")) && !part.value(QStringLiteral("thought")).toBool()) {
                    const QString text = part.value(QStringLiteral("text")).toString();
                    if (!text.isEmpty())
                        note("crew", text, true);
                }
                m_turnModelParts.append(part);
            }
        }
        if (nl < 0)
            break;
    }
}

void Voice::note(const QString &who, const QString &text, bool append) {
    if (append && m_openWho == who && !m_transcript.isEmpty()) {
        QVariantMap last = m_transcript.last().toMap();
        last["text"] = last.value("text").toString() + text;
        m_transcript.last() = last;
        emit transcriptChanged();
        return;
    }
    endTurn();
    QString trimmed = text;
    if (append) {
        int i = 0;
        while (i < trimmed.size() && trimmed[i].isSpace())
            ++i;
        if (i > 0)
            trimmed.remove(0, i);
    }
    if (trimmed.isEmpty())
        return;
    const qint64 at = QDateTime::currentMSecsSinceEpoch();
    m_transcript.append(QVariantMap{{"who", who}, {"text", trimmed}, {"at", at}});
    if (m_transcript.size() > transcriptLimit)
        m_transcript.removeFirst();
    if (append)
        m_openWho = who;
    else if (who != QLatin1String("status"))
        emit said(who, trimmed, at);
    else
        qCDebug(voiceLog).noquote() << who + ":" << trimmed;
    emit transcriptChanged();
}

// The line being said is over; the next starts a new one.
void Voice::endTurn() {
    if (m_openWho.isEmpty() || m_transcript.isEmpty()) {
        m_openWho.clear();
        return;
    }
    const QVariantMap last = m_transcript.last().toMap();
    const QString who = std::exchange(m_openWho, QString());
    qCDebug(voiceLog).noquote() << who + ":" << last.value("text").toString();
    emit said(who, last.value("text").toString(), last.value("at").toLongLong());
}

void Voice::adoptTranscript(const QVariantList &said) {
    QVariantList next;
    for (const QVariant &v : said) {
        QVariantMap entry = v.toMap();
        entry.insert("who", entry.value("kind"));
        next.append(entry);
    }
    if (!m_openWho.isEmpty() && !m_transcript.isEmpty())
        next.append(m_transcript.last());
    while (next.size() > transcriptLimit)
        next.removeFirst();
    if (next == m_transcript)
        return;
    m_transcript = next;
    emit transcriptChanged();
}

void Voice::updateState() {
    const bool speakerPlaying = m_speaker && m_speaker->playing();
    const QString state = m_failed                                                     ? QStringLiteral("error")
        : m_textBusy                                                                   ? QStringLiteral("thinking")
        : !m_on                                                                        ? QStringLiteral("off")
        : !m_ready                                                                     ? QStringLiteral("connecting")
        : speakerPlaying || m_modelTalking || m_ttsPlaying                                          ? QStringLiteral("speaking")
        : !m_calls.isEmpty() || m_bridgedWaiting > 0 || m_ttsBusy || !m_ttsQueue.isEmpty() || m_awaitingReply || m_expectingReply ? QStringLiteral("thinking")
                                                                                       : QStringLiteral("listening");
    if (state == m_state && !(state == "error" || state == "connecting"))
        return;
    if (state != m_state)
        qCDebug(voiceLog).noquote() << "state" << state << m_error;
    m_state = state;
    emit stateChanged();
}
