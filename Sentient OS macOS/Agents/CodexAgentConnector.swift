// Codex agents, read from Codex's own local app-server daemon (the shared server that hosts
// terminal `codex` threads). Speaks its JSON-RPC over the daemon's Unix socket: lists loaded
// threads and their status, reads recent turns, and delivers text with turn/steer or the queue.
// Only connects when the user's daemon is already running; never starts or installs one.
// It joins a thread only while that thread is waiting on a question or an approval and the
// user handed it over; then it receives the pending request, replies with Sentient's decision,
// and leaves again. Codex keeps showing its own prompt throughout; whoever answers first wins.

import Foundation
import Darwin

actor CodexAgentConnector: AgentConnector {
    nonisolated let vendor = WatchedAgent.Vendor.codex
    private enum Failure: Error { case disconnected, timedOut, rejected(String), malformed }

    private let socketPath: String
    private var socket: UnixWebSocket?
    private var link: Task<UnixWebSocket, Error>?
    private var reader: Task<Void, Never>?
    private var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    private var nextID = 0
    /// Bumped by every disconnect, so a connection attempt that was already under way can tell
    /// it has been superseded and must not install its socket.
    private var epoch = 0
    /// Per thread: the thread's own update stamp when last asked, and when its last turn completed.
    private var completions: [String: (stamp: Double, completed: Double?)] = [:]
    private var delegate: AgentDelegate?
    /// Threads joined to receive what they are waiting on, and the requests already taken up.
    private var attending: Set<String> = []
    private var taken: [String] = []
    /// The last reading of each thread, reused when the server declines to read it once.
    private var known: [String: WatchedAgent] = [:]

    init(socketPath: String? = nil) {
        #if DEBUG
        let override = ProcessInfo.processInfo.environment["SENTIENT_AGENTS_CODEX_SOCKET"]
        #else
        let override: String? = nil
        #endif
        self.socketPath = socketPath ?? override ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/app-server-control/app-server-control.sock").path
    }

    // MARK: AgentConnector

    // Declared async like the protocol's defaults, so a call on the concrete type cannot resolve to those instead.
    func shutdown() async { disconnect() }

    func attend(_ delegate: AgentDelegate) async { self.delegate = delegate }

    func snapshot() async -> [WatchedAgent]? {
        guard FileManager.default.fileExists(atPath: socketPath) else { disconnect(); return [] }
        do {
            _ = try await connection()
        } catch UnixWebSocket.Failure.connect(let code) where code == ECONNREFUSED || code == ENOENT {
            return []   // a socket file with no daemon behind it
        } catch { return nil }
        do {
            var identifiers: [String] = []
            var cursor: String?
            repeat {
                var params: [String: Any] = [:]
                if let cursor { params["cursor"] = cursor }
                let page = try await request("thread/loaded/list", params)
                identifiers += page["data"] as? [String] ?? []
                cursor = page["nextCursor"] as? String
            } while cursor != nil && identifiers.count < 500
            var agents: [WatchedAgent] = []
            for identifier in identifiers {
                let reply: [String: Any]
                do { reply = try await request("thread/read", ["threadId": identifier, "includeTurns": false]) }
                catch Failure.rejected {
                    // The server answered, but not for this thread: keep what was last known of it.
                    if let last = known[identifier] { agents.append(last) }
                    continue
                }
                guard let thread = reply["thread"] as? [String: Any], !(thread["parentThreadId"] is String),
                      let state = Self.state(thread["status"]) else { continue }
                let name = (thread["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let preview = (thread["preview"] as? String ?? "").split(separator: "\n").first.map(String.init) ?? ""
                // Last activity is the completion of the last turn. The thread's own update stamp
                // also moves for renames and reads, so it only says when to ask again.
                let stamp = thread["updatedAt"] as? Double ?? 0
                if completions[identifier]?.stamp != stamp {
                    let latest = try? await request("thread/turns/list", ["threadId": identifier, "limit": 1,
                        "sortDirection": "desc", "itemsView": "notLoaded"])
                    let turn = (latest?["data"] as? [[String: Any]])?.first
                    let completed = turn?["status"] as? String == "inProgress" ? nil : turn?["completedAt"] as? Double
                    completions[identifier] = (stamp, completed ?? completions[identifier]?.completed)
                }
                let agent = WatchedAgent(id: WatchedAgent.identifier(.codex, identifier), vendor: .codex,
                    nativeID: identifier, title: String((name ?? (preview.isEmpty ? "Codex" : preview)).prefix(80)),
                    cwd: thread["cwd"] as? String ?? "", state: state,
                    updatedAt: Date(timeIntervalSince1970: completions[identifier]?.completed ?? 0), canDecide: true)
                agents.append(agent)
                known[identifier] = agent
                // Join only while it waits on something and the user handed it over. The server
                // then replays the pending request to this connection.
                let waiting = state == .needsApproval || state == .needsAnswer
                if waiting, !attending.contains(identifier), let delegate, await delegate.handles(agent.id) {
                    attending.insert(identifier)
                    if (try? await request("thread/resume", ["threadId": identifier, "excludeTurns": true])) == nil { attending.remove(identifier) }
                } else if !waiting, attending.remove(identifier) != nil {
                    _ = try? await request("thread/unsubscribe", ["threadId": identifier])
                }
            }
            completions = completions.filter { identifiers.contains($0.key) }
            attending = attending.filter { identifiers.contains($0) }
            known = known.filter { identifiers.contains($0.key) }
            return agents
        } catch { return nil }
    }

    func history(of agent: WatchedAgent, limit: Int) async throws -> [AgentMessage] {
        let turns = try await recentTurns(agent, limit: limit, items: "full")
        var messages: [AgentMessage] = []
        for turn in turns.reversed() {
            for item in turn["items"] as? [[String: Any]] ?? [] {
                switch item["type"] as? String {
                case "agentMessage":
                    if let text = item["text"] as? String, !text.isEmpty { messages.append(.init(role: .agent, text: text)) }
                case "userMessage":
                    let text = (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
                    if !text.isEmpty { messages.append(.init(role: .user, text: text)) }
                default: break
                }
            }
        }
        return messages
    }

    func send(_ text: String, to agent: WatchedAgent) async throws -> String {
        let input: [[String: Any]] = [["type": "text", "text": text, "text_elements": [[String: Any]]()]]
        do {
            // A running turn takes the text immediately; this also ends a clock.sleep early.
            if let turn = try await recentTurns(agent, limit: 1, items: "notLoaded").first,
               turn["status"] as? String == "inProgress", let turnID = turn["id"] as? String {
                do {
                    _ = try await request("turn/steer", ["threadId": agent.nativeID, "expectedTurnId": turnID, "input": input])
                    return "delivered into the agent's running turn"
                } catch Failure.rejected { /* the turn ended or cannot be steered; queue instead */ }
            }
            _ = try await request("thread/queue/add", ["threadId": agent.nativeID,
                "clientUserMessageId": UUID().uuidString, "input": input])
            return "queued; the agent takes it as its next turn"
        } catch Failure.rejected(let message) {
            throw AgentWatchError.notDelivered(message)
        } catch {
            throw AgentWatchError.notReachable("Codex's local server did not answer, so the message may or may not have arrived. Read the agent before sending again.")
        }
    }

    func interrupted(_ agent: WatchedAgent) async -> Bool {
        (try? await recentTurns(agent, limit: 1, items: "notLoaded"))?.first?["status"] as? String == "interrupted"
    }

    func actions(of agent: WatchedAgent, limit: Int) async -> [AgentAction] {
        let items = (try? await recentTurns(agent, limit: 1, items: "full"))?.first?["items"] as? [[String: Any]] ?? []
        return Array(items.compactMap(AgentAction.init(codexItem:)).suffix(max(1, limit)))
    }

    /// Queues text for a thread this server does not hold. Codex's queue is shared between its
    /// processes, so whichever one has the thread open, the desktop app included, runs the text
    /// as that thread's next turn. Refused when the shared server is not running.
    func queue(_ text: String, forThread thread: String) async throws {
        guard FileManager.default.fileExists(atPath: socketPath) else {
            throw AgentWatchError.notReachable("Codex's local server is not running, so nothing was sent. It starts when Codex is opened in a terminal.")
        }
        do {
            _ = try await request("thread/queue/add", ["threadId": thread, "clientUserMessageId": UUID().uuidString,
                "input": [["type": "text", "text": text, "text_elements": [[String: Any]]()]]])
        } catch Failure.rejected(let message) {
            throw AgentWatchError.notDelivered(message)
        } catch {
            throw AgentWatchError.notReachable("Codex's local server did not answer, so the message may or may not have arrived. Read the agent before sending again.")
        }
    }

    private func recentTurns(_ agent: WatchedAgent, limit: Int, items: String) async throws -> [[String: Any]] {
        let reply = try await request("thread/turns/list", ["threadId": agent.nativeID,
            "limit": max(1, min(limit, 20)), "sortDirection": "desc", "itemsView": items])
        return reply["data"] as? [[String: Any]] ?? []
    }

    nonisolated static func state(_ status: Any?) -> WatchedAgent.State? {
        guard let status = status as? [String: Any] else { return nil }
        switch status["type"] as? String {
        case "idle": return .idle
        case "systemError": return .failed
        case "active":
            let flags = status["activeFlags"] as? [String] ?? []
            if flags.contains("waitingOnApproval") { return .needsApproval }
            if flags.contains("waitingOnUserInput") { return .needsAnswer }
            return .working
        default: return nil   // notLoaded: not a running agent
        }
    }

    // MARK: Connection

    /// One shared attempt covers the socket upgrade and the initialize handshake, so a second
    /// caller never sends a request ahead of it.
    private func connection() async throws -> UnixWebSocket {
        if let link { return try await link.value }
        let task = Task { try await self.establish() }
        link = task
        do { return try await task.value } catch { if link == task { link = nil }; throw error }
    }

    private func establish() async throws -> UnixWebSocket {
        let path = socketPath, started = epoch
        let opened = try await Task.detached { try UnixWebSocket.open(path: path) }.value
        guard epoch == started else { opened.close(); throw Failure.disconnected }
        socket = opened
        reader = Task { [weak self] in
            do { for try await message in opened.messages { await self?.receive(message) } } catch {}
            await self?.closed(opened)
        }
        do {
            _ = try await call(opened, "initialize", ["clientInfo": ["name": "sentient_os", "title": "Sentient OS", "version": "1"],
                "capabilities": ["experimentalApi": true]])
            try opened.send(try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": "initialized"]))
        } catch { disconnect(); throw error }
        return opened
    }

    private func request(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        try await call(try await connection(), method, params)
    }

    private func call(_ socket: UnixWebSocket, _ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        nextID += 1
        let identifier = nextID
        let body = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": identifier, "method": method, "params": params])
        let expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            await self?.fail(identifier, Failure.timedOut)
        }
        defer { expiry.cancel() }
        let data = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            pending[identifier] = continuation
            do { try socket.send(body) } catch { fail(identifier, Failure.disconnected) }
        }
        guard let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.malformed }
        if let error = reply["error"] as? [String: Any] { throw Failure.rejected(error["message"] as? String ?? "request refused") }
        return reply["result"] as? [String: Any] ?? [:]
    }

    /// Replies carry an id and no method. A message with both is the server asking something of
    /// its clients; those are taken up only for threads this connector joined.
    private func receive(_ message: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: message) as? [String: Any] else { return }
        if let method = object["method"] as? String {
            if let id = object["id"], let params = object["params"] as? [String: Any] { asked(method, id: id, params) }
            return
        }
        guard let identifier = object["id"] as? Int, let continuation = pending.removeValue(forKey: identifier) else { return }
        continuation.resume(returning: message)
    }

    // MARK: Questions and approvals

    private func asked(_ method: String, id: Any, _ params: [String: Any]) {
        guard let thread = params["threadId"] as? String, attending.contains(thread), let delegate,
              let item = params["itemId"] as? String, !taken.contains(item),
              let reply = try? JSONSerialization.data(withJSONObject: id, options: .fragmentsAllowed) else { return }
        let agentID = WatchedAgent.identifier(.codex, thread)
        let body: AgentRequest.Body
        switch method {
        case "item/commandExecution/requestApproval":
            let parts = [(params["command"] as? String).map { "Command: " + $0 }, (params["cwd"] as? String).map { "Run from the folder: " + $0 },
                         (params["reason"] as? String).map { "The agent's stated reason: " + $0 }]
            body = .approval(tool: "a shell command", summary: parts.compactMap { $0 }.joined(separator: "\n"))
        case "item/fileChange/requestApproval":
            let parts = [(params["reason"] as? String).map { "The agent's stated reason: " + $0 }, (params["grantRoot"] as? String).map { "Files under: " + $0 }]
            body = .approval(tool: "file changes", summary: parts.compactMap { $0 }.joined(separator: "\n"))
        case "item/tool/requestUserInput":
            let rows = params["questions"] as? [[String: Any]] ?? []
            // A question asking for a secret is never Sentient's to answer.
            guard !rows.isEmpty, !rows.contains(where: { $0["isSecret"] as? Bool == true }) else { return }
            let questions: [AgentRequest.Question] = rows.compactMap { row in
                guard let key = row["id"] as? String, let text = row["question"] as? String else { return nil }
                let options = (row["options"] as? [[String: Any]] ?? []).compactMap { option in
                    (option["label"] as? String).map { AgentRequest.Option(label: $0, detail: option["description"] as? String ?? "") }
                }
                return .init(id: key, text: text, options: options, multiSelect: false,
                             allowsOther: row["isOther"] as? Bool == true || options.isEmpty)
            }
            guard questions.count == rows.count else { return }
            body = .questions(questions)
        default: return   // other requests stay with the user's own client
        }
        taken = Array((taken + [item]).suffix(200))
        let request = AgentRequest(agentID: agentID, body: body)
        // The request's id belongs to the connection it arrived on; the reply may only go back on that one.
        guard let origin = socket else { return }
        Task { await self.settle(request, thread: thread, reply: reply, on: origin, delegate: delegate) }
    }

    private func settle(_ request: AgentRequest, thread: String, reply: Data, on origin: UnixWebSocket, delegate: AgentDelegate) async {
        var request = request
        let agent = WatchedAgent(id: request.agentID, vendor: .codex, nativeID: thread, title: "", cwd: "", state: .working, updatedAt: Date())
        if let messages = try? await history(of: agent, limit: 2) {
            request.task = messages.last { $0.role == .user }?.text ?? ""
            request.recent = Array(messages.suffix(4))
        }
        guard let decision = await delegate.decide(request), socket === origin,
              let id = try? JSONSerialization.jsonObject(with: reply, options: .fragmentsAllowed) else { return }
        let result: [String: Any]
        switch (decision, request.body) {
        case (.approval(let allow, _), .approval):
            // Declining lets the agent carry on without the action; it does not end its turn.
            result = ["decision": allow ? "accept" : "decline"]
        case (.answers(let answers, _), .questions):
            result = ["answers": answers.mapValues { ["answers": $0] }]
        default: return
        }
        // If the user answered in their own client first, the server simply ignores this.
        guard let body = try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result]),
              (try? origin.send(body)) != nil else { return }
        await delegate.delivered(request, decision)
    }

    private func fail(_ identifier: Int, _ error: Error) {
        pending.removeValue(forKey: identifier)?.resume(throwing: error)
    }

    private func closed(_ ended: UnixWebSocket) {
        if socket === ended { disconnect() }
    }

    private func disconnect() {
        epoch += 1
        // A new connection replays whatever is still pending, under ids of its own.
        attending.removeAll(); taken.removeAll()
        socket?.close(); socket = nil; link = nil
        reader?.cancel(); reader = nil
        let waiting = pending; pending.removeAll()
        waiting.values.forEach { $0.resume(throwing: Failure.disconnected) }
    }
}

extension AgentAction {
    /// One finished item of a Codex turn, when it is a tool at work: a command, a file change or
    /// a connector call. Codex's server and its saved conversations name the same fields in two
    /// spellings, so both are read. Messages and reasoning are not actions.
    nonisolated init?(codexItem item: [String: Any]) {
        func field(_ snake: String, _ camel: String) -> Any? { item[snake] ?? item[camel] }
        func text(_ value: Any?) -> String {
            if let value = value as? String { return value }
            guard let value, !(value is NSNull), JSONSerialization.isValidJSONObject(value),
                  let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
        let status = item["status"] as? String
        switch (item["type"] as? String)?.lowercased() {
        case "commandexecution":
            // A saved conversation holds the command as its arguments, the last being what the shell ran.
            let command = (item["command"] as? [String])?.last ?? item["command"] as? String ?? ""
            let code = (field("exit_code", "exitCode") as? NSNumber)?.intValue
            self.init(tool: "command", what: command, result: text(field("aggregated_output", "aggregatedOutput")),
                      failed: code.map { $0 != 0 } ?? status.map { $0 == "failed" })
        case "filechange":
            let paths = (item["changes"] as? [String: Any])?.keys.sorted() ?? (item["changes"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
            self.init(tool: "file change", what: paths.joined(separator: ", "), result: text(item["stdout"]) + text(item["stderr"]),
                      failed: status.map { $0 != "completed" })
        case "mcptoolcall":
            self.init(tool: [item["server"] as? String, item["tool"] as? String].compactMap { $0 }.joined(separator: "."),
                      what: text(item["arguments"]), result: text(item["result"]) + text(item["error"]), failed: status.map { $0 == "failed" })
        default: return nil
        }
    }
}
