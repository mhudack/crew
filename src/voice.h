#pragma once

#include <QJsonObject>
#include <QObject>
#include <QPointer>
#include <QSet>
#include <QStringList>
#include <QTimer>
#include <QUrl>
#include <QVariantList>

#include "voicetools.h"

class ConfigStore;
class LocalStt;
class LocalTts;
class QNetworkAccessManager;
class QNetworkReply;
class QWebSocket;
class Speaker;
class VoiceInput;

// The voice supervisor: one spoken conversation, with Gemini Live, that
// hears the person, acts on every agent through the tools and talks back.
// share/voice/SPEC.md is the contract; the iPhone app keeps it too.
class Voice : public QObject {
    Q_OBJECT
    // off, connecting, listening, thinking, speaking or error.
    Q_PROPERTY(QString state READ state NOTIFY stateChanged)
    // Why it's in error, or why it's trying again.
    Q_PROPERTY(QString error READ error NOTIFY stateChanged)
    // The conversation is going, by voice or typed.
    Q_PROPERTY(bool on READ on NOTIFY stateChanged)
    // Voice mode: the microphone is heard and the supervisor is heard
    // speaking. Off, the same conversation goes on typed.
    Q_PROPERTY(bool voiceOn READ voiceOn WRITE setVoiceOn NOTIFY voiceOnChanged)
    // Whether the Supervisor panel is currently open in the UI.
    Q_PROPERTY(bool panelOpen READ panelOpen WRITE setPanelOpen NOTIFY panelOpenChanged)
    Q_PROPERTY(bool hasKey READ hasKey NOTIFY stateChanged)
    // Where the key goes.
    Q_PROPERTY(QString keyFile READ keyFile CONSTANT)
    Q_PROPERTY(bool muted READ muted WRITE setMuted NOTIFY mutedChanged)
    // Let the person talk over the supervisor: with headphones only, as Qt
    // cancels no echo and it would hear itself.
    Q_PROPERTY(bool bargeIn READ bargeIn WRITE setBargeIn NOTIFY bargeInChanged)
    // The voice the supervisor speaks with, and the ones to choose from.
    Q_PROPERTY(QString voiceName READ voiceName WRITE setVoiceName NOTIFY voiceNameChanged)
    Q_PROPERTY(QStringList voices READ voices CONSTANT)
    // The language it speaks and hears, as BCP-47: empty follows the
    // computer's, which is automaticLanguage. languages: [{code, name}].
    Q_PROPERTY(QString language READ language WRITE setLanguage NOTIFY languageChanged)
    Q_PROPERTY(QString automaticLanguage READ automaticLanguage CONSTANT)
    Q_PROPERTY(QString speaks READ speaks NOTIFY languageChanged)
    Q_PROPERTY(QVariantList languages READ languages CONSTANT)
    // The voice whose sample is being fetched or played; empty when none.
    Q_PROPERTY(QString previewing READ previewing NOTIFY previewingChanged)
    // Where the key comes from: environment, file, or nowhere yet (empty).
    Q_PROPERTY(QString keySource READ keySource NOTIFY stateChanged)
    // What was said, by whom, and what was done: [{who: you|crew|action|note, text}].
    Q_PROPERTY(QVariantList transcript READ transcript NOTIFY transcriptChanged)

public:
    struct Options {
        QUrl url;
        // Fast streaming text endpoint (SSE) used for typed messages while
        // voice is off. Empty falls back to the Live WebSocket.
        QUrl textUrl;
        // Stateless streaming TTS endpoint (SSE) used to read the headless
        // Supervisor's exact reply aloud when bridged.
        QUrl ttsUrl;
        // Empty: GEMINI_API_KEY, else the key file.
        QString key;
        QString keyFile;
        QString model = QStringLiteral("models/gemini-4-live");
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
        // Where voice samples are kept, once fetched; nowhere when empty.
        QString cacheFolder;
        // On-device TinyASR STT for bridged voice mode (no Gemini Live WebSocket).
        bool localStt = false;
        // Optional factory override for unit tests.
        std::function<LocalStt *(QObject *)> makeLocalStt;
        // On-device Kokoro-82M TTS for bridged voice mode (no Gemini TTS API).
        bool localTts = false;
        // Optional factory override for unit tests.
        std::function<LocalTts *(QObject *)> makeLocalTts;
    };
    // As the app runs it: the real endpoint, the key where SPEC.md puts it,
    // CREW_VOICE_INPUT and CREW_VOICE_URL.
    static Options fromEnvironment();

    Voice(VoiceAgents *agents, const Options &options, QObject *parent = nullptr);
    ~Voice() override;

    QString state() const { return m_state; }
    QString error() const { return m_error; }
    bool on() const { return m_on; }
    bool hasKey() const { return !key().isEmpty(); }
    QString keyFile() const { return m_options.keyFile; }
    bool muted() const { return m_muted; }
    void setMuted(bool muted);
    bool bargeIn() const { return m_bargeIn; }
    void setBargeIn(bool bargeIn);
    QString voiceName() const { return m_options.voiceName; }
    // In a conversation, it goes on in the new voice, which says hello.
    void setVoiceName(const QString &name);
    // The same ones as the iPhone app's.
    static QStringList voices();
    // What to speak, as BCP-47, from the computer's languages, best first.
    // Not from its region: American English in the UK is still American.
    static QString spokenLanguage(const QStringList &languages);
    QString language() const { return m_language; }
    // In a conversation, it goes on in the new language.
    void setLanguage(const QString &code);
    QString automaticLanguage() const { return m_automatic; }
    // What it speaks now.
    QString speaks() const { return m_language.isEmpty() ? m_automatic : m_language; }
    QVariantList languages() const;
    // A language as people say it, in itself: "English (United States)".
    Q_INVOKABLE static QString languageName(const QString &code);
    QString keySource() const;
    // Keeps the key in the key file, readable by the person only. An error,
    // or empty when it's saved.
    Q_INVOKABLE QString saveKey(const QString &key);
    // Says a sentence in `name`, the language it speaks, so it can be heard
    // before a conversation: from Gemini the first time, kept after. In a
    // conversation, the voice says hello itself instead.
    Q_INVOKABLE void preview(const QString &name);
    QString previewing() const { return m_previewing; }
    // The sound of the last sample, as it came.
    QByteArray previewAudio() const { return m_previewAudio; }
    QVariantList transcript() const { return m_transcript; }
    // The conversation as the stream has it, from whichever device it was
    // on; what's still being said here stays at the end.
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

    // Starts the conversation with voice on.
    Q_INVOKABLE void start();
    // Ends the conversation, voice and all.
    Q_INVOKABLE void stop();
    // Pre-warms TLS to Gemini when the Supervisor panel opens.
    Q_INVOKABLE void warmUp();
    // Keeps an idle Live connection warm briefly after closing the panel.
    Q_INVOKABLE void cooldown();
    // Voice on or off; the conversation starts with it if need be, and goes
    // on typed when it's turned off.
    Q_INVOKABLE void toggle() { setVoiceOn(!m_voiceOn); }
    bool voiceOn() const { return m_voiceOn; }
    void setVoiceOn(bool on);
    bool panelOpen() const { return m_panelOpen; }
    void setPanelOpen(bool open);
    // A typed message, which may @mention agents. Starts the conversation,
    // without voice, if it isn't going.
    Q_INVOKABLE void send(const QString &text);
    // The message as it goes to the model: with a [crew] line naming each
    // agent it @mentions.
    static QString withMentions(const QString &text, const QList<voice::Agent> &agents,
                                QStringList *mentionedIds = nullptr);
    static QString trimScreen(const QStringList &rows, int maxLines);

    // A piece of 16 kHz mono sound, as the microphone gives it.
    void hear(const QByteArray &pcm);
    // The supervisor's sound that has come, in bytes.
    qint64 audioReceived() const { return m_audioReceived; }
    // Whether it's said the session can be resumed, and how often it has connected.
    QString resumeHandle() const { return m_handle; }
    int connections() const { return m_connections; }

signals:
    // A line of the conversation, finished: for the stream.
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
    QString key() const;
    void stopPreview();
    void setPreviewing(const QString &name);
    QString previewFile(const QString &name) const;
    void saveSettings() const;
    void applyConfigFromStore();
    void connectNow();
    void reconnect(bool now);
    void dropSocket();
    void sendSetup();
    void send(const QJsonObject &message);
    void received(const QByteArray &data);
    void closed();
    void toolCall(const QJsonObject &call);
    void fail(const QString &reason);
    void updateState();
    void startInput();
    void stopInput();
    void startSession();
    void announce();
    void announceTyped();
    void noticeAlreadyWaiting();
    void flushScreenUpdates();
    void scheduleScreenUpdate(const QString &id, qint64 delayMs);
    void tell(const QString &text);
    void tellSilent(const QString &text);
    bool useLocalStt() const;
    void ensureLocalStt();
    void updateLocalSttContext();
    void triggerBridgedBargeIn();
    void syncBridgeMode();
    void flushBridgedHeard();
    void forwardToSupervisor(const QString &message);
    void handleSupervisorUpdate(int turnId, const QString &text, bool isFinal);
    void speakTts(const QString &text);
    void pumpTtsQueue();
    void consumeTtsSse(int gen, bool finalChunk);
    void abortTtsRequest();
    bool useLocalTts() const;
    void ensureLocalTts();
    void sendTextHttp(const QString &text, const QString &context = {});
    void startTextRequest(int gen);
    void consumeTextSse(int gen, bool finalChunk);
    void abortTextRequest();
    void syncChatHistoryFromTranscript();
    QString recentTranscriptContext() const;
    void note(const QString &who, const QString &text, bool append = false);
    void endTurn();

    VoiceAgents *m_agents;
    VoiceTools m_tools;
    VoiceAnnouncer m_announcer;
    Options m_options;

    QPointer<QWebSocket> m_socket;
    QPointer<VoiceInput> m_input;
    Speaker *m_speaker = nullptr;
    QNetworkAccessManager *m_nam = nullptr;
    QPointer<QNetworkReply> m_textReply;
    QByteArray m_textBuf;
    QJsonArray m_chatHistory;
    QString m_turnScreen;
    int m_turnIndex = -1;
    QJsonArray m_turnModelParts;
    bool m_textBusy = false;
    int m_textGen = 0;
    int m_textDepth = 0;
    QTimer m_cooldown;

    QString m_state = QStringLiteral("off"), m_error;
    bool m_on = false, m_ready = false, m_failed = false;
    bool m_muted = false, m_bargeIn = false, m_voiceOn = false, m_panelOpen = false;
    QSet<QString> m_noticedWaiting;
    // Typed before the session was ready.
    QStringList m_outbox;
    // The voice or language changed: what to tell it once connected, so
    // it's heard.
    QString m_introduce;
    QString m_language, m_automatic;
    // The sample: its own short connection, and what's come of it.
    QPointer<QWebSocket> m_preview;
    QString m_previewing;
    QByteArray m_previewAudio;
    QHash<QString, QByteArray> m_samples;
    QTimer m_previewTimeout;
    QString m_handle;
    int m_backoff = 1, m_connections = 0;
    QTimer m_retry, m_tick;

    // Where the conversation is.
    QSet<QString> m_calls;
    bool m_modelTalking = false, m_awaitingReply = false, m_expectingReply = false;
    bool m_announcing = false, m_sendingScreenUpdate = false;
    qint64 m_lastHeard = 0, m_lastSpoke = 0, m_waitingSince = 0;
    qint64 m_audioReceived = 0;
    // Screen awareness: debounced dirty terminals and last text sent per agent.
    QHash<QString, qint64> m_dirtyScreens;
    QHash<QString, QString> m_lastSentScreen;
    QHash<QString, qint64> m_lastSilentAt;
    int m_silentSinceTurn = 0;
    QString m_lastFocusedId;

    QVariantList m_transcript;
    QString m_openWho;
    SupervisorStreamBridge m_supervisorBridge;
    SupervisorAvailable m_supervisorAvailable;
    // Bridged pure-I/O voice state: on-device TinyASR (or Gemini Live when
    // localStt is disabled) provides STT; the CLI Supervisor is the only
    // reasoning system; stateless TTS reads its exact reply aloud.
    bool m_sessionBridged = false;
    bool m_localSttActive = false;
    LocalStt *m_localStt = nullptr;
    LocalTts *m_localTts = nullptr;
    QString m_localSttPartial;
    int m_sessionGen = 0;
    int m_bridgedWaiting = 0;
    bool m_bridgedActivityEnded = false;
    QString m_bridgedHeard;
    QTimer m_bridgedFlushTimer;
    QPointer<QNetworkReply> m_ttsReply;
    QByteArray m_ttsBuf;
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
