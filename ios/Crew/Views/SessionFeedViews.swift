import CrewKit
import SwiftUI
import UIKit

/// How an agent session is rendered on iOS. Defaults to Chat; remembered locally.
enum SessionDisplayMode: String, CaseIterable, Identifiable {
    case chat
    case terminal

    var id: String { rawValue }

    var label: String {
        switch self {
        case .chat: return "Chat"
        case .terminal: return "Terminal"
        }
    }

    var systemImage: String {
        switch self {
        case .chat: return "bubble.left.and.bubble.right"
        case .terminal: return "terminal"
        }
    }
}

/// Non-terminal Chat view for an agent session, backed by `crewd`'s normalized
/// transcript stream.
struct SessionFeedContainer: View {
    let host: HostModel
    let id: String
    let onSwitchToTerminal: () -> Void
    let onStartVoice: () -> Void

    @State private var pinnedToBottom = true
    @State private var scrollToBottomNonce = 0
    @State private var checkTerminal = false
    @State private var composerFocused = false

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
                },
                onStartVoice: {
                    composerFocused = false
                    onStartVoice()
                }
            )
        }
        .background(Color(.systemBackground))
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
        let pendingOutgoing = host.pendingOutgoingMessages(for: id)
        if host.state == .connected && !host.supportsTranscript && pendingOutgoing.isEmpty {
            fallbackState(
                title: "Update crewd on \(host.name)",
                message: "This computer’s crewd doesn’t stream structured transcripts yet. Switch to Terminal for now.",
                systemImage: "arrow.triangle.2.circlepath"
            )
        } else if let agent, agent.phase == .notStarted && turns.isEmpty && pendingOutgoing.isEmpty {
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
        } else if !transcript.loaded && host.state == .connected && turns.isEmpty && pendingOutgoing.isEmpty {
            VStack(spacing: 10) {
                Spacer()
                ProgressView()
                Text("Loading session…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if turns.isEmpty && pendingOutgoing.isEmpty {
            fallbackState(
                title: transcript.available ? "No messages yet" : "Waiting for transcript",
                message: transcript.available
                    ? "Send a message below to get started."
                    : "If \(agent?.name ?? "the agent") is showing a login or startup screen, open Terminal to interact directly.",
                systemImage: "bubble.left.and.bubble.right"
            )
        } else {
            let lastItem = transcript.items.last
            let lastTurn = turns.last
            let pendingSig = pendingOutgoing.map { "\($0.id.uuidString):\($0.status)" }.joined(separator: "|")
            let scrollTrigger = SessionScrollTrigger(
                itemCount: transcript.items.count,
                lastItemID: lastItem?.id ?? "",
                lastTextLength: lastItem?.text.count ?? 0,
                turnCount: turns.count,
                lastStepCount: lastTurn?.steps.count ?? 0,
                lastReplyLength: lastTurn?.finalResponse?.count ?? 0,
                pendingSentCount: pendingOutgoing.count,
                pendingSentSignature: pendingSig,
                isWorking: agent?.phase == .working,
                needsYou: agent?.needsYou ?? false,
                composerFocused: composerFocused
            )
            AutoScrollFeed(
                pinnedToBottom: $pinnedToBottom,
                trigger: scrollTrigger,
                forceScrollNonce: scrollToBottomNonce,
                spacing: 22,
                horizontalPadding: 16,
                verticalPadding: 14
            ) {
                ForEach(turns) { turn in
                    let resolved = host.resolvedTurnImages(for: id, turn: turn)
                    ChatTurnView(
                        turn: turn,
                        imagePaths: resolved.paths,
                        directImages: resolved.directImages,
                        directVideoFlags: resolved.videoFlags,
                        directVideoURLs: resolved.videoURLs
                    )
                }
                if let agent, agent.phase == .working, turns.last?.isActive != true {
                    WorkingPulseRow(label: "Working…")
                }
                ForEach(pendingOutgoing) { sent in
                    PendingUserTurnView(
                        sent: sent,
                        agentNeedsYou: agent?.needsYou == true,
                        onSendNow: { host.sendQueuedNow(sent.id, forAgent: id) },
                        onRetry: { host.retryOutgoingMessage(sent.id, forAgent: id) },
                        onCancel: { host.cancelOutgoingMessage(sent.id, forAgent: id, restoreDraft: true) }
                    )
                }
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
    let imagePaths: [String]
    let directImages: [UIImage]
    let directVideoFlags: [Bool]
    let directVideoURLs: [URL?]
    @State private var userExpandedOverride: Bool?

    private var stepsExpanded: Bool {
        userExpandedOverride ?? turn.isActive
    }

    @ScaledMetric(relativeTo: .body) private var promptSize: CGFloat = 16

    var body: some View {
        let hasPrompt = !(turn.userPrompt ?? "").isEmpty
        let hasImages = !imagePaths.isEmpty || !directImages.isEmpty
        VStack(alignment: .leading, spacing: 11) {
            if hasPrompt || hasImages {
                HStack {
                    Spacer(minLength: 48)
                    VStack(alignment: .trailing, spacing: 6) {
                        if hasImages {
                            SentImageStrip(
                                paths: imagePaths,
                                directImages: directImages,
                                directVideoFlags: directVideoFlags,
                                directVideoURLs: directVideoURLs,
                                alignment: .trailing
                            )
                        }
                        if let prompt = turn.userPrompt, !prompt.isEmpty {
                            Text(prompt)
                                .font(.system(size: promptSize))
                                .lineSpacing(3)
                                .foregroundStyle(.white)
                                .textSelection(.enabled)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9.5)
                                .background(Color.crewAccent, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        }
                    }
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
                    .padding(.top, 1)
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

struct InlineApprovalCard: View {
    let host: HostModel
    let agent: Agent
    let onSwitchToTerminal: () -> Void
    let onSubmitFailed: () -> Void

    @State private var submittingChoice: String?
    @State private var activeFreeTextChoice: String?
    @State private var customAnswer = ""
    @FocusState private var customFieldFocused: Bool

    var body: some View {
        let request = agent.observation["request"]
        let requestID = request["id"].string ?? ""
        let rawQuestion = request["question"].string ?? ""
        let question = rawQuestion.isEmpty ? agent.message : rawQuestion
        let choices = request["choices"].array
        let isQuestion = agent.kind == "question"
        let isMultiSelect = request["multiSelect"].bool ?? false

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: isQuestion ? "questionmark.circle.fill" : "hand.raised.fill")
                    .foregroundStyle(.orange)
                    .padding(.top, 2)
                Text(question.isEmpty ? "\(agent.name) needs your input" : question)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !requestID.isEmpty && !choices.isEmpty {
                    Button(action: onSwitchToTerminal) {
                        Label("Terminal", systemImage: "terminal")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open in Terminal")
                }
            }

            if isMultiSelect {
                Text("Multi-select prompt — open Terminal if you need to toggle multiple options.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !requestID.isEmpty && !choices.isEmpty {
                ViewThatFits(in: .vertical) {
                    choicesStack(requestID: requestID, choices: choices)
                    ScrollView {
                        choicesStack(requestID: requestID, choices: choices)
                    }
                    .frame(maxHeight: 260)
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
        .background(Color.orange.opacity(0.10))
        .overlay(alignment: .top) { Divider() }
        .onChange(of: requestID) { _, _ in
            submittingChoice = nil
            activeFreeTextChoice = nil
            customAnswer = ""
            customFieldFocused = false
        }
    }

    @ViewBuilder
    private func choicesStack(requestID: String, choices: [JSON]) -> some View {
        VStack(spacing: 6) {
            ForEach(Array(choices.enumerated()), id: \.offset) { idx, option in
                let label = option["label"].string ?? ""
                let choice = option["choice"].string ?? ""
                let description = option["description"].string ?? ""
                let isFreeText = option["freeText"].bool ?? false
                if !label.isEmpty && !choice.isEmpty {
                    choiceRow(
                        idx: idx,
                        requestID: requestID,
                        choice: choice,
                        label: label,
                        description: description,
                        isFreeText: isFreeText
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func choiceRow(
        idx: Int,
        requestID: String,
        choice: String,
        label: String,
        description: String,
        isFreeText: Bool
    ) -> some View {
        let isSubmitting = submittingChoice == choice
        let isAnySubmitting = submittingChoice != nil
        let isEditingFreeText = activeFreeTextChoice == choice
        let isPrimary = idx == 0 && choice != "no"
        let badgeText = choice == "yes" ? "Y" : (choice == "no" ? "N" : choice)

        VStack(alignment: .leading, spacing: 8) {
            Button {
                if isFreeText {
                    if isEditingFreeText {
                        activeFreeTextChoice = nil
                        customFieldFocused = false
                    } else {
                        activeFreeTextChoice = choice
                        customFieldFocused = true
                    }
                } else {
                    submit(requestID: requestID, choice: choice, text: nil)
                }
            } label: {
                HStack(alignment: .top, spacing: 9) {
                    Text(badgeText)
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(isPrimary ? .white : .secondary)
                        .frame(minWidth: 22, minHeight: 22)
                        .background(
                            isPrimary ? Color.crewAccent : Color.secondary.opacity(0.18),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(label)
                            .font(.subheadline.weight(isPrimary ? .semibold : .medium))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if !description.isEmpty {
                            Text(description)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    if isSubmitting {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.top, 2)
                    } else if isFreeText {
                        Image(systemName: isEditingFreeText ? "chevron.up" : "pencil")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 3)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    isPrimary ? Color.crewAccent.opacity(0.10) : Color(.secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            (isEditingFreeText || isPrimary)
                                ? Color.crewAccent.opacity(0.50)
                                : Color.secondary.opacity(0.22)
                        )
                )
            }
            .buttonStyle(.plain)
            .disabled(isAnySubmitting)

            if isFreeText && isEditingFreeText {
                let trimmed = customAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
                HStack(alignment: .center, spacing: 8) {
                    TextField("Type your answer…", text: $customAnswer)
                        .textInputAutocapitalization(.sentences)
                        .focused($customFieldFocused)
                        .submitLabel(.send)
                        .onSubmit {
                            if !trimmed.isEmpty && !isAnySubmitting {
                                submit(requestID: requestID, choice: choice, text: trimmed)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            Color(.systemBackground),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.crewAccent.opacity(0.45))
                        )

                    Button {
                        submit(requestID: requestID, choice: choice, text: trimmed)
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(trimmed.isEmpty || isAnySubmitting ? Color.secondary : Color.crewAccent)
                    }
                    .buttonStyle(.plain)
                    .disabled(trimmed.isEmpty || isAnySubmitting)
                    .accessibilityLabel("Send custom answer")
                }
                .padding(.leading, 31)
            }
        }
    }

    private func submit(requestID: String, choice: String, text: String?) {
        submittingChoice = choice
        customFieldFocused = false
        host.connection.answer(agent.id, requestID: requestID, choice: choice, text: text) { ok in
            submittingChoice = nil
            if ok {
                activeFreeTextChoice = nil
                customAnswer = ""
            } else {
                onSubmitFailed()
            }
        }
    }
}

private struct SessionComposer: View {
    let host: HostModel
    let id: String
    let agent: Agent?
    @Binding var focused: Bool
    let onSend: () -> Void
    let onStartVoice: () -> Void

    @State private var attachments: [PendingImageAttachment] = []
    @State private var loadingImageCount = 0

    var body: some View {
        let draft = Binding(
            get: { host.drafts[id, default: ""] },
            set: { host.drafts[id] = $0 }
        )
        let trimmed = draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let connected = host.state == .connected
        let isWorking = agent?.phase == .working || agent?.busy == true
        let hasPayload = !trimmed.isEmpty || !attachments.isEmpty
        let placeholder: String = {
            if !connected {
                return "Offline — message will queue…"
            }
            if isWorking {
                return "Queue message for \(agent?.name ?? "agent")…"
            }
            return "Message \(agent?.name ?? "agent")…"
        }()

        VStack(spacing: 0) {
            AttachmentPreviewStrip(attachments: $attachments, isUploading: false)

            HStack(alignment: .bottom, spacing: 8) {
                ImageAttachButton(
                    attachments: $attachments,
                    loadingCount: $loadingImageCount,
                    disabled: false
                )

                ComposerTextInput(
                    placeholder: placeholder,
                    text: draft,
                    isFocused: $focused,
                    attachments: $attachments,
                    loadingCount: $loadingImageCount,
                    imagesDisabled: false,
                    minLines: 1,
                    maxLines: 5
                )
                .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                if hasPayload {
                    Button {
                        send(message: draft.wrappedValue)
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(Color.crewAccent)
                    }
                    .accessibilityLabel(connected ? (isWorking ? "Queue message" : "Send message") : "Queue message while offline")
                } else if isWorking {
                    Button {
                        host.interrupt(id)
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(.orange)
                    }
                    .disabled(!connected)
                    .accessibilityLabel("Stop agent")
                } else {
                    Button(action: onStartVoice) {
                        Image(systemName: "waveform.circle.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(connected ? Color.crewAccent : Color(.tertiaryLabel))
                    }
                    .disabled(!connected)
                    .accessibilityLabel("Voice chat with \(agent?.name ?? "agent")")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private func send(message: String) {
        let pending = attachments
        host.drafts[id] = nil
        attachments = []
        host.enqueueMessage(id, text: message, images: pending)
        onSend()
    }
}

// MARK: - Auto-Following Bottom Scroll Container (shared by Chat and Supervisor)

private struct PendingUserTurnView: View {
    let sent: SentAgentMessage
    let agentNeedsYou: Bool
    let onSendNow: () -> Void
    let onRetry: () -> Void
    let onCancel: () -> Void

    @ScaledMetric(relativeTo: .body) private var promptSize: CGFloat = 16

    private var bubbleOpacity: Double {
        switch sent.status {
        case .delivered: return 1.0
        case .sending: return 0.86
        case .queuedWhileBusy: return 0.78
        case .waitingForConnection: return 0.72
        case .failed: return 0.82
        }
    }

    var body: some View {
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 6) {
                if !sent.remotePaths.isEmpty || !sent.thumbnails.isEmpty {
                    SentImageStrip(
                        paths: sent.remotePaths,
                        directImages: sent.thumbnails,
                        directVideoFlags: sent.videoFlags,
                        directVideoURLs: sent.localVideoURLs,
                        alignment: .trailing,
                        isUploading: sent.isUploading
                    )
                }
                if !sent.text.isEmpty {
                    Text(sent.text)
                        .font(.system(size: promptSize))
                        .lineSpacing(3)
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9.5)
                        .background(
                            Color.crewAccent.opacity(bubbleOpacity),
                            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                        )
                        .overlay {
                            if case .failed = sent.status {
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .strokeBorder(Color.orange.opacity(0.85), lineWidth: 1.25)
                            }
                        }
                }
                statusFooter
            }
        }
    }

    @ViewBuilder
    private var statusFooter: some View {
        switch sent.status {
        case .waitingForConnection:
            HStack(spacing: 8) {
                Label("Waiting for connection…", systemImage: "wifi.slash")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.orange)
                Button("Cancel", action: onCancel)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
            }

        case .queuedWhileBusy:
            HStack(spacing: 8) {
                Label(
                    agentNeedsYou ? "Queued · waiting for approval" : "Queued · sends when done",
                    systemImage: "clock"
                )
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)

                Button("Send now", action: onSendNow)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.crewAccent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.crewAccent.opacity(0.12), in: Capsule())
                    .buttonStyle(.plain)

                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel queued message")
            }

        case .sending(let detail):
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text(detail)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }

        case .delivered:
            HStack(spacing: 4) {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .semibold))
                Text("Sent")
                    .font(.caption2.weight(.medium))
            }
            .foregroundStyle(.secondary)

        case .failed(let reason, let uncertain):
            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(uncertain ? .orange : .red)
                    Text(uncertain ? "Delivery unconfirmed" : reason)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(uncertain ? .orange : .red)
                        .multilineTextAlignment(.trailing)
                }
                HStack(spacing: 8) {
                    Button("Retry", action: onRetry)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.crewAccent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.crewAccent.opacity(0.12), in: Capsule())
                        .buttonStyle(.plain)

                    Button("Dismiss", action: onCancel)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .buttonStyle(.plain)
                }
            }
        }
    }
}

private struct SessionScrollTrigger: Equatable {
    let itemCount: Int
    let lastItemID: String
    let lastTextLength: Int
    let turnCount: Int
    let lastStepCount: Int
    let lastReplyLength: Int
    let pendingSentCount: Int
    let pendingSentSignature: String
    let isWorking: Bool
    let needsYou: Bool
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
    var horizontalPadding: CGFloat = 16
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
