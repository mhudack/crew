#include "daemon.h"

#include "config.h"
#include "protocol.h"
#include "system.h"

#include <algorithm>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <pwd.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

namespace crewd {

namespace {

constexpr size_t recentLimit = 8;

// A window that has this much still to read gets nothing more until it has
// caught up; what changes meanwhile is sent as it stands then. On a slow link
// that skips the frames in between instead of queuing every one.
constexpr size_t backlogLimit = 1024 * 1024;

// Lines of scrollback a window that has fallen behind may still be sent one
// by one; past this it gets the whole screen again instead.
constexpr size_t linesLimit = 1000;

// Largest single-shot screenshot/media accepted over pasteImage/uploadImage (32 MiB).
constexpr size_t imagePasteLimit = 32 * 1024 * 1024;
// Largest chunked media upload (videos, large attachments: 256 MiB total, 4 MiB/chunk).
constexpr size_t mediaUploadLimit = 256 * 1024 * 1024;
constexpr size_t mediaChunkLimit = 4 * 1024 * 1024;
constexpr size_t maxConcurrentUploadsPerClient = 8;

std::string sanitizeMediaExt(const std::string &raw) {
    const std::string ext = lowercase(trimmed(raw));
    if (ext == "png" || ext == "jpg" || ext == "jpeg" || ext == "webp" || ext == "gif")
        return ext == "jpeg" ? std::string("jpg") : ext;
    if (ext == "mp4" || ext == "mov" || ext == "webm" || ext == "m4v" || ext == "mkv")
        return ext;
    return "png";
}

bool writeAllFd(int fd, const char *data, size_t size, std::string *error) {
    const char *p = data;
    size_t remaining = size;
    while (remaining > 0) {
        const ssize_t n = ::write(fd, p, remaining);
        if (n > 0) {
            p += n;
            remaining -= size_t(n);
            continue;
        }
        if (n < 0 && errno == EINTR)
            continue;
        if (error)
            *error = std::strerror(errno);
        return false;
    }
    return true;
}

int openUploadFile(const std::string &ext, std::string *pathOut, std::string *error) {
    std::string tmpDir = env("TMPDIR");
    while (tmpDir.size() > 1 && tmpDir.back() == '/')
        tmpDir.pop_back();
    if (tmpDir.empty() || !isDirectory(tmpDir))
        tmpDir = "/tmp";

    // Best-effort cleanup of our own uploaded media older than 24 hours.
    const int64_t cutoff = nowMs() - int64_t(24) * 60 * 60 * 1000;
    for (const std::string &name : listDirectory(tmpDir)) {
        if (!startsWith(name, "crew-paste-"))
            continue;
        const std::string candidate = tmpDir + "/" + name;
        const int64_t mtime = modifiedMs(candidate);
        if (mtime > 0 && mtime < cutoff)
            ::unlink(candidate.c_str());
    }

    const std::string safeExt = sanitizeMediaExt(ext);
    const std::string path = tmpDir + "/crew-paste-" + newUuid() + "." + safeExt;
    const int fd = ::open(path.c_str(), O_CREAT | O_EXCL | O_WRONLY, 0600);
    if (fd < 0) {
        if (error)
            *error = std::strerror(errno);
        return -1;
    }
    if (pathOut)
        *pathOut = path;
    return fd;
}

std::string savePastedImage(const std::string &data, const std::string &ext, std::string *error) {
    if (data.empty() || data.size() > imagePasteLimit) {
        if (error)
            *error = "media size out of range";
        return {};
    }
    std::string path;
    const int fd = openUploadFile(ext, &path, error);
    if (fd < 0)
        return {};
    if (!writeAllFd(fd, data.data(), data.size(), error)) {
        ::close(fd);
        ::unlink(path.c_str());
        return {};
    }
    if (::close(fd) != 0) {
        if (error)
            *error = std::strerror(errno);
        ::unlink(path.c_str());
        return {};
    }
    return path;
}

// The most often updates go out while a terminal keeps changing (~120 Hz).
constexpr long long frameMs = 8;

#ifdef MSG_NOSIGNAL
constexpr int sendFlags = MSG_NOSIGNAL;
#else
constexpr int sendFlags = 0;
#endif

void nonblocking(int fd) {
    ::fcntl(fd, F_SETFL, ::fcntl(fd, F_GETFL) | O_NONBLOCK);
    ::fcntl(fd, F_SETFD, FD_CLOEXEC);
#ifdef SO_NOSIGPIPE
    // macOS has no MSG_NOSIGNAL; a window that goes mid-write mustn't take
    // crewd with it.
    const int on = 1;
    ::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
#endif
}

Value cursorOf(const Terminal *terminal) {
    return Value::array({terminal->cursor().row, terminal->cursor().col, terminal->cursorVisible()});
}

Value encodedRow(const Cells &cells) { return encodeRow(cells.data(), int(cells.size())); }

// Whether `name` starts with `prefix`, ignoring case.
bool startsWithFolded(const std::string &name, const std::string &prefix) {
    return startsWith(lowercase(name), lowercase(prefix));
}

bool isSafeConversationId(const std::string &id) {
    return !id.empty() && id.size() <= 128 && id != "." && id != ".." && id.find('/') == std::string::npos
        && id.find('\\') == std::string::npos && id.find('\0') == std::string::npos;
}

// Codex's session files for a conversation, anywhere under the folder.
bool hasRollout(const std::string &folder, const std::string &suffix, int depth) {
    if (depth > 6)
        return false;
    for (const std::string &name : listDirectory(folder)) {
        const std::string path = folder + "/" + name;
        if (startsWith(name, "rollout-") && endsWith(name, suffix))
            return true;
        if (isDirectory(path) && hasRollout(path, suffix, depth + 1))
            return true;
    }
    return false;
}

// Collapse whitespace to single spaces and truncate to 200 bytes for one-line questions.
std::string oneLineQuestion(const std::string &raw) {
    std::string out;
    bool inSpace = true;
    for (const char ch : raw) {
        if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n') {
            if (!inSpace) {
                out += ' ';
                inSpace = true;
            }
        } else {
            out += ch;
            inSpace = false;
        }
    }
    while (!out.empty() && out.back() == ' ')
        out.pop_back();
    if (out.size() > 200)
        out = out.substr(0, 199) + "\xe2\x80\xa6";
    return out;
}

bool agentChangedMeaningfully(const Value &prev, const Value &next) {
    const auto str = [](const Value &v, const char *k) -> const std::string & { return v[k].toString(); };
    if (str(prev, "state") != str(next, "state") || str(prev, "phase") != str(next, "phase")
        || str(prev, "question") != str(next, "question") || str(prev, "kind") != str(next, "kind")
        || str(prev, "name") != str(next, "name") || prev["running"].toBool() != next["running"].toBool()
        || prev["failed"].toBool() != next["failed"].toBool()
        || prev["reachable"].toBool() != next["reachable"].toBool())
        return true;
    const std::string prevReq = prev["request"]["id"].toString();
    const std::string nextReq = next["request"]["id"].toString();
    return prevReq != nextReq;
}

Value buildEventFrame(const std::string &eventType, const std::string &scope, const Value &agent,
                      const std::string &prevState = {}, const std::string &prevPhase = {}) {
    Value frame = Value::map({{"t", "event"}, {"ts", nowMs()}, {"event", eventType}, {"scope", scope}});
    for (const auto &[k, v] : agent.entries())
        frame.insert(k, v);
    if (!prevState.empty())
        frame.insert("prev_state", prevState);
    if (!prevPhase.empty())
        frame.insert("prev_phase", prevPhase);
    return frame;
}

} // namespace

Daemon::Daemon(const std::string &stateDirectory, const std::string &socketPath,
               std::map<std::string, Strings> programs)
    : m_stateDirectory(stateDirectory), m_stateFile(stateDirectory + "/sessions.json"),
      m_idFile(stateDirectory + "/id"), m_socketPath(socketPath),
      m_streamFile(stateDirectory + "/supervisor-stream.json"),
      m_programs(std::move(programs)) {
    // Saving waits for a quiet moment, so dragging through a rename or a
    // reorder writes the file once.
    m_saveLater.setSingleShot(true);
    m_saveLater.setInterval(200);
    m_saveLater.setCallback([this] { save(); });
    m_saveStream.setSingleShot(true);
    m_saveStream.setInterval(1000);
    m_saveStream.setCallback([this] { saveStream(); });

    // What changed is sent at most once a frame.
    m_frame.setSingleShot(true);
    m_frame.setInterval(frameMs);
    m_frame.setCallback([this] { flush(); });

    m_idle.setSingleShot(true);
    m_idle.setCallback([this] {
        bool connected = false;
        for (const auto &client : m_clients)
            connected = connected || !client->gone;
        if (!connected && !anyRunning() && onIdle)
            onIdle();
    });

    m_codexWatch.setInterval(2000);
    m_codexWatch.setCallback([this] { findCodexConversations(); });
    m_agyWatch.setInterval(2000);
    m_agyWatch.setCallback([this] { findAgyConversations(); });
    // Messages between agents wait for their agent to be idle.
    m_deliver.setInterval(1000);
    m_deliver.setCallback([this] { deliverMessages(); });
    m_transcriptPoll.setInterval(400);
    m_transcriptPoll.setCallback([this] { pollTranscripts(); });
    loadId();
    load();
    loadStream();
    m_supervisor = std::make_unique<SupervisorAgent>(
        m_stateDirectory, m_socketPath, m_hookProgram, hostName(),
        [this](const Value &entries) { postToStream(nullptr, entries); },
        [this](const Value &) { broadcastSupervisorStatus(); },
        [this]() { return buildSupervisorContext(); },
        [this](const std::string &spec) { return resolveAgentDisplayName(spec); });
    syncFleetWatch();
}

Daemon::~Daemon() {
    if (m_supervisor)
        m_supervisor->stop();
    if (m_saveLater.active())
        save();
    if (m_saveStream.active())
        saveStream();
    for (const auto &client : m_clients) {
        for (auto &[uid, up] : client->uploads) {
            if (up.fd >= 0)
                ::close(up.fd);
            if (!up.path.empty())
                ::unlink(up.path.c_str());
        }
        client->uploads.clear();
        if (!client->gone) {
            Loop::instance().unwatch(client->watch);
            ::close(client->fd);
        }
    }
    m_clients.clear();
    for (Terminal *terminal : m_terminals)
        delete terminal;
    m_terminals.clear();
    m_closing.clear();
    if (m_listenFd >= 0) {
        Loop::instance().unwatch(m_listenWatch);
        ::close(m_listenFd);
        ::unlink(m_socketPath.c_str());
    }
    if (m_lockFd >= 0)
        ::close(m_lockFd);
}

bool Daemon::listen(std::string *error) {
    const auto fail = [&](const std::string &what) {
        if (error)
            *error = what;
        return false;
    };
    const std::string folder = parentPath(m_socketPath);
    makePath(folder);
    ::chmod(folder.c_str(), 0700);

    // One crewd to a socket. The lock goes with the process, so a crewd that
    // crashed doesn't keep the next one out.
    m_lockFd = ::open((m_socketPath + ".lock").c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    if (m_lockFd < 0 || ::flock(m_lockFd, LOCK_EX | LOCK_NB) != 0)
        return fail("another crewd is already running on " + m_socketPath);

    sockaddr_un address{};
    address.sun_family = AF_UNIX;
    if (m_socketPath.size() >= sizeof address.sun_path)
        return fail("the socket's path is too long: " + m_socketPath);
    std::memcpy(address.sun_path, m_socketPath.c_str(), m_socketPath.size() + 1);

    ::unlink(m_socketPath.c_str());
    m_listenFd = ::socket(AF_UNIX, SOCK_STREAM, 0);
    if (m_listenFd < 0)
        return fail(std::strerror(errno));
    nonblocking(m_listenFd);
    if (::bind(m_listenFd, reinterpret_cast<sockaddr *>(&address), sizeof address) != 0
        || ::listen(m_listenFd, 64) != 0) {
        const std::string what = std::strerror(errno);
        ::close(m_listenFd);
        m_listenFd = -1;
        return fail(what + ": " + m_socketPath);
    }
    // Only this user's windows.
    ::chmod(m_socketPath.c_str(), 0600);
    m_listenWatch = Loop::instance().watch(m_listenFd, [this] { accept(); });
    return true;
}

void Daemon::accept() {
    for (;;) {
        const int fd = ::accept(m_listenFd, nullptr, nullptr);
        if (fd < 0) {
            if (errno == EINTR)
                continue;
            return;
        }
        nonblocking(fd);
        serve(fd);
    }
}

void Daemon::setIdleExit(int ms) {
    m_idleMs = ms;
    m_idle.setInterval(ms);
    checkIdle();
}

void Daemon::serve(int fd) {
    auto client = std::make_unique<Client>();
    Client *c = client.get();
    c->fd = fd;
    c->watch = Loop::instance().watch(fd, [this, c] { readFrom(c); }, [this, c] { writeTo(c); });
    Loop::instance().setWritable(c->watch, false);
    m_clients.push_back(std::move(client));
    checkIdle();
}

void Daemon::readFrom(Client *client) {
    char buffer[65536];
    for (;;) {
        const ssize_t n = ::read(client->fd, buffer, sizeof buffer);
        if (n > 0) {
            client->in.append(buffer, size_t(n));
            continue;
        }
        if (n < 0 && errno == EINTR)
            continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
            break;
        // The window has gone. What it sent first still counts.
        drop(client);
        break;
    }
    size_t pos = 0;
    while (client->in.size() - pos >= 4) {
        const auto *p = reinterpret_cast<const unsigned char *>(client->in.data() + pos);
        const uint32_t length = uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 8 | p[3];
        if (length > frameLimit) {
            drop(client);
            return;
        }
        if (client->in.size() - pos - 4 < length)
            break;
        bool ok = false;
        const Value message = Value::fromCbor(client->in.substr(pos + 4, length), &ok);
        pos += 4 + length;
        if (!ok || !message.isMap()) {
            // Not crewd's language: the other end isn't a window.
            drop(client);
            return;
        }
        client->lastReceivedMs = nowMs();
        client->unresponsive = false;
        handle(client, message);
    }
    client->in.erase(0, pos);
}

void Daemon::writeTo(Client *client) {
    while (!client->gone && !client->out.empty()) {
        const ssize_t n = ::send(client->fd, client->out.data(), client->out.size(), sendFlags);
        if (n > 0) {
            client->out.erase(0, size_t(n));
            continue;
        }
        if (n < 0 && errno == EINTR)
            continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
            break;
        drop(client);
        return;
    }
    if (!client->gone)
        Loop::instance().setWritable(client->watch, !client->out.empty());
}

void Daemon::send(Client *client, const Value &message) {
    if (client->gone)
        return;
    const std::string body = message.toCbor();
    const uint32_t length = uint32_t(body.size());
    const char head[4] = {char(length >> 24), char(length >> 16), char(length >> 8), char(length)};
    const bool waiting = !client->out.empty();
    client->out.append(head, 4);
    client->out += body;
    if (!waiting)
        writeTo(client);
}

void Daemon::drop(Client *client) {
    if (client->gone)
        return;
    client->gone = true;
    Loop::instance().unwatch(client->watch);
    ::close(client->fd);
    client->fd = -1;
    if (client->viewing)
        client->viewing->removeViewer();
    client->viewing = nullptr;
    for (auto &[uid, up] : client->uploads) {
        if (up.fd >= 0)
            ::close(up.fd);
        if (!up.path.empty())
            ::unlink(up.path.c_str());
    }
    client->uploads.clear();
    std::vector<int64_t> retryConfig;
    for (auto it = m_pendingConfig.begin(); it != m_pendingConfig.end();) {
        if (it->second.requester == client) {
            it = m_pendingConfig.erase(it);
        } else if (it->second.handler == client) {
            it->second.handler = nullptr;
            it->second.timeout.reset();
            retryConfig.push_back(it->first);
            ++it;
        } else {
            ++it;
        }
    }
    std::vector<int64_t> retrySends;
    for (auto it = m_pendingSends.begin(); it != m_pendingSends.end();) {
        if (it->second.requester == client) {
            it = m_pendingSends.erase(it);
        } else if (it->second.handler == client) {
            it->second.handler = nullptr;
            it->second.timeout.reset();
            retrySends.push_back(it->first);
            ++it;
        } else {
            ++it;
        }
    }
    std::vector<int64_t> retryActions;
    for (auto it = m_pendingActionRelays.begin(); it != m_pendingActionRelays.end();) {
        if (it->second.requester == client) {
            it = m_pendingActionRelays.erase(it);
        } else if (it->second.handler == client) {
            it->second.handler = nullptr;
            it->second.timeout.reset();
            retryActions.push_back(it->first);
            ++it;
        } else {
            ++it;
        }
    }
    std::vector<int64_t> retryFleet;
    for (auto it = m_pendingFleet.begin(); it != m_pendingFleet.end();) {
        if (it->second.requester == client) {
            it = m_pendingFleet.erase(it);
        } else if (it->second.handler == client) {
            it->second.handler = nullptr;
            it->second.timeout.reset();
            retryFleet.push_back(it->first);
            ++it;
        } else {
            ++it;
        }
    }
    for (int64_t id : retryConfig)
        dispatchConfigRelay(id);
    for (int64_t id : retrySends)
        dispatchSendRelay(id);
    for (int64_t id : retryActions)
        dispatchActionRelay(id);
    for (int64_t id : retryFleet)
        dispatchFleetRelay(id);
    bool fleetStateChanged = false;
    bool providerDropped = false;
    if (m_fleetProvider == client) {
        m_fleetProvider = nullptr;
        m_hasFleetCache = false;
        m_fleetCache.clear();
        fleetStateChanged = true;
        providerDropped = true;
    }
    if (client->subscribedEvents) {
        client->subscribedEvents = false;
        client->awaitingFleetSnapshot = false;
        fleetStateChanged = true;
    }
    if (!client->transcriptWatches.empty()) {
        client->transcriptWatches.clear();
        pruneTranscripts();
    }
    if (fleetStateChanged)
        syncFleetWatch(providerDropped);
    // Whoever is looping over the clients may still hold it; it goes later.
    Loop::instance().post([this, alive = std::weak_ptr<bool>(m_alive), client] {
        if (alive.expired())
            return;
        m_clients.erase(std::remove_if(m_clients.begin(), m_clients.end(),
                                       [client](const auto &c) { return c.get() == client; }),
                        m_clients.end());
        checkIdle();
    });
}

void Daemon::checkIdle() {
    if (m_idleMs <= 0)
        return;
    bool connected = false;
    for (const auto &client : m_clients)
        connected = connected || !client->gone;
    if (!connected && !anyRunning()) {
        if (!m_idle.active())
            m_idle.start();
    } else {
        m_idle.stop();
    }
}

bool Daemon::anyRunning() const {
    for (const Terminal *terminal : m_terminals)
        if (terminal->running())
            return true;
    return false;
}

Terminal *Daemon::terminal(int index) const {
    return index >= 0 && index < int(m_terminals.size()) ? m_terminals[size_t(index)] : nullptr;
}

Terminal *Daemon::byId(const std::string &id) const {
    for (Terminal *terminal : m_terminals)
        if (terminal->id() == id)
            return terminal;
    return nullptr;
}

void Daemon::handle(Client *client, const Value &message) {
    const std::string &type = message["t"].toString();
    // `crewd --hook`, from a Claude Code hook: one message, no hello, and
    // it may have hung up already.
    if (type == "hook") {
        if (Terminal *terminal = byId(message["id"].toString())) {
            terminal->hook(message["state"].toString(), message["kind"].toString(),
                           message["msg"].toString(), message["tool"].toString());
            const std::string conv = trimmed(message["conversation"].toString());
            if (!conv.empty() && (conv != terminal->id() || !terminal->conversation().empty()))
                recordConversation(terminal, conv);
        }
        return;
    }
    // `crewd --hook-agy`, reporting an agent's active conversation id.
    if (type == "conversation") {
        if (Terminal *terminal = byId(message["id"].toString()))
            recordConversation(terminal, trimmed(message["conversation"].toString()));
        return;
    }
    if (client->gone)
        return;
    // `crewd --config`: one-shot config request from an agent or CLI, no hello needed.
    if (type == "config") {
        handleConfigRequest(client, message);
        return;
    }
    if (type == "fleet_list") {
        handleFleetList(client, message);
        return;
    }
    // `crewd --send`: one agent's message for another.
    if (type == "agent_send") {
        agentSend(client, message);
        return;
    }
    // `crewd --notify` or Supervisor MCP `notify_user`: push notification to desktop/phone.
    if (type == "notify") {
        handleNotify(client, message);
        return;
    }
    // `crewd --mcp`: fleet-wide agent action (peek, answer, start, close, restart, rename, focus).
    if (type == "fleet_action") {
        handleFleetAction(client, message);
        return;
    }
    // `crewd --mcp`: read recent Supervisor stream entries and open decisions.
    if (type == "stream_tail") {
        const int limit = std::clamp(int(message.contains("limit") ? message["limit"].toInt(20) : 20), 1, 100);
        send(client, Value::map({{"t", "stream_tail_res"},
                                 {"r", message["r"]},
                                 {"ok", true},
                                 {"entries", streamTail(limit)},
                                 {"pending_decisions", pendingDecisions()}}));
        return;
    }
    // `crewd --events`: streaming fleet-wide agent state-change subscription.
    if (type == "events_sub") {
        handleEventsSub(client);
        return;
    }
    // A local diagnostic snapshot. Keep prompt text, user input and request
    // tokens out of the recording, even if callers redirect it to a file.
    if (type == "capture_prompt") {
        auto *terminal = byId(message["id"].toString());
        Value reply = Value::map({{"t", "fixture"}});
        if (terminal && terminal->running() && terminal->activity() == "blocked" && terminal->kind() != "auth")
            reply.insert("sample", terminal->promptFixture());
        send(client, reply);
        return;
    }
    if (type == "observe") {
        Value sessions = Value::array();
        for (const auto *session : m_terminals) {
            sessions.append(Value::map({{"id", session->id()}, {"agent", session->agent()},
                                        {"running", session->running()}, {"busy", session->busy()},
                                        {"pending", session->observer().pending()},
                                        {"events", session->observer().history()}}));
        }
        send(client, Value::map({{"t", "observations"}, {"sessions", sessions}}));
        return;
    }
    if (type == "hello") {
        if (message["v"].toInt() != protocolVersion) {
            send(client, Value::map({{"t", "incompatible"}, {"v", protocolVersion}}));
            return;
        }
        client->greeted = true;
        client->handlesConfig = message["config"].toBool();
        client->handlesFleet = message["fleet"].toBool();
        client->handlesMessages = message["messages"].toBool();
        client->handlesActions = message["actions"].toBool();
        client->handlesStream = message["stream"].toBool();
        send(client, Value::map({{"t", "welcome"},
                                 {"v", protocolVersion},
                                 {"version", version},
                                 {"id", m_id},
                                 {"peek", true},
                                 {"pasteImage", true},
                                 {"uploadImage", true},
                                 {"uploadMedia", true},
                                 {"ping", true},
                                 {"observer", true},
                                 {"config", true},
                                 {"events", true},
                                 {"messages", true},
                                 {"notify", true},
                                 {"actions", true},
                                 {"stream", true},
                                 {"supervisor", true},
                                 {"transcript", true},
                                 {"host", hostName()},
                                 {"home", homePath()},
                                 {"pid", int64_t(::getpid())}}));
        send(client, list());
        send(client, Value::map({{"t", "messages"}, {"list", messageList()}, {"ask", m_askBeforeMessages}}));
        if (client->handlesStream)
            send(client, Value::map({{"t", "stream"}, {"list", Value::array(m_stream)}, {"reset", true}}));
        if (m_supervisor) {
            Value st = m_supervisor->status();
            st.insert("t", "supervisor_status");
            send(client, st);
        }
        if (client->handlesFleet && hasEventSubscribers() && !m_fleetProvider)
            syncFleetWatch();
        return;
    }
    // Any crewd stops for `crewd --stop`, whatever version that is: the
    // installer replaces one with another that way.
    if (type == "shutdown") {
        stopAll();
        if (onShutdown)
            onShutdown();
        return;
    }
    if (!client->greeted)
        return;

    if (type == "ping") {
        Value pong = Value::map({{"t", "pong"}});
        if (!message["r"].isNull())
            pong.insert("r", message["r"]);
        send(client, pong);
        return;
    }

    if (type == "config_res") {
        const int64_t relayId = message["r"].toInt();
        auto it = m_pendingConfig.find(relayId);
        if (it == m_pendingConfig.end() || it->second.handler != client)
            return;
        Client *requester = it->second.requester;
        const Value reqId = it->second.requestId;
        m_pendingConfig.erase(it);
        if (requester && !requester->gone) {
            Value reply = Value::map({{"t", "config_res"}, {"r", reqId}, {"ok", message["ok"].toBool()}});
            if (message.contains("config"))
                reply.insert("config", message["config"]);
            if (message.contains("value"))
                reply.insert("value", message["value"]);
            if (message.contains("error"))
                reply.insert("error", message["error"]);
            send(requester, reply);
        }
        return;
    }
    if (type == "fleet_res") {
        handleFleetResponse(client, message);
        return;
    }
    if (type == "agent_send_res") {
        if (const auto it = m_pendingSends.find(message["r"].toInt()); it != m_pendingSends.end() &&
            it->second.handler == client)
            finishSend(message["r"].toInt(), message);
        return;
    }
    if (type == "fleet_action_res") {
        if (const auto it = m_pendingActionRelays.find(message["r"].toInt()); it != m_pendingActionRelays.end() &&
            it->second.handler == client)
            finishFleetAction(message["r"].toInt(), message);
        return;
    }
    // A window passing on a message from an agent on another computer.
    if (type == "agent_message") {
        Terminal *target = byId(message["to"].toString());
        Value result = target ? enqueueMessage(message["from"], target, message["text"].toString())
                              : Value::map({{"ok", false}, {"error", "That agent isn't here any more."}});
        result.insert("t", "reply");
        result.insert("r", message["r"]);
        send(client, result);
        return;
    }
    if (type == "stream_post") {
        postToStream(client, message["entries"]);
        return;
    }
    if (type == "stream_get") {
        send(client, Value::map({{"t", "stream"}, {"list", Value::array(m_stream)}, {"reset", true}}));
        return;
    }
    if (type == "stream_clear") {
        clearStream();
        return;
    }
    if (type == "supervisor_config") {
        if (m_supervisor) {
            SupervisorAgent::Config cfg = m_supervisor->config();
            if (message.contains("primary"))
                cfg.primary = message["primary"].toBool();
            if (message.contains("agent"))
                cfg.agent = message["agent"].toString();
            if (message.contains("model"))
                cfg.model = message["model"].toString();
            m_supervisor->configure(cfg);
            syncFleetWatch();
        }
        return;
    }
    if (type == "approve_message") {
        approveMessage(message["id"].toString(), message["ok"].toBool());
        return;
    }
    if (type == "approve_action") {
        approveAction(client, message["id"].toString(), message["ok"].toBool());
        return;
    }
    // Whether messages between agents wait for the person: a window's setting.
    if (type == "message_policy") {
        const bool ask = !message.contains("ask") || message["ask"].toBool();
        if (ask != m_askBeforeMessages) {
            m_askBeforeMessages = ask;
            broadcastMessages();
            saveLater();
        }
        return;
    }
    if (type == "fleet_snapshot") {
        handleFleetSnapshot(client, message);
        return;
    }
    if (type == "fleet_event") {
        handleFleetEvent(client, message);
        return;
    }
    if (type == "uploadImage") {
        const Value &request = message["r"];
        std::string err;
        const std::string path = savePastedImage(message["data"].toString(), message["ext"].toString(), &err);
        if (path.empty()) {
            send(client, Value::map({{"t", "reply"}, {"r", request}, {"error", err}}));
            return;
        }
        send(client, Value::map({{"t", "reply"}, {"r", request}, {"path", path}}));
        return;
    }
    if (type == "uploadStart") {
        const Value &request = message["r"];
        if (client->uploads.size() >= maxConcurrentUploadsPerClient) {
            send(client, Value::map({{"t", "reply"}, {"r", request}, {"error", "too many concurrent uploads"}}));
            return;
        }
        const std::string targetId = trimmed(message["id"].toString());
        if (!targetId.empty()) {
            Terminal *t = byId(targetId);
            if (!t || !t->running()) {
                send(client, Value::map({{"t", "reply"}, {"r", request}, {"error", "not running"}}));
                return;
            }
        }
        std::string path;
        std::string err;
        const int fd = openUploadFile(message["ext"].toString(), &path, &err);
        if (fd < 0) {
            send(client, Value::map({{"t", "reply"}, {"r", request}, {"error", err}}));
            return;
        }
        const std::string uploadId = newUuid();
        client->uploads.emplace(uploadId, ActiveUpload{fd, path, targetId, 0});
        send(client, Value::map({{"t", "reply"}, {"r", request}, {"uploadId", uploadId}}));
        return;
    }
    if (type == "uploadChunk") {
        const Value &request = message["r"];
        const std::string uploadId = message["uploadId"].toString();
        auto it = client->uploads.find(uploadId);
        if (it == client->uploads.end()) {
            send(client, Value::map({{"t", "reply"}, {"r", request}, {"error", "unknown upload"}}));
            return;
        }
        const std::string &chunk = message["data"].toString();
        if (chunk.empty() || chunk.size() > mediaChunkLimit) {
            send(client, Value::map({{"t", "reply"}, {"r", request}, {"error", "chunk size out of range"}}));
            return;
        }
        if (it->second.written + chunk.size() > mediaUploadLimit) {
            ::close(it->second.fd);
            ::unlink(it->second.path.c_str());
            client->uploads.erase(it);
            send(client, Value::map({{"t", "reply"}, {"r", request}, {"error", "media size exceeds 256 MiB limit"}}));
            return;
        }
        std::string err;
        if (!writeAllFd(it->second.fd, chunk.data(), chunk.size(), &err)) {
            ::close(it->second.fd);
            ::unlink(it->second.path.c_str());
            client->uploads.erase(it);
            send(client, Value::map({{"t", "reply"}, {"r", request}, {"error", err}}));
            return;
        }
        it->second.written += chunk.size();
        send(client, Value::map({{"t", "reply"}, {"r", request}, {"written", int64_t(it->second.written)}}));
        return;
    }
    if (type == "uploadFinish") {
        const Value &request = message["r"];
        const std::string uploadId = message["uploadId"].toString();
        auto it = client->uploads.find(uploadId);
        if (it == client->uploads.end()) {
            send(client, Value::map({{"t", "reply"}, {"r", request}, {"error", "unknown upload"}}));
            return;
        }
        ActiveUpload up = std::move(it->second);
        client->uploads.erase(it);
        if (::close(up.fd) != 0) {
            const std::string err = std::strerror(errno);
            ::unlink(up.path.c_str());
            send(client, Value::map({{"t", "reply"}, {"r", request}, {"error", err}}));
            return;
        }
        if (up.written == 0) {
            ::unlink(up.path.c_str());
            send(client, Value::map({{"t", "reply"}, {"r", request}, {"error", "empty upload"}}));
            return;
        }
        if (!up.terminalId.empty()) {
            Terminal *t = byId(up.terminalId);
            if (!t || !t->running()) {
                ::unlink(up.path.c_str());
                send(client, Value::map({{"t", "reply"}, {"r", request}, {"error", "not running"}}));
                return;
            }
            t->paste(up.path);
        }
        send(client, Value::map({{"t", "reply"}, {"r", request}, {"path", up.path}}));
        return;
    }
    if (type == "uploadCancel") {
        const std::string uploadId = message["uploadId"].toString();
        if (auto it = client->uploads.find(uploadId); it != client->uploads.end()) {
            if (it->second.fd >= 0)
                ::close(it->second.fd);
            if (!it->second.path.empty())
                ::unlink(it->second.path.c_str());
            client->uploads.erase(it);
        }
        if (message.contains("r"))
            send(client, Value::map({{"t", "reply"}, {"r", message["r"]}, {"ok", true}}));
        return;
    }

    const Value &request = message["r"];
    Terminal *terminal = byId(message["id"].toString());
    const auto number = [&](const char *key) { return int(message[key].toInt()); };

    if (type == "create") {
        Value problem;
        Terminal *made = create(message["agent"].toString(), message["dir"].toString(), message["name"].toString(),
                                message["skip"].toBool(), &problem);
        if (made)
            send(client, Value::map({{"t", "reply"}, {"r", request}, {"id", made->id()}}));
        else
            send(client, Value::map({{"t", "reply"}, {"r", request}, {"problem", problem}}));
    } else if (type == "complete") {
        send(client, Value::map({{"t", "reply"},
                                 {"r", request},
                                 {"list", Value::strings(completions(message["partial"].toString()))}}));
    } else if (type == "answer") {
        const bool ok = terminal && terminal->answer(message["request"].toString(), message["choice"].toString(),
                                                     message["text"].toString());
        send(client, Value::map({{"t", "reply"}, {"r", request}, {"ok", ok}}));
    } else if (type == "history") {
        send(client, Value::map({{"t", "reply"}, {"r", request},
                                 {"events", terminal ? terminal->observer().history() : Value::array()}}));
    } else if (type == "peek") {
        Strings out;
        if (terminal && terminal->started()) {
            const int want = std::clamp(message.contains("lines") ? number("lines") : 40, 1, 200);
            const int total = terminal->scrollbackLines() + terminal->rows();
            const int cols = terminal->cols();
            if (cols > 0 && total > 0) {
                for (int line = total - 1; line >= 0 && int(out.size()) < want; --line) {
                    std::string row = terminal->text(line, 0, line, cols - 1);
                    while (!row.empty() && (row.back() == ' ' || row.back() == '\t' || row.back() == '\r'))
                        row.pop_back();
                    if (!trimmed(row).empty())
                        out.push_back(std::move(row));
                }
                std::reverse(out.begin(), out.end());
            }
        }
        Value result = Value::map({{"t", "reply"}, {"r", request}, {"lines", Value::strings(out)}});
        if (terminal && message["history"].toBool())
            result.insert("history", terminal->observer().history());
        send(client, result);
    } else if (!terminal) {
        return;
    } else if (type == "close") {
        close(terminal);
    } else if (type == "restart") {
        restart(terminal);
    } else if (type == "rename") {
        terminal->setName(message["name"].toString());
    } else if (type == "move") {
        move(terminal, number("to"));
    } else if (type == "attach") {
        // Started the first time a window shows it, at that window's size.
        terminal->attach(number("rows"), number("cols"));
        client->watching[terminal] = Watch();
        send(client, snapshot(terminal));
    } else if (type == "detach") {
        client->watching.erase(terminal);
    } else if (type == "transcript_watch") {
        const int want = std::clamp(message.contains("limit") ? number("limit") : 250, 10, 1000);
        watchTranscript(client, terminal, want);
    } else if (type == "transcript_unwatch") {
        unwatchTranscript(client, terminal);
    } else if (type == "resize") {
        terminal->resize(number("rows"), number("cols"));
    } else if (type == "view") {
        if (client->viewing != terminal) {
            if (client->viewing)
                client->viewing->removeViewer();
            client->viewing = terminal;
            terminal->addViewer();
        }
    } else if (type == "unview") {
        if (client->viewing == terminal) {
            terminal->removeViewer();
            client->viewing = nullptr;
        }
    } else if (type == "input") {
        input(terminal, message);
    } else if (type == "pasteImage") {
        if (!terminal->running()) {
            send(client, Value::map({{"t", "reply"}, {"r", request}, {"error", "not running"}}));
            return;
        }
        std::string err;
        const std::string path = savePastedImage(message["data"].toString(), message["ext"].toString(), &err);
        if (path.empty()) {
            send(client, Value::map({{"t", "reply"}, {"r", request}, {"error", err}}));
            return;
        }
        terminal->paste(path);
        send(client, Value::map({{"t", "reply"}, {"r", request}, {"path", path}}));
    }
}

void Daemon::input(Terminal *terminal, const Value &message) {
    if (!terminal->running())
        return;
    const auto mod = [](const Value &value) { return VTermModifier(value.toInt()); };
    if (message.contains("k")) {
        const Value &k = message["k"];
        terminal->key(VTermKey(k.at(0).toInt()), mod(k.at(1)));
    } else if (message.contains("c")) {
        const Value &c = message["c"];
        terminal->character(uint32_t(c.at(0).toInt()), mod(c.at(1)));
    } else if (message.contains("raw")) {
        terminal->writeRaw(message["raw"].toString());
    } else if (message.contains("paste")) {
        terminal->paste(message["paste"].toString());
    } else if (message.contains("mm")) {
        const Value &m = message["mm"];
        terminal->mouseMove(int(m.at(0).toInt()), int(m.at(1).toInt()), mod(m.at(2)));
    } else if (message.contains("mb")) {
        const Value &m = message["mb"];
        terminal->mouseButton(int(m.at(0).toInt()), m.at(1).toBool(), mod(m.at(2)));
    }
}

Value Daemon::meta(const Terminal *terminal) const {
    return Value::map({{"id", terminal->id()},
                       {"agent", terminal->agent()},
                       {"dir", terminal->directory()},
                       {"name", terminal->name()},
                       {"title", terminal->title()},
                       {"skip", terminal->skipPermissions()},
                       {"started", terminal->started()},
                       {"running", terminal->running()},
                       {"exit", terminal->exitCode()},
                       {"problem", int(terminal->problem())},
                       {"detail", terminal->problemDetail()},
                       {"busy", terminal->busy()},
                       {"attention", terminal->attention()},
                       {"activity", terminal->activity()},
                       {"observation", terminal->observer().snapshot()},
                       {"kind", terminal->kind()},
                       {"msg", terminal->message()},
                       {"status", terminal->statusText()},
                       {"bgTasks", terminal->bgTasks()},
                       {"awaitingReply", terminal->awaitingReply()},
                       {"lastActivityAt", terminal->lastActivityAt()},
                       {"failed", terminal->failed()}});
}

Value Daemon::list() const {
    Value::List sessions;
    for (const Terminal *terminal : m_terminals)
        sessions.push_back(meta(terminal));
    return Value::map({{"t", "sessions"}, {"list", Value(std::move(sessions))}, {"recent", Value::strings(m_recent)}});
}

void Daemon::broadcast(const Value &message) {
    for (const auto &client : m_clients)
        if (client->greeted)
            send(client.get(), message);
}

void Daemon::broadcastList() {
    broadcast(list());
    if (!m_fleetProvider && hasEventSubscribers())
        syncLocalEvents(false);
}

void Daemon::broadcastMeta(const Terminal *terminal) {
    Value message = meta(terminal);
    message.insert("t", "meta");
    broadcast(message);
    if (!m_fleetProvider && hasEventSubscribers())
        syncLocalEvents(false);
}

Value Daemon::snapshot(const Terminal *terminal) const {
    Value::List scrollback, rows;
    scrollback.reserve(size_t(terminal->scrollbackLines()));
    for (int line = 0; line < terminal->scrollbackLines(); ++line)
        scrollback.push_back(encodedRow(terminal->scrollbackLine(line)));
    for (int row = 0; row < terminal->rows(); ++row)
        rows.push_back(encodedRow(terminal->screenRow(row)));
    return Value::map({{"t", "snapshot"},
                       {"id", terminal->id()},
                       {"size", Value::array({terminal->rows(), terminal->cols()})},
                       {"sb", Value(std::move(scrollback))},
                       {"rows", Value(std::move(rows))},
                       {"cur", cursorOf(terminal)},
                       {"alt", terminal->altScreen()},
                       {"mouse", terminal->mouseMode()}});
}

void Daemon::touch(Terminal *terminal, const std::function<void(Watch &)> &change) {
    bool any = false;
    for (const auto &client : m_clients) {
        auto it = client->watching.find(terminal);
        if (it == client->watching.end())
            continue;
        change(it->second);
        any = true;
    }
    if (!any || m_frame.active())
        return;
    // A key's echo after a quiet spell goes out straight away; while output
    // keeps coming, updates go at most once a frame.
    const auto since = std::chrono::duration_cast<std::chrono::milliseconds>(Loop::Clock::now() - m_flushed).count();
    m_frame.start(since >= frameMs ? 0 : int(frameMs - since));
}

// Scrollback goes as a list of what happened to it, in order: a line pushed,
// -1 for the newest taken back, 0 for all of it cleared.
void Daemon::line(Terminal *terminal, const Value &what) {
    touch(terminal, [&](Watch &watch) {
        if (watch.resync)
            return;
        if (watch.lines.size() >= linesLimit) {
            watch.lines.clear();
            watch.resync = true;
            return;
        }
        watch.lines.push_back(what);
    });
}

void Daemon::flush() {
    m_flushed = Loop::Clock::now();
    bool behind = false;
    for (const auto &c : m_clients) {
        Client *client = c.get();
        for (auto &[terminal, watch] : client->watching) {
            if (client->gone)
                break;
            if (watch.empty())
                continue;
            if (client->out.size() > backlogLimit) {
                behind = true;
                break;
            }
            // Too much scrollback went by while the window was behind: it
            // gets the whole screen again instead.
            if (watch.resync) {
                send(client, snapshot(terminal));
                watch = Watch();
                continue;
            }
            Value update = Value::map({{"t", "update"},
                                       {"id", terminal->id()},
                                       {"cur", cursorOf(terminal)},
                                       {"alt", terminal->altScreen()},
                                       {"mouse", terminal->mouseMode()},
                                       {"sb", terminal->scrollbackLines()}});
            if (watch.size) {
                update.insert("size", Value::array({terminal->rows(), terminal->cols()}));
                for (int row = 0; row < terminal->rows(); ++row)
                    watch.rows.insert(row);
            }
            if (!watch.lines.empty())
                update.insert("lines", Value(std::move(watch.lines)));
            if (!watch.rows.empty()) {
                Value::List rows;
                for (const int row : watch.rows) {
                    if (row < 0 || row >= terminal->rows())
                        continue;
                    rows.push_back(Value::array({row, encodedRow(terminal->screenRow(row))}));
                }
                update.insert("rows", Value(std::move(rows)));
            }
            send(client, update);
            watch = Watch();
        }
    }
    if (behind)
        m_frame.start(50);
}

Terminal *Daemon::create(const std::string &agent, const std::string &directory, const std::string &name,
                         bool skipPermissions, Value *problem) {
    const auto fail = [problem](const std::string &code, const std::string &arg = {}) -> Terminal * {
        if (problem)
            *problem = Value::map({{"code", code}, {"arg", arg}});
        return nullptr;
    };
    if (!knownAgent(agent))
        return fail("agent");
    const std::string path = expandPath(trimmed(directory).empty() ? "~" : directory);
    if (!exists(path))
        return fail("missing", displayPath(path));
    if (!isDirectory(path))
        return fail("file", displayPath(path));

    Terminal *terminal = add(newUuid(), agent, cleanPath(path), name, skipPermissions);
    remember(terminal->directory());
    broadcastList();
    saveLater();
    return terminal;
}

Daemon::Client *Daemon::pickRelayClient(bool Client::*capability, const std::set<Client *> *exclude,
                                        Client *preferred) const {
    constexpr size_t kBacklogThreshold = 65536;
    const auto eligible = [&](Client *c) -> bool {
        if (!c || c->gone || !c->greeted || !(c->*capability) || c->unresponsive)
            return false;
        if (exclude && exclude->count(c))
            return false;
        return true;
    };
    if (eligible(preferred) && preferred->out.size() <= kBacklogThreshold)
        return preferred;

    Client *bestHealthy = nullptr;
    Client *bestBackedUp = nullptr;
    for (const auto &candidate : m_clients) {
        Client *c = candidate.get();
        if (!eligible(c))
            continue;
        if (c->out.size() <= kBacklogThreshold) {
            if (!bestHealthy || c->lastReceivedMs >= bestHealthy->lastReceivedMs)
                bestHealthy = c;
        } else {
            if (!bestBackedUp || c->lastReceivedMs >= bestBackedUp->lastReceivedMs)
                bestBackedUp = c;
        }
    }
    return bestHealthy ? bestHealthy : bestBackedUp;
}

void Daemon::markClientUnresponsive(Client *client) {
    if (!client || client->gone)
        return;
    client->unresponsive = true;
    if (m_fleetProvider == client) {
        m_fleetProvider = nullptr;
        m_hasFleetCache = false;
        m_fleetCache.clear();
        syncFleetWatch(true);
    }
}

bool Daemon::isLocalComputerSpec(const std::string &computer) const {
    const std::string spec = lowercase(trimmed(computer));
    return spec.empty() || spec == lowercase(hostName()) || spec == lowercase(m_id) || spec == "local";
}

void Daemon::handleConfigRequest(Client *client, const Value &message) {
    if (!pickRelayClient(&Client::handlesConfig)) {
        send(client, handleLocalConfig(message));
        return;
    }
    const int64_t relayId = ++m_nextRelay;
    PendingRelay pending;
    pending.requester = client;
    pending.requestId = message["r"];
    pending.payload = message;
    m_pendingConfig.emplace(relayId, std::move(pending));
    dispatchConfigRelay(relayId);
}

void Daemon::dispatchConfigRelay(int64_t relayId) {
    auto it = m_pendingConfig.find(relayId);
    if (it == m_pendingConfig.end())
        return;
    Client *handler = pickRelayClient(&Client::handlesConfig, &it->second.tried);
    if (!handler) {
        Client *requester = it->second.requester;
        const Value reqId = it->second.requestId;
        const bool triedAny = !it->second.tried.empty();
        const Value original = it->second.payload;
        m_pendingConfig.erase(it);
        if (requester && !requester->gone) {
            if (triedAny)
                send(requester, Value::map({{"t", "config_res"}, {"r", reqId}, {"ok", false},
                                            {"error", "timed out waiting for Crew client"}}));
            else
                send(requester, handleLocalConfig(original));
        }
        return;
    }
    it->second.tried.insert(handler);
    it->second.handler = handler;
    const bool hasMore = pickRelayClient(&Client::handlesConfig, &it->second.tried) != nullptr;
    auto timer = std::make_unique<Timer>();
    timer->setSingleShot(true);
    timer->setInterval(hasMore ? 2500 : 5000);
    timer->setCallback([this, alive = std::weak_ptr<bool>(m_alive), relayId, handler] {
        if (alive.expired())
            return;
        auto cur = m_pendingConfig.find(relayId);
        if (cur == m_pendingConfig.end() || cur->second.handler != handler)
            return;
        cur->second.handler = nullptr;
        cur->second.timeout.reset();
        markClientUnresponsive(handler);
        dispatchConfigRelay(relayId);
    });
    timer->start();
    it->second.timeout = std::move(timer);

    const Value &message = it->second.payload;
    Value forwarded = Value::map({{"t", "config_req"}, {"r", relayId}, {"action", message["action"]}});
    if (message.contains("target"))
        forwarded.insert("target", message["target"]);
    if (message.contains("key"))
        forwarded.insert("key", message["key"]);
    if (message.contains("value"))
        forwarded.insert("value", message["value"]);
    send(handler, forwarded);
}

Value Daemon::handleLocalConfig(const Value &message) {
    const Value &reqId = message["r"];
    const std::string action = message["action"].toString();
    const std::string target = message["target"].toString();
    const std::string key = message["key"].toString();

    if (action == "get") {
        if (target.empty() || target == "all") {
            return Value::map({
                {"t", "config_res"},
                {"r", reqId},
                {"ok", true},
                {"config", Value::map({
                    {"desktop", config::readFile(m_stateDirectory, "desktop")},
                    {"ios", config::readFile(m_stateDirectory, "ios")},
                })},
            });
        }
        if (!config::validTarget(target))
            return Value::map({{"t", "config_res"}, {"r", reqId}, {"ok", false},
                               {"error", "target must be 'desktop', 'ios', or 'all'"}});
        const Value doc = config::readFile(m_stateDirectory, target);
        if (!key.empty()) {
            Value found;
            if (!config::getKey(doc, key, &found))
                return Value::map({{"t", "config_res"}, {"r", reqId}, {"ok", false},
                                   {"error", "no key '" + key + "' in " + target + " config"}});
            return Value::map({{"t", "config_res"}, {"r", reqId}, {"ok", true}, {"value", found}});
        }
        return Value::map({{"t", "config_res"}, {"r", reqId}, {"ok", true}, {"config", doc}});
    }

    if (action == "set") {
        if (!config::validTarget(target))
            return Value::map({{"t", "config_res"}, {"r", reqId}, {"ok", false},
                               {"error", "target must be 'desktop' or 'ios'"}});
        if (key.empty())
            return Value::map({{"t", "config_res"}, {"r", reqId}, {"ok", false},
                               {"error", "key is required"}});
        Value doc = config::readFile(m_stateDirectory, target);
        std::string error;
        if (!config::setKey(target, doc, key, message["value"], &error))
            return Value::map({{"t", "config_res"}, {"r", reqId}, {"ok", false}, {"error", error}});
        if (!config::writeFile(m_stateDirectory, target, doc, &error))
            return Value::map({{"t", "config_res"}, {"r", reqId}, {"ok", false}, {"error", error}});
        return Value::map({{"t", "config_res"}, {"r", reqId}, {"ok", true}, {"config", doc}});
    }

    return Value::map({{"t", "config_res"}, {"r", reqId}, {"ok", false},
                       {"error", "unknown config action '" + action + "'"}});
}

bool Daemon::hasEventSubscribers() const {
    if (m_supervisor && m_supervisor->config().primary)
        return true;
    for (const auto &c : m_clients)
        if (!c->gone && c->subscribedEvents)
            return true;
    return false;
}

std::string Daemon::resolveAgentDisplayName(const std::string &spec) const {
    const std::string want = trimmed(spec);
    if (want.empty())
        return {};
    for (const Value &a : m_fleetCache) {
        if (a["id"].toString() == want && !a["name"].toString().empty())
            return a["name"].toString();
    }
    for (const Terminal *t : m_terminals) {
        if (t->id() == want && !t->name().empty())
            return t->name();
    }
    return want;
}

std::string Daemon::buildSupervisorContext() const {
    const Value::List agents = m_hasFleetCache ? m_fleetCache : localFleetAgents().list();
    std::string out = "[crew context]\nAgents right now: ";
    if (agents.empty()) {
        out += "none.";
    } else {
        for (size_t i = 0; i < agents.size(); ++i) {
            if (i)
                out += "; ";
            const Value &a = agents[i];
            out += a["name"].toString() + " (" + a["agent"].toString() + ", " + a["folder"].toString()
                + ", on " + a["computer"].toString() + "): " + a["state"].toString();
            if (a["focused"].toBool())
                out += " [focused]";
            if (a["bg_tasks"].toInt() > 0)
                out += " [" + std::to_string(a["bg_tasks"].toInt()) + " bg]";
            if (a["awaiting_reply"].toBool())
                out += " [asked a question]";
            if (!a["question"].toString().empty())
                out += " — " + a["question"].toString();
            else if (!a["status"].toString().empty())
                out += " — " + a["status"].toString();
            else if (!a["title"].toString().empty())
                out += " — " + a["title"].toString();
        }
        out += ".";
    }

    const Value decisions = pendingDecisions();
    if (!decisions.list().empty()) {
        out += "\nOpen decisions waiting for human click:";
        for (const Value &d : decisions.list()) {
            const Value &item = d["item"];
            const std::string summary = !item["summary"].toString().empty()
                ? item["summary"].toString()
                : (!item["text"].toString().empty() ? item["text"].toString() : item["question"].toString());
            out += "\n- [" + item["kind"].toString() + "] " + item["agent"].toString()
                + (summary.empty() ? std::string() : ": " + summary);
        }
    }

    // Recent non-chat events since the previous user turn (up to 5).
    std::vector<std::string> recentEvents;
    int seenUserTurns = 0;
    for (auto it = m_stream.rbegin(); it != m_stream.rend() && recentEvents.size() < 5; ++it) {
        const std::string kind = (*it)["kind"].toString();
        if (kind == "you") {
            if (++seenUserTurns >= 2)
                break;
            continue;
        }
        if (kind == "event") {
            const std::string evName = !(*it)["event"].toString().empty()
                ? (*it)["event"].toString() : (*it)["phase"].toString();
            const std::string detail = !(*it)["detail"].toString().empty()
                ? (*it)["detail"].toString() : (*it)["text"].toString();
            const std::string label = (*it)["agent"].toString()
                + ((*it)["computer"].toString().empty() ? std::string() : " (" + (*it)["computer"].toString() + ")")
                + (evName.empty() ? std::string() : ": " + evName)
                + (detail.empty() ? std::string() : " — " + detail);
            recentEvents.push_back(label);
        }
    }
    if (!recentEvents.empty()) {
        std::reverse(recentEvents.begin(), recentEvents.end());
        out += "\nRecent events:";
        for (const std::string &ev : recentEvents)
            out += "\n- " + ev;
    }
    return out;
}

Value Daemon::localAgentInfo(const Terminal *terminal) const {
    const bool started = terminal->started();
    const bool running = terminal->running();
    const bool busy = terminal->busy();
    const bool attention = terminal->attention();
    const bool failed = terminal->failed();
    const std::string &activity = terminal->activity();
    const std::string &kind = terminal->kind();
    const Value obs = terminal->observer().snapshot();

    const std::string phase = !started                                                   ? "notStarted"
        : (terminal->problem() != Terminal::NoProblem || failed
           || (!running && terminal->exitCode() != 0))                                   ? "failed"
        : !running                                                                       ? "stopped"
        : activity == "blocked"                                                          ? "blocked"
        : (activity == "working" || (activity.empty() && busy))                          ? "working"
        : attention                                                                      ? "unread"
                                                                                         : "idle";

    const std::string state = !started                                                   ? "not started"
        : !running                                                                       ? "exited"
        : (phase == "blocked" || activity == "blocked")                                  ? "needs you"
        : (phase == "working" || activity == "working")                                  ? "working"
        : (phase == "unread" || activity == "done")                                      ? "done"
                                                                                         : "idle";

    std::string question = oneLineQuestion(terminal->message());
    if (question.empty() && obs["request"].isMap())
        question = oneLineQuestion(obs["request"]["question"].toString());
    if (question.empty() && state == "needs you")
        question = kind == "permission" ? "permission to go on"
            : kind == "auth"            ? "signing in"
                                        : "an answer";

    Value info = Value::map({{"id", terminal->id()},
                             {"host", "local"},
                             {"computer", hostName()},
                             {"name", terminal->name()},
                             {"agent", terminal->agent()},
                             {"folder", displayPath(terminal->directory())},
                             {"state", state},
                             {"phase", phase},
                             {"activity", activity},
                             {"running", running},
                             {"busy", busy},
                             {"attention", attention},
                             {"failed", failed},
                             {"reachable", true},
                             {"focused", false}});
    if (!kind.empty())
        info.insert("kind", kind);
    if (!question.empty())
        info.insert("question", question);
    if (!terminal->statusText().empty())
        info.insert("status", terminal->statusText());
    if (terminal->bgTasks() > 0)
        info.insert("bg_tasks", terminal->bgTasks());
    if (terminal->awaitingReply())
        info.insert("awaiting_reply", true);
    if (terminal->lastActivityAt() > 0)
        info.insert("last_activity_at", terminal->lastActivityAt());
    if (!terminal->title().empty())
        info.insert("title", terminal->title());
    if (obs["request"].isMap())
        info.insert("request", obs["request"]);
    if (terminal->started()) {
        const int total = terminal->scrollbackLines() + terminal->rows();
        const int cols = terminal->cols();
        if (cols > 0 && total > 0) {
            Strings lines;
            for (int line = total - 1; line >= 0 && int(lines.size()) < 10; --line) {
                std::string row = terminal->text(line, 0, line, cols - 1);
                while (!row.empty() && (row.back() == ' ' || row.back() == '\t' || row.back() == '\r'))
                    row.pop_back();
                if (!trimmed(row).empty())
                    lines.push_back(std::move(row));
            }
            if (!lines.empty()) {
                std::reverse(lines.begin(), lines.end());
                std::string joined;
                for (size_t i = 0; i < lines.size(); ++i) {
                    if (i)
                        joined += '\n';
                    joined += lines[i];
                }
                info.insert("screen_tail", joined);
            }
        }
    }
    return info;
}

Value Daemon::localFleetAgents() const {
    Value::List list;
    list.reserve(m_terminals.size());
    for (const Terminal *terminal : m_terminals)
        list.push_back(localAgentInfo(terminal));
    return Value(std::move(list));
}

Value Daemon::localComputers() const {
    Strings recents;
    for (const std::string &dir : m_recent)
        recents.push_back(displayPath(dir));
    return Value::array({Value::map({{"id", m_id},
                                     {"key", "local"},
                                     {"name", hostName()},
                                     {"local", true},
                                     {"connected", true},
                                     {"recent", Value::strings(recents)}})});
}

void Daemon::handleFleetList(Client *client, const Value &message) {
    if (!pickRelayClient(&Client::handlesFleet)) {
        send(client, Value::map({{"t", "fleet_res"},
                                 {"r", message["r"]},
                                 {"ok", true},
                                 {"scope", "local"},
                                 {"agents", localFleetAgents()},
                                 {"computers", localComputers()},
                                 {"pending_decisions", pendingDecisions()}}));
        return;
    }
    const int64_t relayId = ++m_nextRelay;
    PendingRelay pending;
    pending.requester = client;
    pending.requestId = message["r"];
    m_pendingFleet.emplace(relayId, std::move(pending));
    dispatchFleetRelay(relayId);
}

void Daemon::dispatchFleetRelay(int64_t relayId) {
    auto it = m_pendingFleet.find(relayId);
    if (it == m_pendingFleet.end())
        return;
    Client *handler = pickRelayClient(&Client::handlesFleet, &it->second.tried);
    if (!handler) {
        Client *requester = it->second.requester;
        const Value reqId = it->second.requestId;
        m_pendingFleet.erase(it);
        if (requester && !requester->gone)
            send(requester, Value::map({{"t", "fleet_res"},
                                        {"r", reqId},
                                        {"ok", true},
                                        {"scope", "local"},
                                        {"agents", localFleetAgents()},
                                        {"computers", localComputers()},
                                        {"pending_decisions", pendingDecisions()}}));
        return;
    }
    it->second.tried.insert(handler);
    it->second.handler = handler;
    const bool hasMore = pickRelayClient(&Client::handlesFleet, &it->second.tried) != nullptr;
    auto timer = std::make_unique<Timer>();
    timer->setSingleShot(true);
    timer->setInterval(hasMore ? 2500 : 5000);
    timer->setCallback([this, alive = std::weak_ptr<bool>(m_alive), relayId, handler] {
        if (alive.expired())
            return;
        auto cur = m_pendingFleet.find(relayId);
        if (cur == m_pendingFleet.end() || cur->second.handler != handler)
            return;
        cur->second.handler = nullptr;
        cur->second.timeout.reset();
        markClientUnresponsive(handler);
        dispatchFleetRelay(relayId);
    });
    timer->start();
    it->second.timeout = std::move(timer);
    send(handler, Value::map({{"t", "fleet_req"}, {"r", relayId}}));
}

void Daemon::handleFleetResponse(Client *client, const Value &message) {
    const int64_t relayId = message["r"].toInt();
    auto it = m_pendingFleet.find(relayId);
    if (it == m_pendingFleet.end() || it->second.handler != client)
        return;
    Client *requester = it->second.requester;
    const Value reqId = it->second.requestId;
    m_pendingFleet.erase(it);
    if (requester && !requester->gone) {
        const std::string scope = message["scope"].toString().empty() ? "fleet" : message["scope"].toString();
        Value res = Value::map({{"t", "fleet_res"},
                                {"r", reqId},
                                {"ok", true},
                                {"scope", scope},
                                {"agents", message["agents"].isArray() ? message["agents"] : Value::array()},
                                {"pending_decisions", pendingDecisions()}});
        if (message["computers"].isArray())
            res.insert("computers", message["computers"]);
        else
            res.insert("computers", localComputers());
        send(requester, res);
    }
}

void Daemon::handleEventsSub(Client *client) {
    client->subscribedEvents = true;
    client->awaitingFleetSnapshot = false;
    syncFleetWatch();
    if (m_fleetProvider) {
        if (m_hasFleetCache) {
            send(client, Value::map({{"t", "event"},
                                     {"ts", nowMs()},
                                     {"event", "snapshot"},
                                     {"scope", "fleet"},
                                     {"agents", Value(m_fleetCache)}}));
        } else {
            client->awaitingFleetSnapshot = true;
        }
    } else {
        // Local-only mode: initialize tracking table if first local subscriber and send snapshot.
        if (!m_localTrackingActive) {
            m_localTracked.clear();
            for (const Terminal *terminal : m_terminals)
                m_localTracked[terminal->id()] = localAgentInfo(terminal);
            m_localTrackingActive = true;
        }
        send(client, Value::map({{"t", "event"},
                                 {"ts", nowMs()},
                                 {"event", "snapshot"},
                                 {"scope", "local"},
                                 {"agents", localFleetAgents()}}));
    }
}

void Daemon::syncFleetWatch(bool forceLocalSnapshot) {
    if (!hasEventSubscribers()) {
        if (m_fleetProvider && !m_fleetProvider->gone)
            send(m_fleetProvider, Value::map({{"t", "fleet_watch"}, {"active", false}}));
        m_fleetProvider = nullptr;
        m_hasFleetCache = false;
        m_fleetCache.clear();
        m_localTrackingActive = false;
        m_localTracked.clear();
        return;
    }
    if (m_fleetProvider && !m_fleetProvider->gone && !m_fleetProvider->unresponsive)
        return;

    Client *candidate = pickRelayClient(&Client::handlesFleet);
    if (candidate) {
        m_fleetProvider = candidate;
        m_hasFleetCache = false;
        m_fleetCache.clear();
        m_localTrackingActive = false;
        m_localTracked.clear();
        for (const auto &c : m_clients)
            if (!c->gone && c->subscribedEvents)
                c->awaitingFleetSnapshot = true;
        send(m_fleetProvider, Value::map({{"t", "fleet_watch"}, {"active", true}}));
    } else {
        m_fleetProvider = nullptr;
        m_hasFleetCache = false;
        m_fleetCache.clear();
        if (forceLocalSnapshot)
            syncLocalEvents(true);
    }
}

void Daemon::handleFleetSnapshot(Client *client, const Value &message) {
    if (client != m_fleetProvider)
        return;
    m_fleetCache = message["agents"].list();
    m_hasFleetCache = true;
    const Value snap = Value::map({{"t", "event"},
                                   {"ts", nowMs()},
                                   {"event", "snapshot"},
                                   {"scope", "fleet"},
                                   {"agents", Value(m_fleetCache)}});
    for (const auto &c : m_clients) {
        if (!c->gone && c->subscribedEvents && c->awaitingFleetSnapshot) {
            c->awaitingFleetSnapshot = false;
            send(c.get(), snap);
        }
    }
}

void Daemon::handleFleetEvent(Client *client, const Value &message) {
    if (client != m_fleetProvider)
        return;
    const std::string eventType = message["event"].toString();
    const Value &agent = message["agent"];
    if (eventType.empty() || !agent.isMap())
        return;

    const std::string host = agent["host"].toString();
    const std::string id = agent["id"].toString();
    auto matchKey = [&](const Value &entry) {
        return entry["host"].toString() == host && entry["id"].toString() == id;
    };
    if (eventType == "removed") {
        m_fleetCache.erase(std::remove_if(m_fleetCache.begin(), m_fleetCache.end(), matchKey), m_fleetCache.end());
    } else {
        auto it = std::find_if(m_fleetCache.begin(), m_fleetCache.end(), matchKey);
        if (it != m_fleetCache.end())
            *it = agent;
        else
            m_fleetCache.push_back(agent);
    }

    const Value frame = buildEventFrame(eventType, "fleet", agent, message["prev_state"].toString(),
                                        message["prev_phase"].toString());
    for (const auto &c : m_clients) {
        if (!c->gone && c->subscribedEvents && !c->awaitingFleetSnapshot)
            send(c.get(), frame);
    }
}

void Daemon::syncLocalEvents(bool sendSnapshots) {
    if (sendSnapshots) {
        m_localTracked.clear();
        for (const Terminal *terminal : m_terminals)
            m_localTracked[terminal->id()] = localAgentInfo(terminal);
        m_localTrackingActive = true;
        const Value snap = Value::map({{"t", "event"},
                                       {"ts", nowMs()},
                                       {"event", "snapshot"},
                                       {"scope", "local"},
                                       {"agents", localFleetAgents()}});
        for (const auto &c : m_clients) {
            if (!c->gone && c->subscribedEvents) {
                c->awaitingFleetSnapshot = false;
                send(c.get(), snap);
            }
        }
        return;
    }
    if (!m_localTrackingActive)
        return;

    std::map<std::string, Value> next;
    std::vector<Value> frames;
    for (const Terminal *terminal : m_terminals) {
        Value info = localAgentInfo(terminal);
        const std::string id = terminal->id();
        auto prevIt = m_localTracked.find(id);
        if (prevIt == m_localTracked.end()) {
            frames.push_back(buildEventFrame("added", "local", info));
        } else if (agentChangedMeaningfully(prevIt->second, info)) {
            frames.push_back(buildEventFrame("state", "local", info, prevIt->second["state"].toString(),
                                             prevIt->second["phase"].toString()));
        }
        next.emplace(id, std::move(info));
    }
    for (const auto &[id, prev] : m_localTracked) {
        if (next.find(id) == next.end())
            frames.push_back(buildEventFrame("removed", "local", prev));
    }
    m_localTracked = std::move(next);

    for (const Value &frame : frames) {
        for (const auto &c : m_clients)
            if (!c->gone && c->subscribedEvents)
                send(c.get(), frame);
    }
}

Terminal *Daemon::add(const std::string &id, const std::string &agent, const std::string &directory,
                      const std::string &name, bool skipPermissions) {
    auto *terminal = new Terminal(id, agent, directory);
    terminal->setSkipPermissions(skipPermissions);
    if (!trimmed(name).empty())
        terminal->setName(name);
    terminal->setCommand(commandFor(terminal));
    // What `crewd --hook` and `crewd --config` need to reach this crewd and its config.
    Strings environment = {"CREW_SESSION=" + id, "CREW_SOCKET=" + m_socketPath,
                           "CREW_CONFIG_DIR=" + m_stateDirectory};
    if (!m_hookProgram.empty()) {
        environment.push_back("CREW_HOOK=" + m_hookProgram);
        environment.push_back("CREW_CONFIG=" + m_hookProgram + " --config");
    }
    terminal->setEnvironment(environment);

    Terminal::Events &on = terminal->on;
    on.state = [this, terminal] { stateChanged(terminal); };
    on.name = [this, terminal] {
        broadcastMeta(terminal);
        saveLater();
    };
    on.title = on.busy = on.attention = [this, terminal] { broadcastMeta(terminal); };
    on.activity = [this, terminal] {
        broadcastMeta(terminal);
        if (!m_saveLater.active())
            saveLater();
    };
    on.rows = [this, terminal](int from, int to) {
        touch(terminal, [from, to](Watch &watch) {
            for (int row = from; row < to; ++row)
                watch.rows.insert(row);
        });
    };
    on.cursor = [this, terminal] { touch(terminal, [](Watch &watch) { watch.cursor = true; }); };
    on.resized = [this, terminal] { touch(terminal, [](Watch &watch) { watch.size = true; }); };
    on.pushed = [this, terminal](const Cells &cells) { line(terminal, encodedRow(cells)); };
    on.popped = [this, terminal] { line(terminal, -1); };
    on.cleared = [this, terminal] { line(terminal, 0); };
    on.bell = [this, terminal] { broadcast(Value::map({{"t", "bell"}, {"id", terminal->id()}})); };

    m_terminals.push_back(terminal);
    return terminal;
}

void Daemon::stateChanged(Terminal *terminal) {
    if (!m_saveLater.active())
        saveLater();
    if (terminal->agent() == "codex" && terminal->conversation().empty()) {
        if (terminal->running()) {
            m_codexStarted[terminal] = nowMs();
            if (!m_codexWatch.active())
                m_codexWatch.start();
        } else if (m_codexStarted.count(terminal)) {
            // Its last words may have been the first that were saved.
            findCodexConversations();
            m_codexStarted.erase(terminal);
        }
    }
    if (terminal->agent() == "agy" && terminal->conversation().empty()) {
        if (terminal->running()) {
            m_agyStarted[terminal] = nowMs();
            m_agyHistoryMtime = -1;
            m_agyHistorySize = -1;
            if (!m_agyWatch.active())
                m_agyWatch.start();
        } else if (m_agyStarted.count(terminal)) {
            findAgyConversations();
            m_agyStarted.erase(terminal);
        }
    }
    if (!terminal->running() && m_restartPending.erase(terminal)) {
        terminal->setCommand(commandFor(terminal));
        terminal->start();
    }
    broadcastMeta(terminal);
    checkIdle();
}

Strings Daemon::commandFor(const Terminal *terminal) const {
    if (auto it = m_programs.find(terminal->agent()); it != m_programs.end())
        return it->second;

    // Claude Code and Antigravity spell it the same way; Codex its own way.
    const std::string flags = !terminal->skipPermissions() ? ""
        : terminal->agent() == "codex"                     ? " --dangerously-bypass-approvals-and-sandbox"
                                                           : " --dangerously-skip-permissions";
    std::string script;
    if (terminal->agent() == "claude") {
        // Its hooks tell crewd what it's doing, as a fallback for when it
        // doesn't report that itself; they add to the user's own hooks.
        const std::string settings = m_hookProgram.empty() ? "" : " --settings " + shellQuote(claudeHookSettings());
        // Every Claude Code agent has its own conversation id, so each one
        // picks up its own conversation when crewd starts it again, even when
        // several share a folder. The conversation only exists once something
        // has been said; until then the id starts a new one.
        const std::string cid = terminal->conversation().empty() ? terminal->id() : terminal->conversation();
        script = "id=" + shellQuote(cid) + "\n"
               + "home=${CLAUDE_CONFIG_DIR:-}\n"
                 "if [ -z \"$home\" ] && command -v omarchy-agent-account-home >/dev/null 2>&1; then\n"
                 "  home=$(omarchy-agent-account-home claude 2>/dev/null)\n"
                 "fi\n"
                 "home=${home:-$HOME/.claude}\n"
                 "if ls \"$home\"/projects/*/\"$id\".jsonl >/dev/null 2>&1; then\n"
                 "  exec claude --resume \"$id\""
               + flags + settings + "\nfi\nexec claude --session-id \"$id\"" + flags + settings + "\n";
    } else if (terminal->agent() == "codex" && !terminal->conversation().empty()
               && codexConversationExists(terminal->conversation())) {
        script = "exec codex resume " + shellQuote(terminal->conversation()) + flags + "\n";
    } else if (terminal->agent() == "agy" && !terminal->conversation().empty()
               && agyConversationExists(terminal->conversation())) {
        script = "exec agy --conversation " + shellQuote(terminal->conversation()) + flags + "\n";
    } else {
        script = "exec " + terminal->agent() + flags + "\n";
    }
    // The user's login shell, which macOS and servers may only say in the
    // password database.
    std::string shell = env("SHELL");
    if (shell.empty())
        if (const passwd *user = ::getpwuid(::getuid()); user && user->pw_shell && *user->pw_shell)
            shell = user->pw_shell;
    if (shell.empty())
        shell = "/bin/sh";
    // A login, interactive shell reads the same profile and rc files a
    // terminal does, which is where tools like mise put the agents on PATH.
    // The script is POSIX sh, so it runs in sh when the login shell is fish.
    if (endsWith(shell, "/fish"))
        return {shell, "-l", "-i", "-c", "exec sh -c " + shellQuote(script)};
    return {shell, "-l", "-i", "-c", script};
}

// Claude Code settings with a hook for each change in what it's doing, each
// running `"$CREW_HOOK" --hook <state> [kind]` in the background. There are
// no paths in it: the agent's environment says where crewd is.
std::string Daemon::claudeHookSettings() {
    const auto hook = [](const std::string &matcher, const std::string &args) {
        return "{" + (matcher.empty() ? std::string() : "\"matcher\":\"" + matcher + "\",")
             + "\"hooks\":[{\"type\":\"command\",\"command\":\"\\\"$CREW_HOOK\\\" --hook " + args
             + "\",\"async\":true}]}";
    };
    return "{\"hooks\":{"
           "\"Notification\":["
         + hook("permission_prompt", "blocked permission") + "," + hook("elicitation_dialog", "blocked question")
         + "],\"PermissionRequest\":[" + hook({}, "blocked permission") + "],\"UserPromptSubmit\":["
         + hook({}, "working") + "],\"PostToolUse\":[" + hook({}, "working") + "],\"Stop\":[" + hook({}, "done")
         + "],\"SessionEnd\":[" + hook({}, "idle") + "]}}";
}

bool Daemon::knownAgent(const std::string &agent) { return agent == "claude" || agent == "agy" || agent == "codex"; }

void Daemon::close(Terminal *terminal) {
    auto it = std::find(m_terminals.begin(), m_terminals.end(), terminal);
    if (it == m_terminals.end())
        return;
    m_terminals.erase(it);
    terminal->stop();
    m_restartPending.erase(terminal);
    m_codexStarted.erase(terminal);
    m_agyStarted.erase(terminal);
    deliverMessages();
    m_transcripts.erase(terminal);
    for (const auto &client : m_clients) {
        client->watching.erase(terminal);
        client->transcriptWatches.erase(terminal);
        if (client->viewing == terminal)
            client->viewing = nullptr;
    }
    pruneTranscripts();
    // It goes once the process has had a moment to hear the hang-up.
    terminal->on = {};
    m_closing.emplace_back(terminal);
    Loop::instance().after(4000, [this, alive = std::weak_ptr<bool>(m_alive), terminal] {
        if (alive.expired())
            return;
        m_closing.erase(std::remove_if(m_closing.begin(), m_closing.end(),
                                       [terminal](const auto &t) { return t.get() == terminal; }),
                        m_closing.end());
    });
    broadcastList();
    saveLater();
    checkIdle();
}

void Daemon::restart(Terminal *terminal) {
    if (terminal->running()) {
        m_restartPending.insert(terminal);
        terminal->stop();
        return;
    }
    terminal->setCommand(commandFor(terminal));
    terminal->start();
}

void Daemon::move(Terminal *terminal, int to) {
    auto it = std::find(m_terminals.begin(), m_terminals.end(), terminal);
    if (it == m_terminals.end())
        return;
    const int from = int(it - m_terminals.begin());
    to = std::clamp(to, 0, int(m_terminals.size()) - 1);
    if (from == to)
        return;
    m_terminals.erase(it);
    m_terminals.insert(m_terminals.begin() + to, terminal);
    broadcastList();
    saveLater();
}

void Daemon::stopAll() {
    if (m_supervisor)
        m_supervisor->stop();
    for (Terminal *terminal : m_terminals)
        terminal->stop();
}

std::string Daemon::displayPath(const std::string &path) const {
    const std::string home = homePath();
    if (path == home)
        return "~";
    if (home != "/" && startsWith(path, home + "/"))
        return "~" + path.substr(home.size());
    return path;
}

std::string Daemon::expandPath(const std::string &path) const {
    const std::string clean = trimmed(path);
    if (clean == "~")
        return homePath();
    if (startsWith(clean, "~/"))
        return homePath() + clean.substr(1);
    if (!startsWith(clean, "/"))
        return homePath() + "/" + clean;
    return clean;
}

Strings Daemon::completions(const std::string &partial) const {
    const std::string expanded = expandPath(partial.empty() ? "~/" : partial);
    const bool inside = partial.empty() || endsWith(partial, "/");
    const std::string folder = inside ? expanded : parentPath(expanded);
    const std::string prefix = inside ? "" : fileName(expanded);
    Strings names;
    for (const std::string &name : listDirectory(folder)) {
        // Hidden folders only when the user has started typing one.
        if (startsWith(name, ".") && !startsWith(prefix, "."))
            continue;
        if (startsWithFolded(name, prefix) && isDirectory(folder + "/" + name))
            names.push_back(name);
    }
    std::sort(names.begin(), names.end(), [](const std::string &a, const std::string &b) {
        const std::string la = lowercase(a), lb = lowercase(b);
        return la != lb ? la < lb : a < b;
    });
    Strings found;
    for (const std::string &name : names)
        found.push_back(displayPath(cleanPath(folder + "/" + name)) + "/");
    return found;
}

void Daemon::remember(const std::string &directory) {
    m_recent.erase(std::remove(m_recent.begin(), m_recent.end(), directory), m_recent.end());
    m_recent.insert(m_recent.begin(), directory);
    if (m_recent.size() > recentLimit)
        m_recent.resize(recentLimit);
}

void Daemon::saveLater() { m_saveLater.start(); }

void Daemon::loadId() {
    std::string contents;
    if (readFile(m_idFile, &contents)) {
        const std::string candidate = trimmed(contents);
        if (isValidUuid(candidate)) {
            m_id = candidate;
            return;
        }
    }
    m_id = newUuid();
    makePath(parentPath(m_idFile));
    writeFileAtomically(m_idFile, m_id + "\n");
}

void Daemon::load() {
    std::string contents;
    if (!readFile(m_stateFile, &contents))
        return;
    const Value state = Value::fromJson(contents);
    for (const Value &entry : state["sessions"].list()) {
        const std::string &agent = entry["agent"].toString();
        const std::string &directory = entry["directory"].toString();
        if (!knownAgent(agent) || directory.empty())
            continue;
        const std::string &id = entry["id"].toString();
        // The Codex Supervisor of an earlier crewd, which Crew no longer has.
        if (entry["supervisor"].toBool())
            continue;
        Terminal *terminal = add(id.empty() ? newUuid() : id, agent, directory, entry["name"].toString(),
                                 entry["skipPermissions"].toBool());
        terminal->restoreHistory(entry["history"]);
        if (const std::string &conversation = entry["conversation"].toString(); !conversation.empty()) {
            terminal->setConversation(conversation);
            terminal->setCommand(commandFor(terminal));
        }
    }
    for (const Value &value : state["recent"].list())
        if (!value.toString().empty())
            m_recent.push_back(value.toString());
    m_askBeforeMessages = !state.contains("askBeforeMessages") || state["askBeforeMessages"].toBool();
    for (const Value &entry : state["messages"].list()) {
        AgentMessage message{entry["id"].toString(), entry["from"], entry["to"].toString(),
                             entry["text"].toString(), entry["created"].toInt(), entry["approved"].toBool(),
                             entry["reason"].toString()};
        if (!message.id.empty() && byId(message.to) && !message.text.empty())
            m_messages.push_back(std::move(message));
    }
    if (std::any_of(m_messages.begin(), m_messages.end(), [](const AgentMessage &m) { return m.approved; }))
        m_deliver.start();
    for (const Value &entry : state["pendingActions"].list()) {
        PendingAction action{entry["id"].toString(), entry["request"], entry["decisionEntry"],
                             entry["created"].toInt()};
        if (!action.id.empty() && action.request.isMap() && action.decisionEntry.isMap())
            m_pendingActions.push_back(std::move(action));
    }
}

void Daemon::save() {
    m_saveLater.stop();
    // What the window kept here before it had a file of its own stays, so a
    // window that hasn't moved it yet still finds it.
    Value state;
    if (std::string contents; readFile(m_stateFile, &contents))
        state = Value::fromJson(contents);
    if (!state.isMap())
        state = Value::map();
    Value::List sessions;
    for (const Terminal *terminal : m_terminals) {
        sessions.push_back(Value::map({{"id", terminal->id()},
                                       {"agent", terminal->agent()},
                                       {"directory", terminal->directory()},
                                       {"name", terminal->name()},
                                       {"skipPermissions", terminal->skipPermissions()},
                                       {"history", terminal->observer().history()},
                                       {"conversation", terminal->conversation()}}));
    }
    state.insert("sessions", Value(std::move(sessions)));
    state.insert("recent", Value::strings(m_recent));
    state.insert("askBeforeMessages", m_askBeforeMessages);
    Value messages = Value::array();
    for (const auto &m : m_messages)
        messages.append(Value::map({{"id", m.id}, {"from", m.from}, {"to", m.to}, {"text", m.text},
                                    {"created", m.created}, {"approved", m.approved}, {"reason", m.reason}}));
    state.insert("messages", messages);
    Value pendingActions = Value::array();
    for (const auto &a : m_pendingActions)
        pendingActions.append(Value::map({{"id", a.id}, {"request", a.request},
                                          {"decisionEntry", a.decisionEntry}, {"created", a.created}}));
    state.insert("pendingActions", pendingActions);
    makePath(parentPath(m_stateFile));
    writeFileAtomically(m_stateFile, state.toJson());
}

// Where Codex keeps its conversations: $CODEX_HOME, else the Omarchy agent
// account's home, else ~/.codex.
Strings Daemon::codexSessionFolders() const {
    if (!m_codexFolders.empty())
        return m_codexFolders;
    std::string home = env("CODEX_HOME");
    if (home.empty() && !findExecutable("omarchy-agent-account-home").empty())
        home = commandOutput({"omarchy-agent-account-home", "codex"});
    if (home.empty())
        home = homePath() + "/.codex";
    m_codexFolders = {home + "/sessions", home + "/archived_sessions"};
    return m_codexFolders;
}

bool Daemon::codexConversationExists(const std::string &id) const {
    for (const std::string &folder : codexSessionFolders())
        if (hasRollout(folder, id + ".jsonl", 0))
            return true;
    return false;
}

void Daemon::findCodexConversations() {
    if (m_codexStarted.empty()) {
        m_codexWatch.stop();
        return;
    }
    int64_t earliest = nowMs();
    for (const auto &entry : m_codexStarted)
        earliest = std::min(earliest, entry.second);
    // A little slack for clocks that read files and clocks that write them.
    earliest -= 2000;

    // Every conversation that began since the earliest waiting agent did,
    // oldest first, with the folder it began in.
    struct Found {
        int64_t began;
        std::string id, directory;
    };
    std::vector<Found> found;
    std::set<std::string> taken;
    for (const Terminal *terminal : m_terminals)
        if (!terminal->conversation().empty())
            taken.insert(terminal->conversation());
    const std::string folder = codexSessionFolders().front();
    // Sessions are filed by the day they began, in local time, so only the
    // days since then are read: a day either side covers any time zone.
    constexpr int64_t day = 24 * 60 * 60 * 1000;
    const int64_t last = nowMs() + day;
    std::set<std::string> days;
    for (int64_t when = earliest - day; when <= last; when += day)
        days.insert(utcDayPath(when));
    days.insert(utcDayPath(last));
    for (const std::string &dated : days) {
        const std::string path = folder + dated;
        for (const std::string &name : listDirectory(path)) {
            if (!startsWith(name, "rollout-") || !endsWith(name, ".jsonl"))
                continue;
            const std::string file = path + "/" + name;
            if (modifiedMs(file) < earliest)
                continue;
            std::string first;
            if (!readFirstLine(file, &first))
                continue;
            const Value line = Value::fromJson(first);
            const Value &meta = line["payload"];
            const std::string &id = meta["id"].toString();
            const int64_t began = parseIsoTime(meta["timestamp"].toString());
            if (line["type"].toString() != "session_meta" || id.empty() || taken.count(id) || began < 0
                || began < earliest)
                continue;
            found.push_back({began, id, canonicalPath(meta["cwd"].toString())});
        }
    }
    std::stable_sort(found.begin(), found.end(), [](const Found &a, const Found &b) { return a.began < b.began; });

    // Agents claim them in the order they started; two that started in the
    // same millisecond, in the order they're listed.
    std::vector<Terminal *> waiting;
    for (Terminal *terminal : m_terminals)
        if (m_codexStarted.count(terminal))
            waiting.push_back(terminal);
    std::stable_sort(waiting.begin(), waiting.end(),
                     [this](Terminal *a, Terminal *b) { return m_codexStarted.at(a) < m_codexStarted.at(b); });
    bool changed = false;
    for (Terminal *terminal : waiting) {
        const int64_t started = m_codexStarted.at(terminal) - 2000;
        const std::string directory = canonicalPath(terminal->directory());
        for (size_t i = 0; i < found.size(); ++i) {
            if (found[i].began < started || found[i].directory != directory)
                continue;
            terminal->setConversation(found[i].id);
            terminal->setCommand(commandFor(terminal));
            updateTranscriptConversation(terminal);
            m_codexStarted.erase(terminal);
            found.erase(found.begin() + long(i));
            changed = true;
            break;
        }
    }
    if (changed)
        saveLater();
    if (m_codexStarted.empty())
        m_codexWatch.stop();
}

void Daemon::recordConversation(Terminal *terminal, const std::string &conversation) {
    if (!terminal || !isSafeConversationId(conversation))
        return;
    m_agyStarted.erase(terminal);
    if (m_agyStarted.empty())
        m_agyWatch.stop();
    m_codexStarted.erase(terminal);
    if (m_codexStarted.empty())
        m_codexWatch.stop();
    if (terminal->conversation() == conversation)
        return;
    terminal->setConversation(conversation);
    terminal->setCommand(commandFor(terminal));
    updateTranscriptConversation(terminal);
    save();
}

std::string Daemon::claudeHomeDir() const {
    if (m_claudeHomeResolved)
        return m_claudeHome;
    m_claudeHomeResolved = true;
    std::string home = env("CLAUDE_CONFIG_DIR");
    if (home.empty() && !findExecutable("omarchy-agent-account-home").empty())
        home = commandOutput({"omarchy-agent-account-home", "claude"});
    if (home.empty())
        home = homePath() + "/.claude";
    m_claudeHome = home;
    return m_claudeHome;
}

void Daemon::watchTranscript(Client *client, Terminal *terminal, int limit) {
    if (!client || !terminal)
        return;
    client->transcriptWatches[terminal] = limit;
    auto it = m_transcripts.find(terminal);
    if (it == m_transcripts.end()) {
        TranscriptStream::Config cfg;
        cfg.agent = terminal->agent();
        cfg.directory = terminal->directory();
        cfg.conversation = terminal->conversation();
        cfg.terminalId = terminal->id();
        cfg.homeDir = homePath();
        cfg.claudeHome = claudeHomeDir();
        cfg.codexFolders = codexSessionFolders();
        cfg.agyDataDir = agyDataDir();
        cfg.maxItems = limit;
        auto stream = std::make_unique<TranscriptStream>(std::move(cfg));
        stream->poll();
        it = m_transcripts.emplace(terminal, std::move(stream)).first;
    } else {
        it->second->setMaxItems(limit);
        it->second->setConversation(terminal->conversation());
        const auto pollRes = it->second->poll();
        if (pollRes.changed) {
            // Catch up any other clients already watching this terminal.
            for (const auto &other : m_clients) {
                if (other.get() == client || other->gone)
                    continue;
                auto w = other->transcriptWatches.find(terminal);
                if (w == other->transcriptWatches.end())
                    continue;
                if (pollRes.reset) {
                    Value snap = it->second->snapshotData(w->second);
                    snap.insert("t", "transcript_snapshot");
                    snap.insert("id", terminal->id());
                    send(other.get(), snap);
                } else if (!pollRes.added.empty()) {
                    send(other.get(), Value::map({{"t", "transcript_append"},
                                                  {"id", terminal->id()},
                                                  {"items", Value(pollRes.added)}}));
                }
            }
        }
    }
    Value snap = it->second->snapshotData(limit);
    snap.insert("t", "transcript_snapshot");
    snap.insert("id", terminal->id());
    send(client, snap);
    if (!m_transcriptPoll.active())
        m_transcriptPoll.start();
}

void Daemon::unwatchTranscript(Client *client, Terminal *terminal) {
    if (!client || !terminal)
        return;
    client->transcriptWatches.erase(terminal);
    pruneTranscripts();
}

void Daemon::pruneTranscripts() {
    std::set<Terminal *> active;
    for (const auto &client : m_clients) {
        if (client->gone)
            continue;
        for (const auto &entry : client->transcriptWatches)
            active.insert(entry.first);
    }
    for (auto it = m_transcripts.begin(); it != m_transcripts.end();) {
        if (!active.count(it->first))
            it = m_transcripts.erase(it);
        else
            ++it;
    }
    if (m_transcripts.empty())
        m_transcriptPoll.stop();
}

void Daemon::updateTranscriptConversation(Terminal *terminal) {
    auto it = m_transcripts.find(terminal);
    if (it == m_transcripts.end())
        return;
    it->second->setConversation(terminal->conversation());
    pollTranscripts();
}

void Daemon::pollTranscripts() {
    if (m_transcripts.empty()) {
        m_transcriptPoll.stop();
        return;
    }
    for (auto &[terminal, stream] : m_transcripts) {
        stream->setConversation(terminal->conversation());
        const auto res = stream->poll();
        if (!res.changed)
            continue;
        for (const auto &client : m_clients) {
            if (client->gone)
                continue;
            auto w = client->transcriptWatches.find(terminal);
            if (w == client->transcriptWatches.end())
                continue;
            if (res.reset) {
                Value snap = stream->snapshotData(w->second);
                snap.insert("t", "transcript_snapshot");
                snap.insert("id", terminal->id());
                send(client.get(), snap);
            } else if (!res.added.empty()) {
                send(client.get(), Value::map({{"t", "transcript_append"},
                                               {"id", terminal->id()},
                                               {"items", Value(res.added)}}));
            }
        }
    }
}

std::string Daemon::agyDataDir() const {
    if (const std::string dir = env("ANTIGRAVITY_APP_DATA_DIR"); !dir.empty())
        return cleanPath(dir);
    return homePath() + "/.gemini/antigravity-cli";
}

bool Daemon::agyConversationExists(const std::string &id) const {
    return isSafeConversationId(id) && exists(agyDataDir() + "/conversations/" + id + ".db");
}

void Daemon::findAgyConversations() {
    if (m_agyStarted.empty()) {
        m_agyWatch.stop();
        return;
    }
    int64_t earliest = nowMs();
    for (const auto &entry : m_agyStarted)
        earliest = std::min(earliest, entry.second);
    earliest -= 2000;

    const std::string historyFile = agyDataDir() + "/history.jsonl";
    const int64_t mtime = modifiedMs(historyFile);
    const int64_t size = fileSize(historyFile);
    if (mtime < 0 || mtime < earliest || (mtime == m_agyHistoryMtime && size == m_agyHistorySize))
        return;
    m_agyHistoryMtime = mtime;
    m_agyHistorySize = size;

    std::string contents;
    if (!readFile(historyFile, &contents))
        return;

    struct Found {
        int64_t began;
        std::string id, directory;
    };
    std::vector<Found> found;
    std::set<std::string> taken;
    for (const Terminal *terminal : m_terminals)
        if (!terminal->conversation().empty())
            taken.insert(terminal->conversation());

    size_t pos = 0;
    while (pos < contents.size()) {
        size_t end = contents.find('\n', pos);
        if (end == std::string::npos)
            end = contents.size();
        const std::string raw = contents.substr(pos, end - pos);
        pos = end + 1;
        if (raw.find("conversationId") == std::string::npos)
            continue;
        bool ok = false;
        const Value line = Value::fromJson(raw, &ok);
        if (!ok || !line.isMap())
            continue;
        const std::string id = trimmed(line["conversationId"].toString());
        if (!isSafeConversationId(id))
            continue;
        const int64_t began = line["timestamp"].toInt(-1);
        if (began < 0)
            continue;
        // Conversations already active before our waiting agents started can't belong to them.
        if (began < earliest) {
            taken.insert(id);
            continue;
        }
        if (taken.count(id))
            continue;
        const std::string directory = canonicalPath(line["workspace"].toString());
        if (directory.empty())
            continue;
        taken.insert(id);
        found.push_back({began, id, directory});
    }
    std::stable_sort(found.begin(), found.end(), [](const Found &a, const Found &b) { return a.began < b.began; });

    std::vector<Terminal *> waiting;
    for (Terminal *terminal : m_terminals)
        if (m_agyStarted.count(terminal))
            waiting.push_back(terminal);
    std::stable_sort(waiting.begin(), waiting.end(),
                     [this](Terminal *a, Terminal *b) { return m_agyStarted.at(a) < m_agyStarted.at(b); });

    bool changed = false;
    for (Terminal *terminal : waiting) {
        const int64_t started = m_agyStarted.at(terminal) - 2000;
        const std::string directory = canonicalPath(terminal->directory());
        for (size_t i = 0; i < found.size(); ++i) {
            if (found[i].began < started || found[i].directory != directory)
                continue;
            terminal->setConversation(found[i].id);
            terminal->setCommand(commandFor(terminal));
            updateTranscriptConversation(terminal);
            m_agyStarted.erase(terminal);
            found.erase(found.begin() + long(i));
            changed = true;
            break;
        }
    }
    if (changed)
        save();
    if (m_agyStarted.empty())
        m_agyWatch.stop();
}

// Collapse whitespace to single spaces and truncate to 200 bytes for one-line questions.
std::string oneLineQuestion(const std::string &raw) {
    std::string out;
    bool inSpace = true;
    for (const char ch : raw) {
        if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n') {
            if (!inSpace) {
                out += ' ';
                inSpace = true;
            }
        } else {
            out += ch;
            inSpace = false;
        }
    }
    while (!out.empty() && out.back() == ' ')
        out.pop_back();
    if (out.size() > 200)
        out = out.substr(0, 199) + "\xe2\x80\xa6";
    return out;
}

bool agentChangedMeaningfully(const Value &prev, const Value &next) {
    const auto str = [](const Value &v, const char *k) -> const std::string & { return v[k].toString(); };
    if (str(prev, "state") != str(next, "state") || str(prev, "phase") != str(next, "phase")
        || str(prev, "question") != str(next, "question") || str(prev, "kind") != str(next, "kind")
        || str(prev, "name") != str(next, "name") || prev["running"].toBool() != next["running"].toBool()
        || prev["failed"].toBool() != next["failed"].toBool()
        || prev["reachable"].toBool() != next["reachable"].toBool())
        return true;
    const std::string prevReq = prev["request"]["id"].toString();
    const std::string nextReq = next["request"]["id"].toString();
    return prevReq != nextReq;
}

Value buildEventFrame(const std::string &eventType, const std::string &scope, const Value &agent,
                      const std::string &prevState = {}, const std::string &prevPhase = {}) {
    Value frame = Value::map({{"t", "event"}, {"ts", nowMs()}, {"event", eventType}, {"scope", scope}});
    for (const auto &[k, v] : agent.entries())
        frame.insert(k, v);
    if (!prevState.empty())
        frame.insert("prev_state", prevState);
    if (!prevPhase.empty())
        frame.insert("prev_phase", prevPhase);
    return frame;
}

} // namespace crewd
