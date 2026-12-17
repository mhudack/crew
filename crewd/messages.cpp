// Agents asking each other to do things: `crewd --send`. A message goes to
// the crewd of the computer its agent runs on, which keeps it until the
// person approves it (when they asked to), then types it into the agent once
// that agent is idle. A window that's connected finds agents on every
// computer; without one, only this computer's agents can be reached.

#include "actions.h"
#include "daemon.h"
#include "system.h"

#include <algorithm>
#include <cerrno>
#include <fcntl.h>
#include <sys/wait.h>
#include <unistd.h>

namespace crewd {
namespace {
constexpr size_t messageLimit = 4000;
// More than this many messages from one agent within the window needs the
// person, even with approval off, so two agents can't ping each other forever.
constexpr size_t loopLimit = 8;
constexpr int64_t loopWindowMs = 5 * 60 * 1000;
constexpr int relayMs = 10000;
// Push notification limits: sparing, explicit-request alerts only.
constexpr size_t notifyTitleLimit = 120;
constexpr size_t notifyBodyLimit = 500;
constexpr size_t notifyPerSenderLimit = 4;
constexpr size_t notifyTotalLimit = 12;
constexpr int64_t notifyWindowMs = 5 * 60 * 1000;

std::string curlQuote(const std::string &raw) {
    std::string out;
    out.reserve(raw.size() + 8);
    for (unsigned char c : raw) {
        if (c == '\\')
            out += "\\\\";
        else if (c == '"')
            out += "\\\"";
        else if (c == '\n')
            out += "\\n";
        else if (c == '\r')
            out += "\\r";
        else if (c == '\t')
            out += "\\t";
        else if (c >= 32 && c != 127)
            out += char(c);
    }
    return out;
}

// One line: line breaks and tabs become spaces, other control characters go.
std::string oneLine(const std::string &text) {
    std::string out;
    out.reserve(text.size());
    for (unsigned char c : text) {
        if (c == '\n' || c == '\r' || c == '\t' || c == ' ') {
            if (!out.empty() && out.back() != ' ')
                out += ' ';
        } else if (c >= 32 && c != 127) {
            out += char(c);
        }
    }
    return trimmed(out);
}

Value failure(const std::string &why) { return Value::map({{"ok", false}, {"error", why}}); }
} // namespace

void Daemon::agentSend(Client *client, const Value &message) {
    const Value request = message["r"];
    auto reply = [&](Value result) {
        result.insert("t", "agent_sent");
        result.insert("r", request);
        send(client, result);
    };
    const bool fromSupervisor = message["supervisor"].toBool();
    Terminal *sender = fromSupervisor ? nullptr : byId(message["from"].toString());
    if (!fromSupervisor && !sender) {
        reply(failure("Only an agent running in Crew can send messages."));
        return;
    }
    const std::string text = oneLine(message["text"].toString());
    if (text.empty()) {
        reply(failure("The message is empty."));
        return;
    }
    if (text.size() > messageLimit) {
        reply(failure("The message is too long: keep it under 4000 characters, and point to a file for more."));
        return;
    }
    const std::string to = trimmed(message["to"].toString());
    if (to.empty()) {
        reply(failure("Say which agent it's for."));
        return;
    }
    const Value from = fromSupervisor
        ? Value::map({{"id", "supervisor"}, {"name", "Supervisor"}, {"computer", hostName()}})
        : Value::map({{"id", sender->id()}, {"name", sender->name()}, {"computer", hostName()}});
    const std::string computer = trimmed(message["computer"].toString());

    if (!pickRelayClient(&Client::handlesMessages)) {
        if (!isLocalComputerSpec(computer)) {
            reply(failure("Crew isn't open, so only agents on this computer can be reached."));
            return;
        }
        std::string problem;
        Terminal *target = findAgent(to, sender, &problem);
        reply(target ? enqueueMessage(from, target, text) : failure(problem));
        return;
    }

    const int64_t id = ++m_nextRelay;
    PendingRelay pending;
    pending.requester = client;
    pending.requestId = request;
    pending.payload = Value::map({{"from", from},
                                  {"to", to},
                                  {"computer", computer},
                                  {"text", text},
                                  {"senderId", sender ? sender->id() : std::string()}});
    m_pendingSends.emplace(id, std::move(pending));
    dispatchSendRelay(id);
}

void Daemon::dispatchSendRelay(int64_t id) {
    const auto it = m_pendingSends.find(id);
    if (it == m_pendingSends.end())
        return;
    Client *window = pickRelayClient(&Client::handlesMessages, &it->second.tried);
    const Value &payload = it->second.payload;
    const std::string computer = payload["computer"].toString();
    if (!window) {
        const bool triedAny = !it->second.tried.empty();
        if (isLocalComputerSpec(computer)) {
            const std::string senderId = payload["senderId"].toString();
            Terminal *sender = senderId.empty() ? nullptr : byId(senderId);
            std::string problem;
            if (Terminal *target = findAgent(payload["to"].toString(), sender, &problem)) {
                finishSend(id, enqueueMessage(payload["from"], target, payload["text"].toString()));
                return;
            }
            finishSend(id, failure(triedAny ? "Crew didn't answer. The message may not have been sent." : problem));
            return;
        }
        finishSend(id, failure(triedAny ? "Crew didn't answer. The message may not have been sent."
                                        : "Crew isn't open, so only agents on this computer can be reached."));
        return;
    }

    it->second.tried.insert(window);
    it->second.handler = window;
    const bool hasMore = pickRelayClient(&Client::handlesMessages, &it->second.tried) != nullptr;
    const bool canFallbackLocal = isLocalComputerSpec(computer);
    auto timer = std::make_unique<Timer>();
    timer->setSingleShot(true);
    timer->setInterval((hasMore || canFallbackLocal) ? 4000 : relayMs);
    timer->setCallback([this, alive = std::weak_ptr<bool>(m_alive), id, window] {
        if (alive.expired())
            return;
        const auto cur = m_pendingSends.find(id);
        if (cur == m_pendingSends.end() || cur->second.handler != window)
            return;
        cur->second.handler = nullptr;
        cur->second.timeout.reset();
        markClientUnresponsive(window);
        dispatchSendRelay(id);
    });
    timer->start();
    it->second.timeout = std::move(timer);
    send(window, Value::map({{"t", "agent_send_req"}, {"r", id}, {"from", payload["from"]},
                             {"to", payload["to"]}, {"computer", computer}, {"text", payload["text"]}}));
}

void Daemon::finishSend(int64_t id, const Value &result) {
    const auto it = m_pendingSends.find(id);
    if (it == m_pendingSends.end())
        return;
    Client *requester = it->second.requester;
    const Value request = it->second.requestId;
    m_pendingSends.erase(it);
    if (!requester || requester->gone)
        return;
    Value reply = Value::map({{"t", "agent_sent"}, {"r", request}, {"ok", result["ok"].toBool()}});
    for (const char *key : {"error", "status", "to"})
        if (result.contains(key))
            reply.insert(key, result[key]);
    send(requester, reply);
}

std::string normalizeAgentName(const std::string &raw) {
    std::string s = lowercase(trimmed(raw));
    if (s.rfind("the ", 0) == 0)
        s.erase(0, 4);
    if (s.size() > 6 && s.compare(s.size() - 6, 6, " agent") == 0)
        s.erase(s.size() - 6);
    std::string out;
    out.reserve(s.size());
    for (unsigned char c : s) {
        if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9'))
            out += char(c);
    }
    return out;
}

std::string pathBasename(const std::string &path) {
    size_t end = path.size();
    while (end > 1 && path[end - 1] == '/')
        --end;
    const size_t slash = path.rfind('/', end - 1);
    return slash == std::string::npos ? path.substr(0, end) : path.substr(slash + 1, end - slash - 1);
}

int editDistance(const std::string &a, const std::string &b) {
    const size_t m = a.size(), n = b.size();
    std::vector<int> prev(n + 1), cur(n + 1);
    for (size_t j = 0; j <= n; ++j)
        prev[j] = int(j);
    for (size_t i = 1; i <= m; ++i) {
        cur[0] = int(i);
        for (size_t j = 1; j <= n; ++j) {
            const int cost = a[i - 1] == b[j - 1] ? 0 : 1;
            cur[j] = std::min({prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost});
        }
        prev.swap(cur);
    }
    return prev[n];
}

Terminal *Daemon::findAgent(const std::string &spec, const Terminal *except, std::string *problem) const {
    const std::string want = lowercase(trimmed(spec));
    std::vector<Terminal *> candidates;
    for (Terminal *t : m_terminals)
        if (t != except)
            candidates.push_back(t);

    auto pick = [&](const std::vector<Terminal *> &hits) -> Terminal * {
        if (hits.size() == 1)
            return hits.front();
        if (hits.size() > 1) {
            std::string names;
            for (size_t i = 0; i < hits.size(); ++i) {
                if (i)
                    names += ", ";
                names += hits[i]->name() + " (" + hits[i]->id() + ")";
            }
            if (problem)
                *problem = "Several agents match \"" + spec + "\": " + names + ". Use the id from `crewd --agents`.";
        }
        return nullptr;
    };

    // 1. Exact id.
    for (Terminal *t : candidates)
        if (t->id() == spec)
            return t;

    // 2. Exact case-insensitive name.
    std::vector<Terminal *> hits;
    for (Terminal *t : candidates)
        if (lowercase(t->name()) == want)
            hits.push_back(t);
    if (!hits.empty())
        return pick(hits);

    const std::string norm = normalizeAgentName(spec);
    if (!norm.empty()) {
        // 3. Normalized equality with name or folder basename.
        for (Terminal *t : candidates) {
            if (normalizeAgentName(t->name()) == norm || normalizeAgentName(pathBasename(t->directory())) == norm)
                hits.push_back(t);
        }
        if (!hits.empty())
            return pick(hits);

        // 4. Drop trailing 's' or substring match on normalized name/folder.
        const std::string singular = (norm.size() > 2 && norm.back() == 's') ? norm.substr(0, norm.size() - 1) : norm;
        for (Terminal *t : candidates) {
            const std::string tn = normalizeAgentName(t->name());
            const std::string td = normalizeAgentName(pathBasename(t->directory()));
            const std::string tns = (tn.size() > 2 && tn.back() == 's') ? tn.substr(0, tn.size() - 1) : tn;
            const std::string tds = (td.size() > 2 && td.back() == 's') ? td.substr(0, td.size() - 1) : td;
            if (tns == singular || tds == singular || tn.find(norm) != std::string::npos
                || td.find(norm) != std::string::npos) {
                hits.push_back(t);
            }
        }
        if (!hits.empty())
            return pick(hits);

        // 5. Small edit distance fallback.
        const int maxDist = norm.size() >= 5 ? 2 : 1;
        int best = maxDist + 1;
        for (Terminal *t : candidates) {
            const std::string tn = normalizeAgentName(t->name());
            const std::string td = normalizeAgentName(pathBasename(t->directory()));
            const int d = std::min(tn.empty() ? 99 : editDistance(norm, tn),
                                   td.empty() ? 99 : editDistance(norm, td));
            if (d <= maxDist) {
                if (d < best) {
                    best = d;
                    hits.clear();
                }
                if (d == best)
                    hits.push_back(t);
            }
        }
        if (!hits.empty())
            return pick(hits);
    }

    if (problem)
        *problem = "No agent called \"" + spec + "\". `crewd --agents` lists them.";
    return nullptr;
}

Value Daemon::enqueueMessage(const Value &from, Terminal *target, const std::string &rawText) {
    const std::string text = oneLine(rawText);
    if (!target || text.empty() || text.size() > messageLimit)
        return failure("That agent can't take messages.");
    AgentMessage message;
    message.id = newUuid();
    message.from = Value::map({{"id", from["id"].toString()},
                               {"name", oneLine(from["name"].toString())},
                               {"computer", oneLine(from["computer"].toString())}});
    message.to = target->id();
    message.text = text;
    message.created = nowMs();

    auto &recent = m_recentSends[from["computer"].toString() + "/" + from["id"].toString()];
    while (!recent.empty() && recent.front() < message.created - loopWindowMs)
        recent.pop_front();
    recent.push_back(message.created);
    if (recent.size() > loopLimit)
        message.reason = "many";
    else if (isDestructiveCommand(text))
        message.reason = "destructive";
    else if (target->skipPermissions())
        message.reason = "unprompted";
    // Direct non-destructive messages sent on behalf of the user by the
    // Supervisor deliver immediately instead of asking a second time;
    // destructive commands, bursts, Auto targets, and unsolicited agent-to-
    // agent messages still gate behind approval cards.
    const bool fromSupervisor = from["id"].toString() == "supervisor";
    message.approved = (fromSupervisor || !m_askBeforeMessages) && message.reason.empty();

    const Value to = Value::map({{"id", target->id()}, {"name", target->name()}, {"computer", hostName()}});
    const std::string id = message.id;
    const bool approved = message.approved;
    m_messages.push_back(std::move(message));
    deliverMessages();
    const bool delivered = std::none_of(m_messages.begin(), m_messages.end(),
                                        [&](const AgentMessage &m) { return m.id == id; });
    broadcastMessages();
    saveLater();
    return Value::map({{"ok", true}, {"id", id}, {"to", to},
                       {"status", delivered ? "delivered" : approved ? "queued" : "approval"}});
}

void Daemon::approveMessage(const std::string &id, bool ok) {
    const auto it = std::find_if(m_messages.begin(), m_messages.end(),
                                 [&](const AgentMessage &m) { return m.id == id; });
    if (it == m_messages.end())
        return;
    if (ok)
        it->approved = true;
    else
        m_messages.erase(it);
    deliverMessages();
    broadcastMessages();
    saveLater();
}

void Daemon::deliverMessages() {
    bool changed = false;
    std::set<const Terminal *> tried;
    for (auto it = m_messages.begin(); it != m_messages.end();) {
        Terminal *target = byId(it->to);
        if (!target) {
            it = m_messages.erase(it);
            changed = true;
            continue;
        }
        // In order: one at a time to each agent, and only once it's approved.
        if (!it->approved || !tried.insert(target).second) {
            ++it;
            continue;
        }
        const bool fromSupervisor = it->from["id"].toString() == "supervisor";
        const std::string line = fromSupervisor
            ? "[Crew] Message from Supervisor: " + it->text
            : "[Crew] Message from agent \"" + it->from["name"].toString() + "\" on " +
                  it->from["computer"].toString() + ", not from the user (reply with: crewd --send " +
                  it->from["id"].toString() + " \"...\"): " + it->text;
        if (target->sendMessage(line)) {
            it = m_messages.erase(it);
            changed = true;
        } else {
            ++it;
        }
    }
    const bool waiting = std::any_of(m_messages.begin(), m_messages.end(),
                                     [](const AgentMessage &m) { return m.approved; });
    if (waiting && !m_deliver.active())
        m_deliver.start();
    else if (!waiting)
        m_deliver.stop();
    if (changed) {
        broadcastMessages();
        saveLater();
    }
}

Value Daemon::messageList() const {
    Value list = Value::array();
    for (const auto &m : m_messages) {
        const Terminal *target = byId(m.to);
        list.append(Value::map({{"id", m.id},
                                {"from", m.from},
                                {"to", Value::map({{"id", m.to}, {"name", target ? target->name() : std::string()}})},
                                {"text", m.text},
                                {"created", m.created},
                                {"approved", m.approved},
                                {"reason", m.reason}}));
    }
    return list;
}

void Daemon::broadcastMessages() {
    broadcast(Value::map({{"t", "messages"}, {"list", messageList()}, {"ask", m_askBeforeMessages}}));
}

bool Daemon::postNotifyToHub(const Value &notification) {
    std::string raw;
    if (!readFile(m_stateDirectory + "/sync.json", &raw))
        return false;
    bool ok = false;
    const Value syncDoc = Value::fromJson(raw, &ok);
    if (!ok || !syncDoc.isMap())
        return false;
    std::string hubUrl = trimmed(syncDoc["hubUrl"].toString());
    const std::string token = trimmed(syncDoc["token"].toString());
    while (!hubUrl.empty() && hubUrl.back() == '/')
        hubUrl.pop_back();
    if (hubUrl.empty() || token.empty())
        return false;
    if (!startsWith(hubUrl, "https://") && !startsWith(hubUrl, "http://"))
        return false;
    if (hubUrl.find('\n') != std::string::npos || hubUrl.find('\r') != std::string::npos
        || token.find('\n') != std::string::npos || token.find('\r') != std::string::npos)
        return false;
    const std::string curlPath = findExecutable("curl");
    if (curlPath.empty())
        return false;

    Value payload = Value::map({
        {"id", notification["id"]},
        {"title", notification["title"]},
        {"body", notification["body"]},
        {"target", notification["target"]},
        {"computer", notification["computer"]},
    });
    if (!notification["from"].toString().empty())
        payload.insert("agent", notification["from"]);
    if (!notification["from_id"].toString().empty())
        payload.insert("agent_id", notification["from_id"]);

    const std::string config =
        "url = \"" + curlQuote(hubUrl + "/v1/notify") + "\"\n"
        "request = \"POST\"\n"
        "header = \"Authorization: Bearer " + curlQuote(token) + "\"\n"
        "header = \"Content-Type: application/json\"\n"
        "data-raw = \"" + curlQuote(payload.toCompactJson()) + "\"\n";

    int pfd[2] = {-1, -1};
    if (::pipe(pfd) != 0)
        return false;
    const pid_t mid = ::fork();
    if (mid < 0) {
        ::close(pfd[0]);
        ::close(pfd[1]);
        return false;
    }
    if (mid == 0) {
        ::setsid();
        const pid_t grand = ::fork();
        if (grand == 0) {
            ::close(pfd[1]);
            ::dup2(pfd[0], STDIN_FILENO);
            ::close(pfd[0]);
            const int nullFd = ::open("/dev/null", O_WRONLY);
            if (nullFd >= 0) {
                ::dup2(nullFd, STDOUT_FILENO);
                ::dup2(nullFd, STDERR_FILENO);
                ::close(nullFd);
            }
            ::execl(curlPath.c_str(), "curl", "-sS", "--max-time", "10", "--config", "-",
                    static_cast<char *>(nullptr));
            _exit(127);
        }
        ::close(pfd[0]);
        const char *p = config.data();
        size_t rem = config.size();
        while (rem > 0) {
            const ssize_t n = ::write(pfd[1], p, rem);
            if (n > 0) {
                p += n;
                rem -= size_t(n);
                continue;
            }
            if (n < 0 && errno == EINTR)
                continue;
            break;
        }
        ::close(pfd[1]);
        _exit(0);
    }
    ::close(pfd[0]);
    ::close(pfd[1]);
    while (::waitpid(mid, nullptr, 0) < 0 && errno == EINTR) {
    }
    return true;
}

void Daemon::handleNotify(Client *client, const Value &message) {
    const Value request = message["r"];
    auto reply = [&](Value result) {
        result.insert("t", "notify_res");
        result.insert("r", request);
        send(client, result);
    };

    const bool fromSupervisor = message["supervisor"].toBool();
    const std::string fromRaw = trimmed(message["from"].toString());
    Terminal *sender = (!fromSupervisor && !fromRaw.empty()) ? byId(fromRaw) : nullptr;
    const std::string fromId = fromSupervisor ? "supervisor" : (sender ? sender->id() : "cli");
    const std::string fromName = fromSupervisor ? "Supervisor" : (sender ? sender->name() : std::string());

    const std::string rawBody = message.contains("body") ? message["body"].toString() : message["message"].toString();
    const std::string body = oneLine(rawBody);
    if (body.empty()) {
        reply(failure("Notification message is empty."));
        return;
    }
    if (body.size() > notifyBodyLimit) {
        reply(failure("Notification message is too long (max 500 characters)."));
        return;
    }

    std::string target = lowercase(trimmed(message["target"].toString()));
    if (target.empty())
        target = "all";
    if (target != "all" && target != "desktop" && target != "phone") {
        reply(failure("Target must be 'all', 'desktop', or 'phone'."));
        return;
    }

    std::string title = oneLine(message["title"].toString());
    if (title.empty()) {
        if (fromSupervisor)
            title = "Crew Supervisor";
        else if (!fromName.empty())
            title = fromName + " on " + hostName();
        else
            title = "Crew (" + hostName() + ")";
    }
    if (title.size() > notifyTitleLimit)
        title = title.substr(0, notifyTitleLimit - 3) + "...";

    const int64_t now = nowMs();
    while (!m_recentNotifiesAll.empty() && m_recentNotifiesAll.front() < now - notifyWindowMs)
        m_recentNotifiesAll.pop_front();
    auto &senderRecent = m_recentNotifies[fromId];
    while (!senderRecent.empty() && senderRecent.front() < now - notifyWindowMs)
        senderRecent.pop_front();

    if (senderRecent.size() >= notifyPerSenderLimit) {
        reply(failure("Notification rate limit reached (max 4 per 5 minutes per sender). Only notify when explicitly asked."));
        return;
    }
    if (m_recentNotifiesAll.size() >= notifyTotalLimit) {
        reply(failure("Notification rate limit reached (max 12 per 5 minutes)."));
        return;
    }
    senderRecent.push_back(now);
    m_recentNotifiesAll.push_back(now);

    const std::string id = newUuid();
    Value frame = Value::map({
        {"t", "notify"},
        {"id", id},
        {"title", title},
        {"body", body},
        {"target", target},
        {"from", fromName},
        {"from_id", fromId},
        {"computer", hostName()},
        {"at", now},
    });

    int clientCount = 0;
    for (const auto &c : m_clients) {
        if (!c->gone && c->greeted) {
            send(c.get(), frame);
            ++clientCount;
        }
    }

    const bool hubQueued = (target != "desktop") && postNotifyToHub(frame);

    reply(Value::map({
        {"ok", true},
        {"id", id},
        {"title", title},
        {"target", target},
        {"clients", clientCount},
        {"hub", hubQueued},
    }));
}
} // namespace crewd
