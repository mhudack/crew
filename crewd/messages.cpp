// Agents asking each other to do things: `crewd --send`. A message goes to
// the crewd of the computer its agent runs on, which keeps it until the
// person approves it (when they asked to), then types it into the agent once
// that agent is idle. A window that's connected finds agents on every
// computer; without one, only this computer's agents can be reached.

#include "actions.h"
#include "daemon.h"
#include "system.h"

#include <algorithm>

namespace crewd {
namespace {
constexpr size_t messageLimit = 4000;
// More than this many messages from one agent within the window needs the
// person, even with approval off, so two agents can't ping each other forever.
constexpr size_t loopLimit = 8;
constexpr int64_t loopWindowMs = 5 * 60 * 1000;
constexpr int relayMs = 10000;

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

    Client *window = nullptr;
    for (const auto &candidate : m_clients)
        if (!candidate->gone && candidate->greeted && candidate->handlesMessages) {
            window = candidate.get();
            break;
        }
    if (!window) {
        if (!message["computer"].toString().empty() &&
            lowercase(message["computer"].toString()) != lowercase(hostName())) {
            reply(failure("Crew isn't open, so only agents on this computer can be reached."));
            return;
        }
        std::string problem;
        Terminal *target = findAgent(to, sender, &problem);
        reply(target ? enqueueMessage(from, target, text) : failure(problem));
        return;
    }
    const int64_t id = ++m_nextRelay;
    auto timer = std::make_unique<Timer>();
    timer->setSingleShot(true);
    timer->setInterval(relayMs);
    timer->setCallback([this, alive = std::weak_ptr<bool>(m_alive), id] {
        if (!alive.expired())
            finishSend(id, failure("Crew didn't answer. The message may not have been sent."));
    });
    timer->start();
    m_pendingSends.emplace(id, PendingRelay{client, request, window, std::move(timer)});
    send(window, Value::map({{"t", "agent_send_req"}, {"r", id}, {"from", from}, {"to", to},
                             {"computer", message["computer"].toString()}, {"text", text}}));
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

Terminal *Daemon::findAgent(const std::string &spec, const Terminal *except, std::string *problem) const {
    const std::string want = lowercase(spec);
    std::vector<Terminal *> found;
    for (Terminal *t : m_terminals)
        if (t != except && (t->id() == spec || lowercase(t->name()) == want))
            found.push_back(t);
    if (found.size() == 1)
        return found.front();
    if (found.empty())
        *problem = "No agent called \"" + spec + "\". `crewd --agents` lists them.";
    else
        *problem = "Several agents are called \"" + spec + "\". Use the id from `crewd --agents`.";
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
    message.approved = !m_askBeforeMessages && message.reason.empty();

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
} // namespace crewd
