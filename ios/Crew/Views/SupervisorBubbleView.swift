import CrewKit
import SwiftUI
import UIKit

/// Remembered Supervisor interaction mode (text chat vs live audio).
enum SupervisorMode: String, CaseIterable, Identifiable {
    case text
    case audio

    var id: String { rawValue }

    var label: String {
        switch self {
        case .text: return "Chat"
        case .audio: return "Audio"
        }
    }

    var systemImage: String {
        switch self {
        case .text: return "bubble.left.and.text.bubble.right"
        case .audio: return "waveform"
        }
    }
}

/// Messenger chat-head style draggable floating bubble for the Supervisor.
/// Overlays every screen (auto-hides while Supervisor is already open),
/// snaps magnetically to the left or right edge, remembers its docked position,
/// and expands into the remembered Supervisor mode (Chat or Audio).
struct SupervisorFloatingBubble: View {
    @Environment(AppModel.self) private var model
    @Environment(VoiceModel.self) private var voice

    @AppStorage("supervisorPreferredMode") private var preferredModeRaw = SupervisorMode.text.rawValue
    @AppStorage("supervisorBubbleOnRight") private var dockedRight = true
    @AppStorage("supervisorBubbleYFraction") private var yFraction = 0.78

    @State private var dragOffset: CGSize = .zero
    @State private var isDragging = false
    @State private var pulseRing = false

    private let bubbleSize: CGFloat = 56
    private let edgeMargin: CGFloat = 14

    private var preferredMode: SupervisorMode {
        SupervisorMode(rawValue: preferredModeRaw) ?? .text
    }

    private var isHidden: Bool {
        model.isViewingSupervisor || voice.showingTranscript
    }

    private var openDecisions: Int {
        voice.stream.entries.filter { $0["kind"] == "decision" && $0["state"] == "open" }.count
    }

    private var isThinking: Bool {
        voice.stream.supervisorState == "thinking" || voice.state == .thinking || voice.state == .connecting
    }

    private var isActiveAccent: Bool {
        voice.voiceOn || isThinking
    }

    private var isPulsing: Bool {
        (voice.voiceOn && !voice.muted && (voice.state == .listening || voice.state == .speaking)) || isThinking
    }

    private var bubbleSymbol: String {
        if voice.voiceOn {
            return voice.muted ? "mic.slash.fill" : (voice.state == .speaking ? "speaker.wave.2.fill" : "waveform")
        }
        if isThinking { return "sparkles" }
        return preferredMode == .audio ? "waveform" : "sparkles"
    }

    var body: some View {
        GeometryReader { geo in
            if !isHidden && geo.size.width > 0 && geo.size.height > 0 {
                let radius = bubbleSize / 2
                let minY = max(radius + 54, 68)
                let maxY = max(minY, geo.size.height - radius - 86)
                let baseX = dockedRight ? (geo.size.width - edgeMargin - radius) : (edgeMargin + radius)
                let baseY = minY + CGFloat(min(max(yFraction, 0), 1)) * (maxY - minY)
                let currentX = min(max(baseX + dragOffset.width, edgeMargin + radius), geo.size.width - edgeMargin - radius)
                let currentY = min(max(baseY + dragOffset.height, minY), maxY)

                bubbleButton
                    .scaleEffect(isDragging ? 1.08 : 1.0)
                    .animation(.spring(response: 0.25, dampingFraction: 0.78), value: isDragging)
                    .gesture(
                        DragGesture(minimumDistance: 8, coordinateSpace: .named("supervisor-bubble-space"))
                            .onChanged { value in
                                if !isDragging { isDragging = true }
                                dragOffset = value.translation
                            }
                            .onEnded { value in
                                let projectedX = baseX + value.predictedEndTranslation.width
                                let finalY = min(max(baseY + value.translation.height, minY), maxY)
                                let nextRight = projectedX >= geo.size.width / 2
                                let span = max(1, maxY - minY)
                                let nextFraction = Double((finalY - minY) / span)
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                withAnimation(.spring(response: 0.34, dampingFraction: 0.76)) {
                                    dockedRight = nextRight
                                    yFraction = min(max(nextFraction, 0), 1)
                                    dragOffset = .zero
                                    isDragging = false
                                }
                            }
                    )
                    .position(x: currentX, y: currentY)
                    .transition(.scale(scale: 0.7).combined(with: .opacity))
            }
        }
        .coordinateSpace(name: "supervisor-bubble-space")
        .allowsHitTesting(!isHidden)
        .ignoresSafeArea(.keyboard)
        .animation(.spring(response: 0.28, dampingFraction: 0.82), value: isHidden)
    }

    private var bubbleButton: some View {
        ZStack {
            if isPulsing {
                Circle()
                    .stroke(Color.crewAccent.opacity(0.45), lineWidth: 2)
                    .frame(width: bubbleSize + 10, height: bubbleSize + 10)
                    .scaleEffect(pulseRing ? 1.18 : 0.96)
                    .opacity(pulseRing ? 0.0 : 0.75)
                    .animation(.easeOut(duration: 1.4).repeatForever(autoreverses: false), value: pulseRing)
                    .onAppear { pulseRing = true }
                    .onDisappear { pulseRing = false }
            }

            Circle()
                .fill(
                    isActiveAccent
                        ? AnyShapeStyle(Color.crewAccent.gradient)
                        : AnyShapeStyle(.regularMaterial)
                )
                .frame(width: bubbleSize, height: bubbleSize)
                .overlay(
                    Circle()
                        .strokeBorder(
                            isActiveAccent ? Color.white.opacity(0.28) : Color.crewAccent.opacity(0.38),
                            lineWidth: 1.25
                        )
                )
                .shadow(color: .black.opacity(isDragging ? 0.28 : 0.18), radius: isDragging ? 12 : 8, y: isDragging ? 6 : 4)

            Image(systemName: bubbleSymbol)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(isActiveAccent ? Color.white : Color.crewAccent)
                .symbolEffect(.variableColor.iterative, isActive: voice.voiceOn && !voice.muted && (voice.state == .listening || voice.state == .speaking))
        }
        .frame(width: bubbleSize, height: bubbleSize)
        .contentShape(Circle())
        .overlay(alignment: .topTrailing) {
            if openDecisions > 0 {
                Text("\(openDecisions)")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .frame(minWidth: 19, minHeight: 19)
                    .background(Color.orange, in: Capsule())
                    .overlay(Capsule().stroke(Color(.systemBackground), lineWidth: 1.5))
                    .offset(x: 4, y: -4)
            } else if voice.voiceOn {
                Circle()
                    .fill(voice.muted ? Color.orange : Color.green)
                    .frame(width: 13, height: 13)
                    .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 1.5))
                    .offset(x: 1, y: -1)
            }
        }
        .onTapGesture {
            guard !isDragging else { return }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            voice.showingTranscript = true
        }
        .contextMenu {
            Button("Open Supervisor Chat", systemImage: "bubble.left.and.text.bubble.right") {
                preferredModeRaw = SupervisorMode.text.rawValue
                voice.showingTranscript = true
            }
            Button("Open Supervisor Audio", systemImage: "waveform") {
                preferredModeRaw = SupervisorMode.audio.rawValue
                voice.showingTranscript = true
            }
            if voice.voiceOn {
                Divider()
                Button(voice.muted ? "Unmute" : "Mute",
                       systemImage: voice.muted ? "mic.fill" : "mic.slash.fill") {
                    voice.toggleMute()
                }
                Button("Turn voice off", systemImage: "waveform.slash", role: .destructive) {
                    voice.setVoiceOn(false)
                }
            }
            Divider()
            Button("Supervisor settings", systemImage: "gearshape") {
                voice.openSettings()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(openDecisions > 0
                            ? "Supervisor, \(openDecisions) waiting for you"
                            : "Supervisor, \(preferredMode.label) mode")
        .accessibilityHint("Tap to open Supervisor. Drag to reposition.")
        .accessibilityAddTraits(.isButton)
    }
}

/// Focused Audio/Voice stage shown inside `SupervisorChatView` when Audio mode is active.
struct SupervisorAudioStage: View {
    @Environment(VoiceModel.self) private var voice
    let openDecisionEntries: [JSON]
    let onSwitchToChat: () -> Void

    @State private var orbPulse = false

    private var isThinking: Bool {
        voice.stream.supervisorState == "thinking" || voice.state == .thinking || voice.state == .connecting
    }

    private var isLive: Bool {
        voice.voiceOn && !voice.muted && (voice.state == .listening || voice.state == .speaking)
    }

    private var errorMessage: String? {
        if case .error(let reason) = voice.state, !reason.isEmpty { return reason }
        if !voice.stream.supervisorError.isEmpty { return voice.stream.supervisorError }
        return nil
    }

    private var statusTitle: String {
        if let err = errorMessage { return err }
        if !voice.voiceOn {
            return isThinking ? "Thinking…" : "Tap the mic to talk"
        }
        if voice.muted { return "Muted" }
        return voice.state.label
    }

    private var orbSymbol: String {
        if errorMessage != nil { return "exclamationmark.triangle.fill" }
        if !voice.voiceOn { return isThinking ? "sparkles" : "waveform" }
        if voice.muted { return "mic.slash.fill" }
        return voice.state.symbol
    }

    private var orbTint: Color {
        if errorMessage != nil { return .orange }
        if voice.voiceOn && voice.muted { return .orange }
        if voice.voiceOn || isThinking { return .crewAccent }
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

            // Central live voice orb
            ZStack {
                if isLive || isThinking {
                    Circle()
                        .fill(orbTint.opacity(0.14))
                        .frame(width: 176, height: 176)
                        .scaleEffect(orbPulse ? 1.12 : 0.92)
                        .animation(.easeInOut(duration: 1.3).repeatForever(autoreverses: true), value: orbPulse)
                    Circle()
                        .stroke(orbTint.opacity(0.28), lineWidth: 1.5)
                        .frame(width: 146, height: 146)
                        .scaleEffect(orbPulse ? 1.06 : 0.96)
                        .animation(.easeInOut(duration: 1.3).repeatForever(autoreverses: true), value: orbPulse)
                }

                Circle()
                    .fill(
                        (voice.voiceOn || isThinking)
                            ? AnyShapeStyle(orbTint.gradient)
                            : AnyShapeStyle(Color(.secondarySystemFill))
                    )
                    .frame(width: 112, height: 112)
                    .shadow(color: orbTint.opacity(voice.voiceOn ? 0.35 : 0.1), radius: 16, y: 6)

                Image(systemName: orbSymbol)
                    .font(.system(size: 40, weight: .medium))
                    .foregroundStyle((voice.voiceOn || isThinking) ? Color.white : orbTint)
                    .symbolEffect(.variableColor.iterative, isActive: isLive)
            }
            .contentShape(Circle())
            .onTapGesture {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                if voice.voiceOn {
                    voice.toggleMute()
                } else {
                    voice.setVoiceOn(true)
                }
            }
            .onAppear { orbPulse = true }

            VStack(spacing: 6) {
                Text(statusTitle)
                    .font(.headline)
                    .foregroundStyle(errorMessage != nil ? .orange : .primary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)

                if voice.voiceOn && !voice.diagnostics.isEmpty {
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
                    Text(voice.voiceOn ? "Tap orb to \(voice.muted ? "unmute" : "mute")" : "Ask what everyone is doing or dispatch work")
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

            // Ergonomic bottom audio controls
            HStack(spacing: 28) {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    voice.toggleMute()
                } label: {
                    Image(systemName: voice.muted ? "mic.slash.fill" : "mic.fill")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(voice.muted ? Color.white : Color.primary)
                        .frame(width: 54, height: 54)
                        .background(voice.muted ? Color.orange : Color(.secondarySystemFill), in: Circle())
                }
                .disabled(!voice.voiceOn)
                .opacity(voice.voiceOn ? 1 : 0.4)
                .accessibilityLabel(voice.muted ? "Unmute" : "Mute")

                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    if voice.voiceOn {
                        voice.setVoiceOn(false)
                    } else {
                        voice.setVoiceOn(true)
                    }
                } label: {
                    Image(systemName: voice.voiceOn ? "stop.fill" : "waveform")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 68, height: 68)
                        .background(voice.voiceOn ? Color.red : Color.crewAccent, in: Circle())
                        .shadow(color: (voice.voiceOn ? Color.red : Color.crewAccent).opacity(0.32), radius: 10, y: 4)
                }
                .accessibilityLabel(voice.voiceOn ? "Stop voice" : "Start voice")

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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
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
