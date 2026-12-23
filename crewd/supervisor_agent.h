#pragma once

#include <deque>
#include <functional>
#include <memory>
#include <string>
#include <vector>

#include "loop.h"
#include "value.h"

namespace crewd {

// Headless CLI Supervisor runner on the primary crewd.
// Drives Claude Code (`claude`), Antigravity (`agy`), or Codex (`codex`)
// without a terminal, with full native CLI tools plus Crew's fleet tools via
// `crewd --mcp`, reading user turns from the shared stream and streaming
// replies/actions back.
class SupervisorAgent {
public:
    struct Config {
        bool primary = false;
        std::string agent = "claude"; // claude, codex, agy
        std::string model;
    };

    struct ImageAttachment {
        std::string path;
        std::string mime;
    };

    using PostFn = std::function<void(const Value &entries)>;
    using StatusFn = std::function<void(const Value &status)>;
    using ContextFn = std::function<std::string()>;
    using NameResolverFn = std::function<std::string(const std::string &)>;

    SupervisorAgent(const std::string &stateDirectory,
                    const std::string &socketPath,
                    const std::string &crewdProgram,
                    const std::string &hostName,
                    PostFn postToStream,
                    StatusFn onStatusChanged,
                    ContextFn turnContext = {},
                    NameResolverFn resolveName = {});
    ~SupervisorAgent();
    SupervisorAgent(const SupervisorAgent &) = delete;
    SupervisorAgent &operator=(const SupervisorAgent &) = delete;

    // Updates whether this crewd is the primary Supervisor and which CLI/model runs it.
    void configure(const Config &config);
    const Config &config() const { return m_config; }

    // Current status payload (`supervisor_status` frame without `t`).
    Value status() const;

    // Called by Daemon::postToStream when a new user post (`kind == "you"`) arrives.
    void onUserPost(const std::string &turnKey, const std::string &text, int64_t at) {
        onUserPost(turnKey, text, {}, at);
    }
    void onUserPost(const std::string &turnKey,
                    const std::string &text,
                    const std::vector<ImageAttachment> &images,
                    int64_t at);

    // Resets conversation memory (e.g. on `stream_clear`).
    void resetConversation();

    // Stops any running headless CLI process cleanly.
    void stop();
    void setCrewdProgram(const std::string &path) { m_crewdProgram = path; }

    // Test override: run `command` instead of resolving claude/codex/agy on PATH.
    void setProgramOverride(const std::string &agent, const std::vector<std::string> &command);

private:
    struct Turn {
        std::string key;
        std::string text;
        std::vector<ImageAttachment> images;
        int64_t at = 0;
    };

    void loadState();
    void saveState();
    void setState(const std::string &state, const std::string &error = {});
    void pumpQueue();
    void startTurn(const Turn &turn);
    void launchSingleShotTurn();
    bool ensureProcess(std::string *error);
    bool spawnProcess(const std::vector<std::string> &argv, std::string *error);
    void writeMcpConfigs();
    std::string resolveExecutable(const std::string &cli) const;
    std::vector<std::string> buildArgv(const Turn *singleShotTurn) const;
    std::string systemPrompt() const;
    std::string formatUserTurn(const Turn &turn) const;
    Value formatPersistentContent(const Turn &turn) const;
    std::string summarizeTool(const std::string &rawName, const Value &input) const;

    void onStdoutReadable();
    void onStderrReadable();
    void onStdinWritable();
    void handleOutputLine(const std::string &line);
    void handleClaudeAgyEvent(const Value &ev);
    void handleCodexEvent(const Value &ev);
    void handleChildExited();
    void cleanupProcess();

    void emitReplyUpdate(const std::string &text, const std::string &status);
    void emitAction(const std::string &summary);
    void finishActiveTurn(const std::string &finalText, const std::string &status);
    bool retryWithoutResumeIfMissing(const std::string &errorText);
    bool retryOnActiveWriter(const std::string &errorText);

    std::string m_stateDirectory;
    std::string m_stateFile;
    std::string m_mcpConfigFile;
    std::string m_agySettingsFile;
    std::string m_workDir;
    std::string m_socketPath;
    std::string m_crewdProgram;
    std::string m_hostName;
    PostFn m_post;
    StatusFn m_onStatus;
    ContextFn m_turnContext;
    NameResolverFn m_resolveName;

    Config m_config;
    std::string m_conversationId;
    std::string m_state = "off"; // off, idle, thinking, error
    std::string m_error;

    std::deque<Turn> m_queue;
    bool m_hasActiveTurn = false;
    Turn m_activeTurn;
    std::string m_activeReplyText;
    int m_activeReplyRank = 0;
    int m_activeActionSeq = 0;
    bool m_activeReplyPosted = false;
    bool m_retriedWithoutResume = false;
    int m_activeWriterRetries = 0;

    pid_t m_pid = -1;
    int m_stdinFd = -1;
    int m_stdoutFd = -1;
    int m_stderrFd = -1;
    Loop::Id m_stdinWatch = 0;
    Loop::Id m_stdoutWatch = 0;
    Loop::Id m_stderrWatch = 0;
    std::string m_stdinBuf;
    std::string m_stdoutBuf;
    std::string m_stderrBuf;
    bool m_persistent = false;
    Timer m_turnTimeout;
    Timer m_codexExitWait;
    Timer m_retryTimer;

    std::map<std::string, std::vector<std::string>> m_programOverrides;
    std::shared_ptr<bool> m_alive = std::make_shared<bool>(true);
};

} // namespace crewd
