import CrewKit
import SwiftUI

/// Home: Supervisor at the top, followed by a flat, user-ordered list of every
/// session across all computers.
struct AgentsView: View {
    @Environment(AppModel.self) private var model
    @Environment(ConfigModel.self) private var config
    @Environment(SyncModel.self) private var sync
    @Environment(VoiceModel.self) private var voice
    @State private var showingComputers = false
    @State private var showingNewAgent = false
    @State private var renaming: AppModel.Entry?
    @State private var closing: AppModel.Entry?
    @State private var newName = ""

    var body: some View {
        Group {
            if model.computers.isEmpty {
                welcome
            } else {
                list
            }
        }
        .navigationTitle("Crew")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { showingComputers = true } label: { Image(systemName: "server.rack") }
                    .accessibilityLabel("Computers")
            }
            if model.orderedEntries.count > 1 {
                ToolbarItem(placement: .topBarTrailing) {
                    EditButton()
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { showingNewAgent = true } label: { Image(systemName: "plus") }
                    .disabled(model.connectedHosts.isEmpty)
                    .accessibilityLabel("New agent")
            }
        }
        .sheet(isPresented: $showingComputers) { ComputersView() }
        .sheet(isPresented: $showingNewAgent) { NewAgentView() }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") {
                if let entry = renaming { entry.host.rename(entry.agent.id, to: newName) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(
            closing.map { "Close \($0.agent.name)?" } ?? "",
            isPresented: Binding(get: { closing != nil }, set: { if !$0 { closing = nil } }),
            titleVisibility: .visible
        ) {
            Button("Close", role: .destructive) {
                if let entry = closing { entry.host.close(entry.agent.id) }
            }
        } message: {
            Text("This stops the agent and forgets it.")
        }
    }

    private var welcome: some View {
        ContentUnavailableView {
            Label("No computers yet", systemImage: "server.rack")
        } description: {
            Text("Add a computer that runs Crew's agents, and watch and answer them from here.")
        } actions: {
            Button("Add a computer") { showingComputers = true }
                .buttonStyle(.borderedProminent)
        }
    }

    private var list: some View {
        let entries = model.orderedEntries
        let hostNotices = model.orderedHosts.filter { $0.problem != nil || ($0.state == .connecting && $0.agents.isEmpty) }

        return List {
            Section {
                NavigationLink(value: AppRoute.supervisor) {
                    SupervisorHomeRow()
                }
                .deleteDisabled(true)
                .moveDisabled(true)
                .contextMenu {
                    let supervisorVoiceOn = voice.isVoiceActive(for: .supervisor)
                    Button(supervisorVoiceOn ? "Turn voice off" : "Turn voice on",
                           systemImage: supervisorVoiceOn ? "waveform.slash" : "waveform") {
                        voice.toggleVoice(for: .supervisor)
                    }
                    Button("Supervisor settings", systemImage: "gearshape") {
                        voice.openSettings()
                    }
                }
            }

            Section {
                if entries.isEmpty {
                    if hostNotices.isEmpty {
                        Text("No sessions yet. Tap + to start one.")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(entries) { entry in
                        row(entry)
                    }
                    .onMove { source, destination in
                        model.moveSessions(from: source, to: destination)
                    }
                }
            }

            if !hostNotices.isEmpty {
                Section("Computers") {
                    ForEach(hostNotices, id: \.computer.id) { host in
                        if let problem = host.problem {
                            HStack(alignment: .center, spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(host.name).font(.subheadline.weight(.medium))
                                    Text(problem).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Button("Try again") { host.connect() }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                            .padding(.vertical, 2)
                        } else {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.mini)
                                Text("Connecting to \(host.name)…")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .deleteDisabled(true)
                    .moveDisabled(true)
                }
            }
        }
        .refreshable {
            model.connectAll()
            await sync.syncNow()
        }
    }

    private func row(_ entry: AppModel.Entry) -> some View {
        NavigationLink(value: AppRoute.agent(entry.id)) {
            AgentRow(entry: entry)
        }
        .deleteDisabled(true)
        .swipeActions(edge: .trailing) {
            Button("Close", role: .destructive) { closing = entry }
            Button("Restart") { entry.host.restart(entry.agent.id) }
                .tint(.orange)
        }
        .contextMenu {
            Button("Rename", systemImage: "pencil") {
                newName = entry.agent.name
                renaming = entry
            }
            Button("Restart", systemImage: "arrow.clockwise") { entry.host.restart(entry.agent.id) }
            Button("Close", systemImage: "xmark", role: .destructive) { closing = entry }
        }
    }
}

struct AgentRow: View {
    @Environment(VoiceModel.self) private var voice
    var entry: AppModel.Entry

    var body: some View {
        let agent = entry.agent
        let voiceActive = voice.isVoiceActive(for: .agent(entry.id))
        HStack(spacing: 12) {
            StatusDot(status: agent.status)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(agent.name).font(.body.weight(.medium)).lineLimit(1)
                    if voiceActive {
                        Image(systemName: "waveform")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.crewAccent)
                            .symbolEffect(.variableColor.iterative, isActive: !voice.muted)
                    }
                    if agent.skipPermissions {
                        Image(systemName: "exclamationmark.shield")
                            .font(.caption).foregroundStyle(.orange)
                            .accessibilityLabel("Runs without permission prompts")
                    }
                }
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(agent.needsYou ? .orange : .secondary)
                    .lineLimit(agent.needsYou ? 2 : 1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 3) {
                Text(entry.host.name)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color(.secondarySystemFill), in: Capsule())
                Text(agent.agentName)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 1)
    }

    private var subtitle: String {
        let agent = entry.agent
        if !agent.error.isEmpty { return agent.error }
        if agent.needsYou && !agent.message.isEmpty {
            return agent.message
        }
        return agent.title.isEmpty ? entry.host.displayPath(agent.directory) : agent.title
    }
}

private struct SupervisorHomeRow: View {
    @Environment(VoiceModel.self) private var voice
    @Environment(ConfigModel.self) private var config

    private var openDecisions: Int {
        voice.stream.entries.filter { $0["kind"] == "decision" && $0["state"] == "open" }.count
    }

    private var isVoiceActive: Bool {
        voice.isVoiceActive(for: .supervisor)
    }

    private var isThinking: Bool {
        voice.stream.supervisorState == "thinking"
            || (isVoiceActive && (voice.state == .thinking || voice.state == .connecting))
    }

    private var dotStatus: Agent.Status {
        if isVoiceActive, case .error = voice.state { return .failed }
        if !voice.stream.supervisorError.isEmpty { return .failed }
        if isThinking || isVoiceActive { return .busy }
        if openDecisions > 0 { return .attention }
        return voice.stream.place == .connected ? .running : .notStarted
    }

    private var subtitle: String {
        if isVoiceActive, case .error(let reason) = voice.state, !reason.isEmpty { return reason }
        if !voice.stream.supervisorError.isEmpty { return voice.stream.supervisorError }
        if isThinking { return "Thinking…" }
        if isVoiceActive {
            return voice.muted ? "Voice muted" : voice.state.label
        }
        if openDecisions > 0 {
            return openDecisions == 1 ? "1 decision waiting for you" : "\(openDecisions) decisions waiting for you"
        }
        if let last = voice.transcript.last(where: { $0.role == .supervisor || $0.role == .you }) {
            let clean = last.text
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                return last.role == .you ? "You: \(clean)" : clean
            }
        }
        return "Ask what everyone is doing or dispatch work"
    }

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.crewAccent.opacity(isVoiceActive || isThinking ? 0.18 : 0.11))
                    .frame(width: 32, height: 32)
                Image(systemName: isVoiceActive ? "waveform" : "sparkles")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.crewAccent)
                    .symbolEffect(.variableColor.iterative, isActive: isVoiceActive && !voice.muted)
            }
            .overlay(alignment: .bottomTrailing) {
                StatusDot(status: dotStatus)
                    .overlay(Circle().stroke(Color(.secondarySystemGroupedBackground), lineWidth: 1.5))
                    .offset(x: 2, y: 2)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Supervisor")
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    if openDecisions > 0 {
                        Text("\(openDecisions)")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(.orange, in: Capsule())
                    }
                }
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(openDecisions > 0 ? .orange : .secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 0)

            Text(isVoiceActive ? "voice" : config.supervisorAgent)
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
    }
}
