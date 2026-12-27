import CrewKit
import SwiftUI
import UIKit

extension VoiceState {
    var label: String {
        switch self {
        case .off: return "Voice is off"
        case .connecting: return "Connecting…"
        case .listening: return "Listening"
        case .speaking: return "Speaking"
        case .thinking: return "Thinking"
        case .error(let reason): return reason
        }
    }

    var symbol: String {
        switch self {
        case .off: return "waveform"
        case .connecting: return "ellipsis"
        case .listening: return "waveform"
        case .speaking: return "speaker.wave.2.fill"
        case .thinking: return "sparkles"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    var color: Color {
        switch self {
        case .off, .connecting: return .secondary
        case .listening, .thinking, .speaking: return .crewAccent
        case .error: return .orange
        }
    }
}

/// While live voice is active (or there's a voice error) on another screen:
/// shows who you're talking to, mute, jump back, and stop.
struct VoiceBar: View {
    var allowOpen: Bool = true
    @Environment(VoiceModel.self) private var voice

    var body: some View {
        if voice.voiceOn || isError {
            HStack(spacing: 10) {
                Image(systemName: voice.state.symbol)
                    .font(.body)
                    .foregroundStyle(voice.state.color)
                    .symbolEffect(.variableColor.iterative, isActive: voice.state == .speaking || voice.state == .listening && !voice.muted)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 1) {
                    let status = voice.muted && voice.voiceOn ? "Muted" : voice.state.label
                    Text("\(voice.activeTargetName) · \(status)")
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1)
                    if let caption = barCaption {
                        Text(caption).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture {
                    if allowOpen { voice.navigateToActiveVoiceTarget() }
                }
                if voice.voiceOn {
                    Button { voice.toggleMute() } label: {
                        Image(systemName: voice.muted ? "mic.slash.fill" : "mic.fill")
                            .foregroundStyle(voice.muted ? Color.orange : Color.primary)
                    }
                    .accessibilityLabel(voice.muted ? "Unmute" : "Mute")
                } else {
                    Button("Settings") { voice.openSettings() }.font(.footnote.weight(.medium))
                }
                Button { voice.stop() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .accessibilityLabel(voice.voiceOn ? "Stop voice" : "Dismiss")
            }
            .font(.body)
            .buttonStyle(.plain)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.bottom, 4)
        }
    }

    private var barCaption: String? {
        switch voice.voiceTarget {
        case .supervisor:
            return voice.transcript.last(where: { $0.role != .action })?.text
        case .agent:
            if !voice.lastAgentReply.isEmpty { return voice.lastAgentReply }
            if !voice.lastAgentHeard.isEmpty { return voice.lastAgentHeard }
            return nil
        }
    }

    private var isError: Bool {
        if case .error = voice.state { return true }
        return false
    }
}

private struct SupervisorScrollTrigger: Equatable {
    let rowCount: Int
    let lastRowID: String
    let lastTextLength: Int
    let showThinking: Bool
    let isUploading: Bool
    let waitingCount: Int
    let inputFocused: Bool
}

/// Dedicated Supervisor screen pushed from the top of the Home screen,
/// supporting both Chat and live Voice modes.
struct SupervisorChatView: View {
    @Environment(VoiceModel.self) private var voice
    @AppStorage("supervisorPreferredMode") private var preferredModeRaw = SupervisorMode.text.rawValue
    @State private var draft = ""
    @State private var attachments: [PendingImageAttachment] = []
    @State private var loadingImageCount = 0
    @State private var isUploading = false
    @State private var uploadingPreview: (text: String, thumbnails: [UIImage], videoFlags: [Bool], videoURLs: [URL?], status: String)?
    @State private var uploadError: String?
    @State private var confirmingClear = false
    @State private var pinnedToBottom = true
    @State private var scrollToBottomNonce = 0
    @State private var inputFocused = false

    private var mode: SupervisorMode {
        SupervisorMode(rawValue: preferredModeRaw) ?? .text
    }

    private var modeBinding: Binding<SupervisorMode> {
        Binding(
            get: { SupervisorMode(rawValue: preferredModeRaw) ?? .text },
            set: { next in
                preferredModeRaw = next.rawValue
                if next == .audio {
                    inputFocused = false
                    if !voice.isVoiceActive(for: .supervisor) {
                        voice.startVoice(for: .supervisor)
                    }
                }
            }
        )
    }

    /// What was said, and what agents did and asked, oldest first.
    private var rows: [StreamRow] {
        let said = voice.transcript.map { StreamRow.line($0) }
        let happened = voice.stream.entries.compactMap { entry -> StreamRow? in
            switch entry["kind"].string {
            case "event": return .event(entry)
            case "decision": return .decision(entry)
            default: return nil
            }
        }
        return (said + happened).enumerated()
            .sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }
            .map(\.element)
    }

    private var openDecisionEntries: [JSON] {
        voice.stream.entries.filter { $0["kind"] == "decision" && $0["state"] == "open" }
    }

    private var waiting: Int { openDecisionEntries.count }

    var body: some View {
        let currentRows = rows
        let trigger = SupervisorScrollTrigger(
            rowCount: currentRows.count,
            lastRowID: currentRows.last?.id ?? "",
            lastTextLength: voice.transcript.last?.text.count ?? 0,
            showThinking: showThinking,
            isUploading: uploadingPreview != nil,
            waitingCount: waiting,
            inputFocused: inputFocused
        )

        Group {
            if mode == .audio {
                SupervisorAudioStage(openDecisionEntries: openDecisionEntries) {
                    preferredModeRaw = SupervisorMode.text.rawValue
                }
            } else {
                VStack(spacing: 0) {
                    AutoScrollFeed(
                        pinnedToBottom: $pinnedToBottom,
                        trigger: trigger,
                        forceScrollNonce: scrollToBottomNonce,
                        spacing: 16,
                        horizontalPadding: 16,
                        verticalPadding: 14
                    ) {
                        if voice.stream.place != .connected {
                            Text(voice.stream.place == .old
                                 ? "History is kept on \(voice.stream.computerName), whose crewd is too old to keep it. Update it to see the same history everywhere."
                                 : "History is kept on \(voice.stream.computerName), which isn't connected. What's new is saved here until it's back.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        if waiting > 0 {
                            Label(waiting == 1 ? "1 waiting for you" : "\(waiting) waiting for you", systemImage: "exclamationmark.circle.fill")
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                        if currentRows.isEmpty && uploadingPreview == nil {
                            Text("Ask what everyone is doing, tell an agent what to do, or answer one that's waiting. Type @ to mention an agent, or switch to Voice to talk. Agents finishing, needing you or failing show up here too.")
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 8)
                        }
                        ForEach(currentRows) { row in
                            Group {
                                switch row {
                                case .line(let line): TranscriptRow(line: line)
                                case .event(let entry): EventRow(entry: entry)
                                case .decision(let entry): DecisionRow(entry: entry)
                                }
                            }
                            .id(row.id)
                        }
                        if let uploading = uploadingPreview {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    Text("You")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Color.crewAccent)
                                    Spacer()
                                    Text(uploading.status)
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.secondary)
                                    ProgressView()
                                        .controlSize(.mini)
                                }
                                SentImageStrip(
                                    paths: [],
                                    directImages: uploading.thumbnails,
                                    directVideoFlags: uploading.videoFlags,
                                    directVideoURLs: uploading.videoURLs,
                                    alignment: .leading,
                                    isUploading: true
                                )
                                if !uploading.text.isEmpty {
                                    MarkdownView(text: uploading.text)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Color.crewAccent.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.crewAccent.opacity(0.20), lineWidth: 0.75))
                            .id("supervisor-uploading")
                        }
                        if showThinking {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(voice.state == .connecting ? "Connecting…" : "Thinking…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                            .id("supervisor-thinking")
                        }
                    }

                    composer
                }
            }
        }
        .background(Color(.systemBackground))
        .onAppear {
            voice.warmUp()
            if mode == .audio && !voice.isVoiceActive(for: .supervisor) && voice.hasKey {
                voice.startVoice(for: .supervisor)
            }
        }
        .onDisappear { voice.panelClosed() }
        .navigationTitle("Supervisor")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Supervisor Mode", selection: modeBinding) {
                    ForEach(SupervisorMode.allCases) { item in
                        Text(item.label).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 152)
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    if voice.isVoiceActive(for: .supervisor) {
                        Button("Turn voice off", systemImage: "waveform.slash") { voice.stopVoice(for: .supervisor) }
                    }
                    if voice.isOn {
                        Button("End conversation", systemImage: "stop.circle") { voice.stop() }
                    }
                    Button("Clear history", systemImage: "trash", role: .destructive) { confirmingClear = true }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                NavigationLink { VoiceSettingsView() } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Supervisor settings")
            }
        }
        .confirmationDialog("Clear the Supervisor's history on every device?", isPresented: $confirmingClear,
                            titleVisibility: .visible) {
            Button("Clear history", role: .destructive) { voice.clearTranscript() }
        }
        .alert("Couldn't upload attachment", isPresented: Binding(
            get: { uploadError != nil },
            set: { if !$0 { uploadError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(uploadError ?? "")
        }
    }

    private var showThinking: Bool {
        if voice.stream.supervisorState == "thinking" { return true }
        if voice.state == .connecting { return true }
        if voice.state == .thinking {
            return voice.transcript.last?.role != .supervisor
        }
        return false
    }

    private var composer: some View {
        VStack(spacing: 0) {
            if voice.voiceOn || hasError {
                VoiceBar(allowOpen: false)
                    .padding(.top, 6)
            }

            let suggestions = mentionSuggestions
            if !suggestions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(suggestions, id: \.id) { agent in
                            Button {
                                insertMention(agent)
                            } label: {
                                HStack(spacing: 4) {
                                    Text("@\(agent.name)")
                                        .font(.caption.weight(.medium))
                                    if multipleComputers {
                                        Text("· \(agent.computer)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.secondary.opacity(0.14), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            }

            Divider()
            AttachmentPreviewStrip(attachments: $attachments, isUploading: isUploading)
            HStack(alignment: .bottom, spacing: 8) {
                ImageAttachButton(
                    attachments: $attachments,
                    loadingCount: $loadingImageCount,
                    disabled: isUploading || voice.stream.place != .connected
                )

                ComposerTextInput(
                    placeholder: voice.stream.place != .connected
                        ? "Offline — message will queue…"
                        : "Message the Supervisor, @ for an agent",
                    text: $draft,
                    isFocused: $inputFocused,
                    attachments: $attachments,
                    loadingCount: $loadingImageCount,
                    imagesDisabled: isUploading || voice.stream.place != .connected,
                    minLines: 1,
                    maxLines: 4,
                    returnKeyType: .send,
                    onSubmit: send
                )
                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                if isUploading {
                    ProgressView()
                        .frame(width: 28, height: 28)
                } else if canSend {
                    Button(action: send) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(Color.crewAccent)
                    }
                    .accessibilityLabel("Send")
                } else {
                    Button {
                        inputFocused = false
                        preferredModeRaw = SupervisorMode.audio.rawValue
                        if !voice.isVoiceActive(for: .supervisor) {
                            voice.startVoice(for: .supervisor)
                        }
                    } label: {
                        Image(systemName: "waveform.circle.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(Color.crewAccent)
                    }
                    .accessibilityLabel("Voice chat with Supervisor")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private var hasError: Bool {
        if case .error = voice.state { return true }
        return false
    }

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    private var multipleComputers: Bool {
        Set(voice.agents.map(\.computer)).count > 1
    }

    /// Trailing `@query` token at the end of `draft`, if the user is mid-mention.
    private var activeMentionRange: Range<String.Index>? {
        guard let at = draft.lastIndex(of: "@") else { return nil }
        if at > draft.startIndex {
            let before = draft[draft.index(before: at)]
            if before.isLetter || before.isNumber { return nil }
        }
        let after = draft[draft.index(after: at)...]
        if after.contains(where: { $0.isWhitespace || $0.isNewline }) { return nil }
        return at..<draft.endIndex
    }

    private var mentionSuggestions: [VoiceAgent] {
        guard let range = activeMentionRange else { return [] }
        let query = String(draft[draft.index(after: range.lowerBound)...]).lowercased()
        let all = voice.agents
        if query.isEmpty { return all }
        return all.filter {
            $0.name.lowercased().contains(query) || $0.computer.lowercased().contains(query)
        }
    }

    private func insertMention(_ agent: VoiceAgent) {
        guard let range = activeMentionRange else { return }
        draft.replaceSubrange(range, with: "@\(agent.name) ")
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let pending = attachments
        guard (!text.isEmpty || !pending.isEmpty), !isUploading else { return }
        draft = ""
        attachments = []
        pinnedToBottom = true
        scrollToBottomNonce &+= 1
        if pending.isEmpty {
            voice.send(text)
            return
        }
        isUploading = true
        let initialStatus = pending.first?.isVideo == true ? "Uploading video…" : "Uploading image…"
        uploadingPreview = (
            text: text,
            thumbnails: pending.map(\.thumbnail),
            videoFlags: pending.map(\.isVideo),
            videoURLs: pending.map(\.fileURL),
            status: initialStatus
        )
        Task {
            do {
                try await voice.send(text, images: pending) { status in
                    if var current = uploadingPreview {
                        current.status = status
                        uploadingPreview = current
                    }
                }
                isUploading = false
                uploadingPreview = nil
            } catch {
                isUploading = false
                uploadingPreview = nil
                if draft.isEmpty { draft = text }
                attachments.insert(contentsOf: pending, at: 0)
                uploadError = error.localizedDescription
            }
        }
    }
}

private struct TagBadge: View {
    let label: String
    let color: Color

    var body: some View {
        Text(label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .overlay(Capsule().strokeBorder(color.opacity(0.32), lineWidth: 0.75))
    }
}

private struct TranscriptRow: View {
    @Environment(VoiceModel.self) private var voice
    let line: VoiceLine

    var body: some View {
        switch line.role {
        case .you:
            let pendingOutbox = voice.stream.isPendingConfirmation(key: line.key)
            let offline = voice.stream.place != .connected
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("You")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.crewAccent)
                    Spacer()
                    if pendingOutbox {
                        if offline {
                            Label("Waiting for connection", systemImage: "wifi.slash")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.orange)
                        } else {
                            HStack(spacing: 4) {
                                ProgressView().controlSize(.mini)
                                Text("Sending…")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else if line.at > 0 {
                        Text(clock(line.at)).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                SentImageStrip(paths: line.images)
                if !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    MarkdownView(text: line.text)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.crewAccent.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        pendingOutbox && offline ? Color.orange.opacity(0.45) : Color.crewAccent.opacity(0.20),
                        lineWidth: 0.75
                    )
            )

        case .supervisor:
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Supervisor")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.crewAccent)
                    Spacer()
                    if line.at > 0 {
                        Text(clock(line.at)).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                MarkdownView(text: line.text)
            }
            .padding(.vertical, 2)

        case .action:
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: "arrow.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.crewAccent)
                Text(line.text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                if line.at > 0 {
                    Text(clock(line.at)).font(.caption2).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.secondary.opacity(0.16), lineWidth: 0.75))

        case .notice:
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: "bell")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(line.text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if line.at > 0 {
                    Text(clock(line.at)).font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
    }
}

/// One thing in the Supervisor's stream.
enum StreamRow: Identifiable {
    case line(VoiceLine)
    case event(JSON)
    case decision(JSON)

    var id: String {
        switch self {
        case .line(let line): return line.key ?? "line-\(line.id)"
        case .event(let entry), .decision(let entry): return entry["key"].string ?? ""
        }
    }

    var at: Double {
        switch self {
        case .line(let line): return line.at
        case .event(let entry), .decision(let entry): return entry["at"].number ?? 0
        }
    }
}

private func clock(_ ms: Double?) -> String {
    guard let ms, ms > 0 else { return "" }
    return Date(timeIntervalSince1970: ms / 1000).formatted(date: .omitted, time: .shortened)
}

private func route(_ item: JSON) -> String {
    "\(item["from"].string ?? "") → \(item["to"].string ?? "")"
}

/// An agent finished, needs you, or failed.
private struct EventRow: View {
    @Environment(VoiceModel.self) private var voice
    let entry: JSON

    var body: some View {
        let event = entry["event"].string ?? ""
        let agent = entry["agent"].string ?? ""
        let computer = entry["computer"].string ?? ""
        let tone: Color = event == "failed" ? .red : event == "needsYou" ? .orange : .green
        let badge = event == "failed" ? "Failed" : event == "needsYou" ? "Needs you" : "Finished"

        HStack(spacing: 0) {
            Rectangle()
                .fill(tone)
                .frame(width: 3)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Circle().fill(tone).frame(width: 7, height: 7)
                    Text(computer.isEmpty ? agent : "\(agent) · \(computer)")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    TagBadge(label: badge, color: tone)
                    Text(clock(entry["at"].number)).font(.caption2).foregroundStyle(.secondary)
                    if event != "finished", voice.stream.canAnswer(entry) {
                        Button("Show") { voice.stream.show(entry) }
                            .font(.caption.weight(.medium))
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                }
                if let detail = entry["detail"].string, !detail.isEmpty {
                    MarkdownView(text: detail, font: .caption, inlineOnly: true, lineLimit: 3)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
        }
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(event == "finished" ? Color.secondary.opacity(0.18) : tone.opacity(0.42))
        )
    }
}

/// A decision: a structured card with buttons while it's open, then a line
/// saying how it ended.
private struct DecisionRow: View {
    @Environment(VoiceModel.self) private var voice
    let entry: JSON

    var body: some View {
        let item = entry["item"]
        let state = entry["state"].string ?? ""
        let message = item["kind"] == "message"
        let action = item["kind"] == "action"
        let question = !message && !action
        let reason = item["reason"].string ?? ""
        let isOpen = state == "open"
        let tone: Color = !isOpen ? .secondary : (reason == "destructive" ? .red : .orange)

        if isOpen || state == "queued" {
            HStack(spacing: 0) {
                Rectangle()
                    .fill(tone)
                    .frame(width: 3)
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 6) {
                        TagBadge(label: message ? "Message" : action ? "Confirm" : "Prompt", color: tone)
                        Text(message ? route(item)
                             : action ? "Supervisor asks to confirm"
                             : "\(item["agent"].string ?? "") asks")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(clock(entry["at"].number)).font(.caption2).foregroundStyle(.secondary)
                        if question, voice.stream.canAnswer(item) {
                            Button("Show") { voice.stream.show(item) }
                                .font(.caption.weight(.medium))
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                    }

                    if isOpen, let warning = reasonWarning(message: message, action: action, reason: reason, item: item) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                            Text(warning)
                                .font(.caption.weight(.medium))
                        }
                        .foregroundStyle(tone)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(tone.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }

                    let bodyText = (message ? item["text"].string : action ? item["summary"].string : item["question"].string) ?? ""
                    MarkdownView(text: bodyText, font: .callout)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.secondary.opacity(0.18)))

                    if state == "queued" {
                        Text("Approved. Waiting until \(item["to"].string ?? "it") is idle.")
                            .font(.caption).foregroundStyle(.secondary)
                    }

                    if action ? (voice.stream.place == .connected || voice.stream.canAnswer(item)) : voice.stream.canAnswer(item) {
                        if message {
                            HStack(spacing: 8) {
                                if isOpen {
                                    Button("Send") { voice.stream.approve(entry, ok: true) }
                                        .buttonStyle(.borderedProminent)
                                }
                                Button(isOpen ? "Decline" : "Cancel") { voice.stream.approve(entry, ok: false) }
                                    .buttonStyle(.bordered)
                            }
                            .font(.callout)
                        } else if action {
                            HStack(spacing: 8) {
                                Button("Approve") { voice.stream.approveAction(entry, ok: true) }
                                    .buttonStyle(.borderedProminent)
                                Button("Decline") { voice.stream.approveAction(entry, ok: false) }
                                    .buttonStyle(.bordered)
                            }
                            .font(.callout)
                        } else {
                            // Vertical stacked full-width wrapped options so long prompt labels never truncate.
                            VStack(spacing: 6) {
                                ForEach(Array(item["choices"].array.enumerated()), id: \.offset) { idx, choice in
                                    Button {
                                        voice.stream.answer(entry, choice: choice)
                                    } label: {
                                        HStack(alignment: .top, spacing: 8) {
                                            Text(choice["choice"].string ?? "\(idx + 1)")
                                                .font(.caption2.monospaced().weight(.semibold))
                                                .foregroundStyle(idx == 0 ? .white : .secondary)
                                                .frame(minWidth: 20, minHeight: 20)
                                                .background(idx == 0 ? Color.crewAccent : Color.secondary.opacity(0.16),
                                                            in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(choice["label"].string ?? "")
                                                    .font(.callout.weight(idx == 0 ? .medium : .regular))
                                                    .foregroundStyle(.primary)
                                                    .multilineTextAlignment(.leading)
                                                    .fixedSize(horizontal: false, vertical: true)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                if let desc = choice["description"].string, !desc.isEmpty {
                                                    Text(desc)
                                                        .font(.caption)
                                                        .foregroundStyle(.secondary)
                                                        .multilineTextAlignment(.leading)
                                                        .fixedSize(horizontal: false, vertical: true)
                                                        .frame(maxWidth: .infinity, alignment: .leading)
                                                }
                                            }
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 8)
                                        .background(idx == 0 ? Color.crewAccent.opacity(0.10) : Color.secondary.opacity(0.06),
                                                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                .strokeBorder(idx == 0 ? Color.crewAccent.opacity(0.45) : Color.secondary.opacity(0.20))
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    } else {
                        Text("Answer it from a computer, or connect to \(item["computer"].string ?? "its computer").")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(12)
            }
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isOpen ? tone.opacity(0.55) : Color.secondary.opacity(0.2)))
        } else {
            let what = message ? route(item) : action ? (item["summary"].string ?? "") : ""
            let negative = state == "declined" || state == "cancelled" || state == "failed"
            let positive = state == "approved" || state == "delivered" || state == "answered"
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: negative ? "xmark" : "checkmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(state == "failed" ? Color.red : positive ? Color.green : Color.secondary)
                Text(action ? (state == "approved" ? "Approved: \(what)"
                               : state == "declined" ? "Declined: \(what)"
                               : state == "failed" ? "Failed: \(what) (\(entry["detail"].string ?? ""))"
                               : "\(what): no longer waiting")
                     : state == "declined" ? "Declined \(what)"
                     : state == "cancelled" ? "Cancelled \(what)"
                     : state == "delivered" ? "Delivered \(what)"
                     : state == "answered" ? "Answered “\(entry["detail"].string ?? "")” to \(item["agent"].string ?? "")"
                     : message ? "\(what): no longer waiting"
                     : "\(item["agent"].string ?? "")'s question was answered elsewhere")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(clock(entry["ended"].number)).font(.caption2).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.secondary.opacity(0.14), lineWidth: 0.75))
        }
    }

    private func reasonWarning(message: Bool, action: Bool, reason: String, item: JSON) -> String? {
        if message {
            switch reason {
            case "many": return "\(item["from"].string ?? "This agent") has sent a lot of messages lately."
            case "destructive": return "This message looks destructive."
            case "unprompted": return "\(item["to"].string ?? "This agent") runs without permission prompts."
            default: return nil
            }
        }
        if action {
            switch reason {
            case "running": return "This agent is currently running."
            case "busy": return "This agent is currently busy."
            case "unprompted": return "This agent will run without permission prompts."
            default: return nil
            }
        }
        return nil
    }
}

/// Voice settings, as a sheet of its own.
struct VoiceSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VoiceSettingsView()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
    }
}

/// The Gemini API key, and the voice.
struct VoiceSettingsView: View {
    @Environment(VoiceModel.self) private var voice
    @Environment(ConfigModel.self) private var config
    @State private var key = ""
    @State private var replacing = false
    @State private var saveFailed = false
    @FocusState private var keyFocused: Bool

    @Environment(AppModel.self) private var app
    @State private var confirmingClear = false

    var body: some View {
            Form {
                Section {
                    Picker("Kept on", selection: Binding(get: { config.supervisorPrimary }, set: { config.supervisorPrimary = $0 })) {
                        Text("The first computer").tag("")
                        ForEach(app.computers, id: \.id) { Text($0.name).tag($0.id) }
                    }
                    Button("Clear history…", role: .destructive) { confirmingClear = true }
                } header: {
                    Text("History")
                } footer: {
                    switch voice.stream.place {
                    case .connected:
                        Text("Every phone and window shows the same Supervisor history, kept on \(voice.stream.computerName). Pick a computer that's always on.")
                    case .old:
                        Text("\(voice.stream.computerName)'s crewd is too old to keep history. Update Crew there.")
                    case .offline:
                        Text("\(voice.stream.computerName) isn't connected. What's new is saved on this phone until it's back.")
                    }
                }
                .confirmationDialog("Clear the Supervisor's history on every device?", isPresented: $confirmingClear,
                                    titleVisibility: .visible) {
                    Button("Clear history", role: .destructive) { voice.clearTranscript() }
                }

                Section {
                    Picker("Runs with", selection: Binding(
                        get: { config.supervisorAgent },
                        set: { config.supervisorAgent = $0; voice.stream.syncSupervisorConfig() }
                    )) {
                        Text("Claude Code").tag("claude")
                        Text("Codex").tag("codex")
                        Text("Antigravity").tag("agy")
                    }
                    if config.supervisorAgent == "claude" || config.supervisorAgent == "codex" {
                        let presets: [(String, String)] = config.supervisorAgent == "claude"
                            ? [("", "Default"), ("sonnet", "sonnet"), ("opus", "opus"), ("haiku", "haiku")]
                            : [("", "Default"), ("gpt-5.4", "gpt-5.4"), ("o3", "o3")]
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(presets, id: \.0) { id, label in
                                    Button(label) {
                                        config.supervisorModel = id
                                        voice.stream.syncSupervisorConfig()
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(config.supervisorModel == id ? .accentColor : .secondary)
                                }
                            }
                        }
                    }
                    TextField(config.supervisorAgent == "claude" ? "Model ID (e.g. sonnet, opus)" : "Model (optional)", text: Binding(
                        get: { config.supervisorModel },
                        set: { config.supervisorModel = $0; voice.stream.syncSupervisorConfig() }
                    ))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                } header: {
                    Text("Agent")
                } footer: {
                    switch voice.stream.supervisorState {
                    case "error":
                        Text(voice.stream.supervisorError.isEmpty ? "The Supervisor ran into an error." : voice.stream.supervisorError)
                            .foregroundStyle(.red)
                    case "thinking":
                        Text("Supervisor is thinking on \(voice.stream.computerName)…")
                    case "old":
                        Text("\(voice.stream.computerName)'s crewd is too old to run the headless Supervisor. Update Crew there.")
                    case "offline":
                        Text("\(voice.stream.computerName) isn't connected.")
                    default:
                        Text("Runs headlessly on \(voice.stream.computerName) using your installed CLI, tools, and sign-in, plus Crew's fleet tools.")
                    }
                }

                Section {
                    if voice.hasKey && !replacing {
                        LabeledContent("Saved key", value: voice.keyHint ?? "")
                        Button("Replace key") { replacing = true }
                        Button("Remove key", role: .destructive) { voice.removeKey() }
                    } else {
                        SecureField("Paste your API key", text: $key)
                            .textContentType(.password)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($keyFocused)
                            .submitLabel(.done)
                            .onSubmit(save)
                        Button {
                            if let pasted = UIPasteboard.general.string { key = GeminiKey.clean(pasted) }
                        } label: {
                            Label("Paste", systemImage: "doc.on.clipboard")
                        }
                        Button("Save key", action: save)
                            .disabled(GeminiKey.clean(key).isEmpty)
                    }
                } header: {
                    Text("Gemini API key")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if saveFailed { Text("The keychain didn't take the key. Try again.").foregroundStyle(.orange) }
                        Text("Voice uses Google's Gemini Live with your own key, so the conversation is between this phone and Google. Make a key at aistudio.google.com/apikey, keep it in your password manager, and paste it here. It's kept in this phone's keychain and never leaves it except to Google.")
                    }
                }

                Section {
                    Picker("Voice", selection: Binding(get: { config.voiceName }, set: { config.voiceName = $0 })) {
                        ForEach(GeminiLive.voices, id: \.self) { Text($0).tag($0) }
                    }
                    Picker("Language", selection: Binding(get: { config.voiceLanguage }, set: { config.voiceLanguage = $0 })) {
                        Text("Automatic: \(Self.name(GeminiLive.language().code))").tag("")
                        ForEach(Self.languages, id: \.self) { Text(Self.name($0)).tag($0) }
                    }
                    Stepper(value: Binding(get: { Int(config.fontSize) }, set: { config.fontSize = Double($0) }), in: 8...22) {
                        LabeledContent("Terminal text size", value: "\(Int(config.fontSize)) pt")
                    }
                    TerminalDisplayPickers()
                } footer: {
                    Text("Settings are stored in flat config files and synced with your Crew hub, so any agent can view or edit them.")
                }

                Section("How it works") {
                    Label("Tap the waveform in the top bar and talk: “What's everyone doing?”, “Tell crew to run the tests”, “Approve it”.", systemImage: "waveform")
                    Label("It tells you when an agent needs you or finishes. Before anything that deletes, force-pushes or overwrites, it reads it back and waits for a yes.", systemImage: "checkmark.shield")
                    Label("It keeps going with the phone locked and AirPods in. Stop it from the bar at the bottom.", systemImage: "airpodspro")
                }
                .font(.callout)
            }
            .navigationTitle("Supervisor settings")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { if !voice.hasKey { keyFocused = true } }
    }

    /// "English (United Kingdom)", in the phone's language.
    private static func name(_ code: String) -> String {
        Locale.current.localizedString(forIdentifier: code.replacingOccurrences(of: "-", with: "_")) ?? code
    }

    private static let languages = GeminiLive.languages.sorted { name($0).localizedCompare(name($1)) == .orderedAscending }

    private func save() {
        guard !GeminiKey.clean(key).isEmpty else { return }
        saveFailed = !voice.saveKey(key)
        if !saveFailed {
            key = ""
            replacing = false
        }
    }
}
