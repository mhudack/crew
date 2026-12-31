#include <QClipboard>
#include <QCryptographicHash>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QGuiApplication>
#include <QImage>
#include <QJsonDocument>
#include <QJSValue>
#include <QJsonObject>
#include <QLocalServer>
#include <QLocalSocket>
#include <QMimeData>
#include <QPainter>
#include <QProcess>
#include <QQmlApplicationEngine>
#include <QQmlComponent>
#include <QQmlContext>
#include <QQuickItem>
#include <QQuickStyle>
#include <QQuickWindow>
#include <QRegularExpression>
#include <QTcpServer>
#include <QTcpSocket>
#include <QTemporaryDir>
#include <QSignalSpy>
#include <QUrlQuery>
#include <QtQml/qqml.h>
#include <QtTest>
#include <QWebSocket>
#include <QWebSocketServer>

#include <csignal>

#include "backend.h"
#include "markdown.h"
#include "config.h"
#include "embeddedcrewd.h"
#include "macbridge.h"
#include "../crewd/actions.h"
#include "../crewd/config.h"
#include "../crewd/inspector.h"
#include "../crewd/mcp.h"
#include "../crewd/transcript.h"
#include "rows.h"
#include "kokoro_tts_engine.h"
#include "streammodel.h"
#include "tinyasr_engine.h"
#include "sync.h"
#include "tailscale.h"
#include "wire.h"
#include "terminalview.h"
#include "theme.h"
#include "translator.h"
#include "updater.h"
#include "voice.h"
#include "voiceaudio.h"
#include "voicetools.h"

namespace {

bool write(const QString &path, const QByteArray &contents) {
    QFile file(path);
    return file.open(QIODevice::WriteOnly) && file.write(contents) == contents.size();
}

int lines(const QString &path) {
    QFile file(path);
    return file.open(QIODevice::ReadOnly) ? file.readAll().count('\n') : 0;
}

// The window's item with this objectName. What a Repeater, ListView or Loader
// makes isn't a QObject child of the window, so findChild never finds it; walk
// the items instead. Popups aren't items: find those with findChild.
QQuickItem *item(QQuickItem *from, const QString &name) {
    for (auto *child : from->childItems()) {
        if (child->objectName() == name)
            return child;
        if (auto *found = item(child, name))
            return found;
    }
    return nullptr;
}

// A hyprctl that answers with response.json beside it and counts its calls.
QString fakeHyprctl(const QString &directory) {
    const QString command = directory + "/hyprctl";
    write(command, "#!/bin/bash\necho >> '" + directory.toUtf8() + "/calls'\ncat '" + directory.toUtf8()
                       + "/response.json'\n");
    QFile::setPermissions(command, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);
    return command;
}

QJsonObject readCatalog(const QString &path) {
    QFile file(path);
    return file.open(QIODevice::ReadOnly) ? QJsonDocument::fromJson(file.readAll()).object() : QJsonObject();
}

// The placeholders in a text, sorted: %1 to %99, and the count (%n, %Ln).
QStringList placeholders(const QString &text) {
    static const QRegularExpression placeholder("%L?(?:[1-9][0-9]?|n)");
    QStringList found;
    for (auto it = placeholder.globalMatch(text); it.hasNext();)
        found << it.next().captured();
    found.sort();
    return found;
}

// Every text the sources hand to qsTr() or tr(), and whether a call passes it
// a count. It walks the code a token at a time, so a string never hides a
// comment or the other way round, C++'s adjacent literals join, and QML's
// single quotes count. A text that isn't a literal can't be in a catalog.
QMap<QString, bool> translatables(const QString &folder, QStringList *problems) {
    QMap<QString, bool> found;
    for (const QFileInfo &info : QDir(folder).entryInfoList({"*.qml", "*.js", "*.cpp", "*.h"}, QDir::Files)) {
        QFile file(info.filePath());
        if (!file.open(QIODevice::ReadOnly))
            continue;
        const QString code = QString::fromUtf8(file.readAll());
        qsizetype i = 0;
        auto literal = [&](QString *text) {
            const QChar quote = code[i++];
            for (; i < code.size() && code[i] != quote; ++i) {
                if (code[i] == '\\' && i + 1 < code.size()) {
                    const QChar escaped = code[++i];
                    const int digits = escaped == 'u' ? 4 : escaped == 'x' ? 2 : 0;
                    bool hex = false;
                    const ushort unit = code.mid(i + 1, digits).toUShort(&hex, 16);
                    if (digits && hex) {
                        *text += QChar(unit);
                        i += digits;
                    } else {
                        *text += escaped == 'n' ? QChar('\n') : escaped == 't' ? QChar('\t') : escaped;
                    }
                } else {
                    *text += code[i];
                }
            }
            ++i;
        };
        auto skipSpace = [&] {
            while (i < code.size() && code[i].isSpace())
                ++i;
        };
        while (i < code.size()) {
            const QChar c = code[i];
            if (code.mid(i, 2) == "//") {
                i = code.indexOf('\n', i);
                if (i < 0)
                    break;
            } else if (code.mid(i, 2) == "/*") {
                i = code.indexOf("*/", i + 2);
                if (i < 0)
                    break;
                i += 2;
            } else if (c == '"' || c == '\'') {
                QString skipped;
                literal(&skipped);
            } else if (c.isLetter() || c == '_') {
                const qsizetype start = i;
                while (i < code.size() && (code[i].isLetterOrNumber() || code[i] == '_'))
                    ++i;
                const QString word = code.mid(start, i - start);
                skipSpace();
                if ((word != "qsTr" && word != "tr") || i >= code.size() || code[i] != '(')
                    continue;
                ++i;
                skipSpace();
                if (i >= code.size() || (code[i] != '"' && code[i] != '\'')) {
                    *problems << info.fileName() + ": not a literal: " + code.mid(start, 40);
                    continue;
                }
                QString text;
                do {
                    literal(&text);
                    skipSpace();
                } while (i < code.size() && code[i] == '"');
                // The arguments after the text, to the call's closing parenthesis.
                int depth = 0, commas = 0;
                while (i < code.size()) {
                    const QChar d = code[i];
                    if (d == '"' || d == '\'') {
                        QString skipped;
                        literal(&skipped);
                        continue;
                    }
                    if (d == '(' || d == '[' || d == '{')
                        ++depth;
                    else if ((d == ')' || d == ']' || d == '}') && depth-- == 0)
                        break;
                    else if (d == ',' && depth == 0)
                        ++commas;
                    ++i;
                }
                found[text] = found.value(text) || commas >= 2;
            } else {
                ++i;
            }
        }
    }
    return found;
}

// The whole screen and its scrollback as text, one line per row: in the
// window, and in crewd.
QString screen(Session *session) {
    const int lines = session->scrollbackLines() + session->rows();
    return session->text(0, 0, lines - 1, session->cols() - 1);
}

QString screen(const crewd::Terminal *terminal) {
    const int lines = terminal->scrollbackLines() + terminal->rows();
    return QString::fromStdString(terminal->text(0, 0, lines - 1, terminal->cols() - 1));
}

using Programs = std::map<std::string, crewd::Strings>;

std::string local8(const QString &text) { return text.toStdString(); }

// A crewd on a temp socket and a window talking to it, as the app has
// them, in one process.
struct Rig {
    QTemporaryDir dir;
    std::unique_ptr<EmbeddedCrewd> daemon;
    std::unique_ptr<Backend> backend;

    explicit Rig(const Programs &programs = {}) {
        startDaemon(programs);
        startWindow();
    }
    ~Rig() {
        backend.reset();
        daemon.reset();
    }
    QString socket() const { return dir.path() + "/crewd.sock"; }
    void startDaemon(const Programs &programs) {
        daemon = std::make_unique<EmbeddedCrewd>(dir.path() + "/crewd", socket(), programs);
    }
    crewd::Daemon &crewd() const { return daemon->daemon(); }
    void startWindow() { backend = std::make_unique<Backend>(dir.path() + "/window", socket()); }
    Host *local() const { return qobject_cast<Host *>(backend->host("local")); }
};

// Starts an agent from the window and waits for crewd's answer.
QString create(Backend &backend, const QString &host, const QString &agent, const QString &directory,
                      const QString &name = {}, bool skip = false) {
    QSignalSpy created(&backend, &Backend::created);
    backend.create(host, agent, directory, name, skip);
    if (created.isEmpty() && !created.wait(5000))
        return QStringLiteral("no answer");
    return created.first().first().toString();
}

// A stand-in for ssh: whatever it's asked, it runs this crewd --stdio
// with its own socket and folder, and notes its pid and arguments.
QString fakeSsh(const QString &folder, const QString &body = {}) {
    const QString script = folder + "/ssh";
    write(script, "#!/bin/sh\necho $$ > '" + folder.toUtf8() + "/ssh.pid'\necho \"$@\" > '" + folder.toUtf8()
                      + "/ssh.args'\n"
                      + (body.isEmpty() ? "exec '" CREWD_PROGRAM "' --stdio --socket '" + folder.toUtf8()
                                              + "/remote.sock' --state '" + folder.toUtf8() + "/remote'\n"
                                        : body.toUtf8()));
    QFile::setPermissions(script, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);
    return script;
}

void stopCrewd(const QString &socket) {
    QProcess::execute(CREWD_PROGRAM, {"--stop", "--socket", socket});
}

// Agents for the voice supervisor's tools, which note what's done to them.
struct FakeAgents : VoiceAgents {
    QList<voice::Agent> list;
    QList<voice::Computer> hosts;
    QHash<QString, QStringList> screens;
    QString asked;
    QStringList log;
    QString createError;
    // Screens that come a moment later, as an agent not yet shown has.
    bool later = false;
    // Simulates an unresponsive remote screen read to verify timeout guards.
    bool hangScreen = false;

    QList<voice::Agent> agents() const override { return list; }
    QList<voice::Computer> computers() const override { return hosts; }
    void screen(const QString &id, std::function<void(const QStringList &)> done) override {
        if (hangScreen)
            return;
        if (later)
            QTimer::singleShot(20, this, [this, id, done] { done(screens.value(id)); });
        else
            done(screens.value(id));
    }
    void say(const QString &id, const QString &text) override { log << "say " + id + " " + text; }
    void press(const QString &id, const QByteArray &keys) override {
        log << "press " + id + " " + QString::fromLatin1(keys).replace("\x1b", "<esc>").replace("\r", "<cr>");
    }
    void answer(const QString &id, const QString &request, const QString &choice,
                std::function<void(bool)> done) override {
        if (request != "pending-" + id || choice == "enter") {
            done(false);
            return;
        }
        log << "answer " + id + " " + choice;
        done(true);
    }
    void focus(const QString &id) override { log << "focus " + id; }
    void close(const QString &id) override { log << "close " + id; }
    void create(const QString &computerKey, const QString &agent, const QString &folder, const QString &name,
                bool skipPermissions,
                std::function<void(const QString &error, const QString &createdName)> done) override {
        log << QStringLiteral("create %1 %2 %3 name=%4 skip=%5")
                   .arg(computerKey, agent, folder.isEmpty() ? "~" : folder, name, skipPermissions ? "1" : "0");
        if (!createError.isEmpty()) {
            done(createError, {});
            return;
        }
        const QString effective = !name.isEmpty() ? name : QFileInfo(folder).fileName();
        done({}, effective);
    }
    QString lastAsked() const override { return asked; }
};

// Gemini Live, as far as the tests need it: what the window sends, and
// what it's sent back, as JSON in binary frames as Gemini does.
struct FakeGemini : QObject {
    QWebSocketServer server{QStringLiteral("gemini"), QWebSocketServer::NonSecureMode};
    QPointer<QWebSocket> socket;
    QList<QJsonObject> received;
    QByteArray key;
    QString path;
    int connections = 0;

    FakeGemini() {
        server.listen(QHostAddress::LocalHost);
        connect(&server, &QWebSocketServer::newConnection, this, [this] {
            QWebSocket *next = server.nextPendingConnection();
            ++connections;
            socket = next;
            key = next->request().rawHeader("x-goog-api-key");
            path = next->requestUrl().toString();
            connect(next, &QWebSocket::textMessageReceived, this, [this, next](const QString &text) {
                if (next == socket)
                    received << QJsonDocument::fromJson(text.toUtf8()).object();
            });
        });
    }
    QUrl url() const { return QUrl(QStringLiteral("ws://127.0.0.1:%1/ws").arg(server.serverPort())); }
    void send(const QJsonObject &message) {
        if (socket)
            socket->sendBinaryMessage(QJsonDocument(message).toJson(QJsonDocument::Compact));
    }
    void drop() { socket->abort(); }
    void refuse(const QString &reason) { socket->close(QWebSocketProtocol::CloseCodePolicyViolated, reason); }
};

// Minimal HTTP/1.1 SSE mock for Gemini streamGenerateContent typed mode.
struct FakeTextSse : QObject {
    QTcpServer server;
    QList<QJsonObject> bodies;
    QByteArray lastKey;
    QList<QList<QJsonObject>> queuedReplies;

    FakeTextSse() {
        server.listen(QHostAddress::LocalHost);
        connect(&server, &QTcpServer::newConnection, this, [this] {
            while (QTcpSocket *sock = server.nextPendingConnection()) {
                auto buf = std::make_shared<QByteArray>();
                auto handled = std::make_shared<bool>(false);
                connect(sock, &QTcpSocket::readyRead, this, [this, sock, buf, handled] {
                    if (*handled)
                        return;
                    buf->append(sock->readAll());
                    const qsizetype sep = buf->indexOf("\r\n\r\n");
                    if (sep < 0)
                        return;
                    const QByteArray head = buf->left(sep);
                    qsizetype contentLen = 0;
                    for (const QByteArray &line : head.split('\n')) {
                        if (line.toLower().startsWith("content-length:"))
                            contentLen = line.mid(15).trimmed().toLongLong();
                        else if (line.toLower().startsWith("x-goog-api-key:"))
                            lastKey = line.mid(15).trimmed();
                    }
                    if (buf->size() < sep + 4 + contentLen)
                        return;
                    *handled = true;
                    const QByteArray bodyBytes = buf->mid(sep + 4, contentLen);
                    bodies << QJsonDocument::fromJson(bodyBytes).object();
                    QByteArray sse;
                    if (!queuedReplies.isEmpty()) {
                        for (const QJsonObject &ev : queuedReplies.takeFirst())
                            sse += "data: " + QJsonDocument(ev).toJson(QJsonDocument::Compact) + "\n\n";
                    }
                    const QByteArray resp =
                        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n"
                        "Content-Length: " + QByteArray::number(sse.size()) + "\r\n\r\n" + sse;
                    sock->write(resp);
                    sock->flush();
                    sock->disconnectFromHost();
                });
                connect(sock, &QTcpSocket::disconnected, sock, &QObject::deleteLater);
            }
        });
    }
    QUrl url() const {
        return QUrl(QStringLiteral("http://127.0.0.1:%1/v1beta/models/gemini-3.5-flash-lite:streamGenerateContent?alt=sse")
                        .arg(server.serverPort()));
    }
};

// Minimal HTTP/1.1 mock Crew hub for SyncClient and Backend tests.
struct FakeHub : QObject {
    QTcpServer server;
    QString expectedToken = QStringLiteral("tok-secret");
    QString expectedCode = QStringLiteral("code-123");
    QString email = QStringLiteral("mike@example.com");
    int version = 0;
    QJsonArray computers;
    int configVersion = 0;
    QJsonObject config{{QStringLiteral("desktop"), QJsonObject{}}, {QStringLiteral("ios"), QJsonObject{}}};
    int getCount = 0;
    int putCount = 0;
    int configGetCount = 0;
    int configPutCount = 0;
    int conflictCount = 0;
    int exchangeCount = 0;
    int logoutCount = 0;
    QJsonObject lastExchangeBody;

    FakeHub() {
        server.listen(QHostAddress::LocalHost, 0);
        connect(&server, &QTcpServer::newConnection, this, [this] {
            while (server.hasPendingConnections()) {
                QTcpSocket *sock = server.nextPendingConnection();
                auto buf = std::make_shared<QByteArray>();
                connect(sock, &QTcpSocket::disconnected, sock, &QObject::deleteLater);
                connect(sock, &QTcpSocket::readyRead, this, [this, sock, buf] {
                    buf->append(sock->readAll());
                    const qsizetype sep = buf->indexOf("\r\n\r\n");
                    if (sep < 0)
                        return;
                    const QByteArray head = buf->left(sep);
                    int contentLen = 0;
                    QByteArray auth;
                    const QList<QByteArray> headerLines = head.split('\n');
                    for (int i = 1; i < headerLines.size(); ++i) {
                        const QByteArray line = headerLines[i].trimmed();
                        const qsizetype colon = line.indexOf(':');
                        if (colon <= 0)
                            continue;
                        const QByteArray name = line.left(colon).trimmed().toLower();
                        const QByteArray val = line.mid(colon + 1).trimmed();
                        if (name == "content-length")
                            contentLen = val.toInt();
                        else if (name == "authorization")
                            auth = val;
                    }
                    if (buf->size() < sep + 4 + contentLen)
                        return;
                    const QByteArray body = buf->mid(sep + 4, contentLen);
                    const QList<QByteArray> reqParts = headerLines.first().trimmed().split(' ');
                    const QByteArray method = reqParts.value(0);
                    const QByteArray path = reqParts.value(1);

                    auto reply = [&](int code, const QByteArray &text, const QJsonObject &json) {
                        const QByteArray payload = QJsonDocument(json).toJson(QJsonDocument::Compact);
                        const QByteArray resp = "HTTP/1.1 " + QByteArray::number(code) + " " + text
                            + "\r\nContent-Type: application/json\r\nContent-Length: "
                            + QByteArray::number(payload.size()) + "\r\nConnection: close\r\n\r\n" + payload;
                        sock->write(resp);
                        sock->flush();
                        sock->disconnectFromHost();
                    };

                    if (method == "POST" && path == "/v1/auth/exchange") {
                        ++exchangeCount;
                        const QJsonObject req = QJsonDocument::fromJson(body).object();
                        lastExchangeBody = req;
                        if (req.value("code").toString() == expectedCode) {
                            reply(200, "OK", {{"token", expectedToken}, {"email", email}});
                        } else {
                            reply(400, "Bad Request", {{"error", "invalid code"}});
                        }
                        return;
                    }

                    if (auth != ("Bearer " + expectedToken.toUtf8())) {
                        reply(401, "Unauthorized", {{"error", "unauthorized"}});
                        return;
                    }

                    if (method == "POST" && path == "/v1/auth/logout") {
                        ++logoutCount;
                        reply(200, "OK", {{"ok", true}});
                        return;
                    }
                    if (method == "GET" && path == "/v1/directory") {
                        ++getCount;
                        reply(200, "OK", {{"version", version}, {"computers", computers}});
                        return;
                    }
                    if (method == "PUT" && path == "/v1/directory") {
                        ++putCount;
                        const QJsonObject req = QJsonDocument::fromJson(body).object();
                        if (req.value("version").toInt(-1) != version) {
                            ++conflictCount;
                            reply(409, "Conflict", {{"version", version}, {"computers", computers}});
                            return;
                        }
                        ++version;
                        computers = req.value("computers").toArray();
                        reply(200, "OK", {{"version", version}, {"computers", computers}});
                        return;
                    }
                    if (method == "GET" && path == "/v1/config") {
                        ++configGetCount;
                        reply(200, "OK", {{"version", configVersion}, {"config", config}});
                        return;
                    }
                    if (method == "PUT" && path == "/v1/config") {
                        ++configPutCount;
                        const QJsonObject req = QJsonDocument::fromJson(body).object();
                        if (req.value("version").toInt(-1) != configVersion) {
                            ++conflictCount;
                            reply(409, "Conflict", {{"version", configVersion}, {"config", config}});
                            return;
                        }
                        ++configVersion;
                        config = req.value("config").toObject();
                        reply(200, "OK", {{"version", configVersion}, {"config", config}});
                        return;
                    }
                    reply(404, "Not Found", {{"error", "not found"}});
                });
            }
        });
    }

    QString url() const { return QStringLiteral("http://127.0.0.1:%1").arg(server.serverPort()); }
};

} // namespace

class CrewTests : public QObject {
    Q_OBJECT

    QTimer m_pump;

private slots:
    void initTestCase() {
        QQuickStyle::setStyle("Material");
        qmlRegisterType<TerminalView>("Crew", 1, 0, "TerminalView");
        qmlRegisterType<MacBridge>("Crew", 1, 0, "MacBridge");
        // A crewd the tests start leaves no systemd scope behind.
        qputenv("CREW_SCOPE", "0");
        // The crewds the tests make in this process turn with Qt's loop, so
        // QTRY_ and signal spies see what they do.
        connect(&m_pump, &QTimer::timeout, [] { crewd::Loop::instance().runOnce(0); });
        m_pump.start(2);
    }

    void terminalDrawsWhatItIsSent() {
        crewd::Terminal terminal("id", "claude", local8(QDir::tempPath()));
        terminal.resize(5, 20);
        terminal.feed("hello \x1b[31mred\x1b[0m");
        QCOMPARE(terminal.text(0, 0, 0, 19), std::string("hello red"));
        const VTermScreenCell cell = terminal.cell(0, 6);
        QVERIFY(VTERM_COLOR_IS_INDEXED(&cell.fg));
        QCOMPARE(int(cell.fg.indexed.idx), 1);
        const VTermScreenCell plain = terminal.cell(0, 0);
        QVERIFY(VTERM_COLOR_IS_DEFAULT_FG(&plain.fg));
    }

    void terminalKeepsWhatScrollsOff() {
        crewd::Terminal terminal("id", "claude", local8(QDir::tempPath()));
        terminal.resize(5, 20);
        int pushed = 0;
        terminal.on.pushed = [&pushed](const crewd::Cells &) { ++pushed; };
        for (int i = 1; i <= 10; ++i)
            terminal.feed(std::to_string(i) + (i < 10 ? "\r\n" : ""));
        QCOMPARE(terminal.scrollbackLines(), 5);
        QCOMPARE(pushed, 5);
        QCOMPARE(terminal.text(0, 0, 0, 19), std::string("1"));
        QCOMPARE(terminal.text(9, 0, 9, 19), std::string("10"));
        // Wide characters copy once, not once per cell.
        terminal.feed("\r\n漢字 ok");
        QCOMPARE(QString::fromStdString(terminal.text(10, 0, 10, 19)), QString("漢字 ok"));
    }

    void terminalFollowsTheTitle() {
        crewd::Terminal terminal("id", "claude", local8(QDir::tempPath()));
        int changed = 0;
        terminal.on.title = [&changed] { ++changed; };
        terminal.feed("\x1b]0;\xe2\x9c\xb3 Fixing tests\x07");
        QCOMPARE(QString::fromStdString(terminal.title()), QString("✳ Fixing tests"));
        QCOMPARE(changed, 1);
    }

    void rowsCrossTheWireIntact() {
        crewd::Terminal terminal("id", "claude", local8(QDir::tempPath()));
        terminal.resize(3, 30);
        // Bold red, truecolor on a background, wide, combining, underlined.
        terminal.feed("\x1b[1;31mab\x1b[0m \x1b[38;2;10;20;30;48;5;200mtc\x1b[0m 漢字 e\xcc\x81 \x1b[4mu\x1b[0m");
        // crewd encodes it in plain C++; the window reads it with Qt.
        const crewd::Cells row = terminal.screenRow(0);
        const QByteArray cbor = QByteArray::fromStdString(crewd::encodeRow(row.data(), int(row.size())).toCbor());
        const QVector<VTermScreenCell> back = wire::decodeRow(QCborValue::fromCbor(cbor).toArray(), 30);
        QCOMPARE(size_t(back.size()), row.size());
        for (int col = 0; col < back.size(); ++col) {
            const VTermScreenCell &a = row[size_t(col)], &b = back[col];
            const QByteArray where = "column " + QByteArray::number(col);
            QVERIFY2(std::equal(a.chars, a.chars + VTERM_MAX_CHARS_PER_CELL, b.chars)
                         || (a.chars[0] == ' ' && b.chars[0] == 0),
                     where);
            QVERIFY2(a.width == b.width, where);
            QVERIFY2(a.attrs.bold == b.attrs.bold && a.attrs.underline == b.attrs.underline, where);
            QVERIFY2(a.fg.type == b.fg.type && a.bg.type == b.bg.type, where);
            if (VTERM_COLOR_IS_RGB(&a.fg) && !VTERM_COLOR_IS_DEFAULT_FG(&a.fg))
                QVERIFY2(a.fg.rgb.red == b.fg.rgb.red && a.fg.rgb.blue == b.fg.rgb.blue, where);
            if (VTERM_COLOR_IS_INDEXED(&a.bg))
                QVERIFY2(a.bg.indexed.idx == b.bg.indexed.idx, where);
        }
    }

    void crewdRunsAgentsOnTerminals() {
        QTemporaryDir dir;
        crewd::Daemon daemon(local8(dir.path()), local8(dir.path() + "/crewd.sock"),
                             {{"claude", {"/bin/sh", "-c", "printf 'ready %s\\n' \"$(stty size)\"; pwd; read line; "
                                                           "echo \"got:$line\"; exit 3"}}});
        crewd::Terminal *terminal = daemon.create("claude", local8(dir.path()), {}, false);
        QVERIFY(terminal);
        QVERIFY(!terminal->started());
        terminal->attach(10, 40);
        QVERIFY(terminal->running());
        QTRY_VERIFY(screen(terminal).contains("ready 10 40"));
        // macOS's temporary folders are longer than the 40 columns, so the
        // path wraps onto the next line.
        const QString unwrapped = screen(terminal).remove('\n');
        QVERIFY(unwrapped.contains(QDir(dir.path()).canonicalPath()) || unwrapped.contains(dir.path()));

        terminal->character('h', VTERM_MOD_NONE);
        terminal->character('i', VTERM_MOD_NONE);
        terminal->key(VTERM_KEY_ENTER, VTERM_MOD_NONE);
        QTRY_VERIFY(screen(terminal).contains("got:hi"));
        QTRY_VERIFY(!terminal->running());
        QCOMPARE(terminal->exitCode(), 3);

        // Starting again runs it afresh in the same terminal.
        daemon.restart(terminal);
        QVERIFY(terminal->running());
        QTRY_COMPARE(screen(terminal).count("ready 10 40"), 2);
    }

    void terminalIsBusyWhileTheAgentWrites() {
        QTemporaryDir dir;
        crewd::Daemon daemon(local8(dir.path()), local8(dir.path() + "/crewd.sock"),
                             {{"claude", {"/bin/sh", "-c", "sleep 0.2; echo working; sleep 30"}}});
        crewd::Terminal *terminal = daemon.create("claude", local8(dir.path()), {}, false);
        terminal->attach(10, 40);
        QTRY_VERIFY(terminal->busy());
        // Quiet afterwards, and marked for attention since no window shows it.
        QTRY_VERIFY_WITH_TIMEOUT(!terminal->busy(), 4000);
        QVERIFY(terminal->attention());
        terminal->addViewer();
        QVERIFY(!terminal->attention());
    }

    void agentAsksWhetherTheTerminalReportsStatus() {
        QTemporaryDir dir;
        // It asks, then waits for the answer before it says anything more.
        crewd::Daemon daemon(local8(dir.path()), local8(dir.path() + "/crewd.sock"),
                             {{"agy", {"/bin/sh", "-c",
                                       "stty raw -echo; printf '\\033]7501;?\\033\\\\'; "
                                       "reply=$(dd bs=1 count=10 2>/dev/null); stty sane; "
                                       "if [ \"$reply\" = \"$(printf '\\033]7501;?\\033\\\\')\" ]; then echo answered; "
                                       "else echo wrong; fi; "
                                       "echo \"osc=$AGY_CLI_OSC7501 session=$CREW_SESSION\"; sleep 30"}}});
        crewd::Terminal *terminal = daemon.create("agy", local8(dir.path()), {}, false);
        terminal->attach(10, 60);
        QTRY_VERIFY(screen(terminal).contains("answered"));
        QVERIFY(screen(terminal).contains("osc=on session=" + QString::fromStdString(terminal->id())));
    }

    void observerFixtureRedactsContent() {
        crewd::Observer observer;
        observer.transition("blocked", "permission", "hook");
        observer.tool("user-defined-private-name");
        const auto sample = observer.fixture({"api_key=secret", "Publish secret?", "❯ 1. Yes", "2. No, I need secret"});
        QVERIFY(sample.toJson().find("secret") == std::string::npos);
        QVERIFY(observer.history().toJson().find("private") == std::string::npos);
        QCOMPARE(sample["lines"].at(2).toString(), std::string("❯ 1. yes"));
        QCOMPARE(sample["lines"].at(3).toString(), std::string("2. Text"));
        QCOMPARE(observer.fixture({"private? [Y/n]"})["lines"].at(0).toString(), std::string("Prompt? [y/n]"));
    }

    void observerCorpus() {
        QFile file(QFINDTESTDATA("observer-cases.json"));
        QVERIFY(file.open(QIODevice::ReadOnly));
        const auto cases = QJsonDocument::fromJson(file.readAll()).array();
        QVERIFY(!cases.isEmpty());
        for (const auto &item : cases) {
            const auto example = item.toObject();
            const auto name = example.value("name").toString();
            crewd::Strings lines;
            for (const auto &line : example.value("lines").toArray())
                lines.push_back(line.toString().toStdString());
            for (const auto *answer : {"yes", "no"}) {
                crewd::Observer observer;
                observer.transition(example.value("state").toString("blocked").toStdString(),
                                    example.value("kind").toString().toStdString(), "osc7501");
                observer.observe(lines);
                const auto request = observer.snapshot()["request"];
                QJsonArray labels;
                for (const auto &choice : request["choices"].list())
                    labels.append(QString::fromStdString(choice["label"].toString()));
                QVERIFY2(labels == example.value("labels").toArray(), qPrintable(name));
                const auto key = observer.take(request["id"].toString(), answer);
                QVERIFY2(key == example.value(answer).toString().toStdString(), qPrintable(name));
            }
        }
    }

    void observerRejectsCompetingQuestions() {
        crewd::Terminal t("test", "agy", "/tmp");
        t.feed("Continue? (y/n)\033]7501;state=blocked:id=a:kind=permission\007");
        QTRY_VERIFY(t.observer().pending());
        const auto original = t.observer().snapshot()["request"]["id"].toString();
        t.feed("\033]7501;state=blocked:id=b:kind=permission\007");
        QTest::qWait(200);
        QVERIFY(!t.observer().pending());
        t.feed("\033]7501;state=clear:id=b\007");
        QTRY_VERIFY(t.observer().pending());
        QVERIFY(original != t.observer().snapshot()["request"]["id"].toString());
        t.writeRaw("n");
        QVERIFY(!t.observer().pending());
        t.feed("\r\nContinue? (y/n)");
        QTest::qWait(200);
        QVERIFY(!t.observer().pending());
    }

    void observerMetadataRoundTrip() {
        QTemporaryDir dir;
        crewd::Daemon daemon(local8(dir.path()), local8(dir.path() + "/crewd.sock"));
        auto *terminal = daemon.create("claude", local8(dir.path()), {}, false);
        terminal->feed("\033]7501;state=blocked:kind=question\007Which file?\r\n❯ 1. First\r\n2. Second");
        QTRY_VERIFY(terminal->observer().pending());
        auto meta = QCborValue::fromCbor(QByteArray::fromStdString(daemon.meta(terminal).toCbor())).toMap();
        Session session(nullptr, QString::fromStdString(terminal->id()));
        session.apply(meta);
        QCOMPARE(session.message(), QString("Which file?"));
        QCOMPARE(session.observation().value("source").toString(), QString("osc7501"));
        QCOMPARE(session.observation().value("request").toMap().value("choices").toArray().size(), 2);
        Host host("remote", {}, {});
        host.seed(QCborArray{meta});
        QVERIFY(!host.seen().first().toMap().contains(QStringLiteral("observation")));
        QVERIFY(!host.seen().first().toMap().contains(QStringLiteral("msg")));
    }

    void observerReplaysRenderedPrompts() {
        crewd::Terminal term("observer", "claude", "/tmp");
        const auto request = [&] { return term.observer().snapshot()["request"]; };
        const std::string menu = "Do you want to proceed?\r\n❯ 1. No\r\n  2. Yes\r\n  3. Yes, always";
        term.feed(menu);
        QTest::qWait(200);
        QVERIFY(request().isNull());
        term.feed("\033]7501;state=blocked:kind=permission\007");
        QTRY_VERIFY(request().isMap());
        const auto id = request()["id"].toString();
        QCOMPARE(request()["choices"].at(1)["label"].toString(), std::string("Yes"));
        QCOMPARE(request()["question"].toString(), std::string("Do you want to proceed?"));
        term.feed("\033[2J\033[HNew question? [Y/n]");
        QTRY_VERIFY(request()["id"].toString() != id && request().isMap());
        term.feed("\r\nHere is how to use that example.");
        QTRY_VERIFY(request().isNull());
        term.feed("\033]7501;state=blocked:kind=auth\007\033[2J\033[HSign in? (y/n)");
        QTest::qWait(200);
        QVERIFY(request().isNull());
        term.feed("\033]7501;state=working\007");
        QVERIFY(term.observer().history().toJson().find("Sign in") == std::string::npos);
    }

    void observerChecksChoicesAndConsumesOnce() {
        crewd::Observer observer;
        observer.transition("blocked", "permission", "hook");
        for (const auto &lines : std::vector<std::vector<std::string>>{
                 {"Proceed?", "1. Yes", "2. No"}, {"Proceed?", "❯ 1. Yes", "3. No"},
                 {"Proceed?", "❯ 1. Yes", "❯ 2. No"}, {"Proceed? (y/n)", "More text"}}) {
            QVERIFY(!observer.observe(lines));
            QVERIFY(!observer.pending());
        }
        const std::vector<std::string> menu{"Proceed?", "❯ 1. No", "2. Yes", "3. Yes, always"};
        QVERIFY(observer.observe(menu));
        const auto token = [&] { return observer.snapshot()["request"]["id"].toString(); };
        const auto id = token();
        QVERIFY(!observer.observe(menu));
        QVERIFY(observer.take("stale", "yes").empty());
        QVERIFY(observer.take(id, "4").empty());
        QVERIFY(observer.take(id, "enter").empty());
        QCOMPARE(observer.take(id, "yes"), std::string("2"));
        QVERIFY(observer.take(id, "yes").empty());
        QVERIFY(!observer.observe(menu));
        observer.transition("blocked", "question", "osc7501");
        QVERIFY(observer.observe({"Overwrite? (y/n)"}));
        QVERIFY(id != token());
        QCOMPARE(observer.take(token(), "no"), std::string("n"));
        for (int i = 0; i < 80; ++i)
            observer.transition("working", {}, "hook");
        QCOMPARE(observer.history().size(), size_t(64));
    }

    void observerPTYRejectsOldReplies() {
        crewd::Terminal term("live", "claude", "/tmp");
        term.setCommand({"/bin/sh", "-c",
            "stty raw -echo; printf 'Continue? (y/n)'; key=$(dd bs=1 count=1 2>/dev/null); "
            "printf '\\r\\nGot:%s' \"$key\"; sleep 5"});
        term.attach(10, 60);
        QTRY_VERIFY(screen(&term).contains("Continue?"));
        term.hook("blocked", "permission", "Allow Bash?");
        QTRY_VERIFY(term.observer().pending());
        const auto token = [&] { return term.observer().snapshot()["request"]["id"].toString(); };
        auto id = token();
        term.feed("\033[2J\033[HDeploy? (y/n)");
        QVERIFY(!term.answer(id, "yes"));
        QTRY_VERIFY(term.observer().pending() && token() != id);
        id = token();
        QVERIFY(term.answer(id, "no"));
        QVERIFY(!term.answer(id, "yes"));
        QTRY_VERIFY(screen(&term).contains("Got:n"));
    }

    void observerParsesDescriptionsFreeTextAndMultiSelect() {
        crewd::Observer observer;
        observer.transition("blocked", "question", "osc7501");
        const std::vector<std::string> lines = {
            "│ How should we store the cache",
            "│ across restarts?",
            "│ ❯ 1. PostgreSQL (Recommended)",
            "│   Reuse the main database",
            "│   2. SQLite",
            "│   Fast local file",
            "│   3. Type something.",
            "│ ──────────────────────────",
            "│ Enter to select · ↑/↓ to navigate · Esc to cancel",
        };
        QVERIFY(observer.observe(lines));
        const auto req = observer.snapshot()["request"];
        QCOMPARE(req["question"].toString(), std::string("How should we store the cache across restarts?"));
        QCOMPARE(req["choices"].size(), size_t(3));
        QCOMPARE(req["choices"].at(0)["label"].toString(), std::string("PostgreSQL (Recommended)"));
        QCOMPARE(req["choices"].at(0)["description"].toString(), std::string("Reuse the main database"));
        QVERIFY(!req["choices"].at(0)["freeText"].toBool());
        QCOMPARE(req["choices"].at(1)["description"].toString(), std::string("Fast local file"));
        QCOMPARE(req["choices"].at(2)["label"].toString(), std::string("Type something."));
        QVERIFY(req["choices"].at(2)["freeText"].toBool());
        const auto id = req["id"].toString();
        QVERIFY(!observer.isFreeTextChoice(id, "1"));
        QVERIFY(observer.isFreeTextChoice(id, "3"));

        observer.transition("blocked", "question", "osc7501");
        QVERIFY(observer.observe({"Which targets?", "(select all that apply)", "❯ 1. [ ] iOS", "2. [ ] Linux",
                                  "Space to toggle · Enter to confirm"}));
        QVERIFY(observer.snapshot()["request"]["multiSelect"].toBool());
    }

    void observerPTYMultiQuestionAndFreeText() {
        crewd::Terminal term("multi", "claude", "/tmp");
        term.setCommand({"/bin/sh", "-c",
            "stty raw -echo; "
            "printf '\\033]7501;state=blocked:kind=question\\007"
            "Which cache backend?\\r\\n"
            "❯ 1. Memory\\r\\n"
            "  In-process only\\r\\n"
            "  2. Disk\\r\\n"
            "  Local files\\r\\n"
            "  3. Other\\r\\n"
            "Enter to select · Esc to cancel'; "
            "k1=$(dd bs=1 count=1 2>/dev/null); "
            "line=''; "
            "while true; do "
            "  c=$(dd bs=1 count=1 2>/dev/null); "
            "  [ \"$c\" = \"$(printf '\\r')\" ] && break; "
            "  [ \"$c\" = \"$(printf '\\n')\" ] && break; "
            "  line=\"$line$c\"; "
            "done; "
            "printf '\\033[2J\\033[HDeploy now?\\r\\n"
            "❯ 1. Yes\\r\\n"
            "  2. Later\\r\\n"
            "Enter to select · Esc to cancel'; "
            "k2=$(dd bs=1 count=1 2>/dev/null); "
            "printf '\\033[2J\\033[HDONE:%s:%s:%s' \"$k1\" \"$line\" \"$k2\"; "
            "sleep 5"});
        term.attach(12, 80);
        QTRY_VERIFY(term.observer().pending());
        const auto req1 = term.observer().snapshot()["request"];
        QCOMPARE(req1["question"].toString(), std::string("Which cache backend?"));
        QCOMPARE(req1["choices"].size(), size_t(3));
        QVERIFY(req1["choices"].at(2)["freeText"].toBool());
        const auto id1 = req1["id"].toString();

        // Free-text payload is rejected on a non-freeText option.
        QVERIFY(!term.answer(id1, "1", "Custom"));
        // Answering "Other" with text writes '3', then sanitized text + CR.
        QVERIFY(term.answer(id1, "3", "Use\nRedis\tnow"));
        QVERIFY(!term.observer().pending());

        // Question 2 arrives in the same blocked(question) state and re-arms.
        QTRY_VERIFY(term.observer().pending());
        const auto req2 = term.observer().snapshot()["request"];
        const auto id2 = req2["id"].toString();
        QVERIFY(id2 != id1);
        QCOMPARE(req2["question"].toString(), std::string("Deploy now?"));
        QCOMPARE(req2["choices"].size(), size_t(2));
        QVERIFY(term.answer(id2, "2"));
        QTRY_VERIFY(screen(&term).contains("DONE:3:Use Redis now:2"));
    }

    void observerKeepsSiblingRequestsAndFiltersHookData() {
        crewd::Terminal term("test", "agy", "/tmp");
        term.feed("\033]7501;id=a:state=blocked:kind=question\007");
        term.feed("\033]7501;id=b:state=done\007");
        QCOMPARE(term.activity(), std::string("blocked"));
        term.feed("\033]7501;id=a:state=clear\007");
        QCOMPARE(term.activity(), std::string("done"));
        const auto event = crewd::Value::fromJson(R"({"tool_name":"Bash","tool_input":{"command":"secret","description":"Run tests"},"transcript_path":"private"})");
        QCOMPARE(crewd::hookSummary(event, "permission"), std::string("Allow Bash: Run tests"));
        QVERIFY(crewd::hookSummary(event, "auth").empty());
    }

    void reportsSayWhatTheAgentIsDoing() {
        QTemporaryDir dir;
        crewd::Daemon daemon(local8(dir.path()), local8(dir.path() + "/crewd.sock"));
        crewd::Terminal *terminal = daemon.create("claude", local8(dir.path()), {}, false);
        int changes = 0;
        const auto broadcast = terminal->on.activity;
        terminal->on.activity = [&] {
            ++changes;
            broadcast();
        };
        const auto meta = [&](const char *key) { return daemon.meta(terminal)[key]; };
        QCOMPARE(meta("activity").toString(), std::string());

        // Split across writes, ended with ST; the message is base64.
        terminal->feed("\x1b]7501;state=blocked:kind=perm");
        terminal->feed("ission:app=claude-code:msg=YXBwcm92ZSBCYXNoOiBscw==\x1b\\");
        QCOMPARE(meta("activity").toString(), std::string("blocked"));
        QCOMPARE(meta("kind").toString(), std::string("permission"));
        QCOMPARE(meta("msg").toString(), std::string("approve Bash: ls"));
        QVERIFY(!meta("busy").toBool());
        // Blocked isn't finished: it needs an answer, viewed or not.
        QVERIFY(!meta("attention").toBool());
        QCOMPARE(changes, 1);

        // Each report replaces the last; ended with BEL this time.
        terminal->feed("\x1b]7501;state=working:app=claude-code\x07");
        QCOMPARE(meta("activity").toString(), std::string("working"));
        QCOMPARE(meta("kind").toString(), std::string());
        QCOMPARE(meta("msg").toString(), std::string());
        QVERIFY(meta("busy").toBool());
        // The same again changes nothing.
        terminal->feed("\x1b]7501;state=working:app=claude-code\x07");
        QCOMPARE(changes, 2);

        // An error is done, and failed until the next report; finishing
        // while nobody looks wants attention.
        terminal->feed("\x1b]7501;state=error:msg=b29wcw==\x07");
        QCOMPARE(meta("activity").toString(), std::string("done"));
        QVERIFY(meta("failed").toBool());
        QCOMPARE(meta("msg").toString(), std::string("oops"));
        QVERIFY(!meta("busy").toBool());
        QVERIFY(meta("attention").toBool());
        terminal->feed("\x1b]7501;state=idle\x07");
        QCOMPARE(meta("activity").toString(), std::string("idle"));
        QVERIFY(!meta("failed").toBool());

        // Finishing while it's shown wants nothing.
        terminal->addViewer();
        QVERIFY(!meta("attention").toBool());
        terminal->feed("\x1b]7501;state=done\x07");
        QVERIFY(!meta("attention").toBool());
        terminal->feed("\x1b]7501;state=clear\x07");
        QCOMPARE(meta("activity").toString(), std::string());
    }

    void hooksCountUntilTheAgentReports() {
        QTemporaryDir dir;
        crewd::Daemon daemon(local8(dir.path()), local8(dir.path() + "/crewd.sock"),
                             {{"claude", {"/bin/sh", "-c", "sleep 30"}}});
        daemon.setHookProgram(CREWD_PROGRAM);
        QVERIFY(daemon.listen());
        crewd::Terminal *terminal = daemon.create("claude", local8(dir.path()), {}, false);
        terminal->attach(10, 40);
        QVERIFY(terminal->running());
        const auto hook = [&](const QStringList &args) {
            QProcess process;
            QProcessEnvironment environment = QProcessEnvironment::systemEnvironment();
            environment.insert("CREW_SESSION", QString::fromStdString(terminal->id()));
            environment.insert("CREW_SOCKET", dir.path() + "/crewd.sock");
            process.setProcessEnvironment(environment);
            process.start(CREWD_PROGRAM, QStringList{"--hook"} + args);
            process.write("{\"hook_event_name\":\"Notification\"}");
            process.closeWriteChannel();
            QVERIFY(process.waitForFinished(5000));
            QCOMPARE(process.exitCode(), 0);
        };
        hook({"blocked", "question"});
        QTRY_COMPARE(terminal->activity(), std::string("blocked"));
        QCOMPARE(terminal->kind(), std::string("question"));
        hook({"working"});
        QTRY_COMPARE(terminal->activity(), std::string("working"));
        QVERIFY(terminal->busy());

        // Once it reports itself, hooks no longer count.
        terminal->feed("\x1b]7501;state=idle\x07");
        QCOMPARE(terminal->activity(), std::string("idle"));
        hook({"working"});
        hook({"done"});
        QTest::qWait(300);
        QCOMPARE(terminal->activity(), std::string("idle"));

        // A hook for an agent crewd doesn't know, or with nobody to tell, is
        // quietly ignored.
        QProcess lost;
        QProcessEnvironment environment = QProcessEnvironment::systemEnvironment();
        environment.insert("CREW_SESSION", "nobody");
        environment.insert("CREW_SOCKET", dir.path() + "/none.sock");
        lost.setProcessEnvironment(environment);
        lost.start(CREWD_PROGRAM, {"--hook", "working"});
        lost.closeWriteChannel();
        QVERIFY(lost.waitForFinished(5000));
        QCOMPARE(lost.exitCode(), 0);
        QVERIFY(lost.readAll().isEmpty());

        // Claude Code is told to run them, with no paths in what it's told.
        crewd::Daemon real(local8(dir.path() + "/real"), local8(dir.path() + "/real.sock"));
        real.setHookProgram(CREWD_PROGRAM);
        real.create("claude", local8(dir.path()), {}, false);
        const QString command = QString::fromStdString(real.commandFor(real.terminal(0)).back());
        QCOMPARE(command.count("--settings '{"), 2);
        const QString json = command.section("--settings '", 1).section("'", 0, 0);
        QJsonParseError error;
        const QJsonObject hooks = QJsonDocument::fromJson(json.toUtf8(), &error).object().value("hooks").toObject();
        QCOMPARE(error.error, QJsonParseError::NoError);
        QCOMPARE(hooks.keys(), (QStringList{"Notification", "PermissionRequest", "PostToolUse", "SessionEnd", "Stop",
                                            "UserPromptSubmit"}));
        const QJsonObject stop = hooks.value("Stop").toArray().at(0).toObject().value("hooks").toArray().at(0).toObject();
        QCOMPARE(stop.value("command").toString(), QString("\"$CREW_HOOK\" --hook done"));
        QVERIFY(stop.value("async").toBool());
        QVERIFY(!json.contains(CREWD_PROGRAM));
        QCOMPARE(hooks.value("Notification").toArray().at(1).toObject().value("matcher").toString(),
                 QString("elicitation_dialog"));
    }

    void codexTitleSaysWhatItIsDoing() {
        crewd::Terminal terminal("id", "codex", local8(QDir::tempPath()));
        terminal.feed("\x1b]0;project\x07");
        QCOMPARE(terminal.activity(), std::string());
        terminal.feed("\x1b]0;\xe2\xa0\x8b Working on it\x07");
        QCOMPARE(terminal.activity(), std::string("working"));
        QVERIFY(terminal.busy());
        terminal.feed("\x1b]0;[ ! ] Action Required: run ls\x07");
        QCOMPARE(terminal.activity(), std::string("blocked"));
        QCOMPARE(terminal.kind(), std::string("permission"));
        terminal.feed("\x1b]0;\xe2\xa0\x99 Working on it\x07");
        terminal.feed("\x1b]0;project\x07");
        QCOMPARE(terminal.activity(), std::string("done"));
        QVERIFY(terminal.attention());

        // Its own reports win once it sends them.
        terminal.feed("\x1b]7501;state=idle\x07");
        terminal.feed("\x1b]0;[ . ] Action Required\x07");
        QCOMPARE(terminal.activity(), std::string("idle"));

        // Only Codex's title means this.
        crewd::Terminal claude("id", "claude", local8(QDir::tempPath()));
        claude.feed("\x1b]0;\xe2\xa0\x8b Working\x07");
        QCOMPARE(claude.activity(), std::string());
    }

    void exitClearsWhatTheAgentWasDoing() {
        QTemporaryDir dir;
        crewd::Daemon daemon(local8(dir.path()), local8(dir.path() + "/crewd.sock"),
                             {{"codex", {"/bin/sh", "-c",
                                         "printf '\\033]7501;state=blocked:kind=auth:msg=c2lnbiBpbg==\\007'; "
                                         "read line; exit 0"}}});
        crewd::Terminal *terminal = daemon.create("codex", local8(dir.path()), {}, false);
        terminal->attach(10, 40);
        QTRY_COMPARE(terminal->activity(), std::string("blocked"));
        QCOMPARE(terminal->kind(), std::string("auth"));
        QCOMPARE(terminal->message(), std::string("sign in"));
        terminal->key(VTERM_KEY_ENTER, VTERM_MOD_NONE);
        QTRY_VERIFY(!terminal->running());
        const crewd::Value meta = daemon.meta(terminal);
        QCOMPARE(meta["activity"].toString(), std::string());
        QCOMPARE(meta["kind"].toString(), std::string());
        QCOMPARE(meta["msg"].toString(), std::string());
        QVERIFY(!meta["busy"].toBool());
    }

    void sessionSaysWhatTheAgentIsDoing() {
        Rig rig;
        QTRY_VERIFY(rig.local()->connected());
        Session session(rig.local(), "a");
        QCOMPARE(session.phase(), QString("offline"));
        QSignalSpy blocked(&session, &Session::blocked);
        const QCborMap running{{"agent", "claude"}, {"started", true}, {"running", true}};
        const auto with = [&](std::initializer_list<std::pair<const char *, QCborValue>> extra) {
            QCborMap meta = running;
            for (const auto &[key, value] : extra)
                meta.insert(QString::fromLatin1(key), value);
            return meta;
        };

        // Blocked from the first news of it: no shake for that.
        session.apply(with({{"activity", "blocked"}, {"kind", "permission"}, {"msg", " approve Bash:\n rm -rf build "}}));
        QCOMPARE(session.phase(), QString("blocked"));
        QCOMPARE(session.kind(), QString("permission"));
        QCOMPARE(session.message(), QString("approve Bash: rm -rf build"));
        QCOMPARE(blocked.count(), 0);

        session.apply(with({{"activity", "working"}}));
        QCOMPARE(session.phase(), QString("working"));
        session.apply(with({{"activity", "blocked"}, {"kind", "question"}}));
        QCOMPARE(session.phase(), QString("blocked"));
        QCOMPARE(blocked.count(), 1);
        QCOMPARE(session.message(), QString());

        // An older crewd says only busy and attention.
        session.apply(with({{"busy", true}}));
        QCOMPARE(session.phase(), QString("working"));
        session.apply(with({{"attention", true}}));
        QCOMPARE(session.phase(), QString("unread"));
        QCOMPARE(voice::stateOf(&session), QString("idle"));
        session.apply(running);
        QCOMPARE(session.phase(), QString("idle"));
        // What the agent says wins over busy.
        session.apply(with({{"busy", true}, {"activity", "done"}}));
        QCOMPARE(session.phase(), QString("idle"));

        session.apply(with({{"failed", true}, {"activity", "blocked"}}));
        QCOMPARE(session.phase(), QString("failed"));
        session.apply({{"agent", "claude"}, {"started", true}, {"exit", 1}});
        QCOMPARE(session.phase(), QString("failed"));
        session.apply({{"agent", "claude"}, {"started", true}});
        QCOMPARE(session.phase(), QString("stopped"));
        session.apply({{"agent", "claude"}, {"activity", "blocked"}});
        QCOMPARE(session.phase(), QString("notStarted"));

        // No computer to reach: offline, whatever it said last.
        Session lost(nullptr, "b");
        lost.apply(with({{"activity", "blocked"}}));
        QCOMPARE(lost.phase(), QString("offline"));
        QCOMPARE(blocked.count(), 1);
    }

    void titlesLoseTheAgentsMarks() {
        QCOMPARE(Session::cleanTitle(QString::fromUtf8("\u2733 Claude Code")), QString());
        QCOMPARE(Session::cleanTitle(QString::fromUtf8("\u2733 Fix the login bug")), QString("Fix the login bug"));
        QCOMPARE(Session::cleanTitle(QString::fromUtf8("\u25d0 Refactor parser")), QString("Refactor parser"));
        QCOMPARE(Session::cleanTitle(QString::fromUtf8("\u280b codex")), QString());
        QCOMPARE(Session::cleanTitle(QString::fromUtf8("\u2839 Running tests")), QString("Running tests"));
        QCOMPARE(Session::cleanTitle("[ ! ] Action Required | Codex"), QString());
        QCOMPARE(Session::cleanTitle(QString::fromUtf8("[ . ] Action Required | \u2827 Write docs")),
                 QString("Write docs"));
        QCOMPARE(Session::cleanTitle(QString::fromUtf8(" \u00b7 Antigravity ")), QString());
        QCOMPARE(Session::cleanTitle("Claude Code review notes"), QString("Claude Code review notes"));
        QCOMPARE(Session::cleanTitle(""), QString());
    }

    void crewdRemembersItsAgents() {
        QTemporaryDir state, work;
        QVERIFY(QDir(work.path()).mkpath("alpha"));
        QVERIFY(QDir(work.path()).mkpath("beta"));
        const std::string folder = local8(state.path()), socket = local8(state.path() + "/crewd.sock");
        std::string firstId;
        {
            crewd::Daemon daemon(folder, socket);
            QVERIFY(daemon.create("claude", local8(work.path() + "/alpha"), {}, false));
            QVERIFY(daemon.create("agy", local8(work.path() + "/beta"), {}, true));
            daemon.terminal(0)->setName("Alpha work");
            firstId = daemon.terminal(0)->id();
        }
        crewd::Daemon daemon(folder, socket);
        QCOMPARE(daemon.terminals().size(), size_t(2));
        QCOMPARE(daemon.terminal(0)->name(), std::string("Alpha work"));
        QCOMPARE(daemon.terminal(0)->id(), firstId);
        QCOMPARE(daemon.terminal(1)->agent(), std::string("agy"));
        QCOMPARE(daemon.terminal(1)->name(), std::string("beta"));
        QVERIFY(!daemon.terminal(0)->skipPermissions());
        QVERIFY(daemon.terminal(1)->skipPermissions());
        QCOMPARE(daemon.recentDirectories().front(), local8(work.path() + "/beta"));
        // Nothing runs until it's shown.
        QVERIFY(!daemon.terminal(0)->started());
        QVERIFY(!daemon.terminal(1)->started());
        // Ids are fresh UUIDs.
        QCOMPARE(firstId.size(), size_t(36));
        QVERIFY(firstId != daemon.terminal(1)->id());
    }

    void crewdKeepsWhatTheWindowKeptInItsFile() {
        // An older window kept its own settings in sessions.json; crewd
        // leaves them be.
        QTemporaryDir state, work;
        QVERIFY(write(state.path() + "/sessions.json",
                      "{\"fontSize\": 17, \"sessions\": [], \"recent\": [\"/a \\\"quoted\\\" \\u00e6 folder\"]}"));
        {
            crewd::Daemon daemon(local8(state.path()), local8(state.path() + "/crewd.sock"));
            QCOMPARE(QString::fromStdString(daemon.recentDirectories().front()), QString("/a \"quoted\" æ folder"));
            QVERIFY(daemon.create("claude", local8(work.path()), {}, false));
        }
        QFile file(state.path() + "/sessions.json");
        QVERIFY(file.open(QIODevice::ReadOnly));
        const QJsonObject saved = QJsonDocument::fromJson(file.readAll()).object();
        QCOMPARE(saved.value("fontSize").toInt(), 17);
        QCOMPARE(saved.value("sessions").toArray().size(), 1);
        QCOMPARE(saved.value("recent").toArray().at(1).toString(), QString("/a \"quoted\" æ folder"));
    }

    void claudeResumesItsOwnConversation() {
        QTemporaryDir dir;
        crewd::Daemon daemon(local8(dir.path()), local8(dir.path() + "/crewd.sock"));
        daemon.create("claude", local8(dir.path()), {}, false);
        daemon.create("agy", local8(dir.path()), {}, false);
        const crewd::Strings claude = daemon.commandFor(daemon.terminal(0));
        QCOMPARE(crewd::Strings(claude.begin() + 1, claude.begin() + 4), (crewd::Strings{"-l", "-i", "-c"}));
        const QString script = QString::fromStdString(claude.back());
        QVERIFY(script.contains("--resume \"$id\""));
        QVERIFY(script.contains("--session-id \"$id\""));
        QVERIFY(script.contains("id='" + QString::fromStdString(daemon.terminal(0)->id()) + "'"));
        QCOMPARE(daemon.commandFor(daemon.terminal(1)).back(), std::string("exec agy\n"));
        QVERIFY(!script.contains("skip-permissions"));
    }

    void agentsCanSkipPermissions() {
        QTemporaryDir dir;
        crewd::Daemon daemon(local8(dir.path()), local8(dir.path() + "/crewd.sock"));
        daemon.create("claude", local8(dir.path()), {}, true);
        daemon.create("agy", local8(dir.path()), {}, true);
        const QString claude = QString::fromStdString(daemon.commandFor(daemon.terminal(0)).back());
        QVERIFY(claude.contains("exec claude --resume \"$id\" --dangerously-skip-permissions\n"));
        QVERIFY(claude.contains("exec claude --session-id \"$id\" --dangerously-skip-permissions\n"));
        QCOMPARE(daemon.commandFor(daemon.terminal(1)).back(), std::string("exec agy --dangerously-skip-permissions\n"));
        daemon.create("codex", local8(dir.path()), {}, true);
        QCOMPARE(daemon.commandFor(daemon.terminal(2)).back(),
                 std::string("exec codex --dangerously-bypass-approvals-and-sandbox\n"));
    }

    // Writes a Codex session file the way Codex does: filed by date, its
    // first line saying which conversation it is and where it began.
    static void writeCodexSession(const QString &home, const QString &id, const QString &cwd, const QDateTime &began) {
        const QString folder = home + "/sessions" + began.date().toString("/yyyy/MM/dd");
        QVERIFY(QDir().mkpath(folder));
        QFile file(folder + "/rollout-" + began.toString("yyyy-MM-ddThh-mm-ss") + "-" + id + ".jsonl");
        QVERIFY(file.open(QIODevice::WriteOnly));
        const QJsonObject meta{{"id", id}, {"cwd", cwd}, {"timestamp", began.toString(Qt::ISODateWithMs)}};
        file.write(QJsonDocument(QJsonObject{{"type", "session_meta"}, {"payload", meta}}).toJson(QJsonDocument::Compact));
        file.write("\n");
    }

    void codexFindsItsOwnConversation() {
        QTemporaryDir state, work, home;
        QVERIFY(QDir(work.path()).mkpath("one"));
        QVERIFY(QDir(work.path()).mkpath("two"));
        const QString one = work.path() + "/one", two = work.path() + "/two";
        const std::string folder = local8(state.path()), socket = local8(state.path() + "/crewd.sock");
        qputenv("CODEX_HOME", home.path().toLocal8Bit());
        {
            crewd::Daemon daemon(folder, socket, {{"codex", {"/bin/sh", "-c", "sleep 30"}}});
            QVERIFY(daemon.create("codex", local8(one), {}, false));
            QVERIFY(daemon.create("codex", local8(one), {}, false));
            QVERIFY(daemon.create("codex", local8(two), {}, false));
            for (int i = 0; i < 3; ++i)
                daemon.terminal(i)->attach(24, 80);
            QTRY_VERIFY(daemon.terminal(2)->running());

            // One from before any of them started, which none may take.
            const QDateTime now = QDateTime::currentDateTimeUtc();
            writeCodexSession(home.path(), "old", one, now.addSecs(-60));
            daemon.findCodexConversations();
            QVERIFY(daemon.terminal(0)->conversation().empty());

            // Then the second folder's, and two in the first: the first
            // agent there gets the earlier one.
            writeCodexSession(home.path(), "for-two", two, now.addMSecs(100));
            writeCodexSession(home.path(), "later", one, now.addMSecs(300));
            writeCodexSession(home.path(), "earlier", one, now.addMSecs(200));
            daemon.findCodexConversations();
            QCOMPARE(daemon.terminal(0)->conversation(), std::string("earlier"));
            QCOMPARE(daemon.terminal(1)->conversation(), std::string("later"));
            QCOMPARE(daemon.terminal(2)->conversation(), std::string("for-two"));
            for (int i = 0; i < 3; ++i)
                daemon.terminal(i)->stop();
        }
        // Remembered, and used to resume once crewd runs the real thing.
        crewd::Daemon daemon(folder, socket);
        QCOMPARE(daemon.terminal(0)->conversation(), std::string("earlier"));
        QCOMPARE(daemon.commandFor(daemon.terminal(0)).back(), std::string("exec codex resume 'earlier'\n"));
        // A conversation Codex no longer has starts a new one instead.
        daemon.terminal(1)->setConversation("gone");
        QCOMPARE(daemon.commandFor(daemon.terminal(1)).back(), std::string("exec codex\n"));
        qunsetenv("CODEX_HOME");
    }

    void agyHookCapturesAndResumesConversation() {
        QTemporaryDir state, work, agyData;
        const QString sock = state.path() + "/crewd.sock";
        const std::string folder = local8(state.path()), socket = local8(sock);
        qputenv("ANTIGRAVITY_APP_DATA_DIR", agyData.path().toLocal8Bit());

        // Outside Crew, --hook-agy is a quiet no-op that still prints valid JSON.
        {
            QProcess outside;
            QProcessEnvironment env = QProcessEnvironment::systemEnvironment();
            env.remove("CREW_SESSION");
            env.remove("CREW_SOCKET");
            outside.setProcessEnvironment(env);
            outside.start(CREWD_PROGRAM, {"--hook-agy"});
            outside.closeWriteChannel();
            QVERIFY(outside.waitForFinished(5000));
            QCOMPARE(outside.exitCode(), 0);
            QCOMPARE(QString::fromUtf8(outside.readAllStandardOutput()).trimmed(), QString("{}"));
        }

        const auto runAgyHook = [&](const std::string &sessionId, const QByteArray &payload) {
            QProcess process;
            QProcessEnvironment env = QProcessEnvironment::systemEnvironment();
            env.insert("CREW_SESSION", QString::fromStdString(sessionId));
            env.insert("CREW_SOCKET", sock);
            process.setProcessEnvironment(env);
            process.start(CREWD_PROGRAM, {"--hook-agy"});
            process.write(payload);
            process.closeWriteChannel();
            QVERIFY(process.waitForFinished(5000));
            QCOMPARE(process.exitCode(), 0);
            QCOMPARE(QString::fromUtf8(process.readAllStandardOutput()).trimmed(), QString("{}"));
        };

        {
            crewd::Daemon daemon(folder, socket, {{"agy", {"/bin/sh", "-c", "sleep 30"}}});
            QVERIFY(daemon.listen());
            crewd::Terminal *first = daemon.create("agy", local8(work.path()), "One", true);
            crewd::Terminal *second = daemon.create("agy", local8(work.path()), "Two", false);
            QVERIFY(first && second);
            first->attach(24, 80);
            second->attach(24, 80);
            QTRY_VERIFY(first->running() && second->running());

            // Two agy tabs sharing the same folder each get their own exact conversation id.
            runAgyHook(first->id(), R"({"hookEventName":"SessionStart","conversationId":"conv-first"})");
            runAgyHook(second->id(), R"({"hookEventName":"PreInvocation","invocationNum":0,"conversationId":"conv-second"})");
            QTRY_COMPARE(first->conversation(), std::string("conv-first"));
            QTRY_COMPARE(second->conversation(), std::string("conv-second"));

            // Mid-turn PreInvocation calls (invocationNum > 0) skip socket traffic.
            runAgyHook(first->id(), R"({"hookEventName":"PreInvocation","invocationNum":2,"conversationId":"conv-ignored"})");
            QTest::qWait(150);
            QCOMPARE(first->conversation(), std::string("conv-first"));

            // Switching conversations (e.g. /new or /resume) updates on the next turn.
            runAgyHook(first->id(), R"({"hookEventName":"PreInvocation","invocationNum":0,"conversationId":"conv-switched"})");
            QTRY_COMPARE(first->conversation(), std::string("conv-switched"));

            first->stop();
            second->stop();
        }

        // Only conversations with a saved .db file are resumed; missing ones start fresh.
        QVERIFY(QDir(agyData.path()).mkpath("conversations"));
        QVERIFY(write(agyData.path() + "/conversations/conv-switched.db", "db"));

        crewd::Daemon reloaded(folder, socket);
        QCOMPARE(reloaded.terminal(0)->conversation(), std::string("conv-switched"));
        QCOMPARE(reloaded.commandFor(reloaded.terminal(0)).back(),
                 std::string("exec agy --conversation 'conv-switched' --dangerously-skip-permissions\n"));
        QCOMPARE(reloaded.terminal(1)->conversation(), std::string("conv-second"));
        QCOMPARE(reloaded.commandFor(reloaded.terminal(1)).back(), std::string("exec agy\n"));
        qunsetenv("ANTIGRAVITY_APP_DATA_DIR");
    }

    void agyFindsItsOwnConversationFromHistory() {
        QTemporaryDir state, work, agyData;
        QVERIFY(QDir(work.path()).mkpath("one"));
        QVERIFY(QDir(work.path()).mkpath("two"));
        const QString one = work.path() + "/one", two = work.path() + "/two";
        const std::string folder = local8(state.path()), socket = local8(state.path() + "/crewd.sock");
        qputenv("ANTIGRAVITY_APP_DATA_DIR", agyData.path().toLocal8Bit());

        const auto appendHistory = [&](const QString &id, const QString &cwd, qint64 tsMs) {
            QFile file(agyData.path() + "/history.jsonl");
            QVERIFY(file.open(QIODevice::WriteOnly | QIODevice::Append));
            const QJsonObject entry{{"display", "hi"}, {"timestamp", tsMs}, {"workspace", cwd}, {"conversationId", id}};
            file.write(QJsonDocument(entry).toJson(QJsonDocument::Compact));
            file.write("\n");
        };

        {
            crewd::Daemon daemon(folder, socket, {{"agy", {"/bin/sh", "-c", "sleep 30"}}});
            QVERIFY(daemon.create("agy", local8(one), {}, false));
            QVERIFY(daemon.create("agy", local8(one), {}, false));
            QVERIFY(daemon.create("agy", local8(two), {}, false));
            for (int i = 0; i < 3; ++i)
                daemon.terminal(i)->attach(24, 80);
            QTRY_VERIFY(daemon.terminal(2)->running());

            const qint64 now = QDateTime::currentMSecsSinceEpoch();
            // Pre-existing conversation must not be claimed even if it receives a new message later.
            appendHistory("old-conv", one, now - 60000);
            appendHistory("old-conv", one, now + 50);
            daemon.findAgyConversations();
            QVERIFY(daemon.terminal(0)->conversation().empty());

            appendHistory("for-two", two, now + 100);
            appendHistory("later", one, now + 300);
            appendHistory("earlier", one, now + 200);
            daemon.findAgyConversations();
            QCOMPARE(daemon.terminal(0)->conversation(), std::string("earlier"));
            QCOMPARE(daemon.terminal(1)->conversation(), std::string("later"));
            QCOMPARE(daemon.terminal(2)->conversation(), std::string("for-two"));
            for (int i = 0; i < 3; ++i)
                daemon.terminal(i)->stop();
        }

        QVERIFY(QDir(agyData.path()).mkpath("conversations"));
        QVERIFY(write(agyData.path() + "/conversations/earlier.db", "db"));
        crewd::Daemon daemon(folder, socket);
        QCOMPARE(daemon.terminal(0)->conversation(), std::string("earlier"));
        QCOMPARE(daemon.commandFor(daemon.terminal(0)).back(), std::string("exec agy --conversation 'earlier'\n"));
        qunsetenv("ANTIGRAVITY_APP_DATA_DIR");
    }

    void installAgyHookPreservesExistingEntries() {
        QTemporaryDir fakeHome;
        const QString configDir = fakeHome.path() + "/.gemini/config";
        const QString hooksPath = configDir + "/hooks.json";
        QVERIFY(QDir().mkpath(configDir));
        const QByteArray existing = R"({"herdr":{"PreInvocation":[{"type":"command","command":"echo hi"}]}})";
        QVERIFY(write(hooksPath, existing));

        crewd::config::installAgyHook(local8(fakeHome.path()));
        QFile f(hooksPath);
        QVERIFY(f.open(QIODevice::ReadOnly));
        const QJsonObject root = QJsonDocument::fromJson(f.readAll()).object();
        f.close();
        QVERIFY(root.contains("herdr"));
        QVERIFY(root.contains("crew"));
        const QJsonObject crew = root.value("crew").toObject();
        QVERIFY(crew.value("SessionStart").toArray().size() == 1);
        QVERIFY(crew.value("PreInvocation").toArray().size() == 1);
        const QString cmd = crew.value("SessionStart").toArray().at(0).toObject().value("command").toString();
        QVERIFY(cmd.contains("--hook-agy"));

        // Running the installed hook command outside Crew prints valid empty JSON.
        QProcess sh;
        QProcessEnvironment env = QProcessEnvironment::systemEnvironment();
        env.remove("CREW_HOOK");
        sh.setProcessEnvironment(env);
        sh.start("/bin/sh", {"-c", cmd});
        QVERIFY(sh.waitForFinished(5000));
        QCOMPARE(sh.exitCode(), 0);
        QCOMPARE(QString::fromUtf8(sh.readAllStandardOutput()).trimmed(), QString("{}"));

        // Malformed hooks.json is left untouched.
        QVERIFY(write(hooksPath, "{not valid json"));
        crewd::config::installAgyHook(local8(fakeHome.path()));
        QVERIFY(f.open(QIODevice::ReadOnly));
        QCOMPARE(f.readAll(), QByteArray("{not valid json"));
    }

    void claudeHookUpdatesConversationOnSessionChange() {
        QTemporaryDir state, work;
        const QString sock = state.path() + "/crewd.sock";
        const std::string folder = local8(state.path()), socket = local8(sock);
        {
            crewd::Daemon daemon(folder, socket, {{"claude", {"/bin/sh", "-c", "sleep 30"}}});
            QVERIFY(daemon.listen());
            crewd::Terminal *terminal = daemon.create("claude", local8(work.path()), {}, false);
            terminal->attach(10, 40);
            QTRY_VERIFY(terminal->running());

            QProcess process;
            QProcessEnvironment env = QProcessEnvironment::systemEnvironment();
            env.insert("CREW_SESSION", QString::fromStdString(terminal->id()));
            env.insert("CREW_SOCKET", sock);
            process.setProcessEnvironment(env);
            process.start(CREWD_PROGRAM, {"--hook", "working"});
            process.write(R"({"hook_event_name":"UserPromptSubmit","session_id":"claude-switched-uuid"})");
            process.closeWriteChannel();
            QVERIFY(process.waitForFinished(5000));
            QCOMPARE(process.exitCode(), 0);

            QTRY_COMPARE(terminal->conversation(), std::string("claude-switched-uuid"));
            terminal->stop();
        }
        crewd::Daemon reloaded(folder, socket);
        QCOMPARE(reloaded.terminal(0)->conversation(), std::string("claude-switched-uuid"));
        const QString script = QString::fromStdString(reloaded.commandFor(reloaded.terminal(0)).back());
        QVERIFY(script.contains("id='claude-switched-uuid'"));
    }

    void completionsListFolders() {
        QTemporaryDir dir;
        QVERIFY(QDir(dir.path()).mkpath("project-one"));
        QVERIFY(QDir(dir.path()).mkpath("Project-two"));
        QVERIFY(QDir(dir.path()).mkpath(".hidden"));
        QVERIFY(QDir(dir.path()).mkpath("other"));
        QVERIFY(write(dir.path() + "/project-file", "not a folder"));
        crewd::Daemon daemon(local8(dir.path()), local8(dir.path() + "/crewd.sock"));
        const auto completions = [&](const QString &partial) {
            QStringList found;
            for (const std::string &path : daemon.completions(local8(partial)))
                found << QString::fromStdString(path);
            return found;
        };
        QCOMPARE(completions(dir.path() + "/proj"),
                 (QStringList{dir.path() + "/project-one/", dir.path() + "/Project-two/"}));
        QCOMPARE(completions(dir.path() + "/").size(), 3);
        QCOMPARE(completions(dir.path() + "/.h"), QStringList{dir.path() + "/.hidden/"});
        QCOMPARE(daemon.expandPath("~/x"), local8(QDir::homePath() + "/x"));
        QCOMPARE(daemon.displayPath(local8(QDir::homePath() + "/x")), std::string("~/x"));

        // The window asks crewd, and hears back.
        Rig rig;
        QTRY_VERIFY(rig.local()->connected());
        QSignalSpy completed(rig.backend.get(), &Backend::completed);
        rig.backend->complete("local", dir.path() + "/proj");
        QVERIFY(completed.wait(5000));
        QCOMPARE(completed.first().at(2).toStringList(),
                 (QStringList{dir.path() + "/project-one/", dir.path() + "/Project-two/"}));
    }

    void windowRefusesAFolderThatIsntThere() {
        Rig rig({{"claude", {"/bin/true"}}});
        QTRY_VERIFY(rig.local()->connected());
        QCOMPARE(create(*rig.backend, "local", "claude", rig.dir.path() + "/missing"),
                 QString("There's no folder at %1.").arg(rig.dir.path() + "/missing"));
        QVERIFY(!create(*rig.backend, "local", "aider", rig.dir.path()).isEmpty());
        QVERIFY(!create(*rig.backend, "nowhere", "claude", rig.dir.path()).isEmpty());
        QCOMPARE(rig.backend->sessions().size(), 0);
        QCOMPARE(rig.backend->current(), -1);
    }

    void windowMirrorsTheScreen() {
        // Enough lines to scroll, in color, then whatever's typed back.
        Rig rig({{"claude", {"/bin/sh", "-c",
                             "i=1; while [ $i -le 30 ]; do printf '\\033[1;3%dmline %d\\033[0m 漢字\\n' $((i % 7)) $i; "
                             "i=$((i+1)); done; stty -echo; while read l; do echo \"got:$l\"; done"}}});
        QTRY_VERIFY(rig.local()->connected());
        QCOMPARE(create(*rig.backend, "local", "claude", rig.dir.path()), QString());
        QCOMPARE(rig.backend->sessions().size(), 1);
        QCOMPARE(rig.backend->current(), 0);
        Session *session = rig.backend->session(0);
        session->setVisible(true);
        session->attach(10, 40);
        QTRY_VERIFY(session->running());
        crewd::Terminal *terminal = rig.crewd().terminal(0);
        QTRY_VERIFY(screen(terminal).contains("line 30"));
        QTRY_COMPARE(screen(session), screen(terminal));
        QCOMPARE(session->scrollbackLines(), terminal->scrollbackLines());
        QVERIFY(session->scrollbackLines() > 15);
        const VTermScreenCell bold = session->cell(session->scrollbackLines() - 1, 0);
        QVERIFY(bold.attrs.bold);
        QVERIFY(VTERM_COLOR_IS_INDEXED(&bold.fg));

        // Keys go through crewd to the agent.
        for (const char c : QByteArray("hello"))
            session->character(uint32_t(c), VTERM_MOD_NONE);
        session->key(VTERM_KEY_ENTER, VTERM_MOD_NONE);
        QTRY_VERIFY(screen(session).contains("got:hello"));
        session->paste("pasted\n");
        QTRY_VERIFY(screen(session).contains("got:pasted"));

        // The view's size is the terminal's.
        session->attach(12, 50);
        QTRY_COMPARE(terminal->cols(), 50);
        QTRY_COMPARE(session->cols(), 50);
        QCOMPARE(session->rows(), 12);
        QTRY_COMPARE(screen(session), screen(terminal));
    }

    void agentsOutliveTheWindow() {
        Rig rig({{"claude", {"/bin/sh", "-c", "echo first words; cat"}}});
        QTRY_VERIFY(rig.local()->connected());
        QCOMPARE(create(*rig.backend, "local", "claude", rig.dir.path(), "keeper"), QString());
        Session *session = rig.backend->session(0);
        session->setVisible(true);
        session->attach(10, 40);
        QTRY_VERIFY(screen(session).contains("first words"));
        for (const char c : QByteArray("typed"))
            session->character(uint32_t(c), VTERM_MOD_NONE);
        QTRY_VERIFY(screen(session).contains("typed"));
        rig.backend->setFontSize(18);

        // The window goes; the agent doesn't, and is marked for attention
        // when it writes with no window to see it.
        rig.backend.reset();
        crewd::Terminal *terminal = rig.crewd().terminal(0);
        QVERIFY(terminal->running());
        terminal->writeRaw(" more");
        QTRY_VERIFY_WITH_TIMEOUT(terminal->attention(), 4000);

        // A new window finds it as it was, with its place and font.
        rig.startWindow();
        QTRY_COMPARE(rig.backend->sessions().size(), 1);
        session = rig.backend->session(0);
        QCOMPARE(session->name(), QString("keeper"));
        QVERIFY(session->running());
        QVERIFY(session->attention());
        QCOMPARE(rig.backend->current(), 0);
        QCOMPARE(rig.backend->fontSize(), 18);
        session->setVisible(true);
        session->attach(10, 40);
        QTRY_VERIFY(screen(session).contains("first words"));
        QVERIFY(screen(session).contains("typed more"));
        QTRY_VERIFY(!session->attention());
    }

    void backendClosesAndMoves() {
        Rig rig({{"claude", {"/bin/true"}}});
        QTRY_VERIFY(rig.local()->connected());
        for (int i = 0; i < 3; ++i)
            QCOMPARE(create(*rig.backend, "local", "claude", rig.dir.path(), QString("s%1").arg(i)), QString());
        QCOMPARE(rig.backend->current(), 2);
        rig.backend->setCurrent(1);
        rig.backend->move(1, 0);
        QTRY_COMPARE(rig.backend->session(0)->name(), QString("s1"));
        QCOMPARE(rig.backend->current(), 0);
        QTRY_COMPARE(rig.crewd().terminal(0)->name(), std::string("s1"));
        rig.backend->close(0);
        QTRY_COMPARE(rig.backend->sessions().size(), 2);
        QCOMPARE(rig.backend->session(0)->name(), QString("s0"));
        QCOMPARE(rig.backend->current(), 0);
        rig.backend->setCurrent(1);
        rig.backend->close(1);
        QTRY_COMPARE(rig.backend->sessions().size(), 1);
        QCOMPARE(rig.backend->current(), 0);
        rig.backend->close(0);
        QTRY_COMPARE(rig.backend->current(), -1);
        QVERIFY(!rig.backend->currentSession());
        QCOMPARE(rig.crewd().terminals().size(), size_t(0));
    }

    void windowStartsCrewdWhenItIsntRunning() {
        // The real thing: the window runs crewd --stdio, which starts crewd.
        QTemporaryDir dir;
        const QString socket = dir.path() + "/run/crewd.sock";
        qputenv("CREW_SOCKET", socket.toLocal8Bit());
        qputenv("CREW_STATE", (dir.path() + "/state").toLocal8Bit());
        qputenv("CREW_PROGRAM_CLAUDE", "echo from crewd; cat");
        {
            Backend backend(dir.path() + "/window");
            auto *local = qobject_cast<Host *>(backend.host("local"));
            QTRY_VERIFY_WITH_TIMEOUT(local->connected(), 10000);
            QCOMPARE(create(backend, "local", "claude", dir.path()), QString());
            Session *session = backend.session(0);
            session->attach(10, 40);
            QTRY_VERIFY(screen(session).contains("from crewd"));
        }
        // Still there for the next window.
        {
            Backend backend(dir.path() + "/window");
            QTRY_COMPARE_WITH_TIMEOUT(backend.sessions().size(), 1, 10000);
            QVERIFY(backend.session(0)->running());
            backend.session(0)->attach(10, 40);
            QTRY_VERIFY(screen(backend.session(0)).contains("from crewd"));
        }
        stopCrewd(socket);
        qunsetenv("CREW_SOCKET");
        qunsetenv("CREW_STATE");
        qunsetenv("CREW_PROGRAM_CLAUDE");
    }

    void windowReachesAnotherComputer() {
        Rig rig({{"claude", {"/bin/sh", "-c", "echo here; cat"}}});
        QTemporaryDir far;
        qputenv("CREW_SSH", fakeSsh(far.path()).toLocal8Bit());
        qputenv("CREW_PROGRAM_CLAUDE", "echo over there; cat");
        QTRY_VERIFY(rig.local()->connected());
        QSignalSpy hostsChanged(rig.backend.get(), &Backend::hostsChanged);

        QVERIFY(!rig.backend->addHost("").isEmpty());
        QVERIFY(!rig.backend->addHost("-oProxyCommand=x").isEmpty());
        QCOMPARE(rig.backend->addHost("devbox"), QString());
        QVERIFY(!rig.backend->addHost("devbox").isEmpty());
        QCOMPARE(rig.backend->hosts().size(), 2);
        auto *devbox = qobject_cast<Host *>(rig.backend->host("devbox"));
        QTRY_VERIFY_WITH_TIMEOUT(devbox->connected(), 10000);
        QCOMPARE(devbox->name(), QString("devbox"));
        // ssh was asked for devbox, with crewd --stdio to run there.
        QFile args(far.path() + "/ssh.args");
        QVERIFY(args.open(QIODevice::ReadOnly));
        const QString asked = QString::fromUtf8(args.readAll());
        QVERIFY(asked.contains("-- devbox"));
        QVERIFY(asked.contains("crewd --stdio"));

        // An agent on each; the window lists this computer's first.
        QCOMPARE(create(*rig.backend, "devbox", "claude", far.path(), "remote one"), QString());
        QCOMPARE(create(*rig.backend, "local", "claude", rig.dir.path(), "local one"), QString());
        QTRY_COMPARE(rig.backend->sessions().size(), 2);
        QCOMPARE(rig.backend->session(0)->name(), QString("local one"));
        Session *remote = rig.backend->session(1);
        QCOMPARE(remote->hostKey(), QString("devbox"));
        QVERIFY(remote->place().startsWith("devbox:"));
        QCOMPARE(rig.backend->lastHost(), QString("local"));
        remote->setVisible(true);
        remote->attach(10, 40);
        QTRY_VERIFY(screen(remote).contains("over there"));
        // Moving works freely across computers and survives disconnect/reconnect.
        rig.backend->move(1, 0);
        QCOMPARE(rig.backend->session(0), remote);

        // The link drops; the agent carries on, and the window finds it again.
        QFile pidFile(far.path() + "/ssh.pid");
        QVERIFY(pidFile.open(QIODevice::ReadOnly));
        ::kill(pidFile.readAll().trimmed().toInt(), SIGKILL);
        QTRY_VERIFY(!devbox->connected());
        QVERIFY(!remote->reachable());
        QCOMPARE(rig.backend->sessions().size(), 2);
        QTRY_VERIFY_WITH_TIMEOUT(devbox->connected(), 10000);
        QVERIFY(remote->reachable());
        QCOMPARE(rig.backend->session(0), remote);
        for (const char c : QByteArray("still here\r"))
            remote->character(uint32_t(c), VTERM_MOD_NONE);
        QTRY_COMPARE(screen(remote).count("still here"), 2);

        // Remembered for the next window.
        rig.backend.reset();
        rig.startWindow();
        QCOMPARE(rig.backend->hosts().size(), 2);
        QTRY_COMPARE_WITH_TIMEOUT(rig.backend->sessions().size(), 2, 10000);

        stopCrewd(far.path() + "/remote.sock");
        qunsetenv("CREW_SSH");
        qunsetenv("CREW_PROGRAM_CLAUDE");
    }

    void remoteCommandSurvivesABrokenProfile() {
        // What ssh runs there, run here by the login shell ssh would use, in
        // a home of its own: a crewd that says what PATH it got.
        QTemporaryDir home;
        QVERIFY(QDir(home.path()).mkpath(".local/bin") && QDir(home.path()).mkpath("tools"));
        QVERIFY(write(home.path() + "/.local/bin/crewd", "#!/bin/sh\necho \"crewd $* PATH=$PATH\"\n"));
        QFile::setPermissions(home.path() + "/.local/bin/crewd", QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);
        const auto run = [&](const QByteArray &profile) {
            write(home.path() + "/.profile", profile);
            QProcess shell;
            QProcessEnvironment environment;
            environment.insert("HOME", home.path());
            environment.insert("SHELL", "/bin/sh");
            environment.insert("PATH", "/usr/bin:/bin");
            shell.setProcessEnvironment(environment);
            shell.start("/bin/sh", {"-c", Backend::remoteCommand()});
            shell.closeWriteChannel();
            shell.waitForFinished(10000);
            return QString::fromUtf8(shell.readAllStandardOutput()).trimmed();
        };
        // The profile's PATH is used, even when it talks.
        QString said = run("echo hello from the profile\nPATH=\"$HOME/tools:$PATH\"; export PATH\n");
        QVERIFY2(said.startsWith("crewd --stdio PATH="), qPrintable(said));
        QVERIFY2(said.contains(home.path() + "/tools:"), qPrintable(said));
        QVERIFY2(said.contains(home.path() + "/.local/bin:"), qPrintable(said));
        QVERIFY2(!said.contains("hello"), qPrintable(said));
        // One that fails part way, as swiftly's bash-only env.sh does in
        // dash, still reaches crewd.
        said = run(". \"$HOME/no-such-file\"\nfoo=${PATH//:/ }\nexit 3\n");
        QVERIFY2(said.startsWith("crewd --stdio PATH=" + home.path() + "/.local/bin:"), qPrintable(said));
    }

    void iPhoneReachesCrewdTheSameWay() {
        QFile swift(CREW_SOURCE_DIR "/ios/CrewKit/Sources/CrewKit/Transport.swift");
        QVERIFY(swift.open(QIODevice::ReadOnly));
        QVERIFY(QString::fromUtf8(swift.readAll())
                    .contains("public let crewdRemoteCommand = #\"" + Backend::remoteCommand() + "\"#"));
    }

    void hostSaysWhyItCantConnect() {
        Rig rig;
        QTemporaryDir far;
        qputenv("CREW_SSH", fakeSsh(far.path(), "echo 'sh: 1: crewd: not found' >&2; exit 127\n").toLocal8Bit());
        // A computer the window already knew, so it doesn't install crewd
        // there by itself.
        QVERIFY(QDir(rig.dir.path()).mkpath("window"));
        QVERIFY(write(rig.dir.path() + "/window/window.json", "{\"hosts\": [\"bare\"]}"));
        rig.startWindow();
        auto *bare = qobject_cast<Host *>(rig.backend->host("bare"));
        QVERIFY(bare);
        QTRY_COMPARE(bare->status(), QString("offline"));
        QCOMPARE(bare->error(), QString("crewd isn't installed on bare."));
        QVERIFY(bare->installable());
        // Nor does it keep trying what can't work.
        QTest::qWait(1200);
        QCOMPARE(bare->status(), QString("offline"));

        // The note can be put away, and stays away while nothing changes.
        QVERIFY(!bare->dismissed());
        bare->dismiss();
        QVERIFY(bare->dismissed());
        bare->retry();
        QVERIFY(!bare->dismissed());
        QTRY_COMPARE(bare->status(), QString("offline"));
        bare->dismiss();

        // Asked to install it, it says what went wrong.
        bare->install();
        QVERIFY(!bare->dismissed());
        QTRY_COMPARE(bare->status(), QString("offline"));
        QVERIFY2(bare->error().startsWith("Couldn't install crewd on bare."), qPrintable(bare->error()));

        // It can go again, having no agents.
        rig.backend->removeHost("bare");
        QCOMPARE(rig.backend->hosts().size(), 1);
        qunsetenv("CREW_SSH");
    }

    void windowShowsAComputerItCantReachInItsPlace() {
        QTemporaryDir dir;
        Translator translator(dir.path() + "/language");
        QCoreApplication::installTranslator(&translator);
        Theme theme(dir.path());
        Rig rig;
        QTemporaryDir far;
        qputenv("CREW_SSH", fakeSsh(far.path(), "echo 'ssh: connect to host bare port 22: No route to host' >&2; exit 255\n").toLocal8Bit());
        QVERIFY(QDir(rig.dir.path()).mkpath("window"));
        QVERIFY(write(rig.dir.path() + "/window/window.json", "{\"hosts\": [\"bare\"]}"));
        rig.startWindow();
        Backend &backend = *rig.backend;
        auto *bare = qobject_cast<Host *>(backend.host("bare"));
        QVERIFY(bare);
        BackendAgents voiceAgents(&backend);
        Voice::Options voiceOptions;
        voiceOptions.audio = false;
        Voice voice(&voiceAgents, voiceOptions);

        QQmlApplicationEngine engine;
        QStringList warnings;
        connect(&engine, &QQmlEngine::warnings, this, [&](const QList<QQmlError> &errors) {
            for (const auto &error : errors)
                warnings << error.toString();
        });
        engine.rootContext()->setContextProperty("translator", &translator);
        Updater::Options updaterOpts;
        updaterOpts.config = backend.config();
        updaterOpts.autoSchedule = false;
        auto *updater = new Updater(updaterOpts, &voice);
        engine.rootContext()->setContextProperty("theme", &theme);
        engine.rootContext()->setContextProperty("backend", &backend);
        engine.rootContext()->setContextProperty("sync", backend.sync());
        engine.rootContext()->setContextProperty("voice", &voice);
        engine.rootContext()->setContextProperty("updater", updater);
        engine.load(QUrl("qrc:/Main.qml"));
        QVERIFY(!engine.rootObjects().isEmpty());
        auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().first());
        QVERIFY(window);
        QVERIFY(QTest::qWaitForWindowExposed(window));
        const auto centre = [](QQuickItem *target) {
            return target->mapToScene(QPointF(target->width() / 2, target->height() / 2)).toPoint();
        };

        // The sidebar isn't grouped by machine, so connected computers don't get
        // section headers; an unreachable computer with no agents still appears
        // at the bottom with a red dot and why underneath.
        QTRY_COMPARE(bare->status(), QString("offline"));
        QVERIFY(!bare->error().isEmpty());
        QQuickItem *header = nullptr;
        QTRY_VERIFY((header = item(window->contentItem(), "hostHeader:bare")) && header->isVisible());
        QVERIFY(!item(window->contentItem(), "hostHeader:local"));
        auto *mark = item(window->contentItem(), "hostRow:bare");
        QTRY_VERIFY(mark && mark->isVisible());
        QTRY_COMPARE(item(window->contentItem(), "hostDot:bare")->property("phase").toString(), QString("unreachable"));

        // Hovering says why.
        QObject *tip = header->findChild<QObject *>("hostTip:bare");
        QVERIFY(tip);
        QTest::mouseMove(window, centre(mark));
        QTRY_VERIFY(tip->property("visible").toBool());

        // A click opens its page in place of the terminal.
        auto *page = item(window->contentItem(), "hostPage");
        QVERIFY(page && !page->isVisible());
        QTest::mouseClick(window, Qt::LeftButton, {}, centre(mark));
        QTRY_VERIFY(page->isVisible());
        QCOMPARE(item(window->contentItem(), "hostError")->property("text").toString(), bare->error());
        QTRY_VERIFY(page->hasActiveFocus());
        QTest::keyClick(window, Qt::Key_Escape);
        QTRY_VERIFY(!page->isVisible());
        QTest::mouseClick(window, Qt::LeftButton, {}, centre(mark));
        QTRY_VERIFY(page->isVisible());

        // Try again tries again.
        QFile::remove(far.path() + "/ssh.pid");
        QMetaObject::invokeMethod(item(window->contentItem(), "hostRetry"), "clicked");
        QTRY_VERIFY(QFile::exists(far.path() + "/ssh.pid"));
        QTRY_COMPARE(bare->status(), QString("offline"));

        // Removing asks first, then forgets it.
        QMetaObject::invokeMethod(item(window->contentItem(), "hostRemove"), "clicked");
        auto *confirm = item(window->contentItem(), "hostRemoveConfirm");
        QTRY_VERIFY(confirm && confirm->isVisible());
        QCOMPARE(backend.hosts().size(), 2);
        QMetaObject::invokeMethod(confirm, "clicked");
        QTRY_COMPARE(backend.hosts().size(), 1);
        QTRY_VERIFY(!page->isVisible());

        qunsetenv("CREW_SSH");
        QVERIFY2(warnings.isEmpty(), qPrintable(warnings.join('\n')));
        QCoreApplication::removeTranslator(&translator);
    }

    void windowInstallsCrewdOnAComputerItAdds() {
        Rig rig;
        QTemporaryDir far;
        const QByteArray f = far.path().toUtf8();
        QVERIFY(QDir(far.path()).mkpath("home"));
        QVERIFY(QDir(far.path()).mkpath("tmp"));
        // A computer with no crewd: its own home, socket and folders, and a
        // PATH without this one's crewd. It runs the window's command as ssh
        // would, with the window's stdin.
        qputenv("CREW_SSH", fakeSsh(far.path(), "for last; do :; done\n"
                                                "export HOME='" + f + "/home' TMPDIR='" + f + "/tmp' "
                                                "CREW_SOCKET='" + f + "/remote.sock' CREW_STATE='" + f + "/remote' "
                                                "CREW_SCOPE=0 PATH=/usr/bin:/bin "
                                                "CREW_PROGRAM_CLAUDE='echo far away; cat'\n"
                                                "cd \"$HOME\"\n"
                                                "exec sh -c \"$last\"\n")
                                .toLocal8Bit());
        QCOMPARE(rig.backend->addHost("far"), QString());
        auto *host = qobject_cast<Host *>(rig.backend->host("far"));
        QStringList seen;
        connect(host, &Host::stateChanged, host, [host, &seen] {
            if (seen.isEmpty() || seen.last() != host->status())
                seen << host->status();
        });

        // It finds no crewd there, puts its own in, and connects to it. With
        // no ready-built crewd for this computer, that builds one there.
        QTRY_VERIFY2_WITH_TIMEOUT(host->connected(), qPrintable(seen.join(", ") + " | " + host->error()), 120000);
        QVERIFY2(seen.contains("installing"), qPrintable(seen.join(", ")));
        QVERIFY(QFileInfo(far.path() + "/home/.local/bin/crewd").isExecutable());
        QVERIFY2(QDir(far.path() + "/tmp").isEmpty(), "the installer cleans up after itself");
        QVERIFY(!host->installable());

        // And runs agents there.
        QCOMPARE(create(*rig.backend, "far", "claude", far.path() + "/home"), QString());
        Session *session = rig.backend->session(0);
        session->setVisible(true);
        session->attach(10, 40);
        QTRY_VERIFY(screen(session).contains("far away"));

        rig.backend.reset();
        stopCrewd(far.path() + "/remote.sock");
        qunsetenv("CREW_SSH");
    }

    void hostSaysWhenCrewdIsAnotherVersion() {
        QTemporaryDir dir;
        QLocalServer server;
        QVERIFY(server.listen(dir.path() + "/old.sock"));
        connect(&server, &QLocalServer::newConnection, this, [&server] {
            QLocalSocket *socket = server.nextPendingConnection();
            auto *channel = new Channel(socket, socket);
            connect(channel, &Channel::received, channel, [channel](const QCborMap &message) {
                if (message.value("t").toString() == "hello")
                    channel->send({{"t", "incompatible"}, {"v", 0}});
            });
        });
        std::unique_ptr<Host> host(Host::overSocket("old", dir.path() + "/old.sock"));
        host->start();
        QTRY_COMPARE(host->status(), QString("offline"));
        QVERIFY(host->error().contains("different version"));
        // It doesn't keep trying a crewd that can't understand it.
        QTest::qWait(1200);
        QCOMPARE(host->status(), QString("offline"));
    }

    void themeFallsBack() {
        QTemporaryDir dir;
        Theme theme(dir.path());
        QCOMPARE(theme.accent(), QColor("#FFD60A"));
        QCOMPARE(theme.accentForeground(), QColor("black"));
        QVERIFY(!theme.light());
        QCOMPARE(theme.radius(), 0);
    }

    void macFallbackThemeAndBridgeAreSafe() {
        const Theme::Palette darkDefault = Theme::macFallbackPalette(false);
        QVERIFY(!darkDefault.light);
        QCOMPARE(darkDefault.colors.value("background"), QColor("#1c1c1e"));
        QCOMPARE(darkDefault.colors.value("accent"), QColor("#0A84FF"));

        const Theme::Palette lightCustom = Theme::macFallbackPalette(true, QColor("#AF52DE"));
        QVERIFY(lightCustom.light);
        QCOMPARE(lightCustom.colors.value("background"), QColor("#ffffff"));
        QCOMPARE(lightCustom.colors.value("accent"), QColor("#AF52DE"));

        // Under offscreen/Linux, MacBridge is inactive and all actions safely no-op.
        MacBridge bridge;
        QVERIFY(!bridge.active());
        QVERIFY(!bridge.vibrancy());
        QVERIFY(!bridge.fullScreen());
        QCOMPARE(bridge.trafficLightWidth(), 0);
        QCOMPARE(bridge.titleBarHeight(), 0);
        bridge.attachWindow(nullptr, false, QColor("#1c1c1e"));
        bridge.updateAppearance(nullptr, true, QColor("#ffffff"));
        bridge.setDockBadge(3);
        bridge.setDockBadge(0);
        bridge.requestAttention();
        bridge.zoomWindow(nullptr);
        bridge.minimizeWindow(nullptr);
        bridge.hideApp();
    }

    void themeReadsThePalette() {
        QTemporaryDir dir;
        QVERIFY(QDir(dir.path()).mkpath("theme"));
        QVERIFY(write(dir.path() + "/theme/colors.toml", "mode = \"light\"\n"
                                                         "theme_type = \"dark\"\n"
                                                         "accent = \"#112233\"\n"
                                                         "bg = #fafafa # paper\n"
                                                         "foreground = '#202020'\n"
                                                         "color1 = \"#aa0000\"\n"));

        Theme theme(dir.path());
        QCOMPARE(theme.accent(), QColor("#112233"));
        QCOMPARE(theme.accentForeground(), QColor("white"));
        QCOMPARE(theme.background(), QColor("#fafafa"));
        QCOMPARE(theme.foreground(), QColor("#202020"));
        QCOMPARE(theme.colors().value("red").value<QColor>(), QColor("#aa0000"));
        QVERIFY(theme.light());
    }

    void themeAsksHyprlandAgainOnlyWhenItReloads() {
        // The fake Hyprland lives outside the theme directory, whose changes
        // the Theme also follows.
        QTemporaryDir dir, hypr;
        const QString command = fakeHyprctl(hypr.path());
        QVERIFY(write(hypr.filePath("response.json"), "{\"int\":4}"));
        QLocalServer events;
        QVERIFY(events.listen(hypr.filePath("events.sock")));

        // Once on start, and once more when the event socket connects.
        Theme theme(dir.path(), nullptr, command, events.fullServerName());
        QTRY_VERIFY(events.hasPendingConnections());
        QLocalSocket *hyprland = events.nextPendingConnection();
        QTRY_COMPARE(lines(hypr.filePath("calls")), 2);
        QTRY_COMPARE(theme.radius(), 4);

        QVERIFY(write(hypr.filePath("response.json"), "{\"int\":10}"));
        QTest::qWait(300);
        QCOMPARE(lines(hypr.filePath("calls")), 2);
        // Events arrive in pieces; only a whole configreloaded line counts.
        hyprland->write("activewindow>>kitty,~\nconfigrel");
        hyprland->flush();
        QTest::qWait(100);
        QCOMPARE(lines(hypr.filePath("calls")), 2);
        hyprland->write("oaded>>\n");
        QTRY_COMPARE(theme.radius(), 10);
        QCOMPARE(lines(hypr.filePath("calls")), 3);
    }

    void themeReachesHyprlandOnceItListens() {
        QTemporaryDir dir, hypr;
        const QString command = fakeHyprctl(hypr.path());
        QVERIFY(write(hypr.filePath("response.json"), "{\"int\":4}"));
        Theme theme(dir.path(), nullptr, command, hypr.filePath("events.sock"));
        QTRY_COMPARE(theme.radius(), 4);

        QVERIFY(write(hypr.filePath("response.json"), "{\"int\":8}"));
        QLocalServer events;
        QVERIFY(events.listen(hypr.filePath("events.sock")));
        QTRY_VERIFY_WITH_TIMEOUT(events.hasPendingConnections(), 5000);
        QTRY_COMPARE(theme.radius(), 8);
    }

    void translatorFallsBackToEnglish() {
        QTemporaryDir dir;
        Translator translator(dir.path() + "/language", dir.path());
        QCOMPARE(translator.language(), QString("en"));
        QVERIFY(translator.translate("Main", "Save").isNull());
    }

    void translatorFollowsTheLanguageFile() {
        QTemporaryDir dir;
        QVERIFY(write(dir.path() + "/language", "pt-BR\n"));
        QVERIFY(write(dir.path() + "/pt.json", R"({"Save": "Guardar", "Open": "Abrir"})"));
        QVERIFY(write(dir.path() + "/pt-BR.json", R"({"Save": "Salvar"})"));

        Translator translator(dir.path() + "/language", dir.path());
        QCOMPARE(translator.language(), QString("pt-BR"));
        QCOMPARE(translator.translate("Main", "Save"), QString("Salvar"));
        QCOMPARE(translator.translate("Main", "Open"), QString("Abrir"));
        QVERIFY(translator.translate("Main", "Quit").isNull());
    }

    void translatorSeesAFirstPick() {
        // Before the first pick there is no ~/.config/omarchy to watch.
        QTemporaryDir dir;
        QVERIFY(write(dir.path() + "/da.json", R"({"Save": "Gem"})"));
        Translator translator(dir.path() + "/omarchy/language", dir.path());
        QVERIFY(QDir(dir.path()).mkpath("omarchy"));
        QVERIFY(write(dir.path() + "/omarchy/language", "da\n"));
        QTRY_COMPARE(translator.translate("Main", "Save"), QString("Gem"));
    }

    void translatorPicksPluralForms() {
        QTemporaryDir dir;
        QVERIFY(write(dir.path() + "/language", "ru\n"));
        QVERIFY(write(dir.path() + "/en.json", R"({"%n clips": {"one": "%n clip", "other": "%n clips"},
                                                   "%n files": {"one": "%n file", "other": "%n files"}})"));
        QVERIFY(write(dir.path() + "/ru.json", R"({"%n clips": {"one": "%n клип", "few": "%n клипа", "many": "%n клипов", "other": "%n клипа"}})"));

        Translator translator(dir.path() + "/language", dir.path());
        QCOMPARE(translator.translate("Main", "%n clips", nullptr, 21), QString("%n клип"));
        QCOMPARE(translator.translate("Main", "%n clips", nullptr, 22), QString("%n клипа"));
        QCOMPARE(translator.translate("Main", "%n clips", nullptr, 25), QString("%n клипов"));
        // An untranslated counted string falls back to English, with English rules.
        QCOMPARE(translator.translate("Main", "%n files", nullptr, 21), QString("%n files"));
    }

    void englishCatalogListsEveryString() {
        // en.json is what translators work from: every text the sources
        // translate is in it, as itself or, when counted, as its English
        // plural forms, and nothing else is.
        const QString sources = QFileInfo(QFINDTESTDATA("../src/Main.qml")).absolutePath();
        QStringList problems;
        const QMap<QString, bool> used = translatables(sources, &problems);
        const QJsonObject english = readCatalog(sources + "/i18n/en.json");
        for (auto it = used.begin(); it != used.end(); ++it) {
            const QJsonValue value = english.value(it.key());
            if (value.isUndefined())
                problems << "missing from en.json: " + it.key();
            else if (it.value() && (value.toObject().keys() != QStringList{"one", "other"}
                                    || value.toObject().value("other").toString() != it.key()))
                problems << "counted, so needs its one and other forms: " + it.key();
            else if (!it.value() && value.toString() != it.key())
                problems << "should be itself: " + it.key();
        }
        for (const QString &key : english.keys())
            if (!used.contains(key))
                problems << "in en.json but no source translates it: " + key;
        QVERIFY2(problems.isEmpty(), qPrintable(problems.join('\n')));
    }

    void catalogsMatchTheEnglishOne() {
        // A catalog may lack a string (it shows in English meanwhile), but what
        // it has translates something in en.json, with the same placeholders,
        // and a counted string has every form its language uses.
        const QString folder = QFileInfo(QFINDTESTDATA("../src/i18n/en.json")).absolutePath();
        const QJsonObject english = readCatalog(folder + "/en.json");
        QStringList problems;
        for (const QFileInfo &file : QDir(folder).entryInfoList({"*.json"}, QDir::Files)) {
            const QString code = file.completeBaseName();
            const QJsonObject catalog = readCatalog(file.filePath());
            if (catalog.isEmpty())
                problems << code + ": not a JSON object, or empty";
            // Some languages reach a form only at a million ("many" in French).
            QSet<QString> categories{"other", Translator::pluralCategory(code, 1000000)};
            for (long long n = 0; n <= 1000; ++n)
                categories << Translator::pluralCategory(code, n);
            for (auto it = catalog.begin(); it != catalog.end(); ++it) {
                const QString where = code + ": " + it.key() + ": ";
                const QJsonValue source = english.value(it.key());
                if (source.isUndefined()) {
                    problems << where + "not in en.json";
                } else if (source.isString()) {
                    if (!it.value().isString() || it.value().toString().isEmpty())
                        problems << where + "needs a translation";
                    else if (placeholders(it.value().toString()) != placeholders(it.key()))
                        problems << where + "has other placeholders than the English";
                } else {
                    const QJsonObject forms = it.value().toObject();
                    const QStringList wanted = placeholders(source.toObject().value("other").toString());
                    for (const QString &category : categories)
                        if (forms.value(category).toString().isEmpty())
                            problems << where + "needs its " + category + " form";
                    // A form other than "other" may say its number in words.
                    for (auto form = forms.begin(); form != forms.end(); ++form) {
                        const QStringList has = placeholders(form.value().toString());
                        QStringList needed = wanted;
                        if (form.key() != "other")
                            needed.removeIf([&](const QString &p) { return p.endsWith('n') && !has.contains(p); });
                        if (has != needed)
                            problems << where + form.key() + " has other placeholders than the English";
                    }
                }
            }
        }
        QVERIFY2(problems.isEmpty(), qPrintable(problems.join('\n')));
    }

    // The voice supervisor. share/voice/cases.json is shared with the
    // iPhone app: both must pass every case.
    void voiceMatchesNamesAndSpotsDangerAsTheSharedCasesSay() {
        QFile file(CREW_SOURCE_DIR "/share/voice/cases.json");
        QVERIFY(file.open(QIODevice::ReadOnly));
        const QJsonObject cases = QJsonDocument::fromJson(file.readAll()).object();
        QList<voice::Agent> agents;
        for (const QJsonValue &value : cases.value("agents").toArray()) {
            const QJsonObject a = value.toObject();
            voice::Agent agent;
            agent.id = a.value("id").toString();
            agent.name = a.value("name").toString();
            agent.folder = a.value("folder").toString();
            agent.computer = a.value("computer").toString();
            agents << agent;
        }
        QVERIFY(!agents.isEmpty());
        QStringList problems;
        for (const QJsonValue &value : cases.value("match").toArray()) {
            const QJsonArray pair = value.toArray();
            const QString spoken = pair.at(0).toString();
            const QList<int> hits = voice::match(spoken, agents);
            const QString got = hits.isEmpty() ? QStringLiteral("null")
                : hits.size() > 1             ? QStringLiteral("ambiguous")
                                              : agents[hits.first()].id;
            const QString want = pair.at(1).isNull() ? QStringLiteral("null") : pair.at(1).toString();
            if (got != want)
                problems << QStringLiteral("match \"%1\": %2, not %3").arg(spoken, got, want);
        }
        const QJsonArray destructive = cases.value("destructive").toArray();
        QVERIFY(!destructive.isEmpty());
        for (const QJsonValue &value : destructive) {
            const QJsonArray pair = value.toArray();
            if (voice::destructive(pair.at(0).toString()) != pair.at(1).toBool())
                problems << QStringLiteral("destructive \"%1\": should be %2")
                                .arg(pair.at(0).toString(), pair.at(1).toBool() ? "true" : "false");
        }
        QVERIFY2(problems.isEmpty(), qPrintable(problems.join('\n')));
    }

    void voiceSetupComesFromTheSharedFiles() {
        const QJsonArray declarations = voice::declarations();
        QStringList names;
        for (const QJsonValue &value : declarations) {
            names << value.toObject().value("name").toString();
            QCOMPARE(value.toObject().value("behavior").toString(), QString("NON_BLOCKING"));
        }
        QCOMPARE(names, QStringList({"list_agents", "read", "say", "answer", "focus", "close", "create", "config", "notify_user"}));

        voice::Agent crew{"a1", "crew", "Claude Code", "~/Work/crew", "omarchy", "working", {}, true};
        voice::Agent auneme{"a2", "auneme", "Codex", "~/Work/auneme", "omarchy", "needs you", "Allow Bash(rm -rf build)?", false};
        const QString instruction = voice::instruction({crew, auneme});
        QVERIFY(instruction.startsWith("You are Crew's voice supervisor."));
        QVERIFY(instruction.contains("Agents right now: crew (Claude Code, ~/Work/crew, on omarchy): working"));
        QVERIFY(instruction.contains("auneme (Codex, ~/Work/auneme, on omarchy): needs you: \"Allow Bash(rm -rf build)?\""));
        QCOMPARE(voice::vocabulary({crew, auneme}), QStringList({"crew", "omarchy", "auneme"}));
    }

    void voiceToolsActOnTheAgents() {
        FakeAgents agents;
        agents.list = {{"a1", "crew", "Claude Code", "~/Work/crew", "omarchy", "working", {}, true},
                       {"a2", "auneme", "Codex", "~/Work/auneme", "omarchy", "needs you", "Allow Bash(rm -rf build)?", false},
                       {"a3", "dotfiles", "Claude Code", "~/dotfiles", "omarchy", "needs you", "Edit .zshrc?", false},
                       {"a5", "monorepo", "Codex", "~/src/monorepo", "omarchy", "idle", {}, false},
                       {"a6", "monorepo", "Codex", "~/src/monorepo", "devbox", "idle", {}, false}};
        agents.screens["a1"] = QStringList{"one", "", "two   ", "   ", "three"};
        agents.screens["a3"] = QStringList{"Do you want to make this edit?", "❯ 1. Yes", "  2. No"};
        agents.asked = "a3";
        agents.screens["a2"] = QStringList{"Allow Bash(rm -rf build)?", "❯ 1. Yes", "  2. No"};
        for (int i : {1, 2})
            agents.list[i].observation = {{"request", QJsonObject{{"id", "pending-" + agents.list[i].id}}}};
        VoiceTools tools(&agents);
        QJsonObject response;
        QString action;
        const auto call = [&](const QString &name, const QJsonObject &args) {
            response = {};
            action.clear();
            tools.call(name, args, [&](const QJsonObject &r, const QString &a) {
                response = r;
                action = a;
            });
            return response;
        };

        const QJsonArray list = call("list_agents", {}).value("agents").toArray();
        QCOMPARE(list.size(), 5);
        QCOMPARE(list[1].toObject().value("question").toString(), QString("Allow Bash(rm -rf build)?"));
        QVERIFY(list[0].toObject().value("focused").toBool());
        QVERIFY(!list[0].toObject().contains("question"));

        QCOMPARE(call("read", {{"agent", "Crew"}, {"lines", 2}}).value("screen").toString(), QString("two\nthree"));
        QCOMPARE(response.value("state").toString(), QString("working"));
        QCOMPARE(action, QString("read crew"));
        QCOMPARE(call("read", {{"agent", "crew"}}).value("screen").toString(), QString("one\ntwo\nthree"));

        // Who, when it can't tell.
        QCOMPARE(call("focus", {{"agent", "kubernetes"}}).value("error").toString(), QString("no agent called kubernetes"));
        QCOMPARE(response.value("agents").toArray().size(), 5);
        QCOMPARE(call("focus", {{"agent", "monorepo"}}).value("error").toString(), QString("which one?"));
        QCOMPARE(response.value("candidates").toArray(), QJsonArray({"monorepo on omarchy", "monorepo on devbox"}));
        QVERIFY(agents.log.isEmpty());
        QVERIFY(call("focus", {{"agent", "monorepo on devbox"}}).value("ok").toBool());
        QCOMPARE(agents.log.takeFirst(), QString("focus a6"));

        // Closing always asks first.
        QVERIFY(call("close", {{"agent", "monorepo on devbox"}}).value("needs_confirmation").toBool());
        QVERIFY(response.value("readback").toString().startsWith("Close monorepo on devbox?"));
        QVERIFY(agents.log.isEmpty());
        QVERIFY(call("close", {{"agent", "monorepo on devbox"}, {"confirmed", true}}).value("ok").toBool());
        QCOMPARE(agents.log.takeFirst(), QString("close a6"));

        // Creating a new agent resolves computer, recent folder basename, name, and skip_permissions safety.
        agents.hosts = {{"local", "omarchy", true, {"~/Work/crew", "~/Work/auneme"}},
                        {"devbox", "devbox", true, {"~/Projects/FullDNA"}},
                        {"mini", "mini", false, {}}};
        QCOMPARE(call("list_agents", {}).value("computers").toArray().size(), 3);
        // Defaults to focused agent's computer (omarchy) and resolves bare folder "auneme" -> "~/Work/auneme".
        QVERIFY(call("create", {{"agent", "Claude Code"}, {"folder", "auneme"}, {"name", "web"}}).value("ok").toBool());
        QCOMPARE(response.value("name").toString(), QString("web"));
        QCOMPARE(response.value("folder").toString(), QString("~/Work/auneme"));
        QCOMPARE(response.value("computer").toString(), QString("omarchy"));
        QCOMPARE(agents.log.takeFirst(), QString("create local claude ~/Work/auneme name=web skip=0"));
        // Explicit computer + bare folder resolved from recent.
        QVERIFY(call("create", {{"agent", "codex"}, {"folder", "FullDNA"}, {"computer", "devbox"}}).value("ok").toBool());
        QCOMPARE(agents.log.takeFirst(), QString("create devbox codex ~/Projects/FullDNA name= skip=0"));
        // Offline computer is rejected cleanly.
        QCOMPARE(call("create", {{"agent", "claude"}, {"computer", "mini"}}).value("error").toString(),
                 QString("mini can't be reached right now"));
        // skip_permissions requires confirmation first.
        QVERIFY(call("create", {{"agent", "agy"}, {"computer", "devbox"}, {"skip_permissions", true}})
                    .value("needs_confirmation")
                    .toBool());
        QVERIFY(agents.log.isEmpty());
        QVERIFY(call("create",
                     {{"agent", "agy"}, {"computer", "devbox"}, {"skip_permissions", true}, {"confirmed", true}})
                    .value("ok")
                    .toBool());
        QCOMPARE(agents.log.takeFirst(), QString("create devbox agy ~ name= skip=1"));

        // Instructions go as typed; destructive ones need a yes first.
        QVERIFY(call("say", {{"agent", "the crew agent"}, {"text", "run the tests"}}).value("ok").toBool());
        QCOMPARE(agents.log.takeFirst(), QString("say a1 run the tests"));
        QCOMPARE(action, QString("sent crew: run the tests"));
        QCOMPARE(tools.lastActedOn(), QString("a1"));
        QVERIFY(call("say", {{"agent", "crew"}, {"text", "git push --force"}}).value("needs_confirmation").toBool());
        QVERIFY(response.value("readback").toString().contains("git push --force"));
        QVERIFY(agents.log.isEmpty());
        QVERIFY(call("say", {{"agent", "crew"}, {"text", "git push --force"}, {"confirmed", true}}).value("ok").toBool());
        QCOMPARE(agents.log.takeFirst(), QString("say a1 git push --force"));

        // Never turn a guess or a stale confirmation into a key.
        QVERIFY(call("answer", {{"choice", "yes"}}).contains("error"));
        QVERIFY(call("answer", {{"choice", "yes"}, {"request", "old"}, {"confirmed", true}}).contains("error"));
        QVERIFY(call("say", {{"agent", "dotfiles"}, {"text", "1"}}).contains("error"));
        QVERIFY(agents.log.isEmpty());
        auto answer = [&](QString id, QString choice, bool confirmed = false) {
            return call("answer", {{"agent", id == "a2" ? "auneme" : "dotfiles"}, {"request", "pending-" + id},
                                   {"choice", choice}, {"confirmed", confirmed}});
        };
        QVERIFY(answer("a3", "yes").value("ok").toBool());
        QCOMPARE(agents.log.takeFirst(), QString("answer a3 yes"));
        QVERIFY(answer("a3", "enter").contains("error"));
        agents.screens["a3"] = QStringList{"Overwrite? (y/n)"};
        QVERIFY(answer("a3", "no").value("ok").toBool());
        QCOMPARE(agents.log.takeFirst(), QString("answer a3 no"));
        QVERIFY(answer("a3", "yes").value("needs_confirmation").toBool());
        QVERIFY(answer("a2", "1").value("needs_confirmation").toBool());
        QCOMPARE(response.value("readback").toString(), QString("auneme wants to run rm -rf build"));
        QVERIFY(agents.log.isEmpty());
        QVERIFY(answer("a2", "1", true).value("ok").toBool());
        QCOMPARE(agents.log.takeFirst(), QString("answer a2 1"));

        // Nothing waiting.
        QCOMPARE(call("answer", {{"agent", "crew"}, {"choice", "yes"}}).value("error").toString(),
                 QString("nothing is waiting for an answer"));
        agents.asked.clear();
        agents.list[1].state = agents.list[2].state = "working";
        QCOMPARE(call("answer", {{"choice", "yes"}}).value("error").toString(), QString("nothing is waiting for an answer"));
        QVERIFY(agents.log.isEmpty());
    }

    void voiceAnnouncesWhoNeedsYouFirst() {
        VoiceAnnouncer announcer;
        voice::Agent crew{"a1", "crew", "Claude Code", "~/Work/crew", "omarchy", "working", {}, false};
        voice::Agent auneme{"a2", "auneme", "Codex", "~/Work/auneme", "omarchy", "needs you", "Allow it?", false};
        // What's already so when it starts isn't news.
        announcer.update({crew, auneme}, 0);
        QVERIFY(!announcer.pending());

        crew.state = "done";
        auneme.state = "working";
        announcer.update({crew, auneme}, 100);
        auneme.state = "needs you";
        auneme.question = "Allow Bash(rm -rf build)?";
        announcer.update({crew, auneme}, 200);
        // Repeats collapse.
        auneme.state = "working";
        announcer.update({crew, auneme}, 300);
        auneme.state = "needs you";
        announcer.update({crew, auneme}, 400);
        QCOMPARE(announcer.take(), QString("[crew] auneme needs you: Allow Bash(rm -rf build)?\n[crew] crew is done"));
        QVERIFY(!announcer.pending());

        // Answered on screen before it was said: dropped.
        auneme.state = "working";
        announcer.update({crew, auneme}, 500);
        auneme.state = "needs you";
        announcer.update({crew, auneme}, 600);
        auneme.state = "working";
        announcer.update({crew, auneme}, 700);
        QVERIFY(!announcer.pending());

        // What the person's own instruction just caused, they know.
        crew.state = "working";
        announcer.update({crew, auneme}, 800);
        announcer.acted("a1", 1000);
        crew.state = "done";
        announcer.update({crew, auneme}, 2500);
        QVERIFY(!announcer.pending());
        crew.state = "working";
        announcer.update({crew, auneme}, 3000);
        crew.state = "done";
        announcer.update({crew, auneme}, 5000);
        QCOMPARE(announcer.take(), QString("[crew] crew is done"));
    }

    void voiceReadsWavsAtAnyRate() {
        QTemporaryDir dir;
        // A second of 440 Hz, 48 kHz stereo floats.
        QByteArray wav, samples;
        for (int i = 0; i < 48000; ++i) {
            const float value = 0.5f * std::sin(2 * M_PI * 440 * i / 48000.0);
            samples.append(reinterpret_cast<const char *>(&value), 4).append(reinterpret_cast<const char *>(&value), 4);
        }
        const auto u32 = [](quint32 v) { return QByteArray(reinterpret_cast<const char *>(&v), 4); };
        const auto u16 = [](quint16 v) { return QByteArray(reinterpret_cast<const char *>(&v), 2); };
        wav = "RIFF" + u32(36 + samples.size()) + "WAVE" + "fmt " + u32(16) + u16(3) + u16(2) + u32(48000)
            + u32(48000 * 8) + u16(8) + u16(32) + "data" + u32(samples.size()) + samples;
        QVERIFY(write(dir.path() + "/tone.wav", wav));
        QString error;
        const QVector<float> mono = voiceaudio::readWav(dir.path() + "/tone.wav", 16000, &error);
        QVERIFY2(error.isEmpty(), qPrintable(error));
        QVERIFY(qAbs(mono.size() - 16000) <= 2);
        float peak = 0;
        for (float s : mono)
            peak = qMax(peak, qAbs(s));
        QVERIFY(peak > 0.4f && peak <= 0.51f);
        QVERIFY(voiceaudio::readWav(dir.path() + "/missing.wav", 16000, &error).isEmpty());
        QVERIFY(!error.isEmpty());

        // In real time, 40 ms at a time, then silence.
        WavInput input(dir.path() + "/tone.wav");
        QList<QByteArray> chunks;
        connect(&input, &VoiceInput::chunk, this, [&](const QByteArray &chunk) { chunks << chunk; });
        QVERIFY(input.start());
        QTest::qWait(300);
        QVERIFY(chunks.size() >= 3 && chunks.size() <= 20);
        QCOMPARE(chunks.first().size(), voiceaudio::chunkBytes);
    }

    void voiceTalksWithGeminiLive() {
        FakeGemini gemini;
        FakeAgents agents;
        agents.list = {{"a1", "crew", "Claude Code", "~/Work/crew", "omarchy", "idle", {}, true},
                       {"a2", "auneme", "Codex", "~/Work/auneme", "omarchy", "working", {}, false}};
        Voice::Options options;
        options.url = gemini.url();
        options.key = "test-key";
        options.audio = false;
        Voice voice(&agents, options);
        QCOMPARE(voice.state(), QString("off"));
        voice.start();
        QCOMPARE(voice.state(), QString("connecting"));

        // The setup first, with the key in a header and not the URL.
        QTRY_COMPARE(gemini.received.size(), 1);
        QCOMPARE(gemini.key, QByteArray("test-key"));
        QVERIFY(!gemini.path.contains("test-key"));
        const QJsonObject setup = gemini.received.takeFirst().value("setup").toObject();
        QCOMPARE(setup.value("model").toString(), QString("models/gemini-4-live"));
        QCOMPARE(setup.value("tools").toArray().at(0).toObject().value("functionDeclarations").toArray().size(), 9);
        QVERIFY(setup.value("systemInstruction").toObject().value("parts").toArray().at(0).toObject()
                    .value("text").toString().contains("auneme (Codex, ~/Work/auneme, on omarchy): working"));
        QVERIFY(setup.value("inputAudioTranscription").toObject().value("customVocabulary").toArray().contains("auneme"));
        QCOMPARE(setup.value("sessionResumption").toObject(), QJsonObject());
        QCOMPARE(setup.value("generationConfig").toObject().value("responseModalities").toArray(), QJsonArray({"AUDIO"}));
        QCOMPARE(setup.value("generationConfig").toObject().value("thinkingConfig").toObject().value("thinkingLevel").toString(),
                 QString("MINIMAL"));
        QCOMPARE(setup.value("realtimeInputConfig").toObject().value("automaticActivityDetection").toObject()
                     .value("silenceDurationMs").toInt(),
                 350);

        // No sound before it's ready.
        voice.hear(QByteArray(voiceaudio::chunkBytes, '\0'));
        gemini.send({{"setupComplete", QJsonObject()}});
        gemini.send({{"sessionResumptionUpdate", QJsonObject{{"newHandle", "handle-1"}, {"resumable", true}}}});
        gemini.send(QJsonObject());
        QTRY_COMPARE(voice.state(), QString("listening"));
        QCOMPARE(voice.resumeHandle(), QString("handle-1"));
        QVERIFY(gemini.received.isEmpty());
        voice.hear(QByteArray(voiceaudio::chunkBytes, '\1'));
        QTRY_COMPARE(gemini.received.size(), 1);
        const QJsonObject audio = gemini.received.takeFirst().value("realtimeInput").toObject().value("audio").toObject();
        QCOMPARE(audio.value("mimeType").toString(), QString("audio/pcm;rate=16000"));
        QCOMPARE(QByteArray::fromBase64(audio.value("data").toString().toLatin1()), QByteArray(voiceaudio::chunkBytes, '\1'));

        // The person speaks; a tool runs and its answer goes back.
        gemini.send({{"serverContent", QJsonObject{{"inputTranscription", QJsonObject{{"text", "Tell crew to"}}}}}});
        gemini.send({{"serverContent", QJsonObject{{"inputTranscription", QJsonObject{{"text", " run ls"}}}}}});
        QTRY_COMPARE(voice.state(), QString("thinking"));
        gemini.send({{"toolCall", QJsonObject{{"functionCalls", QJsonArray{
            QJsonObject{{"id", "call-1"}, {"name", "say"}, {"args", QJsonObject{{"agent", "crew"}, {"text", "run ls"}}}}}}}}});
        QTRY_COMPARE(gemini.received.size(), 1);
        QCOMPARE(agents.log, QStringList({"say a1 run ls"}));
        const QJsonObject reply = gemini.received.takeFirst().value("toolResponse").toObject()
                                      .value("functionResponses").toArray().at(0).toObject();
        QCOMPARE(reply.value("id").toString(), QString("call-1"));
        QCOMPARE(reply.value("name").toString(), QString("say"));
        QCOMPARE(reply.value("scheduling").toString(), QString("WHEN_IDLE"));
        QVERIFY(reply.value("response").toObject().value("ok").toBool());
        // The turn that ends before the reply isn't the end.
        gemini.send({{"serverContent", QJsonObject{{"turnComplete", true}}}});
        QTest::qWait(50);
        QCOMPARE(voice.state(), QString("thinking"));

        // A cancelled call gets no answer.
        agents.screens["a2"] = QStringList{"busy"};
        agents.later = true;
        gemini.send({{"toolCall", QJsonObject{{"functionCalls", QJsonArray{
            QJsonObject{{"id", "call-2"}, {"name", "read"}, {"args", QJsonObject{{"agent", "auneme"}}}}}}}}});
        gemini.send({{"toolCallCancellation", QJsonObject{{"ids", QJsonArray{"call-2"}}}}});
        QTest::qWait(100);
        QVERIFY(gemini.received.isEmpty());

        // It speaks; meanwhile the microphone isn't sent, as it would hear itself.
        const QByteArray sound(4800, '\2');
        gemini.send({{"serverContent", QJsonObject{
            {"modelTurn", QJsonObject{{"parts", QJsonArray{QJsonObject{{"inlineData", QJsonObject{
                {"mimeType", "audio/pcm;rate=24000"}, {"data", QString::fromLatin1(sound.toBase64())}}}}}}}},
            {"outputTranscription", QJsonObject{{"text", "Sent."}}}}}});
        QTRY_COMPARE(voice.state(), QString("speaking"));
        QCOMPARE(voice.audioReceived(), qint64(sound.size()));
        voice.hear(QByteArray(voiceaudio::chunkBytes, '\0'));
        QTest::qWait(50);
        QVERIFY(gemini.received.isEmpty());
        // ... unless barge-in is on.
        voice.setBargeIn(true);
        voice.hear(QByteArray(voiceaudio::chunkBytes, '\0'));
        QTRY_COMPARE(gemini.received.size(), 1);
        gemini.received.clear();
        voice.setBargeIn(false);
        gemini.send({{"serverContent", QJsonObject{{"interrupted", true}}}});
        QTRY_COMPARE(voice.state(), QString("listening"));

        // The transcript: who said what, and what was done.
        QStringList lines;
        for (const QVariant &entry : voice.transcript())
            lines << entry.toMap().value("who").toString() + ": " + entry.toMap().value("text").toString();
        QCOMPARE(lines, QStringList({"you: Tell crew to run ls", "action: sent crew: run ls", "crew: Sent."}));

        // An agent that starts needing the person is told, once it's quiet,
        // along with its current screen tail (while the transcript stays brief).
        agents.list[1].state = "needs you";
        agents.list[1].question = "Allow Bash(npm test)?";
        emit agents.changed();
        QTRY_COMPARE_WITH_TIMEOUT(gemini.received.size(), 1, 4000);
        const QJsonObject turn = gemini.received.takeFirst().value("clientContent").toObject();
        QVERIFY(turn.value("turnComplete").toBool());
        QCOMPARE(turn.value("turns").toArray().at(0).toObject().value("parts").toArray().at(0).toObject()
                     .value("text").toString(),
                 QString("[crew] auneme needs you: Allow Bash(npm test)?\n\n[crew] Current screen of auneme (on omarchy):\nbusy"));
        QCOMPARE(voice.transcript().last().toMap().value("text").toString(),
                 QString("auneme needs you: Allow Bash(npm test)?"));
        gemini.send({{"serverContent", QJsonObject{{"outputTranscription", QJsonObject{{"text", "auneme needs you."}}}}}});
        gemini.send({{"serverContent", QJsonObject{{"turnComplete", true}}}});
        QTRY_COMPARE(voice.state(), QString("listening"));

        // goAway: on again at once, resuming where it was.
        gemini.send({{"goAway", QJsonObject{{"timeLeft", "10s"}}}});
        QTRY_COMPARE(gemini.connections, 2);
        QTRY_COMPARE(gemini.received.size(), 1);
        QCOMPARE(gemini.received.takeFirst().value("setup").toObject().value("sessionResumption").toObject()
                     .value("handle").toString(), QString("handle-1"));
        gemini.send({{"setupComplete", QJsonObject()}});
        QTRY_COMPARE(voice.state(), QString("listening"));

        // Another voice: the same conversation goes on in it, and it says hello.
        QCOMPARE(voice.voiceName(), QString("Puck"));
        voice.setVoiceName("Nobody");
        QCOMPARE(voice.voiceName(), QString("Puck"));
        voice.setVoiceName("Kore");
        QTRY_COMPARE(gemini.connections, 3);
        QTRY_COMPARE(gemini.received.size(), 1);
        const QJsonObject revoiced = gemini.received.takeFirst().value("setup").toObject();
        QCOMPARE(revoiced.value("sessionResumption").toObject().value("handle").toString(), QString("handle-1"));
        QCOMPARE(revoiced.value("generationConfig").toObject().value("speechConfig").toObject().value("voiceConfig").toObject()
                     .value("prebuiltVoiceConfig").toObject().value("voiceName").toString(), QString("Kore"));
        gemini.send({{"setupComplete", QJsonObject()}});
        QTRY_COMPARE(gemini.received.size(), 1);
        QVERIFY(gemini.received.takeFirst().value("clientContent").toObject().value("turns").toArray().at(0).toObject()
                    .value("parts").toArray().at(0).toObject().value("text").toString().startsWith("[crew] "));
        gemini.send({{"serverContent", QJsonObject{{"outputTranscription", QJsonObject{{"text", "Hello."}}}}}});
        gemini.send({{"serverContent", QJsonObject{{"turnComplete", true}}}});
        QTRY_COMPARE(voice.state(), QString("listening"));

        // Another language: spoken and heard, in the same conversation.
        voice.setLanguage("da-DK");
        QTRY_COMPARE(gemini.connections, 4);
        QTRY_COMPARE(gemini.received.size(), 1);
        const QJsonObject relanguaged = gemini.received.takeFirst().value("setup").toObject();
        QCOMPARE(relanguaged.value("generationConfig").toObject().value("speechConfig").toObject()
                     .value("languageCode").toString(), QString("da-DK"));
        QCOMPARE(relanguaged.value("inputAudioTranscription").toObject().value("languageCodes").toArray().at(0).toString(),
                 QString("da-DK"));
        gemini.send({{"setupComplete", QJsonObject()}});
        QTRY_COMPARE(gemini.received.size(), 1);
        QVERIFY(gemini.received.takeFirst().value("clientContent").toObject().value("turns").toArray().at(0).toObject()
                    .value("parts").toArray().at(0).toObject().value("text").toString().contains("language"));
        gemini.send({{"serverContent", QJsonObject{{"outputTranscription", QJsonObject{{"text", "Hej."}}}}}});
        gemini.send({{"serverContent", QJsonObject{{"turnComplete", true}}}});
        QTRY_COMPARE(voice.state(), QString("listening"));

        // A dropped connection: back in a second.
        gemini.drop();
        QTRY_COMPARE(voice.state(), QString("connecting"));
        QVERIFY(!voice.error().isEmpty());
        QTRY_COMPARE_WITH_TIMEOUT(gemini.connections, 5, 4000);
        QTRY_COMPARE(gemini.received.size(), 1);
        gemini.received.clear();
        gemini.send({{"setupComplete", QJsonObject()}});
        QTRY_COMPARE(voice.state(), QString("listening"));
        QVERIFY(voice.error().isEmpty());

        voice.stop();
        QCOMPARE(voice.state(), QString("off"));

        // Turned down before it starts, as a bad key is: an error, not a retry.
        voice.start();
        QTRY_COMPARE(gemini.connections, 6);
        gemini.refuse("API key not valid. Please pass a valid API key.");
        QTRY_COMPARE(voice.state(), QString("error"));
        QVERIFY(voice.error().contains("API key not valid"));
        QVERIFY(!voice.on());
    }

    void supervisorTakesTypedMessages() {
        FakeGemini gemini;
        FakeAgents agents;
        agents.list = {{"a1", "Hetzner", "Claude Code", "~", "hetzner", "idle", {}, false},
                       {"a2", "Crew iOS", "Claude Code", "~/Work/crew", "omarchy", "working", {}, true},
                       {"a3", "Crew", "Codex", "~/Work/crew", "omarchy", "idle", {}, false}};
        Voice::Options options;
        options.url = gemini.url();
        options.key = "test-key";
        options.audio = false;
        Voice voice(&agents, options);

        // Typed while off: the conversation starts, without voice, and the
        // message goes once it's ready, naming the agent it mentions.
        voice.send("Close @hetzner");
        QVERIFY(voice.on());
        QVERIFY(!voice.voiceOn());
        QCOMPARE(voice.transcript().last().toMap().value("who").toString(), QString("you"));
        QCOMPARE(voice.transcript().last().toMap().value("text").toString(), QString("Close @hetzner"));
        QTRY_COMPARE(gemini.received.size(), 1);
        QVERIFY(gemini.received.takeFirst().contains("setup"));
        gemini.send({{"setupComplete", QJsonObject()}});
        QTRY_COMPARE(gemini.received.size(), 1);
        const QString sent = gemini.received.takeFirst().value("clientContent").toObject().value("turns").toArray()
                                 .at(0).toObject().value("parts").toArray().at(0).toObject().value("text").toString();
        QCOMPARE(sent, QString("Close @hetzner\n\n[crew] @hetzner is the agent Hetzner (Claude Code, ~, on hetzner)."));

        // What it says comes as words.
        gemini.send({{"serverContent", QJsonObject{{"outputTranscription", QJsonObject{{"text", "Close Hetzner?"}}}}}});
        gemini.send({{"serverContent", QJsonObject{{"turnComplete", true}}}});
        QTRY_COMPARE(voice.transcript().last().toMap().value("text").toString(), QString("Close Hetzner?"));

        // Voice on, then off again: the same conversation, no new connection.
        voice.setVoiceOn(true);
        QVERIFY(voice.voiceOn());
        voice.setVoiceOn(false);
        QVERIFY(voice.on());
        QTRY_COMPARE(gemini.received.size(), 1);
        QVERIFY(gemini.received.takeFirst().value("realtimeInput").toObject().value("audioStreamEnd").toBool());
        QCOMPARE(gemini.connections, 1);
        voice.stop();
        QVERIFY(!voice.on());

        // Mentions: the longest name, case ignored, or a word that sounds like one.
        QCOMPARE(Voice::withMentions("ask @crew ios and @Crew", agents.list),
                 QString("ask @crew ios and @Crew\n\n[crew] @crew ios is the agent Crew iOS (Claude Code, ~/Work/crew, on omarchy).\n"
                         "[crew] @Crew is the agent Crew (Codex, ~/Work/crew, on omarchy)."));
        QCOMPARE(Voice::withMentions("how's @hetzner.", agents.list),
                 QString("how's @hetzner.\n\n[crew] @hetzner is the agent Hetzner (Claude Code, ~, on hetzner)."));
        QCOMPARE(Voice::withMentions("mail me@example.com", agents.list), QString("mail me@example.com"));
        QCOMPARE(Voice::withMentions("@nobody there", agents.list), QString("@nobody there"));
    }

    void supervisorSeesRenderedScreen() {
        FakeGemini gemini;
        FakeAgents agents;
        agents.list = {{"a1", "crew", "Claude Code", "~/Work/crew", "omarchy", "working", {}, true},
                       {"a2", "auneme", "Codex", "~/Work/auneme", "omarchy", "idle", {}, false}};
        agents.screens["a1"] = QStringList{"build started", "compiling main.cpp"};
        agents.screens["a2"] = QStringList{"tests: 12 passed", "ready>"};
        Voice::Options options;
        options.url = gemini.url();
        options.key = "test-key";
        options.audio = false;
        Voice voice(&agents, options);
        voice.start();

        QTRY_COMPARE(gemini.received.size(), 1);
        gemini.received.clear();
        gemini.send({{"setupComplete", QJsonObject()}});
        QTRY_COMPARE(voice.state(), QString("listening"));

        // Initial focused screen is pushed silently (turnComplete: false) once ready.
        QTRY_COMPARE_WITH_TIMEOUT(gemini.received.size(), 1, 2000);
        const QJsonObject initial = gemini.received.takeFirst().value("clientContent").toObject();
        QVERIFY(!initial.value("turnComplete").toBool());
        const QString initialText = initial.value("turns").toArray().at(0).toObject()
                                        .value("parts").toArray().at(0).toObject().value("text").toString();
        QVERIFY2(initialText.contains("[crew] Screen update for crew (on omarchy):\nbuild started\ncompiling main.cpp"),
                 qPrintable(initialText));

        // Typing a message when screen hasn't changed does not duplicate the tail.
        voice.send("status?");
        QTRY_COMPARE(gemini.received.size(), 1);
        const QString firstTyped = gemini.received.takeFirst().value("clientContent").toObject()
                                       .value("turns").toArray().at(0).toObject()
                                       .value("parts").toArray().at(0).toObject().value("text").toString();
        QCOMPARE(firstTyped, QString("status?"));
        gemini.send({{"serverContent", QJsonObject{{"outputTranscription", QJsonObject{{"text", "Compiling."}}},
                                                   {"turnComplete", true}}}});
        QTRY_COMPARE(voice.state(), QString("listening"));

        // When the focused screen changes, the next typed turn attaches it.
        agents.screens["a1"] = QStringList{"build started", "error: missing semicolon"};
        voice.send("what broke?");
        QTRY_COMPARE(gemini.received.size(), 1);
        const QString secondTyped = gemini.received.takeFirst().value("clientContent").toObject()
                                        .value("turns").toArray().at(0).toObject()
                                        .value("parts").toArray().at(0).toObject().value("text").toString();
        QVERIFY2(secondTyped.contains("[crew] Current screen of crew (on omarchy):\nbuild started\nerror: missing semicolon"),
                 qPrintable(secondTyped));
        gemini.send({{"serverContent", QJsonObject{{"outputTranscription", QJsonObject{{"text", "Missing semicolon."}}},
                                                   {"turnComplete", true}}}});
        QTRY_COMPARE(voice.state(), QString("listening"));

        // Mentioning another agent attaches that agent's screen tail.
        voice.send("check @auneme");
        QTRY_COMPARE(gemini.received.size(), 1);
        const QString thirdTyped = gemini.received.takeFirst().value("clientContent").toObject()
                                       .value("turns").toArray().at(0).toObject()
                                       .value("parts").toArray().at(0).toObject().value("text").toString();
        QVERIFY2(thirdTyped.contains("[crew] @auneme is the agent auneme"), qPrintable(thirdTyped));
        QVERIFY2(thirdTyped.contains("[crew] Current screen of auneme (on omarchy):\ntests: 12 passed\nready>"),
                 qPrintable(thirdTyped));
        gemini.send({{"serverContent", QJsonObject{{"outputTranscription", QJsonObject{{"text", "12 tests passed."}}},
                                                   {"turnComplete", true}}}});
        QTRY_COMPARE(voice.state(), QString("listening"));

        // Terminal output settling on the focused agent pushes a silent screen update.
        agents.screens["a1"] = QStringList{"error fixed", "build succeeded"};
        emit agents.screenChanged("a1");
        QTest::qWait(500);
        QVERIFY(gemini.received.isEmpty());
        QTRY_COMPARE_WITH_TIMEOUT(gemini.received.size(), 1, 4000);
        const QJsonObject settled = gemini.received.takeFirst().value("clientContent").toObject();
        QVERIFY(!settled.value("turnComplete").toBool());
        QVERIFY(settled.value("turns").toArray().at(0).toObject().value("parts").toArray().at(0).toObject()
                    .value("text").toString().contains("build succeeded"));

        // Unchanged screen does not send a duplicate update.
        emit agents.screenChanged("a1");
        QTest::qWait(2800);
        QVERIFY(gemini.received.isEmpty());
    }

    void supervisorStreamsFastTypedRepliesAndTools() {
        FakeGemini gemini;
        FakeTextSse sse;
        FakeAgents agents;
        voice::Agent crew{"a1", "crew", "Claude Code", "~/Work/crew", "omarchy", "working", {}, true, {}, "tests: 63 passed"};
        voice::Agent auneme{"a2", "auneme", "Codex", "~/Work/auneme", "omarchy", "idle", {}, false};
        agents.list = {crew, auneme};
        agents.hangScreen = true;

        // First SSE turn returns a functionCall with thoughtSignature; second streams text.
        const auto sseEvent = [](const QJsonArray &parts) {
            return QJsonObject{
                {"candidates", QJsonArray{QJsonObject{{"content", QJsonObject{{"parts", parts}}}}}},
            };
        };
        sse.queuedReplies.append({sseEvent(QJsonArray{QJsonObject{
            {"functionCall", QJsonObject{{"id", "fc1"}, {"name", "list_agents"}, {"args", QJsonObject{}}}},
            {"thoughtSignature", QStringLiteral("sig-123")},
        }})});
        sse.queuedReplies.append({
            sseEvent(QJsonArray{QJsonObject{{"text", QStringLiteral("Crew is ")}}}),
            sseEvent(QJsonArray{QJsonObject{{"text", QStringLiteral("passing tests.")}}}),
        });

        Voice::Options options;
        options.url = gemini.url();
        options.textUrl = sse.url();
        options.key = "test-key";
        options.audio = false;
        Voice voice(&agents, options);

        // Typed message with voice off streams via HTTP SSE, never opens Live WS,
        // and does not hang even when the screen read never returns.
        voice.send("What's everyone doing?");
        QTRY_COMPARE_WITH_TIMEOUT(sse.bodies.size(), 2, 3000);
        QTRY_COMPARE(voice.state(), QString("off"));
        QCOMPARE(gemini.connections, 0);
        QCOMPARE(sse.lastKey, QByteArray("test-key"));

        const QJsonObject firstReq = sse.bodies.at(0);
        QCOMPARE(firstReq.value("generationConfig").toObject().value("thinkingConfig").toObject()
                     .value("thinkingLevel").toString(),
                 QString("MINIMAL"));
        for (const QJsonValue &v : firstReq.value("tools").toArray().at(0).toObject()
                                       .value("functionDeclarations").toArray())
            QVERIFY(!v.toObject().contains("behavior"));

        const QJsonArray secondContents = sse.bodies.at(1).value("contents").toArray();
        QCOMPARE(secondContents.size(), 3);
        QCOMPARE(secondContents.at(1).toObject().value("parts").toArray().at(0).toObject()
                     .value("thoughtSignature").toString(),
                 QString("sig-123"));
        const QJsonObject toolResp = secondContents.at(2).toObject().value("parts").toArray().at(0).toObject()
                                         .value("functionResponse").toObject();
        QCOMPARE(toolResp.value("name").toString(), QString("list_agents"));
        QCOMPARE(toolResp.value("response").toObject().value("agents").toArray().at(0).toObject()
                     .value("screen_tail").toString(),
                 QString("tests: 63 passed"));

        QCOMPARE(voice.transcript().last().toMap().value("who").toString(), QString("crew"));
        QCOMPARE(voice.transcript().last().toMap().value("text").toString(), QString("Crew is passing tests."));
    }

    void supervisorSurfacesWaitingAgentsInTypedAndVoiceModes() {
        FakeGemini gemini;
        FakeTextSse sse;
        FakeAgents agents;
        agents.list = {{"a1", "FullDNA Body Comp", "Antigravity", "~", "omarchy", "working", {}, false},
                       {"a2", "Crew", "Claude Code", "~/Work/crew", "omarchy", "working", {}, true}};
        agents.screens["a1"] = QStringList{"Allow Bash(git status)?", "1. Yes", "2. No"};
        agents.screens["a2"] = QStringList{"Committed 42123ff to master.", "100% tests passed."};

        const auto sseEvent = [](const QString &text) {
            return QJsonObject{
                {"candidates", QJsonArray{QJsonObject{
                    {"content", QJsonObject{{"parts", QJsonArray{QJsonObject{{"text", text}}}}}}}}},
            };
        };
        sse.queuedReplies.append({sseEvent(QStringLiteral("FullDNA Body Comp wants to run git status."))});
        sse.queuedReplies.append({sseEvent(QStringLiteral("Crew pushed 42123ff to master — all tests pass."))});

        Voice::Options options;
        options.url = gemini.url();
        options.textUrl = sse.url();
        options.key = "test-key";
        options.audio = false;
        Voice voice(&agents, options);
        voice.setPanelOpen(true);

        // Typed mode (voice off, panel open): needs-you transition posts notice AND fast LLM summary.
        agents.list[0].state = "needs you";
        agents.list[0].question = "permission to go on";
        emit agents.changed();
        QTRY_COMPARE_WITH_TIMEOUT(sse.bodies.size(), 1, 3000);
        QTRY_COMPARE(voice.state(), QString("off"));
        QCOMPARE(gemini.connections, 0);
        const QString sysText = sse.bodies.first().value("systemInstruction").toObject().value("parts").toArray()
                                    .at(0).toObject().value("text").toString();
        QVERIFY(sysText.contains("live, authoritative snapshot"));
        const QString userText = sse.bodies.first().value("contents").toArray().at(0).toObject()
                                     .value("parts").toArray().at(0).toObject().value("text").toString();
        QVERIFY(userText.contains("[crew] FullDNA Body Comp needs you: permission to go on"));
        QVERIFY(userText.contains("Allow Bash(git status)?"));
        QCOMPARE(voice.transcript().last().toMap().value("text").toString(),
                 QString("FullDNA Body Comp wants to run git status."));

        // Done transition while voice off also runs fast terse summary with screen tail.
        agents.list[1].state = "done";
        emit agents.changed();
        QTRY_COMPARE_WITH_TIMEOUT(sse.bodies.size(), 2, 3000);
        QTRY_COMPARE(voice.state(), QString("off"));
        QCOMPARE(gemini.connections, 0);
        const QJsonArray contents2 = sse.bodies.at(1).value("contents").toArray();
        const QString doneText = contents2.last().toObject().value("parts").toArray().at(0).toObject()
                                     .value("text").toString();
        QVERIFY(doneText.contains("[crew] Crew is done"));
        QVERIFY(doneText.contains("Committed 42123ff to master."));
        QVERIFY(!QJsonDocument(contents2).toJson().contains("Allow Bash(git status)?"));
        QCOMPARE(voice.transcript().last().toMap().value("who").toString(), QString("crew"));
        QCOMPARE(voice.transcript().last().toMap().value("text").toString(),
                 QString("Crew pushed 42123ff to master — all tests pass."));

        agents.screens["a2"] = QStringList{"Shipped to production", "> Improve labels",
                                             "Running new-worktree", "0/6 steps", "> "};
        for (int i = 0; i < 2; ++i) {
            sse.queuedReplies.append({sseEvent(QStringLiteral("Creating the worktree."))});
            voice.send("What is it doing?");
            QTRY_COMPARE(sse.bodies.size(), 3 + i);
            QTRY_COMPARE(voice.state(), QString("off"));
            const auto body = QJsonDocument(sse.bodies.last().value("contents").toArray()).toJson();
            QVERIFY(!body.contains("Shipped to production"));
            QCOMPARE(body.count("Running new-worktree"), 1);
        }

        // Turning voice on while an agent is ALREADY waiting seeds an announcement on connect
        // and warns Live that the startup roster is initial-only.
        Voice voiceLive(&agents, options);
        voiceLive.start();
        QTRY_COMPARE(gemini.received.size(), 1);
        const QString liveSys = gemini.received.takeFirst().value("setup").toObject()
                                    .value("systemInstruction").toObject().value("parts").toArray()
                                    .at(0).toObject().value("text").toString();
        QVERIFY(liveSys.contains("only the initial snapshot"));
        gemini.send({{"setupComplete", QJsonObject()}});
        QTRY_COMPARE_WITH_TIMEOUT(gemini.received.size(), 1, 3000);
        const QJsonObject ann = gemini.received.takeFirst().value("clientContent").toObject();
        QVERIFY(ann.value("turnComplete").toBool());
        const QString annText = ann.value("turns").toArray().at(0).toObject()
                                    .value("parts").toArray().at(0).toObject().value("text").toString();
        QVERIFY(annText.contains("[crew] FullDNA Body Comp needs you: permission to go on"));
    }

    void voicePlaysASampleOfAVoice() {
        FakeGemini gemini;
        FakeAgents agents;
        QTemporaryDir dir;
        Voice::Options options;
        options.url = gemini.url();
        options.key = "test-key";
        options.audio = false;
        options.cacheFolder = dir.path() + "/voices";
        options.systemLanguages = {"en-GB"};
        Voice voice(&agents, options);

        // Choosing a voice asks for a sample in it, in its language.
        voice.setVoiceName("Kore");
        QCOMPARE(voice.previewing(), QString("Kore"));
        QTRY_COMPARE(gemini.received.size(), 1);
        const QJsonObject setup = gemini.received.takeFirst().value("setup").toObject();
        const QJsonObject speech = setup.value("generationConfig").toObject().value("speechConfig").toObject();
        QCOMPARE(speech.value("voiceConfig").toObject().value("prebuiltVoiceConfig").toObject()
                     .value("voiceName").toString(), QString("Kore"));
        QCOMPARE(speech.value("languageCode").toString(), QString("en-GB"));
        QVERIFY(!setup.contains("tools"));
        const QString said = setup.value("systemInstruction").toObject().value("parts").toArray().at(0).toObject()
                                 .value("text").toString();
        QVERIFY(said.contains("the voice you'll talk with about your work in Crew"));
        QVERIFY(!said.contains("coding agents"));
        gemini.send({{"setupComplete", QJsonObject()}});
        QTRY_COMPARE(gemini.received.size(), 1);
        QVERIFY(gemini.received.takeFirst().contains("clientContent"));
        const QByteArray pcm(4800, '\x01');
        gemini.send({{"serverContent",
                      QJsonObject{{"modelTurn",
                                   QJsonObject{{"parts", QJsonArray{QJsonObject{
                                                             {"inlineData", QJsonObject{{"mimeType", "audio/pcm;rate=24000"},
                                                                                        {"data", QString::fromLatin1(pcm.toBase64())}}}}}}}}}}});
        gemini.send({{"serverContent", QJsonObject{{"turnComplete", true}}}});
        QTRY_VERIFY(voice.previewing().isEmpty());
        QCOMPARE(voice.previewAudio(), pcm);
        QVERIFY(QFile::exists(dir.path() + "/voices/Kore-en-GB-2.pcm"));

        // Kept: the next time, Gemini isn't asked again.
        const int connections = gemini.connections;
        Voice again(&agents, options);
        again.preview("Kore");
        QCOMPARE(again.previewAudio(), pcm);
        QTest::qWait(200);
        QCOMPARE(gemini.connections, connections);
    }

    void voiceSpeaksTheLanguageNotTheRegion() {
        // As Qt gives them on a Mac in American English, with its region the UK.
        QCOMPARE(Voice::spokenLanguage({"en-Latn-US", "en-US", "en-Latn", "en", "en-Latn-GB", "en-GB"}), QString("en-US"));
        QCOMPARE(Voice::spokenLanguage({"en-Latn-GB", "en-GB", "en"}), QString("en-GB"));
        QCOMPARE(Voice::spokenLanguage({"da-Latn-DK", "da-DK", "da"}), QString("da-DK"));
        QCOMPARE(Voice::spokenLanguage({"C"}), QString("en-US"));
        QCOMPARE(Voice::spokenLanguage({}), QString("en-US"));
    }

    void voiceRemembersItsSettings() {
        QTemporaryDir dir;
        FakeAgents agents;
        Voice::Options options;
        options.settingsFile = dir.path() + "/voice.json";
        options.audio = false;
        {
            Voice voice(&agents, options);
            voice.setVoiceName("Charon");
            voice.setBargeIn(true);
        }
        {
            Voice voice(&agents, options);
            QCOMPARE(voice.voiceName(), QString("Charon"));
            QVERIFY(voice.bargeIn());
        }
        // The language: the computer's until another is chosen.
        options.systemLanguages = {"en-Latn-GB", "en-GB", "en"};
        {
            Voice voice(&agents, options);
            QCOMPARE(voice.automaticLanguage(), QString("en-GB"));
            QCOMPARE(voice.speaks(), QString("en-GB"));
            voice.setLanguage("klingon");
            QVERIFY(voice.language().isEmpty());
            voice.setLanguage("pt-BR");
            QCOMPARE(voice.speaks(), QString("pt-BR"));
        }
        {
            Voice voice(&agents, options);
            QCOMPARE(voice.language(), QString("pt-BR"));
            QCOMPARE(Voice::languageName("pt-BR"), QString("Português (Brasil)"));
            QCOMPARE(Voice::languageName("en-GB"), QString("English (United Kingdom)"));
            bool listed = false;
            for (const QVariant &entry : voice.languages())
                listed = listed || entry.toMap().value("code") == "en-GB";
            QVERIFY(listed);
            voice.setLanguage({});
        }
        // A voice or language there isn't leaves the usual one.
        QVERIFY(write(options.settingsFile, R"({"bargeIn": true, "voice": "Nobody", "language": "x"})"));
        Voice voice(&agents, options);
        QCOMPARE(voice.voiceName(), QString("Puck"));
        QVERIFY(voice.language().isEmpty());
        QVERIFY(voice.bargeIn());
    }

    void voiceSaysWhereTheKeyGoes() {
        QTemporaryDir dir;
        const QByteArray saved = qgetenv("GEMINI_API_KEY");
        qunsetenv("GEMINI_API_KEY");
        FakeAgents agents;
        Voice::Options options;
        options.url = QUrl("ws://127.0.0.1:9");
        options.keyFile = dir.path() + "/gemini.env";
        options.audio = false;
        Voice voice(&agents, options);
        QVERIFY(!voice.hasKey());
        voice.start();
        QCOMPARE(voice.state(), QString("error"));
        QVERIFY(voice.error().contains(QDir::toNativeSeparators(options.keyFile)));
        QVERIFY(write(options.keyFile, "# mine\nexport GEMINI_API_KEY=\"from-file\"\n"));
        QVERIFY(voice.hasKey());
        if (!saved.isEmpty())
            qputenv("GEMINI_API_KEY", saved);
    }

    void voiceToolsReachRealAgents() {
        Rig rig({{"claude", {"/bin/sh", "-c", "printf 'ready\\n'; cat"}}});
        QTemporaryDir dir;
        QTRY_VERIFY(rig.local()->connected());
        QCOMPARE(create(*rig.backend, "local", "claude", dir.path(), "echoer"), QString());
        QTRY_COMPARE(rig.backend->sessions().size(), 1);
        Session *session = rig.backend->session(0);
        BackendAgents agents(rig.backend.get());
        QCOMPARE(agents.agents().first().name, QString("echoer"));
        QCOMPARE(agents.agents().first().state, QString("not started"));
        // It isn't started for a read.
        QStringList rows{"unset"};
        agents.screen(session->id(), [&](const QStringList &r) { rows = r; });
        QVERIFY(rows.isEmpty());
        QVERIFY(!session->started());

        session->attach(10, 40);
        QTRY_VERIFY(session->running());
        QTRY_VERIFY(screen(session).contains("ready"));
        agents.say(session->id(), "hello there");
        // cat echoes what the terminal echoed: twice, once Enter has gone.
        QTRY_COMPARE(screen(session).count("hello there"), 2);
        rows.clear();
        agents.screen(session->id(), [&](const QStringList &r) { rows = r; });
        QTRY_VERIFY(rows.contains("hello there"));
        agents.press(session->id(), "x\r");
        QTRY_VERIFY(screen(session).contains("\nx\nx"));
    }

    void crewdPeeksScrollbackWithoutAttaching() {
        Rig rig({{"claude", {"/bin/sh", "-c", "i=1; while [ $i -le 25 ]; do printf 'line-%02d\\n' $i; i=$((i+1)); done; sleep 30"}}});
        QTemporaryDir dir;
        QTRY_VERIFY(rig.local()->connected());
        QVERIFY(rig.local()->supportsPeek());

        // Peeking an unstarted agent returns empty without starting it.
        QCOMPARE(create(*rig.backend, "local", "claude", dir.path(), "scroller"), QString());
        QTRY_COMPARE(rig.backend->sessions().size(), 1);
        Session *session = rig.backend->session(0);
        QStringList peeked{"unset"};
        rig.local()->peek(session->id(), 30, [&](const QStringList &lines) { peeked = lines; });
        QTRY_VERIFY(peeked.isEmpty());
        QVERIFY(!session->started());

        // Start it on a 6-row terminal so most lines scroll into scrollback.
        const QString id = session->id();
        session->attach(6, 40);
        QTRY_VERIFY(screen(session).contains("line-25"));
        // Reopen the window so the session is running in crewd but not attached
        // locally; BackendAgents::screen must use crewd's peek RPC (including scrollback).
        rig.backend.reset();
        rig.startWindow();
        QTRY_VERIFY(rig.local()->connected());
        QTRY_COMPARE(rig.backend->sessions().size(), 1);
        Session *reopened = rig.backend->session(0);
        QCOMPARE(reopened->id(), id);
        QVERIFY(!reopened->hasScreen());
        BackendAgents agents(rig.backend.get());
        QStringList rows;
        agents.screen(id, [&](const QStringList &r) { rows = r; });
        QTRY_VERIFY(rows.contains("line-25"));
        QVERIFY(!reopened->hasScreen());
        // Scrollback lines above the 6 visible rows are included too.
        QVERIFY2(rows.contains("line-05"), qPrintable(rows.join('\n')));
        // Calling peek directly with a smaller limit returns only the tail.
        QStringList tail;
        rig.local()->peek(id, 4, [&](const QStringList &lines) { tail = lines; });
        QTRY_COMPARE(tail, QStringList({"line-22", "line-23", "line-24", "line-25"}));
    }

    void windowStartsAnAgentAndShowsIt() {
        // A temp language and theme, so the test never depends on the desktop's.
        QTemporaryDir dir;
        Translator translator(dir.path() + "/language");
        QCoreApplication::installTranslator(&translator);
        Theme theme(dir.path());
        Rig rig({{"claude", {"/bin/sh", "-c", "printf 'hello from the agent\\n'; cat"}},
                 {"agy", {"/bin/sh", "-c", "printf 'agy here\\n'; cat"}}});
        Backend &backend = *rig.backend;
        QTRY_VERIFY(rig.local()->connected());
        // Voice with no key: it says where one goes.
        const QByteArray savedKey = qgetenv("GEMINI_API_KEY");
        qunsetenv("GEMINI_API_KEY");
        // Test the manual-entry path without depending on the host's Tailscale.
        const bool hadTailscale = qEnvironmentVariableIsSet("CREW_TAILSCALE");
        const QByteArray savedTailscale = qgetenv("CREW_TAILSCALE");
        qputenv("CREW_TAILSCALE", "");
        BackendAgents voiceAgents(&backend);
        Voice::Options voiceOptions;
        voiceOptions.keyFile = dir.path() + "/gemini.env";
        voiceOptions.audio = false;
        Voice voice(&voiceAgents, voiceOptions);

        QQmlApplicationEngine engine;
        QStringList warnings;
        connect(&engine, &QQmlEngine::warnings, this, [&](const QList<QQmlError> &errors) {
            for (const auto &error : errors)
                warnings << error.toString();
        });
        Updater::Options updaterOpts;
        updaterOpts.config = backend.config();
        updaterOpts.autoSchedule = false;
        auto *updater = new Updater(updaterOpts, &voice);
        engine.rootContext()->setContextProperty("translator", &translator);
        engine.rootContext()->setContextProperty("theme", &theme);
        engine.rootContext()->setContextProperty("backend", &backend);
        engine.rootContext()->setContextProperty("sync", backend.sync());
        engine.rootContext()->setContextProperty("voice", &voice);
        engine.rootContext()->setContextProperty("updater", updater);
        engine.load(QUrl("qrc:/Main.qml"));
        QVERIFY(!engine.rootObjects().isEmpty());
        auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().first());
        QVERIFY(window);
        QVERIFY(QTest::qWaitForWindowExposed(window));
        window->requestActivate();
        QVERIFY(QTest::qWaitForWindowActive(window));

        auto *empty = item(window->contentItem(), "emptyState");
        QVERIFY(empty && empty->isVisible());

        // Ctrl+Shift+N asks for a folder; Enter starts the agent there.
        QTest::keyClick(window, Qt::Key_N, Qt::ControlModifier | Qt::ShiftModifier);
        auto *dialog = item(window->contentItem(), "newSession");
        QTRY_VERIFY(dialog->isVisible());
        auto *folder = item(window->contentItem(), "folderField");
        QTRY_VERIFY(folder->hasActiveFocus());

        // Adding a computer has buttons for it: Add, once there's a name,
        // and Cancel, which puts the field away and leaves the dialog open.
        QMetaObject::invokeMethod(item(window->contentItem(), "addHostButton"), "clicked");
        auto *hostField = item(window->contentItem(), "hostField");
        auto *addHost = item(window->contentItem(), "addHostConfirm");
        QTRY_VERIFY(hostField->isVisible() && hostField->hasActiveFocus());
        QVERIFY(addHost->isVisible());
        QVERIFY(!addHost->isEnabled());
        hostField->setProperty("text", "somewhere");
        QVERIFY(addHost->isEnabled());
        QMetaObject::invokeMethod(item(window->contentItem(), "addHostCancel"), "clicked");
        QTRY_VERIFY(!hostField->isVisible());
        QVERIFY(dialog->isVisible());
        QCOMPARE(hostField->property("text").toString(), QString());
        QTRY_VERIFY(folder->hasActiveFocus());

        folder->setProperty("text", dir.path());
        QTest::keyClick(window, Qt::Key_Return);
        QTRY_VERIFY(!dialog->isVisible());
        QCOMPARE(backend.sessions().size(), 1);
        QVERIFY(!empty->isVisible());

        auto *terminal = qobject_cast<TerminalView *>(item(window->contentItem(), "terminal"));
        QVERIFY(terminal);
        Session *session = backend.session(0);
        QCOMPARE(terminal->session(), session);
        QTRY_VERIFY(session->running());
        QTRY_COMPARE(session->cols(), terminal->columns());
        QTRY_VERIFY(screen(session).contains("hello from the agent"));
        QTRY_VERIFY(terminal->hasActiveFocus());

        // Keys go to the agent; cat sends them back.
        for (const char c : QByteArray("echo me"))
            QTest::keyClick(window, c);
        QTest::keyClick(window, Qt::Key_Return);
        QTRY_COMPARE(screen(session).count("echo me"), 2);

        // A second agent, then back to the first with Ctrl+PgUp.
        QTest::keyClick(window, Qt::Key_N, Qt::ControlModifier | Qt::ShiftModifier);
        QTRY_VERIFY(folder->hasActiveFocus());
        QTest::keyClick(window, Qt::Key_Backtab, Qt::ShiftModifier);
        QCOMPARE(dialog->property("agent").toString(), QString("agy"));
        folder->setProperty("text", dir.path() + "/");
        // With nothing left to complete, Tab moves on to the name.
        // Ctrl+D asks for an agent that doesn't ask; a second press undoes it.
        QTest::keyClick(window, Qt::Key_D, Qt::ControlModifier);
        QVERIFY(dialog->property("skipPermissions").toBool());
        QTest::keyClick(window, Qt::Key_D, Qt::ControlModifier);
        QVERIFY(!dialog->property("skipPermissions").toBool());
        QTest::keyClick(window, Qt::Key_D, Qt::ControlModifier);
        auto *name = item(window->contentItem(), "nameField");
        QVERIFY(name);
        QCOMPARE(name->property("text").toString(), QString());
        QTest::keyClick(window, Qt::Key_Tab);
        QTRY_VERIFY(name->hasActiveFocus());
        for (const char c : QByteArray("reviewer"))
            QTest::keyClick(window, c);
        QTest::keyClick(window, Qt::Key_Return);
        QTRY_COMPARE(backend.sessions().size(), 2);
        QCOMPARE(backend.session(1)->agent(), QString("agy"));
        QCOMPARE(backend.session(1)->name(), QString("reviewer"));
        QVERIFY(backend.session(1)->skipPermissions());
        QVERIFY(!session->skipPermissions());
        auto *badge = item(window->contentItem(), "skipPermissionsBadge");
        QVERIFY(badge);
        QTRY_VERIFY(badge->isVisible());
        QCOMPARE(session->name(), QFileInfo(dir.path()).fileName());
        QTRY_VERIFY(screen(backend.session(1)).contains("agy here"));
        QTest::keyClick(window, Qt::Key_PageUp, Qt::ControlModifier);
        QCOMPARE(backend.current(), 0);
        QCOMPARE(terminal->session(), session);

        // Ctrl and a number go straight to that agent.
        QTest::keyClick(window, Qt::Key_2, Qt::ControlModifier);
        QTRY_COMPARE(backend.current(), 1);
        QTest::keyClick(window, Qt::Key_1, Qt::ControlModifier);
        QTRY_COMPARE(backend.current(), 0);
        QCOMPARE(terminal->session(), session);

        // Dragging a row in the sidebar moves the agent; the one shown stays shown.
        auto *list = item(window->contentItem(), "sessionList");
        QVERIFY(list);
        const auto dragRow = [&](int from, int to) {
            const QPoint start = list->mapToScene(QPointF(list->width() / 2, 52 * from + 26)).toPoint();
            const QPoint end = list->mapToScene(QPointF(list->width() / 2, 52 * to + 26)).toPoint();
            QTest::mousePress(window, Qt::LeftButton, {}, start);
            for (int step = 1; step <= 10; ++step)
                QTest::mouseMove(window, start + (end - start) * step / 10, 10);
            QTest::mouseRelease(window, Qt::LeftButton, {}, end, 10);
        };
        dragRow(1, 0);
        QTRY_COMPARE(backend.session(0)->name(), QString("reviewer"));
        QCOMPARE(backend.session(1), session);
        QCOMPARE(backend.current(), 1);
        QCOMPARE(terminal->session(), session);
        dragRow(0, 1);
        QTRY_COMPARE(backend.session(0), session);
        QCOMPARE(backend.current(), 0);

        // Closing a running agent asks first.
        QTest::keyClick(window, Qt::Key_W, Qt::ControlModifier | Qt::ShiftModifier);
        auto *confirm = item(window->contentItem(), "confirmClose");
        QTRY_VERIFY(confirm->isVisible());
        QTest::keyClick(window, Qt::Key_Escape);
        QTRY_VERIFY(!confirm->isVisible());
        QCOMPARE(backend.sessions().size(), 2);

        // A right click on a row offers what can be done to that agent; Close
        // asks about that one, not the one shown.
        QObject *menu = window->findChild<QObject *>("rowMenu");
        QVERIFY(menu);
        const auto menuItem = [&](const QString &text) -> QQuickItem * {
            for (int i = 0; i < menu->property("count").toInt(); ++i) {
                QQuickItem *entry = nullptr;
                QMetaObject::invokeMethod(menu, "itemAt", Q_RETURN_ARG(QQuickItem *, entry), Q_ARG(int, i));
                if (entry && entry->property("text") == text)
                    return entry;
            }
            return nullptr;
        };
        QTest::mouseClick(window, Qt::RightButton, {}, list->mapToScene(QPointF(list->width() / 2, 52 + 26)).toPoint());
        QTRY_VERIFY(menu->property("visible").toBool());
        QCOMPARE(menu->property("index").toInt(), 1);
        QVERIFY(menuItem("Rename") && menuItem("Restart") && menuItem("Copy folder path"));
        QQuickItem *close = menuItem("Close");
        QVERIFY(close && close->isEnabled());
        QTRY_VERIFY(close->isVisible() && close->height() > 0);
        QTest::mouseClick(window, Qt::LeftButton, {}, close->mapToScene(QPointF(close->width() / 2, close->height() / 2)).toPoint());
        QTRY_VERIFY(!menu->property("visible").toBool());
        QTRY_VERIFY(confirm->isVisible());
        QCOMPARE(confirm->property("heading").toString(), QString("Close reviewer?"));
        QCOMPARE(backend.current(), 0);
        QTest::keyClick(window, Qt::Key_Escape);
        QTRY_VERIFY(!confirm->isVisible());
        QCOMPARE(backend.sessions().size(), 2);

        auto *help = item(window->contentItem(), "help");
        QTest::keyClick(window, Qt::Key_F1);
        QTRY_VERIFY(help->isVisible());
        QTest::keyClick(window, Qt::Key_Escape);
        QTRY_VERIFY(!help->isVisible());

        // Ctrl+Shift+K (⌘K on macOS) finds agents and what can be done, to
        // the one shown or any other. It opens on the agent that isn't shown.
        auto *palette = item(window->contentItem(), "palette");
        auto *paletteField = item(window->contentItem(), "paletteField");
        QVERIFY(palette && paletteField);
#ifdef Q_OS_MACOS
        const Qt::KeyboardModifiers paletteModifiers = Qt::ControlModifier;
#else
        const Qt::KeyboardModifiers paletteModifiers = Qt::ControlModifier | Qt::ShiftModifier;
        // Ctrl+K alone stays the agent's.
        QTest::keyClick(window, Qt::Key_K, Qt::ControlModifier);
        QVERIFY(!palette->isVisible());
#endif
        const auto titleAt = [&](int i) {
            const QVariant results = palette->property("results");
            if (results.canConvert<QJSValue>()) {
                const QJSValue list = results.value<QJSValue>();
                if (list.isArray())
                    return list.property(i).property("title").toString();
            }
            return results.toList().value(i).toMap().value("title").toString();
        };
        const auto selectedTitle = [&] { return titleAt(palette->property("selected").toInt()); };
        const auto type = [&](const QByteArray &text) {
            for (const char c : text)
                QTest::keyClick(window, c);
        };
        QTest::keyClick(window, Qt::Key_K, paletteModifiers);
        QTRY_VERIFY(palette->isVisible());
        QTRY_VERIFY(paletteField->hasActiveFocus());
        QCOMPARE(selectedTitle(), QString("reviewer"));
        QTest::keyClick(window, Qt::Key_Return);
        QTRY_VERIFY(!palette->isVisible());
        QCOMPARE(backend.current(), 1);
        QTRY_VERIFY(terminal->hasActiveFocus());

        // Words in any order find an action on any agent: this one asks
        // about closing the agent not shown.
        QTest::keyClick(window, Qt::Key_1, Qt::ControlModifier);
        QTRY_COMPARE(backend.current(), 0);
        QTest::keyClick(window, Qt::Key_K, paletteModifiers);
        QTRY_VERIFY(paletteField->hasActiveFocus());
        type("rev close");
        QCOMPARE(selectedTitle(), QString("Close reviewer"));
        QTest::keyClick(window, Qt::Key_Return);
        QTRY_VERIFY(confirm->isVisible());
        QCOMPARE(confirm->property("heading").toString(), QString("Close reviewer?"));
        QTest::keyClick(window, Qt::Key_Escape);
        QTRY_VERIFY(!confirm->isVisible());
        QCOMPARE(backend.sessions().size(), 2);
        QCOMPARE(backend.current(), 0);

        // Tab on an agent lists only what can be done to it; Escape goes
        // back to everything, and again closes.
        QTest::keyClick(window, Qt::Key_K, paletteModifiers);
        QTRY_VERIFY(paletteField->hasActiveFocus());
        type("review");
        QCOMPARE(selectedTitle(), QString("reviewer"));
        QTest::keyClick(window, Qt::Key_Tab);
        QTRY_VERIFY(palette->property("target").value<QObject *>() == backend.session(1));
        QCOMPARE(titleAt(0), QString("Go to it"));
        QCOMPARE(paletteField->property("text").toString(), QString());
        QTest::keyClick(window, Qt::Key_Escape);
        QTRY_VERIFY(!palette->property("target").value<QObject *>());
        QVERIFY(palette->isVisible());
        QTest::keyClick(window, Qt::Key_Escape);
        QTRY_VERIFY(!palette->isVisible());

        // And what the window itself can do.
        QTest::keyClick(window, Qt::Key_K, paletteModifiers);
        QTRY_VERIFY(paletteField->hasActiveFocus());
        type("shortcuts");
        QCOMPARE(selectedTitle(), QString("Keyboard shortcuts"));
        QTest::keyClick(window, Qt::Key_Return);
        QTRY_VERIFY(help->isVisible());
        QTest::keyClick(window, Qt::Key_Escape);
        QTRY_VERIFY(!help->isVisible());
        QCOMPARE(backend.current(), 0);

        // An agent that stops says so, and Enter starts it again.
        rig.crewd().terminal(0)->stop();
        auto *exited = item(window->contentItem(), "exitedBar");
        QTRY_VERIFY(exited->isVisible());
        QTRY_VERIFY(terminal->hasActiveFocus());
        QTest::keyClick(window, Qt::Key_Return);
        QTRY_VERIFY(session->running());
        QTRY_VERIFY(!exited->isVisible());

        // Ctrl+Shift+Space turns voice on; without a key, the transcript
        // panel says where to put one.
        auto *transcript = item(window->contentItem(), "transcript");
        QVERIFY(transcript && !transcript->isVisible());
        QTest::keyClick(window, Qt::Key_Space, Qt::ControlModifier | Qt::ShiftModifier);
        QTRY_COMPARE(voice.state(), QString("error"));
        QTRY_VERIFY(transcript->isVisible());
        QVERIFY(item(window->contentItem(), "voiceProblem")->isVisible());

        // Another voice, from the menu in the panel.
        auto *voiceName = item(window->contentItem(), "voiceName");
        QVERIFY(voiceName && voiceName->isVisible());
        QObject *voiceMenu = window->findChild<QObject *>("voiceMenu");
        QVERIFY(voiceMenu);
        QCOMPARE(voiceMenu->property("count").toInt(), int(Voice::voices().size()));
        QTest::mouseClick(window, Qt::LeftButton, {}, voiceName->mapToScene(QPointF(voiceName->width() / 2, voiceName->height() / 2)).toPoint());
        QTRY_VERIFY(voiceMenu->property("opened").toBool());
        QQuickItem *charon = nullptr;
        QMetaObject::invokeMethod(voiceMenu, "itemAt", Q_RETURN_ARG(QQuickItem *, charon), Q_ARG(int, 1));
        QVERIFY(charon);
        QCOMPARE(charon->property("text").toString(), QString("Charon"));
        QTest::mouseClick(window, Qt::LeftButton, {}, charon->mapToScene(QPointF(charon->width() / 2, charon->height() / 2)).toPoint());
        QTRY_VERIFY(!voiceMenu->property("visible").toBool());
        QCOMPARE(voice.voiceName(), QString("Charon"));
        QVERIFY(voiceName->property("label").toString().startsWith("Charon"));

        // The Supervisor's message box: @ offers the agents, Tab puts one in,
        // Enter sends.
        auto *input = item(window->contentItem(), "supervisorInput");
        QVERIFY(input && input->isVisible());
        QTest::mouseClick(window, Qt::LeftButton, {}, input->mapToScene(QPointF(10, 8)).toPoint());
        QTRY_VERIFY(input->hasActiveFocus());
        for (const char c : QByteArray("ask @rev"))
            QTest::keyClick(window, c);
        auto *mentions = item(window->contentItem(), "mentions");
        QTRY_VERIFY(mentions && mentions->isVisible());
        QCOMPARE(mentions->property("matches").toList().size(), 1);
        QTest::keyClick(window, Qt::Key_Tab);
        QTRY_COMPARE(input->property("text").toString(), QString("ask @reviewer "));
        QVERIFY(!mentions->isVisible());
        for (const char c : QByteArray("how it goes"))
            QTest::keyClick(window, c);
        QTest::keyClick(window, Qt::Key_Return);
        QTRY_COMPARE(input->property("text").toString(), QString());
        bool sentIt = false;
        for (const QVariant &line : voice.transcript())
            sentIt = sentIt || (line.toMap().value("who") == "you" && line.toMap().value("text") == "ask @reviewer how it goes");
        QVERIFY(sentIt);
        // The Supervisor showing another agent leaves the keyboard here.
        backend.setCurrent(backend.current() == 0 ? 1 : 0);
        QTest::qWait(50);
        QVERIFY(input->hasActiveFocus());
        QTest::keyClick(window, Qt::Key_Escape);
        QTRY_VERIFY(!input->hasActiveFocus());

        // The Supervisor panel is one stream: decisions come in as cards with
        // buttons, and become a line saying how they ended. First a message
        // from another agent, sent once approved...
        auto *chip = item(window->contentItem(), "waitingChip");
        QVERIFY(chip && !chip->isVisible());
        const auto press = [&](const char *name) {
            auto *button = item(window->contentItem(), name);
            QVERIFY2(button && button->isVisible(), name);
            QTest::mouseClick(window, Qt::LeftButton, {},
                              button->mapToScene(QPointF(button->width() / 2, button->height() / 2)).toPoint());
        };
        const auto feedHas = [&](const QString &kind, const QString &key, const QString &value) {
            for (const QVariant &v : backend.feed())
                if (v.toMap().value("kind") == kind && v.toMap().value(key) == value)
                    return true;
            return false;
        };
        Session *asked = backend.session(0);
        crewd::Terminal *askedTerminal = nullptr;
        for (auto *t : rig.crewd().terminals())
            if (QString::fromStdString(t->id()) == asked->id())
                askedTerminal = t;
        QVERIFY(askedTerminal);
        asked->writeRaw("\r");
        bool queued = false;
        rig.local()->request({{"t", "agent_message"}, {"to", asked->id()}, {"text", "Please run the linter"},
                              {"from", QCborMap{{"id", "elsewhere"}, {"name", "helper"}, {"computer", "far"}}}},
                             [&](const QCborMap &reply) { queued = reply.value("status").toString() == "approval"; });
        QTRY_VERIFY(queued);
        QTRY_VERIFY(chip->isVisible());
        QTRY_VERIFY(item(window->contentItem(), "decision:open"));
        QTest::qWait(1200);
        QVERIFY(!screen(askedTerminal).contains("Please run the linter"));
        press("approvalSend");
        QTRY_VERIFY(screen(askedTerminal).contains("Please run the linter"));
        QTRY_VERIFY(!chip->isVisible());
        QTRY_VERIFY(feedHas("decision", "state", "delivered"));
        QTRY_VERIFY(item(window->contentItem(), "decision:delivered"));

        // ...then an agent's permission question, answered with its own
        // choice, once the agent (cat) is done repeating the message.
        QTRY_COMPARE(screen(askedTerminal).count("Please run the linter"), 2);
        QTRY_VERIFY(!askedTerminal->busy());
        // Where an agent asks: at the bottom of its screen.
        askedTerminal->feed("\033[2J\033[" + std::to_string(askedTerminal->rows()) + ";1HContinue? (y/n)");
        askedTerminal->hook("blocked", "permission", "Continue?");
        QTRY_VERIFY(chip->isVisible());
        QTRY_VERIFY(item(window->contentItem(), "approvalChoice:No")
                    && item(window->contentItem(), "approvalChoice:No")->isVisible());
        press("approvalChoice:No");
        QTRY_VERIFY(screen(askedTerminal).contains("(y/n)n"));
        QTRY_VERIFY(feedHas("decision", "state", "answered"));
        // The agent goes on, the question goes with it, and when it's done
        // that's in the stream too.
        askedTerminal->hook("working", "");
        QTRY_VERIFY(!chip->isVisible());
        askedTerminal->hook("done", "");
        QTRY_VERIFY(feedHas("event", "event", "finished"));

        // The panel's left edge drags it wider.
        auto *edge = item(window->contentItem(), "supervisorResize");
        QVERIFY(edge && edge->isVisible());
        const int before = backend.supervisorWidth();
        const QPoint grab = edge->mapToScene(QPointF(edge->width() / 2, 200)).toPoint();
        QTest::mousePress(window, Qt::LeftButton, {}, grab);
        QTest::mouseMove(window, grab - QPoint(40, 0));
        QTest::mouseMove(window, grab - QPoint(80, 0));
        QTest::mouseRelease(window, Qt::LeftButton, {}, grab - QPoint(80, 0));
        QTRY_VERIFY(backend.supervisorWidth() > before + 40);

        // Settings: Ctrl+, (Cmd+, on macOS, which Qt calls Ctrl too).
        auto *settings = item(window->contentItem(), "settings");
        QVERIFY(settings && !settings->isVisible());
        QTest::keyClick(window, Qt::Key_Comma, Qt::ControlModifier);
        QTRY_VERIFY(settings->isVisible());
        const auto click = [&](const char *name) {
            auto *target = item(window->contentItem(), name);
            QVERIFY2(target && target->isVisible(), name);
            QTRY_VERIFY2(target->width() > 0 && target->height() > 0, name);
            const auto settle = [&] {
                QPointF prev = target->mapToScene(QPointF(target->width() / 2, target->height() / 2));
                for (int i = 0; i < 6; ++i) {
                    window->requestUpdate();
                    QTest::qWait(25);
                    const QPointF cur = target->mapToScene(QPointF(target->width() / 2, target->height() / 2));
                    if ((cur - prev).manhattanLength() < 0.5)
                        break;
                    prev = cur;
                }
            };
            settle();
            if (auto *flick = item(window->contentItem(), "settingsFlick")) {
                for (QQuickItem *p = target->parentItem(); p; p = p->parentItem()) {
                    if (p == flick) {
                        const qreal top = target->mapToItem(flick, QPointF(0, 0)).y();
                        const qreal bottom = top + target->height();
                        if (top < 0 || bottom > flick->height()) {
                            const qreal curY = flick->property("contentY").toReal();
                            const qreal maxY = qMax<qreal>(0, flick->property("contentHeight").toReal() - flick->height());
                            flick->setProperty("contentY", qBound<qreal>(0, curY + top - flick->height() / 3, maxY));
                            settle();
                        }
                        break;
                    }
                }
            }
            QTest::mouseClick(window, Qt::LeftButton, {},
                              target->mapToScene(QPointF(target->width() / 2, target->height() / 2)).toPoint());
        };
        // General is the first/default tab (Workspace + Updates).
        QVERIFY(item(window->contentItem(), "settingsPanel:general")->isVisible());
        QVERIFY(!item(window->contentItem(), "settingsPanel:sync")->isVisible());
        const int size = backend.fontSize();
        click("larger");
        QCOMPARE(backend.fontSize(), size + 1);
        click("smaller");
        QCOMPARE(backend.fontSize(), size);

        // Sync tab shows Hub URL sign-in form when signed out.
        click("settingsTab:sync");
        QVERIFY(item(window->contentItem(), "settingsPanel:sync")->isVisible());
        QVERIFY(!item(window->contentItem(), "settingsPanel:general")->isVisible());
        QVERIFY(item(window->contentItem(), "hubUrlField")->isVisible());

        // Supervisor tab shows primary computer picker, CLI controls, and Clear history.
        click("settingsTab:supervisor");
        QVERIFY(item(window->contentItem(), "settingsPanel:supervisor")->isVisible());
        QVERIFY(item(window->contentItem(), "primaryComputerButton")->isVisible());
        QVERIFY(item(window->contentItem(), "historyClear")->isVisible());

        // Voice tab: voice grid, headphones toggle, language menu, and Gemini key.
        click("settingsTab:voice");
        QVERIFY(item(window->contentItem(), "settingsPanel:voice")->isVisible());
        QVERIFY(!item(window->contentItem(), "settingsPanel:supervisor")->isVisible());
        QTRY_VERIFY(item(window->contentItem(), "voice:Kore")->x() > 0);
        click("voice:Kore");
        if (voice.voiceName() != QString("Kore")) {
            auto *kore = item(window->contentItem(), "voice:Kore");
            const QPointF sc = kore ? kore->mapToScene(QPointF(kore->width() / 2, kore->height() / 2)) : QPointF();
            QVERIFY2(voice.voiceName() == QString("Kore"),
                     qPrintable(QString("actual=%1 kore=%2x%3 at (%4,%5) scene=(%6,%7)")
                                    .arg(voice.voiceName())
                                    .arg(kore ? kore->width() : -1)
                                    .arg(kore ? kore->height() : -1)
                                    .arg(kore ? kore->x() : -1)
                                    .arg(kore ? kore->y() : -1)
                                    .arg(sc.x())
                                    .arg(sc.y())));
        }
        click("bargeInToggle");
        if (!voice.bargeIn()) {
            auto *tog = item(window->contentItem(), "bargeInToggle");
            const QPointF sc = tog ? tog->mapToScene(QPointF(tog->width() / 2, tog->height() / 2)) : QPointF();
            QStringList chain;
            for (QQuickItem *p = tog; p; p = p->parentItem()) {
                chain << QString("%1(%2)[%3,%4 %5x%6]")
                             .arg(QString::fromLatin1(p->metaObject()->className()), p->objectName())
                             .arg(p->x())
                             .arg(p->y())
                             .arg(p->width())
                             .arg(p->height());
            }
            QVERIFY2(voice.bargeIn(),
                     qPrintable(QString("win=%1x%2 scene=(%3,%4) chain=%5")
                                    .arg(window->width())
                                    .arg(window->height())
                                    .arg(sc.x())
                                    .arg(sc.y())
                                    .arg(chain.join(" -> "))));
        }
        click("bargeInToggle");
        QVERIFY(!voice.bargeIn());
        // A language from the menu, then back to the computer's.
        QObject *languageMenu = window->findChild<QObject *>("languageMenu");
        QVERIFY(languageMenu);
        QCOMPARE(languageMenu->property("count").toInt(), int(voice.languages().size()) + 1);
        const auto pickLanguage = [&](const QString &code) {
            click("languageButton");
            QTRY_VERIFY(languageMenu->property("opened").toBool());
            QQuickItem *choice = nullptr;
            for (int i = 0; i < languageMenu->property("count").toInt() && !choice; ++i) {
                QQuickItem *at = nullptr;
                QMetaObject::invokeMethod(languageMenu, "itemAt", Q_RETURN_ARG(QQuickItem *, at), Q_ARG(int, i));
                if (at && at->objectName() == "language:" + code)
                    choice = at;
            }
            QVERIFY(choice);
            QMetaObject::invokeMethod(languageMenu, "dismiss");
            QMetaObject::invokeMethod(choice, "triggered");
            QTRY_VERIFY(!languageMenu->property("visible").toBool());
        };
        pickLanguage("da-DK");
        QCOMPARE(voice.language(), QString("da-DK"));
        QCOMPARE(voice.speaks(), QString("da-DK"));
        QVERIFY(item(window->contentItem(), "languageButton")->property("label").toString().startsWith("Dansk (Danmark)"));
        pickLanguage("");
        QVERIFY(voice.language().isEmpty());
        QCOMPARE(voice.speaks(), voice.automaticLanguage());
        // A key pasted in is kept for the person alone, and clears the error
        // that asked for one.
        QCOMPARE(voice.keySource(), QString());
        click("keyField");
        for (const char c : QByteArray("test-key-123"))
            QTest::keyClick(window, c);
        QTest::keyClick(window, Qt::Key_Return);
        QTRY_COMPARE(voice.keySource(), QString("file"));
        QVERIFY(voice.hasKey());
        QCOMPARE(voice.state(), QString("off"));
        QFile keyFile(voiceOptions.keyFile);
        QVERIFY(keyFile.open(QIODevice::ReadOnly));
        QCOMPARE(keyFile.readAll(), QByteArray("GEMINI_API_KEY=test-key-123\n"));
        QCOMPARE(keyFile.permissions() & (QFileDevice::ReadGroup | QFileDevice::ReadOther), QFileDevice::Permissions());
        // Agents tab: toggle whether agents' messages to each other wait for approval.
        click("settingsTab:agents");
        QVERIFY(item(window->contentItem(), "settingsPanel:agents")->isVisible());
        QVERIFY(backend.askBeforeAgentMessages());
        click("agentMessagesToggle");
        QVERIFY(!backend.askBeforeAgentMessages());
        click("agentMessagesToggle");
        QVERIFY(backend.askBeforeAgentMessages());
        QTest::keyClick(window, Qt::Key_Escape);
        QTRY_VERIFY(!settings->isVisible());
        if (!savedKey.isEmpty())
            qputenv("GEMINI_API_KEY", savedKey);
        if (hadTailscale)
            qputenv("CREW_TAILSCALE", savedTailscale);
        else
            qunsetenv("CREW_TAILSCALE");

        QVERIFY2(warnings.isEmpty(), qPrintable(warnings.join('\n')));
        QCoreApplication::removeTranslator(&translator);
    }

    void crewdPersistsItsIdAcrossRestarts() {
        QTemporaryDir state;
        const QString idPath = state.path() + "/id";
        const QString socket = state.path() + "/crewd.sock";
        const QRegularExpression uuidV4("^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$");

        QString firstId;
        {
            EmbeddedCrewd embedded(state.path(), socket);
            firstId = QString::fromStdString(embedded.daemon().id());
            QVERIFY2(uuidV4.match(firstId).hasMatch(), qPrintable(firstId));

            QFile idFile(idPath);
            QVERIFY(idFile.open(QIODevice::ReadOnly));
            QCOMPARE(QString::fromUtf8(idFile.readAll()).trimmed(), firstId);
            QCOMPARE(idFile.permissions() & (QFileDevice::ReadGroup | QFileDevice::WriteGroup | QFileDevice::ReadOther
                                             | QFileDevice::WriteOther),
                     QFileDevice::Permissions());

            // Sent in welcome to connecting clients.
            std::unique_ptr<Host> host(Host::overSocket("local", socket));
            host->start();
            QTRY_VERIFY(host->connected());
            QCOMPARE(host->crewdId(), firstId);
        }

        // Exact same UUID across restarts.
        {
            EmbeddedCrewd embedded(state.path(), socket);
            QCOMPARE(QString::fromStdString(embedded.daemon().id()), firstId);
        }

        // Malformed id file is regenerated cleanly with 0600 permissions.
        QVERIFY(write(idPath, "not-a-valid-uuid\n"));
        {
            EmbeddedCrewd embedded(state.path(), socket);
            const QString regenerated = QString::fromStdString(embedded.daemon().id());
            QVERIFY2(uuidV4.match(regenerated).hasMatch(), qPrintable(regenerated));
            QVERIFY(regenerated != firstId);
            QFile idFile(idPath);
            QVERIFY(idFile.open(QIODevice::ReadOnly));
            QCOMPARE(QString::fromUtf8(idFile.readAll()).trimmed(), regenerated);
            QCOMPARE(idFile.permissions() & (QFileDevice::ReadGroup | QFileDevice::WriteGroup | QFileDevice::ReadOther
                                             | QFileDevice::WriteOther),
                     QFileDevice::Permissions());
        }
    }

    void sshUsesAcceptNewHostKeyCheckingAndPorts() {
        const QStringList plain = Backend::ssh("devbox");
        const auto hasOpt = [](const QStringList &args, const QString &val) {
            const qsizetype idx = args.indexOf(val);
            return idx > 0 && args.at(idx - 1) == "-o";
        };
        QVERIFY(hasOpt(plain, "StrictHostKeyChecking=accept-new"));
        QVERIFY(hasOpt(plain, "ControlMaster=no"));
        QVERIFY(hasOpt(plain, "ControlPath=none"));
        QVERIFY(hasOpt(plain, "ConnectTimeout=10"));
        QVERIFY(hasOpt(plain, "ServerAliveInterval=5"));
        QVERIFY(hasOpt(plain, "ServerAliveCountMax=3"));
        QVERIFY(hasOpt(plain, "TCPKeepAlive=yes"));
        QCOMPARE(plain.at(plain.size() - 2), QString("--"));
        QCOMPARE(plain.last(), QString("devbox"));

        const QStringList withPort = Backend::ssh("dev@example.com:2222");
        const qsizetype p = withPort.indexOf("-p");
        QVERIFY(p > 0 && p + 1 < withPort.size());
        QCOMPARE(withPort.at(p + 1), QString("2222"));
        QCOMPARE(withPort.last(), QString("dev@example.com"));

        QVERIFY(Backend::remoteCommand().contains("/Applications/Crew.app/Contents/MacOS"));
    }

    void syncClientAndBackendReconcileDirectory() {
        FakeHub hub;
        Rig rig;
        QTRY_VERIFY(rig.local()->connected());
        const QString localId = QString::fromStdString(rig.crewd().id());
        QVERIFY(!localId.isEmpty());

        QTemporaryDir far;
        const QString remoteId = QStringLiteral("11111111-1111-4111-8111-111111111111");
        // Log every ssh invocation target so we prove the window never SSHs to itself.
        qputenv("CREW_SSH", fakeSsh(far.path(),
                                    "echo \"$@\" >> '" + far.path().toUtf8() + "/ssh.log'\n"
                                    "exec '" CREWD_PROGRAM "' --stdio --socket '" + far.path().toUtf8()
                                        + "/remote.sock' --state '" + far.path().toUtf8() + "/remote'\n")
                                .toLocal8Bit());

        hub.version = 1;
        hub.computers = QJsonArray{
            QJsonObject{{"id", remoteId}, {"name", "Hetzner"}, {"address", "dev@hetzner.ts.net"}, {"pushEnabled", true}},
            QJsonObject{{"id", localId}, {"name", "My Laptop"}, {"address", "mike@laptop.ts.net"}}};

        QCOMPARE(rig.backend->sync()->configureToken(hub.url(), hub.expectedToken), QString());
        QTRY_COMPARE(rig.backend->hosts().size(), 2);

        // Directory order is respected: [remote, local], with local bound to the local Host.
        auto *first = qobject_cast<Host *>(rig.backend->hosts().at(0));
        auto *second = qobject_cast<Host *>(rig.backend->hosts().at(1));
        QVERIFY(first && second);
        QVERIFY(!first->isLocal());
        QCOMPARE(first->directoryId(), remoteId);
        QCOMPARE(first->name(), QString("Hetzner"));
        QCOMPARE(first->address(), QString("dev@hetzner.ts.net"));
        QVERIFY(second->isLocal());
        QCOMPARE(second->key(), QString("local"));
        QCOMPARE(second->name(), QString("My Laptop"));
        QVERIFY(!rig.backend->needsSelfAdd());
        QTRY_VERIFY_WITH_TIMEOUT(first->connected(), 10000);

        // Never SSHed to itself.
        QFile sshLog(far.path() + "/ssh.log");
        QVERIFY(sshLog.open(QIODevice::ReadOnly));
        const QString logged = QString::fromUtf8(sshLog.readAll());
        QVERIFY(logged.contains("dev@hetzner.ts.net"));
        QVERIFY(!logged.contains("mike@laptop.ts.net"));

        // sync.json is 0600.
        QFile syncFile(rig.dir.path() + "/window/sync.json");
        QVERIFY(syncFile.exists());
        QCOMPARE(syncFile.permissions() & (QFileDevice::ReadGroup | QFileDevice::WriteGroup | QFileDevice::ReadOther
                                           | QFileDevice::WriteOther),
                 QFileDevice::Permissions());

        // Reordering and renaming in hub keeps the same remote Host* without dropping SSH.
        Host *originalRemote = first;
        hub.version = 2;
        hub.computers = QJsonArray{
            QJsonObject{{"id", localId}, {"name", "Workstation"}, {"address", "mike@laptop.ts.net"}},
            QJsonObject{{"id", remoteId}, {"name", "Devbox"}, {"address", "dev@hetzner.ts.net"}, {"pushEnabled", true}}};
        rig.backend->sync()->syncNow();
        QTRY_COMPARE(rig.backend->sync()->version(), 2);
        QCOMPARE(qobject_cast<Host *>(rig.backend->hosts().at(0)), second);
        QCOMPARE(qobject_cast<Host *>(rig.backend->hosts().at(1)), originalRemote);
        QVERIFY(originalRemote->connected());
        QCOMPARE(originalRemote->name(), QString("Devbox"));
        QCOMPARE(second->name(), QString("Workstation"));

        // Simulate a 409 Conflict: server advances behind client's back, then client adds a host.
        const QString otherId = QStringLiteral("22222222-2222-4222-8222-222222222222");
        hub.version = 3;
        hub.computers.append(QJsonObject{{"id", otherId}, {"name", "Mac Studio"}, {"address", "mike@studio.ts.net"}});
        QCOMPARE(rig.backend->addHost("dev@newbox.ts.net"), QString());
        QTRY_COMPARE(rig.backend->sync()->version(), 4);
        QCOMPARE(hub.conflictCount, 1);
        QCOMPARE(hub.computers.size(), 4);
        // Unknown fields on existing computers are preserved across PUTs.
        bool preservedExtra = false;
        bool hasMacStudio = false;
        bool hasNewbox = false;
        for (const QJsonValue &val : std::as_const(hub.computers)) {
            const QJsonObject obj = val.toObject();
            if (obj.value("id").toString() == remoteId)
                preservedExtra = obj.value("pushEnabled").toBool();
            if (obj.value("id").toString() == otherId)
                hasMacStudio = true;
            if (obj.value("address").toString() == "dev@newbox.ts.net")
                hasNewbox = true;
        }
        QVERIFY(preservedExtra);
        QVERIFY(hasMacStudio);
        QVERIFY(hasNewbox);

        // Rename, reorder, and remove push PUT /v1/directory.
        rig.backend->renameHost(otherId, "Studio");
        QTRY_COMPARE(rig.backend->sync()->version(), 5);
        QCOMPARE(qobject_cast<Host *>(rig.backend->host(otherId))->name(), QString("Studio"));

        rig.backend->moveHost(otherId, 0);
        QTRY_COMPARE(rig.backend->sync()->version(), 6);
        QCOMPARE(qobject_cast<Host *>(rig.backend->hosts().at(0))->directoryId(), otherId);

        rig.backend->removeHost("dev@newbox.ts.net");
        QTRY_COMPARE(rig.backend->sync()->version(), 7);
        QCOMPARE(hub.computers.size(), 3);
        QVERIFY(!rig.backend->host("dev@newbox.ts.net"));

        // Offline startup uses cached directory from sync.json.
        hub.server.close();
        rig.backend.reset();
        rig.startWindow();
        QTRY_COMPARE(rig.backend->hosts().size(), 3);
        QCOMPARE(qobject_cast<Host *>(rig.backend->hosts().at(0))->name(), QString("Studio"));
        QVERIFY(qobject_cast<Host *>(rig.backend->hosts().at(1))->isLocal());
        QCOMPARE(qobject_cast<Host *>(rig.backend->hosts().at(1))->name(), QString("Workstation"));

        // Sign out clears token and restores unsynced state.
        rig.backend->sync()->signOut();
        QVERIFY(!rig.backend->sync()->isSignedIn());
        QCOMPARE(rig.backend->hosts().size(), 1);
        QVERIFY(qobject_cast<Host *>(rig.backend->hosts().at(0))->isLocal());

        stopCrewd(far.path() + "/remote.sock");
        qunsetenv("CREW_SSH");
    }

    void syncBrowserSignInFlowEndToEnd() {
        FakeHub hub;
        hub.version = 1;
        hub.computers = QJsonArray{
            QJsonObject{{"id", "33333333-3333-4333-8333-333333333333"}, {"name", "Box"}, {"address", "dev@box.ts.net"}}};

        QTemporaryDir dir;
        SyncClient sync(dir.path() + "/sync.json");
        QUrl openedUrl;
        sync.setUrlOpener([&](const QUrl &url) {
            openedUrl = url;
            return true;
        });

        const auto sendCallback = [](quint16 port, const QByteArray &pathAndQuery) -> QByteArray {
            QTcpSocket client;
            client.connectToHost(QHostAddress::LocalHost, port);
            if (!client.waitForConnected(2000))
                return {};
            client.write("GET " + pathAndQuery + " HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
            client.flush();
            QByteArray resp;
            QElapsedTimer timer;
            timer.start();
            while (timer.elapsed() < 2000) {
                QCoreApplication::processEvents(QEventLoop::AllEvents, 20);
                if (client.bytesAvailable())
                    resp.append(client.readAll());
                if (client.state() == QAbstractSocket::UnconnectedState && !client.bytesAvailable())
                    break;
            }
            return resp;
        };

        // Invalid state nonce is rejected with 400.
        QCOMPARE(sync.startBrowserSignIn(hub.url()), QString());
        QVERIFY(sync.isSigningIn());
        QVERIFY(sync.authPort() > 0);
        const QByteArray badResp = sendCallback(sync.authPort(), "/callback?code=code-123&state=wrong-state");
        QVERIFY2(badResp.startsWith("HTTP/1.1 400"), badResp.constData());
        QVERIFY(!sync.isSignedIn());
        QVERIFY(!sync.error().isEmpty());

        // Valid callback exchanges code, saves token + email, and fetches directory.
        QCOMPARE(sync.startBrowserSignIn(hub.url()), QString());
        QVERIFY(sync.isSigningIn());
        const QUrlQuery loginQuery(openedUrl);
        const QString state = loginQuery.queryItemValue("state");
        const QString redirectUri = loginQuery.queryItemValue("redirect_uri", QUrl::FullyDecoded);
        QVERIFY(!state.isEmpty());
        QCOMPARE(redirectUri, QStringLiteral("http://127.0.0.1:%1/callback").arg(sync.authPort()));

        const QByteArray okResp = sendCallback(
            sync.authPort(), QByteArray("/callback?code=code-123&state=") + state.toUtf8());
        QVERIFY2(okResp.startsWith("HTTP/1.1 200"), okResp.constData());
        QVERIFY(okResp.contains("Signed in to Crew"));

        QTRY_VERIFY(sync.isSignedIn());
        QCOMPARE(sync.email(), hub.email);
        QCOMPARE(sync.token(), hub.expectedToken);
        QCOMPARE(hub.exchangeCount, 1);
        QCOMPARE(hub.lastExchangeBody.value("code").toString(), QString("code-123"));
        QVERIFY(!hub.lastExchangeBody.value("label").toString().isEmpty());
        QTRY_VERIFY(sync.hasDirectory());
        QCOMPARE(sync.computers().size(), 1);

        // Logout hits /v1/auth/logout.
        sync.signOut();
        QTRY_COMPARE(hub.logoutCount, 1);
    }

    void syncResolvesSshAliasesAndTailscaleAndMigrates() {
        // Pure parser tests for ssh -G output.
        QCOMPARE(SyncClient::parseSshConfigOutput("user dev\nhostname hetzner.tail.ts.net\nport 22\n"),
                 QString("dev@hetzner.tail.ts.net"));
        QCOMPARE(SyncClient::parseSshConfigOutput("user admin\nhostname box.example.com\nport 2222\n"),
                 QString("admin@box.example.com:2222"));
        QCOMPARE(SyncClient::parseSshConfigOutput("user mike\nhostname 10.0.2.2\nport 22\n"), QString());
        QCOMPARE(SyncClient::parseSshConfigOutput("user mike\nhostname 127.0.0.1\nport 22\n"), QString());
        QCOMPARE(SyncClient::parseSshConfigOutput("user mike\nhostname ::1\nport 22\n"), QString());
        QCOMPARE(SyncClient::parseSshConfigOutput("user mike\nhostname localhost\nport 22\n"), QString());

        // Pure parser test for tailscale status --json.
        const QByteArray tsJson = R"({"Self":{"DNSName":"mini-pc.tail8ec48c.ts.net."}})";
        QCOMPARE(SyncClient::parseTailscaleStatus(tsJson, "mike"), QString("mike@mini-pc.tail8ec48c.ts.net"));
        QCOMPARE(SyncClient::parseTailscaleStatus(R"({"Self":{}})", "mike"), QString());

        // End-to-end migration & self-add with fake ssh (-G + crewd) and fake tailscale.
        QTemporaryDir tools;
        const QString fakeTs = tools.path() + "/tailscale";
        QVERIFY(write(fakeTs, "#!/bin/sh\necho '{\"Self\":{\"DNSName\":\"my-host.tail.ts.net.\"}}'\n"));
        QFile::setPermissions(fakeTs, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);
        qputenv("CREW_TAILSCALE", fakeTs.toLocal8Bit());

        const QString fakeSshPath = tools.path() + "/ssh";
        QVERIFY(write(fakeSshPath,
                      "#!/bin/sh\n"
                      "if [ \"$1\" = \"-G\" ]; then\n"
                      "  for last; do :; done\n"
                      "  if [ \"$last\" = \"hetzner\" ]; then\n"
                      "    printf 'user dev\\nhostname hetzner.tail.ts.net\\nport 2222\\n'\n"
                      "  elif [ \"$last\" = \"utm\" ]; then\n"
                      "    printf 'user mike\\nhostname 10.0.2.2\\nport 22\\n'\n"
                      "  fi\n"
                      "  exit 0\n"
                      "fi\n"
                      "exec '" CREWD_PROGRAM "' --stdio --socket '" + tools.path().toUtf8()
                          + "/hetzner.sock' --state '" + tools.path().toUtf8() + "/hetzner'\n"));
        QFile::setPermissions(fakeSshPath, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);
        qputenv("CREW_SSH", fakeSshPath.toLocal8Bit());

        const QString suggested = SyncClient::suggestSelfAddress();
        QVERIFY2(suggested.endsWith("@my-host.tail.ts.net"), qPrintable(suggested));

        FakeHub hub;
        hub.version = 0;
        hub.computers = QJsonArray{};

        Rig rig;
        QVERIFY(QDir(rig.dir.path()).mkpath("window"));
        QVERIFY(write(rig.dir.path() + "/window/window.json", R"({"hosts": ["hetzner", "utm"]})"));
        rig.startWindow();
        QTRY_VERIFY(rig.local()->connected());
        auto *hetznerHost = qobject_cast<Host *>(rig.backend->host("hetzner"));
        QVERIFY(hetznerHost);
        QTRY_VERIFY_WITH_TIMEOUT(hetznerHost->connected(), 10000);
        const QString remoteCrewdId = hetznerHost->crewdId();
        QVERIFY(!remoteCrewdId.isEmpty());

        QCOMPARE(rig.backend->sync()->configureToken(hub.url(), hub.expectedToken), QString());
        QTRY_VERIFY(rig.backend->sync()->hasDirectory());
        QVERIFY(rig.backend->canMigrate());
        QVERIFY(rig.backend->needsSelfAdd());

        QCOMPARE(rig.backend->migrateLocalHosts(), QString());
        QTRY_COMPARE(rig.backend->sync()->version(), 1);
        QVERIFY(!rig.backend->canMigrate());
        QVERIFY(!rig.backend->needsSelfAdd());
        // Should have uploaded self + hetzner, skipping utm (10.0.2.2).
        QCOMPARE(hub.computers.size(), 2);
        QCOMPARE(hub.computers.at(0).toObject().value("id").toString(),
                 QString::fromStdString(rig.crewd().id()));
        QVERIFY(hub.computers.at(0).toObject().value("address").toString().endsWith("@my-host.tail.ts.net"));
        QCOMPARE(hub.computers.at(1).toObject().value("id").toString(), remoteCrewdId);
        QCOMPARE(hub.computers.at(1).toObject().value("name").toString(), QString("hetzner"));
        QCOMPARE(hub.computers.at(1).toObject().value("address").toString(), QString("dev@hetzner.tail.ts.net:2222"));

        // Removing self from hub sets needsSelfAdd = true; addThisComputer adds it back.
        hub.version = 2;
        hub.computers = QJsonArray{hub.computers.at(1)};
        rig.backend->sync()->syncNow();
        QTRY_COMPARE(rig.backend->sync()->version(), 2);
        QVERIFY(rig.backend->needsSelfAdd());
        QCOMPARE(rig.backend->addThisComputer("My Mac", "mike@mac.tail.ts.net"), QString());
        QTRY_COMPARE(rig.backend->sync()->version(), 3);
        QVERIFY(!rig.backend->needsSelfAdd());
        QCOMPARE(rig.local()->name(), QString("My Mac"));

        rig.backend.reset();
        stopCrewd(tools.path() + "/hetzner.sock");
        qunsetenv("CREW_SSH");
        qunsetenv("CREW_TAILSCALE");
    }

    void tailscaleStatusParsing() {
        // Running with MagicDNS: online computers only, sorted, short MagicDNS
        // names for peers on the same tailnet, FQDN for shared nodes.
        const QByteArray running = R"({
            "BackendState": "Running",
            "MagicDNSSuffix": "tail123.ts.net",
            "CurrentTailnet": { "MagicDNSSuffix": "tail123.ts.net", "MagicDNSEnabled": true },
            "Self": { "HostName": "this-box", "DNSName": "this-box.tail123.ts.net.", "OS": "linux", "Online": true },
            "Peer": {
                "a": { "HostName": "zeta", "DNSName": "zeta.tail123.ts.net.", "OS": "linux", "Online": true,
                       "TailscaleIPs": ["100.64.0.2", "fd7a::2"] },
                "b": { "HostName": "alpha", "DNSName": "alpha.tail123.ts.net.", "OS": "macOS", "Online": true,
                       "TailscaleIPs": ["100.64.0.3"] },
                "c": { "HostName": "sleeping", "DNSName": "sleeping.tail123.ts.net.", "OS": "linux", "Online": false,
                       "TailscaleIPs": ["100.64.0.4"] },
                "d": { "HostName": "localhost", "DNSName": "my-iphone.tail123.ts.net.", "OS": "iOS", "Online": true,
                       "TailscaleIPs": ["100.64.0.5"] },
                "e": { "HostName": "apple-tv", "DNSName": "apple-tv.tail123.ts.net.", "OS": "tvOS", "Online": true,
                       "TailscaleIPs": ["100.64.0.6"] },
                "f": { "HostName": "pixel", "DNSName": "pixel.tail123.ts.net.", "OS": "android", "Online": true,
                       "TailscaleIPs": ["100.64.0.7"] },
                "g": { "HostName": "shared", "DNSName": "shared.other999.ts.net.", "OS": "linux", "Online": true,
                       "TailscaleIPs": ["100.64.0.8"] }
            }
        })";
        const QVariantList peers = parseTailscaleStatus(running);
        QCOMPARE(peers.size(), 3);
        QCOMPARE(peers[0].toMap().value("name").toString(), QString("alpha"));
        QCOMPARE(peers[0].toMap().value("destination").toString(), QString("alpha"));
        QCOMPARE(peers[0].toMap().value("os").toString(), QString("macOS"));
        QCOMPARE(peers[1].toMap().value("name").toString(), QString("shared.other999.ts.net"));
        QCOMPARE(peers[1].toMap().value("destination").toString(), QString("shared.other999.ts.net"));
        QCOMPARE(peers[2].toMap().value("name").toString(), QString("zeta"));
        QCOMPARE(peers[2].toMap().value("destination").toString(), QString("zeta"));
        QCOMPARE(peers[2].toMap().value("ip").toString(), QString("100.64.0.2"));

        // Without MagicDNS, destinations fall back to the Tailscale IPv4.
        const QByteArray noMagic = R"({
            "BackendState": "Running",
            "CurrentTailnet": { "MagicDNSSuffix": "tail123.ts.net", "MagicDNSEnabled": false },
            "Peer": {
                "a": { "HostName": "devbox", "DNSName": "devbox.tail123.ts.net.", "OS": "linux", "Online": true,
                       "TailscaleIPs": ["fd7a::9", "100.64.0.9"] }
            }
        })";
        const QVariantList ipPeers = parseTailscaleStatus(noMagic);
        QCOMPARE(ipPeers.size(), 1);
        QCOMPARE(ipPeers[0].toMap().value("name").toString(), QString("devbox"));
        QCOMPARE(ipPeers[0].toMap().value("destination").toString(), QString("100.64.0.9"));

        // Stopped or invalid status yields nothing.
        QVERIFY(parseTailscaleStatus(R"({"BackendState": "Stopped", "Peer": {"a": {"HostName": "x", "Online": true, "TailscaleIPs": ["100.64.0.1"]}}})").isEmpty());
        QVERIFY(parseTailscaleStatus("not json").isEmpty());
    }

    void tailscaleDropdownInAddComputer() {
        QTemporaryDir dir;
        const QString fakeTs = dir.path() + "/tailscale";
        QVERIFY(write(fakeTs, R"(#!/bin/sh
cat <<'JSON'
{
  "BackendState": "Running",
  "MagicDNSSuffix": "tail123.ts.net",
  "CurrentTailnet": { "MagicDNSSuffix": "tail123.ts.net", "MagicDNSEnabled": true },
  "Peer": {
    "p1": { "HostName": "devbox", "DNSName": "devbox.tail123.ts.net.", "OS": "linux", "Online": true, "TailscaleIPs": ["100.64.0.10"] },
    "p2": { "HostName": "macbook", "DNSName": "macbook.tail123.ts.net.", "OS": "macOS", "Online": true, "TailscaleIPs": ["100.64.0.11"] },
    "p3": { "HostName": "offline-box", "DNSName": "offline-box.tail123.ts.net.", "OS": "linux", "Online": false, "TailscaleIPs": ["100.64.0.12"] }
  }
}
JSON
)"));
        QFile::setPermissions(fakeTs, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);

        const QString fakeSshCmd = dir.path() + "/ssh";
        QVERIFY(write(fakeSshCmd, "#!/bin/sh\nexit 255\n"));
        QFile::setPermissions(fakeSshCmd, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);

        const bool hadTailscale = qEnvironmentVariableIsSet("CREW_TAILSCALE");
        const QByteArray savedTailscale = qgetenv("CREW_TAILSCALE");
        const bool hadSsh = qEnvironmentVariableIsSet("CREW_SSH");
        const QByteArray savedSsh = qgetenv("CREW_SSH");
        qputenv("CREW_TAILSCALE", fakeTs.toLocal8Bit());
        qputenv("CREW_SSH", fakeSshCmd.toLocal8Bit());
        auto restoreEnv = qScopeGuard([&] {
            if (hadTailscale) qputenv("CREW_TAILSCALE", savedTailscale);
            else qunsetenv("CREW_TAILSCALE");
            if (hadSsh) qputenv("CREW_SSH", savedSsh);
            else qunsetenv("CREW_SSH");
        });

        Translator translator(dir.path() + "/language");
        QCoreApplication::installTranslator(&translator);
        auto removeTranslator = qScopeGuard([&] { QCoreApplication::removeTranslator(&translator); });
        Theme theme(dir.path());
        Rig rig({{"claude", {"/bin/sh", "-c", "cat"}}});
        Backend &backend = *rig.backend;
        QTRY_VERIFY(rig.local()->connected());
        BackendAgents voiceAgents(&backend);
        Voice::Options voiceOptions;
        voiceOptions.keyFile = dir.path() + "/gemini.env";
        voiceOptions.audio = false;
        Voice voice(&voiceAgents, voiceOptions);

        QQmlApplicationEngine engine;
        QStringList warnings;
        connect(&engine, &QQmlEngine::warnings, this, [&](const QList<QQmlError> &errors) {
            for (const auto &error : errors)
                warnings << error.toString();
        });
        Updater::Options updaterOpts;
        updaterOpts.config = backend.config();
        updaterOpts.autoSchedule = false;
        auto *updater = new Updater(updaterOpts, &voice);
        engine.rootContext()->setContextProperty("translator", &translator);
        engine.rootContext()->setContextProperty("theme", &theme);
        engine.rootContext()->setContextProperty("backend", &backend);
        engine.rootContext()->setContextProperty("sync", backend.sync());
        engine.rootContext()->setContextProperty("voice", &voice);
        engine.rootContext()->setContextProperty("updater", updater);
        engine.load(QUrl("qrc:/Main.qml"));
        QVERIFY(!engine.rootObjects().isEmpty());
        auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().first());
        QVERIFY(window);
        QVERIFY(QTest::qWaitForWindowExposed(window));
        window->requestActivate();
        QVERIFY(QTest::qWaitForWindowActive(window));

        // Open New agent dialog: Tailscale hosts load asynchronously.
        QTest::keyClick(window, Qt::Key_N, Qt::ControlModifier | Qt::ShiftModifier);
        auto *dialog = item(window->contentItem(), "newSession");
        QTRY_VERIFY(dialog->isVisible());
        QTRY_COMPARE(backend.tailscaleHosts().size(), 2);

        // Clicking "Add a computer…" opens the Tailscale dropdown menu instead
        // of the manual text box.
        QObject *menu = window->findChild<QObject *>("tailscaleMenu");
        QVERIFY(menu);
        QMetaObject::invokeMethod(item(window->contentItem(), "addHostButton"), "clicked");
        auto *hostField = item(window->contentItem(), "hostField");
        auto *addHost = item(window->contentItem(), "addHostConfirm");
        QTRY_VERIFY(menu->property("opened").toBool());
        QVERIFY(!hostField->isVisible());
        QCOMPARE(menu->property("count").toInt(), 3);

        auto triggerMenuItem = [&](const QString &name) {
            QQuickItem *choice = nullptr;
            for (int i = 0; i < menu->property("count").toInt() && !choice; ++i) {
                QQuickItem *at = nullptr;
                QMetaObject::invokeMethod(menu, "itemAt", Q_RETURN_ARG(QQuickItem *, at), Q_ARG(int, i));
                if (at && at->objectName() == name)
                    choice = at;
            }
            QVERIFY2(choice, qPrintable("missing menu item: " + name));
            QMetaObject::invokeMethod(menu, "dismiss");
            QMetaObject::invokeMethod(choice, "triggered");
            QTRY_VERIFY(!menu->property("visible").toBool());
        };

        // Picking "devbox" adds and selects it right away.
        triggerMenuItem("tailscaleHost:devbox");
        QVERIFY(backend.host("devbox") != nullptr);
        QCOMPARE(dialog->property("host").toString(), QString("devbox"));
        // Once added, devbox drops off the available Tailscale list.
        QCOMPARE(backend.tailscaleHosts().size(), 1);
        QCOMPARE(menu->property("count").toInt(), 2);

        // Opening "Add a computer…" again still offers the remaining Tailscale
        // host; choosing "Enter manually…" switches to the ssh text input.
        QMetaObject::invokeMethod(item(window->contentItem(), "addHostButton"), "clicked");
        QTRY_VERIFY(menu->property("opened").toBool());
        triggerMenuItem("tailscaleManualEntry");
        QTRY_VERIFY(hostField->isVisible() && hostField->hasActiveFocus());
        QVERIFY(!addHost->isEnabled());
        hostField->setProperty("text", "user@custom-host");
        QVERIFY(addHost->isEnabled());
        QMetaObject::invokeMethod(item(window->contentItem(), "addHostCancel"), "clicked");
        QTRY_VERIFY(!hostField->isVisible());

        // Removing devbox makes it available in the Tailscale list again.
        backend.removeHost("devbox");
        QCOMPARE(backend.tailscaleHosts().size(), 2);

        QVERIFY2(warnings.isEmpty(), qPrintable(warnings.join('\n')));
    }

    void flatConfigFilesLiveReloadSyncAndRelayToAgents() {
        // Embedded agent skill matches share/agent-skills/crew/SKILL.md verbatim.
        QFile skillFile(CREW_SOURCE_DIR "/share/agent-skills/crew/SKILL.md");
        QVERIFY(skillFile.open(QIODevice::ReadOnly));
        QCOMPARE(QString::fromUtf8(skillFile.readAll()), QString::fromUtf8(crewd::config::agentSkillMarkdown()));

        // installAgentSkill installs cleanly into <home>/.agents/skills/crew/SKILL.md.
        QTemporaryDir fakeHome;
        crewd::config::installAgentSkill(local8(fakeHome.path()));
        QFile installedSkill(fakeHome.path() + "/.agents/skills/crew/SKILL.md");
        QVERIFY(installedSkill.exists() && installedSkill.open(QIODevice::ReadOnly));
        QCOMPARE(QString::fromUtf8(installedSkill.readAll()), QString::fromUtf8(crewd::config::agentSkillMarkdown()));

        // Legacy migration from window.json + voice.json into flat config.json.
        QTemporaryDir legacyDir;
        QVERIFY(write(legacyDir.path() + "/window.json", R"({"fontSize": 18})"));
        QVERIFY(write(legacyDir.path() + "/voice.json", R"({"voice": "Leda", "language": "da-DK", "bargeIn": true})"));
        ConfigStore migrated(legacyDir.path());
        QCOMPARE(migrated.fontSize(), 18);
        QCOMPARE(migrated.voiceName(), QString("Leda"));
        QCOMPARE(migrated.voiceLanguage(), QString("da-DK"));
        QCOMPARE(migrated.bargeIn(), true);
        QVERIFY(QFileInfo::exists(migrated.desktopFile()));
        QVERIFY(QFileInfo::exists(migrated.iosFile()));

        // Full end-to-end: Backend + ConfigStore + Voice + FakeHub + crewd --config relay + Supervisor tool.
        FakeHub hub;
        hub.configVersion = 1;
        hub.config = QJsonObject{
            {"desktop", QJsonObject{{"display", QJsonObject{{"fontSize", 15}}},
                                    {"voice", QJsonObject{{"voice", "Kore"}, {"language", "en-US"}, {"bargeIn", true}}}}},
            {"ios", QJsonObject{{"display", QJsonObject{{"fontSize", 16}}},
                                {"voice", QJsonObject{{"voice", "Leda"}, {"language", ""}}}}},
        };
        Rig rig({{"claude", {"/bin/sh", "-c", "printf 'dir=%s cli=%s\\n' \"$CREW_CONFIG_DIR\" \"$CREW_CONFIG\"; sleep 30"}}});
        QTRY_VERIFY(rig.local()->connected());

        // Spawned agents receive CREW_CONFIG_DIR in their environment.
        QTemporaryDir work;
        QCOMPARE(create(*rig.backend, "local", "claude", work.path(), "envcheck"), QString());
        QTRY_COMPARE(rig.backend->sessions().size(), 1);
        Session *sess = rig.backend->session(0);
        sess->attach(10, 80);
        QTRY_VERIFY(screen(sess).contains("dir="));

        // Voice wired to Backend's ConfigStore live-reloads from Hub sync.
        BackendAgents voiceAgents(rig.backend.get());
        Voice::Options voiceOpts;
        voiceOpts.audio = false;
        voiceOpts.config = rig.backend->config();
        Voice voice(&voiceAgents, voiceOpts);

        QCOMPARE(rig.backend->sync()->configureToken(hub.url(), hub.expectedToken), QString());
        QTRY_COMPARE(rig.backend->fontSize(), 15);
        QTRY_COMPARE(voice.voiceName(), QString("Kore"));
        QCOMPARE(voice.language(), QString("en-US"));
        QCOMPARE(voice.bargeIn(), true);
        QCOMPARE(rig.backend->config()->ios().value("display").toObject().value("fontSize").toInt(), 16);

        // Editing flat ios.json on disk pushes to Hub automatically.
        QVERIFY(write(rig.backend->config()->iosFile(),
                      R"({"display":{"fontSize":19},"voice":{"voice":"Fenrir","language":"da-DK"}})"));
        QTRY_COMPARE_WITH_TIMEOUT(hub.config.value("ios").toObject().value("display").toObject().value("fontSize").toInt(),
                                  19, 3000);
        QCOMPARE(hub.config.value("ios").toObject().value("voice").toObject().value("voice").toString(),
                 QString("Fenrir"));

        // Editing flat config.json on disk live-reloads Backend + Voice and pushes to Hub.
        QVERIFY(write(rig.backend->config()->desktopFile(),
                      R"({"display":{"fontSize":20},"voice":{"voice":"Aoede","language":"","bargeIn":false}})"));
        QTRY_COMPARE_WITH_TIMEOUT(rig.backend->fontSize(), 20, 3000);
        QTRY_COMPARE(voice.voiceName(), QString("Aoede"));
        QCOMPARE(voice.bargeIn(), false);
        QTRY_COMPARE_WITH_TIMEOUT(hub.config.value("desktop").toObject().value("display").toObject().value("fontSize").toInt(),
                                  20, 3000);

        // Running `crewd --config set ios display.fontSize 17` relays through crewd -> connected Host -> ConfigStore -> Hub!
        QProcess cli;
        cli.start(CREWD_PROGRAM, QStringList{"--config", "--socket", rig.socket(), "--state", rig.dir.path() + "/crewd",
                                             "set", "ios", "display.fontSize", "17"});
        QVERIFY(cli.waitForStarted(5000));
        QTRY_VERIFY_WITH_TIMEOUT(cli.state() == QProcess::NotRunning, 5000);
        QCOMPARE(cli.exitCode(), 0);
        const QJsonObject cliOut = QJsonDocument::fromJson(cli.readAllStandardOutput()).object();
        QCOMPARE(cliOut.value("display").toObject().value("fontSize").toInt(), 17);
        QCOMPARE(rig.backend->config()->ios().value("display").toObject().value("fontSize").toInt(), 17);
        QTRY_COMPARE_WITH_TIMEOUT(hub.config.value("ios").toObject().value("display").toObject().value("fontSize").toInt(),
                                  17, 3000);

        // Supervisor `config` tool reads and updates desktop + iOS config too.
        VoiceTools tools(&voiceAgents);
        QJsonObject toolResp;
        QString toolAction;
        tools.call("config", {{"action", "set"}, {"target", "ios"}, {"key", "voice.voice"}, {"value", "Orus"}},
                   [&](const QJsonObject &r, const QString &a) {
                       toolResp = r;
                       toolAction = a;
                   });
        QVERIFY(toolResp.value("ok").toBool());
        QCOMPARE(toolAction, QString("updated ios voice.voice"));
        QCOMPARE(rig.backend->config()->ios().value("voice").toObject().value("voice").toString(), QString("Orus"));
        QTRY_COMPARE_WITH_TIMEOUT(hub.config.value("ios").toObject().value("voice").toObject().value("voice").toString(),
                                  QString("Orus"), 3000);
    }

    void terminalScrollsSmoothlyAndHandlesWaylandDeltas() {
        Rig rig({{"claude", {"/bin/sh", "-c",
                             "i=1; while [ $i -le 80 ]; do printf 'scroll-line-%02d\\n' $i; i=$((i+1)); done; sleep 30"}}});
        QTemporaryDir work;
        QTRY_VERIFY(rig.local()->connected());
        QCOMPARE(create(*rig.backend, "local", "claude", work.path(), "scroller"), QString());
        QTRY_COMPARE(rig.backend->sessions().size(), 1);
        Session *session = rig.backend->session(0);

        TerminalView view;
        view.setSize(QSizeF(600, 200));
        view.setSession(session);
        QTRY_VERIFY(screen(session).contains("scroll-line-80"));
        QTRY_VERIFY(view.scrollbackLines() >= 50);
        QCOMPARE(view.scrollOffset(), 0);
        QCOMPARE(view.scrollPosition(), 1.0);
        QVERIFY(view.visibleFraction() > 0.0 && view.visibleFraction() < 0.5);

        auto sendWheel = [&](QPoint pixelDelta, QPoint angleDelta, Qt::ScrollPhase phase = Qt::ScrollUpdate) {
            QWheelEvent ev(QPointF(50, 50), QPointF(50, 50), pixelDelta, angleDelta, Qt::NoButton, Qt::NoModifier,
                           phase, false);
            QCoreApplication::sendEvent(&view, &ev);
        };

        // Small Wayland touchpad pixel delta (sub-line) is preserved and scaled
        // by the platform touchpad multiplier (2.5x on Linux/Wayland, 1.0x on macOS).
        const qreal tpMult = TerminalView::touchpadScrollMultiplier();
        sendWheel(QPoint(0, 6), QPoint(0, 48), Qt::ScrollBegin);
        QVERIFY2(qAbs(view.scrollPixels() - 6.0 * tpMult) < 0.1, qPrintable(QString::number(view.scrollPixels())));
        QVERIFY(view.scrollPosition() < 1.0);

        // Paint cleanly at a fractional sub-pixel scroll offset.
        QImage canvas(600, 200, QImage::Format_ARGB32_Premultiplied);
        QPainter painter(&canvas);
        view.paint(&painter);
        painter.end();

        // High-resolution wheel sub-detent angleDelta (15 < 40) scrolls immediately without being dropped.
        const qreal beforeHiRes = view.scrollPixels();
        sendWheel(QPoint(0, 0), QPoint(0, 15));
        QVERIFY(view.scrollPixels() > beforeHiRes + 1.0);

        // Scroll speed multiplier scales wheel motion and persists via ConfigStore.
        rig.backend->setScrollSpeed(2.0);
        QCOMPARE(rig.backend->config()->scrollSpeed(), 2.0);
        view.setScrollSpeed(rig.backend->scrollSpeed());
        const qreal beforeFast = view.scrollPixels();
        sendWheel(QPoint(0, 10), QPoint(0, 0));
        QVERIFY2(qAbs((view.scrollPixels() - beforeFast) - 20.0 * tpMult) < 0.1,
                 qPrintable(QString::number(view.scrollPixels() - beforeFast)));

        // Fast touchpad gesture triggers velocity acceleration and (on Linux/Wayland)
        // kinetic inertia glide when fingers lift (Qt::ScrollEnd with zero delta).
        view.setScrollSpeed(1.0);
        view.scrollToBottom();
        sendWheel(QPoint(0, 0), QPoint(0, 0), Qt::ScrollBegin);
        // Keep the gesture above the acceleration threshold even if the runner
        // takes the full 100 ms sampling interval to deliver the second event.
        constexpr int fastDelta = 44;
        sendWheel(QPoint(0, fastDelta), QPoint(0, 0), Qt::ScrollUpdate);
        const qreal firstStep = view.scrollPixels();
        QVERIFY(qAbs(firstStep - fastDelta * tpMult) < 0.1);
        QTest::qWait(10);
        sendWheel(QPoint(0, fastDelta), QPoint(0, 0), Qt::ScrollUpdate);
        const qreal secondStep = view.scrollPixels() - firstStep;
        QVERIFY2(secondStep > fastDelta * tpMult * 1.05,
                 qPrintable(QString("expected accelerated delta > %1, got %2")
                                .arg(fastDelta * tpMult * 1.05)
                                .arg(secondStep)));
        const qreal atLift = view.scrollPixels();
        sendWheel(QPoint(0, 0), QPoint(0, 0), Qt::ScrollEnd);
#ifndef Q_OS_MACOS
        // Kinetic inertia glides further after finger lift, and cancels cleanly on ScrollBegin.
        QTRY_VERIFY_WITH_TIMEOUT(view.scrollPixels() > atLift + 20.0, 500);
        const qreal midGlide = view.scrollPixels();
        sendWheel(QPoint(0, 0), QPoint(0, 0), Qt::ScrollBegin);
        QTest::qWait(30);
        QVERIFY2(qAbs(view.scrollPixels() - midGlide) < 0.1,
                 qPrintable(QString("expected glide to stop at %1, got %2").arg(midGlide).arg(view.scrollPixels())));
#else
        Q_UNUSED(atLift);
#endif

        // Discrete notched mouse wheel click smoothly eases to +6 lines (3 lines * 2.0x speed).
        view.setScrollSpeed(2.0);
        view.scrollToBottom();
        sendWheel(QPoint(0, 0), QPoint(0, 120));
        QVERIFY(view.scrollPixels() > 0.0); // immediate frame-1 movement
        QTRY_COMPARE_WITH_TIMEOUT(view.scrollOffset(), 6, 1000);

        // Scrollbar position jumps straight to top and back to bottom.
        view.setScrollPosition(0.0);
        QCOMPARE(view.scrollOffset(), view.scrollbackLines());
        view.scrollToBottom();
        QCOMPARE(view.scrollOffset(), 0);
        QCOMPARE(view.scrollPosition(), 1.0);

        // Scene Graph GPU row-cached renderer handles live scrolling inside a real QQuickWindow.
        QQuickWindow win;
        win.resize(600, 200);
        view.setParentItem(win.contentItem());
        view.setSize(QSizeF(600, 200));
        win.show();
        QVERIFY(QTest::qWaitForWindowExposed(&win));
        view.scrollByPixels(12.5);
        QTest::qWait(30);
        view.scrollByPixels(25.0);
        QTest::qWait(30);
        view.setParentItem(nullptr);
    }

    void horizontalTabMode() {
        QTemporaryDir dir;
        Translator translator(dir.path() + "/language");
        QCoreApplication::installTranslator(&translator);
        auto removeTranslator = qScopeGuard([&] { QCoreApplication::removeTranslator(&translator); });
        Theme theme(dir.path());
        Rig rig({{"claude", {"/bin/sh", "-c", "cat"}}, {"codex", {"/bin/sh", "-c", "cat"}}});
        Backend &backend = *rig.backend;
        QTRY_VERIFY(rig.local()->connected());

        // Default config uses vertical sidebar; display.tabs validates properly.
        QCOMPARE(backend.tabLayout(), QString("vertical"));
        QCOMPARE(backend.config()->tabs(), QString("vertical"));
        const QJsonObject bad = backend.config()->handleRequest("set", "desktop", "display.tabs", "diagonal");
        QVERIFY(!bad.value("ok").toBool());
        const QJsonObject badIos = backend.config()->handleRequest("set", "ios", "display.tabs", "horizontal");
        QVERIFY(!badIos.value("ok").toBool());

        // Start two agents so tabs are populated.
        backend.create("local", "claude", dir.path(), "alpha");
        QTRY_COMPARE(backend.sessions().size(), 1);
        backend.create("local", "codex", dir.path(), "beta");
        QTRY_COMPARE(backend.sessions().size(), 2);

        BackendAgents voiceAgents(&backend);
        Voice::Options voiceOptions;
        voiceOptions.keyFile = dir.path() + "/gemini.env";
        voiceOptions.audio = false;
        Voice voice(&voiceAgents, voiceOptions);

        QQmlApplicationEngine engine;
        QStringList warnings;
        connect(&engine, &QQmlEngine::warnings, this, [&](const QList<QQmlError> &errors) {
            for (const auto &error : errors)
                warnings << error.toString();
        });
        Updater::Options updaterOpts;
        updaterOpts.config = backend.config();
        updaterOpts.autoSchedule = false;
        auto *updater = new Updater(updaterOpts, &voice);
        engine.rootContext()->setContextProperty("translator", &translator);
        engine.rootContext()->setContextProperty("theme", &theme);
        engine.rootContext()->setContextProperty("backend", &backend);
        engine.rootContext()->setContextProperty("sync", backend.sync());
        engine.rootContext()->setContextProperty("voice", &voice);
        engine.rootContext()->setContextProperty("updater", updater);
        engine.load(QUrl("qrc:/Main.qml"));
        QVERIFY(!engine.rootObjects().isEmpty());
        auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().first());
        QVERIFY(window);
        QVERIFY(QTest::qWaitForWindowExposed(window));
        window->requestActivate();
        QVERIFY(QTest::qWaitForWindowActive(window));

        auto *tabBar = item(window->contentItem(), "tabBar");
        auto *sessionList = item(window->contentItem(), "sessionList");
        auto *sidebarToggle = item(window->contentItem(), "sidebarToggleButton");
        auto *topBarSupervisor = item(window->contentItem(), "supervisorButton");
        auto *topBarHelp = item(window->contentItem(), "helpButton");
        auto *tabBarSupervisor = item(window->contentItem(), "tabBarSupervisorButton");
        auto *tabBarHelp = item(window->contentItem(), "tabBarHelpButton");
        auto *transcript = item(window->contentItem(), "transcript");
        auto *helpOverlay = item(window->contentItem(), "help");
        QVERIFY(tabBar && sessionList && sidebarToggle && topBarSupervisor && topBarHelp
                && tabBarSupervisor && tabBarHelp && transcript && helpOverlay);

        // Vertical mode by default: sidebar shown, tab bar hidden; Supervisor and ? live in TopBar.
        QVERIFY(!tabBar->isVisible());
        QVERIFY(sessionList->isVisible());
        QVERIFY(sidebarToggle->isVisible());
        QVERIFY(topBarSupervisor->isVisible());
        QVERIFY(topBarHelp->isVisible());
        QVERIFY(!tabBarSupervisor->isVisible());
        QVERIFY(!tabBarHelp->isVisible());

        // Open Settings → General tab (default): Tabs setting sits above Terminal text size.
        QMetaObject::invokeMethod(window, "openSettings");
        auto *settings = item(window->contentItem(), "settings");
        QTRY_VERIFY(settings->isVisible());
        auto *generalTabBtn = item(window->contentItem(), "settingsTab:general");
        QVERIFY(generalTabBtn);
        QMetaObject::invokeMethod(settings, "selectTab", Q_ARG(QVariant, QString("general")));
        auto *tabsVertical = item(window->contentItem(), "tabsVertical");
        auto *tabsHorizontal = item(window->contentItem(), "tabsHorizontal");
        auto *fontSizeText = item(window->contentItem(), "fontSize");
        QVERIFY(tabsVertical && tabsHorizontal && fontSizeText);
        QTRY_VERIFY(tabsHorizontal->isVisible());
        QVERIFY(tabsHorizontal->mapToScene(QPointF(0, 0)).y() < fontSizeText->mapToScene(QPointF(0, 0)).y());
        QVERIFY(tabsVertical->property("checked").toBool());
        QVERIFY(!tabsHorizontal->property("checked").toBool());

        // Switch to horizontal bar: takes effect at once and persists to config.json.
        QMetaObject::invokeMethod(tabsHorizontal, "clicked");
        QCOMPARE(backend.tabLayout(), QString("horizontal"));
        QCOMPARE(backend.config()->tabs(), QString("horizontal"));
        QVERIFY(tabsHorizontal->property("checked").toBool());
        QVERIFY(!tabsVertical->property("checked").toBool());
        QTRY_VERIFY(tabBar->isVisible());
        QCOMPARE(window->property("topPadding").toDouble(), 0.0);
        QCOMPARE(tabBar->mapToScene(QPointF(0, 0)).y(), 0.0);
        QVERIFY(!sessionList->isVisible());
        QVERIFY(!sidebarToggle->isVisible());
        QVERIFY(!topBarSupervisor->isVisible());
        QVERIFY(!topBarHelp->isVisible());
        QVERIFY(tabBarSupervisor->isVisible());
        QVERIFY(tabBarHelp->isVisible());
        QVERIFY(tabBarSupervisor->mapToScene(QPointF(0, 0)).y() < tabBar->height());
        QVERIFY(tabBarHelp->mapToScene(QPointF(0, 0)).y() < tabBar->height());

        // Dismiss Settings and interact with horizontal tabs.
        QMetaObject::invokeMethod(window, "dismiss");
        QTRY_VERIFY(!settings->isVisible());

        // Supervisor and ? buttons in the top tab bar open their panels.
        QVERIFY(!transcript->isVisible());
        QMetaObject::invokeMethod(tabBarSupervisor, "clicked");
        QTRY_VERIFY(transcript->isVisible());
        QVERIFY(backend.supervisorOpen());
        QMetaObject::invokeMethod(tabBarSupervisor, "clicked");
        QTRY_VERIFY(!transcript->isVisible());
        QVERIFY(!backend.supervisorOpen());

        QVERIFY(!helpOverlay->isVisible());
        QMetaObject::invokeMethod(tabBarHelp, "clicked");
        QTRY_VERIFY(helpOverlay->isVisible());
        QMetaObject::invokeMethod(window, "dismiss");
        QTRY_VERIFY(!helpOverlay->isVisible());

        QTRY_VERIFY(item(window->contentItem(), "tab:0") != nullptr
                    && item(window->contentItem(), "tab:1") != nullptr);
        auto *tab0 = item(window->contentItem(), "tab:0");
        auto *tab1 = item(window->contentItem(), "tab:1");
        QTRY_VERIFY(tab0->isVisible() && tab1->isVisible());

        // Ctrl+9 jumps to the last tab when there are fewer than nine tabs.
        QTest::keyClick(window, Qt::Key_9, Qt::ControlModifier);
        QTRY_COMPARE(backend.current(), 1);

        // Dragging tab 1 smoothly to the left of tab 0 reorders them immediately
        // without snap-back, and dragging tab 0 back past tab 1 restores order.
        auto dragTab = [&](int from, int to) {
            auto *src = item(window->contentItem(), QString("tab:%1").arg(from));
            auto *dst = item(window->contentItem(), QString("tab:%1").arg(to));
            QVERIFY(src && dst);
            const QPoint start = src->mapToScene(QPointF(src->width() / 2, src->height() / 2)).toPoint();
            const QPoint end = dst->mapToScene(QPointF(dst->width() / 2, dst->height() / 2)).toPoint();
            QTest::mousePress(window, Qt::LeftButton, Qt::NoModifier, start);
            for (int step = 1; step <= 4; ++step) {
                const QPoint p = start + (end - start) * step / 4;
                QTest::mouseMove(window, p);
                QCoreApplication::processEvents();
            }
            QTest::mouseRelease(window, Qt::LeftButton, Qt::NoModifier, end);
            QCoreApplication::processEvents();
        };
        QCOMPARE(backend.session(0)->name(), QString("alpha"));
        QCOMPARE(backend.session(1)->name(), QString("beta"));
        dragTab(1, 0);
        QCOMPARE(backend.session(0)->name(), QString("beta"));
        QCOMPARE(backend.session(1)->name(), QString("alpha"));
        QCOMPARE(backend.current(), 0);
        dragTab(0, 1);
        QCOMPARE(backend.session(0)->name(), QString("alpha"));
        QCOMPARE(backend.session(1)->name(), QString("beta"));

        // F2 renames the active tab inline.
        backend.setCurrent(0);
        QCOMPARE(backend.current(), 0);
        QTest::keyClick(window, Qt::Key_F2);
        QTRY_VERIFY(item(window->contentItem(), "tabRenameField") != nullptr);
        auto *renameField = item(window->contentItem(), "tabRenameField");
        QTRY_VERIFY(renameField->isVisible() && renameField->hasActiveFocus());
        renameField->setProperty("text", "renamed-alpha");
        QTest::keyClick(window, Qt::Key_Return);
        QTRY_COMPARE(backend.session(0)->name(), QString("renamed-alpha"));

        // Switch back to vertical mode via Settings.
        QMetaObject::invokeMethod(window, "openSettings");
        QTRY_VERIFY(settings->isVisible());
        QMetaObject::invokeMethod(settings, "selectTab", Q_ARG(QVariant, QString("display")));
        QMetaObject::invokeMethod(tabsVertical, "clicked");
        QCOMPARE(backend.tabLayout(), QString("vertical"));
        QTRY_VERIFY(!tabBar->isVisible());
        QVERIFY(sessionList->isVisible());
        QVERIFY(sidebarToggle->isVisible());
        QVERIFY(topBarSupervisor->isVisible());
        QVERIFY(topBarHelp->isVisible());
        QVERIFY(!tabBarSupervisor->isVisible());
        QVERIFY(!tabBarHelp->isVisible());

        QVERIFY2(warnings.isEmpty(), qPrintable(warnings.join('\n')));
    }

    void horizontalTabOrderAcrossComputers() {
        // Two computers (local + far): horizontal mode allows dragging any tab
        // to any slot across computers, persists tabOrder in window.json, and
        // re-groups cleanly if switched back to vertical mode.
        QTemporaryDir far;
        EmbeddedCrewd remote(far.path(), far.path() + "/crewd.sock",
                             {{"claude", {"/bin/sh", "-c", "cat"}}});
        const QString sshScript = far.path() + "/ssh";
        QVERIFY(write(sshScript,
                      QString("#!/bin/sh\nexec '%1' --stdio --socket '%2'\n")
                          .arg(QStringLiteral(CREWD_PROGRAM), remote.socketPath())
                          .toUtf8()));
        QFile::setPermissions(sshScript, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);

        const bool hadSsh = qEnvironmentVariableIsSet("CREW_SSH");
        const QByteArray savedSsh = qgetenv("CREW_SSH");
        qputenv("CREW_SSH", sshScript.toLocal8Bit());
        auto restoreSsh = qScopeGuard([&] {
            if (hadSsh) qputenv("CREW_SSH", savedSsh);
            else qunsetenv("CREW_SSH");
        });

        Rig rig({{"claude", {"/bin/sh", "-c", "cat"}}});
        Backend &backend = *rig.backend;
        QTRY_VERIFY(rig.local()->connected());
        QCOMPARE(backend.addHost("far"), QString());
        Host *farHost = qobject_cast<Host *>(backend.host("far"));
        QVERIFY(farHost);
        QTRY_VERIFY(farHost->connected());

        backend.create("local", "claude", rig.dir.path(), "local-a");
        QTRY_COMPARE(rig.local()->sessionCount(), 1);
        backend.create("local", "claude", rig.dir.path(), "local-b");
        QTRY_COMPARE(rig.local()->sessionCount(), 2);
        backend.create("far", "claude", far.path(), "far-1");
        QTRY_COMPARE(farHost->sessionCount(), 1);
        backend.create("far", "claude", far.path(), "far-2");
        QTRY_COMPARE(farHost->sessionCount(), 2);
        QTRY_COMPARE(backend.sessions().size(), 4);

        auto names = [&] {
            QStringList out;
            for (int i = 0; i < backend.sessions().size(); ++i)
                out << backend.session(i)->name();
            return out;
        };

        // Initial order before any drag: local-a, local-b, far-1, far-2.
        QCOMPARE(names(), QStringList({"local-a", "local-b", "far-1", "far-2"}));

        // Vertical sidebar allows moving any agent across computers directly.
        backend.move(3, 0);
        QCOMPARE(names(), QStringList({"far-2", "local-a", "local-b", "far-1"}));
        backend.move(3, 2);
        QCOMPARE(names(), QStringList({"far-2", "local-a", "far-1", "local-b"}));

        // Switching between horizontal tabs and vertical sidebar preserves the exact interleaved order.
        backend.setTabLayout("horizontal");
        QCOMPARE(names(), QStringList({"far-2", "local-a", "far-1", "local-b"}));
        backend.setTabLayout("vertical");
        QCOMPARE(names(), QStringList({"far-2", "local-a", "far-1", "local-b"}));

        // Restart Backend: tabOrder reloads from window.json even as remote reconnects.
        const QString stateDir = rig.dir.path() + "/window";
        const QString localSock = rig.socket();
        rig.backend.reset();
        Backend reopened(stateDir, localSock);
        QCOMPARE(reopened.tabLayout(), QString("vertical"));
        QTRY_COMPARE(reopened.sessions().size(), 4);
        QStringList reopenedNames;
        for (int i = 0; i < reopened.sessions().size(); ++i)
            reopenedNames << reopened.session(i)->name();
        QCOMPARE(reopenedNames, QStringList({"far-2", "local-a", "far-1", "local-b"}));
    }

    void pasteScreenshotLocalAndRemote() {
        // 1. Local session: clipboard image (PNG) is saved to temp dir (0600) and
        //    its path is bracketed-pasted via TerminalView::paste() and Ctrl+V.
        Rig rig({{"claude", {"/bin/sh", "-c", "cat"}}});
        Backend &backend = *rig.backend;
        QTRY_VERIFY(rig.local()->connected());
        QCOMPARE(create(backend, "local", "claude", rig.dir.path(), "shot"), QString());
        QTRY_COMPARE(backend.sessions().size(), 1);
        Session *localSession = backend.session(0);
        localSession->attach(24, 120);
        QTRY_VERIFY(localSession->running());

        TerminalView view;
        // Leave room for long runner temp paths even with wide fallback fonts.
        view.setSize(QSizeF(2400, 400));
        view.setSession(localSession);

        QImage img(4, 4, QImage::Format_RGBA8888);
        img.fill(Qt::blue);
        auto *cb = QGuiApplication::clipboard();
        QVERIFY(cb);
        cb->setImage(img);
        view.paste();

        const QRegularExpression pathRe(QStringLiteral(R"((/\S+/crew-paste-[0-9a-f-]+\.png))"));
        QString localPath;
        QTRY_VERIFY_WITH_TIMEOUT(([&] {
            const QString s = screen(localSession);
            const auto m = pathRe.match(s);
            if (m.hasMatch()) {
                localPath = m.captured(1);
                return true;
            }
            return false;
        }()), 5000);
        QFileInfo localInfo(localPath);
        QVERIFY(localInfo.exists());
        QCOMPARE(localInfo.permissions() & (QFileDevice::ReadGroup | QFileDevice::ReadOther),
                 QFileDevice::Permissions());
        QFile savedLocal(localPath);
        QVERIFY(savedLocal.open(QIODevice::ReadOnly));
        QCOMPARE(savedLocal.read(8), QByteArray("\x89PNG\r\n\x1a\n", 8));
        savedLocal.close();
        QFile::remove(localPath);

        // Start the next paste on a fresh row so the path cannot split the text.
        localSession->writeRaw("\r");
        // Text + image together on clipboard (e.g. copied spreadsheet cells): text wins.
        auto *both = new QMimeData();
        both->setText("plain-cell-text");
        both->setImageData(img);
        cb->setMimeData(both);
        view.paste();
        QTRY_VERIFY(screen(localSession).contains("plain-cell-text"));

#ifndef Q_OS_MACOS
        // Ctrl+V (also sent by Omarchy Super+V) pastes plain text instead of sending raw ^V.
        localSession->writeRaw("\r");
        cb->setText("ctrl-v-pasted-text");
        QKeyEvent ctrlV(QEvent::KeyPress, Qt::Key_V, Qt::ControlModifier);
        QCoreApplication::sendEvent(&view, &ctrlV);
        QVERIFY(ctrlV.isAccepted());
        QTRY_VERIFY(screen(localSession).contains("ctrl-v-pasted-text"));

        // Ctrl+V also pastes clipboard images when there is no plain text.
        localSession->writeRaw("\r");
        cb->setImage(img);
        QKeyEvent ctrlVImg(QEvent::KeyPress, Qt::Key_V, Qt::ControlModifier);
        QCoreApplication::sendEvent(&view, &ctrlVImg);
        QVERIFY(ctrlVImg.isAccepted());
        QString ctrlVImgPath;
        QTRY_VERIFY_WITH_TIMEOUT(([&] {
            const QString s = screen(localSession);
            auto it = pathRe.globalMatch(s);
            while (it.hasNext()) {
                const QString candidate = it.next().captured(1);
                if (candidate != localPath) {
                    ctrlVImgPath = candidate;
                    return true;
                }
            }
            return false;
        }()), 5000);
        QVERIFY(QFileInfo::exists(ctrlVImgPath));
        QFile::remove(ctrlVImgPath);
#endif

        // 2. Remote session with new crewd (supports pasteImage over CBOR):
        //    crewd writes the PNG on the remote computer and pastes its path.
        QTemporaryDir far;
        EmbeddedCrewd remote(far.path(), far.path() + "/crewd.sock",
                             {{"claude", {"/bin/sh", "-c", "cat"}}});
        const QString sshScript = far.path() + "/ssh";
        QVERIFY(write(sshScript,
                      QString("#!/bin/sh\nexec '%1' --stdio --socket '%2'\n")
                          .arg(QStringLiteral(CREWD_PROGRAM), remote.socketPath())
                          .toUtf8()));
        QFile::setPermissions(sshScript, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);

        const bool hadSsh = qEnvironmentVariableIsSet("CREW_SSH");
        const QByteArray savedSsh = qgetenv("CREW_SSH");
        qputenv("CREW_SSH", sshScript.toLocal8Bit());
        auto restoreSsh = qScopeGuard([&] {
            if (hadSsh) qputenv("CREW_SSH", savedSsh);
            else qunsetenv("CREW_SSH");
        });

        QCOMPARE(backend.addHost("far"), QString());
        Host *farHost = qobject_cast<Host *>(backend.host("far"));
        QVERIFY(farHost);
        QTRY_VERIFY(farHost->connected());
        QVERIFY(farHost->supportsPasteImage());
        QVERIFY(farHost->supportsUploadMedia());

        QCOMPARE(create(backend, "far", "claude", far.path(), "remote-shot"), QString());
        QTRY_COMPARE(farHost->sessionCount(), 1);
        Session *remoteSession = farHost->sessions().first();
        remoteSession->attach(24, 120);
        QTRY_VERIFY(remoteSession->running());

        view.setSession(remoteSession);
        cb->setImage(img);
        view.paste();

        QString remotePath;
        QTRY_VERIFY_WITH_TIMEOUT(([&] {
            const QString s = screen(remoteSession);
            const auto m = pathRe.match(s);
            if (m.hasMatch()) {
                remotePath = m.captured(1);
                return true;
            }
            return false;
        }()), 5000);
        QFile savedRemote(remotePath);
        QVERIFY(savedRemote.open(QIODevice::ReadOnly));
        QCOMPARE(savedRemote.read(8), QByteArray("\x89PNG\r\n\x1a\n", 8));
        savedRemote.close();
        QFile::remove(remotePath);

        // 3. Remote session: pasting a local .mp4 file streams it in chunks via
        //    uploadStart/uploadChunk/uploadFinish and pastes the remote .mp4 path.
        remoteSession->writeRaw("\r");
        QByteArray mp4Data("\x00\x00\x00\x18""ftypmp42", 12);
        mp4Data.append(QByteArray(600 * 1024, 'v'));
        const QString localVideo = far.path() + "/clip.mp4";
        QVERIFY(write(localVideo, mp4Data));
        auto *vidMime = new QMimeData();
        vidMime->setUrls({QUrl::fromLocalFile(localVideo)});
        cb->setMimeData(vidMime);
        view.paste();

        const QRegularExpression videoPathRe(QStringLiteral(R"((/\S+/crew-paste-[0-9a-f-]+\.mp4))"));
        QString remoteVideoPath;
        QTRY_VERIFY_WITH_TIMEOUT(([&] {
            const QString s = screen(remoteSession);
            const auto m = videoPathRe.match(s);
            if (m.hasMatch()) {
                remoteVideoPath = m.captured(1);
                return true;
            }
            return false;
        }()), 5000);
        QFile savedVideo(remoteVideoPath);
        QVERIFY(savedVideo.open(QIODevice::ReadOnly));
        QCOMPARE(savedVideo.readAll(), mp4Data);
        savedVideo.close();
        QFile::remove(remoteVideoPath);

        cb->clear();
    }

    void supervisorStatePersistsAcrossReopen() {
        QTemporaryDir dir;
        EmbeddedCrewd daemon(dir.path() + "/crewd", dir.path() + "/crewd.sock",
                             {{"claude", {"/bin/sh", "-c", "cat"}}});
        const QString stateDir = dir.path() + "/window";
        Theme theme(dir.path());
        Translator translator(dir.path() + "/no-language");
        QCoreApplication::installTranslator(&translator);
        auto removeTranslator = qScopeGuard([&] { QCoreApplication::removeTranslator(&translator); });

        auto openWindow = [&](Backend &backend, Voice &voice, QQmlApplicationEngine &engine, QStringList &warnings) {
            connect(&engine, &QQmlEngine::warnings, this, [&](const QList<QQmlError> &errors) {
                for (const auto &error : errors)
                    warnings << error.toString();
            });
            Updater::Options updaterOpts;
            updaterOpts.config = backend.config();
            updaterOpts.autoSchedule = false;
            auto *updater = new Updater(updaterOpts, &voice);
            engine.rootContext()->setContextProperty("translator", &translator);
            engine.rootContext()->setContextProperty("theme", &theme);
            engine.rootContext()->setContextProperty("backend", &backend);
            engine.rootContext()->setContextProperty("sync", backend.sync());
            engine.rootContext()->setContextProperty("voice", &voice);
            engine.rootContext()->setContextProperty("updater", updater);
            engine.load(QUrl("qrc:/Main.qml"));
            return engine.rootObjects().isEmpty() ? nullptr : qobject_cast<QQuickWindow *>(engine.rootObjects().first());
        };

        // First launch: Supervisor starts closed; opening it persists to window.json.
        {
            Backend backend(stateDir, daemon.socketPath());
            QTRY_VERIFY(qobject_cast<Host *>(backend.host("local"))->connected());
            BackendAgents voiceAgents(&backend);
            Voice::Options voiceOptions;
            voiceOptions.keyFile = dir.path() + "/gemini.env";
            voiceOptions.audio = false;
            Voice voice(&voiceAgents, voiceOptions);

            QQmlApplicationEngine engine;
            QStringList warnings;
            QQuickWindow *window = openWindow(backend, voice, engine, warnings);
            QVERIFY(window);
            QVERIFY(QTest::qWaitForWindowExposed(window));

            auto *transcript = item(window->contentItem(), "transcript");
            QVERIFY(transcript);
            QVERIFY(!backend.supervisorOpen());
            QVERIFY(!transcript->isVisible());

            QMetaObject::invokeMethod(window, "openSupervisor");
            QVERIFY(backend.supervisorOpen());
            QTRY_VERIFY(transcript->isVisible());
            QVERIFY2(warnings.isEmpty(), qPrintable(warnings.join('\n')));
        }

        // Second launch: Supervisor reopens in its open state; closing it persists closed.
        {
            Backend backend(stateDir, daemon.socketPath());
            QVERIFY(backend.supervisorOpen());
            QTRY_VERIFY(qobject_cast<Host *>(backend.host("local"))->connected());
            BackendAgents voiceAgents(&backend);
            Voice::Options voiceOptions;
            voiceOptions.keyFile = dir.path() + "/gemini.env";
            voiceOptions.audio = false;
            Voice voice(&voiceAgents, voiceOptions);

            QQmlApplicationEngine engine;
            QStringList warnings;
            QQuickWindow *window = openWindow(backend, voice, engine, warnings);
            QVERIFY(window);
            QVERIFY(QTest::qWaitForWindowExposed(window));

            auto *transcript = item(window->contentItem(), "transcript");
            QVERIFY(transcript);
            QTRY_VERIFY(transcript->isVisible());

            QMetaObject::invokeMethod(window, "closeSupervisor");
            QVERIFY(!backend.supervisorOpen());
            QTRY_VERIFY(!transcript->isVisible());
            QVERIFY2(warnings.isEmpty(), qPrintable(warnings.join('\n')));
        }

        // Third launch: Supervisor stays closed.
        {
            Backend backend(stateDir, daemon.socketPath());
            QVERIFY(!backend.supervisorOpen());
            BackendAgents voiceAgents(&backend);
            Voice::Options voiceOptions;
            voiceOptions.keyFile = dir.path() + "/gemini.env";
            voiceOptions.audio = false;
            Voice voice(&voiceAgents, voiceOptions);

            QQmlApplicationEngine engine;
            QStringList warnings;
            QQuickWindow *window = openWindow(backend, voice, engine, warnings);
            QVERIFY(window);
            QVERIFY(QTest::qWaitForWindowExposed(window));

            auto *transcript = item(window->contentItem(), "transcript");
            QVERIFY(transcript);
            QVERIFY(!transcript->isVisible());
            QVERIFY2(warnings.isEmpty(), qPrintable(warnings.join('\n')));
        }
    }

    void observerHistorySurvivesARestart() {
        // What an agent did is kept across a crewd restart; a question it
        // was asking isn't.
        Rig rig({{"claude", {"/bin/sh", "-c", "printf 'ready'; cat"}}});
        QTRY_VERIFY(rig.local()->connected());
        QCOMPARE(create(*rig.backend, "local", "claude", rig.dir.path(), "worker"), QString());
        auto *worker = rig.local()->sessions().first();
        worker->attach(10, 80);
        QTRY_VERIFY(screen(worker).contains("ready"));
        auto *term = rig.crewd().terminal(0);
        term->feed("\033[2J\033[HContinue? (y/n)");
        term->hook("blocked", "permission", "Continue?");
        QTRY_VERIFY(worker->observation().value("request").isMap());
        rig.backend.reset();
        rig.daemon.reset();
        rig.startDaemon({});
        QCOMPARE(rig.crewd().terminals().size(), size_t(1));
        QVERIFY(!rig.crewd().terminal(0)->observer().history().list().empty());
        QVERIFY(!rig.crewd().terminal(0)->observer().pending());
    }

    void oldCodexSupervisorIsForgotten() {
        // A Codex Supervisor saved by an earlier crewd doesn't come back as an agent.
        QTemporaryDir dir;
        QDir().mkpath(dir.path() + "/crewd");
        write(dir.path() + "/crewd/sessions.json", R"({"sessions": [
            {"id": "11111111-2222-3333-4444-555555555555", "agent": "codex", "directory": "/tmp",
             "name": "Codex Supervisor", "supervisor": true},
            {"id": "66666666-7777-8888-9999-000000000000", "agent": "claude", "directory": "/tmp", "name": "api"}]})");
        EmbeddedCrewd crewd(dir.path() + "/crewd", dir.path() + "/crewd.sock", {});
        QCOMPARE(crewd.daemon().terminals().size(), size_t(1));
        QCOMPARE(crewd.daemon().terminal(0)->name(), std::string("api"));
    }

    void supervisorHistoryIsSharedAndKept() {
        // Two windows (two devices) on one crewd, the primary: what's said in
        // one shows in the other, and outlives them and the crewd.
        Rig rig;
        QTRY_VERIFY(rig.local()->connected());
        Voice::Options options;
        options.audio = false;
        options.keyFile = rig.dir.path() + "/no-key.env";
        BackendAgents agentsA(rig.backend.get());
        Voice voiceA(&agentsA, options);
        rig.backend->attachVoice(&voiceA);
        QTRY_COMPARE(rig.backend->historyState(), QString("connected"));

        Backend other(rig.dir.path() + "/other", rig.socket());
        BackendAgents agentsB(&other);
        Voice voiceB(&agentsB, options);
        other.attachVoice(&voiceB);
        QTRY_COMPARE(other.historyState(), QString("connected"));

        const auto has = [](const QVariantList &list, const QString &text) {
            for (const QVariant &v : list)
                if (v.toMap().value("text").toString() == text)
                    return true;
            return false;
        };
        voiceA.send("hello from the laptop");
        QVERIFY(has(rig.backend->feed(), "hello from the laptop"));
        QTRY_VERIFY(has(other.feed(), "hello from the laptop"));
        // The Supervisor on the other device carries on from it.
        QTRY_VERIFY(has(voiceB.transcript(), "hello from the laptop"));
        voiceB.send("and from the phone");
        QTRY_VERIFY(has(voiceA.transcript(), "and from the phone"));
        QTRY_VERIFY(QFile(rig.dir.path() + "/crewd/supervisor-stream.json").size() > 0);

        // Kept somewhere that isn't there: what's new waits, the rest is gone
        // from view until it's back.
        other.setSupervisorPrimary("nowhere");
        QTRY_COMPARE(other.historyState(), QString("offline"));
        QVERIFY(other.feed().isEmpty());
        other.setSupervisorPrimary("");
        QTRY_VERIFY(has(other.feed(), "and from the phone"));

        // Everything restarts: the crewd still has it.
        rig.backend.reset();
        rig.daemon.reset();
        rig.startDaemon({});
        rig.startWindow();
        QTRY_VERIFY(rig.local()->connected());
        QTRY_VERIFY(has(rig.backend->feed(), "hello from the laptop"));
        QTRY_VERIFY(has(rig.backend->feed(), "and from the phone"));

        // Cleared on one, it's cleared everywhere.
        QTRY_VERIFY(other.historyState() == "connected" && has(other.feed(), "hello from the laptop"));
        rig.backend->clearSupervisorHistory();
        QTRY_VERIFY(other.feed().isEmpty());
        QVERIFY(rig.backend->feed().isEmpty());
    }

    void supervisorHistoryWaitsForThePrimary() {
        // The primary is away: the stream is what this window last saw, and
        // what's said meanwhile reaches the primary once it's back.
        Rig rig;
        QTRY_VERIFY(rig.local()->connected());
        Voice::Options options;
        options.audio = false;
        options.keyFile = rig.dir.path() + "/no-key.env";
        {
            BackendAgents agents(rig.backend.get());
            Voice voice(&agents, options);
            rig.backend->attachVoice(&voice);
            QTRY_COMPARE(rig.backend->historyState(), QString("connected"));
            voice.send("before");
            // Quitting at once still keeps it.
            rig.backend.reset();
        }
        rig.daemon.reset();
        rig.startWindow();
        BackendAgents agents(rig.backend.get());
        Voice voice(&agents, options);
        rig.backend->attachVoice(&voice);
        QCOMPARE(rig.backend->historyState(), QString("offline"));
        QCOMPARE(voice.transcript().size(), 1);
        QCOMPARE(voice.transcript().first().toMap().value("text").toString(), QString("before"));
        voice.send("while it was away");
        QCOMPARE(rig.backend->feed().size(), 2);

        rig.startDaemon({});
        QTRY_VERIFY_WITH_TIMEOUT(rig.local()->connected(), 15000);
        QTRY_COMPARE(rig.backend->historyState(), QString("connected"));
        const auto userTexts = [](const QVariantList &list) {
            QStringList out;
            for (const QVariant &v : list) {
                const QVariantMap m = v.toMap();
                if (m.value("kind") == "you")
                    out << m.value("text").toString();
            }
            return out;
        };
        QTRY_COMPARE(userTexts(rig.backend->feed()), (QStringList{"before", "while it was away"}));
        Backend other(rig.dir.path() + "/other", rig.socket());
        QTRY_COMPARE(userTexts(other.feed()), (QStringList{"before", "while it was away"}));
    }

    // The panel's rows are kept by who they are: a row that changes changes
    // in place, and a line said here is the same row once it's back from the
    // primary.
    void streamRowsChangeInPlace() {
        StreamModel model;
        QSignalSpy inserted(&model, &QAbstractItemModel::rowsInserted);
        QSignalSpy removed(&model, &QAbstractItemModel::rowsRemoved);
        QSignalSpy moved(&model, &QAbstractItemModel::rowsMoved);
        QSignalSpy changed(&model, &QAbstractItemModel::dataChanged);
        QSignalSpy reset(&model, &QAbstractItemModel::modelReset);
        const auto entry = [](const QString &kind, qint64 at, const QString &text, const QString &key = {}) {
            QVariantMap e{{"kind", kind}, {"at", at}, {"text", text}};
            if (!key.isEmpty())
                e.insert("key", key);
            return e;
        };
        const auto texts = [&] {
            QStringList out;
            for (int i = 0; i < model.count(); ++i)
                out << model.entry(i).value("text").toString();
            return out;
        };

        model.setEntries({entry("you", 1, "hi", "p/a/1"), entry("event", 2, "done", "e/1")});
        QCOMPARE(texts(), QStringList({"hi", "done"}));
        QCOMPARE(inserted.size(), 1);

        // A reply being said, here, with no key yet: one more row.
        model.setEntries({entry("you", 1, "hi", "p/a/1"), entry("event", 2, "done", "e/1"), entry("crew", 3, "Sure")});
        QCOMPARE(inserted.size(), 2);
        // It grows: the same row.
        model.setEntries({entry("you", 1, "hi", "p/a/1"), entry("event", 2, "done", "e/1"), entry("crew", 3, "Sure, here")});
        QCOMPARE(inserted.size(), 2);
        QCOMPARE(changed.size(), 1);
        QCOMPARE(changed.last().at(0).value<QModelIndex>().row(), 2);
        // Back from the primary, with a key: still the same row.
        model.setEntries({entry("you", 1, "hi", "p/a/1"), entry("event", 2, "done", "e/1"),
                          entry("crew", 3, "Sure, here it is", "p/a/2")});
        QCOMPARE(inserted.size(), 2);
        QCOMPARE(removed.size(), 0);
        QCOMPARE(changed.size(), 2);
        // A decision decided changes in place; nothing else is touched.
        QVariantMap open = entry("decision", 4, "ask", "m/x/1");
        open.insert("state", "open");
        model.setEntries({entry("you", 1, "hi", "p/a/1"), entry("event", 2, "done", "e/1"),
                          entry("crew", 3, "Sure, here it is", "p/a/2"), open});
        QCOMPARE(model.firstOpenDecision(), 3);
        open.insert("state", "approved");
        model.setEntries({entry("you", 1, "hi", "p/a/1"), entry("event", 2, "done", "e/1"),
                          entry("crew", 3, "Sure, here it is", "p/a/2"), open});
        QCOMPARE(model.firstOpenDecision(), -1);
        QCOMPARE(changed.last().at(0).value<QModelIndex>().row(), 3);
        // The oldest goes, one arrives out of order, one comes in between.
        model.setEntries({entry("crew", 3, "Sure, here it is", "p/a/2"), entry("event", 2, "done", "e/1"),
                          entry("note", 5, "new"), open});
        QCOMPARE(texts(), QStringList({"Sure, here it is", "done", "new", "ask"}));
        QCOMPARE(removed.size(), 1);
        QCOMPARE(moved.size(), 1);
        // Two that look the same are two rows.
        model.setEntries({entry("note", 5, "new"), entry("note", 5, "new")});
        QCOMPARE(texts(), QStringList({"new", "new"}));
        model.setEntries({});
        QCOMPARE(model.count(), 0);
        QCOMPARE(reset.size(), 0);
    }

    // The Supervisor panel stays at the newest as a long reply comes in a
    // piece at a time, and leaves you where you scrolled to read.
    void supervisorPanelFollowsTheNewest() {
        QTemporaryDir dir;
        Translator translator(dir.path() + "/language");
        QCoreApplication::installTranslator(&translator);
        Theme theme(dir.path());
        Rig rig;
        Backend &backend = *rig.backend;
        QTRY_VERIFY(rig.local()->connected());
        QTRY_COMPARE(backend.historyState(), QString("connected"));
        BackendAgents voiceAgents(&backend);
        Voice::Options voiceOptions;
        voiceOptions.keyFile = dir.path() + "/gemini.env";
        voiceOptions.audio = false;
        Voice voice(&voiceAgents, voiceOptions);
        backend.attachVoice(&voice);

        QQmlApplicationEngine engine;
        Updater::Options updaterOpts;
        updaterOpts.config = backend.config();
        updaterOpts.autoSchedule = false;
        auto *updater = new Updater(updaterOpts, &voice);
        engine.rootContext()->setContextProperty("translator", &translator);
        engine.rootContext()->setContextProperty("theme", &theme);
        engine.rootContext()->setContextProperty("backend", &backend);
        engine.rootContext()->setContextProperty("sync", backend.sync());
        engine.rootContext()->setContextProperty("voice", &voice);
        engine.rootContext()->setContextProperty("updater", updater);
        engine.load(QUrl("qrc:/Main.qml"));
        QVERIFY(!engine.rootObjects().isEmpty());
        auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().first());
        QVERIFY(window);
        window->resize(1100, 600);
        QVERIFY(QTest::qWaitForWindowExposed(window));
        backend.setSupervisorOpen(true);
        auto *list = item(window->contentItem(), "transcriptList");
        QTRY_VERIFY(list && list->isVisible());

        const auto atEnd = [&] {
            const qreal bottom = list->property("contentY").toReal() + list->height();
            const qreal end = list->property("originY").toReal() + list->property("contentHeight").toReal()
                + list->property("bottomMargin").toReal();
            return bottom >= end - 4;
        };
        const auto arrive = [&](const QVariantMap &e) {
            emit rig.local()->streamReceived(QCborArray{QCborValue::fromVariant(e)}, false, {});
        };
        const qint64 now = QDateTime::currentMSecsSinceEpoch();

        // Enough to scroll.
        for (int i = 0; i < 30; ++i)
            arrive({{"key", QString("e/%1").arg(i)}, {"kind", "note"}, {"at", now + i}, {"text", QString("Line %1").arg(i)}});
        QTRY_COMPARE(list->property("count").toInt(), 30);
        QTRY_VERIFY(atEnd());

        // A long reply, said a piece at a time: one row that grows, and the
        // list keeps up with it.
        QString reply = "Here's where everything stands:\n";
        QVariantMap growing{{"key", "p/primary/reply"}, {"kind", "crew"}, {"at", now + 100}, {"text", reply}};
        arrive(growing);
        QTRY_COMPARE(list->property("count").toInt(), 31);
        QQuickItem *row = nullptr;
        QTRY_VERIFY(QMetaObject::invokeMethod(list, "itemAtIndex", Q_RETURN_ARG(QQuickItem *, row), Q_ARG(int, 30)) && row);
        const qreal small = row->height();
        for (int i = 0; i < 12; ++i) {
            reply += QString("- Agent %1 is working through the second half of its task and should be done soon.\n").arg(i);
            growing["text"] = reply;
            arrive(growing);
            QTest::qWait(10);
        }
        QTRY_VERIFY(row->height() > small * 4);
        QQuickItem *same = nullptr;
        QMetaObject::invokeMethod(list, "itemAtIndex", Q_RETURN_ARG(QQuickItem *, same), Q_ARG(int, 30));
        QCOMPARE(same, row);
        QTRY_VERIFY2(atEnd(), qPrintable(QString("contentY %1 height %2 originY %3 contentHeight %4 following %5")
                                             .arg(list->property("contentY").toReal()).arg(list->height())
                                             .arg(list->property("originY").toReal())
                                             .arg(list->property("contentHeight").toReal())
                                             .arg(list->property("following").toBool())));

        // Scrolled up to read: more comes, and the list stays put.
        const QPointF inside = list->mapToScene(QPointF(list->width() / 2, list->height() / 2));
        const auto wheel = [&](int dy) {
            QWheelEvent begin(inside, inside, QPoint(0, dy), QPoint(0, dy), Qt::NoButton, Qt::NoModifier, Qt::ScrollBegin, false);
            QCoreApplication::sendEvent(window, &begin);
            QTest::qWait(16);
            QWheelEvent update(inside, inside, QPoint(0, dy), QPoint(0, dy), Qt::NoButton, Qt::NoModifier, Qt::ScrollUpdate, false);
            QCoreApplication::sendEvent(window, &update);
            QTest::qWait(16);
            QWheelEvent end(inside, inside, QPoint(), QPoint(), Qt::NoButton, Qt::NoModifier, Qt::ScrollEnd, false);
            QCoreApplication::sendEvent(window, &end);
        };
        wheel(300);
        QTRY_VERIFY(!atEnd());
        QTRY_VERIFY(!list->property("following").toBool());
        const qreal reading = list->property("contentY").toReal();
        reply += "- One more thing.\n";
        growing["text"] = reply;
        arrive(growing);
        arrive({{"key", "e/late"}, {"kind", "note"}, {"at", now + 200}, {"text", "Later"}});
        QTRY_COMPARE(list->property("count").toInt(), 32);
        QTest::qWait(100);
        QCOMPARE(list->property("contentY").toReal(), reading);

        // Back at the bottom, it follows again.
        for (int i = 0; i < 20 && !atEnd(); ++i) {
            wheel(-400);
            QTest::qWait(30);
        }
        QTRY_VERIFY(atEnd());
        QTRY_VERIFY(list->property("following").toBool());
        reply += "- And a last line that makes the reply longer still, so the list has to keep up.\n";
        growing["text"] = reply;
        arrive(growing);
        arrive({{"key", "e/last"}, {"kind", "note"}, {"at", now + 300}, {"text", "Last"}});
        QTRY_COMPARE(list->property("count").toInt(), 33);
        QTRY_VERIFY(atEnd());
    }

    void feedPostsWhatAgentsDid() {
        // The Supervisor panel's stream: an agent that needs you without a
        // question Crew can answer, one that finishes after real work, and
        // one that fails. Nothing for what agents were already doing.
        Rig rig({{"claude", {"/bin/sh", "-c", "printf 'ready\\n'; cat"}}});
        QTRY_VERIFY(rig.local()->connected());
        QCOMPARE(create(*rig.backend, "local", "claude", rig.dir.path(), "api"), QString());
        auto *api = rig.local()->sessions().first();
        api->attach(10, 80);
        QTRY_VERIFY(screen(api).contains("ready"));
        auto *term = rig.crewd().terminal(0);
        // A second device watching too: it's the same news, posted once.
        Backend other(rig.dir.path() + "/other", rig.socket());
        QTRY_COMPARE(other.historyState(), QString("connected"));
        QTRY_VERIFY(other.session(0));
        const auto count = [](const QVariantList &feed, const QString &which) {
            int n = 0;
            for (const QVariant &v : feed)
                n += v.toMap().value("kind") == "event" && v.toMap().value("event") == which;
            return n;
        };
        const auto events = [&](const QString &which) { return count(rig.backend->feed(), which); };
        // Signing in: it needs you, and there's no question to answer here.
        term->hook("blocked", "auth", "Sign in");
        QTRY_COMPARE(events("needsYou"), 1);
        // A short burst of work ending without "done" isn't news; "done" is.
        term->hook("working", "");
        QTRY_COMPARE(api->phase(), QString("working"));
        term->hook("idle", "");
        QTest::qWait(200);
        QCOMPARE(events("finished"), 0);
        term->hook("working", "");
        QTRY_COMPARE(api->phase(), QString("working"));
        term->hook("done", "");
        QTRY_COMPARE(events("finished"), 1);
        QTRY_COMPARE(count(other.feed(), "finished"), 1);
        QTest::qWait(300);
        QCOMPARE(events("finished"), 1);
        QCOMPARE(count(other.feed(), "finished"), 1);
        // Failing.
        term->stop();
        QTRY_COMPARE(events("failed"), 1);
        for (const QVariant &v : rig.backend->feed()) {
            QCOMPARE(v.toMap().value("agent").toString(), QString("api"));
            QVERIFY(v.toMap().value("at").toLongLong() > 0);
        }
    }

    void agentsMessageEachOther() {
        // `crewd --send` from one agent's environment, through the window,
        // to another agent's terminal: `cat` shows what was typed into it.
        Rig rig({{"claude", {"/bin/sh", "-c", "printf 'ready\\n'; cat"}}});
        QTRY_VERIFY(rig.local()->connected());
        QCOMPARE(create(*rig.backend, "local", "claude", rig.dir.path(), "api"), QString());
        QCOMPARE(create(*rig.backend, "local", "claude", rig.dir.path(), "website"), QString());
        QCOMPARE(create(*rig.backend, "local", "claude", rig.dir.path(), "yolo", true), QString());
        Session *api = nullptr, *website = nullptr, *yolo = nullptr;
        for (auto *s : rig.local()->sessions())
            (s->name() == "api" ? api : s->name() == "website" ? website : yolo) = s;
        QVERIFY(api && website && yolo);
        // Wide enough that the delivered line, which names the computer
        // (long on CI's Macs), doesn't wrap the message across rows.
        for (auto *s : {api, website, yolo}) {
            s->attach(10, 400);
            QTRY_VERIFY(screen(s).contains("ready"));
        }
        const auto send = [&](const QStringList &args, const QString &from) {
            QProcess p;
            auto env = QProcessEnvironment::systemEnvironment();
            env.remove("CREW_SESSION");
            if (!from.isEmpty())
                env.insert("CREW_SESSION", from);
            p.setProcessEnvironment(env);
            p.start(CREWD_PROGRAM, QStringList{"--send", "--socket", rig.socket()} + args);
            // The window answers on this thread: wait without blocking it.
            QElapsedTimer timer;
            timer.start();
            while (p.state() != QProcess::NotRunning && timer.elapsed() < 20000)
                QTest::qWait(10);
            return qMakePair(p.exitCode(), QString::fromUtf8(p.readAllStandardOutput() + p.readAllStandardError()));
        };
        const auto waiting = [&] {
            QList<QCborMap> out;
            for (const auto &m : rig.local()->messages())
                out << m.toMap();
            return out;
        };

        // Asking first, the default: it waits, then goes once approved.
        QVERIFY(rig.backend->askBeforeAgentMessages());
        auto [code, said] = send({"website", "Fix", "the\nlayout"}, api->id());
        QCOMPARE(code, 0);
        QVERIFY2(said.contains("Waiting for the user to approve"), qPrintable(said));
        QTRY_COMPARE(waiting().size(), 1);
        QCOMPARE(waiting().first().value("text").toString(), QString("Fix the layout"));
        QCOMPARE(waiting().first().value("from").toMap().value("name").toString(), QString("api"));
        QCOMPARE(waiting().first().value("to").toMap().value("name").toString(), QString("website"));
        QVERIFY(!waiting().first().value("approved").toBool());
        QTest::qWait(1200);
        QVERIFY(!screen(website).contains("Fix the layout"));
        rig.local()->send({{"t", "approve_message"}, {"id", waiting().first().value("id")}, {"ok", true}});
        QTRY_VERIFY(screen(website).contains("[Crew] Message from agent \"api\""));
        QVERIFY(screen(website).contains("crewd --send " + api->id()));
        QTRY_VERIFY(screen(website).contains("Fix the layout"));
        QTRY_VERIFY(waiting().isEmpty());

        // Declined: never typed.
        std::tie(code, said) = send({"WEBSITE", "Delete everything"}, api->id());
        QCOMPARE(code, 0);
        QTRY_COMPARE(waiting().size(), 1);
        rig.local()->send({{"t", "approve_message"}, {"id", waiting().first().value("id")}, {"ok", false}});
        QTRY_VERIFY(waiting().isEmpty());
        QTest::qWait(1200);
        QVERIFY(!screen(website).contains("Delete everything"));

        // Who it's for, and who's asking, have to make sense.
        std::tie(code, said) = send({"nobody", "Hello"}, api->id());
        QCOMPARE(code, 1);
        QVERIFY2(said.contains("No agent called \"nobody\""), qPrintable(said));
        std::tie(code, said) = send({"website", "Hello"}, QString());
        QCOMPARE(code, 1);
        QVERIFY(said.contains("only an agent running in Crew"));
        std::tie(code, said) = send({"website", "Hello"}, "not-an-agent");
        QCOMPARE(code, 1);

        // Sending without asking, which the window tells crewd.
        rig.backend->setAskBeforeAgentMessages(false);
        QTest::qWait(100);
        std::tie(code, said) = send({"website", "Run the tests"}, api->id());
        QCOMPARE(code, 0);
        QVERIFY2(said.contains("website on"), qPrintable(said));
        QTRY_VERIFY(screen(website).contains("Run the tests"));
        // Except to an agent that runs without permission prompts.
        std::tie(code, said) = send({"yolo", "Deploy"}, api->id());
        QVERIFY2(said.contains("Waiting for the user"), qPrintable(said));
        QTRY_COMPARE(waiting().size(), 1);
        QCOMPARE(waiting().first().value("reason").toString(), QString("unprompted"));
        rig.local()->send({{"t", "approve_message"}, {"id", waiting().first().value("id")}, {"ok", false}});
        QTRY_VERIFY(waiting().isEmpty());

        // A burst from one agent waits for the person: api has sent 4 in
        // these few minutes (those that failed don't count); the 9th waits.
        for (int i = 0; i < 4; ++i) {
            std::tie(code, said) = send({"website", QString("Ping %1").arg(i)}, api->id());
            QVERIFY2(!said.contains("Waiting"), qPrintable(said));
        }
        std::tie(code, said) = send({"website", "One too many"}, api->id());
        QVERIFY2(said.contains("Waiting for the user"), qPrintable(said));
        QTRY_COMPARE(waiting().size(), 1);
        QCOMPARE(waiting().first().value("reason").toString(), QString("many"));
        // Another agent isn't held back by it.
        std::tie(code, said) = send({"api", "Thanks"}, website->id());
        QVERIFY2(!said.contains("Waiting"), qPrintable(said));
        QTRY_VERIFY(screen(api).contains("Thanks"));

        // Another computer's agent, through the window.
        QTemporaryDir far;
        const auto oldSsh = qgetenv("CREW_SSH");
        qputenv("CREW_SSH", fakeSsh(far.path(),
            "export CREW_PROGRAM_CLAUDE='echo remote-ready; cat'\n"
            "exec '" CREWD_PROGRAM "' --stdio --socket '" + far.path() + "/remote.sock' --state '"
            + far.path() + "/remote'\n").toUtf8());
        const auto restoreSsh = qScopeGuard([&] {
            if (oldSsh.isEmpty()) qunsetenv("CREW_SSH");
            else qputenv("CREW_SSH", oldSsh);
            stopCrewd(far.path() + "/remote.sock");
        });
        QCOMPARE(rig.backend->addHost("remotebox"), QString());
        auto *remote = qobject_cast<Host *>(rig.backend->host("remotebox"));
        QTRY_VERIFY(remote && remote->connected());
        QVERIFY(remote->supportsMessages());
        QCOMPARE(create(*rig.backend, "remotebox", "claude", far.path(), "worker"), QString());
        auto *worker = remote->sessions().first();
        worker->attach(10, 400);
        QTRY_VERIFY(screen(worker).contains("remote-ready"));
        std::tie(code, said) = send({"--computer", "remotebox", "worker", "Build", "it"}, website->id());
        QCOMPARE(code, 0);
        QVERIFY2(said.contains("worker on remotebox"), qPrintable(said));
        QTRY_VERIFY(screen(worker).contains("[Crew] Message from agent \"website\" on "));
        QTRY_VERIFY(screen(worker).contains("Build it"));

        // With no window, crewd finds this computer's agents itself, and
        // remembers not to ask.
        const QString websiteId = website->id();
        rig.backend.reset();
        QTest::qWait(100);
        std::tie(code, said) = send({"api", "Still", "here"}, websiteId);
        QCOMPARE(code, 0);
        QVERIFY2(!said.contains("Waiting"), qPrintable(said));
        QTRY_VERIFY(screen(rig.crewd().terminal(0)).contains("Still here"));
        std::tie(code, said) = send({"--computer", "remotebox", "worker", "Hi"}, websiteId);
        QCOMPARE(code, 1);
        QVERIFY(said.contains("Crew isn't open"));

        // crewd remembers the setting and what's still waiting.
        rig.daemon.reset();
        rig.startDaemon({{"claude", {"/bin/sh", "-c", "cat"}}});
        rig.daemon.reset();
        QFile file(rig.dir.path() + "/crewd/sessions.json");
        QVERIFY(file.open(QIODevice::ReadOnly));
        const QJsonObject state = QJsonDocument::fromJson(file.readAll()).object();
        QCOMPARE(state["askBeforeMessages"].toBool(true), false);
        const QJsonArray kept = state["messages"].toArray();
        QCOMPARE(kept.size(), 1);
        QCOMPARE(kept.first().toObject()["text"].toString(), QString("One too many"));
    }

    void fleetAgentsAndEventsSpanLocalAndRemoteHosts() {
        // Two crewd daemons (local + simulated remote over fakeSsh) joined by one Backend.
        QTemporaryDir remoteDir;
        const QString remoteSock = remoteDir.path() + "/remote.sock";
        const QString remoteState = remoteDir.path() + "/remote";
        const QString sshScript = remoteDir.path() + "/ssh";
        write(sshScript,
              "#!/bin/sh\n"
              "export CREW_SCOPE=0\n"
              "export CREW_PROGRAM_CLAUDE='sleep 60'\n"
              "exec '" CREWD_PROGRAM "' --stdio --socket '" + remoteSock.toUtf8() + "' --state '"
                  + remoteState.toUtf8() + "'\n");
        QFile::setPermissions(sshScript, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);

        const QByteArray oldSsh = qgetenv("CREW_SSH");
        qputenv("CREW_SSH", sshScript.toUtf8());
        const auto restoreEnv = qScopeGuard([&] {
            if (oldSsh.isEmpty())
                qunsetenv("CREW_SSH");
            else
                qputenv("CREW_SSH", oldSsh);
            QProcess::execute(CREWD_PROGRAM, {"--stop", "--socket", remoteSock});
        });

        Rig rig({{"claude", {"/bin/sh", "-c", "sleep 60"}}});
        QTRY_VERIFY(rig.local()->connected());
        QCOMPARE(rig.backend->addHost("remotebox"), QString());
        Host *remote = qobject_cast<Host *>(rig.backend->host("remotebox"));
        QVERIFY(remote);
        QTRY_VERIFY_WITH_TIMEOUT(remote->connected(), 5000);

        QTemporaryDir work;
        QCOMPARE(create(*rig.backend, "local", "claude", work.path(), "alpha"), QString());
        QCOMPARE(create(*rig.backend, "remotebox", "claude", work.path(), "beta"), QString());
        QTRY_COMPARE_WITH_TIMEOUT(rig.backend->sessions().size(), 2, 5000);

        Session *alpha = rig.local()->sessions().first();
        Session *beta = remote->sessions().first();
        QVERIFY(alpha && beta);
        alpha->attach(10, 80);
        beta->attach(10, 80);
        QTRY_VERIFY_WITH_TIMEOUT(alpha->running() && beta->running(), 5000);

        // 1. `crewd --agents` from EITHER host sees the entire fleet.
        auto runAgents = [](const QString &sock, const QStringList &extra = {}, const QString &selfId = {}) {
            QProcess p;
            QProcessEnvironment pe = QProcessEnvironment::systemEnvironment();
            if (selfId.isEmpty())
                pe.remove("CREW_SESSION");
            else
                pe.insert("CREW_SESSION", selfId);
            p.setProcessEnvironment(pe);
            QStringList args{"--agents", "--socket", sock};
            args << extra;
            p.start(CREWD_PROGRAM, args);
            QTest::qWait(10);
            QElapsedTimer t;
            t.start();
            while (p.state() != QProcess::NotRunning && t.elapsed() < 5000)
                QCoreApplication::processEvents(QEventLoop::AllEvents, 20);
            return std::pair<int, QJsonObject>{
                p.state() == QProcess::NotRunning ? p.exitCode() : -1,
                QJsonDocument::fromJson(p.readAllStandardOutput()).object(),
            };
        };

        const auto [localRc, localSnap] = runAgents(rig.socket());
        QCOMPARE(localRc, 0);
        QCOMPARE(localSnap.value("scope").toString(), QString("fleet"));
        QCOMPARE(localSnap.value("agents").toArray().size(), 2);

        const auto [remoteRc, remoteSnap] = runAgents(remoteSock);
        QCOMPARE(remoteRc, 0);
        QCOMPARE(remoteSnap.value("scope").toString(), QString("fleet"));
        QCOMPARE(remoteSnap.value("agents").toArray().size(), 2);

        // `--exclude-self` omits the caller's session.
        const auto [exclRc, exclSnap] = runAgents(rig.socket(), {"--exclude-self"}, alpha->id());
        QCOMPARE(exclRc, 0);
        QCOMPARE(exclSnap.value("agents").toArray().size(), 1);
        QCOMPARE(exclSnap.value("agents").toArray().first().toObject().value("name").toString(), QString("beta"));

        auto sendHook = [](const QString &sock, const QString &sessionId, const QString &state,
                           const QString &kind = {}, const QByteArray &payload = {}) {
            QProcess p;
            QProcessEnvironment pe = QProcessEnvironment::systemEnvironment();
            pe.insert("CREW_SOCKET", sock);
            pe.insert("CREW_SESSION", sessionId);
            p.setProcessEnvironment(pe);
            QStringList args{"--hook", state};
            if (!kind.isEmpty())
                args << kind;
            p.start(CREWD_PROGRAM, args);
            QVERIFY(p.waitForStarted(3000));
            if (!payload.isEmpty())
                p.write(payload);
            p.closeWriteChannel();
            QTRY_VERIFY_WITH_TIMEOUT(p.state() == QProcess::NotRunning, 5000);
            QCOMPARE(p.exitCode(), 0);
        };

        // 2. Streaming `crewd --events` on local sees a remote agent's transition to `needs you`.
        {
            QProcess sub;
            QProcessEnvironment pe = QProcessEnvironment::systemEnvironment();
            pe.insert("CREW_SESSION", alpha->id());
            sub.setProcessEnvironment(pe);
            sub.start(CREWD_PROGRAM, {"--events", "--socket", rig.socket(), "--exclude-self"});
            QVERIFY(sub.waitForStarted(3000));

            QByteArray buf;
            QTRY_VERIFY_WITH_TIMEOUT(
                [&] {
                    buf += sub.readAllStandardOutput();
                    return buf.contains('\n');
                }(),
                5000);
            const qsizetype nl = buf.indexOf('\n');
            const QJsonObject firstLine = QJsonDocument::fromJson(buf.left(nl)).object();
            buf.remove(0, nl + 1);
            QCOMPARE(firstLine.value("event").toString(), QString("snapshot"));
            QCOMPARE(firstLine.value("scope").toString(), QString("fleet"));
            QCOMPARE(firstLine.value("agents").toArray().size(), 1);
            QCOMPARE(firstLine.value("agents").toArray().first().toObject().value("name").toString(), QString("beta"));
            QVERIFY(rig.local()->fleetWatchActive());

            sendHook(remoteSock, beta->id(), "blocked", "permission",
                     R"({"tool_name":"Bash","tool_input":{"command":"deploy.sh"}})");
            QTRY_COMPARE_WITH_TIMEOUT(beta->activity(), QString("blocked"), 3000);

            QJsonObject blockedEvent;
            QTRY_VERIFY_WITH_TIMEOUT(
                [&] {
                    if (!blockedEvent.isEmpty())
                        return true;
                    buf += sub.readAllStandardOutput();
                    while (buf.contains('\n')) {
                        const qsizetype pos = buf.indexOf('\n');
                        const QJsonObject obj = QJsonDocument::fromJson(buf.left(pos)).object();
                        buf.remove(0, pos + 1);
                        if (obj.value("event").toString() == "state" && obj.value("state").toString() == "needs you") {
                            blockedEvent = obj;
                            return true;
                        }
                    }
                    return false;
                }(),
                5000);
            QCOMPARE(blockedEvent.value("scope").toString(), QString("fleet"));
            QCOMPARE(blockedEvent.value("name").toString(), QString("beta"));
            QCOMPARE(blockedEvent.value("computer").toString(), QString("remotebox"));
            QCOMPARE(blockedEvent.value("phase").toString(), QString("blocked"));
            QVERIFY(blockedEvent.value("question").toString().contains("Bash"));

            sub.terminate();
            QTRY_VERIFY_WITH_TIMEOUT(sub.state() == QProcess::NotRunning, 5000);
            // Primary crewd keeps fleet watch active for live Supervisor context;
            // non-primary `remote` below verifies watch turns off when unused.
            QVERIFY(rig.local()->fleetWatchActive());
        }

        // 3. One-shot `crewd --events --once --state done` on remote wakes up on local agent finishing.
        {
            QProcess sub;
            QProcessEnvironment pe = QProcessEnvironment::systemEnvironment();
            pe.insert("CREW_SESSION", beta->id());
            sub.setProcessEnvironment(pe);
            sub.start(CREWD_PROGRAM,
                      {"--events", "--socket", remoteSock, "--once", "--state", "done", "--exclude-self"});
            QVERIFY(sub.waitForStarted(3000));
            QTRY_VERIFY_WITH_TIMEOUT(remote->fleetWatchActive(), 5000);

            sendHook(rig.socket(), alpha->id(), "working");
            QTRY_COMPARE_WITH_TIMEOUT(alpha->activity(), QString("working"), 3000);
            sendHook(rig.socket(), alpha->id(), "done");

            QTRY_VERIFY_WITH_TIMEOUT(sub.state() == QProcess::NotRunning, 5000);
            QCOMPARE(sub.exitCode(), 0);
            const QList<QByteArray> lines = sub.readAllStandardOutput().trimmed().split('\n');
            QCOMPARE(lines.size(), 1);
            const QJsonObject ev = QJsonDocument::fromJson(lines.first()).object();
            QCOMPARE(ev.value("event").toString(), QString("state"));
            QCOMPARE(ev.value("scope").toString(), QString("fleet"));
            QCOMPARE(ev.value("name").toString(), QString("alpha"));
            QCOMPARE(ev.value("state").toString(), QString("done"));
            QCOMPARE(ev.value("prev_state").toString(), QString("working"));
            QTRY_VERIFY_WITH_TIMEOUT(!remote->fleetWatchActive(), 5000);
        }

        // 4. Local-only fallback when no Crew client is connected + `--timeout` returns 124.
        {
            QTemporaryDir soloDir;
            const QString soloSock = soloDir.path() + "/solo.sock";
            EmbeddedCrewd solo(soloDir.path() + "/crewd", soloSock, {{"claude", {"/bin/sh", "-c", "sleep 60"}}});
            crewd::Terminal *t = solo.daemon().create("claude", local8(work.path()), "solo", false);
            QVERIFY(t);
            t->attach(10, 80);
            QTRY_VERIFY(t->running());

            const auto [rc, snap] = runAgents(soloSock);
            QCOMPARE(rc, 0);
            QCOMPARE(snap.value("scope").toString(), QString("local"));
            QCOMPARE(snap.value("agents").toArray().size(), 1);
            QCOMPARE(snap.value("agents").toArray().first().toObject().value("name").toString(), QString("solo"));

            QProcess sub;
            sub.start(CREWD_PROGRAM, {"--events", "--socket", soloSock, "--once", "--state", "needs you"});
            QVERIFY(sub.waitForStarted(3000));
            QTest::qWait(80);
            sendHook(soloSock, QString::fromStdString(t->id()), "blocked", "permission",
                     R"({"tool_name":"Bash","tool_input":{"command":"ls"}})");
            QTRY_VERIFY_WITH_TIMEOUT(sub.state() == QProcess::NotRunning, 5000);
            QCOMPARE(sub.exitCode(), 0);
            const QJsonObject ev = QJsonDocument::fromJson(sub.readAllStandardOutput().trimmed()).object();
            QCOMPARE(ev.value("scope").toString(), QString("local"));
            QCOMPARE(ev.value("state").toString(), QString("needs you"));

            QProcess timed;
            timed.start(CREWD_PROGRAM, {"--events", "--socket", soloSock, "--once", "--state", "done", "--timeout", "0.15"});
            QVERIFY(timed.waitForStarted(3000));
            QTRY_VERIFY_WITH_TIMEOUT(timed.state() == QProcess::NotRunning, 5000);
            QCOMPARE(timed.exitCode(), 124);
        }
    }

    void autoUpdaterChannelsVerificationAndUi() {
        QCOMPARE(Updater::compareSemver("0.4.0", "0.4.0"), 0);
        QCOMPARE(Updater::compareSemver("0.5.0", "0.4.9"), 1);
        QCOMPARE(Updater::compareSemver("0.4.0", "0.4.1"), -1);
        QCOMPARE(Updater::compareSemver("v1.0.0", "0.9.9"), 1);

        QTemporaryDir dir;
        ConfigStore config(dir.path() + "/cfg");
        QCOMPARE(config.updateChannel(), QString("stable"));
        QVERIFY(config.autoCheckUpdates());
        QVERIFY(!config.handleRequest("set", "desktop", "updates.channel", "nightly").value("ok").toBool());
        QVERIFY(!config.handleRequest("set", "ios", "updates.channel", "edge").value("ok").toBool());
        QVERIFY(config.handleRequest("set", "desktop", "updates.channel", "edge").value("ok").toBool());
        QCOMPARE(config.updateChannel(), QString("edge"));
        QVERIFY(config.handleRequest("set", "desktop", "updates.autoCheck", false).value("ok").toBool());
        QVERIFY(!config.autoCheckUpdates());
        config.setUpdateChannel("stable");
        config.setAutoCheckUpdates(true);

        // Local HTTP server serving stable.json, edge.json, and a dummy binary asset.
        const QByteArray payload = "#!/bin/sh\necho updated-crew\n";
        const QString goodSha = QString::fromLatin1(
            QCryptographicHash::hash(payload, QCryptographicHash::Sha256).toHex()).toLower();
        const QString badSha = QString(64, QLatin1Char('0'));

        QMap<QString, QByteArray> routes;
        QTcpServer server;
        QVERIFY(server.listen(QHostAddress::LocalHost, 0));
        connect(&server, &QTcpServer::newConnection, this, [&] {
            while (QTcpSocket *sock = server.nextPendingConnection()) {
                connect(sock, &QTcpSocket::readyRead, this, [sock, &routes] {
                    const QByteArray req = sock->readAll();
                    const QList<QByteArray> parts = req.split('\n').first().split(' ');
                    const QString path = parts.size() >= 2 ? QString::fromUtf8(parts[1]) : QString("/");
                    if (routes.contains(path)) {
                        const QByteArray body = routes.value(path);
                        const QByteArray ctype = path.endsWith(".json") ? "application/json" : "application/octet-stream";
                        sock->write("HTTP/1.1 200 OK\r\nContent-Type: " + ctype + "\r\nContent-Length: "
                                    + QByteArray::number(body.size()) + "\r\nConnection: close\r\n\r\n" + body);
                    } else {
                        sock->write("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                    }
                    sock->flush();
                    sock->disconnectFromHost();
                });
                connect(sock, &QTcpSocket::disconnected, sock, &QObject::deleteLater);
            }
        });

        const QString base = QStringLiteral("http://127.0.0.1:%1").arg(server.serverPort());
        const QString platform = Updater::detectPlatformKey();
        routes["/Crew-update.AppImage"] = payload;

        auto makeManifest = [&](const QString &channel, const QString &version, const QString &commit, int build,
                                const QString &sha, const QString &notes) {
            return QJsonDocument(QJsonObject{
                {"channel", channel},
                {"version", version},
                {"commit", commit},
                {"build", build},
                {"notes", notes},
                {"releaseUrl", base + "/release"},
                {"assets", QJsonObject{
                    {platform, QJsonObject{
                        {"url", base + "/Crew-update.AppImage"},
                        {"sha256", sha},
                        {"size", payload.size()},
                    }}
                }},
            }).toJson(QJsonDocument::Compact);
        };

        // Dummy writable target file standing in for the installed AppImage on Linux.
        const QString targetAppImage = dir.path() + "/Crew.AppImage";
        QVERIFY(write(targetAppImage, "#!/bin/sh\necho old-crew\n"));

        bool quitCalled = false;
        Updater::Options opts;
        opts.config = &config;
        opts.currentVersion = "0.4.0";
        opts.currentCommit = "abc1234";
        opts.currentBuild = 42;
        opts.buildChannel = "stable";
        opts.platformKey = platform;
        opts.stableManifestUrl = base + "/stable.json";
        opts.edgeManifestUrl = base + "/edge.json";
        opts.cacheDir = dir.path() + "/cache";
        opts.targetPathOverride = targetAppImage;
        opts.autoSchedule = false;
        opts.relaunchAfterInstall = false;
        opts.quitHandler = [&] { quitCalled = true; };

        Updater updater(opts);
        QVERIFY(updater.canAutoInstall());

        // Cleaned relaunch env strips stale AppImage mount paths while preserving normal entries.
        {
            QProcessEnvironment dirty;
            dirty.insert("APPIMAGE", "/home/user/.local/bin/crew");
            dirty.insert("APPDIR", "/tmp/.mount_crew123");
            dirty.insert("ARGV0", "/home/user/.local/bin/crew");
            dirty.insert("OWD", "/home/user");
            dirty.insert("PATH", "/tmp/.mount_crew123/usr/bin:/usr/local/bin:/usr/bin");
            dirty.insert("LD_LIBRARY_PATH", "/tmp/.mount_crew123/usr/lib:/opt/custom/lib");
            dirty.insert("QT_PLUGIN_PATH", "/tmp/.mount_crew123/usr/plugins");
            dirty.insert("QML2_IMPORT_PATH", "/tmp/.mount_crew123/usr/qml");
            dirty.insert("QML_IMPORT_PATH", "/tmp/.mount_crew123/usr/qml");
            const QProcessEnvironment clean = Updater::cleanedRelaunchEnvironment(dirty);
            QVERIFY(!clean.contains("APPIMAGE"));
            QVERIFY(!clean.contains("APPDIR"));
            QVERIFY(!clean.contains("ARGV0"));
            QVERIFY(!clean.contains("OWD"));
            QCOMPARE(clean.value("PATH"), QString("/usr/local/bin:/usr/bin"));
            QCOMPARE(clean.value("LD_LIBRARY_PATH"), QString("/opt/custom/lib"));
            QVERIFY(!clean.contains("QT_PLUGIN_PATH"));
            QVERIFY(!clean.contains("QML2_IMPORT_PATH"));
            QVERIFY(!clean.contains("QML_IMPORT_PATH"));
        }
#ifndef Q_OS_MACOS
        // On Linux without $APPIMAGE, local dev builds and package-manager installs
        // opt out of in-app self-update so private builds and pacman/apt stay in control.
        {
            const QByteArray prevAppImage = qgetenv("APPIMAGE");
            qunsetenv("APPIMAGE");
            Updater::Options devOpts = opts;
            devOpts.targetPathOverride.clear();
            devOpts.currentBuild = 0;
            Updater devUpdater(devOpts);
            QVERIFY(!devUpdater.canAutoInstall());
            QVERIFY(devUpdater.installHint().contains("Local build"));

            Updater::Options pkgOpts = opts;
            pkgOpts.targetPathOverride.clear();
            pkgOpts.currentBuild = 42;
            Updater pkgUpdater(pkgOpts);
            QVERIFY(!pkgUpdater.canAutoInstall());
            QVERIFY(pkgUpdater.installHint().contains("package manager"));

            qputenv("APPIMAGE", targetAppImage.toLocal8Bit());
            Updater appImageUpdater(pkgOpts);
            QVERIFY(appImageUpdater.canAutoInstall());

            if (!prevAppImage.isEmpty())
                qputenv("APPIMAGE", prevAppImage);
            else
                qunsetenv("APPIMAGE");
        }
#endif

        // 1. Stable channel: same version -> upToDate.
        routes["/stable.json"] = makeManifest("stable", "0.4.0", "abc1234", 42, goodSha, "Same");
        updater.check(true);
        QTRY_COMPARE(updater.state(), QString("upToDate"));
        QVERIFY(!updater.updateAvailable());

        // 2. Stable channel: newer semver -> available.
        routes["/stable.json"] = makeManifest("stable", "0.5.0", "def5678", 50, badSha, "New stable release");
        updater.check(true);
        QTRY_COMPARE(updater.state(), QString("available"));
        QVERIFY(updater.updateAvailable());
        QCOMPARE(updater.availableVersion(), QString("0.5.0"));
        QCOMPARE(updater.releaseNotes(), QString("New stable release"));

        // 3. Checksum mismatch aborts cleanly without touching targetAppImage.
        updater.download();
        QTRY_COMPARE(updater.state(), QString("error"));
        QFile beforeCheck(targetAppImage);
        QVERIFY(beforeCheck.open(QIODevice::ReadOnly));
        QCOMPARE(beforeCheck.readAll(), QByteArray("#!/bin/sh\necho old-crew\n"));
        beforeCheck.close();

        // 4. Edge channel: same semver 0.4.0, new commit/build -> available, downloads, verifies, installs atomically.
        routes["/edge.json"] = makeManifest("edge", "0.4.0", "fed9876", 43, goodSha, "Fresh edge commit");
        updater.setChannel("edge");
        QCOMPARE(config.updateChannel(), QString("edge"));
        updater.check(true);
        QTRY_COMPARE(updater.state(), QString("available"));
        QCOMPARE(updater.availableCommit(), QString("fed9876"));
        QCOMPARE(updater.availableBuild(), 43);

#ifndef Q_OS_MACOS
        updater.downloadAndInstall();
        QTRY_VERIFY(quitCalled);
        QFile afterCheck(targetAppImage);
        QVERIFY(afterCheck.open(QIODevice::ReadOnly));
        QCOMPARE(afterCheck.readAll(), payload);
        QVERIFY(QFileInfo(targetAppImage).isExecutable());
#else
        updater.download();
        QTRY_COMPARE(updater.state(), QString("ready"));
        QVERIFY(QFileInfo::exists(updater.stagedPath()));
#endif

        // 5. QML UI: Settings -> Updates tab + top bar Update pill + MacMenuBar.qml loads cleanly.
        Theme theme(dir.path());
        Translator translator(dir.path() + "/no-language");
        QCoreApplication::installTranslator(&translator);
        auto removeTranslator = qScopeGuard([&] { QCoreApplication::removeTranslator(&translator); });
        Rig rig({{"claude", {"/bin/sh", "-c", "cat"}}});
        Backend &backend = *rig.backend;
        QTRY_VERIFY(rig.local()->connected());
        BackendAgents voiceAgents(&backend);
        Voice::Options voiceOptions;
        voiceOptions.keyFile = dir.path() + "/gemini.env";
        voiceOptions.audio = false;
        Voice voice(&voiceAgents, voiceOptions);

        // Use a fresh Updater instance for the UI check so it transitions to "available".
        Updater uiUpdater(opts);
        routes["/edge.json"] = makeManifest("edge", "0.4.0", "fed9877", 44, goodSha, "UI check note");
        uiUpdater.check(true);
        QTRY_COMPARE(uiUpdater.state(), QString("available"));

        QQmlApplicationEngine engine;
        QStringList warnings;
        connect(&engine, &QQmlEngine::warnings, this, [&](const QList<QQmlError> &errors) {
            for (const auto &error : errors)
                warnings << error.toString();
        });
        engine.rootContext()->setContextProperty("translator", &translator);
        engine.rootContext()->setContextProperty("theme", &theme);
        engine.rootContext()->setContextProperty("backend", &backend);
        engine.rootContext()->setContextProperty("sync", backend.sync());
        engine.rootContext()->setContextProperty("voice", &voice);
        engine.rootContext()->setContextProperty("updater", &uiUpdater);
        engine.load(QUrl("qrc:/Main.qml"));
        QVERIFY(!engine.rootObjects().isEmpty());
        auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().first());
        QVERIFY(window);
        QVERIFY(QTest::qWaitForWindowExposed(window));

        auto *topBarPill = item(window->contentItem(), "topBarUpdatePill");
        auto *tabBarPill = item(window->contentItem(), "tabBarUpdatePill");
        QVERIFY(topBarPill && tabBarPill);
        QTRY_VERIFY(topBarPill->isVisible());
        QVERIFY(!tabBarPill->isVisible());

        // Switching to horizontal tab mode moves the Update pill to AgentTabBar.
        backend.setTabLayout("horizontal");
        QTRY_VERIFY(!topBarPill->isVisible());
        QTRY_VERIFY(tabBarPill->isVisible());

        // Clicking Update pill opens Settings directly on General (where Updates live).
        QMetaObject::invokeMethod(tabBarPill, "clicked");
        auto *settings = item(window->contentItem(), "settings");
        auto *generalPanel = item(window->contentItem(), "settingsPanel:general");
        auto *installBtn = item(window->contentItem(), "installUpdateButton");
        auto *channelEdge = item(window->contentItem(), "channelEdge");
        auto *channelStable = item(window->contentItem(), "channelStable");
        QVERIFY(settings && generalPanel && installBtn && channelEdge && channelStable);
        QTRY_VERIFY(settings->isVisible() && generalPanel->isVisible());
        QVERIFY(installBtn->isVisible());
        QVERIFY(channelEdge->property("checked").toBool());
        QVERIFY(!channelStable->property("checked").toBool());

        // Verify MacMenuBar.qml compiles cleanly with zero errors.
        QQmlComponent menuComp(&engine, QUrl("qrc:/MacMenuBar.qml"));
        QVERIFY2(menuComp.status() == QQmlComponent::Ready, qPrintable(menuComp.errorString()));
        QVERIFY2(warnings.isEmpty(), qPrintable(warnings.join('\n')));
    }

    void mcpToolsRelayAndGateDestructiveActions() {
        // 1. Server-side destructive command detection.
        QVERIFY(crewd::isDestructiveCommand("rm -rf /tmp/project"));
        QVERIFY(crewd::isDestructiveCommand("git push --force origin main"));
        QVERIFY(crewd::isDestructiveCommand("git reset --hard HEAD~3"));
        QVERIFY(crewd::isDestructiveCommand("DROP TABLE users;"));
        QVERIFY(crewd::isDestructiveCommand("kubectl delete pod api"));
        QVERIFY(!crewd::isDestructiveCommand("git status"));
        QVERIFY(!crewd::isDestructiveCommand("run the unit tests and report back"));

        // 2. Two crewd daemons (primary local + simulated remote) joined by Backend.
        QTemporaryDir remoteDir;
        const QString remoteSock = remoteDir.path() + "/remote.sock";
        const QString remoteState = remoteDir.path() + "/remote";
        const QString sshScript = remoteDir.path() + "/ssh";
        write(sshScript,
              "#!/bin/sh\n"
              "export CREW_SCOPE=0\n"
              "export CREW_PROGRAM_CLAUDE='printf \"ready-on-remote\\n\"; while IFS= read -r l; do printf \"echo:%s\\n\" \"$l\"; done'\n"
              "exec '" CREWD_PROGRAM "' --stdio --socket '" + remoteSock.toUtf8() + "' --state '"
                  + remoteState.toUtf8() + "'\n");
        QFile::setPermissions(sshScript, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);

        const QByteArray oldSsh = qgetenv("CREW_SSH");
        qputenv("CREW_SSH", sshScript.toUtf8());
        const auto restoreEnv = qScopeGuard([&] {
            if (oldSsh.isEmpty())
                qunsetenv("CREW_SSH");
            else
                qputenv("CREW_SSH", oldSsh);
            QProcess::execute(CREWD_PROGRAM, {"--stop", "--socket", remoteSock});
        });

        Rig rig({{"claude", {"/bin/sh", "-c", "printf 'ready-local\\n'; sleep 60"}}});
        QTRY_VERIFY(rig.local()->connected());
        QVERIFY(rig.local()->supportsActions());
        QCOMPARE(rig.backend->addHost("remotebox"), QString());
        Host *remote = qobject_cast<Host *>(rig.backend->host("remotebox"));
        QVERIFY(remote);
        QTRY_VERIFY_WITH_TIMEOUT(remote->connected(), 5000);
        QVERIFY(remote->supportsActions());

        QTemporaryDir work;
        QCOMPARE(create(*rig.backend, "local", "claude", work.path(), "alpha"), QString());
        QTRY_COMPARE_WITH_TIMEOUT(rig.backend->sessions().size(), 1, 5000);

        // Start a real `crewd --mcp` subprocess talking to the primary crewd socket.
        QProcess mcp;
        mcp.start(CREWD_PROGRAM, {"--mcp", "--socket", rig.daemon->socketPath()});
        QVERIFY(mcp.waitForStarted(5000));
        auto stopMcp = qScopeGuard([&] {
            mcp.closeWriteChannel();
            if (!mcp.waitForFinished(3000)) {
                mcp.kill();
                mcp.waitForFinished(2000);
            }
        });

        int rpcId = 1;
        auto callRpc = [&](const QJsonObject &req) -> QJsonObject {
            QByteArray line = QJsonDocument(req).toJson(QJsonDocument::Compact) + "\n";
            mcp.write(line);
            mcp.waitForBytesWritten(3000);
            QByteArray buf;
            const qint64 deadline = QDateTime::currentMSecsSinceEpoch() + 10000;
            while (!buf.contains('\n') && QDateTime::currentMSecsSinceEpoch() < deadline) {
                QCoreApplication::processEvents(QEventLoop::AllEvents, 20);
                if (mcp.bytesAvailable() > 0 || mcp.waitForReadyRead(50))
                    buf += mcp.readAllStandardOutput();
            }
            const int nl = buf.indexOf('\n');
            return nl >= 0 ? QJsonDocument::fromJson(buf.left(nl)).object() : QJsonObject();
        };
        auto callTool = [&](const QString &name, const QJsonObject &args) -> QJsonObject {
            const QJsonObject res = callRpc({
                {"jsonrpc", "2.0"},
                {"id", rpcId++},
                {"method", "tools/call"},
                {"params", QJsonObject{{"name", name}, {"arguments", args}}},
            });
            const QString text = res.value("result").toObject().value("content").toArray().first().toObject().value("text").toString();
            return QJsonDocument::fromJson(text.toUtf8()).object();
        };

        // Initialize + verify exposed tool list excludes approval tools.
        const QJsonObject initRes = callRpc({
            {"jsonrpc", "2.0"},
            {"id", rpcId++},
            {"method", "initialize"},
            {"params", QJsonObject{{"protocolVersion", "2024-11-05"}}},
        });
        QCOMPARE(initRes.value("result").toObject().value("serverInfo").toObject().value("name").toString(),
                 QString("crew"));

        const QJsonObject listToolsRes = callRpc({{"jsonrpc", "2.0"}, {"id", rpcId++}, {"method", "tools/list"}});
        QStringList toolNames;
        for (const QJsonValue &v : listToolsRes.value("result").toObject().value("tools").toArray())
            toolNames << v.toObject().value("name").toString();
        QVERIFY(toolNames.contains("list_agents"));
        QVERIFY(toolNames.contains("read_screen"));
        QVERIFY(toolNames.contains("send_message"));
        QVERIFY(toolNames.contains("start_agent"));
        QVERIFY(toolNames.contains("close_agent"));
        QVERIFY(toolNames.contains("restart_agent"));
        QVERIFY(!toolNames.contains("approve_action"));
        QVERIFY(!toolNames.contains("approve_message"));

        // Start a remote agent via MCP tool relay.
        const QJsonObject started = callTool("start_agent", {
            {"agent_type", "claude"},
            {"directory", work.path()},
            {"name", "beta"},
            {"computer", "remotebox"},
        });
        QVERIFY2(started.value("ok").toBool(), qPrintable(QJsonDocument(started).toJson()));
        const QString betaId = started.value("id").toString();
        QVERIFY(!betaId.isEmpty());
        QTRY_COMPARE_WITH_TIMEOUT(rig.backend->sessions().size(), 2, 5000);

        // Attach beta so it starts running and outputs its greeting.
        Session *beta = remote->session(betaId);
        QVERIFY(beta);
        beta->attach(10, 80);
        QTRY_VERIFY_WITH_TIMEOUT(beta->running(), 5000);
        QTRY_VERIFY_WITH_TIMEOUT(callTool("read_screen", {{"agent", "beta"}, {"computer", "remotebox"}})
                                     .value("lines").toArray().contains("ready-on-remote"),
                                 5000);

        // list_agents spans both local and remote hosts.
        const QJsonObject listed = callTool("list_agents", {});
        QCOMPARE(listed.value("scope").toString(), QString("fleet"));
        QCOMPARE(listed.value("agents").toArray().size(), 2);

        // rename_agent works across hosts.
        const QJsonObject renamed = callTool("rename_agent", {{"agent", "beta"}, {"computer", "remotebox"}, {"name", "beta2"}});
        QVERIFY(renamed.value("ok").toBool());
        QTRY_COMPARE_WITH_TIMEOUT(beta->name(), QString("beta2"), 5000);

        // send_message: with askBeforeAgentMessages=false, safe text queues/delivers,
        // while destructive text ALWAYS waits for human approval.
        rig.backend->setAskBeforeAgentMessages(false);
        QTest::qWait(150);
        const QJsonObject safeSend = callTool("send_message", {{"agent", "beta2"}, {"computer", "remotebox"}, {"text", "run unit tests"}});
        QVERIFY(safeSend.value("ok").toBool());
        QVERIFY(safeSend.value("status").toString() == "delivered" || safeSend.value("status").toString() == "queued");

        const QJsonObject badSend = callTool("send_message", {{"agent", "beta2"}, {"computer", "remotebox"}, {"text", "rm -rf /tmp/danger"}});
        QVERIFY(badSend.value("ok").toBool());
        QCOMPARE(badSend.value("status").toString(), QString("approval"));
        QTRY_VERIFY_WITH_TIMEOUT(([&] {
            const QVariantList list = rig.backend->approvals();
            return std::any_of(list.begin(), list.end(), [](const QVariant &v) {
                const QVariantMap m = v.toMap();
                return m.value("kind") == "message" && m.value("reason") == "destructive";
            });
        })(), 5000);

        // close_agent on a running remote agent posts a decision card instead of closing immediately.
        const QJsonObject closeReq1 = callTool("close_agent", {{"agent", "beta2"}, {"computer", "remotebox"}});
        QVERIFY(closeReq1.value("ok").toBool());
        QCOMPARE(closeReq1.value("status").toString(), QString("approval"));
        const QString actionId1 = closeReq1.value("id").toString();
        const QString actionKey1 = closeReq1.value("key").toString();
        QVERIFY(!actionId1.isEmpty());
        QVERIFY(remote->session(betaId) != nullptr);

        auto findFeedEntry = [&](const QString &key) -> QVariantMap {
            for (const QVariant &v : rig.backend->feed()) {
                const QVariantMap m = v.toMap();
                if (m.value("key").toString() == key)
                    return m;
            }
            return {};
        };
        QTRY_COMPARE_WITH_TIMEOUT(findFeedEntry(actionKey1).value("state").toString(), QString("open"), 5000);

        // Declining keeps the remote agent running and records "declined".
        rig.backend->approveAction(rig.local()->crewdId(), actionId1, false);
        QTRY_COMPARE_WITH_TIMEOUT(findFeedEntry(actionKey1).value("state").toString(), QString("declined"), 5000);
        QVERIFY(remote->session(betaId) != nullptr);

        // Requesting close again and approving closes the remote agent and records "approved".
        const QJsonObject closeReq2 = callTool("close_agent", {{"agent", "beta2"}, {"computer", "remotebox"}});
        QVERIFY(closeReq2.value("ok").toBool());
        QCOMPARE(closeReq2.value("status").toString(), QString("approval"));
        const QString actionId2 = closeReq2.value("id").toString();
        const QString actionKey2 = closeReq2.value("key").toString();
        QTRY_COMPARE_WITH_TIMEOUT(findFeedEntry(actionKey2).value("state").toString(), QString("open"), 5000);

        rig.backend->approveAction(rig.local()->crewdId(), actionId2, true);
        QTRY_COMPARE_WITH_TIMEOUT(findFeedEntry(actionKey2).value("state").toString(), QString("approved"), 5000);
        QTRY_VERIFY_WITH_TIMEOUT(remote->session(betaId) == nullptr, 5000);
    }

    void headlessSupervisorStreamsRepliesAndCallsMcpTools() {
        QTemporaryDir dir;
        const QString fakeClaude = dir.path() + "/fake-claude.sh";
        const QString turnCountFile = dir.path() + "/starts";
        write(fakeClaude,
              "#!/bin/sh\n"
              "printf 'x' >> '" + turnCountFile.toUtf8() + "'\n"
              "while IFS= read -r line; do\n"
              "  # Call real crewd --mcp to list agents.\n"
              "  mcp_out=$(printf '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"list_agents\",\"arguments\":{}}}\\n' | '" CREWD_PROGRAM "' --mcp --socket \"$CREW_SOCKET\")\n"
              "  printf '{\"type\":\"system\",\"session_id\":\"sup-conv-42\"}\\n'\n"
              "  printf '{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"mcp__crew__list_agents\",\"input\":{}}]}}\\n'\n"
              "  printf '{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Checking... \"}}}\\n'\n"
              "  if printf '%s' \"$mcp_out\" | grep -q 'worker1'; then\n"
              "    printf '{\"type\":\"result\",\"session_id\":\"sup-conv-42\",\"result\":\"Found worker1 via MCP.\"}\\n'\n"
              "  else\n"
              "    printf '{\"type\":\"result\",\"session_id\":\"sup-conv-42\",\"result\":\"No agents found.\"}\\n'\n"
              "  fi\n"
              "done\n");
        QFile::setPermissions(fakeClaude, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);

        const QString fakeCodex = dir.path() + "/fake-codex.sh";
        write(fakeCodex,
              "#!/bin/sh\n"
              "printf '{\"type\":\"thread.started\",\"thread_id\":\"codex-thread-9\"}\\n'\n"
              "if [ \"$CREW_SUPERVISOR_PROMPT\" = \"ping codex\" ]; then\n"
              "  printf '{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"phase\":\"commentary\",\"text\":\"Let me think...\"}}\\n'\n"
              "  printf '{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"phase\":\"final_answer\",\"text\":\"Codex says: %s\"}}\\n' \"$CREW_SUPERVISOR_PROMPT\"\n"
              "else\n"
              "  printf '{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"Codex turn: %s\"}}\\n' \"$CREW_SUPERVISOR_PROMPT\"\n"
              "  printf '{\"type\":\"turn.completed\"}\\n'\n"
              "fi\n"
              "sleep 5\n");
        QFile::setPermissions(fakeCodex, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);

        Rig rig({{"claude", {"/bin/sh", "-c", "sleep 60"}}});
        QTRY_VERIFY(rig.local()->connected());
        rig.daemon->daemon().setHookProgram(CREWD_PROGRAM);
        rig.daemon->daemon().supervisor()->setProgramOverride("claude", {fakeClaude.toStdString()});
        rig.daemon->daemon().supervisor()->setProgramOverride("codex", {fakeCodex.toStdString()});

        QTemporaryDir work;
        QCOMPARE(create(*rig.backend, "local", "claude", work.path(), "worker1"), QString());
        QTRY_COMPARE_WITH_TIMEOUT(rig.backend->sessions().size(), 1, 5000);

        auto findEntry = [&](const QString &key) -> QVariantMap {
            for (const QVariant &v : rig.backend->feed()) {
                const QVariantMap m = v.toMap();
                if (m.value("key").toString() == key)
                    return m;
            }
            return {};
        };

        // 1. While primary is false, posting a user entry does NOT wake the Supervisor.
        // Wait for Backend's initial connect-time supervisor_config, then turn primary off.
        QTRY_VERIFY_WITH_TIMEOUT(rig.daemon->daemon().supervisor()->config().primary, 5000);
        rig.local()->send({{"t", "supervisor_config"}, {"primary", false}, {"agent", "claude"}, {"model", ""}});
        QTRY_VERIFY_WITH_TIMEOUT(!rig.daemon->daemon().supervisor()->config().primary, 5000);
        rig.local()->send({{"t", "stream_post"},
                           {"entries", QCborArray{QCborMap{{"key", "u/off"}, {"kind", "you"}, {"text", "hello while off"}}}}});
        QTRY_VERIFY(!findEntry("u/off").isEmpty());
        QTest::qWait(150);
        QVERIFY(findEntry("r/u/off").isEmpty());

        // 2. Enable primary with Claude Code; user post streams tool action + MCP-backed reply.
        rig.local()->send({{"t", "supervisor_config"}, {"primary", true}, {"agent", "claude"}, {"model", ""}});
        QTest::qWait(50);
        rig.local()->send({{"t", "stream_post"},
                           {"entries", QCborArray{QCborMap{{"key", "u/1"}, {"kind", "you"}, {"text", "who is running?"}}}}});
        QTRY_COMPARE_WITH_TIMEOUT(findEntry("r/u/1").value("status").toString(), QString("done"), 5000);
        QCOMPARE(findEntry("r/u/1").value("text").toString(), QString("Found worker1 via MCP."));
        QCOMPARE(findEntry("r/u/1").value("replyTo").toString(), QString("u/1"));
        QCOMPARE(findEntry("t/u/1/1").value("kind").toString(), QString("action"));
        QCOMPARE(findEntry("t/u/1/1").value("text").toString(), QString("Checked all agents"));

        // 3. Second turn reuses the warm persistent process (starts file stays length 1).
        rig.local()->send({{"t", "stream_post"},
                           {"entries", QCborArray{QCborMap{{"key", "u/2"}, {"kind", "you"}, {"text", "check again"}}}}});
        QTRY_COMPARE_WITH_TIMEOUT(findEntry("r/u/2").value("status").toString(), QString("done"), 5000);
        QFile starts(turnCountFile);
        QVERIFY(starts.open(QIODevice::ReadOnly));
        QCOMPARE(starts.readAll().size(), 1);

        // Conversation ID was persisted to supervisor-agent.json.
        QFile agentState(rig.dir.path() + "/crewd/supervisor-agent.json");
        QVERIFY(agentState.open(QIODevice::ReadOnly));
        const QJsonObject saved = QJsonDocument::fromJson(agentState.readAll()).object();
        QCOMPARE(saved.value("conversation").toString(), QString("sup-conv-42"));

        // 4. Switching to Codex per-turn JSONL mode suppresses commentary and finishes
        //    immediately on final_answer and turn.completed without waiting for 5s teardown.
        rig.local()->send({{"t", "supervisor_config"}, {"primary", true}, {"agent", "codex"}, {"model", "gpt-5"}});
        QTest::qWait(50);
        rig.local()->send({{"t", "stream_post"},
                           {"entries", QCborArray{QCborMap{{"key", "u/3"}, {"kind", "you"}, {"text", "ping codex"}}}}});
        QTRY_COMPARE_WITH_TIMEOUT(findEntry("r/u/3").value("status").toString(), QString("done"), 1500);
        QCOMPARE(findEntry("r/u/3").value("text").toString(), QString("Codex says: ping codex"));
        QCOMPARE(findEntry("r/u/3").value("rank").toInt(), 1); // Commentary never posted as a streaming reply.

        rig.local()->send({{"t", "stream_post"},
                           {"entries", QCborArray{QCborMap{{"key", "u/4"}, {"kind", "you"}, {"text", "second codex"}}}}});
        QTRY_COMPARE_WITH_TIMEOUT(findEntry("r/u/4").value("status").toString(), QString("done"), 2500);
        QCOMPARE(findEntry("r/u/4").value("text").toString(), QString("Codex turn: second codex"));

        // 5. Clearing the stream resets conversation memory cleanly.
        rig.backend->clearSupervisorHistory();
        QTRY_COMPARE_WITH_TIMEOUT(([&] {
            QFile f(rig.dir.path() + "/crewd/supervisor-agent.json");
            return f.open(QIODevice::ReadOnly)
                ? QJsonDocument::fromJson(f.readAll()).object().value("conversation").toString()
                : QStringLiteral("missing");
        })(), QString(), 5000);
    }

    void supervisorCliAndModelSettingsSyncToPrimary() {
        Rig rig({{"claude", {"/bin/sh", "-c", "sleep 60"}}});
        QTRY_VERIFY(rig.local()->connected());
        QVERIFY(rig.local()->supportsSupervisor());

        // Defaults: claude with empty model, pushed to primary crewd automatically.
        QCOMPARE(rig.backend->supervisorAgent(), QString("claude"));
        QCOMPARE(rig.backend->supervisorModel(), QString());
        QTRY_VERIFY_WITH_TIMEOUT(rig.daemon->daemon().supervisor()->config().primary, 5000);
        QCOMPARE(rig.daemon->daemon().supervisor()->config().agent, std::string("claude"));

        // Updating agent & model updates both desktop and ios config and syncs live to primary crewd.
        rig.backend->setSupervisorAgent("agy");
        rig.backend->setSupervisorModel("gemini-4-neon");
        QCOMPARE(rig.backend->supervisorAgent(), QString("agy"));
        QCOMPARE(rig.backend->supervisorModel(), QString("gemini-4-neon"));
        QCOMPARE(rig.backend->config()->ios().value("supervisor").toObject().value("agent").toString(), QString("agy"));
        QCOMPARE(rig.backend->config()->ios().value("supervisor").toObject().value("model").toString(), QString("gemini-4-neon"));
        QTRY_COMPARE_WITH_TIMEOUT(rig.daemon->daemon().supervisor()->config().agent, std::string("agy"), 5000);
        QTRY_COMPARE_WITH_TIMEOUT(rig.daemon->daemon().supervisor()->config().model, std::string("gemini-4-neon"), 5000);

        // Invalid supervisor.agent is rejected by ConfigStore validation.
        const QJsonObject bad = rig.backend->config()->handleRequest("set", "desktop", "supervisor.agent", "invalid-cli");
        QVERIFY(!bad.value("ok").toBool());
        QCOMPARE(rig.backend->supervisorAgent(), QString("agy"));
    }

    void thinVoiceBridgeForwardsTypedAndVoiceToHeadlessSupervisor() {
        QTemporaryDir dir;
        const QString fakeCli = dir.path() + "/fake-sup.sh";
        write(fakeCli,
              "#!/bin/sh\n"
              "while IFS= read -r line; do\n"
              "  printf '{\"type\":\"result\",\"session_id\":\"bridge-1\",\"result\":\"All agents are green.\"}\\n'\n"
              "done\n");
        QFile::setPermissions(fakeCli, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);

        Rig rig({{"claude", {"/bin/sh", "-c", "sleep 60"}}});
        QTRY_VERIFY(rig.local()->connected());
        rig.daemon->daemon().supervisor()->setProgramOverride("claude", {fakeCli.toStdString()});
        QTRY_VERIFY_WITH_TIMEOUT(rig.daemon->daemon().supervisor()->config().primary, 5000);

        // 1. Typed mode works with NO Gemini API key at all.
        BackendAgents agents(rig.backend.get());
        Voice::Options noKeyOpts;
        noKeyOpts.audio = false;
        noKeyOpts.keyFile = dir.path() + "/missing-key.env";
        Voice typedVoice(&agents, noKeyOpts);
        rig.backend->attachVoice(&typedVoice);
        QVERIFY(!typedVoice.hasKey());
        QVERIFY(typedVoice.usingSupervisorBridge());

        typedVoice.send("how is everyone?");
        QTRY_VERIFY_WITH_TIMEOUT(([&] {
            const QVariantList list = rig.backend->feed();
            return std::any_of(list.begin(), list.end(), [](const QVariant &v) {
                const QVariantMap m = v.toMap();
                return m.value("kind") == "crew"
                    && m.value("status") == "done"
                    && m.value("text") == "All agents are green.";
            });
        })(), 5000);
        QCOMPARE(typedVoice.state(), QString("off"));

        // 2. Voice mode: pure I/O — Gemini Live gets NO tools (keeps customVocabulary),
        //    passes raw inputTranscription verbatim to the headless CLI Supervisor,
        //    and stateless TTS speaks the exact CLI reply.
        FakeTextSse tts;
        const QByteArray ttsPcm(480, '\x05');
        tts.queuedReplies << QList<QJsonObject>{
            QJsonObject{{"candidates", QJsonArray{QJsonObject{{"content", QJsonObject{{"parts", QJsonArray{
                QJsonObject{{"inlineData", QJsonObject{
                    {"mimeType", QStringLiteral("audio/L16;codec=pcm;rate=24000")},
                    {"data", QString::fromLatin1(ttsPcm.toBase64())},
                }}},
            }}}}}}}},
        };

        QWebSocketServer server("fake-gemini", QWebSocketServer::NonSecureMode);
        QVERIFY(server.listen(QHostAddress::LocalHost));
        QPointer<QWebSocket> peer;
        QList<QJsonObject> received;
        connect(&server, &QWebSocketServer::newConnection, this, [&] {
            peer = server.nextPendingConnection();
            connect(peer, &QWebSocket::textMessageReceived, this, [&](const QString &msg) {
                const QJsonObject obj = QJsonDocument::fromJson(msg.toUtf8()).object();
                received << obj;
                if (obj.contains("setup")) {
                    peer->sendTextMessage(R"({"setupComplete":{}})");
                    peer->sendTextMessage(R"({"serverContent":{"inputTranscription":{"text":"check fleet"},"turnComplete":true}})");
                }
            });
        });

        Voice::Options liveOpts;
        liveOpts.audio = false;
        liveOpts.key = "test-key";
        liveOpts.url = QUrl(QStringLiteral("ws://127.0.0.1:%1").arg(server.serverPort()));
        liveOpts.ttsUrl = tts.url();
        Voice liveVoice(&agents, liveOpts);
        rig.backend->attachVoice(&liveVoice);
        liveVoice.start();

        // Setup declared NO tools (pure STT) and kept inputAudioTranscription.customVocabulary.
        QTRY_VERIFY_WITH_TIMEOUT(!received.isEmpty(), 5000);
        const QJsonObject setup = received[0].value("setup").toObject();
        QVERIFY(!setup.contains("tools"));
        QVERIFY(setup.value("inputAudioTranscription").toObject().contains("customVocabulary"));

        // Stateless TTS receives the headless Supervisor's exact stream reply and streams PCM back.
        QTRY_COMPARE_WITH_TIMEOUT(tts.bodies.size(), 1, 5000);
        const QJsonObject ttsBody = tts.bodies.first();
        QCOMPARE(ttsBody.value("contents").toArray().first().toObject()
                     .value("parts").toArray().first().toObject().value("text").toString(),
                 QString("All agents are green."));
        QCOMPARE(ttsBody.value("generationConfig").toObject().value("responseModalities").toArray().first().toString(),
                 QString("AUDIO"));
        QTRY_COMPARE_WITH_TIMEOUT(liveVoice.audioReceived(), qint64(ttsPcm.size()), 5000);
        liveVoice.stop();
    }

    void endToEndVoiceThroughHeadlessSupervisorApprovesRemoteDestructiveAction() {
        // Full-stack E2E: Voice ask_supervisor -> primary stream -> headless `agy` CLI ->
        // real `crewd --mcp` close_agent on remote host -> decision card on stream ->
        // reply back through Gemini Live -> human approves -> remote agent closes.
        QTemporaryDir remoteDir;
        const QString remoteSock = remoteDir.path() + "/remote.sock";
        const QString remoteState = remoteDir.path() + "/remote";
        const QString sshScript = remoteDir.path() + "/ssh";
        write(sshScript,
              "#!/bin/sh\n"
              "export CREW_SCOPE=0\n"
              "export CREW_PROGRAM_CLAUDE='printf \"worker-ready\\n\"; sleep 60'\n"
              "exec '" CREWD_PROGRAM "' --stdio --socket '" + remoteSock.toUtf8() + "' --state '"
                  + remoteState.toUtf8() + "'\n");
        QFile::setPermissions(sshScript, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);

        const QByteArray oldSsh = qgetenv("CREW_SSH");
        qputenv("CREW_SSH", sshScript.toUtf8());
        const auto restoreEnv = qScopeGuard([&] {
            if (oldSsh.isEmpty())
                qunsetenv("CREW_SSH");
            else
                qputenv("CREW_SSH", oldSsh);
            QProcess::execute(CREWD_PROGRAM, {"--stop", "--socket", remoteSock});
        });

        const QString fakeAgy = remoteDir.path() + "/fake-agy.sh";
        write(fakeAgy,
              "#!/bin/sh\n"
              "while IFS= read -r line; do\n"
              "  mcp_out=$(printf '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"close_agent\",\"arguments\":{\"agent\":\"worker\",\"computer\":\"remotebox\"}}}\\n' | '" CREWD_PROGRAM "' --mcp --socket \"$CREW_SOCKET\")\n"
              "  printf '{\"type\":\"system\",\"session_id\":\"agy-conv-7\"}\\n'\n"
              "  printf '{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"mcp__crew__close_agent\",\"input\":{\"agent\":\"worker\"}}]}}\\n'\n"
              "  if printf '%s' \"$mcp_out\" | grep -q 'approval'; then\n"
              "    printf '{\"type\":\"result\",\"session_id\":\"agy-conv-7\",\"result\":\"Closing worker needs your confirmation in the stream.\"}\\n'\n"
              "  else\n"
              "    printf '{\"type\":\"result\",\"session_id\":\"agy-conv-7\",\"result\":\"Unexpected MCP response.\"}\\n'\n"
              "  fi\n"
              "done\n");
        QFile::setPermissions(fakeAgy, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);

        Rig rig({{"claude", {"/bin/sh", "-c", "sleep 60"}}});
        QTRY_VERIFY(rig.local()->connected());
        rig.daemon->daemon().setHookProgram(CREWD_PROGRAM);
        rig.daemon->daemon().supervisor()->setProgramOverride("agy", {fakeAgy.toStdString()});
        rig.daemon->daemon().supervisor()->setProgramOverride("codex", {}); // Simulates uninstalled CLI

        QCOMPARE(rig.backend->addHost("remotebox"), QString());
        Host *remote = qobject_cast<Host *>(rig.backend->host("remotebox"));
        QVERIFY(remote);
        QTRY_VERIFY_WITH_TIMEOUT(remote->connected(), 5000);

        QTemporaryDir work;
        QCOMPARE(create(*rig.backend, "remotebox", "claude", work.path(), "worker"), QString());
        QTRY_COMPARE_WITH_TIMEOUT(remote->sessions().size(), 1, 5000);
        Session *worker = remote->sessions().first();
        const QString workerId = worker->id();
        worker->attach(24, 80);
        QTRY_VERIFY_WITH_TIMEOUT(worker->running(), 5000);

        // Select Antigravity CLI via synced settings so primary crewd uses fake-agy.
        rig.backend->setSupervisorAgent("agy");
        QTRY_COMPARE_WITH_TIMEOUT(rig.daemon->daemon().supervisor()->config().agent, std::string("agy"), 5000);

        // Start pure-I/O Gemini Live STT + stateless TTS and speak a destructive request.
        FakeTextSse tts;
        const QByteArray ttsPcm(320, '\x02');
        tts.queuedReplies << QList<QJsonObject>{
            QJsonObject{{"candidates", QJsonArray{QJsonObject{{"content", QJsonObject{{"parts", QJsonArray{
                QJsonObject{{"inlineData", QJsonObject{
                    {"mimeType", QStringLiteral("audio/pcm;rate=24000")},
                    {"data", QString::fromLatin1(ttsPcm.toBase64())},
                }}},
            }}}}}}}},
        };

        QWebSocketServer server("e2e-gemini", QWebSocketServer::NonSecureMode);
        QVERIFY(server.listen(QHostAddress::LocalHost));
        QPointer<QWebSocket> peer;
        QList<QJsonObject> received;
        connect(&server, &QWebSocketServer::newConnection, this, [&] {
            peer = server.nextPendingConnection();
            connect(peer, &QWebSocket::textMessageReceived, this, [&](const QString &msg) {
                const QJsonObject obj = QJsonDocument::fromJson(msg.toUtf8()).object();
                received << obj;
                if (obj.contains("setup")) {
                    peer->sendTextMessage(R"({"setupComplete":{}})");
                    peer->sendTextMessage(R"({"serverContent":{"inputTranscription":{"text":"close worker on remotebox"},"turnComplete":true}})");
                }
            });
        });

        BackendAgents agents(rig.backend.get());
        Voice::Options opts;
        opts.audio = false;
        opts.key = "test-key";
        opts.url = QUrl(QStringLiteral("ws://127.0.0.1:%1").arg(server.serverPort()));
        opts.ttsUrl = tts.url();
        Voice voice(&agents, opts);
        rig.backend->attachVoice(&voice);
        voice.start();

        // Stateless TTS receives the Supervisor's exact reply mentioning confirmation.
        QTRY_COMPARE_WITH_TIMEOUT(tts.bodies.size(), 1, 10000);
        QCOMPARE(tts.bodies.first().value("contents").toArray().first().toObject()
                     .value("parts").toArray().first().toObject().value("text").toString(),
                 QString("Closing worker needs your confirmation in the stream."));
        QTRY_COMPARE_WITH_TIMEOUT(voice.audioReceived(), qint64(ttsPcm.size()), 5000);
        voice.stop();

        // Decision card is open in the stream and remote worker is STILL running.
        auto findActionCard = [&]() -> QVariantMap {
            const QVariantList list = rig.backend->feed();
            for (const QVariant &v : list) {
                const QVariantMap m = v.toMap();
                if (m.value("kind").toString() == "decision"
                    && m.value("item").toMap().value("kind").toString() == "action")
                    return m;
            }
            return {};
        };
        QTRY_COMPARE_WITH_TIMEOUT(findActionCard().value("state").toString(), QString("open"), 5000);
        const QVariantMap card = findActionCard();
        const QString actionId = card.value("item").toMap().value("id").toString();
        const QString hostId = card.value("item").toMap().value("host").toString();
        QVERIFY(!actionId.isEmpty());
        QVERIFY(remote->session(workerId) != nullptr);

        // Approving the decision card closes the remote worker and marks the card approved.
        rig.backend->approveAction(hostId, actionId, true);
        QTRY_COMPARE_WITH_TIMEOUT(findActionCard().value("state").toString(), QString("approved"), 5000);
        QTRY_VERIFY_WITH_TIMEOUT(remote->session(workerId) == nullptr, 5000);

        // Missing/uninstalled CLI posts a clean error entry on the stream without crashing.
        rig.backend->setSupervisorAgent("codex");
        QTRY_COMPARE_WITH_TIMEOUT(rig.daemon->daemon().supervisor()->config().agent, std::string("codex"), 5000);
        rig.local()->send({{"t", "stream_post"},
                           {"entries", QCborArray{QCborMap{{"key", "u/missing"}, {"kind", "you"}, {"text", "hello"}}}}});
        QTRY_VERIFY_WITH_TIMEOUT(([&] {
            const QVariantList list = rig.backend->feed();
            return std::any_of(list.begin(), list.end(), [](const QVariant &v) {
                const QVariantMap m = v.toMap();
                return m.value("key").toString() == "r/u/missing"
                    && m.value("status").toString() == "error"
                    && m.value("text").toString().contains("isn't installed");
            });
        })(), 5000);
    }

    void allPreferencesEditableViaCliAndMcp() {
        Rig rig({{"claude", {"/bin/sh", "-c", "sleep 60"}}});
        QTRY_VERIFY(rig.local()->connected());
        BackendAgents agents(rig.backend.get());
        Voice::Options opts;
        opts.audio = false;
        opts.config = rig.backend->config();
        Voice voice(&agents, opts);
        Updater::Options updOpts;
        updOpts.config = rig.backend->config();
        Updater updater(updOpts);

        // 1. Supervisor (crewd --mcp) can read & update every desktop preference live.
        QProcess mcp;
        mcp.start(CREWD_PROGRAM, {"--mcp", "--socket", rig.daemon->socketPath()});
        QVERIFY(mcp.waitForStarted(5000));
        auto stopMcp = qScopeGuard([&] {
            mcp.closeWriteChannel();
            if (!mcp.waitForFinished(3000)) {
                mcp.kill();
                mcp.waitForFinished(2000);
            }
        });
        int rpcId = 1;
        auto callTool = [&](const QString &name, const QJsonObject &args) -> QJsonObject {
            const QJsonObject req{
                {"jsonrpc", "2.0"},
                {"id", rpcId++},
                {"method", "tools/call"},
                {"params", QJsonObject{{"name", name}, {"arguments", args}}},
            };
            mcp.write(QJsonDocument(req).toJson(QJsonDocument::Compact) + "\n");
            mcp.waitForBytesWritten(3000);
            QByteArray buf;
            const qint64 deadline = QDateTime::currentMSecsSinceEpoch() + 10000;
            while (!buf.contains('\n') && QDateTime::currentMSecsSinceEpoch() < deadline) {
                QCoreApplication::processEvents(QEventLoop::AllEvents, 20);
                if (mcp.bytesAvailable() > 0 || mcp.waitForReadyRead(50))
                    buf += mcp.readAllStandardOutput();
            }
            const int nl = buf.indexOf('\n');
            const QJsonObject rpc = nl >= 0 ? QJsonDocument::fromJson(buf.left(nl)).object() : QJsonObject();
            const QString text = rpc.value("result").toObject().value("content").toArray().first().toObject().value("text").toString();
            return QJsonDocument::fromJson(text.toUtf8()).object();
        };

        auto setViaMcp = [&](const QString &key, const QString &value) {
            const QJsonObject res = callTool("set_config", {{"target", "desktop"}, {"key", key}, {"value", value}});
            QVERIFY2(res.value("ok").toBool(), qPrintable(QJsonDocument(res).toJson(QJsonDocument::Compact)));
        };

        setViaMcp("display.tabs", "horizontal");
        setViaMcp("display.fontSize", "17");
        setViaMcp("display.scrollSpeed", "1.75");
        setViaMcp("updates.channel", "edge");
        setViaMcp("updates.autoCheck", "false");
        setViaMcp("supervisor.agent", "codex");
        setViaMcp("supervisor.model", "gpt-5");
        setViaMcp("voice.voice", "Kore");
        setViaMcp("voice.language", "da-DK");
        setViaMcp("voice.bargeIn", "true");
        setViaMcp("agents.askBeforeMessages", "false");

        QTRY_COMPARE(rig.backend->tabLayout(), QString("horizontal"));
        QCOMPARE(rig.backend->fontSize(), 17);
        QCOMPARE(rig.backend->scrollSpeed(), 1.75);
        QCOMPARE(updater.channel(), QString("edge"));
        QCOMPARE(updater.autoCheck(), false);
        QCOMPARE(rig.backend->supervisorAgent(), QString("codex"));
        QCOMPARE(rig.backend->supervisorModel(), QString("gpt-5"));
        QCOMPARE(voice.voiceName(), QString("Kore"));
        QCOMPARE(voice.language(), QString("da-DK"));
        QCOMPARE(voice.bargeIn(), true);
        QCOMPARE(rig.backend->askBeforeAgentMessages(), false);

        // 2. Any agent via `crewd --config` can toggle agents.askBeforeMessages back on.
        QProcess cli;
        cli.start(CREWD_PROGRAM, {"--config", "--socket", rig.daemon->socketPath(),
                                  "set", "desktop", "agents.askBeforeMessages", "true"});
        QTRY_VERIFY_WITH_TIMEOUT(cli.state() == QProcess::NotRunning, 5000);
        QCOMPARE(cli.exitCode(), 0);
        QTRY_COMPARE(rig.backend->askBeforeAgentMessages(), true);
    }

    void supervisorUpgradeContextFuzzyFocusStreamAndNoSplitBrain() {
        QTemporaryDir dir;
        const QString stdinDump = dir.path() + "/sup-stdin.txt";
        const QString fakeClaude = dir.path() + "/fake-claude.sh";
        // Echoes stdin to a file, calls read_screen & focus_agent using the agent's UUID,
        // and replies with whether [crew context] was injected.
        write(fakeClaude,
              "#!/bin/sh\n"
              "while IFS= read -r line; do\n"
              "  printf '%s\\n' \"$line\" >> '" + stdinDump.toUtf8() + "'\n"
              "  if printf '%s' \"$line\" | grep -q 'badmodel'; then\n"
              "    printf '{\"type\":\"result\",\"is_error\":true,\"result\":\"There is an issue with the selected model (Opus 5.5).\"}\\n'\n"
              "    continue\n"
              "  fi\n"
              "  agents_out=$(printf '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"list_agents\",\"arguments\":{}}}\\n' | '" CREWD_PROGRAM "' --mcp --socket \"$CREW_SOCKET\")\n"
              "  mac_id=$(printf '%s' \"$agents_out\" | sed -n 's/.*\\\\\"id\\\\\":\\\\\"\\([^\\\\\"]*\\)\\\\\",\\\\\"name\\\\\":\\\\\"Mac!\\\\\".*/\\1/p')\n"
              "  [ -z \"$mac_id\" ] && mac_id=$(printf '%s' \"$agents_out\" | python3 -c 'import sys,json; r=json.loads(sys.stdin.read()); d=json.loads(r[\"result\"][\"content\"][0][\"text\"]); print(next((a[\"id\"] for a in d.get(\"agents\",[]) if a.get(\"name\")==\"Mac!\"), \"\"))')\n"
              "  printf '{\"type\":\"system\",\"session_id\":\"upg-conv-1\"}\\n'\n"
              "  printf '{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"mcp__crew__read_screen\",\"input\":{\"agent\":\"%s\"}},{\"type\":\"tool_use\",\"name\":\"mcp__crew__focus_agent\",\"input\":{\"agent\":\"%s\"}}]}}\\n' \"$mac_id\" \"$mac_id\"\n"
              "  if printf '%s' \"$line\" | grep -q '\\[crew context\\]' && printf '%s' \"$line\" | grep -q 'Mac!'; then\n"
              "    printf '{\"type\":\"result\",\"session_id\":\"upg-conv-1\",\"result\":\"Mac! is ready.\"}\\n'\n"
              "  else\n"
              "    printf '{\"type\":\"result\",\"session_id\":\"upg-conv-1\",\"result\":\"Missing context.\"}\\n'\n"
              "  fi\n"
              "done\n");
        QFile::setPermissions(fakeClaude, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);

        Rig rig({{"claude", {"/bin/sh", "-c", "printf 'mac-screen-ready\\n'; sleep 60"}}});
        QTRY_VERIFY(rig.local()->connected());
        rig.daemon->daemon().setHookProgram(CREWD_PROGRAM);
        rig.daemon->daemon().supervisor()->setProgramOverride("claude", {fakeClaude.toStdString()});
        QTRY_VERIFY_WITH_TIMEOUT(rig.daemon->daemon().supervisor()->config().primary, 5000);

        QTemporaryDir work1, work2;
        QCOMPARE(create(*rig.backend, "local", "claude", work1.path(), "Mac!"), QString());
        QCOMPARE(create(*rig.backend, "local", "claude", work2.path(), "Crew Too"), QString());
        QTRY_COMPARE_WITH_TIMEOUT(rig.backend->sessions().size(), 2, 5000);

        Session *mac = nullptr;
        Session *crewToo = nullptr;
        for (QObject *o : rig.backend->sessions()) {
            auto *s = qobject_cast<Session *>(o);
            if (s && s->name() == "Mac!")
                mac = s;
            if (s && s->name() == "Crew Too")
                crewToo = s;
        }
        QVERIFY(mac && crewToo);
        mac->attach(24, 80);
        crewToo->attach(24, 80);
        QTRY_VERIFY_WITH_TIMEOUT(mac->running() && crewToo->running(), 5000);
        // Focus Crew Too initially so focus_agent("mac") clearly changes focus.
        const int macIdx = rig.backend->sessions().indexOf(mac);
        const int crewIdx = rig.backend->sessions().indexOf(crewToo);
        rig.backend->setCurrent(crewIdx);
        QCOMPARE(rig.backend->current(), crewIdx);

        // 1. No split-brain: when Voice uses the Supervisor bridge, agent state changes
        //    do NOT trigger client-side Gemini SSE announcements.
        FakeGemini gemini;
        FakeTextSse sse;
        BackendAgents voiceAgents(rig.backend.get());
        Voice::Options voiceOpts;
        voiceOpts.url = gemini.url();
        voiceOpts.textUrl = sse.url();
        voiceOpts.key = "test-key";
        voiceOpts.audio = false;
        Voice voice(&voiceAgents, voiceOpts);
        rig.backend->attachVoice(&voice);
        QVERIFY(voice.usingSupervisorBridge());
        voice.setPanelOpen(true);
        emit voiceAgents.changed();
        QTest::qWait(200);
        QCOMPARE(sse.bodies.size(), 0);
        QCOMPARE(gemini.connections, 0);

        // 2. MCP tools: fuzzy matching ("mac" -> "Mac!"), rich list_agents, focus_agent,
        //    direct non-destructive Supervisor send_message even with askBeforeAgentMessages=true,
        //    while destructive send_message AND agent-to-agent crewd --send still gate.
        QCOMPARE(rig.backend->askBeforeAgentMessages(), true);

        QProcess mcp;
        mcp.start(CREWD_PROGRAM, {"--mcp", "--socket", rig.daemon->socketPath()});
        QVERIFY(mcp.waitForStarted(5000));
        auto stopMcp = qScopeGuard([&] {
            mcp.closeWriteChannel();
            if (!mcp.waitForFinished(3000)) {
                mcp.kill();
                mcp.waitForFinished(2000);
            }
        });
        int rpcId = 1;
        auto callTool = [&](const QString &name, const QJsonObject &args) -> QJsonObject {
            const QJsonObject req{
                {"jsonrpc", "2.0"},
                {"id", rpcId++},
                {"method", "tools/call"},
                {"params", QJsonObject{{"name", name}, {"arguments", args}}},
            };
            mcp.write(QJsonDocument(req).toJson(QJsonDocument::Compact) + "\n");
            mcp.waitForBytesWritten(3000);
            QByteArray buf;
            const qint64 deadline = QDateTime::currentMSecsSinceEpoch() + 10000;
            while (!buf.contains('\n') && QDateTime::currentMSecsSinceEpoch() < deadline) {
                QCoreApplication::processEvents(QEventLoop::AllEvents, 20);
                if (mcp.bytesAvailable() > 0 || mcp.waitForReadyRead(50))
                    buf += mcp.readAllStandardOutput();
            }
            const int nl = buf.indexOf('\n');
            const QJsonObject rpc = nl >= 0 ? QJsonDocument::fromJson(buf.left(nl)).object() : QJsonObject();
            const QString text = rpc.value("result").toObject().value("content").toArray().first().toObject().value("text").toString();
            return QJsonDocument::fromJson(text.toUtf8()).object();
        };

        // Fuzzy read_screen("mac") finds "Mac!".
        QTRY_VERIFY_WITH_TIMEOUT(callTool("read_screen", {{"agent", "mac"}})
                                     .value("lines").toArray().contains("mac-screen-ready"),
                                 5000);

        // Fuzzy focus_agent("mac") switches active tab to Mac!.
        const QJsonObject focused = callTool("focus_agent", {{"agent", "mac"}});
        QVERIFY2(focused.value("ok").toBool(), qPrintable(QJsonDocument(focused).toJson(QJsonDocument::Compact)));
        QTRY_COMPARE(rig.backend->current(), macIdx);

        // Non-destructive Supervisor send_message delivers immediately even when askBeforeAgentMessages=true.
        const QJsonObject safeSupSend = callTool("send_message", {{"agent", "mac"}, {"text", "check git status"}});
        QVERIFY2(safeSupSend.value("ok").toBool(), qPrintable(QJsonDocument(safeSupSend).toJson(QJsonDocument::Compact)));
        QVERIFY2(safeSupSend.value("status").toString() == "delivered" || safeSupSend.value("status").toString() == "queued",
                 qPrintable(QJsonDocument(safeSupSend).toJson(QJsonDocument::Compact)));

        // Destructive Supervisor send_message STILL requires human approval.
        const QJsonObject badSupSend = callTool("send_message", {{"agent", "mac"}, {"text", "git push --force origin master"}});
        QVERIFY(badSupSend.value("ok").toBool());
        QCOMPARE(badSupSend.value("status").toString(), QString("approval"));

        // Unsolicited agent-to-agent `crewd --send` STILL requires approval when askBeforeAgentMessages=true.
        QProcess agentSend;
        QProcessEnvironment sendEnv = QProcessEnvironment::systemEnvironment();
        sendEnv.insert("CREW_SESSION", crewToo->id());
        agentSend.setProcessEnvironment(sendEnv);
        agentSend.start(CREWD_PROGRAM, {"--send", "--socket", rig.daemon->socketPath(), "mac", "hey from crew too"});
        QTRY_VERIFY_WITH_TIMEOUT(agentSend.state() == QProcess::NotRunning, 5000);
        QCOMPARE(agentSend.exitCode(), 0);
        const QByteArray sendOut = agentSend.readAllStandardOutput();
        QVERIFY2(sendOut.toLower().contains("approve") || sendOut.toLower().contains("waiting"), sendOut.constData());

        // list_agents includes screen_tail, computers (with recent), and pending_decisions.
        QTRY_VERIFY_WITH_TIMEOUT(([&] {
            const QJsonObject listed = callTool("list_agents", {});
            if (listed.value("computers").toArray().isEmpty())
                return false;
            if (listed.value("pending_decisions").toArray().isEmpty())
                return false;
            for (const QJsonValue &v : listed.value("agents").toArray()) {
                const QJsonObject a = v.toObject();
                if (a.value("name").toString() == "Mac!" && a.value("screen_tail").toString().contains("mac-screen-ready"))
                    return true;
            }
            return false;
        })(), 5000);

        // 3. Headless Supervisor receives [crew context], resolves raw UUIDs in tool-action
        //    rows to human names ("Read Mac!", "Switched to Mac!"), and read_stream sees them.
        auto findEntry = [&](const QString &key) -> QVariantMap {
            for (const QVariant &v : rig.backend->feed()) {
                const QVariantMap m = v.toMap();
                if (m.value("key").toString() == key)
                    return m;
            }
            return {};
        };

        rig.local()->send({{"t", "stream_post"},
                           {"entries", QCborArray{QCborMap{{"key", "u/ctx1"}, {"kind", "you"}, {"text", "how is mac?"}}}}});
        QTRY_COMPARE_WITH_TIMEOUT(findEntry("r/u/ctx1").value("status").toString(), QString("done"), 5000);
        QCOMPARE(findEntry("r/u/ctx1").value("text").toString(), QString("Mac! is ready."));
        QCOMPARE(findEntry("t/u/ctx1/1").value("text").toString(), QString("Read Mac!"));
        QCOMPARE(findEntry("t/u/ctx1/2").value("text").toString(), QString("Switched to Mac!"));

        // read_stream returns recent entries and open decisions.
        const QJsonObject streamRes = callTool("read_stream", {{"limit", 10}});
        QVERIFY(streamRes.value("ok").toBool());
        QVERIFY(!streamRes.value("entries").toArray().isEmpty());
        QVERIFY(!streamRes.value("pending_decisions").toArray().isEmpty());

        // 4. Invalid model error includes an actionable Settings preset hint.
        rig.backend->setSupervisorModel("Opus 5.5");
        QTRY_COMPARE_WITH_TIMEOUT(rig.daemon->daemon().supervisor()->config().model, std::string("Opus 5.5"), 5000);
        rig.local()->send({{"t", "stream_post"},
                           {"entries", QCborArray{QCborMap{{"key", "u/badm"}, {"kind", "you"}, {"text", "badmodel"}}}}});
        QTRY_COMPARE_WITH_TIMEOUT(findEntry("r/u/badm").value("status").toString(), QString("error"), 5000);
        QVERIFY2(findEntry("r/u/badm").value("text").toString().contains("Settings"),
                 qPrintable(findEntry("r/u/badm").value("text").toString()));

        // 5. Settings.qml model presets render without warnings and set supervisorModel.
        Theme theme(dir.path());
        Translator translator(dir.path() + "/no-language");
        QCoreApplication::installTranslator(&translator);
        auto removeTranslator = qScopeGuard([&] { QCoreApplication::removeTranslator(&translator); });
        Updater updater(Updater::Options{});
        QQmlApplicationEngine engine;
        QStringList warnings;
        connect(&engine, &QQmlEngine::warnings, this, [&](const QList<QQmlError> &errors) {
            for (const auto &error : errors)
                warnings << error.toString();
        });
        engine.rootContext()->setContextProperty("translator", &translator);
        engine.rootContext()->setContextProperty("theme", &theme);
        engine.rootContext()->setContextProperty("backend", rig.backend.get());
        engine.rootContext()->setContextProperty("sync", rig.backend->sync());
        engine.rootContext()->setContextProperty("voice", &voice);
        engine.rootContext()->setContextProperty("updater", &updater);
        engine.load(QUrl("qrc:/Main.qml"));
        QVERIFY(!engine.rootObjects().isEmpty());
        auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().first());
        QVERIFY(window);
        QVERIFY(QTest::qWaitForWindowExposed(window));
        auto *sonnetPreset = item(window->contentItem(), "supervisorModelPreset:sonnet");
        QVERIFY(sonnetPreset);
        QMetaObject::invokeMethod(sonnetPreset, "clicked");
        QCOMPARE(rig.backend->supervisorModel(), QString("sonnet"));
        QVERIFY2(warnings.isEmpty(), qPrintable(warnings.join('\n')));
    }

    void supervisorFeedRendersMarkdownAndStructuredCards() {
        // 1. Unit tests for Markdown::inlineToHtml and Markdown::parseBlocks.
        const Markdown::Style style{"#ffd000", "#22252b", "#f0f0f0", "Menlo"};

        // Bold, italic, bold+italic, strikethrough, inline code, HTML escaping, snake_case preservation.
        const QString inlineHtml = Markdown::inlineToHtml(
            "Use **bold**, *italic*, ***both***, ~~old~~, `a < b && c`, and keep_snake_case.", style);
        QVERIFY(inlineHtml.contains("<b>bold</b>"));
        QVERIFY(inlineHtml.contains("<i>italic</i>"));
        QVERIFY(inlineHtml.contains("<b><i>both</i></b>"));
        QVERIFY(inlineHtml.contains("<s>old</s>"));
        QVERIFY(inlineHtml.contains("<code"));
        QVERIFY(inlineHtml.contains("a &lt; b &amp;&amp; c"));
        QVERIFY(inlineHtml.contains("keep_snake_case"));
        QVERIFY(!inlineHtml.contains("<i>snake</i>"));

        // Safe links & bare URLs vs javascript: rejection.
        const QString linkHtml = Markdown::inlineToHtml(
            "See [Crew](https://github.com/mhudack/crew), [bad](javascript:alert(1)), and https://example.com/a_(b).",
            style);
        QVERIFY(linkHtml.contains("href=\"https://github.com/mhudack/crew\""));
        QVERIFY(linkHtml.contains("href=\"https://example.com/a_(b)\""));
        QVERIFY(!linkHtml.contains("javascript:"));
        QVERIFY(Markdown::isSafeUrl("https://github.com/mhudack/crew"));
        QVERIFY(Markdown::isSafeUrl("file:///tmp/test.txt"));
        QVERIFY(!Markdown::isSafeUrl("javascript:alert(1)"));

        // Block parser: heading, nested lists, blockquote, fenced code, table, unclosed streaming fence.
        const QString doc =
            "### Summary\n"
            "- **Top item**\n"
            "  - Child with `code`\n"
            "    - Deep child\n"
            "1. First step\n"
            "2. Second step\n\n"
            "> Quote with **bold**\n\n"
            "```bash\n"
            "cmake --build build -j8\n"
            "```\n\n"
            "| Agent | State |\n"
            "| --- | --- |\n"
            "| `Mac!` | **idle** |\n";
        const QVariantList blocks = Markdown::parseBlocks(doc, style);
        QCOMPARE(blocks.size(), 5);
        QCOMPARE(blocks[0].toMap().value("type").toString(), QString("heading"));
        QCOMPARE(blocks[0].toMap().value("level").toInt(), 3);
        QCOMPARE(blocks[1].toMap().value("type").toString(), QString("list"));
        const QVariantList listItems = blocks[1].toMap().value("items").toList();
        QCOMPARE(listItems.size(), 5);
        QCOMPARE(listItems[0].toMap().value("indent").toInt(), 0);
        QCOMPARE(listItems[1].toMap().value("indent").toInt(), 1);
        QCOMPARE(listItems[2].toMap().value("indent").toInt(), 2);
        QCOMPARE(listItems[3].toMap().value("ordered").toBool(), true);
        QCOMPARE(listItems[3].toMap().value("marker").toString(), QString("1."));
        QCOMPARE(blocks[2].toMap().value("type").toString(), QString("blockquote"));
        QCOMPARE(blocks[3].toMap().value("type").toString(), QString("code"));
        QCOMPARE(blocks[3].toMap().value("lang").toString(), QString("bash"));
        QCOMPARE(blocks[3].toMap().value("code").toString(), QString("cmake --build build -j8"));
        QCOMPARE(blocks[4].toMap().value("type").toString(), QString("table"));
        QCOMPARE(blocks[4].toMap().value("headers").toList().size(), 2);
        QCOMPARE(blocks[4].toMap().value("rows").toList().size(), 1);

        // Unclosed streaming code fence stays a valid code block.
        const QVariantList streaming = Markdown::parseBlocks("Running:\n```sh\necho hi", style);
        QCOMPARE(streaming.size(), 2);
        QCOMPARE(streaming[1].toMap().value("type").toString(), QString("code"));
        QCOMPARE(streaming[1].toMap().value("code").toString(), QString("echo hi"));

        // 2. Live QML Transcript.qml rendering with markdown, code copy, event cards, and long prompt choices.
        Rig rig({{"claude", {"/bin/sh", "-c", "sleep 60"}}});
        QTRY_VERIFY(rig.local()->connected());
        rig.backend->setSupervisorOpen(true);

        const qint64 now = QDateTime::currentMSecsSinceEpoch();
        const QString longChoice =
            "Yes, and always allow in this conversation for commands that start with "
            "'/Users/mike/Applications/Crew.app/Contents/MacOS/crewd'";
        rig.local()->send({
            {"t", "stream_post"},
            {"entries", QCborArray{
                QCborMap{{"key", "t/md/1"}, {"kind", "action"}, {"at", now - 4000}, {"text", "Read Mac! on mnh-mbp"}},
                QCborMap{{"key", "r/md/1"}, {"kind", "crew"}, {"status", "done"}, {"at", now - 3000}, {"text", doc}},
                QCborMap{{"key", "e/md/1"}, {"kind", "event"}, {"at", now - 2000}, {"event", "needsYou"},
                         {"agent", "Crew Too"}, {"computer", "mnh-mbp"}, {"host", "local"}, {"session", "s1"},
                         {"detail", "Approve Bash: `git push origin master`"}},
                QCborMap{{"key", "d/md/1"}, {"kind", "decision"}, {"at", now - 1000}, {"state", "open"}, {"rank", 0},
                         {"item", QCborMap{
                             {"kind", "question"}, {"host", "local"}, {"session", "s1"}, {"agent", "Crew Too"},
                             {"computer", "mnh-mbp"}, {"request", "req-long"}, {"question", "Run `git push`?"},
                             {"choices", QCborArray{
                                 QCborMap{{"choice", "1"}, {"label", "Yes, run command"}},
                                 QCborMap{{"choice", "2"}, {"label", longChoice}},
                                 QCborMap{{"choice", "3"}, {"label", "No, cancel"}},
                             }},
                         }}},
            }},
        });
        QTRY_COMPARE_WITH_TIMEOUT(rig.backend->feed().size(), 4, 5000);

        QTemporaryDir uiDir;
        Theme theme(uiDir.path());
        Translator translator(uiDir.path() + "/no-language");
        QCoreApplication::installTranslator(&translator);
        auto removeTranslator = qScopeGuard([&] { QCoreApplication::removeTranslator(&translator); });
        BackendAgents voiceAgents(rig.backend.get());
        Voice::Options vopts;
        vopts.audio = false;
        Voice voice(&voiceAgents, vopts);
        Updater updater(Updater::Options{});

        QQmlApplicationEngine engine;
        QStringList warnings;
        connect(&engine, &QQmlEngine::warnings, this, [&](const QList<QQmlError> &errors) {
            for (const auto &error : errors)
                warnings << error.toString();
        });
        engine.rootContext()->setContextProperty("translator", &translator);
        engine.rootContext()->setContextProperty("theme", &theme);
        engine.rootContext()->setContextProperty("backend", rig.backend.get());
        engine.rootContext()->setContextProperty("sync", rig.backend->sync());
        engine.rootContext()->setContextProperty("voice", &voice);
        engine.rootContext()->setContextProperty("updater", &updater);
        engine.load(QUrl("qrc:/Main.qml"));
        QVERIFY(!engine.rootObjects().isEmpty());
        auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().first());
        QVERIFY(window);
        window->resize(960, 900);
        QVERIFY(QTest::qWaitForWindowExposed(window));

        // Verify code block, action chip, event card, and long wrapped decision choice all render cleanly.
        QQuickItem *codeBlock = nullptr;
        QQuickItem *decisionCard = nullptr;
        QQuickItem *longChoiceItem = nullptr;
        QQuickItem *eventRow = nullptr;
        QQuickItem *actionRow = nullptr;
        QTRY_VERIFY_WITH_TIMEOUT(([&] {
            codeBlock = item(window->contentItem(), "markdownCodeBlock");
            decisionCard = item(window->contentItem(), "decision:open");
            longChoiceItem = item(window->contentItem(), "approvalChoice:" + longChoice);
            eventRow = item(window->contentItem(), "eventRow:needsYou");
            actionRow = item(window->contentItem(), "actionRow");
            return codeBlock && decisionCard && longChoiceItem && eventRow && actionRow;
        })(), 5000);

        // Long choice wraps inside the decision card instead of overflowing past its right edge.
        QVERIFY2(longChoiceItem->width() > 0 && longChoiceItem->width() <= decisionCard->width(),
                 qPrintable(QString("choice width=%1 card width=%2").arg(longChoiceItem->width()).arg(decisionCard->width())));
        QVERIFY2(longChoiceItem->height() > 34,
                 qPrintable(QString("expected wrapped multiline choice height > 34, got %1").arg(longChoiceItem->height())));

        // Copy button inside code block copies exact raw code to clipboard.
        rig.backend->copyToClipboard("cmake --build build -j8");
        if (QClipboard *cb = QGuiApplication::clipboard())
            QCOMPARE(cb->text(), QString("cmake --build build -j8"));

        QVERIFY2(warnings.isEmpty(), qPrintable(warnings.join('\n')));
    }

    void bridgedVoiceNeverAnswersDirectlyAndLogsSpoken() {
        // Pure I/O bridged voice on desktop:
        // 1. Setup declares ZERO tools and preserves inputAudioTranscription.customVocabulary.
        // 2. Multi-chunk raw inputTranscription passes verbatim to the CLI Supervisor (zero rewriting).
        // 3. ALL audio & outputTranscription emitted by Gemini Live WS are ignored (never played/logged).
        // 4. If Gemini Live streams a discarded modelTurn without turnComplete, the settle timer still
        //    flushes the raw transcription promptly without waiting.
        // 5. Stateless TTS receives the exact CLI Supervisor reply + configured voiceName, and streams
        //    both raw PCM (audio/L16) and WAV-wrapped audio cleanly.
        // 6. Typed message while voice is ON routes ONLY to the CLI Supervisor and speaks via stateless TTS.
        // 7. Stray tool calls are refused while bridged, and bridge availability flip reconnects setup.
        FakeAgents agents;
        voice::Agent a;
        a.id = "a1";
        a.name = "Crew Too";
        a.agent = "claude";
        a.folder = "/Users/mike/Code/crew-supervisor";
        a.computer = "mac";
        a.state = "working";
        agents.list = {a};
        agents.screens.insert("a1", {"screen line"});

        FakeTextSse tts;
        const QByteArray pcm1(400, '\x03');
        const QByteArray pcm2(300, '\x04');
        QByteArray wav(44, '\0');
        wav.replace(0, 4, "RIFF");
        wav.replace(8, 4, "WAVE");
        wav.replace(36, 4, "data");
        wav.append(pcm2);

        tts.queuedReplies << QList<QJsonObject>{
            QJsonObject{{"candidates", QJsonArray{QJsonObject{{"content", QJsonObject{{"parts", QJsonArray{
                QJsonObject{{"inlineData", QJsonObject{
                    {"mimeType", QStringLiteral("audio/L16;codec=pcm;rate=24000")},
                    {"data", QString::fromLatin1(pcm1.toBase64())},
                }}},
            }}}}}}}},
        };
        tts.queuedReplies << QList<QJsonObject>{
            QJsonObject{{"candidates", QJsonArray{QJsonObject{{"content", QJsonObject{{"parts", QJsonArray{
                QJsonObject{{"inlineData", QJsonObject{
                    {"mimeType", QStringLiteral("audio/wav")},
                    {"data", QString::fromLatin1(wav.toBase64())},
                }}},
            }}}}}}}},
        };
        tts.queuedReplies << QList<QJsonObject>{
            QJsonObject{{"candidates", QJsonArray{QJsonObject{{"content", QJsonObject{{"parts", QJsonArray{
                QJsonObject{{"inlineData", QJsonObject{
                    {"mimeType", QStringLiteral("audio/pcm;rate=24000")},
                    {"data", QString::fromLatin1(pcm1.toBase64())},
                }}},
            }}}}}}}},
        };

        QWebSocketServer server("bridged-voice-test", QWebSocketServer::NonSecureMode);
        QVERIFY(server.listen(QHostAddress::LocalHost));
        QList<QPointer<QWebSocket>> peers;
        QList<QJsonObject> received;
        connect(&server, &QWebSocketServer::newConnection, this, [&] {
            QWebSocket *peer = server.nextPendingConnection();
            peers << peer;
            connect(peer, &QWebSocket::textMessageReceived, this, [&, peer](const QString &msg) {
                const QJsonObject obj = QJsonDocument::fromJson(msg.toUtf8()).object();
                received << obj;
                if (obj.contains("setup"))
                    peer->sendTextMessage(R"({"setupComplete":{}})");
            });
        });

        Voice::Options opts;
        opts.audio = false;
        opts.key = "test-key";
        opts.voiceName = "Kore";
        opts.url = QUrl(QStringLiteral("ws://127.0.0.1:%1").arg(server.serverPort()));
        opts.ttsUrl = tts.url();
        Voice voice(&agents, opts);

        bool bridgeEnabled = true;
        QStringList bridgeAsked;
        QList<std::function<void(const QString &)>> pendingBridge;
        QList<QPair<QString, QString>> saidEvents;
        connect(&voice, &Voice::said, this, [&](const QString &who, const QString &text, qint64) {
            saidEvents << qMakePair(who, text);
        });
        voice.setSupervisorBridge(
            [&](const QString &message, std::function<void(const QString &)> done) {
                bridgeAsked << message;
                pendingBridge << std::move(done);
            },
            [&]() { return bridgeEnabled; });

        voice.start();
        QTRY_VERIFY_WITH_TIMEOUT(received.size() >= 1 && !peers.isEmpty() && peers.last(), 5000);
        const QJsonObject setup = received[0].value("setup").toObject();
        QVERIFY(!setup.contains("tools"));
        QVERIFY(!setup.contains("outputAudioTranscription"));
        const QJsonArray vocab = setup.value("inputAudioTranscription").toObject().value("customVocabulary").toArray();
        QVERIFY(vocab.contains(QJsonValue(QStringLiteral("Crew Too"))));
        QVERIFY(vocab.contains(QJsonValue(QStringLiteral("mac"))));

        const QByteArray bogusLivePcm(800, '\x7f');
        const QString bogusLiveB64 = QString::fromLatin1(bogusLivePcm.toBase64());

        // 1. Multi-chunk raw inputTranscription passes verbatim to CLI; Gemini Live's own audio/text is ignored.
        peers.last()->sendTextMessage(R"({"serverContent":{"inputTranscription":{"text":"what is "}}})");
        peers.last()->sendTextMessage(R"({"serverContent":{"inputTranscription":{"text":"Crew Too doing"}}})");
        peers.last()->sendTextMessage(QStringLiteral(
            R"({"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"%1"}}]},"outputTranscription":{"text":"Crew Too is idle."},"turnComplete":true}})")
                                          .arg(bogusLiveB64));
        QTRY_COMPARE_WITH_TIMEOUT(bridgeAsked.size(), 1, 5000);
        QCOMPARE(bridgeAsked.last(), QString("what is Crew Too doing"));
        QCOMPARE(voice.audioReceived(), qint64(0)); // Gemini Live audio was NEVER played.
        QVERIFY(saidEvents.isEmpty());              // Gemini Live text was NEVER logged.

        // CLI replies -> stateless TTS speaks the exact reply with voice "Kore".
        pendingBridge.takeFirst()("Crew Too is updating cards.");
        QTRY_COMPARE_WITH_TIMEOUT(tts.bodies.size(), 1, 5000);
        QCOMPARE(tts.lastKey, QByteArray("test-key"));
        QCOMPARE(tts.bodies.last().value("contents").toArray().first().toObject()
                     .value("parts").toArray().first().toObject().value("text").toString(),
                 QString("Crew Too is updating cards."));
        QCOMPARE(tts.bodies.last().value("generationConfig").toObject()
                     .value("speechConfig").toObject().value("voiceConfig").toObject()
                     .value("prebuiltVoiceConfig").toObject().value("voiceName").toString(),
                 QString("Kore"));
        QTRY_COMPARE_WITH_TIMEOUT(voice.audioReceived(), qint64(pcm1.size()), 5000);
        QCOMPARE(received.size(), 1); // Nothing sent back to Gemini Live WS (no clientContent / toolResponse).

        // 1b. Real Gemini Live silent-transcriber flow: ACTIVITY_START -> inputTranscription -> ACTIVITY_END
        //     with NO modelTurn and NO turnComplete flushes verbatim after the brief settle window.
        peers.last()->sendTextMessage(R"({"voiceActivity":{"type":"ACTIVITY_START"}})");
        peers.last()->sendTextMessage(R"({"serverContent":{"inputTranscription":{"text":"status of DoubleTalk"}}})");
        peers.last()->sendTextMessage(R"({"voiceActivity":{"type":"ACTIVITY_END"}})");
        QTRY_COMPARE_WITH_TIMEOUT(bridgeAsked.size(), 2, 2000);
        QCOMPARE(bridgeAsked.last(), QString("status of DoubleTalk"));
        pendingBridge.takeFirst()("");

        // 2. Discarded Gemini Live modelTurn WITHOUT turnComplete still flushes via settle timer; WAV TTS plays cleanly.
        peers.last()->sendTextMessage(R"({"serverContent":{"inputTranscription":{"text":"any errors"}}})");
        peers.last()->sendTextMessage(QStringLiteral(
            R"({"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"%1"}}]}}})")
                                          .arg(bogusLiveB64));
        QTRY_COMPARE_WITH_TIMEOUT(bridgeAsked.size(), 3, 2000);
        QCOMPARE(bridgeAsked.last(), QString("any errors"));
        QCOMPARE(voice.audioReceived(), qint64(pcm1.size())); // Bogus Live audio ignored.
        // Late turnComplete from discarded Live turn doesn't double-forward.
        peers.last()->sendTextMessage(R"({"serverContent":{"turnComplete":true}})");
        QTest::qWait(50);
        QCOMPARE(bridgeAsked.size(), 3);

        pendingBridge.takeFirst()("No errors.");
        QTRY_COMPARE_WITH_TIMEOUT(tts.bodies.size(), 2, 5000);
        QCOMPARE(tts.bodies.last().value("contents").toArray().first().toObject()
                     .value("parts").toArray().first().toObject().value("text").toString(),
                 QString("No errors."));
        QTRY_COMPARE_WITH_TIMEOUT(voice.audioReceived(), qint64(pcm1.size() + pcm2.size()), 5000);

        // 3. Typed message while voice is ON routes ONLY through Supervisor bridge and speaks via stateless TTS.
        const int recBeforeTyped = received.size();
        voice.send("status of @Crew Too");
        QCOMPARE(bridgeAsked.size(), 4);
        QVERIFY(bridgeAsked.last().startsWith("status of @Crew Too"));
        QVERIFY(saidEvents.isEmpty());
        QCOMPARE(received.size(), recBeforeTyped);
        pendingBridge.takeFirst()("Crew Too is idle.");
        QTRY_COMPARE_WITH_TIMEOUT(tts.bodies.size(), 3, 5000);
        QCOMPARE(tts.bodies.last().value("contents").toArray().first().toObject()
                     .value("parts").toArray().first().toObject().value("text").toString(),
                 QString("Crew Too is idle."));
        QTRY_COMPARE_WITH_TIMEOUT(voice.audioReceived(), qint64(pcm1.size() + pcm2.size() + pcm1.size()), 5000);
        QCOMPARE(received.size(), recBeforeTyped); // Never sent to Live WS.

        // 4. Stray tool call is refused while bridged (never touches client-side tools).
        const int recBeforeBadTool = received.size();
        peers.last()->sendTextMessage(R"({"toolCall":{"functionCalls":[{"id":"bad1","name":"focus","args":{"agent":"Crew Too"}}]}})");
        QTRY_VERIFY_WITH_TIMEOUT(received.size() > recBeforeBadTool, 5000);
        QVERIFY(agents.log.isEmpty());
        const QJsonObject badResp = received.last().value("toolResponse").toObject().value("functionResponses").toArray().first().toObject();
        QVERIFY(badResp.value("response").toObject().contains("error"));

        // 4b. Streaming sentence-pipelined TTS starts speaking sentence 1 before isFinal,
        //     speaks only sentence 2 on final (no duplicate), and barge-in silences late chunks.
        QList<std::function<void(const QString &, bool)>> streamPending;
        voice.setSupervisorStreamBridge(
            [&](const QString &msg, std::function<void(const QString &, bool)> update) {
                bridgeAsked << msg;
                streamPending << std::move(update);
            },
            [&]() { return bridgeEnabled; });
        const int ttsBeforeStream = tts.bodies.size();
        voice.send("status of everything");
        QCOMPARE(streamPending.size(), 1);
        auto updater = streamPending.takeFirst();
        // Partial first sentence without boundary does not fire TTS yet.
        updater("Weight is still running", false);
        QTest::qWait(30);
        QCOMPARE(tts.bodies.size(), ttsBeforeStream);
        // Once sentence 1 ends with ". " and sentence 2 begins, TTS #1 fires immediately!
        updater("Weight is still running tests. Peloton is", false);
        QTRY_COMPARE_WITH_TIMEOUT(tts.bodies.size(), ttsBeforeStream + 1, 5000);
        QCOMPARE(tts.bodies.last().value("contents").toArray().first().toObject()
                     .value("parts").toArray().first().toObject().value("text").toString(),
                 QString("Weight is still running tests."));
        // Final update speaks ONLY sentence 2 (no duplication of sentence 1).
        updater("Weight is still running tests. Peloton is also running tests.", true);
        QTRY_COMPARE_WITH_TIMEOUT(tts.bodies.size(), ttsBeforeStream + 2, 5000);
        QCOMPARE(tts.bodies.last().value("contents").toArray().first().toObject()
                     .value("parts").toArray().first().toObject().value("text").toString(),
                 QString("Peloton is also running tests."));

        // Barge-in (ACTIVITY_START) silences late streaming/final updates from an interrupted turn.
        voice.send("another check");
        QCOMPARE(streamPending.size(), 1);
        auto abortedUpdater = streamPending.takeFirst();
        const int ttsBeforeAbort = tts.bodies.size();
        abortedUpdater("First sentence finished. More", false);
        QTRY_COMPARE_WITH_TIMEOUT(tts.bodies.size(), ttsBeforeAbort + 1, 5000);
        peers.last()->sendTextMessage(R"({"voiceActivity":{"type":"ACTIVITY_START"}})");
        QTest::qWait(30);
        abortedUpdater("First sentence finished. More text that must not speak.", true);
        QTest::qWait(60);
        QCOMPARE(tts.bodies.size(), ttsBeforeAbort + 1);

        // 5. Bridge availability flipping while connected reconnects with standalone declarations.
        const int recBeforeFlip = received.size();
        bridgeEnabled = false;
        emit agents.changed();
        QTRY_VERIFY_WITH_TIMEOUT(received.size() > recBeforeFlip, 5000);
        const QJsonArray standaloneDecls = received.last().value("setup").toObject()
                                               .value("tools").toArray().first().toObject()
                                               .value("functionDeclarations").toArray();
        QVERIFY(standaloneDecls.size() > 1);
        voice.stop();
    }

    void transcriptParsing() {
        const std::string claude =
            "{\"type\":\"user\",\"timestamp\":\"2026-12-16T10:00:00Z\",\"message\":{\"role\":\"user\",\"content\":\"Hello\"}}\n"
            "{\"type\":\"assistant\",\"timestamp\":\"2026-12-16T10:00:01Z\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"Plan\"},{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Edit\",\"input\":{\"file_path\":\"/a/Foo.swift\",\"old_string\":\"x\",\"new_string\":\"y\"}}]}}\n"
            "{\"type\":\"user\",\"timestamp\":\"2026-12-16T10:00:02Z\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t1\",\"content\":\"ok\"}]}}\n"
            "{\"type\":\"assistant\",\"timestamp\":\"2026-12-16T10:00:03Z\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Done.\"}]}}\n";
        const auto cItems = crewd::TranscriptStream::parseText("claude", claude);
        QCOMPARE(int(cItems.size()), 5);
        QCOMPARE(cItems[0]["kind"].toString(), std::string("user"));
        QCOMPARE(cItems[2]["kind"].toString(), std::string("tool_call"));
        QCOMPARE(cItems[2]["category"].toString(), std::string("edit"));
        QCOMPARE(cItems[2]["files"].at(0).toString(), std::string("/a/Foo.swift"));
        QCOMPARE(cItems[4]["text"].toString(), std::string("Done."));

        const std::string codex =
            "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-16T10:00:00Z\",\"payload\":{\"type\":\"item_completed\",\"item\":{\"type\":\"UserMessage\",\"content\":[{\"type\":\"text\",\"text\":\"Patch it\"}]}}}\n"
            "{\"type\":\"response_item\",\"timestamp\":\"2026-12-16T10:00:01Z\",\"payload\":{\"type\":\"custom_tool_call\",\"call_id\":\"c1\",\"name\":\"apply_patch\",\"input\":\"*** Update File: crewd/daemon.cpp\"}}\n"
            "{\"type\":\"response_item\",\"timestamp\":\"2026-12-16T10:00:02Z\",\"payload\":{\"type\":\"custom_tool_call_output\",\"call_id\":\"c1\",\"output\":\"Process exited with code 1\"}}\n"
            "{\"type\":\"response_item\",\"timestamp\":\"2026-12-16T10:00:03Z\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Failed.\"}]}}\n";
        const auto xItems = crewd::TranscriptStream::parseText("codex", codex);
        QCOMPARE(int(xItems.size()), 4);
        QCOMPARE(xItems[0]["text"].toString(), std::string("Patch it"));
        QCOMPARE(xItems[1]["files"].at(0).toString(), std::string("crewd/daemon.cpp"));
        QCOMPARE(xItems[2]["is_error"].toBool(), true);
        QCOMPARE(xItems[3]["text"].toString(), std::string("Failed."));

        const std::string agy =
            "{\"step_index\":0,\"type\":\"USER_INPUT\",\"created_at\":\"2026-12-16T10:00:00Z\",\"content\":\"<USER_REQUEST>\\nCheck it\\n</USER_REQUEST>\"}\n"
            "{\"step_index\":1,\"type\":\"PLANNER_RESPONSE\",\"created_at\":\"2026-12-16T10:00:01Z\",\"thinking\":\"Checking\",\"tool_calls\":[{\"name\":\"read_file\",\"args\":{\"Path\":\"\\\"/a/Bar.swift\\\"\"}}]}\n"
            "{\"step_index\":2,\"type\":\"GENERIC\",\"created_at\":\"2026-12-16T10:00:02Z\",\"exit_code\":0,\"content\":\"Created At: 2026-12-16T10:00:02Z\\nCompleted At: 2026-12-16T10:00:02Z\\nfile contents\"}\n";
        const auto aItems = crewd::TranscriptStream::parseText("agy", agy);
        QCOMPARE(int(aItems.size()), 4);
        QCOMPARE(aItems[0]["text"].toString(), std::string("Check it"));
        QCOMPARE(aItems[2]["category"].toString(), std::string("read"));
        QCOMPARE(aItems[3]["call_id"].toString(), aItems[2]["call_id"].toString());
        QCOMPARE(aItems[3]["text"].toString(), std::string("file contents"));
    }

    void pushNotificationsAndVoiceTool() {
        Rig rig({{"claude", {"/bin/sh", "-c", "cat"}}});
        Backend &backend = *rig.backend;
        QTRY_VERIFY(rig.local()->connected());

        struct Delivered {
            QString id, title, body, target, agent, computer;
        };
        QList<Delivered> desktopDelivered;
        backend.setNotificationHandler([&](const QString &id, const QString &title, const QString &body,
                                           const QString &target, const QString &agent, const QString &,
                                           const QString &computer) {
            desktopDelivered.append(Delivered{id, title, body, target, agent, computer});
        });

        // 1. Direct desktop notification, deduplicated by id.
        const QJsonObject first = backend.notifyUser("Build", "All tests passed.", "desktop", "Crew", "a1", "omarchy", "dup-1");
        QVERIFY(first.value("ok").toBool());
        QVERIFY(first.value("desktop").toBool());
        QCOMPARE(desktopDelivered.size(), 1);
        QCOMPARE(desktopDelivered.first().title, QString("Build"));

        const QJsonObject dup = backend.notifyUser("Build", "All tests passed.", "desktop", "Crew", "a1", "omarchy", "dup-1");
        QVERIFY(dup.value("ok").toBool());
        QVERIFY(dup.value("deduplicated").toBool());
        QCOMPARE(desktopDelivered.size(), 1);

        // 2. Phone-only target does not fire a desktop banner.
        const QJsonObject phoneOnly = backend.notifyUser("Ping", "Phone alert.", "phone", "Supervisor", "supervisor");
        QVERIFY(phoneOnly.value("ok").toBool());
        QVERIFY(!phoneOnly.value("desktop").toBool());
        QCOMPARE(desktopDelivered.size(), 1);

        // 3. VoiceTools `notify_user` routes through BackendAgents -> Backend::notifyUser.
        BackendAgents voiceAgents(&backend);
        VoiceTools tools(&voiceAgents);
        QJsonObject toolResp;
        QString toolAction;
        tools.call("notify_user", QJsonObject{{"message", "Tests are green."}, {"title", "CI"}, {"target", "desktop"}},
                   [&](const QJsonObject &resp, const QString &action) {
                       toolResp = resp;
                       toolAction = action;
                   });
        QVERIFY(toolResp.value("ok").toBool());
        QCOMPARE(toolAction, QString("sent desktop notification"));
        QCOMPARE(desktopDelivered.size(), 2);
        QCOMPARE(desktopDelivered.last().body, QString("Tests are green."));

        // 4. Live `crewd --notify` CLI broadcasts to the connected Host -> Backend handler.
        QProcess notifyCli;
        notifyCli.start(QStringLiteral(CREWD_PROGRAM),
                        {QStringLiteral("--notify"), QStringLiteral("--socket"), rig.socket(),
                         QStringLiteral("--title"), QStringLiteral("From CLI"), QStringLiteral("Task complete.")});
        QTRY_COMPARE_WITH_TIMEOUT(notifyCli.state(), QProcess::NotRunning, 5000);
        QCOMPARE(notifyCli.exitStatus(), QProcess::NormalExit);
        QCOMPARE(notifyCli.exitCode(), 0);
        QTRY_COMPARE(desktopDelivered.size(), 3);
        QCOMPARE(desktopDelivered.last().title, QString("From CLI"));
        QCOMPARE(desktopDelivered.last().body, QString("Task complete."));
    }

    void sshKeyDiscoveryGenerationAndSetupScripts() {
        // 1. Destination parsing.
        const auto plain = SshKey::parseDestination("mike@mini.tail.ts.net");
        QCOMPARE(plain.target, QString("mike@mini.tail.ts.net"));
        QCOMPARE(plain.port, QString());

        const auto withPort = SshKey::parseDestination("dev@hetzner.tail.ts.net:2222");
        QCOMPARE(withPort.target, QString("dev@hetzner.tail.ts.net"));
        QCOMPARE(withPort.port, QString("2222"));

        const auto ipv6Port = SshKey::parseDestination("dev@[fd7a::1]:2200");
        QCOMPARE(ipv6Port.target, QString("dev@fd7a::1"));
        QCOMPARE(ipv6Port.port, QString("2200"));

        // 2. Auth error classification (distinguishes auth failures from host-key/network errors).
        QVERIFY(SshKey::isAuthError("mike@mini: Permission denied (publickey)."));
        QVERIFY(SshKey::isAuthError("Warning: Permanently added 'mini' to known hosts.\nmike@mini: Permission denied (publickey,password)."));
        QVERIFY(SshKey::isAuthError("Received disconnect: Too many authentication failures"));
        QVERIFY(SshKey::isAuthError("No more authentication methods to try."));
        QVERIFY(!SshKey::isAuthError("Host key verification failed."));
        QVERIFY(!SshKey::isAuthError("REMOTE HOST IDENTIFICATION HAS CHANGED!\nPermission denied"));
        QVERIFY(!SshKey::isAuthError("ssh: connect to host mini port 22: No route to host"));
        QVERIFY(!SshKey::isAuthError("sh: 1: exec: crewd: not found"));

        // 3. Key discovery preference order and malformed key rejection.
        QTemporaryDir keyDir;
        QVERIFY(!SshKey::findLocalKey(keyDir.path()).valid());
        QVERIFY(write(keyDir.path() + "/id_rsa.pub", "not-a-valid-key\n"));
        QVERIFY(!SshKey::findLocalKey(keyDir.path()).valid());
        QVERIFY(write(keyDir.path() + "/custom_key", "private"));
        QVERIFY(write(keyDir.path() + "/custom_key.pub", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICustom custom@host\n"));
        QCOMPARE(SshKey::findLocalKey(keyDir.path()).publicKey,
                 QString("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICustom custom@host"));
        QVERIFY(write(keyDir.path() + "/id_rsa.pub", "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQRsa rsa@host\n"));
        QCOMPARE(SshKey::findLocalKey(keyDir.path()).publicKey,
                 QString("ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQRsa rsa@host"));
        QVERIFY(write(keyDir.path() + "/id_ed25519.pub", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEd25519 ed@host\n"));
        QCOMPARE(SshKey::findLocalKey(keyDir.path()).publicKey,
                 QString("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEd25519 ed@host"));

        // 4. Key generation creates id_ed25519 (0700 dir) and never overwrites existing keys.
        QTemporaryDir genDir;
        const QString genSshDir = genDir.path() + "/ssh";
        QString genErr;
        const auto generated = SshKey::generateLocalKey(&genErr, genSshDir);
        QVERIFY2(generated.valid(), qPrintable(genErr));
        QVERIFY(generated.publicKey.startsWith("ssh-ed25519 "));
        QCOMPARE(QFileInfo(genSshDir).permissions() & (QFileDevice::ReadGroup | QFileDevice::WriteGroup
                                                       | QFileDevice::ExeGroup | QFileDevice::ReadOther
                                                       | QFileDevice::WriteOther | QFileDevice::ExeOther),
                 QFileDevice::Permissions());
        const auto secondCall = SshKey::generateLocalKey(&genErr, genSshDir);
        QCOMPARE(secondCall.publicKey, generated.publicKey);

        // 5. ssh-copy-id formatting.
        QCOMPARE(SshKey::copyIdCommand("mike@mini.tail.ts.net", "~/.ssh/id_ed25519.pub"),
                 QString("ssh-copy-id -i ~/.ssh/id_ed25519.pub mike@mini.tail.ts.net"));
        QCOMPARE(SshKey::copyIdCommand("dev@hetzner.tail.ts.net:2222", "~/.ssh/id_ed25519.pub"),
                 QString("ssh-copy-id -i ~/.ssh/id_ed25519.pub -p 2222 dev@hetzner.tail.ts.net"));

        // 6. Execute remoteAuthorizeCommand via /bin/sh: permissions, deduplication, missing trailing newline.
        QTemporaryDir remoteHome;
        const QString sampleKey = QStringLiteral("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey12345 crew@newbox");
        const QString remoteCmd = SshKey::remoteAuthorizeCommand(sampleKey);
        QVERIFY(!remoteCmd.isEmpty());
        auto runInHome = [&](const QString &homeDir, const QString &cmd) -> int {
            QProcess proc;
            QProcessEnvironment env = QProcessEnvironment::systemEnvironment();
            env.insert("HOME", homeDir);
            proc.setProcessEnvironment(env);
            proc.start("/bin/sh", {"-c", cmd});
            return proc.waitForFinished(5000) && proc.exitStatus() == QProcess::NormalExit ? proc.exitCode() : -1;
        };
        QCOMPARE(runInHome(remoteHome.path(), remoteCmd), 0);
        // Running a second time must not duplicate the key.
        QCOMPARE(runInHome(remoteHome.path(), remoteCmd), 0);
        const QString authPath = remoteHome.path() + "/.ssh/authorized_keys";
        QFile authFile(authPath);
        QVERIFY(authFile.open(QIODevice::ReadOnly));
        QCOMPARE(QString::fromUtf8(authFile.readAll()), sampleKey + "\n");
        authFile.close();
        QCOMPARE(QFileInfo(authPath).permissions() & (QFileDevice::ReadGroup | QFileDevice::WriteGroup
                                                      | QFileDevice::ReadOther | QFileDevice::WriteOther),
                 QFileDevice::Permissions());

        // Handles an existing authorized_keys lacking a trailing newline.
        QVERIFY(write(authPath, "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOldKey old@box"));
        QCOMPARE(runInHome(remoteHome.path(), remoteCmd), 0);
        QVERIFY(authFile.open(QIODevice::ReadOnly));
        QCOMPARE(QString::fromUtf8(authFile.readAll()),
                 QString("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOldKey old@box\n") + sampleKey + "\n");
        authFile.close();

        // 7. Execute multiHostSetupScript via /bin/sh against a fake ssh across 2 hosts (incl. custom port).
        QTemporaryDir multiDir;
        QVERIFY(QDir(multiDir.path()).mkpath("home-mini"));
        QVERIFY(QDir(multiDir.path()).mkpath("home-hetzner"));
        const QString fakeSshPath = multiDir.path() + "/fake-ssh";
        const QString logPath = multiDir.path() + "/calls.log";
        QVERIFY(write(fakeSshPath,
                      "#!/bin/sh\n"
                      "echo \"$*\" >> '" + logPath.toUtf8() + "'\n"
                      "port=''\n"
                      "while [ \"$#\" -gt 0 ]; do\n"
                      "  case \"$1\" in\n"
                      "    -o) shift 2 ;;\n"
                      "    -p) port=\"$2\"; shift 2 ;;\n"
                      "    --) shift; break ;;\n"
                      "    *) break ;;\n"
                      "  esac\n"
                      "done\n"
                      "dest=\"$1\"; cmd=\"$2\"\n"
                      "case \"$dest\" in\n"
                      "  mike@mini.tail.ts.net)\n"
                      "    HOME='" + multiDir.path().toUtf8() + "/home-mini' exec sh -c \"$cmd\"\n"
                      "    ;;\n"
                      "  dev@hetzner.tail.ts.net)\n"
                      "    [ \"$port\" = \"2222\" ] || exit 9\n"
                      "    HOME='" + multiDir.path().toUtf8() + "/home-hetzner' exec sh -c \"$cmd\"\n"
                      "    ;;\n"
                      "  *)\n"
                      "    exit 255\n"
                      "    ;;\n"
                      "esac\n"));
        QFile::setPermissions(fakeSshPath, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);

        const QString script = SshKey::multiHostSetupScript(
            sampleKey, {{"Mini PC", "mike@mini.tail.ts.net"}, {"Hetzner", "dev@hetzner.tail.ts.net:2222"}});
        QVERIFY(script.contains(sampleKey));
        QVERIFY(script.contains("-p 2222"));

        QProcess runScript;
        QProcessEnvironment scriptEnv = QProcessEnvironment::systemEnvironment();
        scriptEnv.insert("CREW_SSH", fakeSshPath);
        runScript.setProcessEnvironment(scriptEnv);
        runScript.start("/bin/sh", {"-c", script});
        QVERIFY(runScript.waitForFinished(5000));
        QCOMPARE(runScript.exitStatus(), QProcess::NormalExit);
        QCOMPARE(runScript.exitCode(), 0);
        const QString stdoutText = QString::fromUtf8(runScript.readAllStandardOutput());
        QVERIFY2(stdoutText.contains("Done: 2 succeeded, 0 failed."), qPrintable(stdoutText));

        for (const QString &sub : {QString("home-mini"), QString("home-hetzner")}) {
            QFile f(multiDir.path() + "/" + sub + "/.ssh/authorized_keys");
            QVERIFY(f.open(QIODevice::ReadOnly));
            QCOMPARE(QString::fromUtf8(f.readAll()), sampleKey + "\n");
        }

        // Partial failure still authorizes remaining hosts and exits non-zero.
        const QString partialScript = SshKey::multiHostSetupScript(
            sampleKey, {{"Unreachable", "bad@nowhere.invalid"}, {"Mini PC", "mike@mini.tail.ts.net"}});
        QProcess runPartial;
        runPartial.setProcessEnvironment(scriptEnv);
        runPartial.start("/bin/sh", {"-c", partialScript});
        QVERIFY(runPartial.waitForFinished(5000));
        QCOMPARE(runPartial.exitCode(), 1);
        QVERIFY(QString::fromUtf8(runPartial.readAllStandardOutput()).contains("Done: 1 succeeded, 1 failed."));
    }

    void newInstallSyncSshKeySetupFlow() {
        const bool hadSsh = qEnvironmentVariableIsSet("CREW_SSH");
        const QByteArray savedSsh = qgetenv("CREW_SSH");
        const bool hadSshDir = qEnvironmentVariableIsSet("CREW_SSH_DIR");
        const QByteArray savedSshDir = qgetenv("CREW_SSH_DIR");
        const bool hadTailscale = qEnvironmentVariableIsSet("CREW_TAILSCALE");
        const QByteArray savedTailscale = qgetenv("CREW_TAILSCALE");
        const auto restoreEnv = qScopeGuard([&] {
            if (hadSsh)
                qputenv("CREW_SSH", savedSsh);
            else
                qunsetenv("CREW_SSH");
            if (hadSshDir)
                qputenv("CREW_SSH_DIR", savedSshDir);
            else
                qunsetenv("CREW_SSH_DIR");
            if (hadTailscale)
                qputenv("CREW_TAILSCALE", savedTailscale);
            else
                qunsetenv("CREW_TAILSCALE");
        });
        qputenv("CREW_TAILSCALE", "/bin/false");

        QTemporaryDir envDir;
        const QString localSshDir = envDir.path() + "/local-ssh";
        QVERIFY(QDir(envDir.path()).mkpath("remote-mini"));
        QVERIFY(QDir(envDir.path()).mkpath("remote-hetzner"));
        qputenv("CREW_SSH_DIR", localSshDir.toUtf8());

        // Fake ssh:
        // - When invoked by the generated setup script (remote cmd writes authorized_keys),
        //   runs that command against the target's simulated $HOME.
        // - When invoked by Crew (`crewd --stdio`), checks whether local-ssh/id_ed25519.pub
        //   is in that target's authorized_keys; rejects with Permission denied until added,
        //   then launches a real crewd --stdio!
        const QString fakeSshPath = envDir.path() + "/ssh";
        const QByteArray base = envDir.path().toUtf8();
        QVERIFY(write(fakeSshPath,
                      "#!/bin/sh\n"
                      "port=''\n"
                      "while [ \"$#\" -gt 0 ]; do\n"
                      "  case \"$1\" in\n"
                      "    -T) shift ;;\n"
                      "    -o) shift 2 ;;\n"
                      "    -p) port=\"$2\"; shift 2 ;;\n"
                      "    --) shift; break ;;\n"
                      "    *) break ;;\n"
                      "  esac\n"
                      "done\n"
                      "dest=\"$1\"; cmd=\"$2\"\n"
                      "case \"$dest\" in\n"
                      "  mike@mini.tail.ts.net)\n"
                      "    rhome='" + base + "/remote-mini'\n"
                      "    rsock='" + base + "/mini.sock'\n"
                      "    rstate='" + base + "/mini-state'\n"
                      "    ;;\n"
                      "  dev@hetzner.tail.ts.net)\n"
                      "    [ \"$port\" = \"2222\" ] || { echo 'wrong port' >&2; exit 255; }\n"
                      "    rhome='" + base + "/remote-hetzner'\n"
                      "    rsock='" + base + "/hetzner.sock'\n"
                      "    rstate='" + base + "/hetzner-state'\n"
                      "    ;;\n"
                      "  *)\n"
                      "    echo \"ssh: unknown host $dest\" >&2; exit 255 ;;\n"
                      "esac\n"
                      "case \"$cmd\" in\n"
                      "  *authorized_keys*)\n"
                      "    HOME=\"$rhome\" exec sh -c \"$cmd\"\n"
                      "    ;;\n"
                      "esac\n"
                      "pub='" + base + "/local-ssh/id_ed25519.pub'\n"
                      "auth=\"$rhome/.ssh/authorized_keys\"\n"
                      "if [ ! -f \"$pub\" ] || [ ! -f \"$auth\" ] || ! grep -qxF \"$(cat \"$pub\")\" \"$auth\" 2>/dev/null; then\n"
                      "  echo \"$dest: Permission denied (publickey).\" >&2\n"
                      "  exit 255\n"
                      "fi\n"
                      "export CREW_SCOPE=0\n"
                      "exec '" CREWD_PROGRAM "' --stdio --socket \"$rsock\" --state \"$rstate\"\n"));
        QFile::setPermissions(fakeSshPath, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);
        qputenv("CREW_SSH", fakeSshPath.toUtf8());

        FakeHub hub;
        hub.version = 1;
        hub.computers = QJsonArray{
            QJsonObject{{"id", "mini-uuid"}, {"name", "Mini PC"}, {"address", "mike@mini.tail.ts.net"}},
            QJsonObject{{"id", "hetzner-uuid"}, {"name", "Hetzner"}, {"address", "dev@hetzner.tail.ts.net:2222"}},
        };

        QTemporaryDir uiDir;
        Translator translator(uiDir.path() + "/language");
        QCoreApplication::installTranslator(&translator);
        const auto removeTranslator = qScopeGuard([&] { QCoreApplication::removeTranslator(&translator); });
        Theme theme(uiDir.path());
        Rig rig;
        Backend &backend = *rig.backend;
        QTRY_VERIFY(rig.local()->connected());
        QVERIFY(!backend.hasSshKey());

        BackendAgents voiceAgents(&backend);
        Voice::Options voiceOptions;
        voiceOptions.audio = false;
        Voice voice(&voiceAgents, voiceOptions);
        Updater::Options updaterOpts;
        updaterOpts.config = backend.config();
        updaterOpts.autoSchedule = false;
        auto *updater = new Updater(updaterOpts, &voice);

        QQmlApplicationEngine engine;
        QStringList warnings;
        connect(&engine, &QQmlEngine::warnings, this, [&](const QList<QQmlError> &errors) {
            for (const auto &error : errors)
                warnings << error.toString();
        });
        engine.rootContext()->setContextProperty("translator", &translator);
        engine.rootContext()->setContextProperty("theme", &theme);
        engine.rootContext()->setContextProperty("backend", &backend);
        engine.rootContext()->setContextProperty("sync", backend.sync());
        engine.rootContext()->setContextProperty("voice", &voice);
        engine.rootContext()->setContextProperty("updater", updater);
        engine.load(QUrl("qrc:/Main.qml"));
        QVERIFY(!engine.rootObjects().isEmpty());
        auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().first());
        QVERIFY(window);
        QVERIFY(QTest::qWaitForWindowExposed(window));

        // Sign into Sync on this new install: both remote computers fail SSH auth.
        QCOMPARE(backend.sync()->configureToken(hub.url(), hub.expectedToken), QString());
        QTRY_COMPARE(backend.hosts().size(), 3);
        auto *mini = qobject_cast<Host *>(backend.host("mini-uuid"));
        auto *hetzner = qobject_cast<Host *>(backend.host("hetzner-uuid"));
        QVERIFY(mini && hetzner);
        QTRY_VERIFY(mini->authFailed());
        QTRY_VERIFY(hetzner->authFailed());
        QCOMPARE(backend.authFailedHostCount(), 2);
        QCOMPARE(mini->error(), QString("Mini PC didn't accept this computer's SSH key."));
        QCOMPARE(hetzner->error(), QString("Hetzner didn't accept this computer's SSH key."));

        // Open HostPage for Mini PC: offers Generate SSH key since ~/.ssh has none.
        QMetaObject::invokeMethod(window, "showHost", Q_ARG(QVariant, QVariant::fromValue(static_cast<QObject *>(mini))));
        auto *hostPage = item(window->contentItem(), "hostPage");
        auto *genBtn = item(window->contentItem(), "hostGenerateSshKey");
        auto *sshCard = item(window->contentItem(), "hostSshSetupCard");
        QVERIFY(hostPage && genBtn && sshCard);
        QTRY_VERIFY(hostPage->isVisible());
        QTRY_VERIFY(genBtn->isVisible());
        QVERIFY(!sshCard->isVisible());

        // Generate key directly from HostPage: card appears with copy-id, remote command, and multi-host script.
        QMetaObject::invokeMethod(genBtn, "clicked");
        QTRY_VERIFY(backend.hasSshKey());
        QTRY_VERIFY(mini->authFailed()); // Retried automatically, still not authorized remotely yet.
        QTRY_VERIFY(sshCard->isVisible());
        QVERIFY(!genBtn->isVisible());
        QCOMPARE(item(window->contentItem(), "hostCopyIdCommand")->property("text").toString(),
                 backend.sshCopyIdCommand("mini-uuid"));
        QVERIFY(item(window->contentItem(), "hostCopyIdCommand")->property("text").toString()
                    .contains("mike@mini.tail.ts.net"));
        QCOMPARE(item(window->contentItem(), "hostRemoteKeyCommand")->property("text").toString(),
                 backend.sshRemoteCommand());
        QVERIFY(item(window->contentItem(), "hostCopyAllScript")->isVisible());

        // Jump straight to Settings -> Sync via "Sync setup…": script covers both computers.
        QMetaObject::invokeMethod(item(window->contentItem(), "hostOpenSyncSetup"), "clicked");
        auto *settings = item(window->contentItem(), "settings");
        auto *syncCard = item(window->contentItem(), "sshSyncCard");
        auto *syncScript = item(window->contentItem(), "syncSshScript");
        auto *authPill = item(window->contentItem(), "sshAuthFailedPill");
        auto *retryAll = item(window->contentItem(), "syncRetryAuthHosts");
        QVERIFY(settings && syncCard && syncScript && authPill && retryAll);
        QTRY_VERIFY(settings->isVisible());
        QTRY_VERIFY(syncCard->isVisible());
        QVERIFY(authPill->isVisible());
        QVERIFY(retryAll->isVisible());
        const QString script = syncScript->property("text").toString();
        QVERIFY(script.contains(backend.sshPublicKey()));
        QVERIFY(script.contains("mike@mini.tail.ts.net"));
        QVERIFY(script.contains("dev@hetzner.tail.ts.net"));
        QVERIFY(script.contains("-p 2222"));

        // Execute the exact script Crew generated, then click Retry all -> both computers connect!
        QProcess runSetup;
        runSetup.start("/bin/sh", {"-c", script});
        QVERIFY(runSetup.waitForFinished(5000));
        QCOMPARE(runSetup.exitStatus(), QProcess::NormalExit);
        QCOMPARE(runSetup.exitCode(), 0);

        QMetaObject::invokeMethod(retryAll, "clicked");
        QTRY_VERIFY_WITH_TIMEOUT(mini->connected(), 10000);
        QTRY_VERIFY_WITH_TIMEOUT(hetzner->connected(), 10000);
        QVERIFY(!mini->authFailed());
        QVERIFY(!hetzner->authFailed());
        QCOMPARE(backend.authFailedHostCount(), 0);
        QTRY_VERIFY(!authPill->isVisible());

        QVERIFY2(warnings.isEmpty(), qPrintable(warnings.join('\n')));
        delete window;
        rig.backend.reset();
        stopCrewd(envDir.path() + "/mini.sock");
        stopCrewd(envDir.path() + "/hetzner.sock");
    }

    void sidebarVerticalTabsLayoutAndNoAutoBadge() {
        QTemporaryDir dir;
        Translator translator(dir.path() + "/language");
        QCoreApplication::installTranslator(&translator);
        const auto removeTranslator = qScopeGuard([&] { QCoreApplication::removeTranslator(&translator); });
        Theme theme(dir.path());
        Rig rig({{"claude", {"/bin/sh", "-c", "cat"}}});
        Backend &backend = *rig.backend;
        QTRY_VERIFY(rig.local()->connected());

        // Start a skipPermissions ("auto") agent so we prove Auto is NOT shown in the sidebar.
        backend.create("local", "claude", dir.path(), "SidebarTab", true);
        QTRY_COMPARE(backend.sessions().size(), 1);
        auto *session = backend.session(0);
        QVERIFY(session && session->skipPermissions());

        BackendAgents voiceAgents(&backend);
        Voice::Options voiceOptions;
        voiceOptions.audio = false;
        Voice voice(&voiceAgents, voiceOptions);
        Updater::Options updaterOpts;
        updaterOpts.config = backend.config();
        updaterOpts.autoSchedule = false;
        auto *updater = new Updater(updaterOpts, &voice);

        QQmlApplicationEngine engine;
        QStringList warnings;
        connect(&engine, &QQmlEngine::warnings, this, [&](const QList<QQmlError> &errors) {
            for (const auto &error : errors)
                warnings << error.toString();
        });
        engine.rootContext()->setContextProperty("translator", &translator);
        engine.rootContext()->setContextProperty("theme", &theme);
        engine.rootContext()->setContextProperty("backend", &backend);
        engine.rootContext()->setContextProperty("sync", backend.sync());
        engine.rootContext()->setContextProperty("voice", &voice);
        engine.rootContext()->setContextProperty("updater", updater);
        engine.load(QUrl("qrc:/Main.qml"));
        QVERIFY(!engine.rootObjects().isEmpty());
        auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().first());
        QVERIFY(window);
        QVERIFY(QTest::qWaitForWindowExposed(window));

        auto *tab = item(window->contentItem(), "sidebarTab:0");
        auto *nameItem = item(window->contentItem(), "sessionName:0");
        auto *stateItem = item(window->contentItem(), "sessionState:0");
        auto *metaRow = item(window->contentItem(), "sessionMetaRow:0");
        auto *hostBadge = item(window->contentItem(), "sessionHostBadge:0");
        auto *agentType = item(window->contentItem(), "sessionAgentType:0");
        QTRY_VERIFY(tab && tab->isVisible());
        QVERIFY(nameItem && stateItem && metaRow && hostBadge && agentType);
        QTRY_VERIFY(stateItem->isVisible());
        QVERIFY(hostBadge->isVisible());
        QVERIFY(agentType->isVisible());
        QCOMPARE(agentType->property("text").toString(), QString("Claude Code"));

        // State pill is top-right of the tab, beside the name.
        const QPointF namePos = nameItem->mapToScene(QPointF(0, 0));
        const QPointF statePos = stateItem->mapToScene(QPointF(0, 0));
        const QPointF metaPos = metaRow->mapToScene(QPointF(0, 0));
        QVERIFY2(statePos.x() > namePos.x(), qPrintable(QString("state.x=%1 name.x=%2").arg(statePos.x()).arg(namePos.x())));
        QVERIFY2(qAbs(statePos.y() - namePos.y()) < 10.0,
                 qPrintable(QString("state.y=%1 name.y=%2").arg(statePos.y()).arg(namePos.y())));
        // Machine and agent / harness type sit directly under the name.
        QVERIFY2(metaPos.y() > namePos.y() + 8.0,
                 qPrintable(QString("meta.y=%1 name.y=%2").arg(metaPos.y()).arg(namePos.y())));

        // "auto" must not appear anywhere inside the sidebar tab even with skipPermissions enabled.
        for (QQuickItem *child : tab->findChildren<QQuickItem *>()) {
            const QVariant t = child->property("text");
            if (t.isValid())
                QVERIFY2(t.toString().compare(QLatin1String("auto"), Qt::CaseInsensitive) != 0,
                         "Unexpected 'auto' label found in sidebar tab");
        }

        QVERIFY2(warnings.isEmpty(), qPrintable(warnings.join('\n')));
        delete window;
    }

#ifndef Q_OS_MACOS
    void linuxOmarchyCopyAndPasteInTerminal() {
        QTemporaryDir dir;
        // Print a known line, trap SIGINT so we can detect whether ^C was sent to the agent.
        Rig rig({{"claude",
                  {"/bin/sh", "-c",
                   "trap 'printf \"GOT_SIGINT\\n\"' INT; printf 'COPY_THIS_LINE\\n'; while IFS= read -r l; do printf 'ECHO:%s\\n' \"$l\"; done"}}});
        Backend &backend = *rig.backend;
        QTRY_VERIFY(rig.local()->connected());
        backend.create("local", "claude", dir.path(), "ClipTest");
        QTRY_COMPARE(backend.sessions().size(), 1);
        Session *s = backend.session(0);
        QVERIFY(s);

        TerminalView view;
        view.setSize(QSizeF(800, 400));
        view.setSession(s);
        QTRY_VERIFY(screen(s).contains("COPY_THIS_LINE"));

        auto *cb = QGuiApplication::clipboard();
        QVERIFY(cb);
        cb->setText("stale-clipboard");

        // Drag-select the first line ("COPY_THIS_LINE").
        QMouseEvent press(QEvent::MouseButtonPress, QPointF(2, 4), QPointF(2, 4),
                          Qt::LeftButton, Qt::LeftButton, Qt::NoModifier);
        QMouseEvent move(QEvent::MouseMove, QPointF(300, 4), QPointF(300, 4),
                         Qt::NoButton, Qt::LeftButton, Qt::NoModifier);
        QMouseEvent release(QEvent::MouseButtonRelease, QPointF(300, 4), QPointF(300, 4),
                            Qt::LeftButton, Qt::NoButton, Qt::NoModifier);
        QCoreApplication::sendEvent(&view, &press);
        QCoreApplication::sendEvent(&view, &move);
        QCoreApplication::sendEvent(&view, &release);
        QVERIFY(view.hasSelection());
        QVERIFY(view.selectedText().contains("COPY_THIS_LINE"));

        // Pressing Ctrl+C (what Omarchy Super+C sends) copies the selection and does NOT send SIGINT.
        QKeyEvent ctrlC1(QEvent::KeyPress, Qt::Key_C, Qt::ControlModifier);
        QCoreApplication::sendEvent(&view, &ctrlC1);
        QVERIFY(ctrlC1.isAccepted());
        QVERIFY(cb->text().contains("COPY_THIS_LINE"));
        // Selection stays intact so repeated Cmd+C / Ctrl+C presses keep copying instead of interrupting.
        QVERIFY(view.hasSelection());
        QKeyEvent ctrlC2(QEvent::KeyPress, Qt::Key_C, Qt::ControlModifier | Qt::MetaModifier);
        QCoreApplication::sendEvent(&view, &ctrlC2);
        QVERIFY(ctrlC2.isAccepted());
        QTest::qWait(150);
        QVERIFY(!screen(s).contains("GOT_SIGINT"));

        // Ctrl+V with MetaModifier still held (Omarchy Super+V) pastes cleanly into the agent.
        cb->setText("omarchy-super-v");
        QKeyEvent superCtrlV(QEvent::KeyPress, Qt::Key_V, Qt::ControlModifier | Qt::MetaModifier);
        QCoreApplication::sendEvent(&view, &superCtrlV);
        QVERIFY(superCtrlV.isAccepted());
        s->writeRaw("\r");
        QTRY_VERIFY(screen(s).contains("ECHO:omarchy-super-v"));

        // With NO selection, Super+Ctrl+C still does not send SIGINT, while plain Ctrl+C does.
        QVERIFY(!view.hasSelection());
        QKeyEvent superCtrlC(QEvent::KeyPress, Qt::Key_C, Qt::ControlModifier | Qt::MetaModifier);
        QCoreApplication::sendEvent(&view, &superCtrlC);
        QVERIFY(superCtrlC.isAccepted());
        QTest::qWait(150);
        QVERIFY(!screen(s).contains("GOT_SIGINT"));

        QKeyEvent plainCtrlC(QEvent::KeyPress, Qt::Key_C, Qt::ControlModifier);
        QCoreApplication::sendEvent(&view, &plainCtrlC);
        QVERIFY(plainCtrlC.isAccepted());
        QTRY_VERIFY(screen(s).contains("GOT_SIGINT"));
    }
#endif

    void hostRecoversFromHungSshAndRetryAbortsStuckConnect() {
        QTemporaryDir far;
        const QByteArray f = far.path().toUtf8();
        const QString allowFile = far.path() + "/allow";
        const QString pidPath = far.path() + "/ssh.pid";
        const QString sshScript = fakeSsh(
            far.path(),
            "if [ ! -f '" + f + "/allow' ]; then exec sleep 30; fi\n"
            "exec '" CREWD_PROGRAM "' --stdio --socket '" + f + "/remote.sock' --state '" + f + "/remote'\n");
        qputenv("CREW_SSH", sshScript.toLocal8Bit());

        const auto readPid = [&]() -> qint64 {
            QFile pf(pidPath);
            if (!pf.open(QIODevice::ReadOnly))
                return 0;
            return pf.readAll().trimmed().toLongLong();
        };

        // 1. A hung SSH handshake times out automatically, kills the stuck ssh
        //    process, and reconnects once the network recovers.
        Host host("far", Backend::sshCommand("far"), Backend::ssh("far"));
        host.setConnectTimeoutMs(300);
        host.start();
        QTRY_VERIFY(readPid() > 0);
        const qint64 hungPid = readPid();
        QCOMPARE(host.status(), QString("connecting"));

        QTRY_COMPARE_WITH_TIMEOUT(host.status(), QString("offline"), 3000);
        QVERIFY2(host.error().contains("Timed out", Qt::CaseInsensitive), qPrintable(host.error()));
        QTRY_VERIFY_WITH_TIMEOUT(::kill(pid_t(hungPid), 0) != 0, 3000);

        // Network returns: automatic retry connects without user intervention.
        QVERIFY(write(allowFile, "ok"));
        QTRY_VERIFY_WITH_TIMEOUT(host.connected(), 5000);
        QVERIFY(host.supportsPing());

        // 2. Manual retry() while a new attempt is actively hung in "connecting"
        //    must kill the stuck ssh immediately instead of no-oping.
        QFile::remove(allowFile);
        QFile::remove(pidPath);
        host.setConnectTimeoutMs(30000);
        host.retry();
        QTRY_VERIFY_WITH_TIMEOUT(readPid() > 0, 3000);
        const qint64 stuckPid = readPid();
        QCOMPARE(host.status(), QString("connecting"));

        QVERIFY(write(allowFile, "ok"));
        QFile::remove(pidPath);
        host.retry();
        QTRY_VERIFY_WITH_TIMEOUT(::kill(pid_t(stuckPid), 0) != 0, 3000);
        QTRY_VERIFY_WITH_TIMEOUT(host.connected(), 5000);
        QVERIFY(readPid() > 0 && readPid() != stuckPid);

        // Clean up the remote crewd started by the test.
        QProcess stop;
        stop.start(QStringLiteral(CREWD_PROGRAM),
                   {QStringLiteral("--stop"), QStringLiteral("--socket"), far.path() + "/remote.sock"});
        stop.waitForFinished(3000);
        qunsetenv("CREW_SSH");
    }

    void hostHeartbeatDetectsSilentDropAndNudgeWakesBackoff() {
        QTemporaryDir far;
        const QByteArray f = far.path().toUtf8();
        const QString modeFile = far.path() + "/mode";
        const QString pidPath = far.path() + "/ssh.pid";
        const QString welcomePath = far.path() + "/welcome.bin";

        // Build a raw length-prefixed CBOR welcome frame advertising ping support.
        const QCborMap welcome{{"t", "welcome"}, {"v", wire::protocolVersion}, {"ping", true},
                               {"id", "fake-remote-id"}, {"host", "far"}, {"home", far.path()}};
        const QByteArray cbor = welcome.toCborValue().toCbor();
        QByteArray frame;
        const quint32 n = quint32(cbor.size());
        frame.append(char((n >> 24) & 0xff));
        frame.append(char((n >> 16) & 0xff));
        frame.append(char((n >> 8) & 0xff));
        frame.append(char(n & 0xff));
        frame.append(cbor);
        QVERIFY(write(welcomePath, frame));

        const QString sshScript = fakeSsh(
            far.path(),
            "mode=$(cat '" + f + "/mode' 2>/dev/null || echo live)\n"
            "if [ \"$mode\" = blackhole ]; then cat '" + f + "/welcome.bin'; exec sleep 30; fi\n"
            "if [ \"$mode\" = fail ]; then echo 'No route to host' >&2; exit 255; fi\n"
            "exec '" CREWD_PROGRAM "' --stdio --socket '" + f + "/remote.sock' --state '" + f + "/remote'\n");
        qputenv("CREW_SSH", sshScript.toLocal8Bit());

        // 1. Live crewd answers ping with pong, keeping an idle connection healthy.
        QVERIFY(write(modeFile, "live"));
        Host host("far", Backend::sshCommand("far"), Backend::ssh("far"));
        host.setHeartbeatMs(100, 250);
        host.start();
        QTRY_VERIFY_WITH_TIMEOUT(host.connected(), 5000);
        QVERIFY(host.supportsPing());
        QTest::qWait(450);
        QVERIFY(host.connected());

        // 2. A silently blackholed connection (accepts welcome, never answers ping)
        //    is caught by the heartbeat watchdog and torn down.
        QVERIFY(write(modeFile, "blackhole"));
        QFile::remove(pidPath);
        host.retry();
        QTRY_VERIFY_WITH_TIMEOUT(host.connected(), 3000);
        QFile pf(pidPath);
        QVERIFY(pf.open(QIODevice::ReadOnly));
        const qint64 blackholePid = pf.readAll().trimmed().toLongLong();
        pf.close();
        QVERIFY(blackholePid > 0);

        // Next attempts fail quickly so Host enters retry backoff.
        bool sawTimeout = false;
        QObject::connect(&host, &Host::stateChanged, &host, [&] {
            if (host.status() == QLatin1String("offline")
                && host.error().contains(QLatin1String("timed out"), Qt::CaseInsensitive)) {
                sawTimeout = true;
            }
        });
        QVERIFY(write(modeFile, "fail"));
        QTRY_VERIFY_WITH_TIMEOUT(sawTimeout, 3000);
        QTRY_VERIFY_WITH_TIMEOUT(::kill(pid_t(blackholePid), 0) != 0, 3000);
        QTRY_COMPARE_WITH_TIMEOUT(host.status(), QString("offline"), 3000);

        // 3. Switch back to live and call nudge(): reconnects immediately
        //    without waiting out retry backoff.
        QVERIFY(write(modeFile, "live"));
        host.nudge(true);
        QTRY_VERIFY_WITH_TIMEOUT(host.connected(), 3000);

        QProcess stop;
        stop.start(QStringLiteral(CREWD_PROGRAM),
                   {QStringLiteral("--stop"), QStringLiteral("--socket"), far.path() + "/remote.sock"});
        stop.waitForFinished(3000);
        qunsetenv("CREW_SSH");
    }

    void tinyAsrLibraryAndHelpers() {
#if CREW_HAS_TINYASR
        QVERIFY(TinyAsrEngine::available());
        QVERIFY(TinyAsrEngine::libraryVersion() >= 10);
#endif
        const auto en = TinyAsrEngine::packForLanguage("en-US");
        QCOMPARE(en.fileName, QString("en-es-it-pt.tzf.gz"));
        QCOMPARE(en.langCode, QString("en"));
        const auto da = TinyAsrEngine::packForLanguage("da-DK");
        QCOMPARE(da.fileName, QString("nl-sv-no-da-is-af.tzf.gz"));
        QCOMPARE(da.langCode, QString("da"));
        const auto fallback = TinyAsrEngine::packForLanguage("xx-ZZ");
        QCOMPARE(fallback.fileName, QString("en-es-it-pt.tzf.gz"));
        QCOMPARE(fallback.langCode, QString("en"));

        const QJsonArray words{
            QJsonObject{{"text", "Check"}},
            QJsonObject{{"text", "FullDNA"}},
            QJsonObject{{"text", "."}, {"join", true}},
            QJsonObject{{"text", "Done"}},
        };
        QCOMPARE(TinyAsrEngine::joinWords(words), QString("Check FullDNA. Done"));

        // Round-trip gunzipFile on a real gzipped payload.
        QTemporaryDir dir;
        const QString gzPath = dir.path() + "/sample.bin.gz";
        const QString outPath = dir.path() + "/sample.bin";
        const QByteArray expected = QByteArray("hello tinyasr ").repeated(500);
        {
            QProcess gzip;
            gzip.start(QStringLiteral("gzip"), {QStringLiteral("-c")});
            QVERIFY(gzip.waitForStarted(3000));
            gzip.write(expected);
            gzip.closeWriteChannel();
            QVERIFY(gzip.waitForFinished(3000));
            QCOMPARE(gzip.exitCode(), 0);
            QVERIFY(write(gzPath, gzip.readAllStandardOutput()));
        }
        QString err;
        QVERIFY2(TinyAsrEngine::gunzipFile(gzPath, outPath, &err), qPrintable(err));
        QFile out(outPath);
        QVERIFY(out.open(QIODevice::ReadOnly));
        QCOMPARE(out.readAll(), expected);
    }

    void voiceUsesLocalSttInBridgedModeWithoutGeminiLive() {
        struct FakeLocalStt : LocalStt {
            using LocalStt::LocalStt;
            QString startedLang, title, description;
            QList<QByteArray> chunks;
            int flushed = 0, stopped = 0;

            void start(const QString &bcp47Language, const QString &t, const QString &d) override {
                startedLang = bcp47Language;
                title = t;
                description = d;
            }
            void updateContext(const QString &t, const QString &d) override {
                title = t;
                description = d;
            }
            void pushPcm(const QByteArray &pcm16) override { chunks << pcm16; }
            void flush() override { ++flushed; }
            void stop() override { ++stopped; }
        };

        FakeAgents agents;
        voice::Agent a1;
        a1.id = "a1";
        a1.name = "Crew Too";
        a1.agent = "claude";
        a1.state = "idle";
        a1.folder = "/home/mike/Code/crew";
        a1.computer = "mac";
        agents.list = {a1};

        // Ensure no Gemini Live WebSocket is ever opened in local STT mode.
        QWebSocketServer wsServer(QString(), QWebSocketServer::NonSecureMode);
        QVERIFY(wsServer.listen(QHostAddress::LocalHost));
        int wsConnections = 0;
        connect(&wsServer, &QWebSocketServer::newConnection, this, [&] {
            ++wsConnections;
            if (auto *p = wsServer.nextPendingConnection())
                p->deleteLater();
        });

        FakeLocalStt *fakeStt = nullptr;
        Voice::Options opts;
        opts.audio = false;
        opts.key = QString(); // Intentionally empty: local STT needs no Gemini key.
        opts.url = QUrl(QStringLiteral("ws://127.0.0.1:%1").arg(wsServer.serverPort()));
        opts.localStt = true;
        opts.makeLocalStt = [&](QObject *parent) -> LocalStt * {
            fakeStt = new FakeLocalStt(parent);
            return fakeStt;
        };

        Voice voice(&agents, opts);
        QStringList asked;
        voice.setSupervisorBridge(
            [&](const QString &msg, std::function<void(const QString &)> done) {
                asked << msg;
                done(QStringLiteral("All green."));
            },
            [] { return true; });

        voice.start();
        QVERIFY(fakeStt != nullptr);
        QCOMPARE(wsConnections, 0);
        QVERIFY(fakeStt->title.contains(QStringLiteral("Crew Too")));
        QCOMPARE(voice.state(), QString("connecting"));

        emit fakeStt->ready();
        QCOMPARE(voice.state(), QString("listening"));

        // Commit + EOU > 0.5 flushes utterance verbatim to Supervisor bridge.
        emit fakeStt->partial(QStringLiteral("check the build"));
        emit fakeStt->committed(QStringLiteral("Check the build."));
        emit fakeStt->endOfUtterance(0.92);
        QTRY_COMPARE_WITH_TIMEOUT(asked.size(), 1, 2000);
        QCOMPARE(asked.first(), QString("Check the build."));
        QCOMPARE(wsConnections, 0);

        // Agent list updates propagate context biasing to the active STT engine.
        voice::Agent a2;
        a2.id = "a2";
        a2.name = "FullDNA";
        a2.agent = "agy";
        a2.state = "idle";
        a2.folder = "/home/mike/Code/FullDNA";
        a2.computer = "devbox";
        agents.list.append(a2);
        emit agents.changed();
        QVERIFY(fakeStt->title.contains(QStringLiteral("FullDNA")));

        voice.setMuted(true);
        QCOMPARE(fakeStt->flushed, 1);
        voice.setVoiceOn(false);
        QVERIFY(fakeStt->stopped >= 1);
        QCOMPARE(voice.state(), QString("off"));
    }

    void kokoroTtsSpeakerMappingAndNormalization() {
#if CREW_HAS_KOKORO_TTS
        QVERIFY(KokoroTtsEngine::available());
#endif
        QCOMPARE(KokoroTtsEngine::speakerIdForVoice(QStringLiteral("Puck")), 18);
        QCOMPARE(KokoroTtsEngine::speakerIdForVoice(QStringLiteral("Kore")), 5);
        QCOMPARE(KokoroTtsEngine::speakerIdForVoice(QStringLiteral("Aoede")), 1);
        QCOMPARE(KokoroTtsEngine::speakerIdForVoice(QStringLiteral("Fenrir")), 14);
        QCOMPARE(KokoroTtsEngine::speakerIdForVoice(QStringLiteral("Leda")), 3);
        QCOMPARE(KokoroTtsEngine::speakerIdForVoice(QStringLiteral("bf_emma")), 21);
        QCOMPARE(KokoroTtsEngine::speakerIdForVoice(QStringLiteral("unknown-voice")), 18);

        const QString norm = KokoroTtsEngine::normalizeText(
            QStringLiteral("PR #19 passed 100% on FullDNA (v2.0.4) — `crewd` is OK!"));
        QVERIFY2(norm.contains(QStringLiteral("p r")), qPrintable(norm));
        QVERIFY2(norm.contains(QStringLiteral("number nineteen")), qPrintable(norm));
        QVERIFY2(norm.contains(QStringLiteral("one hundred percent")), qPrintable(norm));
        QVERIFY2(norm.contains(QStringLiteral("full d n a")), qPrintable(norm));
        QVERIFY2(norm.contains(QStringLiteral("crew d")), qPrintable(norm));
        QVERIFY2(!norm.contains(QChar('`')), qPrintable(norm));

        const float samples[3] = {-1.5f, 0.0f, 1.5f};
        const QByteArray pcm = KokoroTtsEngine::floatToPcm16(samples, 3);
        QCOMPARE(pcm.size(), 6);
        const auto *ints = reinterpret_cast<const int16_t *>(pcm.constData());
        QCOMPARE(ints[0], int16_t(-32767));
        QCOMPARE(ints[1], int16_t(0));
        QCOMPARE(ints[2], int16_t(32767));
    }

    void voiceUsesLocalTtsInBridgedModeWithoutGeminiKey() {
        struct FakeLocalStt : LocalStt {
            using LocalStt::LocalStt;
            void start(const QString &, const QString &, const QString &) override {}
            void updateContext(const QString &, const QString &) override {}
            void pushPcm(const QByteArray &) override {}
            void flush() override {}
            void stop() override {}
        };
        struct FakeLocalTts : LocalTts {
            using LocalTts::LocalTts;
            struct Req {
                int id;
                QString text;
                QString voice;
            };
            QList<Req> requests;
            int cancels = 0;

            void synthesize(int requestId, const QString &text, const QString &voiceName, float) override {
                requests << Req{requestId, text, voiceName};
            }
            void cancel() override { ++cancels; }
        };

        FakeAgents agents;
        FakeLocalStt *fakeStt = nullptr;
        FakeLocalTts *fakeTts = nullptr;
        Voice::Options opts;
        opts.audio = false;
        opts.key = QString(); // Zero Gemini API key — 100% local STT + TTS!
        opts.voiceName = QStringLiteral("Kore");
        opts.localStt = true;
        opts.localTts = true;
        opts.makeLocalStt = [&](QObject *parent) -> LocalStt * {
            fakeStt = new FakeLocalStt(parent);
            return fakeStt;
        };
        opts.makeLocalTts = [&](QObject *parent) -> LocalTts * {
            fakeTts = new FakeLocalTts(parent);
            return fakeTts;
        };

        Voice voice(&agents, opts);
        voice.setSupervisorBridge(
            [](const QString &, std::function<void(const QString &)> done) {
                done(QStringLiteral("Build is green. Ready to ship."));
            },
            [] { return true; });

        voice.start();
        QVERIFY(fakeStt != nullptr);
        emit fakeStt->ready();
        QCOMPARE(voice.state(), QString("listening"));

        emit fakeStt->committed(QStringLiteral("Status?"));
        emit fakeStt->endOfUtterance(0.95);
        QTRY_VERIFY_WITH_TIMEOUT(fakeTts != nullptr && !fakeTts->requests.isEmpty(), 2000);
        QCOMPARE(fakeTts->requests.first().voice, QString("Kore"));
        QCOMPARE(fakeTts->requests.first().text, QString("Build is green. Ready to ship."));

        const int reqId = fakeTts->requests.first().id;
        emit fakeTts->audioChunk(reqId, QByteArray(960, '\x02'));
        QCOMPARE(voice.audioReceived(), qint64(960));
        QCOMPARE(voice.state(), QString("speaking"));

        // Barge-in on partial local STT cancels local Kokoro synthesis.
        emit fakeStt->partial(QStringLiteral("Hold on"));
        QVERIFY(fakeTts->cancels >= 1);
        QCOMPARE(voice.state(), QString("listening"));
    }

    void sessionInspectorExtractsLiveActivityBgTasksAndQuestions() {
        // 1. Antigravity actively working: prefers specific in-progress tool line over generic spinner.
        {
            const std::vector<std::string> lines = {
                "○ Thought for 7.6s (Inspecting codebase components...)",
                "● Explored 3 files (observer.h, observer.cpp, session.cpp)",
                "○ Exploring 1 file (daemon.cpp) (ctrl+o to expand)",
                "⡿ Reading file...",
                "└ Tip: Press ? to see keyboard shortcuts.",
                "──────────────────────────────────────────",
                ">",
                "──────────────────────────────────────────",
                "esc to cancel                                Gemini Neon · high",
            };
            const auto insp = crewd::inspectScreen("agy", lines);
            QCOMPARE(QString::fromStdString(insp.inferredActivity), QString("working"));
            QCOMPARE(QString::fromStdString(insp.statusText), QString("Exploring 1 file (daemon.cpp)"));
            QCOMPARE(insp.bgTasks, 0);
            QCOMPARE(insp.awaitingReply, false);
        }

        // 2. Antigravity idle at prompt with 2 running background tasks.
        {
            const std::vector<std::string> lines = {
                "● Ran 2 commands (2 failed)",
                "Rebased PR #636 cleanly onto latest main; pre-push is running tests.",
                "──────────────────────────────────────────",
                ">",
                "──────────────────────────────────────────",
                "● [06:58:14] cd /home/dev/Code/FullDNA && git push running",
                "● [06:29:01] python3 serve_ada.py running",
                "──────────────────────────────────────────",
                "? for shortcuts                   Gemini Neon · high · 2 task(s) · /tasks",
            };
            const auto insp = crewd::inspectScreen("agy", lines);
            QCOMPARE(QString::fromStdString(insp.inferredActivity), QString("idle"));
            QVERIFY(QString::fromStdString(insp.statusText).contains("Rebased PR #636"));
            QCOMPARE(insp.bgTasks, 2);
            QCOMPARE(insp.awaitingReply, false);
        }

        // 3. Antigravity idle with upgrade banner and wrapped conversational question.
        {
            const std::vector<std::string> lines = {
                "Would you like me to forward your sidebar changes to weight on hetzner",
                "or trust the hetzner SSH host key so I can make the edits directly?",
                "┃ Upgrade to Antigravity CLI 1.5.31",
                "┃ esc to dismiss",
                "──────────────────────────────────────────",
                "> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)",
                "──────────────────────────────────────────",
                "? for shortcuts                          auto · Gemini Helium · high",
            };
            const auto insp = crewd::inspectScreen("agy", lines);
            QCOMPARE(QString::fromStdString(insp.inferredActivity), QString("idle"));
            QVERIFY(QString::fromStdString(insp.statusText).contains("Would you like me to forward"));
            QVERIFY(QString::fromStdString(insp.statusText).endsWith("directly?"));
            QCOMPARE(insp.awaitingReply, true);
        }

        // 4. Codex idle: extracts latest assistant summary rather than stale footer title.
        {
            const std::vector<std::string> lines = {
                "• Genome & Labs Brief",
                "Both briefs open expanded, and existing links still work.",
                "All 535 checks passed. Production is healthy.",
                "──────────────────────────────────────────",
                "› Ask Codex to do anything",
                "──────────────────────────────────────────",
                "GPT-6.3-Astra default · ~ · Audit repo for sensitive data · Main [default]",
                "← for agents · ? for shortcuts                            ⚠ 1 warning · f2 to view",
            };
            const auto insp = crewd::inspectScreen("codex", lines);
            QCOMPARE(QString::fromStdString(insp.inferredActivity), QString("idle"));
            QCOMPARE(QString::fromStdString(insp.statusText),
                     QString("All 535 checks passed. Production is healthy."));
            QCOMPARE(insp.awaitingReply, false);
        }

        // 5. Claude Code PreToolUse hook status extraction.
        {
            const auto bashEv = crewd::Value::map({
                {"tool_name", "Bash"},
                {"tool_input", crewd::Value::map({{"description", "Run desktop unit tests"}, {"command", "bin/test"}})},
            });
            QCOMPARE(QString::fromStdString(crewd::hookWorkingStatus(bashEv)),
                     QString("Running: Run desktop unit tests"));

            const auto editEv = crewd::Value::map({
                {"tool_name", "Edit"},
                {"tool_input", crewd::Value::map({{"file_path", "/home/dev/Code/crew/src/Sidebar.qml"}})},
            });
            QCOMPARE(QString::fromStdString(crewd::hookWorkingStatus(editEv)), QString("Editing Sidebar.qml"));
        }

        // 6. Session::apply parses new inspector fields and falls back to msg for older crewd.
        Session session(nullptr, QStringLiteral("s1"));
        session.apply(QCborMap{
            {"agent", "agy"}, {"dir", "/home/dev"}, {"name", "PerfectAlbum"},
            {"started", true}, {"running", true}, {"activity", "done"},
            {"msg", "Open Xcode on the Mac."},
        });
        QCOMPARE(session.statusText(), QString("Open Xcode on the Mac."));
        QCOMPARE(session.bgTasks(), 0);
        QCOMPARE(session.awaitingReply(), false);

        session.apply(QCborMap{
            {"agent", "agy"}, {"dir", "/home/dev"}, {"name", "Desktoper"},
            {"started", true}, {"running", true}, {"activity", "idle"},
            {"status", "Would you like me to forward your sidebar changes?"},
            {"bgTasks", 2}, {"awaitingReply", true}, {"lastActivityAt", qint64(1700000000000)},
        });
        QCOMPARE(session.statusText(), QString("Would you like me to forward your sidebar changes?"));
        QCOMPARE(session.bgTasks(), 2);
        QCOMPARE(session.awaitingReply(), true);
        QCOMPARE(session.lastActivityAt(), qint64(1700000000000));
    }
};

QTEST_MAIN(CrewTests)
#include "crew_tests.moc"
