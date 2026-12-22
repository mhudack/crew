// Fleet-wide agent actions (`peek`, `answer`, `start`, `close`, `restart`,
// `rename`) initiated by the Supervisor (via `crewd --mcp` or CLI), relayed
// through any connected desktop window or iPhone, with server-side safety
// gating for destructive actions.

#include "actions.h"
#include "daemon.h"
#include "system.h"

#include <algorithm>
#include <regex>

namespace crewd {

bool isDestructiveCommand(const std::string &text) {
    static const std::vector<std::regex> patterns = [] {
        std::vector<std::regex> list;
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
                 R"(^\W*(?:delete|destroy|truncate)\b)",
                 R"(\boverwrit)",
                 R"(\b(?:npm|cargo|yarn|pnpm)\s+publish\b)",
                 R"(\btwine\s+upload\b)",
             }) {
            list.emplace_back(pattern, std::regex::ECMAScript | std::regex::icase);
        }
        return list;
    }();
    for (const auto &re : patterns) {
        if (std::regex_search(text, re))
            return true;
    }
    return false;
}

namespace {

constexpr int actionRelayMs = 15000;

Value actionFailure(const std::string &why) {
    return Value::map({{"ok", false}, {"error", why}});
}

std::string formatCreateProblem(const Value &problem) {
    const std::string code = problem["code"].toString();
    const std::string arg = problem["arg"].toString();
    if (code == "unknown")
        return "Unknown agent type \"" + arg + "\". Use claude, codex, or agy.";
    if (code == "noFolder")
        return "Folder doesn't exist: " + arg;
    if (code == "notFolder")
        return "Not a folder: " + arg;
    if (code == "cantStart")
        return "Couldn't start agent: " + arg;
    return code.empty() ? "Couldn't start agent." : code;
}

} // namespace

void Daemon::handleFleetAction(Client *client, const Value &message) {
    const Value requestId = message["r"];
    const std::string action = trimmed(message["action"].toString());
    auto reply = [&](Value result) {
        result.insert("t", "fleet_action_res");
        result.insert("r", requestId);
        send(client, result);
    };

    if (action != "peek" && action != "answer" && action != "start"
        && action != "close" && action != "restart" && action != "rename" && action != "focus") {
        reply(actionFailure("Unknown fleet action \"" + action + "\"."));
        return;
    }

    Client *handler = findActionHandler(nullptr);
    if (!handler) {
        if (action == "focus") {
            reply(actionFailure("No Crew window or phone is connected to focus an agent."));
            return;
        }
        const std::string computer = trimmed(message["computer"].toString());
        if (!isLocalComputerSpec(computer)) {
            reply(actionFailure("No Crew client is connected, so only agents on this computer (" + hostName() + ") can be reached."));
            return;
        }
        Value result = executeLocalAction(message, false);
        if (result["needsApproval"].toBool()) {
            reply(queueActionApproval(message, result));
            return;
        }
        reply(result);
        return;
    }

    const int64_t relayId = ++m_nextRelay;
    PendingActionRelay pending;
    pending.requester = client;
    pending.requestId = requestId;
    pending.originalRequest = message;
    pending.confirmed = false;
    m_pendingActionRelays.emplace(relayId, std::move(pending));
    dispatchActionRelay(relayId);
}

Daemon::Client *Daemon::findActionHandler(Client *preferred, const std::set<Client *> *exclude) const {
    return pickRelayClient(&Client::handlesActions, exclude, preferred);
}

void Daemon::dispatchActionRelay(int64_t relayId, Client *preferred) {
    const auto it = m_pendingActionRelays.find(relayId);
    if (it == m_pendingActionRelays.end())
        return;
    Client *handler = findActionHandler(preferred, &it->second.tried);
    const std::string action = trimmed(it->second.originalRequest["action"].toString());
    const std::string computer = trimmed(it->second.originalRequest["computer"].toString());
    if (!handler) {
        if (action != "focus" && isLocalComputerSpec(computer)) {
            const std::string agentSpec = trimmed(it->second.originalRequest["agent"].toString());
            const bool localTarget = (action == "start") || (findAgent(agentSpec, nullptr, nullptr) != nullptr);
            if (localTarget) {
                Value result = executeLocalAction(it->second.originalRequest, it->second.confirmed);
                finishFleetAction(relayId, result);
                return;
            }
        }
        finishFleetAction(relayId, actionFailure("Crew client didn't answer in time."));
        return;
    }

    it->second.tried.insert(handler);
    it->second.handler = handler;
    const bool hasMore = findActionHandler(nullptr, &it->second.tried) != nullptr;
    const bool canFallbackLocal = action != "focus" && isLocalComputerSpec(computer);
    auto timer = std::make_unique<Timer>();
    timer->setSingleShot(true);
    timer->setInterval((hasMore || canFallbackLocal) ? 4000 : actionRelayMs);
    timer->setCallback([this, alive = std::weak_ptr<bool>(m_alive), relayId, handler] {
        if (alive.expired())
            return;
        const auto cur = m_pendingActionRelays.find(relayId);
        if (cur == m_pendingActionRelays.end() || cur->second.handler != handler)
            return;
        cur->second.handler = nullptr;
        cur->second.timeout.reset();
        markClientUnresponsive(handler);
        dispatchActionRelay(relayId);
    });
    timer->start();
    it->second.timeout = std::move(timer);

    Value req = it->second.originalRequest;
    req.insert("t", "fleet_action_req");
    req.insert("r", relayId);
    req.insert("confirmed", it->second.confirmed);
    send(handler, req);
}

void Daemon::finishFleetAction(int64_t relayId, const Value &result) {
    const auto it = m_pendingActionRelays.find(relayId);
    if (it == m_pendingActionRelays.end())
        return;
    PendingActionRelay pending = std::move(it->second);
    m_pendingActionRelays.erase(it);

    if (!pending.approvalActionId.empty()) {
        // Completing an already-approved action decision card.
        const bool ok = result["ok"].toBool();
        Value entry = pending.decisionEntry;
        entry.insert("state", ok ? "approved" : "failed");
        if (!ok && result.contains("error"))
            entry.insert("detail", result["error"]);
        entry.insert("ended", nowMs());
        entry.insert("rank", 2);
        Value batch = Value::array();
        batch.append(entry);
        postToStream(nullptr, batch);
        return;
    }

    if (!pending.requester || pending.requester->gone)
        return;

    if (result["needsApproval"].toBool()) {
        Value queued = queueActionApproval(pending.originalRequest, result);
        queued.insert("t", "fleet_action_res");
        queued.insert("r", pending.requestId);
        send(pending.requester, queued);
        return;
    }

    Value reply = result;
    reply.insert("t", "fleet_action_res");
    reply.insert("r", pending.requestId);
    send(pending.requester, reply);
}

Value Daemon::executeLocalAction(const Value &message, bool confirmed) {
    const std::string action = trimmed(message["action"].toString());

    if (action == "start") {
        const std::string agent = trimmed(message["agent"].toString());
        const std::string dir = trimmed(message["dir"].toString());
        const std::string name = trimmed(message["name"].toString());
        const bool skip = message["skip"].toBool();
        if (skip && !confirmed) {
            const std::string label = name.empty() ? agent : name;
            return Value::map({{"ok", true},
                               {"needsApproval", true},
                               {"reason", "unprompted"},
                               {"summary", "Start " + label + " without permission prompts in " + displayPath(expandPath(dir))},
                               {"target", Value::map({{"host", m_id},
                                                      {"computer", hostName()},
                                                      {"agent", label}})}});
        }
        Value problem;
        Terminal *made = create(agent, dir, name, skip, &problem);
        if (!made)
            return actionFailure(formatCreateProblem(problem));
        return Value::map({{"ok", true},
                           {"id", made->id()},
                           {"name", made->name()},
                           {"agent", made->agent()},
                           {"dir", displayPath(made->directory())},
                           {"host", m_id},
                           {"computer", hostName()}});
    }

    const std::string spec = trimmed(message["agent"].toString());
    if (spec.empty())
        return actionFailure("Specify which agent.");
    std::string problem;
    Terminal *target = findAgent(spec, nullptr, &problem);
    if (!target)
        return actionFailure(problem);

    if (action == "peek") {
        Strings lines;
        if (target->started()) {
            const int want = std::clamp(message.contains("lines") ? int(message["lines"].toInt()) : 60, 1, 200);
            const int total = target->scrollbackLines() + target->rows();
            const int cols = target->cols();
            if (cols > 0 && total > 0) {
                for (int line = total - 1; line >= 0 && int(lines.size()) < want; --line) {
                    std::string row = target->text(line, 0, line, cols - 1);
                    while (!row.empty() && (row.back() == ' ' || row.back() == '\t' || row.back() == '\r'))
                        row.pop_back();
                    if (!trimmed(row).empty())
                        lines.push_back(std::move(row));
                }
                std::reverse(lines.begin(), lines.end());
            }
        }
        Value res = Value::map({{"ok", true},
                                {"id", target->id()},
                                {"name", target->name()},
                                {"host", m_id},
                                {"computer", hostName()},
                                {"running", target->running()},
                                {"busy", target->busy()},
                                {"activity", target->activity()},
                                {"lines", Value::strings(lines)},
                                {"observation", target->observer().snapshot()}});
        if (message["history"].toBool())
            res.insert("history", target->observer().history());
        return res;
    }

    if (action == "answer") {
        const std::string request = trimmed(message["request"].toString());
        const std::string choice = trimmed(message["choice"].toString());
        const std::string text = message["text"].toString();
        if (request.empty() || choice.empty())
            return actionFailure("Both request and choice are required.");
        const bool ok = target->answer(request, choice, text);
        if (!ok)
            return actionFailure("That prompt is no longer waiting or the choice didn't match.");
        return Value::map({{"ok", true},
                           {"id", target->id()},
                           {"name", target->name()},
                           {"host", m_id},
                           {"computer", hostName()}});
    }

    if (action == "close") {
        if (target->running() && !confirmed) {
            return Value::map({{"ok", true},
                               {"needsApproval", true},
                               {"reason", "running"},
                               {"summary", "Close running agent " + target->name() + " on " + hostName()},
                               {"target", Value::map({{"host", m_id},
                                                      {"computer", hostName()},
                                                      {"session", target->id()},
                                                      {"agent", target->name()}})}});
        }
        const std::string id = target->id();
        const std::string name = target->name();
        close(target);
        return Value::map({{"ok", true}, {"id", id}, {"name", name}, {"host", m_id}, {"computer", hostName()}});
    }

    if (action == "restart") {
        if (target->busy() && !confirmed) {
            return Value::map({{"ok", true},
                               {"needsApproval", true},
                               {"reason", "busy"},
                               {"summary", "Restart busy agent " + target->name() + " on " + hostName()},
                               {"target", Value::map({{"host", m_id},
                                                      {"computer", hostName()},
                                                      {"session", target->id()},
                                                      {"agent", target->name()}})}});
        }
        restart(target);
        return Value::map({{"ok", true},
                           {"id", target->id()},
                           {"name", target->name()},
                           {"host", m_id},
                           {"computer", hostName()}});
    }

    if (action == "rename") {
        const std::string name = trimmed(message["name"].toString());
        if (name.empty())
            return actionFailure("New name can't be empty.");
        target->setName(name);
        return Value::map({{"ok", true},
                           {"id", target->id()},
                           {"name", target->name()},
                           {"host", m_id},
                           {"computer", hostName()}});
    }

    return actionFailure("Unknown fleet action \"" + action + "\".");
}

Value Daemon::queueActionApproval(const Value &request, const Value &checkResult) {
    const std::string id = newUuid();
    const int64_t at = nowMs();
    const Value &target = checkResult["target"];
    const std::string summary = checkResult["summary"].toString();
    const std::string reason = checkResult["reason"].toString();

    Value item = Value::map({{"kind", "action"},
                             {"id", id},
                             {"host", m_id},
                             {"action", request["action"].toString()},
                             {"summary", summary},
                             {"reason", reason}});
    if (target.isMap()) {
        for (const char *k : {"agent", "session", "computer"}) {
            if (target.contains(k) && !target[k].toString().empty())
                item.insert(k, target[k]);
        }
        if (target.contains("host") && !target["host"].toString().empty())
            item.insert("targetHost", target["host"]);
    }

    const std::string key = "a/" + m_id + "/" + id;
    Value entry = Value::map({{"key", key},
                              {"kind", "decision"},
                              {"state", "open"},
                              {"rank", 0},
                              {"at", at},
                              {"item", item}});

    // Store concrete target id/host when known so approval executes on the exact target.
    Value storedReq = request;
    if (target.isMap()) {
        if (!target["session"].toString().empty())
            storedReq.insert("agent", target["session"].toString());
        if (!target["host"].toString().empty())
            storedReq.insert("computer", target["host"].toString());
    }

    m_pendingActions.push_back(PendingAction{id, storedReq, entry, at});
    saveLater();

    Value batch = Value::array();
    batch.append(entry);
    postToStream(nullptr, batch);

    return Value::map({{"ok", true},
                       {"status", "approval"},
                       {"id", id},
                       {"key", key},
                       {"summary", summary},
                       {"reason", reason}});
}

void Daemon::approveAction(Client *approver, const std::string &id, bool ok) {
    const auto it = std::find_if(m_pendingActions.begin(), m_pendingActions.end(),
                                 [&](const PendingAction &a) { return a.id == id; });
    if (it == m_pendingActions.end())
        return;
    PendingAction action = std::move(*it);
    m_pendingActions.erase(it);
    saveLater();

    if (!ok) {
        Value entry = action.decisionEntry;
        entry.insert("state", "declined");
        entry.insert("ended", nowMs());
        entry.insert("rank", 2);
        Value batch = Value::array();
        batch.append(entry);
        postToStream(nullptr, batch);
        return;
    }

    Client *handler = findActionHandler(approver);
    if (!handler) {
        Value result = executeLocalAction(action.request, true);
        const bool succeeded = result["ok"].toBool();
        Value entry = action.decisionEntry;
        entry.insert("state", succeeded ? "approved" : "failed");
        if (!succeeded && result.contains("error"))
            entry.insert("detail", result["error"]);
        entry.insert("ended", nowMs());
        entry.insert("rank", 2);
        Value batch = Value::array();
        batch.append(entry);
        postToStream(nullptr, batch);
        return;
    }

    const int64_t relayId = ++m_nextRelay;
    PendingActionRelay pending;
    pending.originalRequest = action.request;
    pending.confirmed = true;
    pending.approvalActionId = action.id;
    pending.decisionEntry = action.decisionEntry;
    m_pendingActionRelays.emplace(relayId, std::move(pending));
    dispatchActionRelay(relayId, approver);
}

} // namespace crewd
