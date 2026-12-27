#pragma once

#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <set>
#include <string>
#include <vector>

#include "loop.h"
#include "supervisor_agent.h"
#include "terminal.h"
#include "transcript.h"
#include "value.h"

namespace crewd {

using Strings = std::vector<std::string>;

// crewd: the agents' terminals, kept running whether or not a window is open,
// and the list of them it remembers between runs. Windows connect to it, on
// this computer or over ssh, see the agents, and watch the ones they show.
class Daemon {
public:
    // Tests give a temp state folder and socket, and a fake program in place
    // of each agent; normally each agent runs in the user's login shell, so
    // it finds the same PATH a terminal would.
    Daemon(const std::string &stateDirectory, const std::string &socketPath,
           std::map<std::string, Strings> programs = {});
    ~Daemon();
    Daemon(const Daemon &) = delete;
    Daemon &operator=(const Daemon &) = delete;

    // Listens on the socket. False, with what's wrong, when it can't, or when
    // another crewd already does.
    bool listen(std::string *error = nullptr);
    const std::string &socketPath() const { return m_socketPath; }
    // Persistent random UUID identifying this computer's crewd.
    const std::string &id() const { return m_id; }

    // crewd's own program, which Claude Code's hooks run as `crewd --hook`
    // to say what the agent is doing. Without it, they aren't set up.
    void setHookProgram(const std::string &path) {
        m_hookProgram = path;
        if (m_supervisor)
            m_supervisor->setCrewdProgram(path);
    }
    SupervisorAgent *supervisor() const { return m_supervisor.get(); }

    // What windows are told about an agent.
    Value meta(const Terminal *terminal) const;

    // Quit by itself once nothing is running and no window has been
    // connected for this long; 0, the default, never does.
    void setIdleExit(int ms);
    // Nothing is running and no window is connected: time to go.
    std::function<void()> onIdle;
    // A window asked crewd to stop its agents and quit.
    std::function<void()> onShutdown;

    const std::vector<Terminal *> &terminals() const { return m_terminals; }
    Terminal *terminal(int index) const;
    const Strings &recentDirectories() const { return m_recent; }

    // Starts an agent in a folder. Returns the new agent, or null with what's
    // wrong in `problem` ({code, arg}).
    Terminal *create(const std::string &agent, const std::string &directory, const std::string &name,
                     bool skipPermissions, Value *problem = nullptr);
    void close(Terminal *terminal);
    void restart(Terminal *terminal);
    void move(Terminal *terminal, int to);
    void stopAll();
    bool anyRunning() const;

    Strings commandFor(const Terminal *terminal) const;
    static bool knownAgent(const std::string &agent);
    // The --settings Claude Code agents run with, for crewd's hooks.
    static std::string claudeHookSettings();
    // Codex picks its own conversation id once something has been said.
    // crewd finds it in Codex's session files: the first one that starts in
    // the agent's folder after the agent did, and that no other agent has.
    // It runs every couple of seconds while a Codex agent has none yet.
    void findCodexConversations();
    // Fallback for Antigravity (`agy`) when hooks aren't active: scans
    // history.jsonl for a new conversation in the agent's folder.
    void findAgyConversations();

    // Paths as the user writes them: ~ for home, this computer's home.
    std::string displayPath(const std::string &path) const;
    std::string expandPath(const std::string &path) const;
    // The folders a partly typed path could go on to, for Tab in the dialog.
    Strings completions(const std::string &partial) const;

private:
    // What one window hasn't yet seen of one terminal it watches.
    struct Watch {
        std::set<int> rows;
        Value::List lines;
        // Too much scrollback went by to send it a line at a time.
        bool resync = false;
        bool cursor = false;
        bool size = false;
        bool empty() const { return rows.empty() && lines.empty() && !resync && !cursor && !size; }
    };
    struct ActiveUpload {
        int fd = -1;
        std::string path;
        std::string terminalId;
        size_t written = 0;
    };
    struct Client {
        int fd = -1;
        Loop::Id watch = 0;
        std::string in, out;
        bool greeted = false;
        bool handlesConfig = false;
        bool handlesFleet = false;
        // A window that resolves `crewd --send` across every computer.
        bool handlesMessages = false;
        // A window or phone that resolves fleet actions (`peek`, `answer`,
        // `start`, `close`, `restart`, `rename`) across every computer.
        bool handlesActions = false;
        // A window or phone showing the Supervisor's stream from here.
        bool handlesStream = false;
        bool subscribedEvents = false;
        bool awaitingFleetSnapshot = false;
        bool gone = false;
        int64_t lastReceivedMs = 0;
        bool unresponsive = false;
        std::map<Terminal *, Watch> watching;
        std::map<Terminal *, int> transcriptWatches;
        std::map<std::string, ActiveUpload> uploads;
        Terminal *viewing = nullptr;
    };
    // A message from one agent to another, waiting for the person to approve
    // it, or for the agent it's for to be idle.
    struct AgentMessage {
        std::string id;
        Value from; // {id, name, computer}
        std::string to;
        std::string text;
        int64_t created = 0;
        bool approved = false;
        // Why it needs approval even when approval is off: "many" (the sender
        // sent a lot lately) or "unprompted" (the agent runs without
        // permission prompts).
        std::string reason;
    };
    struct PendingRelay {
        Client *requester = nullptr;
        Value requestId;
        Client *handler = nullptr;
        Value payload;
        std::set<Client *> tried;
        std::unique_ptr<Timer> timeout;
    };
    struct PendingAction {
        std::string id;
        Value request;
        Value decisionEntry;
        int64_t created = 0;
    };
    struct PendingActionRelay {
        Client *requester = nullptr;
        Value requestId;
        Client *handler = nullptr;
        Value originalRequest;
        bool confirmed = false;
        std::string approvalActionId;
        Value decisionEntry;
        std::set<Client *> tried;
        std::unique_ptr<Timer> timeout;
    };

    void accept();
    void serve(int fd);
    void readFrom(Client *client);
    void writeTo(Client *client);
    void send(Client *client, const Value &message);
    // Drops the client once the current callback is done with it.
    void drop(Client *client);

    Terminal *add(const std::string &id, const std::string &agent, const std::string &directory,
                  const std::string &name, bool skipPermissions);
    Terminal *byId(const std::string &id) const;
    Client *pickRelayClient(bool Client::*capability, const std::set<Client *> *exclude = nullptr,
                            Client *preferred = nullptr) const;
    void markClientUnresponsive(Client *client);
    bool isLocalComputerSpec(const std::string &computer) const;
    void handle(Client *client, const Value &message);
    void agentSend(Client *client, const Value &message);
    void dispatchSendRelay(int64_t id);
    void handleNotify(Client *client, const Value &message);
    bool postNotifyToHub(const Value &notification);
    void finishSend(int64_t id, const Value &result);
    Terminal *findAgent(const std::string &spec, const Terminal *except, std::string *problem) const;
    // Queues a message for `target`; returns {ok, id, status, to}.
    Value enqueueMessage(const Value &from, Terminal *target, const std::string &text);
    void approveMessage(const std::string &id, bool ok);
    void handleFleetAction(Client *client, const Value &message);
    Client *findActionHandler(Client *preferred, const std::set<Client *> *exclude = nullptr) const;
    void dispatchActionRelay(int64_t relayId, Client *preferred = nullptr);
    void finishFleetAction(int64_t relayId, const Value &result);
    Value executeLocalAction(const Value &message, bool confirmed);
    Value queueActionApproval(const Value &request, const Value &checkResult);
    void approveAction(Client *approver, const std::string &id, bool ok);
    void deliverMessages();
    Value messageList() const;
    void broadcastMessages();
    // The Supervisor's stream, kept here when this is the primary computer:
    // what was said, what agents did, and decisions with how they ended.
    void postToStream(Client *client, const Value &entries);
    void clearStream();
    void broadcastStream(const Value &entries, bool reset);
    void broadcastSupervisorStatus();
    void loadStream();
    void saveStream();
    Value pendingDecisions() const;
    Value streamTail(int limit) const;
    std::string buildSupervisorContext() const;
    std::string resolveAgentDisplayName(const std::string &spec) const;
    void handleConfigRequest(Client *client, const Value &message);
    void dispatchConfigRelay(int64_t relayId);
    Value handleLocalConfig(const Value &message);
    void handleFleetList(Client *client, const Value &message);
    void dispatchFleetRelay(int64_t relayId);
    void handleEventsSub(Client *client);
    void handleFleetResponse(Client *client, const Value &message);
    void handleFleetSnapshot(Client *client, const Value &message);
    void handleFleetEvent(Client *client, const Value &message);
    void syncFleetWatch(bool forceLocalSnapshot = false);
    bool hasEventSubscribers() const;
    Value localAgentInfo(const Terminal *terminal) const;
    Value localFleetAgents() const;
    Value localComputers() const;
    void syncLocalEvents(bool sendSnapshots);
    void input(Terminal *terminal, const Value &message);
    void stateChanged(Terminal *terminal);

    Value list() const;
    void broadcast(const Value &message);
    void broadcastList();
    void broadcastMeta(const Terminal *terminal);
    Value snapshot(const Terminal *terminal) const;
    // Marks what changed for every window watching the terminal, and sends
    // it at the next frame.
    void touch(Terminal *terminal, const std::function<void(Watch &)> &change);
    void line(Terminal *terminal, const Value &what);
    void flush();
    void checkIdle();
    void watchTranscript(Client *client, Terminal *terminal, int limit);
    void unwatchTranscript(Client *client, Terminal *terminal);
    void pruneTranscripts();
    void pollTranscripts();
    void updateTranscriptConversation(Terminal *terminal);
    std::string claudeHomeDir() const;

    void loadId();
    void load();
    void save();
    void saveLater();
    void remember(const std::string &directory);
    void recordConversation(Terminal *terminal, const std::string &conversation);
    Strings codexSessionFolders() const;
    bool codexConversationExists(const std::string &id) const;
    std::string agyDataDir() const;
    bool agyConversationExists(const std::string &id) const;

    std::string m_stateDirectory;
    std::string m_stateFile;
    std::string m_idFile;
    std::string m_id;
    std::string m_socketPath;
    std::string m_hookProgram;
    std::vector<AgentMessage> m_messages;
    std::vector<PendingAction> m_pendingActions;
    std::string m_streamFile;
    std::vector<Value> m_stream;
    Timer m_saveStream;
    std::unique_ptr<SupervisorAgent> m_supervisor;
    std::map<int64_t, PendingRelay> m_pendingSends;
    std::map<int64_t, PendingActionRelay> m_pendingActionRelays;
    // When each sender's recent messages were sent, for the loop guard.
    std::map<std::string, std::deque<int64_t>> m_recentSends;
    // Recent push notifications per sender and overall, for spam protection.
    std::map<std::string, std::deque<int64_t>> m_recentNotifies;
    std::deque<int64_t> m_recentNotifiesAll;
    bool m_askBeforeMessages = true;
    Timer m_deliver;
    std::map<std::string, Strings> m_programs;
    int m_listenFd = -1;
    Loop::Id m_listenWatch = 0;
    int m_lockFd = -1;
    std::vector<std::unique_ptr<Client>> m_clients;
    std::map<int64_t, PendingRelay> m_pendingConfig;
    std::map<int64_t, PendingRelay> m_pendingFleet;
    int64_t m_nextRelay = 0;
    Client *m_fleetProvider = nullptr;
    bool m_hasFleetCache = false;
    Value::List m_fleetCache;
    bool m_localTrackingActive = false;
    std::map<std::string, Value> m_localTracked;
    std::vector<Terminal *> m_terminals;
    // Closed, and gone once their processes have had a moment to hear it.
    std::vector<std::unique_ptr<Terminal>> m_closing;
    std::set<Terminal *> m_restartPending;
    Strings m_recent;
    Timer m_saveLater;
    Timer m_frame;
    // When updates last went out, so a change after a quiet spell goes at once.
    Loop::Clock::time_point m_flushed;
    Timer m_idle;
    int m_idleMs = 0;
    std::map<Terminal *, int64_t> m_codexStarted;
    Timer m_codexWatch;
    mutable Strings m_codexFolders;
    std::map<Terminal *, int64_t> m_agyStarted;
    Timer m_agyWatch;
    int64_t m_agyHistoryMtime = -1;
    int64_t m_agyHistorySize = -1;
    std::map<Terminal *, std::unique_ptr<TranscriptStream>> m_transcripts;
    Timer m_transcriptPoll;
    mutable bool m_claudeHomeResolved = false;
    mutable std::string m_claudeHome;
    // For what the loop calls later, to tell whether crewd is still here.
    std::shared_ptr<bool> m_alive = std::make_shared<bool>(true);
};

} // namespace crewd
