// Chats in the Codex desktop app. The app keeps them on a private Codex server, so they are read
// from what Codex saves (CodexDesktopChats) and from the app's windows (CodexAppWindows), and
// text reaches them through Codex's shared queue (CodexAgentConnector.queue). A chat is listed
// while it is open in a window, working, recently active, or handed over. Sentient cannot see or
// answer a prompt the app shows inside a chat, so these agents are never marked as decidable.

import Foundation

actor CodexDesktopConnector: AgentConnector {
    nonisolated let vendor = WatchedAgent.Vendor.codexApp
    /// A chat nobody has open still counts as running this long after it was last written.
    static let recency: TimeInterval = 30 * 60

    private let home: URL
    private let server: CodexAgentConnector
    private let appIsRunning: @Sendable () -> Bool
    private let openChatNames: @Sendable () -> Set<String>
    private var delegate: AgentDelegate?
    /// The chats last read from the index, and what the index looked like then: it is copied
    /// again only once Codex has written to it.
    private var chats: [CodexDesktopChats.Chat]?
    private var indexStamp = ""
    /// Where each listed chat's conversation is saved.
    private var conversations: [String: String] = [:]

    init(server: CodexAgentConnector,
         home: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true),
         appIsRunning: @escaping @Sendable () -> Bool = { CodexAppWindows.isRunning },
         openChatNames: @escaping @Sendable () -> Set<String> = { CodexAppWindows.openChatNames() }) {
        self.server = server; self.home = home; self.appIsRunning = appIsRunning; self.openChatNames = openChatNames
    }

    // Declared async like the protocol's defaults, so a call on the concrete type cannot resolve to those instead.
    func attend(_ delegate: AgentDelegate) async { self.delegate = delegate }

    func shutdown() async { chats = nil; indexStamp = ""; conversations = [:] }

    func snapshot() async -> [WatchedAgent]? {
        guard appIsRunning() else { conversations = [:]; return [] }
        let stamp = Self.stamp(of: home)
        if stamp != indexStamp || chats == nil {
            guard let read = CodexDesktopChats.recent(home: home) else { return nil }
            chats = read; indexStamp = stamp
        }
        let open = openChatNames(), now = Date()
        var agents: [WatchedAgent] = [], listed: [String: String] = [:]
        for chat in chats ?? [] {
            let id = WatchedAgent.identifier(.codexApp, chat.id)
            let written = CodexDesktopChats.lastWritten(chat.conversation)
            let recent = written.map { now.timeIntervalSince($0) < Self.recency } ?? false
            var wanted = recent || open.contains(chat.name)
            if !wanted, let delegate { wanted = await delegate.handles(id) }
            guard wanted, let tail = CodexDesktopChats.tail(of: chat.conversation) else { continue }
            agents.append(WatchedAgent(id: id, vendor: .codexApp, nativeID: chat.id, title: chat.name, cwd: chat.cwd,
                                       state: tail.working ? .working : .idle,
                                       updatedAt: tail.completedAt ?? chat.updatedAt, canDecide: false))
            listed[chat.id] = chat.conversation
        }
        conversations = listed
        return agents
    }

    func history(of agent: WatchedAgent, limit: Int) async throws -> [AgentMessage] {
        guard let conversation = conversations[agent.nativeID] else { throw AgentWatchError.unknownAgent }
        return CodexDesktopChats.messages(of: conversation, limit: limit * 2)
    }

    func interrupted(_ agent: WatchedAgent) async -> Bool {
        conversations[agent.nativeID].flatMap { CodexDesktopChats.tail(of: $0) }?.interrupted ?? false
    }

    func actions(of agent: WatchedAgent, limit: Int) async -> [AgentAction] {
        conversations[agent.nativeID].map { CodexDesktopChats.actions(of: $0, limit: limit) } ?? []
    }

    func send(_ text: String, to agent: WatchedAgent) async throws -> String {
        guard appIsRunning() else {
            throw AgentWatchError.notReachable("The Codex app is not open, so nothing was sent.")
        }
        try await server.queue(text, forThread: agent.nativeID)
        return "queued; the Codex app runs it as this chat's next turn"
    }

    /// Changes whenever Codex writes its index or renames a chat.
    private static func stamp(of home: URL) -> String {
        let index = CodexDesktopChats.index(in: home)?.path ?? ""
        return [index, index + "-wal", home.appendingPathComponent("session_index.jsonl").path].map { path in
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
            let written = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(written):\(attributes?[.size] as? Int ?? 0)"
        }.joined(separator: "|")
    }
}
