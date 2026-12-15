// Messages between agents (`crewd --send`): the window finds the agent a
// message is for on any computer, and hands it to that computer's crewd,
// which keeps it until it's approved and its agent is idle.

#include "backend.h"

#include <QPointer>

void Backend::setAskBeforeAgentMessages(bool ask) {
    if (ask == m_askBeforeAgentMessages)
        return;
    m_askBeforeAgentMessages = ask;
    emit askBeforeAgentMessagesChanged();
    m_saveLater.start();
    for (Host *host : std::as_const(m_hosts))
        sendMessagePolicy(host);
}

void Backend::sendMessagePolicy(Host *host) {
    if (host && host->connected() && host->supportsMessages())
        host->send({{"t", "message_policy"}, {"ask", m_askBeforeAgentMessages}});
}

void Backend::handleAgentSend(Host *source, const QCborMap &message) {
    QPointer<Host> origin(source);
    const auto reply = [origin, r = message.value("r")](QCborMap result) {
        if (!origin)
            return;
        result.insert(QStringLiteral("t"), QStringLiteral("agent_send_res"));
        result.insert(QStringLiteral("r"), r);
        origin->send(result);
    };
    const auto fail = [&](const QString &why) { reply({{"ok", false}, {"error", why}}); };

    auto from = message.value("from").toMap();
    from.insert(QStringLiteral("computer"), source->name());
    const QString fromId = from.value("id").toString();
    const QString to = message.value("to").toString().trimmed();
    const QString computer = message.value("computer").toString().trimmed();

    QList<Session *> found;
    for (Session *s : std::as_const(m_sessions)) {
        Host *host = s->host();
        if (!host || (host == source && s->id() == fromId))
            continue;
        if (!computer.isEmpty() && host->key().compare(computer, Qt::CaseInsensitive) != 0 &&
            !host->name().contains(computer, Qt::CaseInsensitive))
            continue;
        if (s->id() == to || s->name().compare(to, Qt::CaseInsensitive) == 0)
            found.append(s);
    }
    if (found.isEmpty()) {
        fail(QStringLiteral("No agent called \"%1\"%2. `crewd --agents` lists them.")
                 .arg(to, computer.isEmpty() ? QString() : QStringLiteral(" on ") + computer));
        return;
    }
    if (found.size() > 1) {
        QStringList which;
        for (Session *s : std::as_const(found))
            which << QStringLiteral("%1 on %2 (%3)").arg(s->name(), s->host()->name(), s->id());
        fail(QStringLiteral("Several agents are called \"%1\": %2. Use the id, or --computer.")
                 .arg(to, which.join(QStringLiteral(", "))));
        return;
    }
    Session *target = found.first();
    Host *host = target->host();
    if (!host->connected()) {
        fail(QStringLiteral("%1 is on %2, which isn't connected.").arg(target->name(), host->name()));
        return;
    }
    if (!host->supportsMessages()) {
        fail(QStringLiteral("%1 is on %2, whose crewd is too old for messages. Update it from Crew.")
                 .arg(target->name(), host->name()));
        return;
    }
    QPointer<Host> destination(host);
    host->request({{"t", "agent_message"}, {"from", from}, {"to", target->id()},
                   {"text", message.value("text").toString()}},
                  [reply, destination](QCborMap result) {
        if (result.value("lost").toBool()) {
            reply({{"ok", false}, {"error", QStringLiteral("Lost the connection. The message may not have been sent.")}});
            return;
        }
        // The name the person knows the computer by.
        auto to = result.value("to").toMap();
        if (destination)
            to.insert(QStringLiteral("computer"), destination->name());
        result.insert(QStringLiteral("to"), to);
        result.remove(QStringLiteral("t"));
        result.remove(QStringLiteral("r"));
        reply(result);
    });
}

QVariantList Backend::approvals() const {
    QVariantList out;
    for (Host *host : std::as_const(m_hosts)) {
        if (!host->connected())
            continue;
        for (const QCborValue &value : host->messages()) {
            const QCborMap m = value.toMap();
            const QCborMap from = m.value("from").toMap();
            out.append(QVariantMap{{"kind", "message"},
                                   {"host", host->key()},
                                   {"computer", host->name()},
                                   {"id", m.value("id").toString()},
                                   {"from", from.value("name").toString()},
                                   {"fromComputer", from.value("computer").toString()},
                                   {"to", m.value("to").toMap().value("name").toString()},
                                   {"text", m.value("text").toString()},
                                   {"reason", m.value("reason").toString()},
                                   // Approved, and waiting for its agent to be idle.
                                   {"queued", m.value("approved").toBool()}});
        }
    }
    for (const Session *s : m_sessions) {
        Host *host = s->host();
        if (!host || !host->connected() || !s->running() || s->kind() == QLatin1String("auth"))
            continue;
        const QCborMap request = s->observation().value("request").toMap();
        const QString requestId = request.value("id").toString();
        QVariantList choices;
        for (const QCborValue &value : request.value("choices").toArray()) {
            const QCborMap choice = value.toMap();
            choices.append(QVariantMap{{"choice", choice.value("choice").toString()},
                                       {"label", choice.value("label").toString()}});
        }
        if (requestId.isEmpty() || choices.isEmpty())
            continue;
        out.append(QVariantMap{{"kind", "question"},
                               {"host", host->key()},
                               {"computer", host->name()},
                               {"session", s->id()},
                               {"agent", s->name()},
                               {"request", requestId},
                               {"question", request.value("question").toString()},
                               {"choices", choices}});
    }
    return out;
}

void Backend::approveMessage(const QString &hostKey, const QString &id, bool ok) {
    Host *host = hostByKey(hostKey);
    if (!host || !host->connected())
        return;
    bool queued = false;
    for (const QCborValue &v : host->messages())
        if (v.toMap().value("id").toString() == id)
            queued = v.toMap().value("approved").toBool();
    resolve(QStringLiteral("m/%1/%2").arg(host->crewdId(), id),
            ok ? QStringLiteral("sent") : queued ? QStringLiteral("cancelled") : QStringLiteral("declined"));
    host->send({{"t", "approve_message"}, {"id", id}, {"ok", ok}});
}

void Backend::answerQuestion(const QString &hostKey, const QString &sessionId, const QString &requestId,
                             const QString &choice) {
    Host *host = hostByKey(hostKey);
    Session *session = host ? host->session(sessionId) : nullptr;
    if (!session || !host->connected()) {
        emit approvalFailed(tr("That agent isn't connected. Nothing was sent."));
        return;
    }
    const QString name = session->name();
    QString label = choice;
    for (const QCborValue &v : session->observation().value("request").toMap().value("choices").toArray())
        if (v.toMap().value("choice").toString() == choice)
            label = v.toMap().value("label").toString();
    const QString key = QStringLiteral("q/%1/%2/%3").arg(host->crewdId(), sessionId, requestId);
    resolve(key, QStringLiteral("answered"), label);
    host->answer(sessionId, requestId, choice, [this, name, key](bool ok) {
        if (!ok) {
            m_resolutions.remove(key);
            emit approvalFailed(tr("%1's question changed, so nothing was sent. Check its terminal.").arg(name));
        }
    });
}

void Backend::showAgent(const QString &hostKey, const QString &sessionId) {
    if (Host *host = hostByKey(hostKey))
        if (Session *session = host->session(sessionId))
            select(session);
}
