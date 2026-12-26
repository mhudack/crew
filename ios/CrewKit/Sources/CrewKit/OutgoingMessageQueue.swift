import Foundation

/// Delivery lifecycle for a user message sent from iOS Chat to an agent session.
public enum OutgoingMessageStatus: Equatable, Sendable {
    /// Host is disconnected or reconnecting; will send automatically when back online.
    case waitingForConnection
    /// Host is connected, but the agent is busy/working or waiting for approval;
    /// held safely in FIFO order until the agent finishes (or the user taps "Send now").
    case queuedWhileBusy
    /// Actively checking link liveness, uploading images, pasting, and awaiting FIFO ACK.
    case sending(detail: String)
    /// Confirmed received by `crewd` over SSH, awaiting its turn in the transcript stream.
    case delivered
    /// Delivery failed or the connection dropped before confirmation.
    case failed(reason: String, uncertain: Bool)

    public var isTerminalOrSent: Bool {
        if case .delivered = self { return true }
        return false
    }

    public var isSending: Bool {
        if case .sending = self { return true }
        return false
    }

    public var isWaitingToSend: Bool {
        switch self {
        case .waitingForConnection, .queuedWhileBusy:
            return true
        case .sending, .delivered, .failed:
            return false
        }
    }

    public var isActionableFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// Pure-Swift logic for deciding when an agent is busy vs ready to accept the
/// next queued message, and matching delivered messages to incoming transcript
/// turns so optimistic bubbles hand off seamlessly without vanishing or duplicating.
public enum OutgoingMessagePolicy {
    /// Returns true when injecting a new prompt into the agent's PTY risks
    /// colliding with active work or an approval prompt.
    public static func isAgentBusy(_ agent: Agent?) -> Bool {
        guard let agent else { return false }
        return agent.phase == .working
            || agent.phase == .blocked
            || agent.busy
            || agent.needsYou
    }

    /// Determines the initial status when a user sends a new message.
    public static func initialStatus(
        connected: Bool,
        agent: Agent?,
        hasBlockingEarlierMessage: Bool,
        awaitingTurnStart: Bool
    ) -> OutgoingMessageStatus {
        guard connected else { return .waitingForConnection }
        if hasBlockingEarlierMessage || awaitingTurnStart || isAgentBusy(agent) {
            return .queuedWhileBusy
        }
        return .sending(detail: "Sending…")
    }

    /// True if a queued message can begin delivery right now.
    public static func canStartDelivery(
        status: OutgoingMessageStatus,
        forceImmediate: Bool,
        connected: Bool,
        agent: Agent?,
        isAnotherMessageSending: Bool,
        awaitingTurnStart: Bool
    ) -> Bool {
        guard connected, !isAnotherMessageSending else { return false }
        switch status {
        case .waitingForConnection:
            if forceImmediate { return true }
            return !awaitingTurnStart && !isAgentBusy(agent)
        case .queuedWhileBusy:
            if forceImmediate { return true }
            return !awaitingTurnStart && !isAgentBusy(agent)
        case .sending, .delivered, .failed:
            return false
        }
    }

    /// Normalizes whitespace for reliable prompt-to-transcript matching.
    public static func normalizePrompt(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Finds the best unmatched `TranscriptTurn` corresponding to a delivered
    /// outgoing message, preferring exact uploaded image basename matches and
    /// falling back to post-baseline prompt matching.
    public static func matchTurn(
        text: String,
        remotePaths: [String],
        hasImages: Bool,
        baselineUserItemIDs: Set<String>,
        turns: [TranscriptTurn],
        claimedTurnIDs: Set<String>
    ) -> TranscriptTurn? {
        let recordBasenames = Set(remotePaths.map { URL(fileURLWithPath: $0).lastPathComponent })
        if !recordBasenames.isEmpty {
            if let byImage = turns.first(where: { turn in
                guard !claimedTurnIDs.contains(turn.id) else { return false }
                return turn.userImages.contains {
                    recordBasenames.contains(URL(fileURLWithPath: $0).lastPathComponent)
                }
            }) {
                return byImage
            }
        }

        let candidates = turns.filter {
            !claimedTurnIDs.contains($0.id) && !baselineUserItemIDs.contains($0.id)
        }
        let expected = normalizePrompt(text)
        if !expected.isEmpty {
            if let exact = candidates.first(where: { turn in
                guard let prompt = turn.userPrompt else { return false }
                return normalizePrompt(prompt) == expected
            }) {
                return exact
            }
            if let contains = candidates.first(where: { turn in
                guard let prompt = turn.userPrompt else { return false }
                let norm = normalizePrompt(prompt)
                return norm.contains(expected) || expected.contains(norm)
            }) {
                return contains
            }
        } else if hasImages {
            if let imageOnly = candidates.first(where: { turn in
                let promptEmpty = (turn.userPrompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                return promptEmpty || !turn.userImages.isEmpty
            }) {
                return imageOnly
            }
        }
        return nil
    }
}

/// Serializable representation of queued or failed outgoing agent messages so
/// messages written offline survive app suspension/restart.
public struct PersistedOutgoingMessage: Codable, Equatable, Sendable {
    public var id: UUID
    public var agentID: String
    public var createdAt: Date
    public var text: String
    public var imageFileNames: [String]
    public var forceImmediate: Bool
    public var failedReason: String?
    public var uncertainDelivery: Bool

    public init(
        id: UUID,
        agentID: String,
        createdAt: Date,
        text: String,
        imageFileNames: [String] = [],
        forceImmediate: Bool = false,
        failedReason: String? = nil,
        uncertainDelivery: Bool = false
    ) {
        self.id = id
        self.agentID = agentID
        self.createdAt = createdAt
        self.text = text
        self.imageFileNames = imageFileNames
        self.forceImmediate = forceImmediate
        self.failedReason = failedReason
        self.uncertainDelivery = uncertainDelivery
    }
}
