// The Supervisor's stream: what you and the Supervisor said, what it did,
// what agents did that's worth a line (finished, need you, failed), and each
// decision, from when it's asked to how it ended.
//
// It's kept by one computer's crewd, the primary, so every window and phone
// shows the same stream and it outlives them. Each device posts what it
// sees; entries have keys, and a later post with the same key replaces an
// earlier one unless it knows less (a lower rank). Here is a copy, kept on
// disk for when the primary can't be reached; what's posted meanwhile waits
// in an outbox.

#include "backend.h"
#include "voice.h"

#include <QCborValue>
#include <QDateTime>
#include <QDir>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QPointer>
#include <QSaveFile>

namespace {
constexpr int feedLimit = 2000;
// A recognized question becomes a decision; give it this long before saying
// only that the agent needs you.
constexpr int questionGraceMs = 1500;
// Output alone looks like work: a stretch shorter than this, ending without
// the agent saying it's done, isn't worth a line.
constexpr qint64 workWorthMentioningMs = 15000;
// Two devices report the same agent finishing: news with the same `once`
// this close together is one.
constexpr qint64 onceWindowMs = 60 * 1000;
// What a computer that was just reached is waiting on isn't known at once:
// until then, a decision missing from it hasn't ended.
constexpr qint64 settleMs = 3000;

// How much a post knows: a decision still open, one that seems to have
// ended, and one decided here.
constexpr int rankOpen = 0;
constexpr int rankSeen = 1;
constexpr int rankDecided = 2;

QString sessionKey(const Session *s) { return s->hostKey() + QLatin1Char('/') + s->id(); }

// Items name their computer by crewd id, the same on every device.
QString decisionKey(const QVariantMap &item) {
    return item.value("kind").toString() == QLatin1String("message")
        ? QStringLiteral("m/%1/%2").arg(item.value("host").toString(), item.value("id").toString())
        : QStringLiteral("q/%1/%2/%3").arg(item.value("host").toString(), item.value("session").toString(),
                                           item.value("request").toString());
}

bool talk(const QString &kind) {
    return kind == QLatin1String("you") || kind == QLatin1String("crew") || kind == QLatin1String("action")
        || kind == QLatin1String("note");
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

// ── Where it's kept ─────────────────────────────────────────────────────────

QString Backend::supervisorPrimary() const { return m_config ? m_config->supervisorPrimary() : QString(); }

void Backend::setSupervisorPrimary(const QString &id) {
    if (m_config && id != supervisorPrimary())
        m_config->setSupervisorPrimary(id);
}

QString Backend::supervisorAgent() const { return m_config ? m_config->supervisorAgent() : QStringLiteral("claude"); }

void Backend::setSupervisorAgent(const QString &agent) {
    if (m_config && agent != supervisorAgent())
        m_config->setSupervisorAgent(agent);
}

QString Backend::supervisorModel() const { return m_config ? m_config->supervisorModel() : QString(); }

void Backend::setSupervisorModel(const QString &model) {
    if (m_config && model.trimmed() != supervisorModel())
        m_config->setSupervisorModel(model);
}

QString Backend::supervisorState() const {
    Host *host = primaryHost();
    if (!host || !host->connected())
        return QStringLiteral("offline");
    if (!host->supportsSupervisor())
        return QStringLiteral("old");
    const QString st = host->supervisorState();
    return st.isEmpty() ? QStringLiteral("idle") : st;
}

QString Backend::supervisorError() const {
    Host *host = primaryHost();
    return host && host->connected() ? host->supervisorError() : QString();
}

void Backend::syncSupervisorConfig() {
    Host *primary = primaryHost();
    const QString agent = supervisorAgent();
    const QString model = supervisorModel();
    for (Host *host : std::as_const(m_hosts)) {
        if (!host || !host->connected() || !host->supportsSupervisor())
            continue;
        host->send({{"t", "supervisor_config"},
                    {"primary", host == primary},
                    {"agent", agent},
                    {"model", model}});
    }
}

Host *Backend::primaryHost() const {
    const QString id = supervisorPrimary();
    return id.isEmpty() ? m_localHost : hostByKey(id);
}

QString Backend::historyComputer() const {
    if (Host *host = primaryHost())
        return host->isLocal() ? tr("this computer") : host->name();
    return tr("a computer that isn't in your list");
}

QString Backend::historyState() const {
    Host *host = primaryHost();
    if (!host || !host->connected())
        return QStringLiteral("offline");
    return host->supportsStream() ? QStringLiteral("connected") : QStringLiteral("old");
}

QString Backend::crewdOf(const QString &hostKey) const {
    Host *host = hostByKey(hostKey);
    return host ? host->crewdId() : QString();
}

// Another computer keeps it now, or the one that does was just reached:
// start from what that one has.
void Backend::primaryMayHaveChanged() {
    const QString primary = supervisorPrimary();
    if (primary != m_streamPrimary) {
        m_streamPrimary = primary;
        m_feed.clear();
        m_outbox.clear();
        streamChanged();
        if (Host *host = primaryHost(); host && host->connected() && host->supportsStream())
            host->send({{"t", "stream_get"}});
    }
    syncSupervisorConfig();
    emit historyChanged();
}

void Backend::clearSupervisorHistory() {
    m_feed.clear();
    m_outbox.clear();
    streamChanged();
    if (Host *host = primaryHost(); host && host->connected() && host->supportsStream())
        host->send({{"t", "stream_clear"}});
}

bool Backend::apply(QVariantMap entry) {
    const QString key = entry.value("key").toString();
    for (qsizetype i = m_feed.size() - 1; i >= 0; --i) {
        const QVariantMap stored = m_feed.at(i).toMap();
        if (stored.value("key").toString() != key)
            continue;
        if (entry.value("rank").toInt() < stored.value("rank").toInt())
            return false;
        if (stored.value("at").toLongLong())
            entry.insert("at", stored.value("at"));
        if (entry == stored)
            return false;
        m_feed[i] = entry;
        return true;
    }
    if (const QString once = entry.value("once").toString(); !once.isEmpty()) {
        const qint64 at = entry.value("at").toLongLong();
        for (const QVariant &v : std::as_const(m_feed))
            if (v.toMap().value("once").toString() == once && qAbs(v.toMap().value("at").toLongLong() - at) < onceWindowMs)
                return false;
    }
    m_feed.append(entry);
    while (m_feed.size() > feedLimit)
        m_feed.removeFirst();
    return true;
}

void Backend::post(QVariantMap entry) {
    if (!entry.contains("key"))
        entry.insert("key", QStringLiteral("p/%1/%2/%3").arg(m_deviceId).arg(QDateTime::currentMSecsSinceEpoch()).arg(++m_nextPost));
    if (!entry.contains("at"))
        entry.insert("at", QDateTime::currentMSecsSinceEpoch());
    if (!apply(entry))
        return;
    streamChanged();
    // Kept until the primary has it, which its echo says.
    m_outbox.append(entry);
    while (m_outbox.size() > 500)
        m_outbox.removeFirst();
    Host *host = primaryHost();
    if (host && host->connected() && host->supportsStream())
        host->send({{"t", "stream_post"}, {"entries", QCborArray{QCborValue::fromVariant(entry)}}});
}

void Backend::streamArrived(Host *host, const QCborArray &entries, bool reset, const QStringList &seen) {
    if (host != primaryHost())
        return;
    bool changed = false;
    if (reset) {
        m_feed.clear();
        changed = true;
    }
    QSet<QString> arrived(seen.begin(), seen.end());
    for (const QCborValue &v : entries) {
        const QVariantMap entry = v.toVariant().toMap();
        arrived.insert(entry.value("key").toString());
        changed = apply(entry) || changed;
        const QString replyTo = entry.value("replyTo").toString();
        const QString status = entry.value("status").toString();
        if (!replyTo.isEmpty() && (status == QLatin1String("done") || status == QLatin1String("error"))) {
            if (auto cb = m_pendingReplies.take(replyTo))
                cb(entry.value("text").toString());
        }
    }
    m_outbox.removeIf([&](const QVariant &v) { return arrived.contains(v.toMap().value("key").toString()); });
    if (reset)
        sendOutbox();
    if (changed)
        streamChanged();
    emit historyChanged();
}

// What was posted while the primary was away, now that it's back.
// Until then, it's shown here all the same.
void Backend::sendOutbox() {
    bool changed = false;
    for (const QVariant &v : std::as_const(m_outbox))
        changed = apply(v.toMap()) || changed;
    if (changed)
        streamChanged();
    Host *host = primaryHost();
    if (m_outbox.isEmpty() || !host || !host->connected() || !host->supportsStream())
        return;
    QCborArray entries;
    for (const QVariant &v : std::as_const(m_outbox))
        entries.append(QCborValue::fromVariant(v));
    host->send({{"t", "stream_post"}, {"entries", entries}});
}

void Backend::streamChanged() {
    emit feedChanged();
    m_saveStreamCache.start();
    if (!m_voice)
        return;
    QVariantList said;
    for (const QVariant &v : std::as_const(m_feed))
        if (talk(v.toMap().value("kind").toString()))
            said.append(v);
    m_voice->adoptTranscript(said);
}

QString Backend::postSupervisorPrompt(const QString &text, std::function<void(const QString &)> onReply) {
    const QString key = QStringLiteral("p/%1/%2/%3").arg(m_deviceId).arg(QDateTime::currentMSecsSinceEpoch()).arg(++m_nextPost);
    if (onReply) {
        m_pendingReplies.insert(key, std::move(onReply));
        QTimer::singleShot(180000, this, [this, key] {
            if (auto cb = m_pendingReplies.take(key))
                cb(tr("The Supervisor didn't reply in time."));
        });
    }
    post(QVariantMap{{"key", key}, {"kind", "you"}, {"text", text}, {"at", QDateTime::currentMSecsSinceEpoch()}});
    return key;
}

void Backend::attachVoice(Voice *voice) {
    m_voice = voice;
    connect(voice, &Voice::said, this, [this](const QString &who, const QString &text, qint64 at) {
        post(QVariantMap{{"kind", who}, {"text", text}, {"at", at}});
    });
    voice->setSupervisorBridge(
        [this](const QString &message, std::function<void(const QString &)> done) {
            postSupervisorPrompt(message, std::move(done));
        },
        [this]() {
            Host *host = primaryHost();
            return host && host->connected() && host->supportsSupervisor();
        });
    streamChanged();
}

void Backend::loadStreamCache() {
    m_streamPrimary = supervisorPrimary();
    QFile file(QFileInfo(m_stateFile).absolutePath() + "/supervisor-stream.json");
    if (!file.open(QIODevice::ReadOnly))
        return;
    const QJsonObject cache = QJsonDocument::fromJson(file.readAll()).object();
    if (cache.value("primary").toString() != m_streamPrimary)
        return;
    m_feed = cache.value("feed").toArray().toVariantList();
    m_outbox = cache.value("outbox").toArray().toVariantList();
    // Posts made before it was kept anywhere carry on in the same order.
    for (const QVariant &v : std::as_const(m_feed))
        m_nextPost = qMax(m_nextPost, v.toMap().value("key").toString().section('/', -1).toLongLong());
    emit feedChanged();
}

void Backend::saveStreamCache() {
    const QString path = QFileInfo(m_stateFile).absolutePath() + "/supervisor-stream.json";
    QDir().mkpath(QFileInfo(path).absolutePath());
    QSaveFile file(path);
    if (!file.open(QIODevice::WriteOnly))
        return;
    file.setPermissions(QFileDevice::ReadOwner | QFileDevice::WriteOwner);
    file.write(QJsonDocument(QJsonObject{{"primary", m_streamPrimary},
                                         {"feed", QJsonArray::fromVariantList(m_feed)},
                                         {"outbox", QJsonArray::fromVariantList(m_outbox)}})
                   .toJson(QJsonDocument::Compact));
    file.commit();
}

// ── What agents did ─────────────────────────────────────────────────────────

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
    const QString crewd = session->host() ? session->host()->crewdId() : QString();
    if (crewd.isEmpty())
        return;
    QVariantMap entry{{"kind", "event"},
                      {"host", crewd},
                      {"computer", session->host()->name()},
                      {"session", session->id()},
                      {"agent", session->name()}};
    const auto news = [this, crewd](QVariantMap entry, const QString &event) {
        entry.insert("event", event);
        entry.insert("once", QStringLiteral("%1/%2/%3").arg(crewd, entry.value("session").toString(), event));
        post(entry);
    };
    if (now == QLatin1String("failed")) {
        entry.insert("detail", session->message());
        news(entry, "failed");
    } else if (was == QLatin1String("working") && (now == QLatin1String("idle") || now == QLatin1String("unread")) &&
               (session->activity() == QLatin1String("done") ||
                (started && QDateTime::currentMSecsSinceEpoch() - started >= workWorthMentioningMs))) {
        entry.insert("detail", session->title());
        news(entry, "finished");
    } else if (now == QLatin1String("blocked")) {
        // Unless Crew recognized the question: then it's a decision instead.
        QPointer<Session> watched(session);
        QTimer::singleShot(questionGraceMs, this, [this, watched, entry, news]() mutable {
            if (!watched || watched->phase() != QLatin1String("blocked"))
                return;
            for (const QVariant &v : approvals()) {
                const QVariantMap item = v.toMap();
                if (item.value("kind") == QLatin1String("question") && item.value("session") == watched->id()
                    && item.value("host") == watched->hostKey())
                    return;
            }
            entry.insert("detail", watched->message());
            news(entry, "needsYou");
        });
    }
}

// ── Decisions ───────────────────────────────────────────────────────────────

void Backend::resolve(const QString &key, const QString &state, const QString &detail) {
    m_resolutions.insert(key, QVariantMap{{"state", state}, {"detail", detail}});
}

void Backend::syncDecisions() {
    // What's waiting now, by key, naming computers the way every device does.
    QHash<QString, QVariantMap> live;
    QList<QString> order;
    for (const QVariant &v : approvals()) {
        QVariantMap item = v.toMap();
        const QString crewd = crewdOf(item.value("host").toString());
        if (crewd.isEmpty())
            continue;
        item.insert("host", crewd);
        const QString key = decisionKey(item);
        live.insert(key, item);
        order.append(key);
    }

    const qint64 now = QDateTime::currentMSecsSinceEpoch();
    bool settling = false;
    QSet<QString> posted;
    QList<QVariantMap> updates;
    for (const QVariant &v : std::as_const(m_feed)) {
        const QVariantMap entry = v.toMap();
        if (entry.value("kind") != QLatin1String("decision"))
            continue;
        // Supervisor action cards (`a/...`) are owned and updated by the primary crewd.
        if (entry.value("item").toMap().value("kind").toString() == QLatin1String("action"))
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
                QVariantMap update = entry;
                update.insert("state", next);
                update.insert("item", item);
                update.insert("rank", rankOpen);
                updates.append(update);
            }
            continue;
        }
        // Gone. Say how it ended, if this device can see where it was.
        const QVariantMap how = m_resolutions.value(key);
        Host *host = hostByKey(entry.value("item").toMap().value("host").toString());
        if (how.isEmpty()) {
            if (!host || !host->connected())
                continue;
            if (now - m_connectedAt.value(host, now) < settleMs) {
                settling = true;
                continue;
            }
        }
        m_resolutions.remove(key);
        const bool message = entry.value("item").toMap().value("kind") == QLatin1String("message");
        // crewd lets go of an approved message once it's typed in (or its
        // agent is closed, which the agent's own line shows).
        QString ended = how.value("state").toString();
        if (ended == QLatin1String("sent") || (ended.isEmpty() && message && state == QLatin1String("queued")))
            ended = QStringLiteral("delivered");
        else if (ended.isEmpty())
            ended = QStringLiteral("closed");
        QVariantMap update = entry;
        update.insert("state", ended);
        update.insert("detail", how.value("detail"));
        update.insert("ended", now);
        update.insert("rank", how.isEmpty() ? rankSeen : rankDecided);
        updates.append(update);
    }
    for (const QVariantMap &update : std::as_const(updates))
        post(update);
    for (const QString &key : std::as_const(order)) {
        if (posted.contains(key))
            continue;
        const QVariantMap item = live.value(key);
        post(QVariantMap{{"kind", "decision"},
                         {"key", key},
                         {"item", item},
                         {"rank", rankOpen},
                         {"state", item.value("queued").toBool() ? "queued" : "open"}});
    }
    if (settling)
        QTimer::singleShot(settleMs, this, &Backend::syncDecisions);
}
