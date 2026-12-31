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
        let hostNotices = model.orderedHosts.filter {
            $0.isInstalling || $0.problem != nil || ($0.state == .connecting && $0.agents.isEmpty)
        }

        return List {
            Section {
                NavigationLink(value: AppRoute.supervisor) {
                    SupervisorHomeRow()
                }
                .listRowInsets(EdgeInsets(top: 7, leading: 12, bottom: 7, trailing: 12))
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
                        if let progress = host.installProgress {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.mini)
                                Text(progress)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        } else if let problem = host.problem {
                            HStack(alignment: .center, spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(host.name).font(.subheadline.weight(.medium))
                                    Text(problem).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                if host.canInstallCrewd {
                                    Button(host.isIncompatibleCrewd ? "Update" : "Install") {
                                        host.installCrewd()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                } else {
                                    Button("Try again") { host.connect() }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                }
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
        .listSectionSpacing(.compact)
        .refreshable {
            model.connectAll()
            await sync.syncNow()
        }
    }

    @ViewBuilder
    private func row(_ entry: AppModel.Entry) -> some View {
        let isLive = entry.host.isLive
        let rowTint: Color = !isLive ? .clear
            : entry.agent.needsYou ? Color.orange.opacity(0.08)
            : entry.agent.phase == .failed ? Color.red.opacity(0.07)
            : .clear
        NavigationLink(value: AppRoute.agent(entry.id)) {
            AgentRow(entry: entry)
        }
        .listRowInsets(EdgeInsets(top: 7, leading: 12, bottom: 7, trailing: 12))
        .listRowBackground(
            Color(.secondarySystemGroupedBackground)
                .overlay(rowTint)
        )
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
        let isLive = entry.host.isLive
        let isConnecting = entry.host.isConnectingInPlace
        let voiceActive = voice.isVoiceActive(for: .agent(entry.id))
        VStack(alignment: .leading, spacing: 3) {
            // Tier 1: Status dot + Name + explicit status label.
            HStack(spacing: 6) {
                if isLive {
                    StatusDot(status: agent.status)
                } else {
                    StatusDot(status: .notStarted)
                        .opacity(0.45)
                }
                Text(agent.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isLive ? .primary : .secondary)
                    .lineLimit(1)
                if voiceActive {
                    Image(systemName: "waveform")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.crewAccent)
                        .symbolEffect(.variableColor.iterative, isActive: !voice.muted)
                }
                Spacer(minLength: 6)
                if isLive && agent.running && agent.bgTasks > 0 {
                    Text("\(agent.bgTasks) bg")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.green.opacity(0.14), in: Capsule())
                }
                if isConnecting {
                    HStack(spacing: 4) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Connecting")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                } else if let badge = stateBadge {
                    if isLive && (agent.needsYou || isAsked) {
                        Text(badge.label)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.orange.opacity(agent.needsYou ? 0.16 : 0.12), in: Capsule())
                    } else {
                        Text(badge.label)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(badge.color)
                    }
                }
            }

            // Tier 2: Full-width live activity — prompt question, error, current step, or latest reply.
            if let activity = activityText {
                Text(activity)
                    .font(.footnote.weight(isLive && (agent.needsYou || isAsked) ? .medium : .regular))
                    .foregroundStyle(activityColor)
                    .lineLimit(isLive && (agent.needsYou || isAsked) ? 2 : 1)
            }

            // Tier 3: Compact metadata rail — computer · folder (middle-truncated) · CLI · auto.
            HStack(spacing: 5) {
                Text(entry.host.name)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                Text("·")
                    .font(.caption2)
                    .foregroundStyle(.quaternary)
                Text(entry.host.displayPath(agent.directory))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                Text(agent.agent)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                if agent.skipPermissions {
                    Text("auto")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(isLive ? .orange : .secondary)
                        .accessibilityLabel("Runs without permission prompts")
                }
            }
        }
        .padding(.leading, 8)
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(railColor)
                .frame(width: 2.5)
                .padding(.vertical, 2)
        }
        .animation(.easeInOut(duration: 0.2), value: isLive)
    }

    private var isAsked: Bool {
        let agent = entry.agent
        return entry.host.isLive && agent.running && !agent.needsYou && agent.phase != .working && agent.awaitingReply
    }

    private var railColor: Color {
        guard entry.host.isLive else { return .clear }
        switch entry.agent.phase {
        case .blocked: return .orange
        case .failed: return .red
        case .working: return .green.opacity(0.75)
        case .unread: return .crewAccent
        case .idle: return isAsked ? .orange.opacity(0.75) : .clear
        case .stopped, .notStarted: return .clear
        }
    }

    private var stateBadge: (label: String, color: Color)? {
        let agent = entry.agent
        if !entry.host.isLive { return ("Offline", .secondary) }
        switch agent.phase {
        case .blocked: return ("Waiting", .orange)
        case .failed: return ("Failed", .red)
        case .working: return ("Working", .green)
        case .unread: return ("Done", .crewAccent)
        case .stopped: return ("Stopped", .secondary)
        case .notStarted: return ("New", .secondary)
        case .idle: return isAsked ? ("Asked", .orange) : nil
        }
    }

    private var activityText: String? {
        let agent = entry.agent
        let live = !agent.statusText.isEmpty ? agent.statusText : agent.title
        if !entry.host.isLive {
            return live.isEmpty ? nil : live
        }
        if !agent.error.isEmpty { return agent.error }
        if agent.needsYou {
            if !agent.message.isEmpty { return agent.message }
            if !agent.statusText.isEmpty { return agent.statusText }
            switch agent.kind {
            case "permission": return "Needs your permission"
            case "question": return "Has a question"
            case "auth": return "Needs you to sign in"
            default: return "Waiting for you"
            }
        }
        if !live.isEmpty { return live }
        if agent.phase == .working { return "Working…" }
        if agent.phase == .unread { return "Finished" }
        return nil
    }

    private var activityColor: Color {
        guard entry.host.isLive else { return .secondary }
        let agent = entry.agent
        if !agent.error.isEmpty { return .red }
        if agent.needsYou || isAsked { return .orange }
        if agent.phase == .working || agent.phase == .unread { return .primary.opacity(0.8) }
        return .secondary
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
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(Color.crewAccent.opacity(isVoiceActive || isThinking ? 0.18 : 0.11))
                    .frame(width: 28, height: 28)
                Image(systemName: isVoiceActive ? "waveform" : "sparkles")
                    .font(.caption.weight(.semibold))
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
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if openDecisions > 0 {
                        Text("\(openDecisions)")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1)
                            .background(.orange, in: Capsule())
                    }
                    Spacer(minLength: 6)
                    if voice.stream.primary?.isConnectingInPlace == true && !isVoiceActive {
                        HStack(spacing: 4) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Connecting")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(isVoiceActive ? "voice" : config.supervisorAgent)
                            .font(.caption2.monospaced())
                            .foregroundStyle(isVoiceActive ? Color.crewAccent : Color.secondary)
                    }
                }
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(openDecisions > 0 ? .orange : .secondary)
                    .lineLimit(openDecisions > 0 ? 2 : 1)
            }
        }
    }
}
