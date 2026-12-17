import CrewKit
import SwiftUI
import UIKit

/// Remembered Supervisor interaction mode (Chat vs Voice).
enum SupervisorMode: String, CaseIterable, Identifiable {
    case text
    case audio

    var id: String { rawValue }

    var label: String {
        switch self {
        case .text: return "Chat"
        case .audio: return "Voice"
        }
    }

    var systemImage: String {
        switch self {
        case .text: return "bubble.left.and.text.bubble.right"
        case .audio: return "waveform"
        }
    }
}

/// Focused live-voice stage shown inside `SupervisorChatView` when Voice mode is active.
struct SupervisorAudioStage: View {
    @Environment(VoiceModel.self) private var voice
    let openDecisionEntries: [JSON]
    let onSwitchToChat: () -> Void

    @State private var orbPulse = false

    private var isActiveForSupervisor: Bool {
        voice.isVoiceActive(for: .supervisor)
    }

    private var isThinking: Bool {
        voice.stream.supervisorState == "thinking"
            || (isActiveForSupervisor && (voice.state == .thinking || voice.state == .connecting))
    }

    private var isLive: Bool {
        isActiveForSupervisor && !voice.muted && (voice.state == .listening || voice.state == .speaking)
    }

    private var errorMessage: String? {
        if case .error(let reason) = voice.state, !reason.isEmpty { return reason }
        if !voice.stream.supervisorError.isEmpty { return voice.stream.supervisorError }
        return nil
    }

    private var statusTitle: String {
        if let err = errorMessage { return err }
        if !isActiveForSupervisor {
            return isThinking ? "Thinking…" : "Tap the mic to talk to Supervisor"
        }
        if voice.muted { return "Muted" }
        return voice.state.label
    }

    private var orbSymbol: String {
        if errorMessage != nil { return "exclamationmark.triangle.fill" }
        if !isActiveForSupervisor { return isThinking ? "sparkles" : "waveform" }
        if voice.muted { return "mic.slash.fill" }
        return voice.state.symbol
    }

    private var orbTint: Color {
        if errorMessage != nil { return .orange }
        if isActiveForSupervisor && voice.muted { return .orange }
        if isActiveForSupervisor || isThinking { return .crewAccent }
        return .secondary
    }

    private var recentCaptions: [VoiceLine] {
        Array(voice.transcript.filter { $0.role == .you || $0.role == .supervisor }.suffix(2))
    }

    var body: some View {
        VStack(spacing: 0) {
            if !openDecisionEntries.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(
                            openDecisionEntries.count == 1 ? "1 waiting for you" : "\(openDecisionEntries.count) waiting for you",
                            systemImage: "exclamationmark.circle.fill"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                        ForEach(Array(openDecisionEntries.enumerated()), id: \.offset) { _, entry in
                            SupervisorDecisionCard(entry: entry)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
                .frame(maxHeight: 200)
                Divider()
            }

            Spacer(minLength: 16)

            VoiceOrbView(
                tint: orbTint,
                symbol: orbSymbol,
                active: isActiveForSupervisor || isThinking,
                pulsing: isLive || isThinking,
                liveSymbol: isLive,
                orbPulse: $orbPulse
            ) {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                if isActiveForSupervisor {
                    voice.toggleMute()
                } else {
                    voice.startVoice(for: .supervisor)
                }
            }

            VStack(spacing: 6) {
                Text(statusTitle)
                    .font(.headline)
                    .foregroundStyle(errorMessage != nil ? .orange : .primary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)

                if isActiveForSupervisor && !voice.diagnostics.isEmpty {
                    Text(voice.diagnostics)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .padding(.horizontal, 20)
                } else if !voice.hasKey {
                    Button("Add Gemini API Key") { voice.openSettings() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .padding(.top, 4)
                } else {
                    Text(isActiveForSupervisor ? "Tap orb to \(voice.muted ? "unmute" : "mute")" : "Ask what everyone is doing or dispatch work")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
            }
            .padding(.top, 20)

            if !recentCaptions.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(recentCaptions) { line in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(line.role == .you ? "You" : "Supervisor")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(line.role == .you ? Color.crewAccent : .secondary)
                            Text(line.text)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .lineLimit(3)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(12)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 20)
                .padding(.top, 22)
            }

            Spacer(minLength: 16)

            VoiceStageControls(
                isVoiceActive: isActiveForSupervisor,
                isMuted: voice.muted,
                onToggleMute: { voice.toggleMute() },
                onToggleVoice: { voice.toggleVoice(for: .supervisor) },
                onSwitchToChat: onSwitchToChat
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}

/// Focused live-voice stage for talking directly to a specific agent session
/// (`claude`, `codex`, or `agy`).
struct SessionVoiceStage: View {
    let host: HostModel
    let ref: AgentRef
    let onSwitchToChat: () -> Void
    let onSwitchToTerminal: () -> Void

    @Environment(VoiceModel.self) private var voice
    @State private var orbPulse = false
    @State private var checkTerminal = false

    private var target: VoiceTarget { .agent(ref) }

    private var agent: Agent? { host.agent(ref.agent) }

    private var isActiveHere: Bool {
        voice.isVoiceActive(for: target)
    }

    private var isWorking: Bool {
        agent?.phase == .working
    }

    private var isThinking: Bool {
        isWorking || (isActiveHere && (voice.state == .thinking || voice.state == .connecting))
    }

    private var isLive: Bool {
        isActiveHere && !voice.muted && (voice.state == .listening || voice.state == .speaking)
    }

    private var errorMessage: String? {
        if case .error(let reason) = voice.state, !reason.isEmpty { return reason }
        if let agent, !agent.error.isEmpty { return agent.error }
        return nil
    }

    private var liveStepLabel: String? {
        guard isWorking else { return nil }
        let turns = TranscriptTurn.group(items: host.transcript(ref.agent).items, agentIsWorking: true)
        return turns.last?.liveActivityLabel
    }

    private var statusTitle: String {
        if let err = errorMessage { return err }
        if let agent, agent.needsYou { return "\(agent.name) needs your input" }
        if isActiveHere && voice.state == .speaking { return "Speaking" }
        if isWorking { return liveStepLabel ?? "\(agent?.name ?? "Agent") is working…" }
        if !isActiveHere { return "Tap the mic to talk to \(agent?.name ?? "this session")" }
        if voice.muted { return "Muted" }
        return voice.state.label
    }

    private var orbSymbol: String {
        if errorMessage != nil { return "exclamationmark.triangle.fill" }
        if agent?.needsYou == true { return "hand.raised.fill" }
        if !isActiveHere { return isWorking ? "sparkles" : "waveform" }
        if voice.muted { return "mic.slash.fill" }
        if isWorking && voice.state != .speaking { return "sparkles" }
        return voice.state.symbol
    }

    private var orbTint: Color {
        if errorMessage != nil || agent?.needsYou == true { return .orange }
        if isActiveHere && voice.muted { return .orange }
        if isActiveHere || isWorking { return .crewAccent }
        return .secondary
    }

    private var lastCaptions: (you: String?, agentReply: String?) {
        let transcript = host.transcript(ref.agent)
        let turns = TranscriptTurn.group(items: transcript.items, agentIsWorking: isWorking)
        let latestTurn = turns.last
        let you = (isActiveHere && !voice.lastAgentHeard.isEmpty) ? voice.lastAgentHeard : latestTurn?.userPrompt
        let reply = (isActiveHere && !voice.lastAgentReply.isEmpty) ? voice.lastAgentReply : latestTurn?.finalResponse
        return (you, reply)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let agent, host.state == .connected, agent.needsYou {
                InlineApprovalCard(
                    host: host,
                    agent: agent,
                    onSwitchToTerminal: onSwitchToTerminal,
                    onSubmitFailed: { checkTerminal = true }
                )
            }

            Spacer(minLength: 16)

            VoiceOrbView(
                tint: orbTint,
                symbol: orbSymbol,
                active: isActiveHere || isWorking,
                pulsing: isLive || isThinking,
                liveSymbol: isLive,
                orbPulse: $orbPulse
            ) {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                if isActiveHere {
                    voice.toggleMute()
                } else {
                    voice.startVoice(for: target)
                }
            }

            VStack(spacing: 6) {
                Text(statusTitle)
                    .font(.headline)
                    .foregroundStyle((errorMessage != nil || agent?.needsYou == true) ? .orange : .primary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)

                if isActiveHere && !voice.diagnostics.isEmpty {
                    Text(voice.diagnostics)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .padding(.horizontal, 20)
                } else if !voice.hasKey {
                    Button("Add Gemini API Key") { voice.openSettings() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .padding(.top, 4)
                } else {
                    Text(isActiveHere
                         ? "Speaking directly with \(agent?.name ?? "session") · tap orb to \(voice.muted ? "unmute" : "mute")"
                         : "Spoken messages go directly to \(agent?.name ?? "this session")")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }

                if isWorking && host.state == .connected {
                    Button {
                        host.interrupt(ref.agent)
                    } label: {
                        Label("Interrupt", systemImage: "stop.circle")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .tint(.orange)
                    .controlSize(.small)
                    .padding(.top, 4)
                }
            }
            .padding(.top, 20)

            let captions = lastCaptions
            if captions.you != nil || captions.agentReply != nil {
                VStack(alignment: .leading, spacing: 8) {
                    if let you = captions.you, !you.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("You")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.crewAccent)
                            Text(you)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let reply = captions.agentReply, !reply.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(agent?.name ?? "Agent")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(reply)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .lineLimit(4)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(12)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 20)
                .padding(.top, 22)
            }

            Spacer(minLength: 16)

            VoiceStageControls(
                isVoiceActive: isActiveHere,
                isMuted: voice.muted,
                onToggleMute: { voice.toggleMute() },
                onToggleVoice: { voice.toggleVoice(for: target) },
                onSwitchToChat: onSwitchToChat
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        .onAppear {
            host.watchTranscript(ref.agent)
            if voice.hasKey && !isActiveHere {
                voice.startVoice(for: target)
            }
        }
        .onDisappear {
            host.unwatchTranscript(ref.agent)
        }
        .alert("Check the terminal before trying again", isPresented: $checkTerminal) {
            Button("Open Terminal") { onSwitchToTerminal() }
            Button("OK", role: .cancel) {}
        } message: {
            Text("Crew couldn’t verify that this answer was submitted.")
        }
    }
}

// MARK: - Shared Voice Stage Components

private struct VoiceOrbView: View {
    let tint: Color
    let symbol: String
    let active: Bool
    let pulsing: Bool
    let liveSymbol: Bool
    @Binding var orbPulse: Bool
    let onTap: () -> Void

    var body: some View {
        ZStack {
            if pulsing {
                Circle()
                    .fill(tint.opacity(0.14))
                    .frame(width: 176, height: 176)
                    .scaleEffect(orbPulse ? 1.12 : 0.92)
                    .animation(.easeInOut(duration: 1.3).repeatForever(autoreverses: true), value: orbPulse)
                Circle()
                    .stroke(tint.opacity(0.28), lineWidth: 1.5)
                    .frame(width: 146, height: 146)
                    .scaleEffect(orbPulse ? 1.06 : 0.96)
                    .animation(.easeInOut(duration: 1.3).repeatForever(autoreverses: true), value: orbPulse)
            }

            Circle()
                .fill(active ? AnyShapeStyle(tint.gradient) : AnyShapeStyle(Color(.secondarySystemFill)))
                .frame(width: 112, height: 112)
                .shadow(color: tint.opacity(active ? 0.35 : 0.1), radius: 16, y: 6)

            Image(systemName: symbol)
                .font(.system(size: 40, weight: .medium))
                .foregroundStyle(active ? Color.white : tint)
                .symbolEffect(.variableColor.iterative, isActive: liveSymbol)
        }
        .contentShape(Circle())
        .onTapGesture(perform: onTap)
        .onAppear { orbPulse = true }
    }
}

private struct VoiceStageControls: View {
    let isVoiceActive: Bool
    let isMuted: Bool
    let onToggleMute: () -> Void
    let onToggleVoice: () -> Void
    let onSwitchToChat: () -> Void

    var body: some View {
        HStack(spacing: 28) {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onToggleMute()
            } label: {
                Image(systemName: isMuted ? "mic.slash.fill" : "mic.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(isMuted ? Color.white : Color.primary)
                    .frame(width: 54, height: 54)
                    .background(isMuted ? Color.orange : Color(.secondarySystemFill), in: Circle())
            }
            .disabled(!isVoiceActive)
            .opacity(isVoiceActive ? 1 : 0.4)
            .accessibilityLabel(isMuted ? "Unmute" : "Mute")

            Button {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                onToggleVoice()
            } label: {
                Image(systemName: isVoiceActive ? "stop.fill" : "waveform")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 68, height: 68)
                    .background(isVoiceActive ? Color.red : Color.crewAccent, in: Circle())
                    .shadow(color: (isVoiceActive ? Color.red : Color.crewAccent).opacity(0.32), radius: 10, y: 4)
            }
            .accessibilityLabel(isVoiceActive ? "Stop voice" : "Start voice")

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onSwitchToChat()
            } label: {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 54, height: 54)
                    .background(Color(.secondarySystemFill), in: Circle())
            }
            .accessibilityLabel("Switch to chat")
        }
        .padding(.bottom, 28)
    }
}

/// Compact wrapper so `SupervisorAudioStage` can surface open decisions inline.
private struct SupervisorDecisionCard: View {
    @Environment(VoiceModel.self) private var voice
    let entry: JSON

    var body: some View {
        let item = entry["item"]
        let kind = item["kind"].string ?? ""
        let title: String = {
            if kind == "question" {
                let q = item["question"].string ?? ""
                let agent = item["agent"].string ?? "Agent"
                return q.isEmpty ? "\(agent) needs your input" : "\(agent): \(q)"
            }
            if kind == "action" {
                return item["summary"].string ?? "Approve Supervisor action?"
            }
            let from = item["from"].string ?? "Agent"
            let to = item["to"].string ?? "Agent"
            return "\(from) → \(to): \(item["text"].string ?? "")"
        }()

        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(3)
            HStack(spacing: 8) {
                if kind == "question" {
                    ForEach(Array(item["choices"].array.prefix(3).enumerated()), id: \.offset) { _, choice in
                        Button(choice["label"].string ?? "") {
                            voice.stream.answer(entry, choice: choice)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }
                } else if kind == "action" {
                    Button("Approve") { voice.stream.approveAction(entry, ok: true) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    Button("Decline") { voice.stream.approveAction(entry, ok: false) }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                } else {
                    Button("Approve") { voice.stream.approve(entry, ok: true) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    Button("Decline") { voice.stream.approve(entry, ok: false) }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
