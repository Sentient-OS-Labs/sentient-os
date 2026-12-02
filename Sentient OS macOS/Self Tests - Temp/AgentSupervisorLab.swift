#if DEBUG
// Live check of the supervisor's judgment, with no agent involved: each recorded case is a chat
// and either what the agent's tools did in its last turn (a stop to judge) or a question or
// permission request (to decide). The real supervisor answers: the real model, a fresh session
// per case, sealed and read-only in the knowledge folder.
// Reads LAB_CASES, a JSON array of {name, cwd, chat: [{role, text}], guidance, sent: [earlier
// instructions], tested: whether one of those was the test round, actions: [{tool, what, result, failed}], request: {task, approval: {tool,
// summary}} or {task, questions: [{text, options: [{label, detail}], multi, other}]}}, and
// writes LAB_OUT. LAB_BACKEND picks the backend, LAB_PARALLEL how many cases run at once, and
// SENTIENT_VAULT_ROOT the knowledge folder. Nothing is sent anywhere and no hook or user
// setting is touched.
// Doc: Documentation - General - Self-Testing (Eval Harness).md
import Foundation

@MainActor enum AgentSupervisorLab {
    static func run() async {
        let env = ProcessInfo.processInfo.environment
        guard let casesPath = env["LAB_CASES"], let out = env["LAB_OUT"],
              let data = try? Data(contentsOf: URL(fileURLWithPath: casesPath)),
              let cases = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]], !cases.isEmpty else {
            Log("AGENT SUPERVISOR LAB: LAB_CASES and LAB_OUT are required"); return
        }
        let backend = ModelBackend(rawValue: env["LAB_BACKEND"] ?? "") ?? .chatgpt
        let parallel = max(1, min(Int(env["LAB_PARALLEL"] ?? "") ?? 4, 8))
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("agent-supervisor-lab-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let recorded = cases.enumerated().map { Case($0.element, index: $0.offset) }
        var results: [Int: Data] = [:]
        var next = 0
        await withTaskGroup(of: (Int, Data).self) { group in
            func start() {
                guard next < recorded.count else { return }
                let one = recorded[next]; next += 1
                group.addTask {
                    let result = await ModelBackend.$runOverride.withValue(backend) { await judge(one, backend: backend, scratch: scratch) }
                    return (one.index, (try? JSONSerialization.data(withJSONObject: result)) ?? Data())
                }
            }
            for _ in 0..<parallel { start() }
            for await (index, result) in group { results[index] = result; start() }
        }
        let ordered = recorded.compactMap { results[$0.index].flatMap { try? JSONSerialization.jsonObject(with: $0) } }
        let report: [String: Any] = ["backend": backend.rawValue, "cases": ordered]
        try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: out))
        Log("AGENT SUPERVISOR LAB: \(ordered.count) case(s) on \(backend.rawValue)")
    }

    /// One recorded case, read out of its JSON so it can cross to another task.
    private struct Case: Sendable {
        let index: Int
        let name: String
        let agent: WatchedAgent
        let chat: [AgentMessage]
        let guidance: String
        let sent: [String]
        let tested: Bool
        let actions: [AgentAction]
        let request: AgentRequest?

        init(_ row: [String: Any], index: Int) {
            self.index = index
            name = row["name"] as? String ?? "case \(index + 1)"
            agent = WatchedAgent(id: "claude_code:lab-\(index)", vendor: .claudeCode, nativeID: "lab-\(index)", title: "lab",
                                 cwd: row["cwd"] as? String ?? "", state: .idle, updatedAt: Date())
            chat = (row["chat"] as? [[String: Any]] ?? []).compactMap { message in
                (message["text"] as? String).map { AgentMessage(role: message["role"] as? String == "agent" ? .agent : .user, text: $0) }
            }
            guidance = row["guidance"] as? String ?? ""
            sent = row["sent"] as? [String] ?? []
            tested = row["tested"] as? Bool ?? false
            actions = (row["actions"] as? [[String: Any]] ?? []).map {
                AgentAction(tool: $0["tool"] as? String ?? "", what: $0["what"] as? String ?? "", result: $0["result"] as? String ?? "", failed: $0["failed"] as? Bool)
            }
            guard let asked = row["request"] as? [String: Any] else { request = nil; return }
            let body: AgentRequest.Body
            if let approval = asked["approval"] as? [String: Any] {
                body = .approval(tool: approval["tool"] as? String ?? "", summary: approval["summary"] as? String ?? "")
            } else {
                body = .questions((asked["questions"] as? [[String: Any]] ?? []).enumerated().map { number, question in
                    AgentRequest.Question(id: "q\(number + 1)", text: question["text"] as? String ?? "",
                        options: (question["options"] as? [[String: Any]] ?? []).map { .init(label: $0["label"] as? String ?? "", detail: $0["detail"] as? String ?? "") },
                        multiSelect: question["multi"] as? Bool ?? false, allowsOther: question["other"] as? Bool ?? false)
                })
            }
            var made = AgentRequest(agentID: agent.id, body: body)
            made.task = asked["task"] as? String ?? chat.first { $0.role == .user }?.text ?? ""
            made.recent = Array(chat.suffix(6))
            request = made
        }
    }

    nonisolated private static func judge(_ one: Case, backend: ModelBackend, scratch: URL) async -> [String: Any] {
        let store = AgentSupervisionStore(file: scratch.appendingPathComponent("\(one.index).json"))
        if !one.sent.isEmpty {
            var held = AgentSupervision(agentID: one.agent.id, backend: backend.rawValue)
            held.sent = one.sent; held.continued = one.sent.count
            held.acted = one.tested; held.tested = one.tested
            // What the person last wrote is taken as heard, so the instructions count as this stretch's.
            held.heard = one.chat.last { $0.role == .user && !AgentSupervisor.own($0, one.sent) }.map { AgentSupervisor.clipped($0.text, 200) } ?? ""
            await store.set(held)
        }
        let supervisor = AgentSupervisor(engine: .live, store: store)
        let began = Date()
        var result: [String: Any] = ["name": one.name]
        if let request = one.request {
            let chat = one.chat
            switch await supervisor.decide(request, agent: one.agent, guidance: one.guidance, evidence: [], chat: { chat }) {
            case nil: result["concluded"] = "nothing"
            case .answers(let answers, let reason):
                result["concluded"] = "answers"; result["reason"] = reason
                result["said"] = answers.sorted { $0.key < $1.key }.map { $0.value.joined(separator: ", ") }.joined(separator: " | ")
            case .approval(let allow, let reason): result["concluded"] = allow ? "allowed" : "declined"; result["reason"] = reason
            }
        } else {
            switch await supervisor.review(one.agent, guidance: one.guidance, evidence: [], chat: one.chat, actions: one.actions) {
            case nil: result["concluded"] = "nothing"
            case .tell(let instruction, let reason, let test): result["concluded"] = test ? "test" : "continue"; result["said"] = instruction; result["reason"] = reason
            case .finished(let reason): result["concluded"] = "finished"; result["reason"] = reason
            case .needsPerson(let reason): result["concluded"] = "needs_person"; result["reason"] = reason
            case .paused(let reason): result["concluded"] = "paused"; result["reason"] = reason
            case .waiting(let reason): result["concluded"] = "wait"; result["reason"] = reason
            }
        }
        let held = await store.get(one.agent.id)
        result["seconds"] = Date().timeIntervalSince(began)
        result["goal"] = held?.goal ?? ""; result["finished"] = held?.finished ?? []; result["shown"] = held?.shown ?? []
        return result
    }
}
#endif
