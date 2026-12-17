import CrewKit
import SwiftUI

/// One agent: its terminal, and a way to answer it.
struct AgentView: View {
    let ref: AgentRef
    @Environment(AppModel.self) private var model
    @Environment(VoiceModel.self) private var voice
    @Environment(\.dismiss) private var dismiss
    @State private var reviewing: JSON?
    @State private var checkTerminal = false
    @State private var typing = false
    @State private var composing = false
    @State private var typeRequest = 0
    @State private var renaming = false
    @State private var closing = false
    @State private var newName = ""
    @State private var voiceMode = false
    @AppStorage("sessionDisplayModeV2") private var displayModeRaw = SessionDisplayMode.chat.rawValue

    private var displayMode: SessionDisplayMode {
        SessionDisplayMode(rawValue: displayModeRaw) ?? .chat
    }

    private var displayModeBinding: Binding<SessionDisplayMode> {
        Binding(
            get: { displayMode },
            set: { next in
                voiceMode = false
                displayModeRaw = next.rawValue
            }
        )
    }

    var body: some View {
        if let host = model.host(ref.computer) {
            content(host)
        } else {
            ContentUnavailableView("This computer was removed", systemImage: "server.rack")
        }
    }

    @ViewBuilder
    private func content(_ host: HostModel) -> some View {
        let agent = host.agent(ref.agent)
        VStack(spacing: 0) {
            if let problem = host.problem {
                Banner(text: problem, action: "Try again") { host.connect() }
            } else if let agent, !agent.error.isEmpty {
                Banner(text: agent.error, action: "Restart") { host.restart(agent.id) }
            }
            if !(displayMode == .terminal && typing && !voiceMode) {
                HStack(spacing: 10) {
                    Picker("Session view", selection: displayModeBinding) {
                        ForEach(SessionDisplayMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)

                    let voiceActiveHere = voice.isVoiceActive(for: .agent(ref))
                    Button {
                        typing = false
                        voiceMode.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "waveform")
                                .symbolEffect(.variableColor.iterative, isActive: voiceActiveHere && !voice.muted)
                            Text("Voice")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle((voiceMode || voiceActiveHere) ? Color.white : Color.crewAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            (voiceMode || voiceActiveHere) ? Color.crewAccent : Color.crewAccent.opacity(0.12),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(voiceMode ? "Exit voice chat" : "Voice chat with \(agent?.name ?? "agent")")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.bar)
                Divider()
            }
            if voiceMode {
                SessionVoiceStage(
                    host: host,
                    ref: ref,
                    onSwitchToChat: {
                        voiceMode = false
                        displayModeRaw = SessionDisplayMode.chat.rawValue
                    },
                    onSwitchToTerminal: {
                        voiceMode = false
                        displayModeRaw = SessionDisplayMode.terminal.rawValue
                    }
                )
            } else if displayMode == .terminal {
                TerminalView(host: host, id: ref.agent, onTyping: { typing = $0 }, onMessage: { composing = true },
                             typeRequest: typeRequest)
                // Typing, the keyboard's own strip takes over.
                if !typing {
                    Divider()
                    HStack {
                        if let agent, host.state == .connected, agent.needsYou,
                           let token = agent.observation["request"]["id"].string, !token.isEmpty {
                            Button("Review") { reviewing = agent.observation["request"] }
                                .foregroundStyle(.orange)
                            Spacer()
                        }
                        Button { typeRequest += 1 } label: { Label("Type", systemImage: "keyboard") }
                        Spacer()
                        Button { composing = true } label: { Label("Message", systemImage: "mic") }
                            .accessibilityLabel("Message or dictate")
                    }
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.bar)
                }
            } else {
                SessionFeedContainer(
                    host: host,
                    id: ref.agent,
                    onSwitchToTerminal: { displayModeRaw = SessionDisplayMode.terminal.rawValue },
                    onStartVoice: { voiceMode = true }
                )
            }
        }
        .confirmationDialog(reviewing?["question"].string ?? "Review", isPresented: Binding(
            get: { reviewing != nil }, set: { if !$0 { reviewing = nil } }
        ), titleVisibility: .visible, presenting: reviewing) { prompt in
            // The dialog keeps its original request even if the terminal changes.
            ForEach(prompt["choices"].array, id: \.text) { option in
                if let label = option["label"].string, let choice = option["choice"].string,
                   let request = prompt["id"].string {
                    Button(label) {
                        host.connection.answer(ref.agent, requestID: request, choice: choice) { ok in
                            if !ok { checkTerminal = true }
                        }
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Check the terminal before trying again", isPresented: $checkTerminal) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Crew couldn’t verify that this answer was submitted.")
        }
        .sheet(isPresented: $composing) { MessageSheet(host: host, id: ref.agent) }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(agent?.name ?? "").font(.headline).lineLimit(1)
                    Text(subtitle(host, agent)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Rename", systemImage: "pencil") {
                        newName = agent?.name ?? ""
                        renaming = true
                    }
                    Button("Restart", systemImage: "arrow.clockwise") { host.restart(ref.agent) }
                    Button("Close", systemImage: "xmark", role: .destructive) { closing = true }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .onAppear {
            host.view(ref.agent)
            if voice.isVoiceActive(for: .agent(ref)) {
                voiceMode = true
            }
        }
        .onDisappear { host.unview(ref.agent) }
        .onChange(of: displayModeRaw) { _, newValue in
            if newValue != SessionDisplayMode.terminal.rawValue { typing = false }
        }
        .onChange(of: agent == nil) { _, gone in
            // Closed, here or elsewhere.
            if gone && host.state == .connected { dismiss() }
        }
        .alert("Rename", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Rename") { host.rename(ref.agent, to: newName) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Close \(agent?.name ?? "")?", isPresented: $closing, titleVisibility: .visible) {
            Button("Close", role: .destructive) { host.close(ref.agent) }
        } message: {
            Text("This stops the agent and forgets it.")
        }
    }

    private func subtitle(_ host: HostModel, _ agent: Agent?) -> String {
        guard let agent else { return host.name }
        let detail = agent.title.isEmpty ? host.displayPath(agent.directory) : agent.title
        return "\(host.name) · \(detail)"
    }
}

private struct Banner: View {
    var text: String
    var action: String
    var perform: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(text).font(.callout)
            Spacer()
            Button(action, action: perform).font(.callout.weight(.semibold))
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.orange.opacity(0.15))
    }
}
