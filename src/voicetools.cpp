#include "voicetools.h"

#include <QFile>
#include <QJsonDocument>
#include <QRegularExpression>
#include <QTimer>

#include <algorithm>
#include <memory>

#include "backend.h"
#include "config.h"
#include "session.h"
#include "../crewd/config.h"

namespace voice {

namespace {

QString basename(const QString &folder) {
    const QStringList parts = folder.split('/', Qt::SkipEmptyParts);
    return parts.isEmpty() ? folder : parts.last();
}

QString withoutS(const QString &text) { return text.endsWith('s') ? text.chopped(1) : text; }

int distance(const QString &a, const QString &b) {
    QVector<int> previous(b.size() + 1), row(b.size() + 1);
    for (int j = 0; j <= b.size(); ++j)
        previous[j] = j;
    for (int i = 1; i <= a.size(); ++i) {
        row[0] = i;
        for (int j = 1; j <= b.size(); ++j)
            row[j] = std::min({previous[j] + 1, row[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)});
        std::swap(previous, row);
    }
    return previous[b.size()];
}

// Steps 3 to 5 of SPEC.md's matching, among some of the agents.
QList<int> byName(const QString &spoken, const QList<Agent> &agents, const QList<int> &among) {
    const QString wanted = normalize(spoken);
    if (wanted.isEmpty())
        return {};
    const auto names = [&](int i) { return QStringList{normalize(agents[i].name), normalize(basename(agents[i].folder))}; };
    const QList<std::function<bool(const QString &)>> steps{
        [&](const QString &name) { return name == wanted; },
        [&](const QString &name) { return withoutS(name) == withoutS(wanted); },
        [&](const QString &name) { return distance(name, wanted) <= (wanted.size() >= 5 ? 2 : 1); },
    };
    for (const auto &step : steps) {
        QList<int> hits;
        for (int i : among) {
            const QStringList candidates = names(i);
            if (std::any_of(candidates.begin(), candidates.end(), step))
                hits << i;
        }
        if (!hits.isEmpty())
            return hits;
    }
    return {};
}

} // namespace

QString normalize(const QString &spoken) {
    QString text = spoken.trimmed().toLower();
    if (text.startsWith(QLatin1String("the ")))
        text = text.mid(4);
    if (text.endsWith(QLatin1String(" agent")))
        text.chop(6);
    static const QRegularExpression separators(QStringLiteral("[\\s\\-_.]"));
    return text.remove(separators);
}

QList<int> match(const QString &spoken, const QList<Agent> &agents) {
    QList<int> all;
    for (int i = 0; i < agents.size(); ++i)
        all << i;

    QList<int> hits;
    for (int i : all)
        if (agents[i].id == spoken.trimmed())
            hits << i;
    if (!hits.isEmpty())
        return hits;

    static const QRegularExpression onComputer(QStringLiteral("^(.+?)(?:@|\\s+on\\s+)(.+)$"),
                                               QRegularExpression::CaseInsensitiveOption);
    if (const auto parts = onComputer.match(spoken.trimmed()); parts.hasMatch()) {
        const QString computer = normalize(parts.captured(2));
        QList<int> there;
        for (int i : all)
            if (normalize(agents[i].computer) == computer)
                there << i;
        hits = byName(parts.captured(1), agents, there);
        if (!hits.isEmpty())
            return hits;
    }
    return byName(spoken, agents, all);
}

bool destructive(const QString &text) {
    static const QList<QRegularExpression> patterns = [] {
        QList<QRegularExpression> list;
        for (const char *pattern : {
                 R"(\brm\s+(?:\S+\s+)*?--?[a-z]*[rf])",
                 R"(\bpush\b.*?\s(?:--force|-f\b))",
                 R"(\breset\s+(?:\S+\s+)*?--hard)",
                 R"(\bclean\s+(?:\S+\s+)*?-[a-z]*f)",
                 R"(\bbranch\s+(?:\S+\s+)*?-D\b)",
                 R"(\bdrop\s+(?:table|database|schema)\b)",
                 R"(\b(?:kubectl|terraform|tofu|helm|pulumi)\b.*\b(?:delete|destroy)\b)",
                 R"(\bdelete\s+from\b)",
                 R"(\btruncate\s+(?:table\s+)?\w)",
                 R"(^\W*(?:\w+\(\s*)?(?:delete|destroy|truncate)\b)",
                 R"(\boverwrit)",
                 R"(\b(?:npm|cargo|yarn|pnpm)\s+publish\b)",
                 R"(\btwine\s+upload\b)",
             })
            list << QRegularExpression(QString::fromLatin1(pattern), QRegularExpression::CaseInsensitiveOption);
        return list;
    }();
    return std::any_of(patterns.begin(), patterns.end(),
                       [&](const QRegularExpression &pattern) { return pattern.match(text).hasMatch(); });
}

QJsonArray declarations() {
    // SPEC.md is the one place they're written; the iPhone app reads the same.
    QFile spec(QStringLiteral(":/voice/SPEC.md"));
    if (!spec.open(QIODevice::ReadOnly))
        return {};
    static const QRegularExpression block(QStringLiteral("Declarations, given.*?```json\\n(.*?)```"),
                                          QRegularExpression::DotMatchesEverythingOption);
    const auto found = block.match(QString::fromUtf8(spec.readAll()));
    return QJsonDocument::fromJson(found.captured(1).toUtf8()).array();
}

QJsonArray textDeclarations() {
    QJsonArray out;
    for (const QJsonValue &v : declarations()) {
        QJsonObject obj = v.toObject();
        // NON_BLOCKING is a Gemini Live-only field; generateContent rejects it.
        obj.remove(QStringLiteral("behavior"));
        out.append(obj);
    }
    return out;
}

QString instruction(const QList<Agent> &agents) {
    QFile file(QStringLiteral(":/voice/prompt.md"));
    QString prompt = file.open(QIODevice::ReadOnly) ? QString::fromUtf8(file.readAll()).trimmed() : QString();
    QStringList roster;
    for (const Agent &agent : agents) {
        QString line = QStringLiteral("%1 (%2, %3, on %4): %5")
                           .arg(agent.name, agent.agent, agent.folder, agent.computer, agent.state);
        if (!agent.question.isEmpty())
            line += QStringLiteral(": \"%1\"").arg(agent.question);
        if (agent.focused)
            line += QStringLiteral(" (on screen)");
        roster << line;
    }
    return prompt + "\n\n"
        + (roster.isEmpty() ? QStringLiteral("There are no agents right now.")
                            : QStringLiteral("Agents right now: ") + roster.join(QStringLiteral("; ")));
}

QStringList vocabulary(const QList<Agent> &agents) {
    QStringList words{QStringLiteral("crew")};
    for (const Agent &agent : agents)
        for (const QString &word : {agent.name, basename(agent.folder), agent.computer})
            if (!word.isEmpty() && !words.contains(word, Qt::CaseInsensitive))
                words << word;
    return words.mid(0, 100);
}

QString stateOf(const Session *session) {
    if (!session->reachable())
        return QStringLiteral("unreachable");
    if (!session->started())
        return QStringLiteral("not started");
    if (!session->running())
        return QStringLiteral("exited");
    const QString phase = session->phase(), activity = session->activity();
    if (phase == "blocked" || activity == "blocked")
        return QStringLiteral("needs you");
    if (phase == "working" || activity == "working")
        return QStringLiteral("working");
    if (activity == "done")
        return QStringLiteral("done");
    return QStringLiteral("idle");
}

} // namespace voice

// The window's agents.

BackendAgents::BackendAgents(Backend *backend, QObject *parent) : VoiceAgents(parent), m_backend(backend) {
    connect(backend, &Backend::sessionsChanged, this, &BackendAgents::watch);
    connect(backend, &Backend::sessionsChanged, this, &VoiceAgents::changed);
    connect(backend, &Backend::currentChanged, this, &VoiceAgents::changed);
    connect(backend, &Backend::blocked, this, [this](QObject *object) {
        if (auto *session = qobject_cast<Session *>(object))
            m_asked[session->id()] = ++m_askCount;
    });
    watch();
}

void BackendAgents::watch() {
    for (QObject *object : m_backend->sessions()) {
        auto *session = static_cast<Session *>(object);
        connect(session, &Session::phaseChanged, this, &VoiceAgents::changed, Qt::UniqueConnection);
        connect(session, &Session::activityChanged, this, &VoiceAgents::changed, Qt::UniqueConnection);
        connect(session, &Session::nameChanged, this, &VoiceAgents::changed, Qt::UniqueConnection);
        connect(session, &Session::metaChanged, this, &VoiceAgents::changed, Qt::UniqueConnection);
        connect(session, &Session::damaged, this, &BackendAgents::sessionDamaged, Qt::UniqueConnection);
    }
}

void BackendAgents::sessionDamaged() {
    if (auto *session = qobject_cast<Session *>(sender()))
        emit screenChanged(session->id());
}

QList<voice::Agent> BackendAgents::agents() const {
    QList<voice::Agent> list;
    const QList<QObject *> sessions = m_backend->sessions();
    for (int i = 0; i < sessions.size(); ++i) {
        const auto *session = static_cast<Session *>(sessions[i]);
        voice::Agent agent;
        agent.id = session->id();
        agent.name = session->name();
        agent.agent = session->agentName();
        agent.folder = session->displayDirectory();
        agent.computer = session->host() ? session->host()->name() : QString();
        agent.state = voice::stateOf(session);
        if (agent.state == "needs you") {
            agent.question = session->message();
            if (agent.question.isEmpty())
                agent.question = session->kind() == "permission" ? QStringLiteral("permission to go on")
                    : session->kind() == "auth"                  ? QStringLiteral("signing in")
                                                                 : QStringLiteral("an answer");
        }
        agent.observation = session->observation().toJsonObject();
        agent.focused = i == m_backend->current();
        if (session->hasScreen() && session->cols() > 0) {
            const int total = session->scrollbackLines() + session->rows();
            const int stop = qMax(0, total - 120);
            QStringList tail;
            for (int line = total - 1; line >= stop && tail.size() < 8; --line) {
                QString text = session->text(line, 0, line, session->cols() - 1);
                while (!text.isEmpty() && text.back().isSpace())
                    text.chop(1);
                if (!text.trimmed().isEmpty())
                    tail << text;
            }
            if (!tail.isEmpty()) {
                std::reverse(tail.begin(), tail.end());
                QString joined = tail.join('\n');
                if (joined.size() > 600)
                    joined = joined.right(600);
                agent.screenTail = joined;
            }
        }
        list << agent;
    }
    return list;
}

Session *BackendAgents::find(const QString &id) const {
    for (QObject *object : m_backend->sessions())
        if (auto *session = static_cast<Session *>(object); session->id() == id)
            return session;
    return nullptr;
}

void BackendAgents::answer(const QString &id, const QString &request, const QString &choice,
                           std::function<void(bool)> done) {
    auto *session = find(id);
    if (!session || !session->host() || session->phase() != "blocked") {
        done(false);
        return;
    }
    session->host()->answer(id, request, choice, done);
}

void BackendAgents::screen(const QString &id, std::function<void(const QStringList &)> done) {
    Session *session = find(id);
    if (!session) {
        done({});
        return;
    }
    const auto rows = [guard = QPointer<Session>(session)] {
        QStringList lines;
        if (!guard || !guard->hasScreen())
            return lines;
        // Include scrollback + visible screen (up to 200 non-blank lines from
        // the bottom) so long errors or plans that scrolled up aren't cut off.
        const int total = guard->scrollbackLines() + guard->rows();
        const int cols = guard->cols();
        if (cols <= 0 || total <= 0)
            return lines;
        const int stop = qMax(0, total - 600);
        for (int line = total - 1; line >= stop && lines.size() < 200; --line) {
            QString text = guard->text(line, 0, line, cols - 1);
            while (!text.isEmpty() && text.back().isSpace())
                text.chop(1);
            if (!text.trimmed().isEmpty())
                lines << text;
        }
        std::reverse(lines.begin(), lines.end());
        return lines;
    };
    if (session->hasScreen() || !session->started() || !session->running() || !session->reachable()) {
        done(rows());
        return;
    }
    // Prefer crewd's non-intrusive `peek` RPC so unshown agents are read with
    // scrollback, without attaching or resizing their terminal.
    if (Host *host = session->host(); host && host->supportsPeek()) {
        host->peek(session->id(), 120, done);
        return;
    }
    // Fallback for older crewds without `peek`: temporarily attach.
    auto *shown = qobject_cast<Session *>(m_backend->currentSession());
    const bool sized = shown && shown->hasScreen();
    session->attach(sized ? shown->rows() : 40, sized ? shown->cols() : 120);
    auto *waiting = new QObject(this);
    auto finish = [waiting, rows, done] {
        done(rows());
        waiting->deleteLater();
    };
    auto fired = std::make_shared<bool>(false);
    const auto once = [fired, finish] {
        if (!*fired) {
            *fired = true;
            finish();
        }
    };
    connect(session, &Session::damaged, waiting, once);
    QTimer::singleShot(800, waiting, once);
}

void BackendAgents::say(const QString &id, const QString &text) {
    Session *session = find(id);
    if (!session)
        return;
    session->paste(text);
    // Enter on its own, a moment later, so the agent sees the paste end
    // before it's submitted.
    QTimer::singleShot(100, session, [session] {
        if (session->reachable() && session->running() && session->activity() != "blocked")
            session->key(VTERM_KEY_ENTER, VTERM_MOD_NONE);
    });
}

void BackendAgents::press(const QString &id, const QByteArray &keys) {
    if (Session *session = find(id))
        session->writeRaw(keys);
}

void BackendAgents::focus(const QString &id) {
    if (Session *session = find(id))
        m_backend->setCurrent(int(m_backend->sessions().indexOf(session)));
}

void BackendAgents::close(const QString &id) {
    if (Session *session = find(id))
        m_backend->close(int(m_backend->sessions().indexOf(session)));
}

QList<voice::Computer> BackendAgents::computers() const {
    QList<voice::Computer> list;
    for (QObject *object : m_backend->hosts()) {
        const auto *host = static_cast<Host *>(object);
        list << voice::Computer{host->key(), host->name(), host->connected(), host->recentDirectories()};
    }
    return list;
}

void BackendAgents::create(const QString &computerKey, const QString &agent, const QString &folder, const QString &name,
                           bool skipPermissions,
                           std::function<void(const QString &error, const QString &createdName)> done) {
    m_backend->createAgent(computerKey, agent, folder, name, skipPermissions, std::move(done));
}

QJsonObject BackendAgents::config(const QString &action, const QString &target, const QString &key,
                                  const QJsonValue &value) {
    if (!m_backend || !m_backend->config())
        return QJsonObject{{QStringLiteral("ok"), false}, {QStringLiteral("error"), QStringLiteral("config isn't available")}};
    return m_backend->config()->handleRequest(action, target, key, value);
}

QJsonObject BackendAgents::notifyUser(const QString &title, const QString &message, const QString &target) {
    if (!m_backend)
        return QJsonObject{{QStringLiteral("ok"), false},
                           {QStringLiteral("error"), QStringLiteral("notifications aren't available")}};
    return m_backend->notifyUser(title, message, target, QStringLiteral("Supervisor"), QStringLiteral("supervisor"));
}

QString BackendAgents::lastAsked() const {
    QString best;
    qint64 latest = -1;
    for (const voice::Agent &agent : agents())
        if (agent.state == "needs you" && m_asked.value(agent.id, 0) > latest) {
            latest = m_asked.value(agent.id, 0);
            best = agent.id;
        }
    return best;
}

// The tools.

VoiceTools::VoiceTools(VoiceAgents *agents, QObject *parent) : QObject(parent), m_agents(agents) {}

int VoiceTools::resolve(const QString &spoken, const QList<voice::Agent> &agents, QJsonObject *problem) const {
    const QList<int> hits = voice::match(spoken, agents);
    if (hits.size() == 1)
        return hits.first();
    if (hits.isEmpty()) {
        QJsonArray names;
        for (const voice::Agent &agent : agents)
            names.append(agent.name);
        *problem = {{"error", QStringLiteral("no agent called %1").arg(spoken)}, {"agents", names}};
    } else {
        QJsonArray candidates;
        for (int i : hits)
            candidates.append(QStringLiteral("%1 on %2").arg(agents[i].name, agents[i].computer));
        *problem = {{"error", QStringLiteral("which one?")}, {"candidates", candidates}};
    }
    return -1;
}

void VoiceTools::call(const QString &name, const QJsonObject &args, const Done &done) {
    if (name == "list_agents") {
        QJsonArray list;
        for (const voice::Agent &agent : m_agents->agents()) {
            QJsonObject entry{{"name", agent.name},         {"agent", agent.agent}, {"folder", agent.folder},
                              {"computer", agent.computer}, {"state", agent.state}, {"focused", agent.focused}};
            if (!agent.question.isEmpty())
                entry.insert("question", agent.question);
            if (!agent.observation.isEmpty())
                entry.insert("observation", agent.observation);
            if (!agent.screenTail.isEmpty())
                entry.insert("screen_tail", agent.screenTail);
            list.append(entry);
        }
        QJsonArray computers;
        for (const voice::Computer &comp : m_agents->computers()) {
            QJsonArray recent;
            for (const QString &path : comp.recent)
                recent.append(path);
            computers.append(QJsonObject{{"name", comp.name}, {"connected", comp.connected}, {"recent", recent}});
        }
        QJsonObject response{{"agents", list}};
        if (!computers.isEmpty())
            response.insert("computers", computers);
        done(response, tr("listed the agents"));
    } else if (name == "read") {
        read(args, done);
    } else if (name == "say") {
        say(args, done);
    } else if (name == "answer") {
        answer(args, done);
    } else if (name == "focus") {
        const QList<voice::Agent> agents = m_agents->agents();
        QJsonObject problem;
        const int index = resolve(args.value("agent").toString(), agents, &problem);
        if (index < 0) {
            done(problem, {});
            return;
        }
        m_agents->focus(agents[index].id);
        done({{"ok", true}}, tr("showed %1").arg(agents[index].name));
    } else if (name == "close") {
        close(args, done);
    } else if (name == "create") {
        create(args, done);
    } else if (name == "config") {
        config(args, done);
    } else if (name == "notify_user") {
        notifyUser(args, done);
    } else {
        done({{"error", QStringLiteral("no tool called %1").arg(name)}}, {});
    }
}

void VoiceTools::close(const QJsonObject &args, const Done &done) {
    const QList<voice::Agent> agents = m_agents->agents();
    QJsonObject problem;
    const int index = resolve(args.value("agent").toString(), agents, &problem);
    if (index < 0) {
        done(problem, {});
        return;
    }
    const voice::Agent &agent = agents[index];
    // Closing stops it, whatever it was doing: always read back first.
    if (!args.value("confirmed").toBool()) {
        const QString readback = QStringLiteral("Close %1 on %2? It stops the agent and takes it off the list.")
                                     .arg(agent.name, agent.computer);
        done({{"needs_confirmation", true}, {"readback", readback}}, tr("asked to confirm: %1").arg(readback));
        return;
    }
    m_agents->close(agent.id);
    done({{"ok", true}}, tr("closed %1").arg(agent.name));
}

void VoiceTools::config(const QJsonObject &args, const Done &done) {
    const QString action = args.value("action").toString().trimmed().toLower();
    const QString target = args.value("target").toString().trimmed().toLower();
    const QString key = args.value("key").toString().trimmed();
    QJsonValue value = args.value("value");
    if (value.isString()) {
        const crewd::Value parsed = crewd::config::parseCliValue(value.toString().toStdString());
        const crewd::Value wrapped = crewd::Value::map({{"v", parsed}});
        value = QJsonDocument::fromJson(QByteArray::fromStdString(wrapped.toJson())).object().value(QStringLiteral("v"));
    }
    const QJsonObject res = m_agents->config(action, target, key, value);
    if (!res.value("ok").toBool()) {
        done(QJsonObject{{"error", res.value("error").toString(QStringLiteral("config failed"))}}, {});
        return;
    }
    if (action == "set")
        done(res, tr("updated %1 %2").arg(target, key));
    else
        done(res, tr("checked settings"));
}

void VoiceTools::notifyUser(const QJsonObject &args, const Done &done) {
    const QString message = args.value("message").toString().trimmed();
    if (message.isEmpty()) {
        done(QJsonObject{{QStringLiteral("error"), QStringLiteral("message is required")}}, {});
        return;
    }
    const QString title = args.value("title").toString().trimmed();
    const QString target = args.value("target").toString().trimmed().toLower();
    const QJsonObject res = m_agents->notifyUser(title, message, target.isEmpty() ? QStringLiteral("all") : target);
    if (!res.value("ok").toBool()) {
        done(QJsonObject{{QStringLiteral("error"), res.value("error").toString(QStringLiteral("notification failed"))}},
             {});
        return;
    }
    const QString resolvedTarget = res.value("target").toString(QStringLiteral("all"));
    const QString action = resolvedTarget == QLatin1String("phone")   ? tr("sent phone notification")
                         : resolvedTarget == QLatin1String("desktop") ? tr("sent desktop notification")
                                                                      : tr("sent notification");
    done(res, action);
}

void VoiceTools::create(const QJsonObject &args, const Done &done) {
    const QString rawAgent = voice::normalize(args.value("agent").toString());
    QString kind, label;
    if (rawAgent == "claude" || rawAgent == "claudecode") {
        kind = QStringLiteral("claude");
        label = QStringLiteral("Claude Code");
    } else if (rawAgent == "codex") {
        kind = QStringLiteral("codex");
        label = QStringLiteral("Codex");
    } else if (rawAgent == "agy" || rawAgent == "antigravity") {
        kind = QStringLiteral("agy");
        label = QStringLiteral("Antigravity");
    } else {
        done({{"error", QStringLiteral("Crew runs Claude Code, Codex, or agy.")}}, {});
        return;
    }

    const QList<voice::Computer> computers = m_agents->computers();
    const QList<voice::Agent> agents = m_agents->agents();
    const QString spokenComputer = args.value("computer").toString().trimmed();
    int compIndex = -1;
    if (!spokenComputer.isEmpty()) {
        const QString want = voice::normalize(spokenComputer);
        QList<int> hits;
        for (int i = 0; i < computers.size(); ++i)
            if (computers[i].name.compare(spokenComputer, Qt::CaseInsensitive) == 0
                || computers[i].key.compare(spokenComputer, Qt::CaseInsensitive) == 0
                || voice::normalize(computers[i].name) == want)
                hits << i;
        if (hits.isEmpty())
            for (int i = 0; i < computers.size(); ++i)
                if (voice::normalize(computers[i].name).contains(want))
                    hits << i;
        if (hits.size() == 1) {
            compIndex = hits.first();
        } else if (hits.isEmpty()) {
            QJsonArray names;
            for (const voice::Computer &c : computers)
                names.append(c.name);
            done({{"error", QStringLiteral("no computer called %1").arg(spokenComputer)}, {"computers", names}}, {});
            return;
        } else {
            QJsonArray candidates;
            for (int i : hits)
                candidates.append(computers[i].name);
            done({{"error", QStringLiteral("which computer?")}, {"candidates", candidates}}, {});
            return;
        }
    } else {
        // Default to the focused agent's computer if connected, else the only
        // connected computer.
        for (const voice::Agent &a : agents) {
            if (!a.focused)
                continue;
            for (int i = 0; i < computers.size(); ++i)
                if (computers[i].connected && computers[i].name == a.computer)
                    compIndex = i;
            break;
        }
        if (compIndex < 0) {
            QList<int> connected;
            for (int i = 0; i < computers.size(); ++i)
                if (computers[i].connected)
                    connected << i;
            if (connected.size() == 1) {
                compIndex = connected.first();
            } else if (connected.isEmpty()) {
                done({{"error", QStringLiteral("no computer is connected")}}, {});
                return;
            } else {
                QJsonArray names;
                for (int i : connected)
                    names.append(computers[i].name);
                done({{"error", QStringLiteral("which computer?")}, {"computers", names}}, {});
                return;
            }
        }
    }

    const voice::Computer comp = computers[compIndex];
    if (!comp.connected) {
        done({{"error", QStringLiteral("%1 can't be reached right now").arg(comp.name)}}, {});
        return;
    }

    // Match bare project names against recent folders first, then existing
    // agents on this computer, so saying "FullDNA" resolves to "~/Projects/FullDNA".
    QString folder = args.value("folder").toString().trimmed();
    if (!folder.isEmpty() && !folder.startsWith('~') && !folder.startsWith('/') && !folder.contains('/')) {
        const QString want = voice::normalize(folder);
        const auto matchBasename = [&](const QStringList &pool) {
            QStringList matched;
            for (const QString &path : pool) {
                QString base = path;
                while (base.size() > 1 && base.endsWith('/'))
                    base.chop(1);
                const int slash = base.lastIndexOf('/');
                if (slash >= 0)
                    base = base.mid(slash + 1);
                if (!base.isEmpty() && voice::normalize(base) == want)
                    matched << path;
            }
            return matched;
        };
        const QStringList recentHits = matchBasename(comp.recent);
        if (recentHits.size() == 1) {
            folder = recentHits.first();
        } else if (recentHits.isEmpty()) {
            QStringList agentFolders;
            for (const voice::Agent &a : agents)
                if (a.computer == comp.name && !a.folder.isEmpty() && !agentFolders.contains(a.folder))
                    agentFolders << a.folder;
            const QStringList agentHits = matchBasename(agentFolders);
            if (agentHits.size() == 1)
                folder = agentHits.first();
        }
    }

    const QString displayName = args.value("name").toString().trimmed();
    const bool skip = args.value("skip_permissions").toBool();
    const QString shownFolder = folder.isEmpty() ? QStringLiteral("~") : folder;
    if (skip && !args.value("confirmed").toBool()) {
        const QString readback = QStringLiteral("Start %1 in %2 on %3 with permission prompts off?")
                                     .arg(label, shownFolder, comp.name);
        done({{"needs_confirmation", true}, {"readback", readback}}, tr("asked to confirm: %1").arg(readback));
        return;
    }

    m_agents->create(comp.key, kind, folder, displayName, skip,
                     [label, shownFolder, comp, done](const QString &error, const QString &createdName) {
                         if (!error.isEmpty()) {
                             done({{"error", error}}, {});
                             return;
                         }
                         const QString finalName = createdName.isEmpty() ? label : createdName;
                         done({{"ok", true},
                               {"name", finalName},
                               {"agent", label},
                               {"folder", shownFolder},
                               {"computer", comp.name}},
                              tr("started %1 on %2").arg(finalName, comp.name));
                     });
}

void VoiceTools::read(const QJsonObject &args, const Done &done) {
    const QList<voice::Agent> agents = m_agents->agents();
    QJsonObject problem;
    const int index = resolve(args.value("agent").toString(), agents, &problem);
    if (index < 0) {
        done(problem, {});
        return;
    }
    const voice::Agent agent = agents[index];
    const int lines = qBound(1, args.value("lines").toInt(40), 120);
    m_agents->screen(agent.id, [agent, lines, done](const QStringList &rows) {
        QStringList kept;
        for (const QString &row : rows) {
            QString line = row;
            while (!line.isEmpty() && line.back().isSpace())
                line.chop(1);
            if (!line.trimmed().isEmpty())
                kept << line;
        }
        QJsonObject response{{"name", agent.name}, {"state", agent.state},
                             {"screen", kept.mid(qMax(0, int(kept.size()) - lines)).join('\n')}};
        if (!agent.question.isEmpty())
            response.insert("question", agent.question);
        if (!agent.observation.isEmpty())
            response.insert("observation", agent.observation);
        done(response, tr("read %1").arg(agent.name));
    });
}

void VoiceTools::say(const QJsonObject &args, const Done &done) {
    const QList<voice::Agent> agents = m_agents->agents();
    QJsonObject problem;
    const int index = resolve(args.value("agent").toString(), agents, &problem);
    if (index < 0) {
        done(problem, {});
        return;
    }
    const voice::Agent &agent = agents[index];
    const QString text = args.value("text").toString().trimmed();
    if (text.isEmpty()) {
        done({{"error", QStringLiteral("nothing to say")}}, {});
        return;
    }
    if (agent.state == "needs you") {
        done({{"error", "Use answer for a verified prompt, or open the terminal."}}, {});
        return;
    }
    if (voice::destructive(text) && !args.value("confirmed").toBool()) {
        const QString readback = QStringLiteral("Tell %1: %2").arg(agent.name, text);
        done({{"needs_confirmation", true}, {"readback", readback}}, tr("asked to confirm: %1").arg(readback));
        return;
    }
    m_agents->say(agent.id, text);
    m_actedOn = agent.id;
    emit acted(agent.id);
    done({{"ok", true}}, tr("sent %1: %2").arg(agent.name, text));
}

void VoiceTools::answer(const QJsonObject &args, const Done &done) {
    const QList<voice::Agent> agents = m_agents->agents();
    int index = -1;
    if (const QString spoken = args.value("agent").toString(); !spoken.trimmed().isEmpty()) {
        QJsonObject problem;
        index = resolve(spoken, agents, &problem);
        if (index < 0) {
            done(problem, {});
            return;
        }
    } else {
        QString id = m_agents->lastAsked();
        for (int i = 0; i < agents.size() && index < 0; ++i)
            if (id.isEmpty() ? agents[i].state == "needs you" : agents[i].id == id)
                index = i;
    }
    if (index < 0 || agents[index].state != "needs you") {
        done({{"error", QStringLiteral("nothing is waiting for an answer")}}, {});
        return;
    }
    const voice::Agent agent = agents[index];
    const QString request = args.value("request").toString();
    const auto prompt = agent.observation.value("request").toObject();
    if (request.isEmpty() || request != prompt.value("id").toString()) {
        done({{"error", "Missing or stale request. Read the current prompt and ask again."}}, {});
        return;
    }
    QString choice = args.value("choice").toString().trimmed().toLower();
    if (choice == "y") choice = "yes";
    if (choice == "n") choice = "no";
    const bool confirmed = args.value("confirmed").toBool();
    QPointer<VoiceTools> guard(this);
    m_agents->screen(agent.id, [this, guard, agent, request, choice, confirmed, done](const QStringList &rows) {
        if (!guard)
            return;
        if (rows.isEmpty() && choice != "no") {
            done({{"error", "Could not read the prompt. Open the terminal."}}, {});
            return;
        }
        QString risky = voice::destructive(agent.question) ? agent.question : QString();
        for (const auto &row : rows.mid(qMax(0, rows.size() - 12)))
            if (risky.isEmpty() && voice::destructive(row.trimmed()))
                risky = row.trimmed();
        if (choice != "no" && !confirmed && !risky.isEmpty()) {
            static const QRegularExpression allowBash(QStringLiteral(R"(^Allow\s+Bash\((.*)\)\??$)"));
            if (const auto m = allowBash.match(risky); m.hasMatch())
                risky = QStringLiteral("run ") + m.captured(1);
            else if (risky.startsWith(QLatin1String("Allow ")))
                risky = risky.mid(6);
            done({{"needs_confirmation", true}, {"readback", QStringLiteral("%1 wants to %2").arg(agent.name, risky)}},
                 tr("asked to confirm: %1").arg(agent.name));
            return;
        }
        m_agents->answer(agent.id, request, choice, [this, guard, agent, choice, done](bool ok) {
            if (!guard)
                return;
            if (!ok) {
                done({{"error", "Could not verify submission. Inspect the terminal before trying again."}}, {});
                return;
            }
            m_actedOn = agent.id;
            emit acted(agent.id);
            done({{"ok", true}}, tr("answered %1: %2").arg(agent.name, choice));
        });
    });
}

// Announcements.

void VoiceAnnouncer::update(const QList<voice::Agent> &agents, qint64 now) {
    for (const voice::Agent &agent : agents) {
        const QString was = m_states.value(agent.id);
        m_states.insert(agent.id, agent.state);
        // A new turn supersedes both pending questions and completion notices.
        if (was != agent.state)
            m_queue.removeIf([&](const Line &line) { return line.id == agent.id; });
        if (!m_seen || was == agent.state)
            continue;
        const bool needsYou = agent.state == "needs you";
        const bool done = was == "working" && agent.state == "done";
        if (!needsYou && !done)
            continue;
        // The person knows: their own instruction to it just did this.
        if (agent.id == m_actedId && now - m_actedAt < 3000)
            continue;
        m_queue.removeIf([&](const Line &line) { return line.id == agent.id; });
        const QString text = needsYou ? (agent.question.isEmpty()
                                             ? QStringLiteral("[crew] %1 needs you").arg(agent.name)
                                             : QStringLiteral("[crew] %1 needs you: %2").arg(agent.name, agent.question))
                                      : QStringLiteral("[crew] %1 is done").arg(agent.name);
        m_queue << Line{agent.id, text, needsYou};
    }
    m_seen = true;
}

void VoiceAnnouncer::seedWaiting(const QList<voice::Agent> &agents) {
    for (const voice::Agent &agent : agents) {
        m_states.insert(agent.id, agent.state);
        if (agent.state != "needs you")
            continue;
        m_queue.removeIf([&](const Line &line) { return line.id == agent.id; });
        const QString text = agent.question.isEmpty()
                                 ? QStringLiteral("[crew] %1 needs you").arg(agent.name)
                                 : QStringLiteral("[crew] %1 needs you: %2").arg(agent.name, agent.question);
        m_queue << Line{agent.id, text, true};
    }
    m_seen = true;
}

void VoiceAnnouncer::acted(const QString &id, qint64 now) {
    m_actedId = id;
    m_actedAt = now;
}

QString VoiceAnnouncer::take(QStringList *ids, bool *hadNeedsYou) {
    std::stable_sort(m_queue.begin(), m_queue.end(),
                     [](const Line &a, const Line &b) { return a.needsYou && !b.needsYou; });
    QStringList lines;
    bool anyNeedsYou = false;
    for (const Line &line : std::as_const(m_queue)) {
        lines << line.text;
        if (line.needsYou)
            anyNeedsYou = true;
        if (ids)
            *ids << line.id;
    }
    if (hadNeedsYou)
        *hadNeedsYou = anyNeedsYou;
    m_queue.clear();
    return lines.join('\n');
}
