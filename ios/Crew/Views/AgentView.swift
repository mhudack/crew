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
    @State private var renaming = false
    @State private var closing = false
    @State private var newName = ""
    @State private var voiceMode = false
    @AppStorage("sessionDisplayModeV2") private var displayModeRaw = SessionDisplayMode.chat.rawValue

    private var displayMode: SessionDisplayMode {
        SessionDisplayMode(rawValue: displayModeRaw) ?? .chat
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
            if let progress = host.installProgress {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(progress).font(.callout)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.vertical, 10)
                .background(.blue.opacity(0.12))
            } else if let problem = host.problem {
                if host.canInstallCrewd {
                    Banner(text: problem, action: host.isIncompatibleCrewd ? "Update crewd" : "Install crewd") {
                        host.installCrewd()
                    }
                } else {
                    Banner(text: problem, action: "Try again") { host.connect() }
                }
            } else if let agent, !agent.error.isEmpty {
                Banner(text: agent.error, action: "Restart") { host.restart(agent.id) }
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
                TerminalView(host: host, id: ref.agent, onTyping: { typing = $0 }, onMessage: { composing = true })
                    .overlay(alignment: .bottomLeading) {
                        if !typing, let agent, host.state == .connected, agent.needsYou,
                           let token = agent.observation["request"]["id"].string, !token.isEmpty {
                            Button {
                                reviewing = agent.observation["request"]
                            } label: {
                                Label("Review", systemImage: "hand.raised.fill")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(Color.orange, in: Capsule())
                                    .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
                            }
                            .padding(12)
                        }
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
                Button {
                    newName = agent?.name ?? ""
                    renaming = true
                } label: {
                    VStack(spacing: 0) {
                        Text(agent?.name ?? "").font(.headline).foregroundStyle(.primary).lineLimit(1)
                        Text(subtitle(host, agent)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Rename \(agent?.name ?? "session")")
                .accessibilityHint("Double-tap to rename this session")
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                let showingTerminal = !voiceMode && displayMode == .terminal
                Button {
                    voiceMode = false
                    displayModeRaw = (showingTerminal ? SessionDisplayMode.chat : SessionDisplayMode.terminal).rawValue
                } label: {
                    Image(systemName: showingTerminal ? "bubble.left.and.bubble.right" : "terminal")
                }
                .accessibilityLabel(showingTerminal ? "Switch to Chat" : "Switch to Terminal")

                let voiceActiveHere = voice.isVoiceActive(for: .agent(ref))
                Menu {
                    Section {
                        Button {
                            typing = false
                            voiceMode.toggle()
                        } label: {
                            Label(
                                voiceMode ? "Exit Voice" : "Voice",
                                systemImage: (voiceMode || voiceActiveHere) ? "waveform.circle.fill" : "waveform"
                            )
                        }
                        Button("Restart", systemImage: "arrow.clockwise") { host.restart(ref.agent) }
                    }
                    Section {
                        Button("Rename", systemImage: "pencil") {
                            newName = agent?.name ?? ""
                            renaming = true
                        }
                        Button("Close", systemImage: "xmark", role: .destructive) { closing = true }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Session options")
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
