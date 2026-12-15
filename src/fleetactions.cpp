// Fleet-wide agent actions relayed from the primary crewd (`fleet_action_req`):
// resolves agents and computers across every connected host so the Supervisor
// can read screens, answer prompts, and start/close/restart/rename agents on
// any computer.

#include "backend.h"

#include <QPointer>

namespace {

bool hostMatches(const Host *host, const QString &computer) {
    if (!host || computer.isEmpty())
        return true;
    return host->key().compare(computer, Qt::CaseInsensitive) == 0
        || host->crewdId().compare(computer, Qt::CaseInsensitive) == 0
        || host->name().contains(computer, Qt::CaseInsensitive);
}

QString formatCreateProblem(const QCborMap &problem) {
    const QString code = problem.value("code").toString();
    const QString arg = problem.value("arg").toString();
    if (code == QLatin1String("unknown"))
        return QStringLiteral("Unknown agent type \"%1\". Use claude, codex, or agy.").arg(arg);
    if (code == QLatin1String("noFolder"))
        return QStringLiteral("Folder doesn't exist: %1").arg(arg);
    if (code == QLatin1String("notFolder"))
        return QStringLiteral("Not a folder: %1").arg(arg);
    if (code == QLatin1String("cantStart"))
        return QStringLiteral("Couldn't start agent: %1").arg(arg);
    return code.isEmpty() ? QStringLiteral("Couldn't start agent.") : code;
}

} // namespace

void Backend::handleFleetAction(Host *source, const QCborMap &message) {
    QPointer<Host> origin(source);
    const auto reply = [origin, r = message.value("r")](QCborMap result) {
        if (!origin)
            return;
        result.insert(QStringLiteral("t"), QStringLiteral("fleet_action_res"));
        result.insert(QStringLiteral("r"), r);
        origin->send(result);
    };
    const auto fail = [&](const QString &why) { reply({{"ok", false}, {"error", why}}); };

    const QString action = message.value("action").toString().trimmed();
    const QString computer = message.value("computer").toString().trimmed();
    const bool confirmed = message.value("confirmed").toBool();

    if (action == QLatin1String("start")) {
        Host *targetHost = nullptr;
        if (computer.isEmpty()) {
            targetHost = source;
        } else {
            QList<Host *> matched;
            for (Host *h : std::as_const(m_hosts))
                if (hostMatches(h, computer))
                    matched.append(h);
            if (matched.isEmpty()) {
                fail(QStringLiteral("No computer called \"%1\".").arg(computer));
                return;
            }
            if (matched.size() > 1) {
                fail(QStringLiteral("Several computers match \"%1\". Be more specific.").arg(computer));
                return;
            }
            targetHost = matched.first();
        }
        if (!targetHost || !targetHost->connected()) {
            fail(QStringLiteral("%1 isn't connected.").arg(targetHost ? targetHost->name() : computer));
            return;
        }
        const QString agentType = message.value("agent").toString().trimmed();
        const QString dir = message.value("dir").toString().trimmed();
        const QString name = message.value("name").toString().trimmed();
        const bool skip = message.value("skip").toBool();
        if (skip && !confirmed) {
            const QString label = name.isEmpty() ? agentType : name;
            reply({{"ok", true},
                   {"needsApproval", true},
                   {"reason", QStringLiteral("unprompted")},
                   {"summary", QStringLiteral("Start %1 without permission prompts on %2 in %3")
                                   .arg(label, targetHost->name(), dir)},
                   {"target", QCborMap{{"host", targetHost->crewdId()},
                                       {"computer", targetHost->name()},
                                       {"agent", label}}}});
            return;
        }
        QPointer<Host> dest(targetHost);
        targetHost->request({{"t", "create"}, {"agent", agentType}, {"dir", dir}, {"name", name}, {"skip", skip}},
                            [reply, dest, agentType, dir, name](const QCborMap &res) {
            if (res.value("lost").toBool()) {
                reply({{"ok", false}, {"error", QStringLiteral("Lost connection while starting the agent.")}});
                return;
            }
            const QString id = res.value("id").toString();
            if (id.isEmpty()) {
                reply({{"ok", false}, {"error", formatCreateProblem(res.value("problem").toMap())}});
                return;
            }
            reply({{"ok", true},
                   {"id", id},
                   {"name", name.isEmpty() ? agentType : name},
                   {"agent", agentType},
                   {"dir", dir},
                   {"host", dest ? dest->crewdId() : QString()},
                   {"computer", dest ? dest->name() : QString()}});
        });
        return;
    }

    const QString spec = message.value("agent").toString().trimmed();
    if (spec.isEmpty()) {
        fail(QStringLiteral("Specify which agent."));
        return;
    }
    QList<Session *> found;
    for (Session *s : std::as_const(m_sessions)) {
        Host *h = s->host();
        if (!h || !hostMatches(h, computer))
            continue;
        if (s->id() == spec || s->name().compare(spec, Qt::CaseInsensitive) == 0)
            found.append(s);
    }
    if (found.isEmpty()) {
        fail(QStringLiteral("No agent called \"%1\"%2.")
                 .arg(spec, computer.isEmpty() ? QString() : QStringLiteral(" on ") + computer));
        return;
    }
    if (found.size() > 1) {
        QStringList which;
        for (Session *s : std::as_const(found))
            which << QStringLiteral("%1 on %2 (%3)").arg(s->name(), s->host()->name(), s->id());
        fail(QStringLiteral("Several agents are called \"%1\": %2. Use the id or computer.")
                 .arg(spec, which.join(QStringLiteral(", "))));
        return;
    }

    Session *target = found.first();
    Host *host = target->host();
    if (!host->connected()) {
        fail(QStringLiteral("%1 is on %2, which isn't connected.").arg(target->name(), host->name()));
        return;
    }

    const QCborMap targetMeta{{"host", host->crewdId()},
                              {"computer", host->name()},
                              {"session", target->id()},
                              {"agent", target->name()}};

    if (action == QLatin1String("peek")) {
        const int lines = qBound(1, int(message.contains(QStringLiteral("lines")) ? message.value("lines").toInteger(60) : 60), 200);
        const bool history = message.value("history").toBool();
        QPointer<Session> s(target);
        QPointer<Host> h(host);
        QCborMap req{{"t", "peek"}, {"id", target->id()}, {"lines", lines}};
        if (history)
            req.insert(QStringLiteral("history"), true);
        host->request(req, [reply, s, h](const QCborMap &res) {
            if (res.value("lost").toBool()) {
                reply({{"ok", false}, {"error", QStringLiteral("Lost connection while reading the screen.")}});
                return;
            }
            QCborMap out{{"ok", true},
                         {"lines", res.value("lines").toArray()},
                         {"id", s ? s->id() : QString()},
                         {"name", s ? s->name() : QString()},
                         {"host", h ? h->crewdId() : QString()},
                         {"computer", h ? h->name() : QString()},
                         {"running", s ? s->running() : false},
                         {"busy", s ? s->busy() : false},
                         {"phase", s ? s->phase() : QString()},
                         {"activity", s ? s->activity() : QString()},
                         {"observation", s ? s->observation() : QCborMap()}};
            if (res.contains(QStringLiteral("history")))
                out.insert(QStringLiteral("history"), res.value("history"));
            reply(out);
        });
        return;
    }

    if (action == QLatin1String("answer")) {
        const QString requestId = message.value("request").toString().trimmed();
        const QString choice = message.value("choice").toString().trimmed();
        if (requestId.isEmpty() || choice.isEmpty()) {
            fail(QStringLiteral("Both request and choice are required."));
            return;
        }
        const QString id = target->id();
        const QString name = target->name();
        const QString crewdId = host->crewdId();
        const QString compName = host->name();
        host->answer(id, requestId, choice, [reply, id, name, crewdId, compName](bool ok) {
            if (!ok) {
                reply({{"ok", false},
                       {"error", QStringLiteral("That prompt is no longer waiting or the choice didn't match.")}});
                return;
            }
            reply({{"ok", true}, {"id", id}, {"name", name}, {"host", crewdId}, {"computer", compName}});
        });
        return;
    }

    if (action == QLatin1String("close")) {
        if (target->running() && !confirmed) {
            reply({{"ok", true},
                   {"needsApproval", true},
                   {"reason", QStringLiteral("running")},
                   {"summary", QStringLiteral("Close running agent %1 on %2").arg(target->name(), host->name())},
                   {"target", targetMeta}});
            return;
        }
        const QString id = target->id();
        const QString name = target->name();
        const QString crewdId = host->crewdId();
        const QString compName = host->name();
        host->send({{"t", "close"}, {"id", id}});
        reply({{"ok", true}, {"id", id}, {"name", name}, {"host", crewdId}, {"computer", compName}});
        return;
    }

    if (action == QLatin1String("restart")) {
        if (target->busy() && !confirmed) {
            reply({{"ok", true},
                   {"needsApproval", true},
                   {"reason", QStringLiteral("busy")},
                   {"summary", QStringLiteral("Restart busy agent %1 on %2").arg(target->name(), host->name())},
                   {"target", targetMeta}});
            return;
        }
        host->send({{"t", "restart"}, {"id", target->id()}});
        reply({{"ok", true}, {"id", target->id()}, {"name", target->name()},
               {"host", host->crewdId()}, {"computer", host->name()}});
        return;
    }

    if (action == QLatin1String("rename")) {
        const QString name = message.value("name").toString().trimmed();
        if (name.isEmpty()) {
            fail(QStringLiteral("New name can't be empty."));
            return;
        }
        host->send({{"t", "rename"}, {"id", target->id()}, {"name", name}});
        reply({{"ok", true}, {"id", target->id()}, {"name", name},
               {"host", host->crewdId()}, {"computer", host->name()}});
        return;
    }

    fail(QStringLiteral("Unknown fleet action \"%1\".").arg(action));
}

void Backend::approveAction(const QString &hostKey, const QString &id, bool ok) {
    Host *host = hostByKey(hostKey);
    if (!host)
        host = primaryHost();
    if (!host || !host->connected())
        return;
    host->send({{"t", "approve_action"}, {"id", id}, {"ok", ok}});
}
