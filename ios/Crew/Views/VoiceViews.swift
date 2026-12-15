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

/// The toolbar's Supervisor button: opens the Supervisor chat (typed or voice).
/// Long-press to jump straight into voice or settings.
struct VoiceButton: View {
    @Environment(VoiceModel.self) private var voice

    var body: some View {
        Button {
            voice.showingTranscript = true
        } label: {
            Image(systemName: voice.voiceOn ? "waveform.circle.fill" : "bubble.left.and.text.bubble.right")
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(voice.voiceOn ? Color.crewAccent : Color.primary)
        }
        .accessibilityLabel("Supervisor")
        .contextMenu {
            Button(voice.voiceOn ? "Turn voice off" : "Turn voice on",
                   systemImage: voice.voiceOn ? "waveform.slash" : "waveform") {
                voice.toggle()
            }
            Button("Supervisor settings", systemImage: "gearshape") { voice.openSettings() }
        }
    }
}

/// While voice is on (or there's a Supervisor error): what it's doing, the last
/// thing said, and mute, open Supervisor, and stop.
struct VoiceBar: View {
    @Environment(VoiceModel.self) private var voice

    var body: some View {
        if voice.voiceOn || isError {
            HStack(spacing: 12) {
                Image(systemName: voice.state.symbol)
                    .font(.title3)
                    .foregroundStyle(voice.state.color)
                    .symbolEffect(.variableColor.iterative, isActive: voice.state == .speaking || voice.state == .listening && !voice.muted)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(voice.muted && voice.voiceOn ? "Muted" : voice.state.label)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                    if let last = voice.transcript.last(where: { $0.role != .action }) {
                        Text(last.text).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if voice.voiceOn, !voice.diagnostics.isEmpty {
                        // While voice is new: where the sound gets to.
                        Text(voice.diagnostics).font(.caption2.monospaced()).foregroundStyle(.tertiary).lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { voice.showingTranscript = true }
                if voice.voiceOn {
                    Button { voice.toggleMute() } label: {
                        Image(systemName: voice.muted ? "mic.slash.fill" : "mic.fill")
                            .foregroundStyle(voice.muted ? Color.orange : Color.primary)
                    }
                    .accessibilityLabel(voice.muted ? "Unmute" : "Mute")
                } else {
                    Button("Settings") { voice.openSettings() }.font(.callout.weight(.medium))
                }
                Button { voice.showingTranscript = true } label: { Image(systemName: "text.bubble") }
                    .accessibilityLabel("Supervisor")
                Button { voice.stop() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .accessibilityLabel(voice.voiceOn ? "Stop voice" : "Dismiss")
            }
            .font(.title3)
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.bottom, 4)
        }
    }

    private var isError: Bool {
        if case .error = voice.state { return true }
        return false
    }
}

/// One conversation with the Supervisor: typed messages with `@mentions`, or
/// live voice toggled right in the sheet.
struct TranscriptView: View {
    @Environment(VoiceModel.self) private var voice
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var confirmingClear = false
    @FocusState private var inputFocused: Bool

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

    private var waiting: Int {
        voice.stream.entries.filter { $0["kind"] == "decision" && $0["state"] == "open" }.count
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { reader in
                List {
                    if voice.stream.place != .connected {
                        Text(voice.stream.place == .old
                             ? "History is kept on \(voice.stream.computerName), whose crewd is too old to keep it. Update it to see the same history everywhere."
                             : "History is kept on \(voice.stream.computerName), which isn't connected. What's new is saved here until it's back.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .listRowSeparator(.hidden)
                    }
                    if waiting > 0 {
                        Label(waiting == 1 ? "1 waiting for you" : "\(waiting) waiting for you", systemImage: "exclamationmark.circle.fill")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.orange)
                            .listRowSeparator(.hidden)
                    }
                    if rows.isEmpty {
                        Text("Ask what everyone is doing, tell an agent what to do, or answer one that's waiting. Type @ to mention an agent, or tap the waveform to talk. Agents finishing, needing you or failing show up here too.")
                            .foregroundStyle(.secondary)
                            .listRowSeparator(.hidden)
                    }
                    ForEach(rows) { row in
                        Group {
                            switch row {
                            case .line(let line): TranscriptRow(line: line)
                            case .event(let entry): EventRow(entry: entry)
                            case .decision(let entry): DecisionRow(entry: entry)
                            }
                        }
                        .id(row.id)
                        .listRowSeparator(.hidden)
                    }
                    if showThinking {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(voice.state == .connecting ? "Connecting…" : "Thinking…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .id("supervisor-thinking")
                        .listRowSeparator(.hidden)
                    }
                }
                .listStyle(.plain)
                .scrollDismissesKeyboard(.interactively)
                .onAppear {
                    voice.warmUp()
                    scrollToBottom(reader, animated: false)
                }
                .onDisappear { voice.panelClosed() }
                .onChange(of: rows.last?.id) { _, _ in scrollToBottom(reader, animated: true) }
                .onChange(of: voice.transcript.last?.text) { _, _ in scrollToBottom(reader, animated: false) }
                .onChange(of: showThinking) { _, _ in scrollToBottom(reader, animated: true) }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { composer }
            .navigationTitle("Supervisor")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        voice.toggle()
                    } label: {
                        Image(systemName: voice.voiceOn ? "waveform.circle.fill" : "waveform.circle")
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(voice.voiceOn ? Color.crewAccent : Color.primary)
                    }
                    .accessibilityLabel(voice.voiceOn ? "Turn voice off" : "Turn voice on")
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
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
        }
        .presentationDetents([.large, .medium])
        .confirmationDialog("Clear the Supervisor's history on every device?", isPresented: $confirmingClear,
                            titleVisibility: .visible) {
            Button("Clear history", role: .destructive) { voice.clearTranscript() }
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

    private func scrollToBottom(_ reader: ScrollViewProxy, animated: Bool) {
        let target: AnyHashable? = showThinking ? AnyHashable("supervisor-thinking") : rows.last.map { AnyHashable($0.id) }
        guard let target else { return }
        if animated {
            withAnimation { reader.scrollTo(target, anchor: .bottom) }
        } else {
            reader.scrollTo(target, anchor: .bottom)
        }
    }

    private var composer: some View {
        VStack(spacing: 0) {
            if voice.voiceOn || hasError {
                VoiceBar()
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
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Message the Supervisor, @ for an agent", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                    .focused($inputFocused)
                    .submitLabel(.send)
                    .onSubmit(send)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(canSend ? Color.crewAccent : Color.secondary.opacity(0.4))
                }
                .disabled(!canSend)
                .accessibilityLabel("Send")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(.bar)
    }

    private var hasError: Bool {
        if case .error = voice.state { return true }
        return false
    }

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
        guard !text.isEmpty else { return }
        draft = ""
        voice.send(text)
    }
}

private struct TranscriptRow: View {
    let line: VoiceLine

    var body: some View {
        switch line.role {
        case .you:
            HStack {
                Spacer(minLength: 40)
                Text(line.text)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color.crewAccent.opacity(0.15), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        case .supervisor:
            HStack {
                Text(line.text)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                Spacer(minLength: 40)
            }
        case .action:
            Label(line.text, systemImage: "wrench.and.screwdriver")
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
        case .notice:
            Label(line.text, systemImage: "bell")
                .font(.caption).foregroundStyle(.secondary)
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
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(event == "failed" ? Color.red : event == "needsYou" ? Color.orange : Color.green)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(event == "failed" ? "\(agent) stopped with a problem"
                         : event == "needsYou" ? "\(agent) needs you" : "\(agent) finished")
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    Text(clock(entry["at"].number)).font(.caption).foregroundStyle(.secondary)
                }
                if let detail = entry["detail"].string, !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
                if event != "finished", voice.stream.canAnswer(entry) {
                    Button("Show") { voice.stream.show(entry); voice.showingTranscript = false }
                        .font(.caption)
                        .buttonStyle(.bordered)
                }
            }
        }
    }
}

/// A decision: a card with buttons while it's open, then a line saying how
/// it ended.
private struct DecisionRow: View {
    @Environment(VoiceModel.self) private var voice
    let entry: JSON

    var body: some View {
        let item = entry["item"]
        let state = entry["state"].string ?? ""
        let message = item["kind"] == "message"
        let action = item["kind"] == "action"
        let reason = item["reason"].string ?? ""
        if state == "open" || state == "queued" {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(message ? route(item)
                         : action ? "Supervisor asks to confirm"
                         : "\(item["agent"].string ?? "") asks")
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    Text(clock(entry["at"].number)).font(.caption).foregroundStyle(.secondary)
                }
                if state == "open", let warning = reasonWarning(message: message, action: action, reason: reason, item: item) {
                    Text(warning)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Text((message ? item["text"].string : action ? item["summary"].string : item["question"].string) ?? "")
                    .lineLimit(10)
                if state == "queued" {
                    Text("Approved. Waiting until \(item["to"].string ?? "it") is idle.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if action ? (voice.stream.place == .connected || voice.stream.canAnswer(item)) : voice.stream.canAnswer(item) {
                    HStack {
                        if message {
                            if state == "open" {
                                Button("Send") { voice.stream.approve(entry, ok: true) }
                                    .buttonStyle(.borderedProminent)
                            }
                            Button(state == "open" ? "Decline" : "Cancel") { voice.stream.approve(entry, ok: false) }
                                .buttonStyle(.bordered)
                        } else if action {
                            Button("Approve") { voice.stream.approveAction(entry, ok: true) }
                                .buttonStyle(.borderedProminent)
                            Button("Decline") { voice.stream.approveAction(entry, ok: false) }
                                .buttonStyle(.bordered)
                        } else {
                            ForEach(Array(item["choices"].array.enumerated()), id: \.offset) { _, choice in
                                Button(choice["label"].string ?? "") { voice.stream.answer(entry, choice: choice) }
                                    .buttonStyle(.bordered)
                            }
                            Button("Show") { voice.stream.show(item); voice.showingTranscript = false }
                                .buttonStyle(.bordered)
                        }
                    }
                    .font(.callout)
                } else {
                    Text("Answer it from a computer, or connect to \(item["computer"].string ?? "its computer").")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(state == "open" ? Color.orange.opacity(0.7) : Color.secondary.opacity(0.2)))
        } else {
            let what = message ? route(item) : action ? (item["summary"].string ?? "") : ""
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: state == "declined" || state == "cancelled" || state == "failed" ? "xmark" : "checkmark")
                    .font(.caption).foregroundStyle(.secondary)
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
                Spacer()
                Text(clock(entry["ended"].number)).font(.caption).foregroundStyle(.secondary)
            }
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
                    TextField("Model (optional)", text: Binding(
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
                        Text("Runs headlessly on \(voice.stream.computerName) using your installed CLI and sign-in, restricted to Crew's fleet tools.")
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
