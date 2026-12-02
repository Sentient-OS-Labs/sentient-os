// What Sentient tells the user about their agents: that one they picked finished or still needs
// them, and, after Sentient answered or decided something for it, what it chose and why. While
// Sentient keeps an agent going, the user hears only when it is done, needs them, or was paused.
// Plain text; the agent's words are shown to the user as a quote and never passed on as instructions.

import Foundation

nonisolated struct AgentAlert: Sendable, Equatable {
    let title: String
    let body: String

    init(title: String, body: String) { self.title = title; self.body = body }

    /// The changes worth interrupting someone for. Starting, resuming and ending are not.
    static let kinds: Set<AgentEvent.Kind> = [.done, .needsApproval, .needsAnswer, .failed]

    init?(_ event: AgentEvent, lastMessage: String?) {
        let agent = event.agent
        let product = agent.vendor.product
        let place = agent.cwd.isEmpty ? product : "\(product) in \(URL(fileURLWithPath: agent.cwd).lastPathComponent)"
        let said = lastMessage.map { Self.excerpt($0) }.flatMap { $0.isEmpty ? nil : $0 }
        switch event.kind {
        case .done:
            title = "\(agent.title) finished"
            body = said ?? "\(place) is waiting for your next instruction."
        case .needsApproval:
            title = "\(agent.title) needs your approval"
            body = "\(place) is waiting for a permission decision."
        case .needsAnswer:
            title = "\(agent.title) has a question"
            body = said ?? "\(place) is waiting for your answer."
        case .failed:
            title = "\(agent.title) hit a problem"
            body = said ?? "\(place) stopped with an error."
        case .started, .resumed, .ended, .handled:
            return nil
        }
    }

    /// The note after a decision made for the user.
    init(_ decision: AgentDecision, for request: AgentRequest, agent: WatchedAgent) {
        switch (decision, request.body) {
        case (.answers(let answers, let reason), .questions(let questions)):
            title = "Sentient answered \(agent.title)"
            let pairs = questions.map { "\(Self.excerpt($0.text, 90)) → \((answers[$0.id] ?? []).joined(separator: ", "))" }
            body = Self.excerpt(pairs.joined(separator: "; ") + ". " + reason)
        case (.approval(let allow, let reason), .approval(_, let summary)):
            title = allow ? "Sentient allowed an action for \(agent.title)" : "Sentient declined an action for \(agent.title)"
            body = Self.excerpt(Self.excerpt(summary, 110) + ". " + reason)
        default:
            title = "Sentient decided for \(agent.title)"
            body = Self.excerpt(decision.reason)
        }
    }

    /// The note after an agent stopped and its supervisor concluded what that means. An
    /// instruction sent to keep it going is not worth interrupting anyone for.
    init?(_ step: AgentNextStep, agent: WatchedAgent) {
        switch step {
        case .tell, .waiting: return nil
        case .finished(let reason): title = "\(agent.title) is done"; body = Self.excerpt(reason)
        case .needsPerson(let reason): title = "\(agent.title) needs you"; body = Self.excerpt(reason)
        case .paused(let reason): title = "Sentient paused \(agent.title)"; body = Self.excerpt(reason)
        }
    }

    /// One line, short enough for a notification.
    static func excerpt(_ text: String, _ limit: Int = 240) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count <= limit ? line : String(line.prefix(limit - 1)) + "…"
    }
}
