// The loopback endpoint Claude Code's hooks talk to. Three routes, all authenticated by a
// per-launch key: `/claude/event` reports a lifecycle event, `/claude/decide` holds a question
// or permission request open until Sentient has decided it, and `/claude/mailbox` is a long
// poll that one idle conversation holds open until Sentient has text for it.
// The address and key are published in a private file the hook script reads at run time, so
// the hooks stay inert whenever Sentient is not running.

import Foundation
import Network

actor AgentHookEndpoint {
    static let directory = URL.sentientSupport.appendingPathComponent("Agents", isDirectory: true)
    static let descriptor = directory.appendingPathComponent("endpoint")
    /// A poll that outlives this is answered empty; the hook re-arms at the agent's next stop.
    static let mailboxLifetime: TimeInterval = 6 * 3_600
    /// The longest a hook waits on a decision before the agent's own prompt takes over.
    static let decisionLifetime: TimeInterval = 80

    private struct Poll {
        let id: UUID
        let continuation: CheckedContinuation<String?, Never>
    }

    private let key = UUID().uuidString + UUID().uuidString
    private let descriptor: URL
    private let onEvent: @Sendable (Data) async -> Void
    /// The hook's reply body with a callback saying whether it reached Claude Code, or nil for
    /// no decision.
    typealias Verdict = (reply: Data, delivered: @Sendable (Bool) async -> Void)
    private let onDecide: @Sendable (Data) async -> Verdict?
    private var clients: [UUID: NWConnection] = [:]
    private var listener: NWListener?
    private var startup: CheckedContinuation<UInt16, Error>?
    private var polls: [String: Poll] = [:]

    init(directory: URL = AgentHookEndpoint.directory, onEvent: @escaping @Sendable (Data) async -> Void,
         onDecide: @escaping @Sendable (Data) async -> Verdict? = { _ in nil }) {
        descriptor = directory.appendingPathComponent("endpoint")
        self.onEvent = onEvent; self.onDecide = onDecide
    }

    func start() async throws {
        guard listener == nil else { return }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = try NWListener(using: parameters)
        listener = server
        server.newConnectionHandler = { [weak self] client in
            client.start(queue: DispatchQueue(label: "sentient.agent-hooks.client"))
            Task { await self?.serve(client) }
        }
        server.stateUpdateHandler = { [weak self] state in Task { await self?.changed(state) } }
        let port = try await withCheckedThrowingContinuation { continuation in
            startup = continuation
            server.start(queue: DispatchQueue(label: "sentient.agent-hooks.listener"))
        }
        try FileManager.default.createDirectory(at: descriptor.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // Line one is the address, line two the key. Owner-only, replaced atomically.
        try Data("http://127.0.0.1:\(port)\n\(key)\n".utf8).write(to: descriptor, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: descriptor.path)
    }

    func stop() {
        try? FileManager.default.removeItem(at: descriptor)
        startup?.resume(throwing: CancellationError()); startup = nil
        listener?.cancel(); listener = nil
        // Requests already accepted are dropped too: nothing is answered once watching stops.
        clients.values.forEach { $0.cancel() }; clients.removeAll()
        let waiting = polls; polls.removeAll()
        waiting.values.forEach { $0.continuation.resume(returning: nil) }
    }

    // MARK: Mailbox

    /// Hands the text to that conversation's open poll. False when it has none, in which case
    /// the caller falls back to Claude Code's own messaging.
    func deliver(_ text: String, to conversation: String) -> Bool {
        guard let poll = polls.removeValue(forKey: conversation) else { return false }
        poll.continuation.resume(returning: text)
        return true
    }

    private func park(_ conversation: String, id: UUID) async -> String? {
        let expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(Self.mailboxLifetime)) } catch { return }
            await self?.release(conversation, id: id)
        }
        defer { expiry.cancel() }
        return await withCheckedContinuation { continuation in
            // A newer poll for the same conversation replaces the older one.
            polls[conversation]?.continuation.resume(returning: nil)
            polls[conversation] = Poll(id: id, continuation: continuation)
        }
    }

    private func release(_ conversation: String, id: UUID) {
        guard polls[conversation]?.id == id else { return }
        polls.removeValue(forKey: conversation)?.continuation.resume(returning: nil)
    }

    // MARK: HTTP

    private func changed(_ state: NWListener.State) {
        switch state {
        case .ready:
            if let port = listener?.port?.rawValue { startup?.resume(returning: port); startup = nil }
        case .failed:
            startup?.resume(throwing: URLError(.cannotConnectToHost)); startup = nil
            listener?.cancel(); listener = nil
        default: break
        }
    }

    private func serve(_ client: NWConnection) async {
        let id = UUID()
        clients[id] = client
        defer { clients[id] = nil; client.cancel() }
        do {
            let request = try await LoopbackHTTP.read(client, maximumBody: 1_048_576) { [key] headers in
                headers["authorization"] == "Bearer " + key && headers["origin"] == nil
                    && headers["host"]?.hasPrefix("127.0.0.1:") == true
            }
            guard request.method == "POST", listener != nil else {
                try await LoopbackHTTP.write(client, LoopbackHTTP.response(status: 405)); return
            }
            switch request.path {
            case "/claude/event":
                await onEvent(request.body)
                try await LoopbackHTTP.write(client, LoopbackHTTP.response(status: 200))
            case "/claude/decide":
                let verdict = await onDecide(request.body)
                guard listener != nil else { await verdict?.delivered(false); return }
                do {
                    try await LoopbackHTTP.write(client, LoopbackHTTP.response(status: 200, body: verdict?.reply ?? Data()))
                    await verdict?.delivered(true)
                } catch {
                    await verdict?.delivered(false)   // the hook had already given up
                    throw error
                }
            case "/claude/mailbox":
                await onEvent(request.body)
                guard let conversation = Self.conversation(in: request.body) else {
                    try await LoopbackHTTP.write(client, LoopbackHTTP.response(status: 400)); return
                }
                // The hook closing its side (the agent quit, or took a new prompt) ends the poll,
                // so a conversation never looks reachable after its listener has gone.
                let poll = UUID()
                client.receive(minimumIncompleteLength: 1, maximumLength: 16) { [weak self] _, _, complete, error in
                    if complete || error != nil { Task { await self?.release(conversation, id: poll) } }
                }
                let text = await park(conversation, id: poll)
                try await LoopbackHTTP.write(client, LoopbackHTTP.response(status: 200, contentType: "text/plain; charset=utf-8",
                                                                           body: Data((text ?? "").utf8)))
            default:
                try await LoopbackHTTP.write(client, LoopbackHTTP.response(status: 404))
            }
        } catch {
            let status = (error as? URLError)?.code == .userAuthenticationRequired ? 403 : 400
            try? await LoopbackHTTP.write(client, LoopbackHTTP.response(status: status))
        }
    }

    nonisolated static func conversation(in body: Data) -> String? {
        let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        return (object?["session_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }
}
