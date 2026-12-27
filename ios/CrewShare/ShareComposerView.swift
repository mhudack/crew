import CrewKit
import SwiftUI
import UIKit

/// Slack-inspired iOS Share Sheet composer for Crew: shows the shared
/// screenshot(s) and an optional message at the top, with an inline searchable
/// "Send to" picker for the Supervisor and every agent below.
struct ShareComposerView: View {
    @Bindable var model: ShareSessionModel
    let onCancel: () -> Void
    let onComplete: () -> Void

    @FocusState private var messageFocused: Bool

    private let accent = Color(red: 0x1e / 255.0, green: 0x66 / 255.0, blue: 0xf5 / 255.0)

    var body: some View {
        NavigationStack {
            Group {
                if let missing = model.missingSetupReason {
                    ContentUnavailableView {
                        Label("Set up Crew first", systemImage: "server.rack")
                    } description: {
                        Text(missing)
                    }
                } else {
                    mainContent
                }
            }
            .navigationTitle("Send to Crew")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                        .disabled(model.isSending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if model.isSending {
                        ProgressView()
                            .controlSize(.small)
                    } else if model.didSend {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        Button("Send") {
                            submit()
                        }
                        .fontWeight(.semibold)
                        .disabled(!model.canSend)
                    }
                }
            }
        }
        .tint(accent)
    }

    private var mainContent: some View {
        List {
            if let error = model.errorMessage {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .padding(.top, 2)
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button {
                            model.errorMessage = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.vertical, 2)
                }
                .listRowBackground(Color.red.opacity(0.09))
            }

            if let status = model.sendStatus {
                Section {
                    HStack(spacing: 10) {
                        if model.didSend {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        } else {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(status)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(model.didSend ? .green : .primary)
                        Spacer()
                    }
                }
            }

            // Preview + optional message card
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    if model.isLoadingAttachments {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Preparing attachment…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    } else if !model.images.isEmpty {
                        imageStrip
                    }

                    TextField("Add a message…", text: $model.message, axis: .vertical)
                        .lineLimit(1...4)
                        .font(.body)
                        .focused($messageFocused)
                        .disabled(model.isSending || model.didSend)
                }
                .padding(.vertical, 4)
            } header: {
                if let targetTitle = model.selectedDestinationTitle {
                    HStack(spacing: 5) {
                        Text("TO")
                        Text(targetTitle)
                            .foregroundStyle(accent)
                        if let sub = model.selectedDestinationSubtitle {
                            Text("· \(sub)")
                        }
                    }
                } else {
                    Text("MESSAGE")
                }
            }

            // Slack-style destination picker
            Section {
                if model.snapshot.agents.count > 4 {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        TextField("Search agents…", text: $model.searchQuery)
                            .font(.subheadline)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if !model.searchQuery.isEmpty {
                            Button {
                                model.searchQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if model.showsSupervisor {
                    supervisorRow
                }

                let agents = model.filteredAgents
                if agents.isEmpty && !model.showsSupervisor {
                    Text("No agents match \"\(model.searchQuery)\"")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(agents) { agent in
                        agentRow(agent)
                    }
                }
            } header: {
                HStack(spacing: 6) {
                    Text("SEND TO")
                    Spacer()
                    if model.isAnyComputerConnecting {
                        HStack(spacing: 4) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Connecting…")
                                .font(.caption2)
                                .textCase(nil)
                                .foregroundStyle(.secondary)
                        }
                    } else if model.connectedComputerCount > 0 {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 6, height: 6)
                            Text("Live")
                                .font(.caption2)
                                .textCase(nil)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .scrollDismissesKeyboard(.interactively)
    }

    private var imageStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(model.images) { item in
                    ZStack(alignment: .topTrailing) {
                        Image(uiImage: item.thumbnail)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 68, height: 68)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay {
                                if item.isVideo {
                                    ZStack {
                                        Image(systemName: "play.fill")
                                            .font(.system(size: 15, weight: .semibold))
                                            .foregroundStyle(.white)
                                            .padding(7)
                                            .background(Color.black.opacity(0.55), in: Circle())
                                        if let dur = item.formattedDuration {
                                            VStack {
                                                Spacer()
                                                HStack {
                                                    Spacer()
                                                    Text(dur)
                                                        .font(.system(size: 9, weight: .semibold).monospacedDigit())
                                                        .foregroundStyle(.white)
                                                        .padding(.horizontal, 4)
                                                        .padding(.vertical, 1)
                                                        .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                                }
                                            }
                                            .padding(3)
                                        }
                                    }
                                }
                            }
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 0.75)
                            )

                        if model.images.count > 1 && !model.isSending && !model.didSend {
                            Button {
                                model.removeImage(item)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 18))
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, Color.black.opacity(0.72))
                            }
                            .offset(x: 5, y: -5)
                            .accessibilityLabel(item.isVideo ? "Remove video" : "Remove image")
                        }
                    }
                    .padding(.top, 5)
                    .padding(.trailing, 4)
                }
            }
        }
    }

    private var supervisorRow: some View {
        let isSelected = model.selectedDestination == .supervisor
        let isRecent = model.lastDestination == .supervisor
        return Button {
            select(.supervisor)
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(accent.opacity(0.14))
                        .frame(width: 28, height: 28)
                    Image(systemName: "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(accent)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Supervisor")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        if isRecent {
                            recentPill
                        }
                    }
                    HStack(spacing: 5) {
                        if let primary = model.snapshot.resolvedSupervisorPrimary {
                            Text(primary.name)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                            Text("·")
                                .font(.caption2)
                                .foregroundStyle(.quaternary)
                        }
                        Text(model.snapshot.supervisorAgent)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                    }
                }

                Spacer(minLength: 8)
                selectionIndicator(selected: isSelected)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.isSending || model.didSend)
    }

    private func agentRow(_ agent: ShareAgent) -> some View {
        let dest = ShareDestination.agent(computerID: agent.computerID, agentID: agent.agentID)
        let isSelected = model.selectedDestination == dest
        let isRecent = model.lastDestination == dest

        return Button {
            select(dest)
        } label: {
            HStack(spacing: 10) {
                phaseDot(for: agent.agentPhase)
                    .frame(width: 10, height: 10)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(agent.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if isRecent {
                            recentPill
                        }
                    }

                    HStack(spacing: 5) {
                        Text(agent.computerName)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .layoutPriority(1)
                        if !agent.directory.isEmpty {
                            Text("·")
                                .font(.caption2)
                                .foregroundStyle(.quaternary)
                            Text(agent.directory)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        if !agent.agentCLI.isEmpty {
                            Text("·")
                                .font(.caption2)
                                .foregroundStyle(.quaternary)
                            Text(agent.agentCLI)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                }

                Spacer(minLength: 8)
                selectionIndicator(selected: isSelected)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.isSending || model.didSend)
    }

    private var recentPill: some View {
        Text("Recent")
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Color.secondary.opacity(0.14), in: Capsule())
    }

    @ViewBuilder
    private func selectionIndicator(selected: Bool) -> some View {
        if selected {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(accent)
        } else {
            Image(systemName: "circle")
                .font(.system(size: 20))
                .foregroundStyle(Color(.tertiaryLabel))
        }
    }

    @ViewBuilder
    private func phaseDot(for phase: Agent.Phase) -> some View {
        switch phase {
        case .working:
            Circle().fill(accent)
        case .blocked:
            Circle().fill(Color.orange)
        case .failed:
            Circle().fill(Color.red)
        case .unread:
            Circle().fill(accent)
        case .idle:
            Circle().fill(Color.green)
        case .notStarted, .stopped:
            Circle().strokeBorder(Color.secondary, lineWidth: 1.5)
        }
    }

    private func select(_ destination: ShareDestination) {
        messageFocused = false
        model.selectedDestination = destination
        model.errorMessage = nil
        let haptic = UISelectionFeedbackGenerator()
        haptic.selectionChanged()
    }

    private func submit() {
        messageFocused = false
        Task { @MainActor in
            let ok = await model.send()
            if ok {
                try? await Task.sleep(for: .milliseconds(350))
                onComplete()
            }
        }
    }
}
