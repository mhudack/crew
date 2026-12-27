#include "transcript.h"

#include "system.h"

#include <algorithm>
#include <fstream>
#include <set>

namespace crewd {
namespace {

constexpr size_t kMaxTextBytes = 16384;
constexpr size_t kMaxInputBytes = 2048;
constexpr size_t kMaxSummaryBytes = 140;

bool isSafeId(const std::string &id) {
    return !id.empty() && id.size() <= 128 && id != "." && id != ".."
        && id.find('/') == std::string::npos && id.find('\\') == std::string::npos
        && id.find('\0') == std::string::npos;
}

// Truncates UTF-8 safely without splitting a multi-byte sequence.
std::string truncateUtf8(const std::string &s, size_t maxBytes) {
    if (s.size() <= maxBytes)
        return s;
    if (maxBytes <= 3)
        return {};
    size_t cut = maxBytes - 3;
    // Back up past any UTF-8 continuation bytes (10xxxxxx).
    while (cut > 0 && (static_cast<unsigned char>(s[cut]) & 0xC0) == 0x80)
        --cut;
    return s.substr(0, cut) + "\xe2\x80\xa6";
}

std::string oneLine(const std::string &raw, size_t maxBytes = kMaxSummaryBytes) {
    std::string out;
    out.reserve(std::min(raw.size(), maxBytes));
    bool inSpace = true;
    for (char ch : raw) {
        if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n') {
            if (!inSpace) {
                out += ' ';
                inSpace = true;
            }
        } else {
            out += ch;
            inSpace = false;
        }
        if (out.size() > maxBytes + 8)
            break;
    }
    while (!out.empty() && out.back() == ' ')
        out.pop_back();
    return truncateUtf8(out, maxBytes);
}

std::string stripQuotes(std::string s) {
    s = trimmed(s);
    if (s.size() >= 2 && ((s.front() == '"' && s.back() == '"') || (s.front() == '\'' && s.back() == '\''))) {
        std::string inner = s.substr(1, s.size() - 2);
        // Unescape common JSON-encoded string escapes from Agy args values.
        std::string out;
        out.reserve(inner.size());
        for (size_t i = 0; i < inner.size(); ++i) {
            if (inner[i] == '\\' && i + 1 < inner.size()) {
                const char n = inner[++i];
                if (n == 'n') out += '\n';
                else if (n == 't') out += '\t';
                else if (n == 'r') out += '\r';
                else out += n;
            } else {
                out += inner[i];
            }
        }
        return out;
    }
    return s;
}

std::string baseName(const std::string &path) {
    std::string clean = stripQuotes(path);
    while (clean.size() > 1 && clean.back() == '/')
        clean.pop_back();
    const size_t slash = clean.rfind('/');
    return slash == std::string::npos ? clean : clean.substr(slash + 1);
}

// Encodes a working directory the way Claude Code names project folders
// (/home/dev/Code/crew -> -home-dev-Code-crew).
std::string encodeClaudeProjectDir(const std::string &dir) {
    std::string out;
    out.reserve(dir.size());
    for (char ch : dir) {
        if (ch == '/' || ch == '.' || ch == ' ')
            out += '-';
        else
            out += ch;
    }
    return out;
}

std::string findRolloutPath(const std::string &folder, const std::string &suffix, int depth) {
    if (depth > 6)
        return {};
    for (const std::string &name : listDirectory(folder)) {
        const std::string path = folder + "/" + name;
        if (startsWith(name, "rollout-") && endsWith(name, suffix))
            return path;
        if (isDirectory(path)) {
            const std::string nested = findRolloutPath(path, suffix, depth + 1);
            if (!nested.empty())
                return nested;
        }
    }
    return {};
}

std::string classifyTool(const std::string &name) {
    const std::string lo = lowercase(name);
    if (lo == "read" || lo == "read_file" || lo == "view_file" || lo == "view_file_outline"
        || lo == "view_code_item" || lo == "list_dir" || lo == "read_resource" || lo == "list_resources")
        return "read";
    if (lo == "edit" || lo == "write" || lo == "multiedit" || lo == "notebookedit"
        || lo == "edit_file" || lo == "write_file" || lo == "write_to_file"
        || lo == "replace_file_content" || lo == "multi_replace_file_content" || lo == "apply_patch")
        return "edit";
    if (lo == "bash" || lo == "run_command" || lo == "exec_command" || lo == "shell_command"
        || lo == "shell" || lo == "exec" || lo == "command_status" || lo == "send_command_input")
        return "command";
    if (lo == "grep" || lo == "glob" || lo == "grep_search" || lo == "find_by_name"
        || lo == "search_web" || lo == "websearch" || lo == "webfetch" || lo == "read_url_content")
        return "search";
    if (lo == "agent" || lo == "task" || lo == "invoke_subagent" || lo == "send_message"
        || lo == "swarm" || lo == "run_workflow" || lo == "ask_question" || lo == "askuserquestion")
        return "agent";
    return "other";
}

void extractPatchFiles(const std::string &patch, std::vector<std::string> *files) {
    size_t pos = 0;
    std::set<std::string> seen(files->begin(), files->end());
    while (pos < patch.size()) {
        size_t end = patch.find('\n', pos);
        if (end == std::string::npos)
            end = patch.size();
        const std::string line = trimmed(patch.substr(pos, end - pos));
        pos = end + 1;
        for (const char *prefix : {"*** Update File: ", "*** Add File: ", "*** Delete File: ", "*** Move to: "}) {
            if (startsWith(line, prefix)) {
                const std::string f = trimmed(line.substr(std::string(prefix).size()));
                if (!f.empty() && seen.insert(f).second)
                    files->push_back(f);
            }
        }
    }
}

void summarizeTool(const std::string &tool, const Value &args, const std::string &rawInput,
                   std::string *summaryOut, std::vector<std::string> *filesOut, std::string *inputOut) {
    const auto fieldStr = [&](const char *k) -> std::string {
        if (!args.isMap() || !args.contains(k))
            return {};
        const Value &v = args[k];
        if (v.isString())
            return stripQuotes(v.toString());
        return {};
    };

    // Collect referenced file paths.
    for (const char *k : {"file_path", "path", "Path", "TargetFile", "AbsolutePath", "notebook_path"}) {
        const std::string p = fieldStr(k);
        if (!p.empty() && std::find(filesOut->begin(), filesOut->end(), p) == filesOut->end())
            filesOut->push_back(p);
    }
    if (lowercase(tool) == "apply_patch") {
        const std::string patch = !rawInput.empty() ? rawInput : fieldStr("patch");
        extractPatchFiles(patch, filesOut);
    }

    // Choose crisp 1-line summary.
    std::string summary;
    for (const char *k : {"toolSummary", "description", "Description"}) {
        const std::string d = fieldStr(k);
        if (!d.empty()) {
            summary = oneLine(d);
            break;
        }
    }
    if (summary.empty()) {
        for (const char *k : {"command", "CommandLine", "cmd"}) {
            const std::string c = fieldStr(k);
            if (!c.empty()) {
                summary = oneLine(c);
                break;
            }
        }
    }
    if (summary.empty() && !filesOut->empty()) {
        summary = baseName(filesOut->front());
        if (filesOut->size() > 1)
            summary += " (+" + std::to_string(filesOut->size() - 1) + ")";
    }
    if (summary.empty() && args.isMap() && args.contains("questions") && args["questions"].isArray()
        && !args["questions"].list().empty()) {
        const Value &firstQ = args["questions"].at(0);
        if (firstQ.isMap() && firstQ["question"].isString()) {
            const std::string q = stripQuotes(firstQ["question"].toString());
            if (!q.empty())
                summary = oneLine(q);
        }
    }
    if (summary.empty()) {
        for (const char *k : {"pattern", "query", "Query", "url", "Url", "Role", "Prompt"}) {
            const std::string q = fieldStr(k);
            if (!q.empty()) {
                summary = oneLine(q);
                break;
            }
        }
    }
    if (summary.empty() && !rawInput.empty())
        summary = oneLine(rawInput);
    if (summary.empty())
        summary = tool;
    *summaryOut = summary;

    // Build compact input preview for expanding a tool card on tap.
    std::string preview;
    if (!rawInput.empty()) {
        preview = truncateUtf8(rawInput, kMaxInputBytes);
    } else if (args.isMap()) {
        for (const char *k : {"command", "CommandLine", "cmd"}) {
            const std::string c = fieldStr(k);
            if (!c.empty()) {
                preview = truncateUtf8(c, kMaxInputBytes);
                break;
            }
        }
        if (preview.empty()) {
            std::string lines;
            for (const auto &[k, v] : args.entries()) {
                // Skip huge file payloads so tool cards stay light on mobile.
                if (k == "content" || k == "Content" || k == "new_string" || k == "old_string"
                    || k == "Replacement" || k == "Target" || k == "Edits")
                    continue;
                std::string val = v.isString() ? stripQuotes(v.toString()) : v.toCompactJson();
                if (val.empty())
                    continue;
                if (!lines.empty())
                    lines += '\n';
                lines += k + ": " + oneLine(val, 240);
                if (lines.size() >= kMaxInputBytes)
                    break;
            }
            preview = truncateUtf8(lines, kMaxInputBytes);
        }
    }
    *inputOut = preview;
}

std::string extractClaudeTextBlocks(const Value &content) {
    if (content.isString())
        return content.toString();
    if (!content.isArray())
        return {};
    std::string out;
    for (const Value &b : content.list()) {
        if (b.isMap() && b["type"].toString() == "text") {
            const std::string &t = b["text"].toString();
            if (!t.empty()) {
                if (!out.empty())
                    out += "\n";
                out += t;
            }
        }
    }
    return out;
}

std::string cleanClaudeUserText(std::string text) {
    // Strip Supervisor injected [crew context] tail if present.
    const size_t ctxPos = text.find("\n\n[crew context]\n");
    if (ctxPos != std::string::npos)
        text = text.substr(0, ctxPos);
    text = trimmed(text);
    // Skip synthetic command/system wrappers Claude Code writes as user turns.
    if (startsWith(text, "<local-command-stdout>") || startsWith(text, "<local-command-caveat>")
        || startsWith(text, "<command-name>") || startsWith(text, "<system-reminder>"))
        return {};
    return text;
}

bool isCodexBoilerplateUserText(const std::string &text) {
    const std::string t = trimmed(text);
    return t.empty() || startsWith(t, "<environment_context>") || startsWith(t, "<permissions")
        || startsWith(t, "<user_instructions>") || startsWith(t, "<collaboration_mode>")
        || startsWith(t, "# AGENTS.md instructions");
}

bool isMediaExtension(const std::string &path) {
    const std::string lo = lowercase(path);
    return endsWith(lo, ".jpg") || endsWith(lo, ".jpeg") || endsWith(lo, ".png")
        || endsWith(lo, ".webp") || endsWith(lo, ".gif") || endsWith(lo, ".heic")
        || endsWith(lo, ".mp4") || endsWith(lo, ".mov") || endsWith(lo, ".webm")
        || endsWith(lo, ".m4v") || endsWith(lo, ".mkv");
}

bool isPastedImagePathToken(const std::string &rawToken, std::string *cleanOut) {
    std::string tok = rawToken;
    while (!tok.empty() && (tok.back() == ',' || tok.back() == ';'))
        tok.pop_back();
    if (tok.size() >= 2 && ((tok.front() == '\'' && tok.back() == '\'') || (tok.front() == '"' && tok.back() == '"')))
        tok = tok.substr(1, tok.size() - 2);
    if (tok.empty() || tok.front() != '/' || tok.find("/crew-paste-") == std::string::npos)
        return false;
    if (!isMediaExtension(tok))
        return false;
    *cleanOut = tok;
    return true;
}

void extractPastedImagePaths(std::string *text, std::vector<std::string> *images) {
    if (!text || text->empty())
        return;
    std::string rebuilt;
    size_t pos = 0;
    bool foundAny = false;
    while (pos <= text->size()) {
        size_t nl = text->find('\n', pos);
        const bool hasNl = nl != std::string::npos;
        if (!hasNl)
            nl = text->size();
        const std::string line = text->substr(pos, nl - pos);
        std::string cleanLine;
        size_t i = 0;
        bool lineHadPath = false;
        while (i < line.size()) {
            while (i < line.size() && (line[i] == ' ' || line[i] == '\t'))
                ++i;
            if (i >= line.size())
                break;
            size_t j = i;
            while (j < line.size() && line[j] != ' ' && line[j] != '\t')
                ++j;
            const std::string tok = line.substr(i, j - i);
            std::string path;
            if (isPastedImagePathToken(tok, &path)) {
                foundAny = true;
                lineHadPath = true;
                if (std::find(images->begin(), images->end(), path) == images->end())
                    images->push_back(path);
            } else {
                if (!cleanLine.empty())
                    cleanLine += ' ';
                cleanLine += tok;
            }
            i = j;
        }
        if (lineHadPath) {
            if (!cleanLine.empty()) {
                if (!rebuilt.empty())
                    rebuilt += '\n';
                rebuilt += cleanLine;
            }
        } else {
            if (!rebuilt.empty() || !line.empty()) {
                if (!rebuilt.empty())
                    rebuilt += '\n';
                rebuilt += line;
            }
        }
        if (!hasNl)
            break;
        pos = nl + 1;
    }
    if (foundAny)
        *text = trimmed(rebuilt);
}

std::string userDedupKey(const std::string &text, const std::vector<std::string> &images) {
    return text + "\x1f" + std::to_string(images.size());
}

std::string extractAgyUserText(const std::string &raw) {
    const std::string open = "<USER_REQUEST>";
    const std::string close = "</USER_REQUEST>";
    const size_t a = raw.find(open);
    if (a != std::string::npos) {
        const size_t start = a + open.size();
        const size_t b = raw.find(close, start);
        if (b != std::string::npos)
            return trimmed(raw.substr(start, b - start));
    }
    const size_t meta = raw.find("<ADDITIONAL_METADATA>");
    if (meta != std::string::npos)
        return trimmed(raw.substr(0, meta));
    return trimmed(raw);
}

std::string cleanAgyToolOutput(const std::string &raw) {
    // Strip leading "Created At: ...\nCompleted At: ...\n" timing lines.
    size_t pos = 0;
    while (pos < raw.size()) {
        size_t end = raw.find('\n', pos);
        if (end == std::string::npos)
            end = raw.size();
        const std::string line = raw.substr(pos, end - pos);
        if (startsWith(line, "Created At:") || startsWith(line, "Completed At:")
            || trimmed(line).empty()) {
            pos = end < raw.size() ? end + 1 : raw.size();
            continue;
        }
        break;
    }
    return trimmed(raw.substr(pos));
}

int64_t extractTimestampMs(const Value &obj) {
    for (const char *k : {"timestamp", "created_at"}) {
        if (obj.contains(k)) {
            const Value &v = obj[k];
            if (v.isString()) {
                const int64_t ms = parseIsoTime(v.toString());
                if (ms >= 0)
                    return ms;
            } else if (v.type() == Value::Int) {
                const int64_t n = v.toInt(-1);
                if (n > 0)
                    return n > 100000000000LL ? n : n * 1000;
            }
        }
    }
    return 0;
}

} // namespace

TranscriptStream::TranscriptStream(Config config) : m_config(std::move(config)) {
    m_source = m_config.agent;
    if (m_config.maxItems < 10)
        m_config.maxItems = 10;
    if (m_config.maxItems > 1000)
        m_config.maxItems = 1000;
}

void TranscriptStream::setConversation(const std::string &conversation) {
    if (m_config.conversation == conversation)
        return;
    m_config.conversation = conversation;
    // Force re-resolution on next poll so we pick up a newly discovered file.
    m_path.clear();
}

void TranscriptStream::setMaxItems(int maxItems) {
    const int clamped = std::clamp(maxItems, 10, 1000);
    if (clamped > m_config.maxItems)
        m_config.maxItems = clamped;
}

void TranscriptStream::resetState() {
    m_offset = 0;
    m_lastMtime = -1;
    m_lastSize = -1;
    m_seq = 0;
    m_lastUserText.clear();
    m_pendingAgyTools.clear();
    m_items.clear();
}

bool TranscriptStream::resolvePath() {
    if (!m_path.empty() && exists(m_path))
        return true;

    std::string found;
    if (m_config.agent == "claude") {
        const std::string cid = m_config.conversation.empty() ? m_config.terminalId : m_config.conversation;
        if (!isSafeId(cid))
            return false;
        std::string claudeHome = m_config.claudeHome;
        if (claudeHome.empty())
            claudeHome = env("CLAUDE_CONFIG_DIR");
        if (claudeHome.empty())
            claudeHome = m_config.homeDir + "/.claude";
        const std::string projectsDir = claudeHome + "/projects";
        // Fast path: encoded working directory.
        if (!m_config.directory.empty()) {
            const std::string direct = projectsDir + "/" + encodeClaudeProjectDir(m_config.directory) + "/" + cid + ".jsonl";
            if (exists(direct))
                found = direct;
        }
        // Fallback: scan projects/*/<cid>.jsonl (handles symlinks / canonical paths).
        if (found.empty() && isDirectory(projectsDir)) {
            for (const std::string &sub : listDirectory(projectsDir)) {
                const std::string candidate = projectsDir + "/" + sub + "/" + cid + ".jsonl";
                if (exists(candidate)) {
                    found = candidate;
                    break;
                }
            }
        }
    } else if (m_config.agent == "codex") {
        const std::string &cid = m_config.conversation;
        if (!isSafeId(cid))
            return false;
        const std::string suffix = cid + ".jsonl";
        for (const std::string &folder : m_config.codexFolders) {
            found = findRolloutPath(folder, suffix, 0);
            if (!found.empty())
                break;
        }
    } else if (m_config.agent == "agy") {
        const std::string &cid = m_config.conversation;
        if (!isSafeId(cid))
            return false;
        const std::string candidate = m_config.agyDataDir + "/brain/" + cid + "/.system_generated/logs/transcript.jsonl";
        if (exists(candidate))
            found = candidate;
    }

    if (found.empty())
        return false;
    if (found != m_path) {
        m_path = found;
        resetState();
    }
    return true;
}

TranscriptStream::PollResult TranscriptStream::poll() {
    PollResult res;
    res.source = m_source;

    const std::string prevPath = m_path;
    const bool hadAvailable = m_available;
    if (!resolvePath()) {
        m_available = false;
        res.available = false;
        res.changed = hadAvailable;
        res.reset = hadAvailable;
        return res;
    }

    const int64_t mtime = modifiedMs(m_path);
    const int64_t size = fileSize(m_path);
    if (size < 0 || mtime < 0) {
        m_available = false;
        res.available = false;
        res.changed = hadAvailable;
        res.reset = hadAvailable;
        return res;
    }

    bool reset = (!hadAvailable) || (m_path != prevPath);
    if (size < m_offset) {
        // File was truncated or replaced.
        resetState();
        reset = true;
    }
    m_available = true;
    res.available = true;

    if (!reset && mtime == m_lastMtime && size == m_lastSize)
        return res;

    m_lastMtime = mtime;
    m_lastSize = size;

    if (size > m_offset) {
        std::ifstream file(m_path, std::ios::binary);
        if (file) {
            file.seekg(static_cast<std::streamoff>(m_offset), std::ios::beg);
            const size_t toRead = static_cast<size_t>(size - m_offset);
            // Cap a single incremental chunk read to 16 MB; if larger, advance from tail on reset.
            constexpr size_t kMaxRead = 16 * 1024 * 1024;
            size_t actualRead = toRead;
            if (toRead > kMaxRead) {
                file.seekg(static_cast<std::streamoff>(size - int64_t(kMaxRead)), std::ios::beg);
                m_offset = size - int64_t(kMaxRead);
                actualRead = kMaxRead;
                // Skip first partial line when jumping into the middle of a giant file.
                std::string discard;
                std::getline(file, discard);
                m_offset += int64_t(discard.size()) + 1;
                actualRead = size > m_offset ? static_cast<size_t>(size - m_offset) : 0;
            }
            std::string chunk(actualRead, '\0');
            file.read(chunk.data(), static_cast<std::streamsize>(actualRead));
            const auto got = file.gcount();
            chunk.resize(got > 0 ? static_cast<size_t>(got) : 0);

            // Process only complete newline-terminated lines so half-written lines wait for next poll.
            const size_t lastNl = chunk.rfind('\n');
            if (lastNl != std::string::npos) {
                size_t pos = 0;
                while (pos <= lastNl) {
                    const size_t nl = chunk.find('\n', pos);
                    if (nl == std::string::npos || nl > lastNl)
                        break;
                    std::string line = chunk.substr(pos, nl - pos);
                    if (!line.empty() && line.back() == '\r')
                        line.pop_back();
                    if (!line.empty())
                        feedLine(line, &res.added);
                    pos = nl + 1;
                }
                m_offset += int64_t(lastNl + 1);
            }
        }
    }

    res.reset = reset;
    res.changed = reset || !res.added.empty();
    return res;
}

Value TranscriptStream::snapshotData(int limit) const {
    const int want = std::clamp(limit, 1, 1000);
    Value::List list;
    const size_t total = m_items.size();
    const size_t start = total > size_t(want) ? total - size_t(want) : 0;
    list.reserve(total - start);
    for (size_t i = start; i < total; ++i)
        list.push_back(m_items[i]);
    return Value::map({{"available", m_available}, {"source", m_source}, {"items", Value(std::move(list))}});
}

Value::List TranscriptStream::parseText(const std::string &agent, const std::string &text, int maxItems) {
    Config cfg;
    cfg.agent = agent;
    cfg.maxItems = maxItems;
    TranscriptStream stream(std::move(cfg));
    Value::List unused;
    size_t pos = 0;
    while (pos < text.size()) {
        size_t nl = text.find('\n', pos);
        if (nl == std::string::npos)
            nl = text.size();
        std::string line = text.substr(pos, nl - pos);
        if (!line.empty() && line.back() == '\r')
            line.pop_back();
        if (!line.empty())
            stream.feedLine(line, &unused);
        pos = nl + 1;
    }
    return Value::List(stream.m_items.begin(), stream.m_items.end());
}

void TranscriptStream::appendItem(Value item, Value::List *out) {
    if (!item.contains("id") || item["id"].toString().empty())
        item.insert("id", m_source + "-" + std::to_string(++m_seq));
    else
        ++m_seq;
    m_items.push_back(item);
    while (int(m_items.size()) > m_config.maxItems)
        m_items.pop_front();
    if (out)
        out->push_back(std::move(item));
}

void TranscriptStream::feedLine(const std::string &line, Value::List *out) {
    if (line.empty() || line.front() != '{')
        return;
    bool ok = false;
    const Value obj = Value::fromJson(line, &ok);
    if (!ok || !obj.isMap())
        return;
    if (m_source == "claude")
        parseClaude(obj, out);
    else if (m_source == "codex")
        parseCodex(obj, out);
    else if (m_source == "agy")
        parseAgy(obj, out);
}

void TranscriptStream::parseClaude(const Value &obj, Value::List *out) {
    if (obj["isSidechain"].toBool())
        return;
    const std::string &type = obj["type"].toString();
    if (type != "user" && type != "assistant")
        return;
    const Value &msg = obj["message"];
    if (!msg.isMap())
        return;
    const int64_t ts = extractTimestampMs(obj);
    const Value &content = msg["content"];

    if (type == "user") {
        if (content.isString()) {
            std::string text = cleanClaudeUserText(content.toString());
            std::vector<std::string> images;
            extractPastedImagePaths(&text, &images);
            if (!text.empty() || !images.empty()) {
                m_lastUserText = userDedupKey(text, images);
                Value item = Value::map({{"kind", "user"}, {"ts", ts}, {"text", truncateUtf8(text, kMaxTextBytes)}});
                if (!images.empty())
                    item.insert("images", Value::strings(images));
                appendItem(std::move(item), out);
            }
            return;
        }
        if (content.isArray()) {
            std::string userText;
            int imageCount = 0;
            for (const Value &b : content.list()) {
                if (!b.isMap())
                    continue;
                const std::string &bt = b["type"].toString();
                if (bt == "text") {
                    const std::string &t = b["text"].toString();
                    if (!t.empty()) {
                        if (!userText.empty())
                            userText += "\n";
                        userText += t;
                    }
                } else if (bt == "image") {
                    ++imageCount;
                } else if (bt == "tool_result") {
                    const std::string callId = b["tool_use_id"].toString();
                    const bool isErr = b["is_error"].toBool();
                    const std::string resultText = extractClaudeTextBlocks(b["content"]);
                    Value item = Value::map({{"kind", "tool_result"},
                                             {"ts", ts},
                                             {"call_id", callId},
                                             {"is_error", isErr},
                                             {"text", truncateUtf8(trimmed(resultText), kMaxTextBytes)}});
                    appendItem(std::move(item), out);
                }
            }
            std::string clean = cleanClaudeUserText(userText);
            std::vector<std::string> images;
            extractPastedImagePaths(&clean, &images);
            while (int(images.size()) < imageCount)
                images.push_back("image");
            if (!clean.empty() || !images.empty()) {
                m_lastUserText = userDedupKey(clean, images);
                Value item = Value::map({{"kind", "user"}, {"ts", ts}, {"text", truncateUtf8(clean, kMaxTextBytes)}});
                if (!images.empty())
                    item.insert("images", Value::strings(images));
                appendItem(std::move(item), out);
            }
        }
        return;
    }

    // type == "assistant"
    if (content.isString()) {
        const std::string text = trimmed(content.toString());
        if (!text.empty())
            appendItem(Value::map({{"kind", "assistant"}, {"ts", ts}, {"text", truncateUtf8(text, kMaxTextBytes)}}), out);
        return;
    }
    if (!content.isArray())
        return;
    for (const Value &b : content.list()) {
        if (!b.isMap())
            continue;
        const std::string &bt = b["type"].toString();
        if (bt == "thinking") {
            const std::string think = trimmed(b["thinking"].toString());
            if (!think.empty())
                appendItem(Value::map({{"kind", "thinking"}, {"ts", ts}, {"text", truncateUtf8(think, kMaxTextBytes)}}), out);
        } else if (bt == "text") {
            const std::string text = trimmed(b["text"].toString());
            if (!text.empty())
                appendItem(Value::map({{"kind", "assistant"}, {"ts", ts}, {"text", truncateUtf8(text, kMaxTextBytes)}}), out);
        } else if (bt == "tool_use") {
            const std::string tool = b["name"].toString();
            const std::string callId = b["id"].toString();
            std::string summary, inputPreview;
            std::vector<std::string> files;
            summarizeTool(tool, b["input"], {}, &summary, &files, &inputPreview);
            Value item = Value::map({{"kind", "tool_call"},
                                     {"ts", ts},
                                     {"call_id", callId},
                                     {"tool", tool},
                                     {"category", classifyTool(tool)},
                                     {"summary", summary},
                                     {"files", Value::strings(files)},
                                     {"input", inputPreview}});
            appendItem(std::move(item), out);
        }
    }
}

void TranscriptStream::parseCodex(const Value &obj, Value::List *out) {
    const std::string &type = obj["type"].toString();
    const Value &payload = obj["payload"];
    if (!payload.isMap())
        return;
    const int64_t ts = extractTimestampMs(obj);
    const std::string &pt = payload["type"].toString();

    if (type == "event_msg") {
        if (pt == "item_completed") {
            const Value &it = payload["item"];
            if (it.isMap() && it["type"].toString() == "UserMessage") {
                std::string text;
                std::vector<std::string> images;
                for (const Value &c : it["content"].list()) {
                    if (!c.isMap())
                        continue;
                    const std::string ct = lowercase(c["type"].toString());
                    if (c["text"].isString()) {
                        if (!text.empty())
                            text += "\n";
                        text += c["text"].toString();
                    } else if (ct == "local_image" || ct == "localimage" || ct == "image" || ct == "input_image") {
                        const std::string p = trimmed(c["path"].toString());
                        const std::string u = trimmed(c["image_url"].toString());
                        if (!p.empty())
                            images.push_back(p);
                        else if (!u.empty() && u.front() == '/')
                            images.push_back(u);
                        else
                            images.push_back("image");
                    }
                }
                text = trimmed(text);
                extractPastedImagePaths(&text, &images);
                const std::string key = userDedupKey(text, images);
                if ((!text.empty() || !images.empty()) && key != m_lastUserText) {
                    m_lastUserText = key;
                    Value item = Value::map({{"kind", "user"}, {"ts", ts}, {"text", truncateUtf8(text, kMaxTextBytes)}});
                    if (!images.empty())
                        item.insert("images", Value::strings(images));
                    appendItem(std::move(item), out);
                }
            }
        } else if (pt == "user_message") {
            std::string text = trimmed(payload["message"].toString());
            std::vector<std::string> images;
            extractPastedImagePaths(&text, &images);
            const std::string key = userDedupKey(text, images);
            if ((!text.empty() || !images.empty()) && key != m_lastUserText) {
                m_lastUserText = key;
                Value item = Value::map({{"kind", "user"}, {"ts", ts}, {"text", truncateUtf8(text, kMaxTextBytes)}});
                if (!images.empty())
                    item.insert("images", Value::strings(images));
                appendItem(std::move(item), out);
            }
        } else if (pt == "agent_reasoning") {
            const std::string text = trimmed(payload["text"].toString());
            if (!text.empty())
                appendItem(Value::map({{"kind", "thinking"}, {"ts", ts}, {"text", truncateUtf8(text, kMaxTextBytes)}}), out);
        } else if (pt == "turn_aborted") {
            const std::string reason = payload["reason"].toString();
            appendItem(Value::map({{"kind", "status"},
                             {"ts", ts},
                             {"text", reason.empty() ? "Interrupted" : ("Turn aborted: " + reason)}}),
                 out);
        } else if (pt == "task_complete" && payload["error"].isMap()) {
            const std::string err = trimmed(payload["error"]["message"].toString());
            if (!err.empty())
                appendItem(Value::map({{"kind", "status"}, {"ts", ts}, {"is_error", true},
                                 {"text", truncateUtf8(err, 512)}}),
                     out);
        }
        return;
    }

    if (type != "response_item")
        return;

    if (pt == "message") {
        const std::string &role = payload["role"].toString();
        if (role == "assistant") {
            std::string text;
            for (const Value &c : payload["content"].list()) {
                if (!c.isMap())
                    continue;
                const std::string &ct = c["type"].toString();
                if ((ct == "output_text" || ct == "text") && c["text"].isString()) {
                    if (!text.empty())
                        text += "\n";
                    text += c["text"].toString();
                }
            }
            text = trimmed(text);
            if (!text.empty())
                appendItem(Value::map({{"kind", "assistant"}, {"ts", ts}, {"text", truncateUtf8(text, kMaxTextBytes)}}), out);
        } else if (role == "user") {
            std::string text;
            std::vector<std::string> images;
            for (const Value &c : payload["content"].list()) {
                if (!c.isMap())
                    continue;
                const std::string ct = lowercase(c["type"].toString());
                if ((ct == "input_text" || ct == "text") && c["text"].isString()) {
                    if (!text.empty())
                        text += "\n";
                    text += c["text"].toString();
                } else if (ct == "input_image" || ct == "local_image" || ct == "localimage" || ct == "image") {
                    const std::string p = trimmed(c["path"].toString());
                    const std::string u = trimmed(c["image_url"].toString());
                    if (!p.empty())
                        images.push_back(p);
                    else if (!u.empty() && u.front() == '/')
                        images.push_back(u);
                    else
                        images.push_back("image");
                }
            }
            text = trimmed(text);
            extractPastedImagePaths(&text, &images);
            const std::string key = userDedupKey(text, images);
            const bool hasContent = !images.empty() || !isCodexBoilerplateUserText(text);
            if (hasContent && key != m_lastUserText) {
                m_lastUserText = key;
                Value item = Value::map({{"kind", "user"}, {"ts", ts}, {"text", truncateUtf8(text, kMaxTextBytes)}});
                if (!images.empty())
                    item.insert("images", Value::strings(images));
                appendItem(std::move(item), out);
            }
        }
    } else if (pt == "reasoning") {
        std::string text;
        for (const Value &s : payload["summary"].list()) {
            if (s.isMap() && s["text"].isString()) {
                if (!text.empty())
                    text += "\n";
                text += s["text"].toString();
            }
        }
        text = trimmed(text);
        if (!text.empty())
            appendItem(Value::map({{"kind", "thinking"}, {"ts", ts}, {"text", truncateUtf8(text, kMaxTextBytes)}}), out);
    } else if (pt == "function_call" || pt == "custom_tool_call") {
        const std::string tool = payload["name"].toString();
        const std::string callId = payload["call_id"].toString();
        Value parsedArgs;
        std::string rawInput;
        if (pt == "function_call") {
            rawInput = payload["arguments"].toString();
            bool ok = false;
            const Value v = Value::fromJson(rawInput, &ok);
            if (ok && v.isMap()) {
                parsedArgs = v;
                rawInput.clear();
            }
        } else {
            rawInput = payload["input"].toString();
        }
        std::string summary, inputPreview;
        std::vector<std::string> files;
        summarizeTool(tool, parsedArgs, rawInput, &summary, &files, &inputPreview);
        appendItem(Value::map({{"kind", "tool_call"},
                         {"ts", ts},
                         {"call_id", callId},
                         {"tool", tool},
                         {"category", classifyTool(tool)},
                         {"summary", summary},
                         {"files", Value::strings(files)},
                         {"input", inputPreview}}),
             out);
    } else if (pt == "function_call_output" || pt == "custom_tool_call_output") {
        const std::string callId = payload["call_id"].toString();
        std::string output;
        const Value &raw = payload["output"];
        if (raw.isString()) {
            output = raw.toString();
        } else if (raw.isArray()) {
            for (const Value &c : raw.list()) {
                if (c.isMap() && c["text"].isString()) {
                    if (!output.empty())
                        output += "\n";
                    output += c["text"].toString();
                }
            }
        }
        const std::string clean = trimmed(output);
        const bool isErr = startsWith(clean, "Error:")
            || (clean.find("Process exited with code ") != std::string::npos
                && clean.find("Process exited with code 0") == std::string::npos);
        appendItem(Value::map({{"kind", "tool_result"},
                         {"ts", ts},
                         {"call_id", callId},
                         {"is_error", isErr},
                         {"text", truncateUtf8(clean, kMaxTextBytes)}}),
             out);
    }
}

void TranscriptStream::parseAgy(const Value &obj, Value::List *out) {
    const std::string &type = obj["type"].toString();
    const int64_t ts = extractTimestampMs(obj);
    const int64_t stepIdx = obj["step_index"].toInt(0);

    if (type == "USER_INPUT") {
        std::string text = extractAgyUserText(obj["content"].toString());
        std::vector<std::string> images;
        if (obj["media"].isArray()) {
            for (const Value &m : obj["media"].list()) {
                if (!m.isMap())
                    continue;
                const std::string mime = lowercase(m["mime_type"].toString());
                const std::string uri = trimmed(m["uri"].toString());
                if (startsWith(mime, "image/") || startsWith(mime, "video/") || (mime.empty() && isMediaExtension(uri)))
                    images.push_back(uri.empty() ? "image" : uri);
            }
        }
        extractPastedImagePaths(&text, &images);
        if (!text.empty() || !images.empty()) {
            m_pendingAgyTools.clear();
            m_lastUserText = userDedupKey(text, images);
            Value item = Value::map({{"kind", "user"}, {"ts", ts}, {"text", truncateUtf8(text, kMaxTextBytes)}});
            if (!images.empty())
                item.insert("images", Value::strings(images));
            appendItem(std::move(item), out);
        }
        return;
    }

    if (type == "PLANNER_RESPONSE") {
        const std::string think = trimmed(obj["thinking"].toString());
        if (!think.empty())
            appendItem(Value::map({{"kind", "thinking"}, {"ts", ts}, {"text", truncateUtf8(think, kMaxTextBytes)}}), out);

        const std::string text = trimmed(obj["content"].toString());
        if (!text.empty())
            appendItem(Value::map({{"kind", "assistant"}, {"ts", ts}, {"text", truncateUtf8(text, kMaxTextBytes)}}), out);

        const Value &calls = obj["tool_calls"];
        if (calls.isArray()) {
            int idx = 0;
            for (const Value &tc : calls.list()) {
                if (!tc.isMap())
                    continue;
                const std::string tool = tc["name"].toString();
                const std::string callId = "agy-" + std::to_string(stepIdx) + "-" + std::to_string(idx++);
                std::string summary, inputPreview;
                std::vector<std::string> files;
                summarizeTool(tool, tc["args"], {}, &summary, &files, &inputPreview);
                m_pendingAgyTools.emplace_back(callId, tool);
                if (m_pendingAgyTools.size() > 64)
                    m_pendingAgyTools.pop_front();
                appendItem(Value::map({{"kind", "tool_call"},
                                 {"ts", ts},
                                 {"call_id", callId},
                                 {"tool", tool},
                                 {"category", classifyTool(tool)},
                                 {"summary", summary},
                                 {"files", Value::strings(files)},
                                 {"input", inputPreview}}),
                     out);
            }
        }
        return;
    }

    if (type == "GENERIC") {
        std::string callId, tool;
        if (!m_pendingAgyTools.empty()) {
            callId = m_pendingAgyTools.front().first;
            tool = m_pendingAgyTools.front().second;
            m_pendingAgyTools.pop_front();
        }
        const std::string err = trimmed(obj["error"].toString());
        const bool hasExit = obj.contains("exit_code");
        const int64_t exitCode = hasExit ? obj["exit_code"].toInt(0) : 0;
        const bool isErr = !err.empty() || obj["status"].toString() == "ERROR" || (hasExit && exitCode != 0);
        std::string output = cleanAgyToolOutput(obj["content"].toString());
        if (output.empty() && !err.empty())
            output = err;
        Value item = Value::map({{"kind", "tool_result"},
                                 {"ts", ts},
                                 {"call_id", callId},
                                 {"tool", tool},
                                 {"is_error", isErr},
                                 {"text", truncateUtf8(output, kMaxTextBytes)}});
        appendItem(std::move(item), out);
        return;
    }

    if (type == "CHECKPOINT") {
        appendItem(Value::map({{"kind", "status"}, {"ts", ts}, {"text", "Context compacted"}}), out);
    }
}

} // namespace crewd
