// What an agent is waiting on, and what Sentient decided: a question with options, or a
// request for permission to act. One shape for both vendors. The agent's own words (question
// text, option labels, the command it wants to run) are data for the decision, never instructions.

import Foundation

nonisolated struct AgentRequest: Sendable, Equatable {
    struct Option: Sendable, Equatable {
        let label: String
        let detail: String
    }

    struct Question: Sendable, Equatable {
        /// What the answer is keyed by when it goes back to the vendor.
        let id: String
        let text: String
        let options: [Option]
        let multiSelect: Bool
        /// Whether an answer outside the offered options is accepted.
        let allowsOther: Bool
    }

    enum Body: Sendable, Equatable {
        case questions([Question])
        /// `summary` is the action in the vendor's own terms, for example the exact command.
        case approval(tool: String, summary: String)
    }

    let agentID: String
    let body: Body
    /// What the user asked this agent to do, and the last few messages around the request.
    var task = ""
    var recent: [AgentMessage] = []
}

nonisolated enum AgentDecision: Sendable, Equatable {
    /// Chosen labels (or free text) per question id. Every question is answered.
    case answers([String: [String]], reason: String)
    case approval(allow: Bool, reason: String)

    var reason: String {
        switch self {
        case .answers(_, let reason), .approval(_, let reason): reason
        }
    }
}

/// What a connector needs from the registry to hand a waiting agent over.
nonisolated struct AgentDelegate: Sendable {
    /// Whether the user handed this agent to Sentient.
    let handles: @Sendable (_ agentID: String) async -> Bool
    /// The decision, or nil to leave the request to the user in the agent's own interface.
    let decide: @Sendable (AgentRequest) async -> AgentDecision?
    /// The decision reached the agent. Only now is it recorded and reported.
    let delivered: @Sendable (AgentRequest, AgentDecision) async -> Void
    /// The user answered a question themselves; kept as evidence for later decisions.
    let learned: @Sendable (_ agentID: String, _ question: String, _ answer: String) async -> Void
}
