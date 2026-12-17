// Built-in stdio MCP server (`crewd --mcp`) exposing Crew's fleet tools to a
// headless Supervisor CLI agent (Claude Code, Codex, or Antigravity).
// Plain C++ with zero external dependencies.

#include "mcp.h"
#include "protocol.h"
#include "system.h"

#include <cerrno>
#include <cstdio>
#include <cstring>
#include <iostream>
#include <poll.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

namespace crewd {
namespace {

Value prop(const std::string &type, const std::string &desc) {
    return Value::map({{"type", type}, {"description", desc}});
}

Value schema(Value properties, const std::vector<std::string> &required = {}) {
    Value s = Value::map({{"type", "object"}, {"properties", std::move(properties)}});
    if (!required.empty())
        s.insert("required", Value::strings(required));
    return s;
}

Value toolSpec(const std::string &name, const std::string &description, Value inputSchema) {
    return Value::map({{"name", name}, {"description", description}, {"inputSchema", std::move(inputSchema)}});
}

Value allTools() {
    Value list = Value::array();
    list.append(toolSpec(
        "list_agents",
        "List all Crew agents across every connected computer with state, phase, folder, recent screen_tail, pending prompt request, connected computers with recent folders, and open pending_decisions.",
        schema(Value::map({
            {"computer", prop("string", "Optional computer name or host key filter (case-insensitive substring).")},
            {"state", prop("string", "Optional state filter (e.g. working, needs you, done, idle, failed, exited).")},
        }))));
    list.append(toolSpec(
        "read_screen",
        "Read recent terminal lines and pending prompt observation for an agent without resizing or focusing it.",
        schema(Value::map({
                   {"agent", prop("string", "Agent name or UUID from list_agents.")},
                   {"computer", prop("string", "Optional computer name or host key when agent names repeat.")},
                   {"lines", prop("integer", "Number of non-blank lines to read (1-200, default 60).")},
                   {"history", prop("boolean", "Include recent observer event history.")},
               }),
               {"agent"})));
    list.append(toolSpec(
        "send_message",
        "Send a one-line instruction to an agent once it is idle. Safe user-requested instructions deliver immediately; destructive commands, bursts, or skip-permissions (Auto) targets post a confirmation card for human approval.",
        schema(Value::map({
                   {"agent", prop("string", "Target agent name (fuzzy matched) or UUID.")},
                   {"text", prop("string", "Short, self-contained message to send.")},
                   {"computer", prop("string", "Optional computer name or host key when agent names repeat.")},
               }),
               {"agent", "text"})));
    list.append(toolSpec(
        "answer_question",
        "Answer a recognized prompt on an agent using the request_id and choice key reported by list_agents or read_screen.",
        schema(Value::map({
                   {"agent", prop("string", "Target agent name or UUID.")},
                   {"request_id", prop("string", "Single-use request id from observation.request.id.")},
                   {"choice", prop("string", "Choice key from observation.request.choices[].choice.")},
                   {"computer", prop("string", "Optional computer name or host key when agent names repeat.")},
               }),
               {"agent", "request_id", "choice"})));
    list.append(toolSpec(
        "start_agent",
        "Start a new Crew agent in a directory on a computer.",
        schema(Value::map({
                   {"agent_type", prop("string", "CLI to run: claude, codex, or agy.")},
                   {"directory", prop("string", "Optional working directory path (may start with ~, or a bare project name matched against that computer's recent folders; defaults to home).")},
                   {"name", prop("string", "Optional display name for the agent.")},
                   {"computer", prop("string", "Optional computer name or host key (defaults to the primary computer).")},
                   {"skip_permissions", prop("boolean", "Run without permission prompts (requires human approval).")},
               }),
               {"agent_type"})));
    list.append(toolSpec(
        "focus_agent",
        "Bring an agent to the foreground in the active Crew desktop window or iPhone app.",
        schema(Value::map({
                   {"agent", prop("string", "Target agent name (fuzzy matched) or UUID.")},
                   {"computer", prop("string", "Optional computer name or host key when agent names repeat.")},
               }),
               {"agent"})));
    list.append(toolSpec(
        "read_stream",
        "Read recent entries from the shared Supervisor stream (user turns, Supervisor replies, agent finished/needs-you/failed events, and open/resolved decision cards).",
        schema(Value::map({
            {"limit", prop("integer", "Number of most recent entries to return (1-100, default 20).")},
        }))));
    list.append(toolSpec(
        "close_agent",
        "Close an agent. If the agent is currently running, posts a decision card for human approval instead of closing immediately.",
        schema(Value::map({
                   {"agent", prop("string", "Target agent name or UUID.")},
                   {"computer", prop("string", "Optional computer name or host key when agent names repeat.")},
               }),
               {"agent"})));
    list.append(toolSpec(
        "restart_agent",
        "Restart an agent. If the agent is currently busy, posts a decision card for human approval instead of restarting immediately.",
        schema(Value::map({
                   {"agent", prop("string", "Target agent name or UUID.")},
                   {"computer", prop("string", "Optional computer name or host key when agent names repeat.")},
               }),
               {"agent"})));
    list.append(toolSpec(
        "rename_agent",
        "Rename an existing agent.",
        schema(Value::map({
                   {"agent", prop("string", "Target agent name or UUID.")},
                   {"name", prop("string", "New display name.")},
                   {"computer", prop("string", "Optional computer name or host key when agent names repeat.")},
               }),
               {"agent", "name"})));
    list.append(toolSpec(
        "get_config",
        "Read Crew desktop/iOS/supervisor configuration. Keys: display.tabs, display.fontSize, display.scrollSpeed, updates.channel, updates.autoCheck, supervisor.primary, supervisor.agent, supervisor.model, voice.voice, voice.language, voice.bargeIn, agents.askBeforeMessages.",
        schema(Value::map({
            {"target", prop("string", "Optional platform target: desktop or ios (omit for both).")},
            {"key", prop("string", "Optional dotted setting key (e.g. display.tabs, supervisor.agent, agents.askBeforeMessages).")},
        }))));
    list.append(toolSpec(
        "set_config",
        "Update any Crew preference (validated, applied live, and synced across devices). Keys: display.tabs (vertical|horizontal), display.fontSize (9-32 desktop / 8-22 ios), display.scrollSpeed (0.25-5.0), updates.channel (stable|edge), updates.autoCheck (bool), supervisor.primary (computer id or empty), supervisor.agent (claude|codex|agy), supervisor.model (string), voice.voice (Puck|Charon|Kore|Fenrir|Aoede|Leda|Orus|Zephyr), voice.language (empty or BCP-47), voice.bargeIn (bool), agents.askBeforeMessages (bool).",
        schema(Value::map({
                   {"target", prop("string", "Platform target: desktop or ios.")},
                   {"key", prop("string", "Dotted setting key (e.g. display.tabs, display.fontSize, updates.channel, supervisor.agent, voice.voice, agents.askBeforeMessages).")},
                   {"value", prop("string", "New value (numbers and booleans are parsed automatically).")},
               }),
               {"target", "key", "value"})));
    list.append(toolSpec(
        "notify_user",
        "Send a push notification to the user's desktop and/or phone. Use SPARINGLY — ONLY when the user explicitly asked to be notified (for example, 'ping me when this finishes' or 'notify my phone when the build is done'). Never send unsolicited notifications.",
        schema(Value::map({
                   {"message", prop("string", "Short, self-contained notification body (1-2 sentences, max 500 chars).")},
                   {"title", prop("string", "Optional concise title (defaults to 'Crew Supervisor').")},
                   {"target", prop("string", "Where to deliver: 'all' (default), 'desktop', or 'phone'.")},
               }),
               {"message"})));
    return list;
}

Value jsonRpcResult(const Value &id, Value result) {
    return Value::map({{"jsonrpc", "2.0"}, {"id", id}, {"result", std::move(result)}});
}

Value jsonRpcError(const Value &id, int code, const std::string &message) {
    return Value::map({{"jsonrpc", "2.0"},
                       {"id", id},
                       {"error", Value::map({{"code", code}, {"message", message}})}});
}

Value toolOutput(const Value &payload, bool isError) {
    Value content = Value::array();
    content.append(Value::map({{"type", "text"}, {"text", payload.toCompactJson()}}));
    return Value::map({{"content", std::move(content)}, {"isError", isError}});
}

Value toolError(const std::string &message) {
    return toolOutput(Value::map({{"ok", false}, {"error", message}}), true);
}

Value filterAgents(const Value &daemonReply, const Value &args) {
    const std::string compFilter = lowercase(trimmed(args["computer"].toString()));
    const std::string stateFilter = lowercase(trimmed(args["state"].toString()));
    Value filtered = Value::array();
    for (const Value &a : daemonReply["agents"].list()) {
        if (!compFilter.empty()) {
            const std::string comp = lowercase(a["computer"].toString());
            const std::string host = lowercase(a["host"].toString());
            if (comp.find(compFilter) == std::string::npos && host.find(compFilter) == std::string::npos)
                continue;
        }
        if (!stateFilter.empty()) {
            const std::string st = lowercase(a["state"].toString());
            const std::string ph = lowercase(a["phase"].toString());
            if (st != stateFilter && ph != stateFilter)
                continue;
        }
        filtered.append(a);
    }
    Value out = Value::map({{"ok", true},
                            {"scope", daemonReply["scope"].toString().empty() ? "local" : daemonReply["scope"].toString()},
                            {"agents", std::move(filtered)}});
    if (daemonReply["computers"].isArray())
        out.insert("computers", daemonReply["computers"]);
    if (daemonReply["pending_decisions"].isArray())
        out.insert("pending_decisions", daemonReply["pending_decisions"]);
    return out;
}

Value callTool(const std::string &name, const Value &args, const DaemonRequestFn &daemonRequest) {
    const auto sendReq = [&](const Value &req, Value *out) -> bool {
        return daemonRequest && daemonRequest(req, out);
    };

    if (name == "list_agents") {
        Value reply;
        if (!sendReq(Value::map({{"t", "fleet_list"}, {"r", 1}}), &reply) || !reply["ok"].toBool())
            return toolError(reply["error"].toString().empty() ? "Couldn't reach crewd." : reply["error"].toString());
        return toolOutput(filterAgents(reply, args), false);
    }

    if (name == "send_message") {
        const std::string agent = trimmed(args["agent"].toString());
        const std::string text = args["text"].toString();
        if (agent.empty() || trimmed(text).empty())
            return toolError("Both agent and text are required.");
        Value req = Value::map({{"t", "agent_send"},
                                {"r", 1},
                                {"supervisor", true},
                                {"to", agent},
                                {"text", text},
                                {"computer", trimmed(args["computer"].toString())}});
        Value reply;
        if (!sendReq(req, &reply))
            return toolError("Couldn't reach crewd.");
        const bool ok = reply["ok"].toBool();
        Value out = Value::map({{"ok", ok}});
        for (const char *k : {"status", "to", "error", "id"})
            if (reply.contains(k))
                out.insert(k, reply[k]);
        return toolOutput(out, !ok);
    }

    if (name == "read_stream") {
        Value req = Value::map({{"t", "stream_tail"}, {"r", 1}});
        if (args.contains("limit"))
            req.insert("limit", args["limit"].toInt(20));
        Value reply;
        if (!sendReq(req, &reply) || !reply["ok"].toBool())
            return toolError(reply["error"].toString().empty() ? "Couldn't reach crewd." : reply["error"].toString());
        return toolOutput(Value::map({{"ok", true},
                                      {"entries", reply["entries"]},
                                      {"pending_decisions", reply["pending_decisions"]}}),
                          false);
    }

    if (name == "read_screen" || name == "answer_question" || name == "start_agent"
        || name == "close_agent" || name == "restart_agent" || name == "rename_agent"
        || name == "focus_agent") {
        Value req = Value::map({{"t", "fleet_action"}, {"r", 1}});
        if (name == "read_screen") {
            req.insert("action", "peek");
            req.insert("agent", trimmed(args["agent"].toString()));
            if (args.contains("lines"))
                req.insert("lines", args["lines"].toInt(60));
            if (args.contains("history"))
                req.insert("history", args["history"].toBool());
        } else if (name == "answer_question") {
            req.insert("action", "answer");
            req.insert("agent", trimmed(args["agent"].toString()));
            req.insert("request", trimmed(args["request_id"].toString()));
            req.insert("choice", trimmed(args["choice"].toString()));
        } else if (name == "start_agent") {
            req.insert("action", "start");
            req.insert("agent", trimmed(args["agent_type"].toString()));
            req.insert("dir", trimmed(args["directory"].toString()));
            if (args.contains("name"))
                req.insert("name", trimmed(args["name"].toString()));
            if (args.contains("skip_permissions"))
                req.insert("skip", args["skip_permissions"].toBool());
        } else if (name == "close_agent") {
            req.insert("action", "close");
            req.insert("agent", trimmed(args["agent"].toString()));
        } else if (name == "restart_agent") {
            req.insert("action", "restart");
            req.insert("agent", trimmed(args["agent"].toString()));
        } else if (name == "rename_agent") {
            req.insert("action", "rename");
            req.insert("agent", trimmed(args["agent"].toString()));
            req.insert("name", trimmed(args["name"].toString()));
        } else if (name == "focus_agent") {
            req.insert("action", "focus");
            req.insert("agent", trimmed(args["agent"].toString()));
        }
        if (args.contains("computer") && !trimmed(args["computer"].toString()).empty())
            req.insert("computer", trimmed(args["computer"].toString()));

        Value reply;
        if (!sendReq(req, &reply))
            return toolError("Couldn't reach crewd.");
        const bool ok = reply["ok"].toBool();
        Value out = Value::map();
        for (const auto &[k, v] : reply.entries()) {
            if (k != "t" && k != "r")
                out.insert(k, v);
        }
        return toolOutput(out, !ok);
    }

    if (name == "get_config") {
        Value req = Value::map({{"t", "config"}, {"r", 1}, {"action", "get"}});
        if (args.contains("target") && !trimmed(args["target"].toString()).empty())
            req.insert("target", trimmed(args["target"].toString()));
        if (args.contains("key") && !trimmed(args["key"].toString()).empty())
            req.insert("key", trimmed(args["key"].toString()));
        Value reply;
        if (!sendReq(req, &reply))
            return toolError("Couldn't reach crewd.");
        const bool ok = reply["ok"].toBool();
        Value out = Value::map();
        for (const auto &[k, v] : reply.entries()) {
            if (k != "t" && k != "r")
                out.insert(k, v);
        }
        return toolOutput(out, !ok);
    }

    if (name == "set_config") {
        const std::string target = trimmed(args["target"].toString());
        const std::string key = trimmed(args["key"].toString());
        if (target.empty() || key.empty() || !args.contains("value"))
            return toolError("target, key, and value are required.");
        Value val = args["value"];
        if (val.isString()) {
            const std::string raw = trimmed(val.toString());
            if (raw == "true")
                val = Value(true);
            else if (raw == "false")
                val = Value(false);
            else {
                bool parsedOk = false;
                const Value parsed = Value::fromJson(raw, &parsedOk);
                if (parsedOk && (parsed.type() == Value::Int || parsed.type() == Value::Double))
                    val = parsed;
            }
        }
        Value req = Value::map({{"t", "config"},
                                {"r", 1},
                                {"action", "set"},
                                {"target", target},
                                {"key", key},
                                {"value", val}});
        Value reply;
        if (!sendReq(req, &reply))
            return toolError("Couldn't reach crewd.");
        const bool ok = reply["ok"].toBool();
        Value out = Value::map();
        for (const auto &[k, v] : reply.entries()) {
            if (k != "t" && k != "r")
                out.insert(k, v);
        }
        return toolOutput(out, !ok);
    }

    if (name == "notify_user") {
        const std::string body = trimmed(args["message"].toString().empty()
                                             ? args["body"].toString()
                                             : args["message"].toString());
        if (body.empty())
            return toolError("message is required.");
        Value req = Value::map({{"t", "notify"},
                                {"r", 1},
                                {"supervisor", true},
                                {"body", body}});
        if (args.contains("title") && !trimmed(args["title"].toString()).empty())
            req.insert("title", trimmed(args["title"].toString()));
        if (args.contains("target") && !trimmed(args["target"].toString()).empty())
            req.insert("target", trimmed(args["target"].toString()));
        Value reply;
        if (!sendReq(req, &reply))
            return toolError("Couldn't reach crewd.");
        const bool ok = reply["ok"].toBool();
        Value out = Value::map();
        for (const auto &[k, v] : reply.entries()) {
            if (k != "t" && k != "r")
                out.insert(k, v);
        }
        return toolOutput(out, !ok);
    }

    return toolError("Unknown tool \"" + name + "\".");
}

bool socketRequest(const std::string &socketPath, const Value &request, Value *reply) {
    sockaddr_un address{};
    address.sun_family = AF_UNIX;
    if (socketPath.size() >= sizeof address.sun_path)
        return false;
    std::memcpy(address.sun_path, socketPath.c_str(), socketPath.size() + 1);
    const int fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0)
        return false;
    if (::connect(fd, reinterpret_cast<sockaddr *>(&address), sizeof address) != 0) {
        ::close(fd);
        return false;
    }
#ifdef SO_NOSIGPIPE
    const int on = 1;
    ::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
#endif

    const std::string body = request.toCbor();
    const uint32_t len = uint32_t(body.size());
    std::string packet;
    packet.reserve(4 + body.size());
    packet.push_back(char(len >> 24));
    packet.push_back(char(len >> 16));
    packet.push_back(char(len >> 8));
    packet.push_back(char(len));
    packet += body;

    size_t sent = 0;
    while (sent < packet.size()) {
#ifdef MSG_NOSIGNAL
        const ssize_t n = ::send(fd, packet.data() + sent, packet.size() - sent, MSG_NOSIGNAL);
#else
        const ssize_t n = ::write(fd, packet.data() + sent, packet.size() - sent);
#endif
        if (n > 0) {
            sent += size_t(n);
            continue;
        }
        if (n < 0 && errno == EINTR)
            continue;
        ::close(fd);
        return false;
    }

    std::string in;
    const int64_t deadline = nowMs() + 20000;
    for (;;) {
        const int64_t remaining = deadline - nowMs();
        if (remaining <= 0) {
            ::close(fd);
            return false;
        }
        pollfd pfd{fd, POLLIN, 0};
        const int ready = ::poll(&pfd, 1, int(remaining));
        if (ready < 0) {
            if (errno == EINTR)
                continue;
            ::close(fd);
            return false;
        }
        if (ready == 0) {
            ::close(fd);
            return false;
        }
        char buf[65536];
        const ssize_t n = ::read(fd, buf, sizeof buf);
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0) {
            ::close(fd);
            return false;
        }
        in.append(buf, size_t(n));
        if (in.size() >= 4) {
            const auto *p = reinterpret_cast<const unsigned char *>(in.data());
            const uint32_t flen = uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 8 | p[3];
            if (flen > frameLimit) {
                ::close(fd);
                return false;
            }
            if (in.size() >= 4 + flen) {
                bool ok = false;
                Value parsed = Value::fromCbor(in.substr(4, flen), &ok);
                ::close(fd);
                if (!ok || !parsed.isMap())
                    return false;
                if (reply)
                    *reply = std::move(parsed);
                return true;
            }
        }
    }
}

} // namespace

bool handleMcpRequest(const Value &request, const DaemonRequestFn &daemonRequest, Value *reply) {
    if (!request.isMap()) {
        if (reply)
            *reply = jsonRpcError(Value(nullptr), -32600, "Invalid Request");
        return true;
    }
    const std::string method = request["method"].toString();
    const bool hasId = request.contains("id") && !request["id"].isNull();
    const Value id = request["id"];

    if (!hasId || startsWith(method, "notifications/"))
        return false;

    if (method == "initialize") {
        std::string proto = request["params"]["protocolVersion"].toString();
        if (proto != "2024-11-05" && proto != "2025-03-26" && proto != "2025-06-18")
            proto = "2024-11-05";
        if (reply) {
            *reply = jsonRpcResult(
                id,
                Value::map({{"protocolVersion", proto},
                            {"capabilities", Value::map({{"tools", Value::map()}})},
                            {"serverInfo", Value::map({{"name", "crew"}, {"version", version}})}}));
        }
        return true;
    }

    if (method == "ping") {
        if (reply)
            *reply = jsonRpcResult(id, Value::map());
        return true;
    }

    if (method == "tools/list") {
        if (reply)
            *reply = jsonRpcResult(id, Value::map({{"tools", allTools()}}));
        return true;
    }

    if (method == "tools/call") {
        const Value &params = request["params"];
        const std::string toolName = params["name"].toString();
        const Value args = params["arguments"].isMap() ? params["arguments"] : Value::map();
        if (reply)
            *reply = jsonRpcResult(id, callTool(toolName, args, daemonRequest));
        return true;
    }

    if (reply)
        *reply = jsonRpcError(id, -32601, "Method not found: " + method);
    return true;
}

int runMcpServer(const std::string &socketPath) {
    auto requester = [&](const Value &req, Value *rep) { return socketRequest(socketPath, req, rep); };
    std::string line;
    while (std::getline(std::cin, line)) {
        if (!line.empty() && line.back() == '\r')
            line.pop_back();
        if (trimmed(line).empty())
            continue;
        bool ok = false;
        const Value req = Value::fromJson(line, &ok);
        Value reply;
        if (!ok) {
            reply = jsonRpcError(Value(nullptr), -32700, "Parse error");
            const std::string out = reply.toCompactJson();
            std::fwrite(out.data(), 1, out.size(), stdout);
            std::fputc('\n', stdout);
            std::fflush(stdout);
            continue;
        }
        if (handleMcpRequest(req, requester, &reply)) {
            const std::string out = reply.toCompactJson();
            std::fwrite(out.data(), 1, out.size(), stdout);
            std::fputc('\n', stdout);
            std::fflush(stdout);
        }
    }
    return 0;
}

} // namespace crewd
