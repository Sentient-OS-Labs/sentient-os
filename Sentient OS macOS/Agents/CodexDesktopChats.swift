// The Codex desktop app's chats, read from what Codex saves on disk: its thread index (always a
// copy, never the live database), its list of chat names, and each chat's saved conversation,
// whose last lines say whether a turn is running. The app runs a private Codex server Sentient
// cannot join, so this is how its chats are seen. Nothing here writes to Codex's files.

import Foundation

nonisolated enum CodexDesktopChats {
    struct Chat: Sendable, Equatable {
        let id: String
        var name: String
        let cwd: String
        /// Where Codex saves this chat's conversation.
        let conversation: String
        let updatedAt: Date
    }

    /// What the end of a saved conversation says about the chat right now.
    struct Tail: Sendable, Equatable {
        let working: Bool
        let completedAt: Date?
        let lastMessage: String?
        /// The last turn was cut short by the user instead of ending by itself.
        var interrupted = false
    }

    /// The newest thread index in Codex's folder, which Codex names by schema version.
    static func index(in home: URL) -> URL? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
        let versions = names.compactMap { name -> (Int, String)? in
            guard name.hasPrefix("state_"), name.hasSuffix(".sqlite"),
                  let version = Int(name.dropFirst(6).dropLast(7)) else { return nil }
            return (version, name)
        }
        return versions.max { $0.0 < $1.0 }.map { home.appendingPathComponent($0.1) }
    }

    /// The desktop app's own chats, most recently updated first. Empty when Codex has never run
    /// here; nil when its index could not be read this time.
    static func recent(home: URL, limit: Int = 60) -> [Chat]? {
        guard let index = index(in: home) else { return [] }
        guard let (copy, directory) = try? SQLiteDB.walSafeCopy(of: index.path) else { return nil }
        defer { try? FileManager.default.removeItem(at: directory) }
        var chats: [Chat] = []
        do {
            let reader = try SQLiteReader(path: copy.path)
            var columns: Set<String> = []
            try reader.forEachRow("PRAGMA table_info(threads)") { if let name = $0.text(1) { columns.insert(name) } }
            // An index laid out differently is one this reader does not understand; say so
            // instead of guessing at its columns.
            guard columns.isSuperset(of: ["id", "cwd", "title", "rollout_path", "updated_at", "source", "archived"]) else { return nil }
            // `vscode` is how Codex records its desktop app. Sub-agents and review helpers the
            // app starts for itself are not chats the user is having.
            let own = columns.contains("thread_source") ? " AND thread_source = 'user'" : ""
            try reader.forEachRow("""
                SELECT id, cwd, title, rollout_path, updated_at FROM threads
                WHERE source = 'vscode' AND archived = 0\(own) ORDER BY updated_at DESC LIMIT \(max(1, min(limit, 500)))
                """) { row in
                guard let id = row.text(0), let conversation = row.text(3), !conversation.isEmpty else { return }
                let opening = (row.text(2) ?? "").split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
                chats.append(Chat(id: id, name: String(opening.prefix(80)), cwd: row.text(1) ?? "", conversation: conversation,
                                  updatedAt: Date(timeIntervalSince1970: TimeInterval(row.int(4)))))
            }
        } catch { return nil }
        let names = names(in: home)
        return chats.map { chat in
            var named = chat
            if let name = names[chat.id] { named.name = name }
            if named.name.isEmpty { named.name = "Codex chat" }
            return named
        }
    }

    /// The names Codex gave its chats. The list is append-only, so a later line replaces an earlier one.
    static func names(in home: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: home.appendingPathComponent("session_index.jsonl")) else { return [:] }
        var names: [String: String] = [:]
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let id = row["id"] as? String, let name = row["thread_name"] as? String, !name.isEmpty else { continue }
            names[id] = String(name.prefix(80))
        }
        return names
    }

    /// When the saved conversation was last written, which moves all through a running turn.
    static func lastWritten(_ conversation: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: conversation))?[.modificationDate] as? Date
    }

    /// Reads only the end of the saved conversation. Nil when it cannot be read.
    static func tail(of conversation: String, bytes: Int = 262_144) -> Tail? {
        guard let lines = lastLines(of: conversation, bytes: bytes) else { return nil }
        var working: Bool?, completedAt: Date?, lastMessage: String?, interrupted = false
        for row in lines {
            guard row["type"] as? String == "event_msg", let payload = row["payload"] as? [String: Any] else { continue }
            let kind = payload["type"] as? String
            switch kind {
            case "task_started": working = true; interrupted = false
            case "task_complete", "turn_aborted":
                // A turn replaced by the user's next message was not stopped; only an interrupt is.
                working = false; interrupted = kind == "turn_aborted" && payload["reason"] as? String == "interrupted"
                completedAt = (row["timestamp"] as? String).flatMap(date) ?? completedAt
                if let message = payload["last_agent_message"] as? String, !message.isEmpty { lastMessage = message }
            default: break
            }
        }
        // A turn longer than the part read shows no start; a file still being written is one.
        let recentlyWritten = lastWritten(conversation).map { Date().timeIntervalSince($0) < 20 } ?? false
        return Tail(working: working ?? recentlyWritten, completedAt: completedAt, lastMessage: lastMessage, interrupted: interrupted)
    }

    /// What was said, oldest first, from the end of the saved conversation. Codex records each
    /// finished item of a turn; only the messages are kept. (The raw model input beside them is
    /// not used: it also holds project instructions and context filed as if the user wrote them.)
    static func messages(of conversation: String, limit: Int, bytes: Int = 1_048_576) -> [AgentMessage] {
        var messages: [AgentMessage] = []
        for row in lastLines(of: conversation, bytes: bytes) ?? [] {
            guard row["type"] as? String == "event_msg", let payload = row["payload"] as? [String: Any],
                  payload["type"] as? String == "item_completed", let item = payload["item"] as? [String: Any] else { continue }
            let role: AgentMessage.Role
            switch item["type"] as? String {
            case "UserMessage": role = .user
            case "AgentMessage": role = .agent
            default: continue
            }
            let text = (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { messages.append(AgentMessage(role: role, text: text)) }
        }
        return Array(messages.suffix(max(1, limit)))
    }

    /// What the agent's tools did in the chat's last turn, oldest first, from the items Codex saved.
    static func actions(of conversation: String, limit: Int, bytes: Int = 1_048_576) -> [AgentAction] {
        var actions: [AgentAction] = []
        for row in lastLines(of: conversation, bytes: bytes) ?? [] {
            guard row["type"] as? String == "event_msg", let payload = row["payload"] as? [String: Any] else { continue }
            if payload["type"] as? String == "task_started" { actions = [] }
            else if payload["type"] as? String == "item_completed", let item = payload["item"] as? [String: Any],
                    let action = AgentAction(codexItem: item) { actions.append(action) }
        }
        return Array(actions.suffix(max(1, limit)))
    }

    private static func lastLines(of conversation: String, bytes: Int) -> [[String: Any]]? {
        guard let handle = FileHandle(forReadingAtPath: conversation) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let start = size > UInt64(bytes) ? size - UInt64(bytes) : 0
        guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() else { return nil }
        var lines = data.split(separator: UInt8(ascii: "\n"))
        if start > 0, !lines.isEmpty { lines.removeFirst() }   // the read began partway through a line
        return lines.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    private static func date(_ stamp: String) -> Date? {
        try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(stamp)
    }
}
