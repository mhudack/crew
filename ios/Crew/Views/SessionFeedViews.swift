import CrewKit
import SwiftUI
import UIKit

/// How an agent session is rendered on iOS. Remembered locally on the phone.
enum SessionDisplayMode: String, CaseIterable, Identifiable {
    case terminal
    case chat
    case turns

    var id: String { rawValue }

    var label: String {
        switch self {
        case .terminal: return "Terminal"
        case .chat: return "Chat"
        case .turns: return "Turns"
        }
    }

    var systemImage: String {
        switch self {
        case .terminal: return "terminal"
        case .chat: return "bubble.left.and.bubble.right"
        case .turns: return "list.bullet.rectangle"
        }
    }
}

/// Shared non-terminal session shell for both Claude-style Chat and Codex-style
/// Turns views, backed by `crewd`'s normalized transcript stream.
struct SessionFeedContainer: View {
    let host: HostModel
    let id: String
    let mode: SessionDisplayMode
    let onSwitchToTerminal: () -> Void

    @State private var pinnedToBottom = true
    @State private var scrollToBottomNonce = 0
    @State private var checkTerminal = false
    @FocusState private var composerFocused: Bool

    var body: some View {
        let agent = host.agent(id)
        let transcript = host.transcript(id)
        let isWorking = agent?.phase == .working
        let turns = TranscriptTurn.group(items: transcript.items, agentIsWorking: isWorking)

        VStack(spacing: 0) {
            mainContent(agent: agent, transcript: transcript, turns: turns)

            if let agent, host.state == .connected, agent.needsYou {
                InlineApprovalCard(
                    host: host,
                    agent: agent,
                    onSwitchToTerminal: onSwitchToTerminal,
                    onSubmitFailed: { checkTerminal = true }
                )
            }

            Divider()
            SessionComposer(
                host: host,
                id: id,
                agent: agent,
                focused: $composerFocused,
                onSend: {
                    pinnedToBottom = true
                    scrollToBottomNonce &+= 1
                }
            )
        }
        .background(mode == .turns ? Color(.systemGroupedBackground) : Color(.systemBackground))
        .onAppear {
            host.watchTranscript(id)
        }
        .onDisappear {
            host.unwatchTranscript(id)
        }
        .alert("Check the terminal before trying again", isPresented: $checkTerminal) {
            Button("Open Terminal") { onSwitchToTerminal() }
            Button("OK", role: .cancel) {}
        } message: {
            Text("Crew couldn’t verify that this answer was submitted.")
        }
    }

    @ViewBuilder
    private func mainContent(agent: Agent?, transcript: TranscriptState, turns: [TranscriptTurn]) -> some View {
        if host.state == .connected && !host.supportsTranscript {
            fallbackState(
                title: "Update crewd on \(host.name)",
                message: "This computer’s crewd doesn’t stream structured transcripts yet. Switch to Terminal for now.",
                systemImage: "arrow.triangle.2.circlepath"
            )
        } else if let agent, agent.phase == .notStarted {
            VStack(spacing: 14) {
                Spacer()
                Image(systemName: "play.circle")
                    .font(.system(size: 38))
                    .foregroundStyle(.secondary)
                Text("\(agent.name) hasn’t started yet")
                    .font(.headline)
                Text("Send a message below or start the session to begin.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                HStack(spacing: 12) {
                    Button("Start Session") { host.startIfNeeded(id) }
                        .buttonStyle(.borderedProminent)
                    Button("Open Terminal") { onSwitchToTerminal() }
                        .buttonStyle(.bordered)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !transcript.loaded && host.state == .connected {
            VStack(spacing: 10) {
                Spacer()
                ProgressView()
                Text("Loading session…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if turns.isEmpty {
            fallbackState(
                title: transcript.available ? "No messages yet" : "Waiting for transcript",
                message: transcript.available
                    ? "Send a message below to get started."
                    : "If \(agent?.name ?? "the agent") is showing a login or startup screen, open Terminal to interact directly.",
                systemImage: mode.systemImage
            )
        } else {
            let lastItem = transcript.items.last
            let lastTurn = turns.last
            let scrollTrigger = SessionScrollTrigger(
                itemCount: transcript.items.count,
                lastItemID: lastItem?.id ?? "",
                lastTextLength: lastItem?.text.count ?? 0,
                turnCount: turns.count,
                lastStepCount: lastTurn?.steps.count ?? 0,
                lastReplyLength: lastTurn?.finalResponse?.count ?? 0,
                isWorking: agent?.phase == .working,
                needsYou: agent?.needsYou ?? false,
                mode: mode,
                composerFocused: composerFocused
            )
            AutoScrollFeed(
                pinnedToBottom: $pinnedToBottom,
                trigger: scrollTrigger,
                forceScrollNonce: scrollToBottomNonce,
                spacing: mode == .turns ? 14 : 16
            ) {
                ForEach(turns) { turn in
                    if mode == .chat {
                        ChatTurnView(turn: turn)
                    } else {
                        CodexTurnCard(turn: turn, agentPhase: agent?.phase ?? .idle)
                    }
                }
                if let agent, agent.phase == .working, turns.last?.isActive != true {
                    WorkingPulseRow(label: "Working…")
                }
            }
            .onChange(of: mode) { _, _ in
                pinnedToBottom = true
                scrollToBottomNonce &+= 1
            }
        }
    }

    private func fallbackState(title: String, message: String, systemImage: String) -> some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: systemImage)
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("Open Terminal") { onSwitchToTerminal() }
                .buttonStyle(.bordered)
                .padding(.top, 4)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Style 1: Claude Code Chat View

private struct ChatTurnView: View {
    let turn: TranscriptTurn
    @State private var userExpandedOverride: Bool?

    private var stepsExpanded: Bool {
        userExpandedOverride ?? turn.isActive
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let prompt = turn.userPrompt, !prompt.isEmpty {
                HStack {
                    Spacer(minLength: 44)
                    Text(prompt)
                        .font(.body)
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color.crewAccent, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }

            if !turn.steps.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            userExpandedOverride = !stepsExpanded
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if turn.isActive {
                                ProgressView()
                                    .controlSize(.mini)
                                Text(turn.liveActivityLabel)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            } else {
                                Image(systemName: turn.hasErrors ? "exclamationmark.triangle.fill" : "wrench.and.screwdriver")
                                    .font(.caption2)
                                    .foregroundStyle(turn.hasErrors ? .orange : .secondary)
                                Text(turn.collapsedSummary)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            if let duration = turn.durationLabel, !turn.isActive {
                                Text("· \(duration)")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                            Image(systemName: stepsExpanded ? "chevron.down" : "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color(.secondarySystemFill), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    if stepsExpanded {
                        StepsTimelineView(steps: turn.steps, compact: false)
                            .padding(.leading, 4)
                    }
                }
            } else if turn.isActive {
                WorkingPulseRow(label: "Thinking…")
            }

            if let reply = turn.finalResponse, !reply.isEmpty {
                MarkdownView(text: reply)
                    .padding(.top, 2)
            }
        }
        .onChange(of: turn.isActive) { wasActive, nowActive in
            // Auto-collapse once the turn completes unless the user pinned it open.
            if wasActive && !nowActive {
                withAnimation(.easeInOut(duration: 0.2)) {
                    userExpandedOverride = nil
                }
            }
        }
    }
}

// MARK: - Style 2: Codex Turns View

private struct CodexTurnCard: View {
    let turn: TranscriptTurn
    let agentPhase: Agent.Phase
    @State private var userExpandedOverride: Bool?

    private var stepsExpanded: Bool {
        userExpandedOverride ?? turn.isActive
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Turn header: task prompt + status badge
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(turn.userPrompt ?? "Session")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let duration = turn.durationLabel {
                        Text(duration)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                TurnStatusBadge(turn: turn, agentPhase: agentPhase)
            }

            // Touched files chips (edited first, then inspected)
            if !turn.editedFiles.isEmpty || !turn.allFiles.isEmpty {
                FileChipsStrip(edited: turn.editedFiles, all: turn.allFiles)
            }

            // Collapsible steps log (expanded while active, auto-collapsed when done)
            if !turn.steps.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            userExpandedOverride = !stepsExpanded
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: stepsExpanded ? "chevron.down" : "chevron.right")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 12)
                            if turn.isActive {
                                ProgressView()
                                    .controlSize(.mini)
                                Text(turn.liveActivityLabel)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            } else {
                                Text(turn.collapsedSummary)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    if stepsExpanded {
                        StepsTimelineView(steps: turn.steps, compact: true)
                            .padding(.horizontal, 4)
                            .padding(.top, 2)
                    }
                }
            } else if turn.isActive {
                WorkingPulseRow(label: "Thinking…")
            }

            if let reply = turn.finalResponse, !reply.isEmpty {
                Divider()
                MarkdownView(text: reply)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    turn.isActive ? Color.crewAccent.opacity(0.35) : Color(.separator).opacity(0.25),
                    lineWidth: turn.isActive ? 1 : 0.5
                )
        )
        .onChange(of: turn.isActive) { wasActive, nowActive in
            if wasActive && !nowActive {
                withAnimation(.easeInOut(duration: 0.2)) {
                    userExpandedOverride = nil
                }
            }
        }
    }
}

private struct TurnStatusBadge: View {
    let turn: TranscriptTurn
    let agentPhase: Agent.Phase

    var body: some View {
        Group {
            if turn.isActive {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.mini)
                    Text("Working")
                }
                .foregroundStyle(Color.crewAccent)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.crewAccent.opacity(0.12), in: Capsule())
            } else if turn.hasErrors {
                Label("Errors", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.14), in: Capsule())
            } else if turn.finalResponse != nil {
                Label("Done", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.green.opacity(0.12), in: Capsule())
            } else if agentPhase == .blocked {
                Label("Needs you", systemImage: "hand.raised.fill")
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.14), in: Capsule())
            }
        }
        .font(.caption2.weight(.semibold))
    }
}

private struct FileChipsStrip: View {
    let edited: [String]
    let all: [String]

    var body: some View {
        let editedSet = Set(edited)
        let extras = all.filter { !editedSet.contains($0) }
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(edited, id: \.self) { file in
                    fileChip(name: file, isEdit: true)
                }
                ForEach(extras.prefix(6), id: \.self) { file in
                    fileChip(name: file, isEdit: false)
                }
                if extras.count > 6 {
                    Text("+\(extras.count - 6) more")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                }
            }
        }
    }

    private func fileChip(name: String, isEdit: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: isEdit ? "pencil" : "doc.text")
                .font(.caption2)
                .foregroundStyle(isEdit ? Color.crewAccent : .secondary)
            Text(name)
                .font(.caption2.monospaced())
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            isEdit ? Color.crewAccent.opacity(0.1) : Color(.tertiarySystemFill),
            in: Capsule()
        )
    }
}

// MARK: - Shared Steps Timeline & Expandable Tool Row

private struct StepsTimelineView: View {
    let steps: [TurnStep]
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 6) {
            ForEach(steps) { step in
                switch step {
                case .thinking(_, let text, _):
                    ThinkingStepRow(text: text)
                case .tool(let exec):
                    ToolStepRow(exec: exec)
                case .commentary(_, let text, _):
                    Text(text)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 2)
                case .status(_, let text, let isError, _):
                    HStack(spacing: 6) {
                        Image(systemName: isError ? "exclamationmark.circle.fill" : "info.circle")
                            .font(.caption)
                            .foregroundStyle(isError ? .red : .secondary)
                        Text(text)
                            .font(.caption)
                            .foregroundStyle(isError ? .red : .secondary)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }
}

private struct ThinkingStepRow: View {
    let text: String
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "brain")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                    Text(expanded ? "Thinking" : preview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .italic()
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)

            if expanded {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    private var preview: String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return line.count > 70 ? String(line.prefix(69)) + "…" : line
    }
}

private struct ToolStepRow: View {
    let exec: ToolExecution
    @State private var expanded = false

    var body: some View {
        let hasDetails = !exec.input.isEmpty || !exec.output.isEmpty
        VStack(alignment: .leading, spacing: 4) {
            Button {
                guard hasDetails else { return }
                withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    statusIcon
                        .frame(width: 14)
                    Image(systemName: categoryIcon)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                    Text(exec.displayTitle)
                        .font(.caption.monospaced())
                        .foregroundStyle(exec.isError ? .red : .primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if hasDetails {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.vertical, 3)
            }
            .buttonStyle(.plain)

            if expanded && hasDetails {
                VStack(alignment: .leading, spacing: 6) {
                    if !exec.input.isEmpty {
                        detailBlock(title: exec.tool, content: exec.input, isError: false)
                    }
                    if !exec.output.isEmpty {
                        detailBlock(title: exec.isError ? "Error" : "Output", content: exec.output, isError: exec.isError)
                    }
                }
                .padding(.leading, 18)
            }
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        if !exec.isComplete {
            ProgressView().controlSize(.mini)
        } else if exec.isError {
            Image(systemName: "xmark.circle.fill")
                .font(.caption2)
                .foregroundStyle(.red)
        } else {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption2)
                .foregroundStyle(.green)
        }
    }

    private var categoryIcon: String {
        switch exec.category {
        case .read: return "doc.text"
        case .edit: return "pencil"
        case .command: return "terminal"
        case .search: return "magnifyingglass"
        case .agent: return "person.2"
        case .other: return "wrench"
        }
    }

    private func detailBlock(title: String, content: String, isError: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(isError ? .red : .secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(content.count > 2000 ? String(content.prefix(2000)) + "\n…" : content)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(isError ? .red : .primary)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 180)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct WorkingPulseRow: View {
    let label: String

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Inline Approval Card & Sticky Composer

private struct InlineApprovalCard: View {
    let host: HostModel
    let agent: Agent
    let onSwitchToTerminal: () -> Void
    let onSubmitFailed: () -> Void

    var body: some View {
        let request = agent.observation["request"]
        let requestID = request["id"].string ?? ""
        let rawQuestion = request["question"].string ?? ""
        let question = rawQuestion.isEmpty ? agent.message : rawQuestion
        let choices = request["choices"].array

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill")
                    .foregroundStyle(.orange)
                Text(question.isEmpty ? "\(agent.name) needs your input" : question)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !requestID.isEmpty && !choices.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(choices, id: \.text) { option in
                            let label = option["label"].string ?? ""
                            let choice = option["choice"].string ?? ""
                            if !label.isEmpty && !choice.isEmpty {
                                Button(label) {
                                    host.connection.answer(agent.id, requestID: requestID, choice: choice) { ok in
                                        if !ok { onSubmitFailed() }
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(choice == "no" ? .secondary : Color.crewAccent)
                                .controlSize(.small)
                            }
                        }
                    }
                }
            } else {
                Button("Respond in Terminal") { onSwitchToTerminal() }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12))
        .overlay(alignment: .top) { Divider() }
    }
}

private struct SessionComposer: View {
    let host: HostModel
    let id: String
    let agent: Agent?
    var focused: FocusState<Bool>.Binding
    let onSend: () -> Void

    var body: some View {
        let draft = Binding(
            get: { host.drafts[id, default: ""] },
            set: { host.drafts[id] = $0 }
        )
        let trimmed = draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let connected = host.state == .connected
        let isWorking = agent?.phase == .working

        HStack(alignment: .bottom, spacing: 10) {
            TextField("Message \(agent?.name ?? "agent")…", text: draft, axis: .vertical)
                .lineLimit(1...5)
                .textInputAutocapitalization(.sentences)
                .focused(focused)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 18, style: .continuous))

            if !trimmed.isEmpty {
                Button {
                    let message = draft.wrappedValue
                    host.startIfNeeded(id)
                    host.say(id, message)
                    host.drafts[id] = nil
                    onSend()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(connected ? Color.crewAccent : Color.secondary)
                }
                .disabled(!connected)
                .accessibilityLabel("Send message")
            } else if isWorking {
                Button {
                    host.interrupt(id)
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(.orange)
                }
                .disabled(!connected)
                .accessibilityLabel("Stop agent")
            } else {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(Color(.tertiaryLabel))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

// MARK: - Auto-Following Bottom Scroll Container (shared by Chat, Turns, and Supervisor)

private struct SessionScrollTrigger: Equatable {
    let itemCount: Int
    let lastItemID: String
    let lastTextLength: Int
    let turnCount: Int
    let lastStepCount: Int
    let lastReplyLength: Int
    let isWorking: Bool
    let needsYou: Bool
    let mode: SessionDisplayMode
    let composerFocused: Bool
}

private struct ScrollPinMetrics: Equatable {
    let distanceFromBottom: Int
    let contentHeight: Int
    let containerHeight: Int
}

private struct BottomMaxYKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// Scroll container that opens anchored at the bottom, follows incoming
/// messages and streaming height growth while pinned, stops fighting when the
/// user scrolls up, and automatically re-pins when they scroll back down.
struct AutoScrollFeed<Trigger: Equatable, Content: View>: View {
    @Binding var pinnedToBottom: Bool
    let trigger: Trigger
    let forceScrollNonce: Int
    var spacing: CGFloat = 14
    var horizontalPadding: CGFloat = 14
    var verticalPadding: CGFloat = 12
    @ViewBuilder let content: () -> Content

    @State private var userScrolling = false
    @State private var scrollTask: Task<Void, Never>?

    private let bottomID = "auto-scroll-feed-bottom"

    var body: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                GeometryReader { viewport in
                    ScrollView {
                        VStack(alignment: .leading, spacing: spacing) {
                            content()
                            Color.clear
                                .frame(height: 1)
                                .id(bottomID)
                                .background(
                                    GeometryReader { geo in
                                        Color.clear.preference(
                                            key: BottomMaxYKey.self,
                                            value: geo.frame(in: .named("auto-scroll-feed")).maxY
                                        )
                                    }
                                )
                        }
                        .padding(.horizontal, horizontalPadding)
                        .padding(.vertical, verticalPadding)
                        .background(
                            GeometryReader { geo in
                                Color.clear.preference(
                                    key: ContentHeightKey.self,
                                    value: geo.size.height
                                )
                            }
                        )
                    }
                    .coordinateSpace(name: "auto-scroll-feed")
                    .defaultScrollAnchor(.bottom)
                    .scrollDismissesKeyboard(.interactively)
                    .modifier(
                        BottomPinObserver(
                            viewportHeight: viewport.size.height,
                            pinnedToBottom: $pinnedToBottom,
                            userScrolling: $userScrolling,
                            onNeedPinFollow: {
                                scheduleScroll(proxy, animated: false)
                            }
                        )
                    )
                    .onAppear {
                        pinnedToBottom = true
                        scheduleScroll(proxy, animated: false)
                    }
                    .onDisappear {
                        scrollTask?.cancel()
                    }
                    .onChange(of: trigger) { _, _ in
                        if pinnedToBottom && !userScrolling {
                            scheduleScroll(proxy, animated: false)
                        }
                    }
                    .onChange(of: forceScrollNonce) { _, _ in
                        pinnedToBottom = true
                        userScrolling = false
                        scheduleScroll(proxy, animated: true)
                    }
                }

                if !pinnedToBottom {
                    Button {
                        pinnedToBottom = true
                        userScrolling = false
                        scheduleScroll(proxy, animated: true)
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.footnote.weight(.semibold))
                            .padding(10)
                            .background(.regularMaterial, in: Circle())
                            .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                    }
                    .padding(.trailing, 14)
                    .padding(.bottom, 12)
                    .accessibilityLabel("Jump to bottom")
                }
            }
        }
    }

    private func scheduleScroll(_ proxy: ScrollViewProxy, animated: Bool) {
        scrollTask?.cancel()
        scrollTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            if animated {
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(bottomID, anchor: .bottom)
                }
            } else {
                proxy.scrollTo(bottomID, anchor: .bottom)
            }
        }
    }
}

private struct BottomPinObserver: ViewModifier {
    let viewportHeight: CGFloat
    @Binding var pinnedToBottom: Bool
    @Binding var userScrolling: Bool
    let onNeedPinFollow: () -> Void

    @State private var lastContentHeight: Int = 0
    @State private var lastDistanceFromBottom: Int = 0

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .onScrollPhaseChange { _, newPhase in
                    let active = newPhase == .tracking || newPhase == .interacting || newPhase == .decelerating
                    userScrolling = active
                    if !active {
                        if lastDistanceFromBottom <= 48 {
                            pinnedToBottom = true
                        } else if lastDistanceFromBottom > 80 {
                            pinnedToBottom = false
                        }
                    }
                }
                .onScrollGeometryChange(for: ScrollPinMetrics.self) { geo in
                    let distance = max(0, geo.contentSize.height - geo.visibleRect.maxY)
                    return ScrollPinMetrics(
                        distanceFromBottom: Int(distance.rounded()),
                        contentHeight: Int(geo.contentSize.height.rounded()),
                        containerHeight: Int(geo.containerSize.height.rounded())
                    )
                } action: { oldValue, newValue in
                    lastDistanceFromBottom = newValue.distanceFromBottom
                    let contentChanged = newValue.contentHeight != oldValue.contentHeight
                    let containerShrank = newValue.containerHeight < oldValue.containerHeight
                    if userScrolling {
                        if newValue.distanceFromBottom > 80 {
                            pinnedToBottom = false
                        } else if newValue.distanceFromBottom <= 48 {
                            pinnedToBottom = true
                        }
                    } else if pinnedToBottom && (contentChanged || containerShrank) && newValue.distanceFromBottom > 4 {
                        onNeedPinFollow()
                    }
                }
        } else {
            content
                .simultaneousGesture(
                    DragGesture(minimumDistance: 4)
                        .onChanged { _ in userScrolling = true }
                        .onEnded { _ in userScrolling = false }
                )
                .onPreferenceChange(BottomMaxYKey.self) { bottomMaxY in
                    let distance = Int(max(0, bottomMaxY - viewportHeight).rounded())
                    lastDistanceFromBottom = distance
                    if userScrolling {
                        if distance > 80 {
                            pinnedToBottom = false
                        } else if distance <= 48 {
                            pinnedToBottom = true
                        }
                    } else if distance <= 48 {
                        pinnedToBottom = true
                    }
                }
                .onPreferenceChange(ContentHeightKey.self) { height in
                    let rounded = Int(height.rounded())
                    let grew = rounded != lastContentHeight
                    lastContentHeight = rounded
                    if grew && pinnedToBottom && !userScrolling {
                        onNeedPinFollow()
                    }
                }
        }
    }
}
