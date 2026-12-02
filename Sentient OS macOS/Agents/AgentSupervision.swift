// What the supervisor holds for one handed-over agent: the model session that has read the
// person's knowledge base and this agent's chat, what it believes the person wants, how far
// that session has run, and where keeping the agent going stands (what was sent, how often,
// and whether it is finished or waiting for the person). Kept in one owner-only file so
// supervision survives a restart. An agent's entry is removed when it is taken back or ends,
// and all of it on Reset and Uninstall.

import Foundation

nonisolated struct AgentSupervision: Codable, Sendable, Equatable {
    let agentID: String
    /// The model session to resume. Nil until a first turn has succeeded.
    var session: String?
    /// Which model backend holds that session; it cannot be resumed on another.
    var backend: String
    /// What Sentient believes the person wants from this agent, written to them as "you".
    var goal = ""
    /// What has to be true for that to be finished.
    var finished: [String] = []
    /// The items of `finished` that the record of the agent's work, or the chat itself, shows are done.
    var shown: [String] = []
    /// Turns taken in the current session.
    var turns = 0
    /// The newest thing the person said that the session has been shown.
    var heard = ""
    var updatedAt = Date()

    /// Where keeping this agent going stands.
    enum Standing: String, Codable, Sendable {
        /// Sentient looks at each stop and sends the next instruction while work remains.
        case watching
        case finished
        case needsPerson = "needs_person"
        /// A limit was reached. Nothing more is sent until the person writes to the agent.
        case paused
    }
    var standing = Standing.watching
    /// Why it stands there, written to the person. Empty while watching.
    var note = ""
    /// When the stretch being worked on began: the first stop looked at after the person last wrote to the agent.
    var began = Date()
    /// Instructions sent in this stretch. The limits count these.
    var continued = 0
    /// The latest instructions sent, kept so they are never mistaken for the person's own words in the chat.
    var sent: [String] = []
    /// How the agent's latest turns in this stretch ended, to notice it stopping the same way again.
    var endings: [String] = []
    /// The stop last looked at, by the time the agent reported for it.
    var reviewed: Date?
    /// When Sentient chose to wait out the agent's latest stop, because the agent was still at
    /// work on something of its own. Nil once that stop has been looked at again.
    var waiting: Date?
    /// Whether the record has shown the agent's tools at work in this stretch. Work that used
    /// none, such as an answer written in the chat, has nothing to be tried.
    var acted = false
    /// Whether the agent has been sent a full test round in this stretch. Until it has, work
    /// its tools did is not taken as finished.
    var tested = false
}

nonisolated extension AgentSupervision {
    /// A file written by an earlier version lacks whatever has been added since. Each missing
    /// value takes its default, so what Sentient held survives an update instead of being dropped
    /// whole, which would have it look again at stops it already dealt with.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(agentID: try values.decode(String.self, forKey: .agentID),
                  backend: try values.decodeIfPresent(String.self, forKey: .backend) ?? "")
        session = try values.decodeIfPresent(String.self, forKey: .session)
        goal = try values.decodeIfPresent(String.self, forKey: .goal) ?? ""
        finished = try values.decodeIfPresent([String].self, forKey: .finished) ?? []
        shown = try values.decodeIfPresent([String].self, forKey: .shown) ?? []
        turns = try values.decodeIfPresent(Int.self, forKey: .turns) ?? 0
        heard = try values.decodeIfPresent(String.self, forKey: .heard) ?? ""
        updatedAt = try values.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        standing = (try values.decodeIfPresent(String.self, forKey: .standing)).flatMap(Standing.init(rawValue:)) ?? .watching
        note = try values.decodeIfPresent(String.self, forKey: .note) ?? ""
        began = try values.decodeIfPresent(Date.self, forKey: .began) ?? Date()
        continued = try values.decodeIfPresent(Int.self, forKey: .continued) ?? 0
        sent = try values.decodeIfPresent([String].self, forKey: .sent) ?? []
        endings = try values.decodeIfPresent([String].self, forKey: .endings) ?? []
        reviewed = try values.decodeIfPresent(Date.self, forKey: .reviewed)
        waiting = try values.decodeIfPresent(Date.self, forKey: .waiting)
        acted = try values.decodeIfPresent(Bool.self, forKey: .acted) ?? false
        tested = try values.decodeIfPresent(Bool.self, forKey: .tested) ?? false
    }
}

/// What the supervisor concluded when its agent stopped.
nonisolated enum AgentNextStep: Sendable, Equatable {
    /// Work remains that the agent can do: the next message for it. `test` marks the message
    /// that has the agent try everything for real, once the work looks done.
    case tell(String, reason: String, test: Bool = false)
    case finished(reason: String)
    /// Only the person can move it forward.
    case needsPerson(reason: String)
    /// A limit on how long Sentient keeps an agent going was reached.
    case paused(reason: String)
    /// The agent ended its turn with work of its own still running and carries on by itself when
    /// that finishes. Nothing is sent, and its next stop is looked at as usual.
    case waiting(reason: String)
}

actor AgentSupervisionStore {
    static let file = AgentHookEndpoint.directory.appendingPathComponent("supervision.json")

    private let file: URL
    private var held: [String: AgentSupervision]?

    init(file: URL = AgentSupervisionStore.file) { self.file = file }

    func get(_ agentID: String) -> AgentSupervision? { loaded()[agentID] }

    func set(_ supervision: AgentSupervision) {
        var all = loaded()
        all[supervision.agentID] = supervision
        save(all)
    }

    func remove(_ agentID: String) {
        var all = loaded()
        guard all.removeValue(forKey: agentID) != nil else { return }
        save(all)
    }

    func clear() {
        held = [:]
        try? FileManager.default.removeItem(at: file)
    }

    private func loaded() -> [String: AgentSupervision] {
        if let held { return held }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // One entry that cannot be read does not cost the others.
        let all = (try? Data(contentsOf: file)).flatMap { try? decoder.decode([String: Entry].self, from: $0) }?.compactMapValues(\.held) ?? [:]
        held = all
        return all
    }

    nonisolated private struct Entry: Decodable {
        let held: AgentSupervision?
        init(from decoder: Decoder) throws { held = try? AgentSupervision(from: decoder) }
    }

    private func save(_ all: [String: AgentSupervision]) {
        held = all
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(all) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        // Replaced in one step so a reader never sees half a file. The folder is owner-only.
        try? data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
