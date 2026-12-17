// The Supervisor's stream, kept by the primary computer's crewd so every
// window and phone shows the same one, and it outlives them all: what you and
// the Supervisor said, what it did, what agents did, and decisions with how
// they ended. crewd doesn't read the entries; it keeps them in order, by key.

#include "daemon.h"
#include "system.h"

#include <algorithm>

namespace crewd {

namespace {
constexpr size_t streamLimit = 2000;
constexpr size_t entryLimit = 16 * 1024;
// Two windows watching the same agent each report it finishing; an entry
// with the same `once` as one this recent is the same news.
constexpr int64_t onceWindowMs = 60 * 1000;
} // namespace

void Daemon::postToStream(Client *client, const Value &entries) {
    Value changed = Value::array();
    // What was posted and left out (it said nothing new), so the poster
    // stops offering it.
    Value seen = Value::array();
    for (const Value &entry : entries.list()) {
        const std::string &key = entry["key"].toString();
        if (!entry.isMap() || key.empty() || key.size() > 200 || entry.toJson().size() > entryLimit)
            continue;
        Value stored = entry;
        if (!stored["at"].toInt())
            stored.insert("at", nowMs());
        auto same = std::find_if(m_stream.rbegin(), m_stream.rend(),
                                 [&](const Value &v) { return v["key"].toString() == key; });
        if (same != m_stream.rend()) {
            // A later word on the same thing: a decision that's been made
            // isn't reopened by a window that hasn't heard yet.
            if (entry["rank"].toInt() < (*same)["rank"].toInt()) {
                seen.append(key);
                continue;
            }
            stored.insert("at", (*same)["at"].toInt() ? (*same)["at"] : stored["at"]);
            *same = stored;
            changed.append(stored);
            continue;
        }
        if (const std::string &once = entry["once"].toString(); !once.empty()) {
            const int64_t at = stored["at"].toInt();
            if (std::any_of(m_stream.rbegin(), m_stream.rend(), [&](const Value &v) {
                    return v["once"].toString() == once && std::llabs(v["at"].toInt() - at) < onceWindowMs;
                })) {
                seen.append(key);
                continue;
            }
        }
        m_stream.push_back(stored);
        changed.append(stored);
    }
    if (m_stream.size() > streamLimit)
        m_stream.erase(m_stream.begin(), m_stream.begin() + (m_stream.size() - streamLimit));
    if (seen.size() && client)
        send(client, Value::map({{"t", "stream"}, {"list", Value::array()}, {"seen", seen}}));
    if (!changed.size())
        return;
    broadcastStream(changed, false);
    m_saveStream.start();
    if (m_supervisor && client) {
        for (const Value &entry : changed.list()) {
            if (entry["kind"].toString() == "you" && !entry["replay"].toBool()) {
                std::vector<SupervisorAgent::ImageAttachment> images;
                if (entry["images"].isArray()) {
                    for (const Value &img : entry["images"].list()) {
                        if (images.size() >= 8)
                            break;
                        if (img.isString()) {
                            const std::string p = trimmed(img.toString());
                            if (!p.empty())
                                images.push_back(SupervisorAgent::ImageAttachment{p, {}});
                        } else if (img.isMap()) {
                            const std::string p = trimmed(img["path"].toString());
                            if (!p.empty())
                                images.push_back(SupervisorAgent::ImageAttachment{p, trimmed(img["mime"].toString())});
                        }
                    }
                }
                m_supervisor->onUserPost(entry["key"].toString(), entry["text"].toString(), images, entry["at"].toInt());
            }
        }
    }
}

void Daemon::clearStream() {
    m_stream.clear();
    if (!m_pendingActions.empty()) {
        m_pendingActions.clear();
        saveLater();
    }
    if (m_supervisor)
        m_supervisor->resetConversation();
    broadcastStream(Value::array(), true);
    m_saveStream.start();
}

void Daemon::broadcastSupervisorStatus() {
    if (!m_supervisor)
        return;
    Value msg = m_supervisor->status();
    msg.insert("t", "supervisor_status");
    broadcast(msg);
}

void Daemon::broadcastStream(const Value &entries, bool reset) {
    Value message = Value::map({{"t", "stream"}, {"list", entries}});
    if (reset)
        message.insert("reset", true);
    for (const auto &client : m_clients)
        if (client->greeted && client->handlesStream && !client->gone)
            send(client.get(), message);
}

void Daemon::loadStream() {
    std::string contents;
    if (!readFile(m_streamFile, &contents))
        return;
    const Value saved = Value::fromJson(contents);
    for (const Value &entry : saved["stream"].list())
        if (entry.isMap() && !entry["key"].toString().empty())
            m_stream.push_back(entry);
}

void Daemon::saveStream() {
    m_saveStream.stop();
    makePath(parentPath(m_streamFile));
    writeFileAtomically(m_streamFile, Value::map({{"stream", Value::array(m_stream)}}).toJson());
}

Value Daemon::pendingDecisions() const {
    Value out = Value::array();
    for (const Value &entry : m_stream) {
        if (entry["kind"].toString() == "decision" && entry["state"].toString() == "open")
            out.append(entry);
    }
    return out;
}

Value Daemon::streamTail(int limit) const {
    Value out = Value::array();
    const size_t n = m_stream.size();
    const size_t start = n > size_t(limit) ? n - size_t(limit) : 0;
    for (size_t i = start; i < n; ++i)
        out.append(m_stream[i]);
    return out;
}

} // namespace crewd
