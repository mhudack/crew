// Crew: Claude Code, Antigravity and Codex agents, each in its own terminal,
// listed down the left of one window. The agents run in crewd, on this
// computer or others, and keep running when the window closes.

#include <QFileOpenEvent>
#include <QGuiApplication>
#include <QIcon>
#include <QKeySequence>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QtQml>
#include <QQuickStyle>
#include <QQuickWindow>
#include <QTemporaryDir>
#include <QTimer>
#include <QUrl>

#include <csignal>

#include "backend.h"
#include "embeddedcrewd.h"
#include "macbridge.h"
#include "terminalview.h"
#include "theme.h"
#include "translator.h"
#include "updater.h"
#include "voice.h"

int main(int argc, char *argv[]) {
    // A crewd or ssh that goes away mid-write shouldn't take the window too.
    ::signal(SIGPIPE, SIG_IGN);

    QGuiApplication app(argc, argv);
    app.setApplicationName("crew");
    app.setApplicationVersion(QStringLiteral(CREW_VERSION));

    // Matches the window to crew.desktop, so the compositor (Wayland app_id)
    // and the launcher pick up the installed icon. The compiled-in copy covers
    // a run from build/, and needs qt6-svg's icon engine.
    app.setDesktopFileName("crew");
    app.setWindowIcon(QIcon::fromTheme("crew", QIcon(":/crew.svg")));

#ifdef Q_OS_MACOS
    if (app.platformName() == QLatin1String("cocoa")) {
        QQuickStyle::setStyle("macOS");
        QQuickStyle::setFallbackStyle("Basic");
    } else {
        QQuickStyle::setStyle("Material");
    }
#else
    QQuickStyle::setStyle("Material");
#endif

    // Installed before anything is translated, and every qsTr() binding is
    // re-evaluated when the Omarchy language changes.
    Translator translator;
    app.installTranslator(&translator);

    qmlRegisterType<TerminalView>("Crew", 1, 0, "TerminalView");
    qmlRegisterType<MacBridge>("Crew", 1, 0, "MacBridge");

    Theme theme;

    // `omarchy agent look app` gets a crewd of its own, so a screenshot never
    // starts or resizes the real agents. It has none, unless $CREW_STATE
    // names a folder of agents to show (sessions.json, and window.json), with
    // $CREW_PROGRAM_CLAUDE, _AGY or _CODEX standing in for each agent.
    const bool looking = qEnvironmentVariableIsSet("OMARCHY_LOOK_SCREENSHOT");
    QTemporaryDir lookFolder;
    const QString lookState = qEnvironmentVariable("CREW_STATE", lookFolder.path());
    std::unique_ptr<EmbeddedCrewd> lookDaemon;
    if (looking) {
        std::map<std::string, crewd::Strings> programs;
        for (const char *agent : {"claude", "agy", "codex"})
            if (const QString script = qEnvironmentVariable(("CREW_PROGRAM_" + QByteArray(agent).toUpper()).constData());
                !script.isEmpty())
                programs[agent] = {"/bin/sh", "-c", script.toStdString()};
        lookDaemon = std::make_unique<EmbeddedCrewd>(lookState, lookFolder.path() + "/crewd.sock", programs);
    }
    Backend backend(looking ? lookState : QString(), looking ? lookDaemon->socketPath() : QString());

    // The voice supervisor, off until it's turned on.
    BackendAgents agents(&backend);
    Voice::Options voiceOptions = Voice::fromEnvironment();
    voiceOptions.config = backend.config();
    Voice voice(&agents, voiceOptions);
    backend.attachVoice(&voice);

    Updater updater(Updater::fromEnvironment(backend.config()));

    // Forward crew://auth?... custom URL callbacks (macOS) to SyncClient.
    struct UrlHandler : QObject {
        SyncClient *sync;
        explicit UrlHandler(SyncClient *s, QObject *parent = nullptr) : QObject(parent), sync(s) {}
        bool eventFilter(QObject *watched, QEvent *event) override {
            if (event->type() == QEvent::FileOpen) {
                const QUrl url = static_cast<QFileOpenEvent *>(event)->url();
                if (sync && sync->handleCallbackUrl(url))
                    return true;
            }
            return QObject::eventFilter(watched, event);
        }
    };
    UrlHandler urlHandler(backend.sync());
    app.installEventFilter(&urlHandler);

    QQmlApplicationEngine engine;
    QObject::connect(&translator, &Translator::changed, &engine, &QQmlEngine::retranslate);
    engine.rootContext()->setContextProperty("translator", &translator);
    engine.rootContext()->setContextProperty("theme", &theme);
    engine.rootContext()->setContextProperty("backend", &backend);
    engine.rootContext()->setContextProperty("sync", backend.sync());
    engine.rootContext()->setContextProperty("voice", &voice);
    engine.rootContext()->setContextProperty("updater", &updater);
    engine.load(QUrl("qrc:/Main.qml"));
    if (engine.rootObjects().isEmpty())
        return 1;

    // `omarchy agent look app` runs the app offscreen with these set, to see
    // the window without a display: size it to OMARCHY_LOOK_SIZE when given,
    // press the keys in OMARCHY_LOOK_KEYS through the window's Shortcuts,
    // save it once it has settled, and quit.
    if (const QString shot = qEnvironmentVariable("OMARCHY_LOOK_SCREENSHOT"); !shot.isEmpty()) {
        const QStringList size = qEnvironmentVariable("OMARCHY_LOOK_SIZE").split('x');
        if (auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().constFirst()); window && size.size() == 2)
            window->resize(size[0].toInt(), size[1].toInt());
        const QStringList keys = qEnvironmentVariable("OMARCHY_LOOK_KEYS").split(' ', Qt::SkipEmptyParts);
        for (int i = 0; i < keys.size(); ++i) {
            QTimer::singleShot(800 + i * 300, &app, [&engine, key = QKeySequence(keys[i])] {
                for (QObject *shortcut : engine.rootObjects().constFirst()->findChildren<QObject *>()) {
                    if (qstrcmp(shortcut->metaObject()->className(), "QQuickShortcut") == 0
                        && shortcut->property("enabled").toBool()
                        && QKeySequence(shortcut->property("sequence").toString()) == key) {
                        QMetaObject::invokeMethod(shortcut, "activated");
                        break;
                    }
                }
            });
        }
        const int delay = qEnvironmentVariableIsSet("OMARCHY_LOOK_DELAY_MS") ? qEnvironmentVariableIntValue("OMARCHY_LOOK_DELAY_MS") : 1500;
        QTimer::singleShot(800 + keys.size() * 300 + delay, &app, [&engine, shot] {
            if (auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().constFirst()))
                window->grabWindow().save(shot);
            QCoreApplication::quit();
        });
    }

    return app.exec();
}
