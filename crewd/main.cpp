// crewd: keeps Crew's agents running in their terminals whether or not a
// window is open, on this computer or on one a window reaches over ssh.
//
//   crewd                serve in the foreground
//   crewd --stdio        relay stdin and stdout to the running crewd, starting
//                        one in the background first if there isn't one;
//                        this is what a window runs, locally or through ssh
//   crewd --stop         stop every agent and the crewd running them
//   crewd --hook STATE [KIND]
//                        tell crewd what the agent in $CREW_SESSION is doing;
//                        Claude Code's hooks run it
//
// --socket PATH and --state DIR (or $CREW_SOCKET and $CREW_STATE) choose
// where it listens and where it keeps its agents.
//
// It's plain C++ with libvterm and nothing else, so one static binary runs
// on any Linux, and it builds anywhere there's a C++ compiler.

#include "config.h"
#include "inspector.h"
#include "mcp.h"
#include "observer.h"
#include "daemon.h"
#include "protocol.h"
#include "system.h"

#include <cerrno>
#include <csignal>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>
#ifdef __APPLE__
#include <climits>
#include <mach-o/dyld.h>
#endif

using namespace crewd;

namespace {

// What --stdio holds for the window before it stops reading from crewd.
constexpr size_t relayLimit = 1024 * 1024;

std::string defaultSocketPath() {
    if (const std::string path = env("CREW_SOCKET"); !path.empty())
        return path;
    const std::string runtime = env("XDG_RUNTIME_DIR");
    const std::string folder = runtime.empty() ? "/tmp/crew-" + std::to_string(::getuid()) : runtime + "/crew";
    return folder + "/crewd.sock";
}

std::string defaultStateDirectory() {
    if (const std::string path = env("CREW_STATE"); !path.empty())
        return path;
    return homePath() + "/.config/crew";
}

// This program's own path, to start it again as the daemon.
std::string executablePath(const char *argv0) {
#ifdef __APPLE__
    char path[PATH_MAX];
    uint32_t size = sizeof path;
    if (_NSGetExecutablePath(path, &size) == 0)
        if (const std::string real = canonicalPath(path); !real.empty())
            return real;
#else
    // Linux names it here; other systems fall through to argv[0].
    if (const std::string real = canonicalPath("/proc/self/exe"); !real.empty())
        return real;
#endif
    const std::string name = argv0;
    if (name.find('/') != std::string::npos)
        return canonicalPath(name).empty() ? name : canonicalPath(name);
    const std::string found = findExecutable(name);
    return found.empty() ? name : found;
}

// A short name for the socket, the same each time: 64-bit FNV-1a, in hex.
std::string unitName(const std::string &socket) {
    uint64_t hash = 14695981039346656037ull;
    for (const char c : socket) {
        hash ^= uint8_t(c);
        hash *= 1099511628211ull;
    }
    char hex[17];
    std::snprintf(hex, sizeof hex, "%016llx", static_cast<unsigned long long>(hash));
    return "crewd-" + std::string(hex, 12);
}

// Whether a systemd user manager will outlive whatever started crewd: a
// desktop session's does, and so does a lingering user's on a server.
bool systemdOutlives() {
    // CREW_SCOPE=0 always starts it plainly: the tests do, so as to leave no
    // units behind.
    if (env("CREW_SCOPE") == "0")
        return false;
    if (findExecutable("systemd-run").empty() || env("XDG_RUNTIME_DIR").empty())
        return false;
    if (!env("WAYLAND_DISPLAY").empty() || !env("DISPLAY").empty())
        return true;
    return exists("/var/lib/systemd/linger/" + env("USER"));
}

// Starts `crewd --socket … --state …` on its own, outside this process's
// session, so it outlives the window or the ssh connection that started it.
// With `scoped`, systemd puts it in a scope of its own too: otherwise it
// would share the window's, and go with it if that were stopped.
void spawnDaemon(const std::string &self, const std::string &socket, const std::string &state, bool scoped) {
    makePath(state);
    const std::string log = state + "/crewd.log";
    const std::string unit = unitName(socket);
    // Kept short: a fresh log each start once it passes a megabyte.
    if (fileSize(log) > 1024 * 1024)
        ::unlink(log.c_str());

    const pid_t child = ::fork();
    if (child < 0)
        return;
    if (child == 0) {
        ::setsid();
        if (::fork() != 0)
            _exit(0);
        const int null = ::open("/dev/null", O_RDONLY);
        const int out = ::open(log.c_str(), O_WRONLY | O_CREAT | O_APPEND, 0600);
        if (null >= 0)
            ::dup2(null, 0);
        if (out >= 0) {
            ::dup2(out, 1);
            ::dup2(out, 2);
        }
        if (scoped)
            ::execlp("systemd-run", "systemd-run", "--user", "--scope", "--quiet", "--collect", "--unit", unit.c_str(),
                     "--", self.c_str(), "--socket", socket.c_str(), "--state", state.c_str(),
                     static_cast<char *>(nullptr));
        else
            ::execl(self.c_str(), "crewd", "--socket", socket.c_str(), "--state", state.c_str(),
                    static_cast<char *>(nullptr));
        _exit(127);
    }
    while (::waitpid(child, nullptr, 0) < 0 && errno == EINTR) {
    }
}

int connectTo(const std::string &path) {
    sockaddr_un address{};
    address.sun_family = AF_UNIX;
    if (path.size() >= sizeof address.sun_path)
        return -1;
    std::memcpy(address.sun_path, path.c_str(), path.size() + 1);
    const int fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0)
        return -1;
    if (::connect(fd, reinterpret_cast<sockaddr *>(&address), sizeof address) != 0) {
        ::close(fd);
        return -1;
    }
#ifdef SO_NOSIGPIPE
    const int on = 1;
    ::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
#endif
    return fd;
}

int connectOrStart(const std::string &self, const std::string &path, const std::string &state) {
    if (const int fd = connectTo(path); fd >= 0)
        return fd;
    const auto wait = [&](int ms) {
        for (int waited = 0; waited < ms; waited += 50) {
            if (const int fd = connectTo(path); fd >= 0)
                return fd;
            ::usleep(50 * 1000);
        }
        return -1;
    };
    // In a scope of its own where systemd allows it; plainly when that
    // doesn't work out.
    if (systemdOutlives()) {
        spawnDaemon(self, path, state, true);
        if (const int fd = wait(3000); fd >= 0)
            return fd;
    }
    spawnDaemon(self, path, state, false);
    return wait(5000);
}

void setNonblocking(int fd) { ::fcntl(fd, F_SETFL, ::fcntl(fd, F_GETFL) | O_NONBLOCK); }

// Writes what it can; false once the other end has gone.
bool drain(int fd, std::string &buffer, bool socket) {
    while (!buffer.empty()) {
#ifdef MSG_NOSIGNAL
        const ssize_t n = socket ? ::send(fd, buffer.data(), buffer.size(), MSG_NOSIGNAL)
                                 : ::write(fd, buffer.data(), buffer.size());
#else
        (void)socket;
        const ssize_t n = ::write(fd, buffer.data(), buffer.size());
#endif
        if (n > 0) {
            buffer.erase(0, size_t(n));
            continue;
        }
        if (n < 0 && errno == EINTR)
            continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
            return true;
        return false;
    }
    return true;
}

// Reads what there is; false at the end.
bool fill(int fd, std::string &buffer, size_t limit) {
    char chunk[65536];
    while (buffer.size() < limit) {
        const ssize_t n = ::read(fd, chunk, std::min(sizeof chunk, limit - buffer.size()));
        if (n > 0) {
            buffer.append(chunk, size_t(n));
            continue;
        }
        if (n < 0 && errno == EINTR)
            continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
            return true;
        return false;
    }
    return true;
}

int relay(const std::string &self, const std::string &path, const std::string &state) {
    const int sock = connectOrStart(self, path, state);
    if (sock < 0) {
        std::fprintf(stderr, "crewd: couldn't start or reach crewd at %s\n", path.c_str());
        return 1;
    }
    setNonblocking(0);
    setNonblocking(1);
    setNonblocking(sock);

    // Window to crewd, and crewd to window; each side stops reading while
    // the other hasn't caught up.
    std::string up, down;
    bool inputOpen = true, crewdOpen = true;
    for (;;) {
        // A descriptor with nothing to wait for is left out (-1), so a closed
        // one doesn't wake the loop over and over.
        pollfd fds[3] = {
            {inputOpen && up.size() < relayLimit ? 0 : -1, POLLIN, 0},
            {!down.empty() ? 1 : -1, POLLOUT, 0},
            {sock, short((crewdOpen && down.size() < relayLimit ? POLLIN : 0) | (!up.empty() ? POLLOUT : 0)), 0},
        };
        if (::poll(fds, 3, -1) < 0) {
            if (errno == EINTR)
                continue;
            return 1;
        }
        if (fds[0].revents) {
            // The window, or ssh, has gone: what it sent still goes to crewd.
            if (!fill(0, up, relayLimit))
                inputOpen = false;
        }
        if (fds[2].revents & (POLLIN | POLLHUP | POLLERR)) {
            if (crewdOpen && down.size() < relayLimit && !fill(sock, down, relayLimit))
                crewdOpen = false;
        }
        if (!up.empty() && !drain(sock, up, true))
            return 1;
        if (!down.empty() && !drain(1, down, false))
            return 1;
        if (!inputOpen && up.empty())
            return 0;
        if (!crewdOpen && down.empty())
            return 1;
    }
}

std::string frame(const Value &message) {
    const std::string body = message.toCbor();
    const uint32_t n = uint32_t(body.size());
    const char head[4] = {char(n >> 24), char(n >> 16), char(n >> 8), char(n)};
    return std::string(head, 4) + body;
}

int stop(const std::string &path) {
    const int sock = connectTo(path);
    if (sock < 0) {
        std::fprintf(stderr, "crewd: nothing is running at %s\n", path.c_str());
        return 0;
    }
    // A crewd from before 0.3 only stops once greeted; later ones stop for
    // this whatever version the hello names.
    std::string out = frame(Value::map({{"t", "hello"}, {"v", protocolVersion}}))
                    + frame(Value::map({{"t", "shutdown"}}));
    if (!drain(sock, out, true))
        return 1;
    // crewd goes once its agents have: wait for it to hang up.
    for (int waited = 0; waited < 10000;) {
        pollfd fd{sock, POLLIN, 0};
        const int ready = ::poll(&fd, 1, 100);
        waited += 100;
        if (ready <= 0)
            continue;
        char chunk[65536];
        const ssize_t n = ::read(sock, chunk, sizeof chunk);
        if (n == 0 || (n < 0 && errno != EINTR && errno != EAGAIN)) {
            ::close(sock);
            return 0;
        }
    }
    ::close(sock);
    return 1;
}

// Waits up to `ms` for the descriptor to be ready; false when it isn't.
bool waitFor(int fd, short events, int ms) {
    pollfd p{fd, events, 0};
    for (;;) {
        const int ready = ::poll(&p, 1, ms);
        if (ready < 0 && errno == EINTR)
            continue;
        return ready > 0;
    }
}

// `crewd --hook STATE [KIND]`: a Claude Code hook telling crewd what the
// agent is doing. It sends crewd one message and goes, quickly and quietly
// whatever happens: an agent mustn't wait on it or see it fail.
int hook(const std::string &state, const std::string &kind) {
    // Never longer than this, whatever hangs.
    ::alarm(2);
    // Bound memory, but keep draining large tool events.
    std::string payload;
    bool oversized = false;
    setNonblocking(0);
    for (int64_t until = nowMs() + 1000; nowMs() < until;) {
        if (!waitFor(0, POLLIN, int(until - nowMs())))
            break;
        char chunk[65536];
        const ssize_t n = ::read(0, chunk, sizeof chunk);
        if (n > 0 && !oversized && (state == "blocked" || state == "working")) {
            oversized = payload.size() + size_t(n) > 65536;
            if (!oversized)
                payload.append(chunk, size_t(n));
        }
        if (n == 0 || (n < 0 && errno != EINTR && errno != EAGAIN))
            break;
    }
    const std::string id = env("CREW_SESSION"), path = env("CREW_SOCKET");
    if (id.empty() || path.empty())
        return 0;
    sockaddr_un address{};
    address.sun_family = AF_UNIX;
    if (path.size() >= sizeof address.sun_path)
        return 0;
    std::memcpy(address.sun_path, path.c_str(), path.size() + 1);
    const int sock = ::socket(AF_UNIX, SOCK_STREAM, 0);
    if (sock < 0)
        return 0;
#ifdef SO_NOSIGPIPE
    const int on = 1;
    ::setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
#endif
    setNonblocking(sock);
    if (::connect(sock, reinterpret_cast<sockaddr *>(&address), sizeof address) != 0
        && !((errno == EINPROGRESS || errno == EAGAIN) && waitFor(sock, POLLOUT, 1000))) {
        ::close(sock);
        return 0;
    }
    const auto event = oversized ? Value() : Value::fromJson(payload);
    const auto summary = state == "working" ? hookWorkingStatus(event) : hookSummary(event, kind);
    const auto &name = event["tool_name"].toString();
    const auto tool = event["hook_event_name"].toString() == "PostToolUse"
        ? (name.size() <= 64 ? name : "other") : std::string();
    const std::string sessionId = trimmed(event["session_id"].toString());
    Value msg = Value::map({{"t", "hook"}, {"id", id}, {"state", state}, {"kind", kind},
                            {"msg", summary}, {"tool", tool}});
    if (!sessionId.empty() && sessionId.size() <= 128 && sessionId.find('/') == std::string::npos
        && sessionId.find('\\') == std::string::npos && sessionId != "." && sessionId != "..")
        msg.insert("conversation", sessionId);
    std::string out = frame(msg);
    for (int64_t until = nowMs() + 1000; !out.empty() && nowMs() < until;) {
        if (!drain(sock, out, true) || (!out.empty() && !waitFor(sock, POLLOUT, int(until - nowMs()))))
            break;
    }
    ::close(sock);
    return 0;
}

// `crewd --hook-agy`: an Antigravity (`agy`) SessionStart / PreInvocation hook
// reporting the active conversationId so crewd can resume it across restarts.
// Always prints `{}\n` and exits 0 so it never disrupts agy.
int hookAgy() {
    const auto finish = [] {
        std::printf("{}\n");
        std::fflush(stdout);
        return 0;
    };
    const std::string id = env("CREW_SESSION"), path = env("CREW_SOCKET");
    if (id.empty() || path.empty() || path.size() >= sizeof(sockaddr_un{}.sun_path))
        return finish();

    ::alarm(2);
    std::string payload;
    bool oversized = false;
    setNonblocking(0);
    for (int64_t until = nowMs() + 1000; nowMs() < until;) {
        if (!waitFor(0, POLLIN, int(until - nowMs())))
            break;
        char chunk[65536];
        const ssize_t n = ::read(0, chunk, sizeof chunk);
        if (n > 0 && !oversized) {
            oversized = payload.size() + size_t(n) > 65536;
            if (!oversized)
                payload.append(chunk, size_t(n));
        }
        if (n == 0 || (n < 0 && errno != EINTR && errno != EAGAIN))
            break;
    }
    if (oversized || payload.empty())
        return finish();

    bool ok = false;
    const Value event = Value::fromJson(payload, &ok);
    if (!ok || !event.isMap())
        return finish();
    if (event["hookEventName"].toString() == "PreInvocation" && event["invocationNum"].toInt() > 0)
        return finish();
    const std::string conv = trimmed(event["conversationId"].toString());
    if (conv.empty() || conv.size() > 128 || conv.find('/') != std::string::npos || conv.find('\\') != std::string::npos
        || conv == "." || conv == "..")
        return finish();

    sockaddr_un address{};
    address.sun_family = AF_UNIX;
    std::memcpy(address.sun_path, path.c_str(), path.size() + 1);
    const int sock = ::socket(AF_UNIX, SOCK_STREAM, 0);
    if (sock < 0)
        return finish();
#ifdef SO_NOSIGPIPE
    const int on = 1;
    ::setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
#endif
    setNonblocking(sock);
    if (::connect(sock, reinterpret_cast<sockaddr *>(&address), sizeof address) != 0
        && !((errno == EINPROGRESS || errno == EAGAIN) && waitFor(sock, POLLOUT, 1000))) {
        ::close(sock);
        return finish();
    }
    std::string out = frame(Value::map({{"t", "conversation"}, {"id", id}, {"conversation", conv}}));
    for (int64_t until = nowMs() + 1000; !out.empty() && nowMs() < until;) {
        if (!drain(sock, out, true) || (!out.empty() && !waitFor(sock, POLLOUT, int(until - nowMs()))))
            break;
    }
    ::close(sock);
    return finish();
}

// One local CBOR request, without starting a daemon or attaching a viewer.
bool oneShotRequest(const std::string &socketPath, const Value &req, Value *reply, int timeoutMs = 6000) {
    const int sock = connectTo(socketPath);
    if (sock < 0)
        return false;
    setNonblocking(sock);
    std::string out = frame(req);
    for (int64_t until = nowMs() + 3000; !out.empty() && nowMs() < until;) {
        if (!drain(sock, out, true) || (!out.empty() && !waitFor(sock, POLLOUT, int(until - nowMs())))) {
            ::close(sock);
            return false;
        }
    }
    if (!out.empty()) {
        ::close(sock);
        return false;
    }
    std::string in;
    for (int64_t until = nowMs() + timeoutMs; nowMs() < until;) {
        if (in.size() >= 4) {
            const uint32_t len = (uint32_t(uint8_t(in[0])) << 24) | (uint32_t(uint8_t(in[1])) << 16)
                               | (uint32_t(uint8_t(in[2])) << 8) | uint32_t(uint8_t(in[3]));
            if (len > frameLimit) {
                ::close(sock);
                return false;
            }
            if (in.size() >= 4 + len) {
                bool ok = false;
                Value parsed = Value::fromCbor(in.substr(4, len), &ok);
                ::close(sock);
                if (!ok)
                    return false;
                *reply = std::move(parsed);
                return true;
            }
        }
        if (!waitFor(sock, POLLIN, int(until - nowMs())))
            break;
        char chunk[65536];
        const ssize_t n = ::read(sock, chunk, sizeof chunk);
        if (n > 0)
            in.append(chunk, size_t(n));
        else if (n == 0 || (n < 0 && errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK))
            break;
    }
    ::close(sock);
    return false;
}

int runConfigCli(const std::string &socketPath, const std::string &stateDir, const std::vector<std::string> &args) {
    const auto printUsage = [](FILE *out) {
        std::fprintf(out,
                     "Usage:\n"
                     "  crewd --config get [desktop|ios] [key]\n"
                     "  crewd --config set <desktop|ios> <key> <value>\n"
                     "  crewd --config path [desktop|ios]\n"
                     "  crewd --config schema\n");
    };
    if (args.empty() || args[0] == "--help" || args[0] == "-h" || args[0] == "help") {
        printUsage(stdout);
        return 0;
    }
    const std::string &cmd = args[0];
    if (cmd == "schema") {
        std::printf("%s\n", config::schema().toJson().c_str());
        return 0;
    }
    if (cmd == "path") {
        if (args.size() >= 2) {
            if (!config::validTarget(args[1])) {
                std::fprintf(stderr, "crewd --config: target must be 'desktop' or 'ios'\n");
                return 2;
            }
            std::printf("%s\n", config::filePath(stateDir, args[1]).c_str());
        } else {
            const Value paths = Value::map({
                {"desktop", config::filePath(stateDir, "desktop")},
                {"ios", config::filePath(stateDir, "ios")},
            });
            std::printf("%s\n", paths.toJson().c_str());
        }
        return 0;
    }
    if (cmd == "get" || cmd == "list") {
        const std::string target = args.size() >= 2 ? args[1] : "all";
        const std::string key = args.size() >= 3 ? args[2] : "";
        Value req = Value::map({{"t", "config"}, {"r", int64_t(1)}, {"action", "get"}, {"target", target}});
        if (!key.empty())
            req.insert("key", key);
        Value reply;
        if (!oneShotRequest(socketPath, req, &reply)) {
            if (target == "all") {
                reply = Value::map({
                    {"ok", true},
                    {"config", Value::map({
                        {"desktop", config::readFile(stateDir, "desktop")},
                        {"ios", config::readFile(stateDir, "ios")},
                    })},
                });
            } else if (!config::validTarget(target)) {
                std::fprintf(stderr, "crewd --config: target must be 'desktop', 'ios', or 'all'\n");
                return 2;
            } else {
                const Value doc = config::readFile(stateDir, target);
                if (!key.empty()) {
                    Value found;
                    if (!config::getKey(doc, key, &found)) {
                        std::fprintf(stderr, "crewd --config: no key '%s' in %s config\n", key.c_str(), target.c_str());
                        return 1;
                    }
                    reply = Value::map({{"ok", true}, {"value", found}});
                } else {
                    reply = Value::map({{"ok", true}, {"config", doc}});
                }
            }
        }
        if (!reply["ok"].toBool()) {
            std::fprintf(stderr, "crewd --config: %s\n", reply["error"].toString().c_str());
            return 1;
        }
        const Value &out = reply.contains("value") ? reply["value"] : reply["config"];
        std::printf("%s\n", out.toJson().c_str());
        return 0;
    }
    if (cmd == "set") {
        if (args.size() < 4) {
            std::fprintf(stderr, "crewd --config: set requires <desktop|ios> <key> <value>\n");
            return 2;
        }
        const std::string &target = args[1];
        const std::string &key = args[2];
        const Value val = config::parseCliValue(args[3]);
        Value req = Value::map({
            {"t", "config"},
            {"r", int64_t(1)},
            {"action", "set"},
            {"target", target},
            {"key", key},
            {"value", val},
        });
        Value reply;
        if (!oneShotRequest(socketPath, req, &reply)) {
            if (!config::validTarget(target)) {
                std::fprintf(stderr, "crewd --config: target must be 'desktop' or 'ios'\n");
                return 2;
            }
            Value doc = config::readFile(stateDir, target);
            std::string error;
            if (!config::setKey(target, doc, key, val, &error) || !config::writeFile(stateDir, target, doc, &error)) {
                std::fprintf(stderr, "crewd --config: %s\n", error.c_str());
                return 1;
            }
            reply = Value::map({{"ok", true}, {"config", doc}});
        }
        if (!reply["ok"].toBool()) {
            std::fprintf(stderr, "crewd --config: %s\n", reply["error"].toString().c_str());
            return 1;
        }
        std::printf("%s\n", reply["config"].toJson().c_str());
        return 0;
    }
    std::fprintf(stderr, "crewd --config: unknown subcommand '%s'\n", cmd.c_str());
    printUsage(stderr);
    return 2;
}

volatile sig_atomic_t g_eventsStop = 0;

void handleEventsSignal(int) { g_eventsStop = 1; }

std::vector<std::string> splitCsvLower(const std::string &raw) {
    std::vector<std::string> out;
    size_t start = 0;
    while (start <= raw.size()) {
        const size_t comma = raw.find(',', start);
        const std::string part = lowercase(trimmed(comma == std::string::npos ? raw.substr(start)
                                                                              : raw.substr(start, comma - start)));
        if (!part.empty())
            out.push_back(part);
        if (comma == std::string::npos)
            break;
        start = comma + 1;
    }
    return out;
}

bool containsFolded(const std::string &haystack, const std::string &needleLower) {
    return lowercase(haystack).find(needleLower) != std::string::npos;
}

std::string canonicalStateToken(const std::string &token) {
    if (token == "blocked" || token == "waiting" || token == "needs_you" || token == "needs-you"
        || token == "needs you")
        return "needs you";
    if (token == "done" || token == "unread")
        return "done";
    if (token == "working" || token == "busy")
        return "working";
    if (token == "idle")
        return "idle";
    if (token == "exited" || token == "stopped")
        return "exited";
    if (token == "failed" || token == "error")
        return "failed";
    if (token == "not started" || token == "notstarted" || token == "not_started" || token == "not-started")
        return "not started";
    if (token == "unreachable" || token == "offline")
        return "unreachable";
    if (token == "removed" || token == "closed")
        return "removed";
    return token;
}

struct FleetFilter {
    std::vector<std::string> agents;
    std::vector<std::string> computers;
    std::vector<std::string> states;
    bool excludeSelf = false;
    bool once = false;
    int snapshotMode = 0; // 0 = auto (on unless --once), 1 = forced on, -1 = forced off
    int64_t timeoutMs = -1;
    std::string selfId;
};

bool matchesFilter(const Value &entry, const FleetFilter &f, const std::string &eventType = {}) {
    if (f.excludeSelf && !f.selfId.empty() && entry["id"].toString() == f.selfId)
        return false;
    if (!f.agents.empty()) {
        const std::string &id = entry["id"].toString();
        const std::string &name = entry["name"].toString();
        const std::string folderBase = fileName(entry["folder"].toString());
        bool matched = false;
        for (const std::string &want : f.agents) {
            if (lowercase(id) == want || containsFolded(name, want)
                || (!folderBase.empty() && containsFolded(folderBase, want))) {
                matched = true;
                break;
            }
        }
        if (!matched)
            return false;
    }
    if (!f.computers.empty()) {
        const std::string &computer = entry["computer"].toString();
        const std::string &host = entry["host"].toString();
        bool matched = false;
        for (const std::string &want : f.computers) {
            if (containsFolded(computer, want) || containsFolded(host, want)) {
                matched = true;
                break;
            }
        }
        if (!matched)
            return false;
    }
    if (!f.states.empty()) {
        const std::string state = lowercase(entry["state"].toString());
        const std::string phase = lowercase(entry["phase"].toString());
        const std::string activity = lowercase(entry["activity"].toString());
        const bool failed = entry["failed"].toBool();
        bool matched = false;
        for (const std::string &raw : f.states) {
            const std::string want = canonicalStateToken(raw);
            if (eventType == "removed") {
                if (want == "removed") {
                    matched = true;
                    break;
                }
                continue;
            }
            if (want == "failed") {
                if (failed || phase == "failed") {
                    matched = true;
                    break;
                }
            } else if (state == want || phase == want || activity == want) {
                matched = true;
                break;
            }
        }
        if (!matched)
            return false;
    }
    return true;
}

bool parseFleetArgs(const std::vector<std::string> &args, bool allowStreamFlags, FleetFilter *out, bool *showHelp,
                    std::string *error) {
    out->selfId = env("CREW_SESSION");
    for (size_t i = 0; i < args.size(); ++i) {
        const std::string &a = args[i];
        const auto take = [&](std::string *dst) -> bool {
            const size_t eq = a.find('=');
            if (eq != std::string::npos) {
                *dst = a.substr(eq + 1);
                return true;
            }
            if (i + 1 >= args.size()) {
                *error = a + " needs a value";
                return false;
            }
            *dst = args[++i];
            return true;
        };
        if (a == "--help" || a == "-h") {
            *showHelp = true;
            return true;
        } else if (a == "--agent" || startsWith(a, "--agent=")) {
            std::string val;
            if (!take(&val))
                return false;
            for (auto &t : splitCsvLower(val))
                out->agents.push_back(std::move(t));
        } else if (a == "--computer" || startsWith(a, "--computer=") || a == "--host" || startsWith(a, "--host=")) {
            std::string val;
            if (!take(&val))
                return false;
            for (auto &t : splitCsvLower(val))
                out->computers.push_back(std::move(t));
        } else if (a == "--state" || startsWith(a, "--state=")) {
            std::string val;
            if (!take(&val))
                return false;
            for (auto &t : splitCsvLower(val))
                out->states.push_back(std::move(t));
        } else if (a == "--exclude-self") {
            out->excludeSelf = true;
        } else if (allowStreamFlags && a == "--once") {
            out->once = true;
        } else if (allowStreamFlags && a == "--snapshot") {
            out->snapshotMode = 1;
        } else if (allowStreamFlags && a == "--no-snapshot") {
            out->snapshotMode = -1;
        } else if (allowStreamFlags && (a == "--timeout" || startsWith(a, "--timeout="))) {
            std::string val;
            if (!take(&val))
                return false;
            char *end = nullptr;
            const double sec = std::strtod(val.c_str(), &end);
            if (!end || *end != '\0' || sec < 0) {
                *error = "invalid --timeout value: " + val;
                return false;
            }
            out->timeoutMs = int64_t(sec * 1000.0);
        } else {
            *error = "unknown option: " + a;
            return false;
        }
    }
    return true;
}

int runAgentsCli(const std::string &socketPath, const std::vector<std::string> &args) {
    const auto printUsage = [](FILE *out) {
        std::fprintf(out,
                     "Usage: crewd --agents [OPTIONS]\n"
                     "Print a JSON snapshot of every agent across all connected Crew computers\n"
                     "(falls back to local crewd when no Crew app is connected).\n\n"
                     "  --agent NAME|ID    Filter by agent id, name, or folder (comma-separated).\n"
                     "  --computer NAME    Filter by computer or host key (comma-separated).\n"
                     "  --state STATES     Filter by state (needs you, blocked, working, done, idle, exited, failed).\n"
                     "  --exclude-self     Omit the calling agent ($CREW_SESSION).\n"
                     "  --socket PATH      Override crewd socket path.\n");
    };
    FleetFilter filter;
    bool showHelp = false;
    std::string error;
    if (!parseFleetArgs(args, false, &filter, &showHelp, &error)) {
        std::fprintf(stderr, "crewd --agents: %s\n", error.c_str());
        printUsage(stderr);
        return 2;
    }
    if (showHelp) {
        printUsage(stdout);
        return 0;
    }
    Value reply;
    if (!oneShotRequest(socketPath, Value::map({{"t", "fleet_list"}, {"r", int64_t(1)}}), &reply)
        || reply["t"].toString() != "fleet_res") {
        std::fprintf(stderr, "crewd --agents: couldn't reach crewd at %s\n", socketPath.c_str());
        return 1;
    }
    Value::List filtered;
    for (const Value &agent : reply["agents"].list())
        if (matchesFilter(agent, filter))
            filtered.push_back(agent);
    const Value out = Value::map({{"scope", reply["scope"].toString()}, {"agents", Value(std::move(filtered))}});
    std::printf("%s", out.toJson().c_str());
    return 0;
}

int runSendCli(const std::string &socketPath, const std::vector<std::string> &args) {
    const auto printUsage = [](FILE *out) {
        std::fprintf(out,
                     "Usage: crewd --send [--computer NAME] AGENT [MESSAGE...]\n"
                     "Ask another Crew agent to do something. AGENT is its name or id from\n"
                     "`crewd --agents`. Without MESSAGE, the message is read from stdin.\n"
                     "It's typed into that agent once it's idle, as one line, after the person\n"
                     "approves it if they asked to approve messages.\n\n"
                     "  --computer NAME    The computer the agent is on, when names repeat.\n");
    };
    std::string computer, to, text;
    for (size_t i = 0; i < args.size(); ++i) {
        const std::string &a = args[i];
        if (a == "--help" || a == "-h") {
            printUsage(stdout);
            return 0;
        } else if (a == "--computer" || a == "--host") {
            if (i + 1 >= args.size()) {
                printUsage(stderr);
                return 2;
            }
            computer = args[++i];
        } else if (startsWith(a, "--computer=")) {
            computer = a.substr(11);
        } else if (to.empty()) {
            to = a;
        } else {
            text += (text.empty() ? "" : " ") + a;
        }
    }
    if (to.empty()) {
        printUsage(stderr);
        return 2;
    }
    if (text.empty()) {
        char chunk[4096];
        size_t n;
        while ((n = std::fread(chunk, 1, sizeof chunk, stdin)) > 0 && text.size() < 65536)
            text.append(chunk, n);
    }
    const std::string from = env("CREW_SESSION");
    if (from.empty()) {
        std::fprintf(stderr, "crewd --send: only an agent running in Crew can send messages ($CREW_SESSION isn't set)\n");
        return 1;
    }
    Value reply;
    const Value request = Value::map({{"t", "agent_send"}, {"r", int64_t(1)}, {"from", from}, {"to", to},
                                      {"computer", computer}, {"text", text}});
    if (!oneShotRequest(socketPath, request, &reply, 15000) || reply["t"].toString() != "agent_sent") {
        std::fprintf(stderr, "crewd --send: couldn't reach crewd at %s\n", socketPath.c_str());
        return 1;
    }
    if (!reply["ok"].toBool()) {
        std::fprintf(stderr, "crewd --send: %s\n", reply["error"].toString().c_str());
        return 1;
    }
    const std::string name = reply["to"]["name"].toString(), where = reply["to"]["computer"].toString();
    const std::string &status = reply["status"].toString();
    std::printf("%s\n", (status == "delivered" ? "Sent to " + name + " on " + where + "."
                         : status == "queued"  ? "Queued for " + name + " on " + where +
                                                   ": Crew types it in once " + name + " is idle."
                                               : "Waiting for the user to approve it in Crew, then it goes to " +
                                                   name + " on " + where + ".").c_str());
    return 0;
}

int runNotifyCli(const std::string &socketPath, const std::vector<std::string> &args) {
    const auto printUsage = [](FILE *out) {
        std::fprintf(out,
                     "Usage: crewd --notify [--target all|desktop|phone] [--title TITLE] [MESSAGE...]\n"
                     "Send a push notification to the user's desktop and/or phone. Without MESSAGE,\n"
                     "the message is read from stdin. Use sparingly — only when the user explicitly\n"
                     "asked to be notified.\n\n"
                     "  --target TARGET    Where to deliver: all (default), desktop, or phone.\n"
                     "  --title TITLE      Optional notification title.\n"
                     "  --socket PATH      Override crewd socket path.\n");
    };
    std::string target = "all", title, body;
    for (size_t i = 0; i < args.size(); ++i) {
        const std::string &a = args[i];
        if (a == "--help" || a == "-h") {
            printUsage(stdout);
            return 0;
        } else if (a == "--target") {
            if (i + 1 >= args.size()) {
                printUsage(stderr);
                return 2;
            }
            target = args[++i];
        } else if (startsWith(a, "--target=")) {
            target = a.substr(9);
        } else if (a == "--title") {
            if (i + 1 >= args.size()) {
                printUsage(stderr);
                return 2;
            }
            title = args[++i];
        } else if (startsWith(a, "--title=")) {
            title = a.substr(8);
        } else if (a == "--") {
            for (size_t j = i + 1; j < args.size(); ++j)
                body += (body.empty() ? "" : " ") + args[j];
            break;
        } else if (startsWith(a, "-") && body.empty()) {
            std::fprintf(stderr, "crewd --notify: unknown option %s\n", a.c_str());
            printUsage(stderr);
            return 2;
        } else {
            body += (body.empty() ? "" : " ") + a;
        }
    }
    if (body.empty()) {
        if (::isatty(STDIN_FILENO)) {
            printUsage(stderr);
            return 2;
        }
        char chunk[4096];
        size_t n;
        while ((n = std::fread(chunk, 1, sizeof chunk, stdin)) > 0 && body.size() < 4096)
            body.append(chunk, n);
    }
    if (trimmed(body).empty()) {
        std::fprintf(stderr, "crewd --notify: message is empty\n");
        return 2;
    }

    Value req = Value::map({{"t", "notify"}, {"r", int64_t(1)}, {"body", body}, {"target", target}});
    if (!title.empty())
        req.insert("title", title);
    if (const std::string from = env("CREW_SESSION"); !from.empty())
        req.insert("from", from);

    Value reply;
    if (!oneShotRequest(socketPath, req, &reply, 10000) || reply["t"].toString() != "notify_res") {
        std::fprintf(stderr, "crewd --notify: couldn't reach crewd at %s\n", socketPath.c_str());
        return 1;
    }
    if (!reply["ok"].toBool()) {
        std::fprintf(stderr, "crewd --notify: %s\n", reply["error"].toString().c_str());
        return 1;
    }
    const int clients = int(reply["clients"].toInt());
    const bool hub = reply["hub"].toBool();
    const std::string &resolvedTarget = reply["target"].toString();
    std::printf("Notification sent (target: %s, %d connected client%s%s).\n",
                resolvedTarget.c_str(), clients, clients == 1 ? "" : "s",
                hub ? ", hub push queued" : "");
    return 0;
}

int runEventsCli(const std::string &socketPath, const std::vector<std::string> &args) {
    const auto printUsage = [](FILE *out) {
        std::fprintf(out,
                     "Usage: crewd --events [OPTIONS]\n"
                     "Stream live NDJSON state-change events for every agent across all connected\n"
                     "Crew computers (local and remote).\n\n"
                     "  --agent NAME|ID    Filter by agent id, name, or folder (comma-separated).\n"
                     "  --computer NAME    Filter by computer or host key (comma-separated).\n"
                     "  --state STATES     Filter by state (needs you, blocked, working, done, idle, exited, failed, removed).\n"
                     "  --exclude-self     Ignore events from the calling agent ($CREW_SESSION).\n"
                     "  --once             Exit 0 immediately after the first matching change event.\n"
                     "  --snapshot         Emit initial fleet snapshot (default unless --once).\n"
                     "  --no-snapshot      Skip initial fleet snapshot.\n"
                     "  --timeout SEC      Exit 124 after SEC seconds.\n"
                     "  --socket PATH      Override crewd socket path.\n");
    };
    FleetFilter filter;
    bool showHelp = false;
    std::string error;
    if (!parseFleetArgs(args, true, &filter, &showHelp, &error)) {
        std::fprintf(stderr, "crewd --events: %s\n", error.c_str());
        printUsage(stderr);
        return 2;
    }
    if (showHelp) {
        printUsage(stdout);
        return 0;
    }

    const int sock = connectTo(socketPath);
    if (sock < 0) {
        std::fprintf(stderr, "crewd --events: couldn't reach crewd at %s\n", socketPath.c_str());
        return 1;
    }
    setNonblocking(sock);

    g_eventsStop = 0;
    struct sigaction sa{};
    sa.sa_handler = handleEventsSignal;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0; // Interrupt poll() cleanly on SIGINT/SIGTERM.
    ::sigaction(SIGINT, &sa, nullptr);
    ::sigaction(SIGTERM, &sa, nullptr);

    std::string outBuf = frame(Value::map({{"t", "events_sub"}}));
    for (int64_t until = nowMs() + 3000; !outBuf.empty() && nowMs() < until && !g_eventsStop;) {
        if (!drain(sock, outBuf, true) || (!outBuf.empty() && !waitFor(sock, POLLOUT, int(until - nowMs())))) {
            ::close(sock);
            return 1;
        }
    }
    if (!outBuf.empty()) {
        ::close(sock);
        return g_eventsStop ? 0 : 1;
    }

    const bool emitSnapshot = filter.snapshotMode == 1 || (filter.snapshotMode == 0 && !filter.once);
    const int64_t deadline = filter.timeoutMs >= 0 ? nowMs() + filter.timeoutMs : -1;
    std::string in;

    while (!g_eventsStop) {
        while (in.size() >= 4) {
            const uint32_t len = (uint32_t(uint8_t(in[0])) << 24) | (uint32_t(uint8_t(in[1])) << 16)
                               | (uint32_t(uint8_t(in[2])) << 8) | uint32_t(uint8_t(in[3]));
            if (len > frameLimit) {
                ::close(sock);
                return 1;
            }
            if (in.size() < 4 + len)
                break;
            bool ok = false;
            const Value msg = Value::fromCbor(in.substr(4, len), &ok);
            in.erase(0, 4 + len);
            if (!ok || !msg.isMap()) {
                ::close(sock);
                return 1;
            }
            if (msg["t"].toString() != "event")
                continue;
            const std::string eventType = msg["event"].toString();
            if (eventType == "snapshot") {
                if (!emitSnapshot)
                    continue;
                Value::List filtered;
                for (const Value &agent : msg["agents"].list())
                    if (matchesFilter(agent, filter))
                        filtered.push_back(agent);
                const Value line = Value::map({{"ts", msg["ts"]},
                                               {"event", "snapshot"},
                                               {"scope", msg["scope"]},
                                               {"agents", Value(std::move(filtered))}});
                std::printf("%s\n", line.toCompactJson().c_str());
                std::fflush(stdout);
            } else {
                if (!matchesFilter(msg, filter, eventType))
                    continue;
                Value line = Value::map();
                for (const auto &[k, v] : msg.entries())
                    if (k != "t")
                        line.insert(k, v);
                std::printf("%s\n", line.toCompactJson().c_str());
                std::fflush(stdout);
                if (filter.once) {
                    ::close(sock);
                    return 0;
                }
            }
        }

        int waitMs = -1;
        if (deadline >= 0) {
            const int64_t rem = deadline - nowMs();
            if (rem <= 0) {
                ::close(sock);
                return 124;
            }
            waitMs = int(std::min<int64_t>(rem, 60000));
        }
        pollfd pfd{sock, POLLIN, 0};
        const int r = ::poll(&pfd, 1, waitMs);
        if (r < 0) {
            if (errno == EINTR)
                continue;
            ::close(sock);
            return 1;
        }
        if (r == 0)
            continue;
        char chunk[65536];
        const ssize_t n = ::read(sock, chunk, sizeof chunk);
        if (n > 0) {
            in.append(chunk, size_t(n));
        } else if (n == 0) {
            ::close(sock);
            return 1;
        } else if (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
            ::close(sock);
            return 1;
        }
    }
    ::close(sock);
    return 0;
}

int serve(const std::string &path, const std::string &state, const std::string &self) {
    if (env("CREW_SCOPE") != "0") {
        config::installAgentSkill(homePath());
        config::installAgyHook(homePath());
    }
    // $CREW_PROGRAM_CLAUDE, _AGY or _CODEX, when set, is a shell script run
    // in place of that agent: the tests use it, and it helps when debugging.
    std::map<std::string, Strings> programs;
    for (const char *agent : {"claude", "agy", "codex"}) {
        std::string name = std::string("CREW_PROGRAM_") + agent;
        for (char &c : name)
            c = char(c >= 'a' && c <= 'z' ? c - 'a' + 'A' : c);
        if (const std::string script = env(name.c_str()); !script.empty())
            programs[agent] = {"/bin/sh", "-c", script};
    }
    Daemon daemon(state, path, programs);
    daemon.setHookProgram(self);
    std::string error;
    if (!daemon.listen(&error)) {
        std::fprintf(stderr, "crewd: %s\n", error.c_str());
        // Another crewd got there first, which is fine.
        return 0;
    }
    Loop &loop = Loop::instance();
    // Nothing left to keep: nothing running and no window to show it.
    daemon.setIdleExit(60 * 1000);
    daemon.onIdle = [&loop] { loop.quit(0); };
    Timer waitForAgents;
    int64_t since = 0;
    daemon.onShutdown = [&] {
        // A moment for the agents to hear the hang-up; Terminal::stop kills
        // what's left after three seconds.
        since = nowMs();
        waitForAgents.setCallback([&] {
            if (!daemon.anyRunning() || nowMs() - since > 4000)
                loop.quit(0);
        });
        waitForAgents.start(100);
    };
    std::fprintf(stderr, "crewd %s: listening on %s (pid %d)\n", version, path.c_str(), int(::getpid()));
    return loop.run();
}

void usage(FILE *out) {
    std::fprintf(out,
                 "Usage: crewd [--stdio | --stop] [--socket PATH] [--state FOLDER]\n"
                 "       crewd --agents [OPTIONS]    Print JSON snapshot of all agents (local & remote).\n"
                 "       crewd --events [OPTIONS]    Stream live NDJSON agent state-change events.\n"
                 "       crewd --send AGENT MESSAGE  Ask another agent to do something.\n"
                 "       crewd --notify [OPTS] MSG   Send a push notification to desktop/phone.\n"
                 "       crewd --mcp                 Run the stdio MCP tool server for the Supervisor.\n"
                 "       crewd --observe             Print recent activity without terminal content.\n"
                 "       crewd --capture-prompt ID   Print a redacted prompt layout for tests.\n"
                 "       crewd --hook STATE [KIND]\n"
                 "       crewd --config <get|set|path|schema> [ARGS...]\n"
                 "Keeps Crew's agents running.\n\n"
                 "  --stdio          Relay stdin and stdout to crewd, starting it if needed.\n"
                 "  --stop           Stop every agent and crewd.\n"
                 "  --agents         List all agents across every connected Crew computer.\n"
                 "  --events         Subscribe to live state-change events across all agents.\n"
                 "  --hook STATE     Tell crewd what the agent in $CREW_SESSION is doing.\n"
                 "  --config CMD     Read or update Crew desktop/iOS configuration.\n"
                 "  --socket PATH    Where crewd listens.\n"
                 "  --state FOLDER   Where crewd keeps its agents.\n"
                 "  --version        Show crewd's version.\n");
}

} // namespace

int main(int argc, char *argv[]) {
    // A window or ssh that goes away mid-write shouldn't take crewd with it.
    ::signal(SIGPIPE, SIG_IGN);

    // Before anything else: it has to be quick.
    if (argc >= 3 && std::string(argv[1]) == "--hook")
        return hook(argv[2], argc >= 4 ? argv[3] : "");
    if (argc >= 2 && std::string(argv[1]) == "--hook-agy")
        return hookAgy();

    std::string socket = defaultSocketPath(), state = defaultStateDirectory();
    bool stdio = false, stopping = false, configMode = false, agentsMode = false, eventsMode = false, observe = false,
         sendMode = false, notifyMode = false, mcpMode = false;
    std::string capture;
    std::vector<std::string> subArgs;
    for (int i = 1; i < argc; ++i) {
        const std::string arg = argv[i];
        const auto value = [&](std::string *into) {
            if (i + 1 >= argc) {
                std::fprintf(stderr, "crewd: %s needs a value\n", arg.c_str());
                std::exit(2);
            }
            *into = argv[++i];
        };
        if (arg == "--config" || arg == "--agents" || arg == "--events" || arg == "--send" || arg == "--notify") {
            configMode = arg == "--config";
            agentsMode = arg == "--agents";
            eventsMode = arg == "--events";
            sendMode = arg == "--send";
            notifyMode = arg == "--notify";
            for (int j = i + 1; j < argc; ++j) {
                const std::string sub = argv[j];
                if (sub == "--socket" && j + 1 < argc) {
                    socket = argv[++j];
                } else if (startsWith(sub, "--socket=")) {
                    socket = sub.substr(9);
                } else if (configMode && sub == "--state" && j + 1 < argc) {
                    state = argv[++j];
                } else if (configMode && startsWith(sub, "--state=")) {
                    state = sub.substr(8);
                } else {
                    subArgs.push_back(sub);
                }
            }
            break;
        } else if (arg == "--capture-prompt") {
            value(&capture);
            if (capture.empty())
                return 2;
        } else if (arg == "--mcp") {
            mcpMode = true;
        } else if (arg == "--observe") {
            observe = true;
        } else if (arg == "--stdio") {
            stdio = true;
        } else if (arg == "--stop") {
            stopping = true;
        } else if (arg == "--socket") {
            value(&socket);
        } else if (startsWith(arg, "--socket=")) {
            socket = arg.substr(9);
        } else if (arg == "--state") {
            value(&state);
        } else if (startsWith(arg, "--state=")) {
            state = arg.substr(8);
        } else if (arg == "--version" || arg == "-v") {
            std::printf("crewd %s (protocol %d)\n", version, protocolVersion);
            return 0;
        } else if (arg == "--help" || arg == "-h") {
            usage(stdout);
            return 0;
        } else {
            std::fprintf(stderr, "crewd: unknown option %s\n", arg.c_str());
            usage(stderr);
            return 2;
        }
    }
    if (!capture.empty()) {
        Value reply;
        if (!oneShotRequest(socket, Value::map({{"t", "capture_prompt"}, {"id", capture}}), &reply) ||
            !reply["sample"].isMap()) {
            std::fprintf(stderr, "crewd: no capturable prompt for that session\n");
            return 1;
        }
        std::printf("%s\n", reply["sample"].toJson().c_str());
        return 0;
    }
    if (observe) {
        Value reply;
        if (!oneShotRequest(socket, Value::map({{"t", "observe"}}), &reply) ||
            reply["t"].toString() != "observations") {
            std::fprintf(stderr, "crewd: no observer available at %s\n", socket.c_str());
            return 1;
        }
        std::printf("%s\n", reply["sessions"].toJson().c_str());
        return 0;
    }
    if (configMode)
        return runConfigCli(socket, state, subArgs);
    if (agentsMode)
        return runAgentsCli(socket, subArgs);
    if (eventsMode)
        return runEventsCli(socket, subArgs);
    if (sendMode)
        return runSendCli(socket, subArgs);
    if (notifyMode)
        return runNotifyCli(socket, subArgs);
    if (mcpMode)
        return runMcpServer(socket);
    if (stdio)
        return relay(executablePath(argv[0]), socket, state);
    if (stopping)
        return stop(socket);
    return serve(socket, state, executablePath(argv[0]));
}
