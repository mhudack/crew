#pragma once

#include <QJsonObject>
#include <QObject>
#include <QPointer>
#include <QStringList>
#include <QTimer>
#include <QVariantList>

#include <functional>

#include "voicetools.h"

class ConfigStore;
class LocalStt;
class LocalTts;
class Speaker;
class VoiceInput;

// Local voice interface for the headless crewd Supervisor:
// on-device TinyASR for speech-to-text, crewd's Supervisor for reasoning,
// and on-device Kokoro-82M for speech synthesis (zero cloud voice APIs).
class Voice : public QObject {
    Q_OBJECT
    // off, connecting, listening, thinking, speaking or error.
    Q_PROPERTY(QString state READ state NOTIFY stateChanged)
    // Why it's in error, or status detail.
    Q_PROPERTY(QString error READ error NOTIFY stateChanged)
    // The voice conversation is active.
    Q_PROPERTY(bool on READ on NOTIFY stateChanged)
    // Microphone + spoken replies are on.
    Q_PROPERTY(bool voiceOn READ voiceOn WRITE setVoiceOn NOTIFY voiceOnChanged)
    // Whether the Supervisor panel is currently open in the UI.
    Q_PROPERTY(bool panelOpen READ panelOpen WRITE setPanelOpen NOTIFY panelOpenChanged)
    Q_PROPERTY(bool muted READ muted WRITE setMuted NOTIFY mutedChanged)
    // Let the person talk over the supervisor: with headphones only, as Qt
    // cancels no echo and it would hear itself.
    Q_PROPERTY(bool bargeIn READ bargeIn WRITE setBargeIn NOTIFY bargeInChanged)
    // The voice the supervisor speaks with, and the ones to choose from.
    Q_PROPERTY(QString voiceName READ voiceName WRITE setVoiceName NOTIFY voiceNameChanged)
    Q_PROPERTY(QStringList voices READ voices CONSTANT)
    // The language it listens in, as BCP-47: empty follows the computer's,
    // which is automaticLanguage. languages: [{code, name}].
    Q_PROPERTY(QString language READ language WRITE setLanguage NOTIFY languageChanged)
    Q_PROPERTY(QString automaticLanguage READ automaticLanguage CONSTANT)
    Q_PROPERTY(QString speaks READ speaks NOTIFY languageChanged)
    Q_PROPERTY(QVariantList languages READ languages CONSTANT)
    // The voice whose sample is being synthesized or played; empty when none.
    Q_PROPERTY(QString previewing READ previewing NOTIFY previewingChanged)
    // What was said, by whom, and what was done: [{who: you|crew|action|status, text}].
    Q_PROPERTY(QVariantList transcript READ transcript NOTIFY transcriptChanged)

public:
    struct Options {
        // Until another is chosen.
        QString voiceName = QStringLiteral("Puck");
        // The microphone and speaker; tests go without.
        bool audio = true;
        // A WAV to hear in place of the microphone.
        QString inputFile;
        // Where barge-in, the voice and the language are remembered; nowhere
        // when empty.
        QString settingsFile;
        // Flat config store (desktop config.json + Hub sync); takes precedence
        // over settingsFile when provided.
        ConfigStore *config = nullptr;
        // The computer's languages, best first: the system's when empty.
        QStringList systemLanguages;
        // Where voice preview samples are cached; nowhere when empty.
        QString cacheFolder;
        // Optional factory overrides for unit tests.
        std::function<LocalStt *(QObject *)> makeLocalStt;
        std::function<LocalTts *(QObject *)> makeLocalTts;
    };
    static Options fromEnvironment();

    Voice(VoiceAgents *agents, const Options &options, QObject *parent = nullptr);
    ~Voice() override;

    QString state() const { return m_state; }
    QString error() const { return m_error; }
    bool on() const { return m_on; }
    bool muted() const { return m_muted; }
    void setMuted(bool muted);
    bool bargeIn() const { return m_bargeIn; }
    void setBargeIn(bool bargeIn);
    QString voiceName() const { return m_options.voiceName; }
    // In a conversation, it goes on in the new voice, which says hello.
    void setVoiceName(const QString &name);
    // The same ones as the iPhone app's.
    static QStringList voices();
    // What to speak/hear, as BCP-47, from the computer's languages, best first.
    static QString spokenLanguage(const QStringList &languages);
    QString language() const { return m_language; }
    void setLanguage(const QString &code);
    QString automaticLanguage() const { return m_automatic; }
    QString speaks() const { return m_language.isEmpty() ? m_automatic : m_language; }
    QVariantList languages() const;
    // A language as people say it, in itself: "English (United States)".
    Q_INVOKABLE static QString languageName(const QString &code);
    // Synthesizes and plays a short sample of `name` locally via Kokoro-82M.
    Q_INVOKABLE void preview(const QString &name);
    QString previewing() const { return m_previewing; }
    QByteArray previewAudio() const { return m_previewAudio; }
    QVariantList transcript() const { return m_transcript; }
    void adoptTranscript(const QVariantList &said);

    // Thin voice bridge: forwards spoken/typed requests to the primary crewd's
    // headless Supervisor via the shared stream and streams/returns its reply.
    using SupervisorBridge = std::function<void(const QString &message, std::function<void(const QString &reply)> done)>;
    using SupervisorStreamBridge =
        std::function<void(const QString &message, std::function<void(const QString &text, bool isFinal)> update)>;
    using SupervisorAvailable = std::function<bool()>;
    void setSupervisorBridge(SupervisorBridge bridge, SupervisorAvailable available = {});
    void setSupervisorStreamBridge(SupervisorStreamBridge bridge, SupervisorAvailable available = {});
    bool usingSupervisorBridge() const;

    Q_INVOKABLE void start();
    Q_INVOKABLE void stop();
    Q_INVOKABLE void warmUp();
    Q_INVOKABLE void cooldown();
    Q_INVOKABLE void toggle() { setVoiceOn(!m_voiceOn); }
    bool voiceOn() const { return m_voiceOn; }
    void setVoiceOn(bool on);
    bool panelOpen() const { return m_panelOpen; }
    void setPanelOpen(bool open);
    Q_INVOKABLE void send(const QString &text);

    static QString withMentions(const QString &text, const QList<voice::Agent> &agents,
                                QStringList *mentionedIds = nullptr);
    static QString trimScreen(const QStringList &rows, int maxLines);

    // A piece of 16 kHz mono PCM16 sound from the microphone.
    void hear(const QByteArray &pcm);
    qint64 audioReceived() const { return m_audioReceived; }

signals:
    void said(const QString &who, const QString &text, qint64 at);
    void stateChanged();
    void mutedChanged();
    void bargeInChanged();
    void voiceNameChanged();
    void voiceOnChanged();
    void panelOpenChanged();
    void languageChanged();
    void previewingChanged();
    void transcriptChanged();

private:
    void saveSettings() const;
    void applyConfigFromStore();
    void setPreviewing(const QString &name);
    QString previewFile(const QString &name) const;
    void stopPreview();
    void startListening();
    void startAudio();
    void stopLocalStt();
    void startLocalStt();
    void updateLocalSttContext();
    void triggerBridgedBargeIn();
    void fail(const QString &reason);
    void updateState();
    void flushBridgedHeard();
    void forwardToSupervisor(const QString &message);
    void handleSupervisorUpdate(int turnId, const QString &text, bool isFinal);
    void speakTts(const QString &text);
    void pumpTtsQueue();
    void abortTtsRequest();
    void ensureLocalTts();
    void note(const QString &who, const QString &text, bool append = false);
    void endTurn();

    VoiceAgents *m_agents;
    Options m_options;

    QPointer<VoiceInput> m_input;
    Speaker *m_speaker = nullptr;
    LocalStt *m_localStt = nullptr;
    LocalTts *m_localTts = nullptr;

    QString m_state = QStringLiteral("off"), m_error;
    bool m_on = false, m_ready = false, m_failed = false;
    bool m_muted = false, m_bargeIn = false, m_voiceOn = false, m_panelOpen = false;
    QString m_language, m_automatic;

    QString m_previewing;
    QString m_previewVoice;
    QString m_previewSampleKey;
    int m_previewReqId = 0;
    QByteArray m_previewAudio;
    QHash<QString, QByteArray> m_samples;
    QTimer m_previewTimeout;

    qint64 m_audioReceived = 0;
    QVariantList m_transcript;
    QString m_openWho;

    SupervisorStreamBridge m_supervisorBridge;
    SupervisorAvailable m_supervisorAvailable;
    bool m_localSttActive = false;
    QString m_localSttPartial;
    int m_sessionGen = 0;
    int m_bridgedWaiting = 0;
    QString m_bridgedHeard;
    QTimer m_bridgedFlushTimer;

    QStringList m_ttsQueue;
    QString m_ttsSpokenPrefix;
    qsizetype m_ttsSpokenLen = 0;
    int m_ttsTurnId = 0;
    int m_activeTtsTurn = 0;
    int m_abortedTtsTurn = 0;
    bool m_ttsBusy = false;
    bool m_ttsPlaying = false;
    int m_ttsGen = 0;
};
