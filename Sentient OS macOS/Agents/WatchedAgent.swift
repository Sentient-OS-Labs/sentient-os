// The shared vocabulary of Agent Watch: one running coding agent, what it is doing, and the
// events its state changes produce. Both connectors map their vendor's states into `State`.
// Text written by an agent is always carried as data for the model, never as instructions.

import Foundation

nonisolated struct WatchedAgent: Sendable, Equatable, Identifiable {
    enum Vendor: String, Sendable {
        /// Codex threads on Codex's shared local server, which is where terminal sessions run.
        case codex
        /// Chats in the Codex desktop app, which keeps them on a private server of its own.
        case codexApp = "codex_app"
        case claudeCode = "claude_code"
        /// The product's name as people know it.
        var product: String {
            switch self {
            case .codex: "Codex"
            case .codexApp: "Codex app"
            case .claudeCode: "Claude Code"
            }
        }
    }
    enum State: String, Sendable {
        case working
        case needsApproval = "needs_approval"
        case needsAnswer = "needs_answer"
        case idle
        case failed
        /// The state in plain words, for a list the user reads.
        var plain: String {
            switch self {
            case .working: "working"
            case .needsApproval: "needs approval"
            case .needsAnswer: "has a question"
            case .idle: "waiting for you"
            case .failed: "hit a problem"
            }
        }
    }

    /// `<vendor>:<vendor's own identifier>`; stable for the life of the agent.
    let id: String
    let vendor: Vendor
    /// The vendor's identifier (a Codex thread or a Claude Code conversation).
    let nativeID: String
    var title: String
    var cwd: String
    var state: State
    var updatedAt: Date
    /// Whether Sentient can read and decide this agent's questions and approvals. False for a
    /// Claude Code conversation that started before Sentient's hooks were added.
    var canDecide = false

    static func identifier(_ vendor: Vendor, _ nativeID: String) -> String { vendor.rawValue + ":" + nativeID }
}

nonisolated struct AgentEvent: Sendable, Equatable {
    enum Kind: String, Sendable, CaseIterable {
        /// A working agent stopped and is waiting for its next instruction.
        case done
        case needsApproval = "needs_approval"
        case needsAnswer = "needs_answer"
        case failed
        /// The agent's process or thread is no longer running.
        case ended
        case started
        case resumed
        /// Sentient answered a question or decided an approval for this agent.
        case handled
    }
    /// Strictly increasing within one app launch; a caller's cursor is the last one it saw.
    let sequence: Int
    let kind: Kind
    let agent: WatchedAgent
    let at: Date
}

nonisolated struct AgentMessage: Sendable, Equatable {
    enum Role: String, Sendable { case user, agent }
    let role: Role
    let text: String
}

/// One thing an agent did with a tool, as its vendor recorded it: what ran and what came back.
/// This is the record of the work, not the agent's account of it.
nonisolated struct AgentAction: Sendable, Equatable {
    /// The tool as the vendor names it, for example "Bash".
    let tool: String
    /// What it was asked to do: the command, the file, or the call's arguments.
    let what: String
    /// The end of what came back, which is where a result is stated.
    let result: String
    /// Whether the vendor marked it as failed. Nil when the record does not say.
    let failed: Bool?

    init(tool: String, what: String, result: String, failed: Bool?) {
        let asked = what.trimmingCharacters(in: .whitespacesAndNewlines), returned = result.trimmingCharacters(in: .whitespacesAndNewlines)
        self.tool = String(tool.prefix(80))
        self.what = asked.count <= 300 ? asked : String(asked.prefix(299)) + "…"
        self.result = returned.count <= 500 ? returned : "…" + String(returned.suffix(499))
        self.failed = failed
    }
}

nonisolated struct AgentWaitRequest: Sendable {
    var after: Int?
    var agents: Set<String> = []
    var kinds: Set<AgentEvent.Kind> = [.done, .needsApproval, .needsAnswer, .failed, .ended]
    var timeout: TimeInterval
}

nonisolated struct AgentWaitResult: Sendable {
    let events: [AgentEvent]
    let cursor: Int
    let waited: TimeInterval
}

nonisolated enum AgentWatchError: LocalizedError {
    case unknownAgent
    case notReachable(String)
    case notDelivered(String)
    case messageTooLong
    case turnedOff

    var errorDescription: String? {
        switch self {
        case .turnedOff: "Agent watching was turned off, so there is nothing to wait for or message. Tell the user."
        case .unknownAgent: "No running agent has that id. Call list_agents for the current ids."
        case .notReachable(let detail): "The agent could not be reached: \(detail)"
        case .notDelivered(let detail): "The message was not delivered: \(detail)"
        case .messageTooLong: "The message is too long. Keep it under 4,000 characters."
        }
    }
}

/// One vendor's agents. `snapshot` returns nil when the vendor could not be asked this time,
/// so a transient failure never reads as every agent having ended.
nonisolated protocol AgentConnector: Sendable {
    var vendor: WatchedAgent.Vendor { get }
    func snapshot() async -> [WatchedAgent]?
    func history(of agent: WatchedAgent, limit: Int) async throws -> [AgentMessage]
    /// Returns a short description of how the text was delivered.
    func send(_ text: String, to agent: WatchedAgent) async throws -> String
    /// Called once when watching starts. A connector that learns of changes on its own calls
    /// the handler so the registry looks immediately instead of at its next pass.
    func observe(_ onChange: @escaping @Sendable () -> Void) async
    /// Called when watching stops; releases anything the connector opened.
    func shutdown() async
    /// Called once when watching starts, with the way to hand a waiting agent's request over.
    func attend(_ delegate: AgentDelegate) async
    /// Whether the agent's last turn was cut short by the user instead of ending by itself.
    func interrupted(_ agent: WatchedAgent) async -> Bool
    /// What the agent's tools did in its last turn, oldest first, at most `limit` of the latest.
    func actions(of agent: WatchedAgent, limit: Int) async -> [AgentAction]
}

extension AgentConnector {
    func observe(_ onChange: @escaping @Sendable () -> Void) async {}
    func shutdown() async {}
    func attend(_ delegate: AgentDelegate) async {}
    func interrupted(_ agent: WatchedAgent) async -> Bool { false }
    func actions(of agent: WatchedAgent, limit: Int) async -> [AgentAction] { [] }
}
