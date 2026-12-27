import Foundation

/// One normalized event from an agent's structured transcript (Claude Code,
/// Codex, or Antigravity), streamed by `crewd`.
public struct TranscriptItem: Identifiable, Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case user
        case assistant
        case thinking
        case toolCall = "tool_call"
        case toolResult = "tool_result"
        case status
    }

    public enum ToolCategory: String, Equatable, Sendable {
        case read
        case edit
        case command
        case search
        case agent
        case other
    }

    public var id: String
    public var kind: Kind
    public var timestamp: Date?
    public var text: String
    public var tool: String
    public var callID: String
    public var summary: String
    public var category: ToolCategory
    public var files: [String]
    public var images: [String]
    public var input: String
    public var isError: Bool

    public init(
        id: String,
        kind: Kind,
        timestamp: Date? = nil,
        text: String = "",
        tool: String = "",
        callID: String = "",
        summary: String = "",
        category: ToolCategory = .other,
        files: [String] = [],
        images: [String] = [],
        input: String = "",
        isError: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.timestamp = timestamp
        self.text = text
        self.tool = tool
        self.callID = callID
        self.summary = summary
        self.category = category
        self.files = files
        self.images = images
        self.input = input
        self.isError = isError
    }

    init?(_ cbor: CBOR) {
        guard let kind = Kind(rawValue: cbor["kind"].string) else { return nil }
        let id = cbor["id"].string
        guard !id.isEmpty else { return nil }
        let tsMs = cbor["ts"].intValue
        self.id = id
        self.kind = kind
        self.timestamp = tsMs > 0 ? Date(timeIntervalSince1970: Double(tsMs) / 1000.0) : nil
        self.text = cbor["text"].string
        self.tool = cbor["tool"].string
        self.callID = cbor["call_id"].string
        self.summary = cbor["summary"].string
        self.category = ToolCategory(rawValue: cbor["category"].string) ?? .other
        self.files = cbor["files"].array.map(\.string).filter { !$0.isEmpty }
        self.images = cbor["images"].array.map(\.string).filter { !$0.isEmpty }
        self.input = cbor["input"].string
        self.isError = cbor["is_error"].bool
    }
}

/// Live transcript buffer for one agent session.
public struct TranscriptState: Equatable, Sendable {
    public var loaded: Bool
    public var available: Bool
    public var source: String
    public var items: [TranscriptItem]

    public init(loaded: Bool = false, available: Bool = false, source: String = "", items: [TranscriptItem] = []) {
        self.loaded = loaded
        self.available = available
        self.source = source
        self.items = items
    }

    public mutating func applySnapshot(_ message: CBOR) {
        loaded = true
        available = message["available"].bool
        source = message["source"].string
        items = message["items"].array.compactMap(TranscriptItem.init)
    }

    public mutating func applyAppend(_ message: CBOR, maxItems: Int = 500) {
        let added = message["items"].array.compactMap(TranscriptItem.init)
        guard !added.isEmpty else { return }
        loaded = true
        available = true
        var seen = Set(items.map(\.id))
        for item in added where seen.insert(item.id).inserted {
            items.append(item)
        }
        if items.count > maxItems {
            items.removeFirst(items.count - maxItems)
        }
    }
}

/// A paired tool call and its result (if completed).
public struct ToolExecution: Identifiable, Equatable, Sendable {
    public var id: String
    public var tool: String
    public var summary: String
    public var category: TranscriptItem.ToolCategory
    public var files: [String]
    public var input: String
    public var output: String
    public var isComplete: Bool
    public var isError: Bool
    public var timestamp: Date?

    public init(
        id: String,
        tool: String,
        summary: String,
        category: TranscriptItem.ToolCategory,
        files: [String] = [],
        input: String = "",
        output: String = "",
        isComplete: Bool = false,
        isError: Bool = false,
        timestamp: Date? = nil
    ) {
        self.id = id
        self.tool = tool
        self.summary = summary
        self.category = category
        self.files = files
        self.input = input
        self.output = output
        self.isComplete = isComplete
        self.isError = isError
        self.timestamp = timestamp
    }

    public var displayTitle: String {
        summary.isEmpty ? tool : summary
    }
}

/// One intermediate step inside a turn (thinking, tool execution, commentary, or status).
public enum TurnStep: Identifiable, Equatable, Sendable {
    case thinking(id: String, text: String, timestamp: Date?)
    case tool(ToolExecution)
    case commentary(id: String, text: String, timestamp: Date?)
    case status(id: String, text: String, isError: Bool, timestamp: Date?)

    public var id: String {
        switch self {
        case .thinking(let id, _, _): return id
        case .tool(let exec): return exec.id
        case .commentary(let id, _, _): return id
        case .status(let id, _, _, _): return id
        }
    }
}

/// One user prompt and the agent's resulting work + final reply.
/// Shared by both the Claude-style Chat view and Codex-style Turns view.
public struct TranscriptTurn: Identifiable, Equatable, Sendable {
    public var id: String
    public var userPrompt: String?
    public var userImages: [String]
    public var steps: [TurnStep]
    public var finalResponse: String?
    public var editedFiles: [String]
    public var allFiles: [String]
    public var toolCount: Int
    public var thinkingCount: Int
    public var hasErrors: Bool
    public var startedAt: Date?
    public var endedAt: Date?
    public var isActive: Bool

    public init(
        id: String,
        userPrompt: String?,
        userImages: [String] = [],
        steps: [TurnStep],
        finalResponse: String?,
        editedFiles: [String],
        allFiles: [String],
        toolCount: Int,
        thinkingCount: Int,
        hasErrors: Bool,
        startedAt: Date?,
        endedAt: Date?,
        isActive: Bool
    ) {
        self.id = id
        self.userPrompt = userPrompt
        self.userImages = userImages
        self.steps = steps
        self.finalResponse = finalResponse
        self.editedFiles = editedFiles
        self.allFiles = allFiles
        self.toolCount = toolCount
        self.thinkingCount = thinkingCount
        self.hasErrors = hasErrors
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.isActive = isActive
    }

    /// Compact summary label for collapsed intermediate steps (e.g. "6 tools · 2 files edited").
    public var collapsedSummary: String {
        var parts: [String] = []
        if toolCount > 0 {
            parts.append(toolCount == 1 ? "1 tool" : "\(toolCount) tools")
        }
        if !editedFiles.isEmpty {
            parts.append(editedFiles.count == 1 ? "1 file edited" : "\(editedFiles.count) files edited")
        } else if !allFiles.isEmpty {
            parts.append(allFiles.count == 1 ? "1 file" : "\(allFiles.count) files")
        }
        if parts.isEmpty && thinkingCount > 0 {
            parts.append("Thought process")
        }
        if parts.isEmpty && !steps.isEmpty {
            parts.append(steps.count == 1 ? "1 step" : "\(steps.count) steps")
        }
        if hasErrors {
            parts.append("with errors")
        }
        return parts.isEmpty ? "Details" : parts.joined(separator: " · ")
    }

    /// Human-readable duration between first and last timestamp in the turn, when available.
    public var durationLabel: String? {
        guard let start = startedAt, let end = endedAt else { return nil }
        let seconds = Int(end.timeIntervalSince(start))
        guard seconds >= 1 else { return nil }
        if seconds < 60 { return "\(seconds)s" }
        let mins = seconds / 60
        let rem = seconds % 60
        return rem > 0 ? "\(mins)m \(rem)s" : "\(mins)m"
    }

    /// Current live activity summary when `isActive` is true.
    public var liveActivityLabel: String {
        for step in steps.reversed() {
            switch step {
            case .tool(let exec) where !exec.isComplete:
                return exec.displayTitle
            case .thinking:
                return "Thinking…"
            case .tool(let exec):
                return exec.displayTitle
            case .commentary, .status:
                continue
            }
        }
        return "Working…"
    }

    /// Groups normalized `TranscriptItem`s into turns, pairing `toolCall` with `toolResult`.
    public static func group(items: [TranscriptItem], agentIsWorking: Bool) -> [TranscriptTurn] {
        struct Draft {
            var id: String
            var userPrompt: String?
            var userImages: [String] = []
            var steps: [TurnStep] = []
            var pendingAssistant: (id: String, text: String, ts: Date?)?
            var toolIndexByCallID: [String: Int] = [:]
            var editedFiles: [String] = []
            var editedSeen: Set<String> = []
            var allFiles: [String] = []
            var allSeen: Set<String> = []
            var startedAt: Date?
            var endedAt: Date?
        }

        var drafts: [Draft] = []

        func ensureDraft(id: String, ts: Date?) -> Int {
            if drafts.isEmpty {
                drafts.append(Draft(id: id, userPrompt: nil, startedAt: ts, endedAt: ts))
            }
            return drafts.count - 1
        }

        func flushPendingAssistant(_ idx: Int) {
            if let pending = drafts[idx].pendingAssistant {
                drafts[idx].steps.append(.commentary(id: pending.id, text: pending.text, timestamp: pending.ts))
                drafts[idx].pendingAssistant = nil
            }
        }

        func recordFiles(_ files: [String], isEdit: Bool, idx: Int) {
            for file in files {
                let name = Self.shortFileName(file)
                guard !name.isEmpty else { continue }
                if drafts[idx].allSeen.insert(name).inserted {
                    drafts[idx].allFiles.append(name)
                }
                if isEdit && drafts[idx].editedSeen.insert(name).inserted {
                    drafts[idx].editedFiles.append(name)
                }
            }
        }

        for item in items {
            switch item.kind {
            case .user:
                let parsed = Self.extractUserPromptAndImages(text: item.text, images: item.images)
                drafts.append(Draft(
                    id: item.id,
                    userPrompt: parsed.prompt,
                    userImages: parsed.images,
                    startedAt: item.timestamp,
                    endedAt: item.timestamp
                ))

            case .thinking:
                let idx = ensureDraft(id: item.id, ts: item.timestamp)
                flushPendingAssistant(idx)
                drafts[idx].steps.append(.thinking(id: item.id, text: item.text, timestamp: item.timestamp))
                if let ts = item.timestamp { drafts[idx].endedAt = ts }

            case .toolCall:
                let idx = ensureDraft(id: item.id, ts: item.timestamp)
                flushPendingAssistant(idx)
                let exec = ToolExecution(
                    id: item.id,
                    tool: item.tool,
                    summary: item.summary,
                    category: item.category,
                    files: item.files.map(Self.shortFileName),
                    input: item.input,
                    output: "",
                    isComplete: false,
                    isError: false,
                    timestamp: item.timestamp
                )
                let stepIdx = drafts[idx].steps.count
                drafts[idx].steps.append(.tool(exec))
                if !item.callID.isEmpty {
                    drafts[idx].toolIndexByCallID[item.callID] = stepIdx
                }
                recordFiles(item.files, isEdit: item.category == .edit, idx: idx)
                if let ts = item.timestamp { drafts[idx].endedAt = ts }

            case .toolResult:
                let idx = ensureDraft(id: item.id, ts: item.timestamp)
                if let ts = item.timestamp { drafts[idx].endedAt = ts }
                if !item.callID.isEmpty, let stepIdx = drafts[idx].toolIndexByCallID[item.callID],
                   case .tool(var exec) = drafts[idx].steps[stepIdx] {
                    exec.output = item.text
                    exec.isComplete = true
                    exec.isError = item.isError
                    drafts[idx].steps[stepIdx] = .tool(exec)
                } else if !item.callID.isEmpty {
                    // Search earlier turns if a tool call straddled a boundary.
                    var matched = false
                    for prev in drafts.indices.reversed() {
                        if let stepIdx = drafts[prev].toolIndexByCallID[item.callID],
                           case .tool(var exec) = drafts[prev].steps[stepIdx] {
                            exec.output = item.text
                            exec.isComplete = true
                            exec.isError = item.isError
                            drafts[prev].steps[stepIdx] = .tool(exec)
                            matched = true
                            break
                        }
                    }
                    if !matched && !item.text.isEmpty {
                        drafts[idx].steps.append(.status(id: item.id, text: item.text, isError: item.isError, timestamp: item.timestamp))
                    }
                } else if !item.text.isEmpty {
                    // Pair with the oldest incomplete tool call in the current turn if callID was omitted.
                    if let stepIdx = drafts[idx].steps.firstIndex(where: {
                        if case .tool(let e) = $0 { return !e.isComplete }
                        return false
                    }), case .tool(var exec) = drafts[idx].steps[stepIdx] {
                        exec.output = item.text
                        exec.isComplete = true
                        exec.isError = item.isError
                        drafts[idx].steps[stepIdx] = .tool(exec)
                    } else {
                        drafts[idx].steps.append(.status(id: item.id, text: item.text, isError: item.isError, timestamp: item.timestamp))
                    }
                }

            case .assistant:
                let idx = ensureDraft(id: item.id, ts: item.timestamp)
                if let existing = drafts[idx].pendingAssistant {
                    drafts[idx].pendingAssistant = (existing.id, existing.text + "\n\n" + item.text, item.timestamp ?? existing.ts)
                } else {
                    drafts[idx].pendingAssistant = (item.id, item.text, item.timestamp)
                }
                if let ts = item.timestamp { drafts[idx].endedAt = ts }

            case .status:
                let idx = ensureDraft(id: item.id, ts: item.timestamp)
                drafts[idx].steps.append(.status(id: item.id, text: item.text, isError: item.isError, timestamp: item.timestamp))
                if let ts = item.timestamp { drafts[idx].endedAt = ts }
            }
        }

        return drafts.enumerated().map { index, draft in
            let isLast = index == drafts.count - 1
            let active = isLast && agentIsWorking
            var steps = draft.steps
            // Mark any remaining incomplete tool calls as complete on finished turns
            // so spinners don't stay stuck forever if a tool output was omitted.
            if !active {
                for i in steps.indices {
                    if case .tool(var exec) = steps[i], !exec.isComplete {
                        exec.isComplete = true
                        steps[i] = .tool(exec)
                    }
                }
            }
            var toolCount = 0
            var thinkingCount = 0
            var hasErrors = false
            for step in steps {
                switch step {
                case .tool(let exec):
                    toolCount += 1
                    if exec.isError { hasErrors = true }
                case .thinking:
                    thinkingCount += 1
                case .status(_, _, let isError, _):
                    if isError { hasErrors = true }
                case .commentary:
                    break
                }
            }
            return TranscriptTurn(
                id: draft.id,
                userPrompt: draft.userPrompt,
                userImages: draft.userImages,
                steps: steps,
                finalResponse: draft.pendingAssistant?.text,
                editedFiles: draft.editedFiles,
                allFiles: draft.allFiles,
                toolCount: toolCount,
                thinkingCount: thinkingCount,
                hasErrors: hasErrors,
                startedAt: draft.startedAt,
                endedAt: draft.endedAt,
                isActive: active
            )
        }
    }

    /// Separates pasted image paths (`/tmp/crew-paste-…`) and legacy Claude
    /// `[Image]` / `[N images]` prefixes from a user prompt so UIs can render
    /// thumbnails alongside clean message text even when talking to an older `crewd`.
    public static func extractUserPromptAndImages(text: String, images: [String]) -> (prompt: String?, images: [String]) {
        var outImages = images
        var foundPaths = false
        var rebuiltLines: [String] = []

        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let lineStr = String(line)
            var keptTokens: [String] = []
            var lineHadPath = false
            for rawToken in lineStr.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
                let token = String(rawToken)
                if let path = parsePastedImagePathToken(token) {
                    foundPaths = true
                    lineHadPath = true
                    if !outImages.contains(path) {
                        outImages.append(path)
                    }
                } else {
                    keptTokens.append(token)
                }
            }
            if lineHadPath {
                if !keptTokens.isEmpty {
                    rebuiltLines.append(keptTokens.joined(separator: " "))
                }
            } else {
                rebuiltLines.append(lineStr)
            }
        }

        var cleaned = (foundPaths ? rebuiltLines.joined(separator: "\n") : text)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip legacy `[Image]` / `[N images]` prefix emitted by older crewd builds.
        if cleaned == "[Image]" {
            cleaned = ""
            if outImages.isEmpty { outImages.append("image") }
        } else if cleaned.hasPrefix("[Image]\n") {
            cleaned = String(cleaned.dropFirst("[Image]\n".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if outImages.isEmpty { outImages.append("image") }
        } else if cleaned.hasPrefix("["), let close = cleaned.firstIndex(of: "]") {
            let inside = String(cleaned[cleaned.index(after: cleaned.startIndex)..<close])
            if inside.hasSuffix(" images"),
               let count = Int(inside.dropLast(" images".count)),
               count > 0 && count <= 32 {
                let rest = cleaned[cleaned.index(after: close)...]
                if rest.isEmpty || rest.hasPrefix("\n") {
                    cleaned = String(rest).trimmingCharacters(in: .whitespacesAndNewlines)
                    while outImages.count < count {
                        outImages.append("image")
                    }
                }
            }
        }

        return (cleaned.isEmpty ? nil : cleaned, outImages)
    }

    /// Returns true when a remote attachment path has a video file extension.
    public static func isVideoPath(_ path: String) -> Bool {
        let lo = path.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lo.hasSuffix(".mp4") || lo.hasSuffix(".mov") || lo.hasSuffix(".webm")
            || lo.hasSuffix(".m4v") || lo.hasSuffix(".mkv")
    }

    /// Returns true when a MIME type represents a video attachment.
    public static func isVideoMime(_ mime: String) -> Bool {
        mime.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("video/")
    }

    private static func parsePastedImagePathToken(_ rawToken: String) -> String? {
        var tok = rawToken
        while tok.hasSuffix(",") || tok.hasSuffix(";") {
            tok.removeLast()
        }
        if tok.count >= 2 && ((tok.hasPrefix("'") && tok.hasSuffix("'")) || (tok.hasPrefix("\"") && tok.hasSuffix("\""))) {
            tok = String(tok.dropFirst().dropLast())
        }
        guard tok.hasPrefix("/"), tok.contains("/crew-paste-") else { return nil }
        let lo = tok.lowercased()
        let exts = [".jpg", ".jpeg", ".png", ".webp", ".gif", ".heic", ".mp4", ".mov", ".webm", ".m4v", ".mkv"]
        guard exts.contains(where: { lo.hasSuffix($0) }) else { return nil }
        return tok
    }

    private static func shortFileName(_ path: String) -> String {
        var clean = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while clean.count > 1 && clean.hasSuffix("/") {
            clean.removeLast()
        }
        if let slash = clean.lastIndex(of: "/") {
            return String(clean[clean.index(after: slash)...])
        }
        return clean
    }
}
