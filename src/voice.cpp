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
#include <QJsonDocument>
#include <QLocale>
#include <QLoggingCategory>
#include <QRegularExpression>
#include <QSaveFile>
#include <QSet>
#include <QStandardPaths>

#if QT_VERSION >= QT_VERSION_CHECK(6, 5, 0)
#if QT_CONFIG(permissions)
#include <QPermissions>
#endif
#endif

#include "config.h"
#include "voiceaudio.h"

Q_LOGGING_CATEGORY(voiceLog, "crew.voice", QtInfoMsg)

namespace {

constexpr int transcriptLimit = 200;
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
// so Kokoro TTS can start speaking sentence 1 while later sentences still stream.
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
            const QString candidate = fullText.mid(pos, i - pos).trimmed();
            split = candidate.size() >= 12;
        } else if ((ch == '.' || ch == '!' || ch == '?') && i + 1 < fullText.size() && fullText[i + 1].isSpace()) {
            const QString candidate = fullText.mid(pos, i - pos + 1).trimmed();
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

bool validLanguage(const QString &code) {
    static const QRegularExpression withCountry("^[a-z]{2,3}-[A-Z]{2}$");
    return withCountry.match(code).hasMatch();
}

const char *const spokenLanguages[] = {
    "ar-EG", "bn-IN", "da-DK", "de-DE", "en-AU", "en-GB", "en-IN", "en-US", "es-ES", "es-US",
    "fi-FI", "fr-CA", "fr-FR", "gu-IN", "hi-IN", "id-ID", "it-IT", "ja-JP", "kn-IN", "ko-KR",
    "ml-IN", "mr-IN", "nb-NO", "nl-NL", "pl-PL", "pt-BR", "ru-RU", "sv-SE", "ta-IN", "te-IN",
    "th-TH", "tr-TR", "uk-UA", "vi-VN", "zh-CN",
};

} // namespace

Voice::Options Voice::fromEnvironment() {
    Options options;
    const QString folder = QStandardPaths::writableLocation(QStandardPaths::GenericConfigLocation) + "/crew";
    options.settingsFile = folder + "/voice.json";
    options.cacheFolder = QStandardPaths::writableLocation(QStandardPaths::GenericCacheLocation) + "/crew/voices";
    options.inputFile = qEnvironmentVariable("CREW_VOICE_INPUT");
    return options;
}

Voice::Voice(VoiceAgents *agents, const Options &options, QObject *parent)
    : QObject(parent), m_agents(agents), m_options(options) {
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

    connect(m_agents, &VoiceAgents::changed, this, [this] {
        if (m_localSttActive && m_localStt && m_ready)
            updateLocalSttContext();
    });

    m_previewTimeout.setSingleShot(true);
    m_previewTimeout.setInterval(30000);
    connect(&m_previewTimeout, &QTimer::timeout, this, &Voice::stopPreview);

    m_bridgedFlushTimer.setSingleShot(true);
    m_bridgedFlushTimer.setInterval(bridgedSettleFastMs);
    connect(&m_bridgedFlushTimer, &QTimer::timeout, this, &Voice::flushBridgedHeard);
}

Voice::~Voice() {
    m_on = false;
    stopPreview();
    abortTtsRequest();
    stopLocalStt();
}

void Voice::setMuted(bool muted) {
    if (muted == m_muted)
        return;
    m_muted = muted;
    if (m_muted && m_localSttActive && m_localStt && m_ready)
        m_localStt->flush();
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
    return {QStringLiteral("Aoede"), QStringLiteral("Charon"), QStringLiteral("Fenrir"), QStringLiteral("Kore"),
            QStringLiteral("Leda"),  QStringLiteral("Orus"),   QStringLiteral("Puck"),   QStringLiteral("Zephyr")};
}

void Voice::setVoiceName(const QString &name) {
    if (name == m_options.voiceName || !voices().contains(name))
        return;
    m_options.voiceName = name;
    saveSettings();
    emit voiceNameChanged();
    if (m_on && m_voiceOn) {
        speakTts(tr("Hi, I'm %1.").arg(name));
    } else if (!m_on) {
        preview(name);
    }
}

QString Voice::spokenLanguage(const QStringList &languages) {
    QStringList supported;
    for (const char *code : spokenLanguages)
        supported << QString::fromLatin1(code);
    for (QString tag : languages) {
        tag.replace('_', '-');
        const QStringList parts = tag.split('-');
        const QString base = parts.value(0).toLower();
        QString region;
        for (int i = 1; i < parts.size(); ++i)
            if (parts[i].size() == 2)
                region = parts[i].toUpper();
        if (!region.isEmpty()) {
            const QString exact = base + '-' + region;
            if (supported.contains(exact))
                return exact;
        }
        for (const QString &code : supported)
            if (code.startsWith(base + '-'))
                return code;
    }
    return QStringLiteral("en-US");
}

QString Voice::languageName(const QString &code) {
    const QLocale locale(code);
    if (locale.language() == QLocale::C)
        return code;
    // Qt calls every English "American English" or "British English", which says the country twice.
    QString language = locale.language() == QLocale::English ? QStringLiteral("English")
                                                              : QLocale(locale.language()).nativeLanguageName();
    if (!language.isEmpty())
        language[0] = language[0].toUpper();
    return QStringLiteral("%1 (%2)").arg(language, locale.nativeTerritoryName());
}

QVariantList Voice::languages() const {
    QList<QPair<QString, QString>> list;
    for (const char *code : spokenLanguages) {
        const QString c = QString::fromLatin1(code);
        list.append({c, languageName(c)});
    }
    std::sort(list.begin(), list.end(),
              [](const auto &a, const auto &b) { return a.second.localeAwareCompare(b.second) < 0; });
    QVariantList out;
    for (const auto &item : list)
        out.append(QVariantMap{{"code", item.first}, {"name", item.second}});
    return out;
}

void Voice::setLanguage(const QString &code) {
    if (!code.isEmpty() && !validLanguage(code))
        return;
    const QString before = speaks();
    if (code == m_language)
        return;
    m_language = code;
    saveSettings();
    emit languageChanged();
    if (m_on && m_voiceOn && speaks() != before)
        startLocalStt();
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
    if (!file.open(QIODevice::WriteOnly))
        return;
    QJsonObject settings{{"bargeIn", m_bargeIn}, {"voice", m_options.voiceName}};
    if (!m_language.isEmpty())
        settings.insert("language", m_language);
    file.write(QJsonDocument(settings).toJson(QJsonDocument::Compact) + "\n");
    file.commit();
}

void Voice::setPreviewing(const QString &name) {
    if (name == m_previewing)
        return;
    m_previewing = name;
    emit previewingChanged();
}

QString Voice::previewFile(const QString &name) const {
    if (m_options.cacheFolder.isEmpty())
        return {};
    return m_options.cacheFolder + '/' + name + '-' + speaks() + QStringLiteral("-kokoro.pcm");
}

void Voice::stopPreview() {
    m_previewTimeout.stop();
    if (m_previewReqId != 0) {
        m_previewReqId = 0;
        if (m_localTts && !m_ttsBusy)
            m_localTts->cancel();
    }
    m_previewVoice.clear();
    m_previewSampleKey.clear();
    if (!m_speaker || !m_speaker->playing())
        setPreviewing({});
}

void Voice::preview(const QString &name) {
    if (m_on || !voices().contains(name))
        return;
    if (!m_options.audio && !m_options.makeLocalTts)
        return;
    stopPreview();
    if (m_speaker)
        m_speaker->flush();
    if (m_options.audio && !m_speaker) {
        m_speaker = new Speaker(this);
        connect(m_speaker, &Speaker::playingChanged, this, [this] {
            if (!m_on && !m_speaker->playing() && m_previewReqId == 0)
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

    ensureLocalTts();
    setPreviewing(name);
    m_previewAudio.clear();
    m_previewVoice = name;
    m_previewSampleKey = sampleKey;
    m_previewReqId = ++m_ttsGen;
    const QString line = tr("Hi, I'm %1. I'm the voice you'll talk with about your work in Crew.").arg(name);
    m_localTts->synthesize(m_previewReqId, line, name);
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
    if (nextVoice != m_options.voiceName && voices().contains(nextVoice)) {
        m_options.voiceName = nextVoice;
        emit voiceNameChanged();
    }
    const QString nextLanguage = m_options.config->voiceLanguage();
    const QString beforeSpoken = speaks();
    if (nextLanguage != m_language && (nextLanguage.isEmpty() || validLanguage(nextLanguage))) {
        m_language = nextLanguage;
        emit languageChanged();
        if (m_on && m_voiceOn && speaks() != beforeSpoken)
            startLocalStt();
    }
}

void Voice::setSupervisorBridge(SupervisorBridge bridge, SupervisorAvailable available) {
    if (!bridge) {
        m_supervisorBridge = {};
        m_supervisorAvailable = {};
        return;
    }
    setSupervisorStreamBridge(
        [b = std::move(bridge)](const QString &message, std::function<void(const QString &, bool)> update) {
            b(message, [update](const QString &reply) { update(reply, true); });
        },
        std::move(available));
}

void Voice::setSupervisorStreamBridge(SupervisorStreamBridge bridge, SupervisorAvailable available) {
    m_supervisorBridge = std::move(bridge);
    m_supervisorAvailable = std::move(available);
}

bool Voice::usingSupervisorBridge() const {
    return bool(m_supervisorBridge) && (!m_supervisorAvailable || m_supervisorAvailable());
}

void Voice::warmUp() {}

void Voice::cooldown() {}

void Voice::setPanelOpen(bool open) {
    if (open == m_panelOpen)
        return;
    m_panelOpen = open;
    emit panelOpenChanged();
}

void Voice::start() { setVoiceOn(true); }

void Voice::setVoiceOn(bool on) {
    if (on == m_voiceOn && (on ? m_on : true))
        return;
    if (on) {
        stopPreview();
        if (!usingSupervisorBridge()) {
            fail(tr("Connect to a computer running Crew to use the Supervisor."));
            return;
        }
        m_voiceOn = true;
        emit voiceOnChanged();
        startListening();
    } else {
        m_voiceOn = false;
        emit voiceOnChanged();
        stop();
    }
}

void Voice::startListening() {
    m_failed = false;
    m_error.clear();
    m_bridgedWaiting = 0;
    m_bridgedFlushTimer.stop();
    m_bridgedHeard.clear();
    m_localSttPartial.clear();
    m_on = true;
    m_ready = false;

    if (m_options.audio) {
        if (!m_speaker) {
            m_speaker = new Speaker(this);
            connect(m_speaker, &Speaker::playingChanged, this, &Voice::updateState);
        }
        if (m_options.inputFile.isEmpty()) {
#if QT_VERSION >= QT_VERSION_CHECK(6, 5, 0)
#if QT_CONFIG(permissions)
            const QMicrophonePermission mic;
            const auto status = qApp->checkPermission(mic);
            if (status == Qt::PermissionStatus::Undetermined) {
                qApp->requestPermission(mic, this, [this](const QPermission &p) {
                    if (!m_on || !m_voiceOn)
                        return;
                    if (p.status() == Qt::PermissionStatus::Granted)
                        startAudio();
                    else
                        fail(tr("Crew isn't allowed to use the microphone. Allow it in the system's privacy settings."));
                });
            } else if (status == Qt::PermissionStatus::Denied) {
                fail(tr("Crew isn't allowed to use the microphone. Allow it in the system's privacy settings."));
                return;
            } else {
                startAudio();
            }
#else
            startAudio();
#endif
#else
            startAudio();
#endif
        } else {
            startAudio();
        }
    }

    startLocalStt();
    updateState();
}

void Voice::startAudio() {
    if (!m_options.audio || m_input)
        return;
    m_input = m_options.inputFile.isEmpty() ? static_cast<VoiceInput *>(new Microphone(this))
                                            : static_cast<VoiceInput *>(new WavInput(m_options.inputFile, this));
    connect(m_input, &VoiceInput::chunk, this, &Voice::hear);
    connect(m_input, &VoiceInput::notice, this, [this](const QString &text) { note(QStringLiteral("status"), text); });
    if (!m_input->start()) {
        fail(m_input->error());
        return;
    }
}

void Voice::stop() {
    stopPreview();
    abortTtsRequest();
    stopLocalStt();
    if (m_input) {
        m_input->stop();
        m_input->deleteLater();
        m_input = nullptr;
    }
    if (m_speaker)
        m_speaker->flush();
    m_on = false;
    m_ready = false;
    m_failed = false;
    m_error.clear();
    if (m_voiceOn) {
        m_voiceOn = false;
        emit voiceOnChanged();
    }
    m_bridgedWaiting = 0;
    m_bridgedFlushTimer.stop();
    m_bridgedHeard.clear();
    m_localSttPartial.clear();
    endTurn();
    updateState();
}

void Voice::fail(const QString &reason) {
    stopPreview();
    abortTtsRequest();
    stopLocalStt();
    m_failed = true;
    m_error = reason;
    if (m_input) {
        m_input->stop();
        m_input->deleteLater();
        m_input = nullptr;
    }
    if (m_speaker)
        m_speaker->flush();
    m_on = false;
    m_ready = false;
    m_bridgedWaiting = 0;
    m_bridgedFlushTimer.stop();
    m_bridgedHeard.clear();
    m_localSttPartial.clear();
    if (m_voiceOn) {
        m_voiceOn = false;
        emit voiceOnChanged();
    }
    updateState();
}

void Voice::stopLocalStt() {
    ++m_sessionGen;
    m_ready = false;
    m_bridgedWaiting = 0;
    m_bridgedFlushTimer.stop();
    m_bridgedHeard.clear();
    m_localSttPartial.clear();
    if (m_localSttActive && m_localStt)
        m_localStt->stop();
    m_localSttActive = false;
}

void Voice::triggerBridgedBargeIn() {
    if (m_ttsBusy || m_ttsPlaying || !m_ttsQueue.isEmpty() || m_activeTtsTurn > 0
        || (m_speaker && m_speaker->playing())) {
        abortTtsRequest();
        if (m_speaker && m_speaker->playing())
            m_speaker->flush();
        updateState();
    }
}

void Voice::updateLocalSttContext() {
    if (!m_localStt || !m_localSttActive)
        return;
    QStringList names;
    QStringList details;
    for (const voice::Agent &a : m_agents->agents()) {
        if (!a.name.isEmpty() && !names.contains(a.name))
            names << a.name;
        if (!a.computer.isEmpty() && !details.contains(a.computer))
            details << a.computer;
    }
    m_localStt->updateContext(names.join(QStringLiteral(", ")), details.join(QStringLiteral(", ")));
}

void Voice::startLocalStt() {
    stopLocalStt();
    m_localSttActive = true;
    m_ready = false;
    if (!m_localStt) {
        m_localStt = m_options.makeLocalStt ? m_options.makeLocalStt(this) : new TinyAsrEngine({}, {}, this);
        connect(m_localStt, &LocalStt::ready, this, [this] {
            if (!m_localSttActive || !m_on)
                return;
            m_ready = true;
            m_error.clear();
            updateState();
        });
        connect(m_localStt, &LocalStt::partial, this, [this](const QString &text) {
            if (!m_localSttActive || !m_on || !m_voiceOn)
                return;
            m_localSttPartial = text;
            if (!text.trimmed().isEmpty()) {
                m_bridgedFlushTimer.stop();
                triggerBridgedBargeIn();
            }
        });
        connect(m_localStt, &LocalStt::committed, this, [this](const QString &text) {
            if (!m_localSttActive || !m_on || !m_voiceOn)
                return;
            const QString piece = text.trimmed();
            if (piece.isEmpty())
                return;
            triggerBridgedBargeIn();
            if (!m_bridgedHeard.isEmpty() && !m_bridgedHeard.endsWith(' '))
                m_bridgedHeard.append(' ');
            m_bridgedHeard.append(piece);
            m_localSttPartial.clear();
        });
        connect(m_localStt, &LocalStt::endOfUtterance, this, [this](double probability) {
            if (!m_localSttActive || !m_on || !m_voiceOn)
                return;
            if (probability > 0.5) {
                if (!m_bridgedHeard.trimmed().isEmpty())
                    m_bridgedFlushTimer.start(bridgedSettleFastMs);
            } else {
                // Mid-thought pause: hold until the speaker finishes their sentence.
                m_bridgedFlushTimer.stop();
            }
        });
        connect(m_localStt, &LocalStt::statusNotice, this, [this](const QString &text) {
            if (!m_localSttActive || !m_on || text.isEmpty())
                return;
            note("status", text);
        });
        connect(m_localStt, &LocalStt::failed, this, [this](const QString &reason) {
            if (!m_localSttActive || !m_on)
                return;
            fail(reason);
        });
    }

    QStringList names;
    QStringList details;
    for (const voice::Agent &a : m_agents->agents()) {
        if (!a.name.isEmpty() && !names.contains(a.name))
            names << a.name;
        if (!a.computer.isEmpty() && !details.contains(a.computer))
            details << a.computer;
    }
    m_localStt->start(speaks(), names.join(QStringLiteral(", ")), details.join(QStringLiteral(", ")));
    updateState();
}

QString Voice::withMentions(const QString &text, const QList<voice::Agent> &agents, QStringList *mentionedIds) {
    QStringList lines;
    QSet<QString> seen;
    QList<voice::Agent> byLength = agents;
    std::stable_sort(byLength.begin(), byLength.end(),
                     [](const voice::Agent &a, const voice::Agent &b) { return a.name.size() > b.name.size(); });
    static const QRegularExpression word(QStringLiteral("^[\\w.@-]+"));
    for (int at = text.indexOf('@'); at >= 0; at = text.indexOf('@', at + 1)) {
        if (at > 0 && text[at - 1].isLetterOrNumber())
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

QString Voice::trimScreen(const QStringList &rows, int maxLines) {
    QStringList out;
    for (qsizetype i = rows.size(); i-- > 0 && out.size() < maxLines;) {
        const QString line = rows[i].trimmed();
        if (!line.isEmpty())
            out.prepend(line);
    }
    return out.join('\n');
}

void Voice::send(const QString &text) {
    const QString clean = text.trimmed();
    if (clean.isEmpty())
        return;
    const QString wire = withMentions(clean, m_agents->agents());
    if (usingSupervisorBridge()) {
        if (!m_voiceOn) {
            // Typed mode while voice is off: post directly to the shared stream
            // without switching Voice into active listening/speaking state.
            m_supervisorBridge(wire, [](const QString &, bool) {});
            return;
        }
        forwardToSupervisor(wire);
        return;
    }
    if (m_supervisorBridge) {
        // Primary host is temporarily offline; post via the bridge so Backend's
        // stream outbox persists and delivers it once the primary reconnects.
        m_supervisorBridge(wire, [](const QString &, bool) {});
        return;
    }
    note(QStringLiteral("you"), clean);
    endTurn();
    fail(tr("Connect to a computer running Crew to use the Supervisor."));
}

void Voice::hear(const QByteArray &pcm) {
    if (m_input)
        m_input->setHeld(!m_bargeIn && (m_state == "speaking" || m_bridgedWaiting > 0 || m_ttsBusy));
    if (!m_on || !m_voiceOn || !m_ready || m_muted || !m_localSttActive || !m_localStt)
        return;
    // Without headphones, ignore the mic while Kokoro is playing so we don't hear ourselves.
    if (!m_bargeIn && (m_ttsPlaying || (m_speaker && m_speaker->playing())))
        return;
    m_localStt->pushPcm(pcm);
}

void Voice::flushBridgedHeard() {
    m_bridgedFlushTimer.stop();
    const QString heard = std::exchange(m_bridgedHeard, QString()).trimmed();
    if (heard.isEmpty() || !usingSupervisorBridge())
        return;
    forwardToSupervisor(heard);
}

void Voice::forwardToSupervisor(const QString &message) {
    const QString clean = message.trimmed();
    if (clean.isEmpty() || !usingSupervisorBridge())
        return;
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
    m_ttsQueue.clear();
    m_ttsSpokenLen = 0;
    m_ttsSpokenPrefix.clear();
    if (m_localTts)
        m_localTts->cancel();
}

void Voice::ensureLocalTts() {
    if (m_localTts)
        return;
    m_localTts = m_options.makeLocalTts ? m_options.makeLocalTts(this) : new KokoroTtsEngine({}, {}, this);
    connect(m_localTts, &LocalTts::audioChunk, this, [this](int reqId, const QByteArray &pcm) {
        if (pcm.isEmpty())
            return;
        if (m_previewReqId != 0 && reqId == m_previewReqId) {
            m_previewAudio.append(pcm);
            if (m_speaker)
                m_speaker->play(pcm);
            return;
        }
        if (reqId != m_ttsGen || !m_voiceOn)
            return;
        m_audioReceived += pcm.size();
        m_ttsPlaying = true;
        if (m_speaker)
            m_speaker->play(pcm);
        updateState();
    });
    connect(m_localTts, &LocalTts::finished, this, [this](int reqId) {
        if (m_previewReqId != 0 && reqId == m_previewReqId) {
            const QString key = m_previewSampleKey;
            const QString voice = m_previewVoice;
            m_previewReqId = 0;
            m_previewTimeout.stop();
            if (!m_previewAudio.isEmpty() && !key.isEmpty()) {
                m_samples.insert(key, m_previewAudio);
                if (const QString path = previewFile(voice); !path.isEmpty()) {
                    QDir().mkpath(QFileInfo(path).path());
                    QSaveFile file(path);
                    if (file.open(QIODevice::WriteOnly)) {
                        file.write(m_previewAudio);
                        file.commit();
                    }
                }
            }
            if (!m_speaker || !m_speaker->playing())
                setPreviewing({});
            return;
        }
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
        if (m_previewReqId != 0 && reqId == m_previewReqId) {
            qCWarning(voiceLog).noquote() << "Voice preview failed:" << reason;
            stopPreview();
            return;
        }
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
    const QString state = m_failed                                              ? QStringLiteral("error")
        : !m_on                                                                 ? QStringLiteral("off")
        : !m_ready                                                              ? QStringLiteral("connecting")
        : speakerPlaying || m_ttsPlaying                                        ? QStringLiteral("speaking")
        : m_bridgedWaiting > 0 || m_ttsBusy || !m_ttsQueue.isEmpty()            ? QStringLiteral("thinking")
                                                                                : QStringLiteral("listening");
    if (state == m_state && !(state == "error" || state == "connecting"))
        return;
    if (state != m_state)
        qCDebug(voiceLog).noquote() << "state" << state << m_error;
    m_state = state;
    emit stateChanged();
}
