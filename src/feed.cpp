// The Supervisor panel's stream, besides the conversation: what agents did
// that's worth a line (finished, need you, failed), and each decision, from
// when it's asked to how it ended.

#include "backend.h"

#include <QDateTime>
#include <QPointer>

namespace {
constexpr int feedLimit = 300;
// A recognized question becomes a decision; give it this long before saying
// only that the agent needs you.
constexpr int questionGraceMs = 1500;
// Output alone looks like work: a stretch shorter than this, ending without
// the agent saying it's done, isn't worth a line.
constexpr qint64 workWorthMentioningMs = 15000;

QString sessionKey(const Session *s) { return s->hostKey() + QLatin1Char('/') + s->id(); }

QString decisionKey(const QVariantMap &item) {
    return item.value("kind").toString() == QLatin1String("message")
        ? QStringLiteral("m/%1/%2").arg(item.value("host").toString(), item.value("id").toString())
        : QStringLiteral("q/%1/%2/%3").arg(item.value("host").toString(), item.value("session").toString(),
                                           item.value("request").toString());
}
} // namespace

void Backend::setSupervisorWidth(int width) {
    width = qBound(260, width, 1000);
    if (width == m_supervisorWidth)
        return;
    m_supervisorWidth = width;
    emit supervisorWidthChanged();
    m_saveLater.start();
}

void Backend::post(QVariantMap entry) {
    entry.insert(QStringLiteral("id"), ++m_nextPost);
    if (!entry.contains(QStringLiteral("at")))
        entry.insert(QStringLiteral("at"), QDateTime::currentMSecsSinceEpoch());
    m_feed.append(entry);
    while (m_feed.size() > feedLimit)
        m_feed.removeFirst();
    emit feedChanged();
}

void Backend::notePhase(Session *session) {
    if (!session)
        return;
    const QString key = sessionKey(session);
    const QString now = session->phase();
    const QString was = m_phases.value(key);
    m_phases.insert(key, now);
    const qint64 started = m_workingSince.value(key, 0);
    if (now == QLatin1String("working") && was != now)
        m_workingSince.insert(key, QDateTime::currentMSecsSinceEpoch());
    else if (now != QLatin1String("working"))
        m_workingSince.remove(key);
    // The first time an agent is seen, it's where it is: nothing happened.
    if (was.isEmpty() || was == now || was == QLatin1String("offline") || now == QLatin1String("offline"))
        return;
    QVariantMap entry{{"kind", "event"},
                      {"host", session->hostKey()},
                      {"computer", session->host() ? session->host()->name() : QString()},
                      {"session", session->id()},
                      {"agent", session->name()}};
    if (now == QLatin1String("failed")) {
        entry.insert("event", "failed");
        entry.insert("detail", session->message());
        post(entry);
    } else if (was == QLatin1String("working") && (now == QLatin1String("idle") || now == QLatin1String("unread")) &&
               (session->activity() == QLatin1String("done") ||
                (started && QDateTime::currentMSecsSinceEpoch() - started >= workWorthMentioningMs))) {
        entry.insert("event", "finished");
        entry.insert("detail", session->title());
        post(entry);
    } else if (now == QLatin1String("blocked")) {
        // Unless Crew recognized the question: then it's a decision instead.
        QPointer<Session> watched(session);
        QTimer::singleShot(questionGraceMs, this, [this, watched, entry]() mutable {
            if (!watched || watched->phase() != QLatin1String("blocked"))
                return;
            for (const QVariant &v : approvals()) {
                const QVariantMap item = v.toMap();
                if (item.value("kind") == QLatin1String("question") && item.value("session") == watched->id()
                    && item.value("host") == watched->hostKey())
                    return;
            }
            entry.insert("event", "needsYou");
            entry.insert("detail", watched->message());
            post(entry);
        });
    }
}

void Backend::resolve(const QString &key, const QString &state, const QString &detail) {
    m_resolutions.insert(key, QVariantMap{{"state", state}, {"detail", detail}});
}

void Backend::syncDecisions() {
    const QVariantList current = approvals();
    QHash<QString, QVariantMap> live;
    for (const QVariant &v : current)
        live.insert(decisionKey(v.toMap()), v.toMap());

    bool changed = false;
    QSet<QString> posted;
    for (QVariant &v : m_feed) {
        QVariantMap entry = v.toMap();
        if (entry.value("kind") != QLatin1String("decision"))
            continue;
        const QString key = entry.value("key").toString();
        posted.insert(key);
        const QString state = entry.value("state").toString();
        if (state != QLatin1String("open") && state != QLatin1String("queued"))
            continue;
        if (live.contains(key)) {
            const QVariantMap item = live.value(key);
            const QString next = item.value("queued").toBool() ? QStringLiteral("queued") : QStringLiteral("open");
            if (next != state || item != entry.value("item").toMap()) {
                entry.insert("state", next);
                entry.insert("item", item);
                v = entry;
                changed = true;
            }
            continue;
        }
        // Gone: say how it ended, as decided here, or as best known.
        const QVariantMap how = m_resolutions.take(key);
        const bool message = entry.value("item").toMap().value("kind") == QLatin1String("message");
        // crewd lets go of an approved message once it's typed in (or its
        // agent is closed, which the agent's own line shows).
        QString ended = how.value("state").toString();
        if (ended == QLatin1String("sent") || (ended.isEmpty() && message && state == QLatin1String("queued")))
            ended = QStringLiteral("delivered");
        else if (ended.isEmpty())
            ended = QStringLiteral("closed");
        entry.insert("state", ended);
        entry.insert("detail", how.value("detail"));
        entry.insert("ended", QDateTime::currentMSecsSinceEpoch());
        v = entry;
        changed = true;
    }
    if (changed)
        emit feedChanged();
    for (const QVariant &v : current) {
        const QVariantMap item = v.toMap();
        const QString key = decisionKey(item);
        if (posted.contains(key))
            continue;
        post(QVariantMap{{"kind", "decision"},
                         {"key", key},
                         {"item", item},
                         {"state", item.value("queued").toBool() ? "queued" : "open"}});
    }
}
