#if DEBUG
// Live check of Agent Watch deciding for real agents with the real model, without touching the
// user's settings. Runs its own registry against a private support folder, writes Claude Code
// hook settings for a throwaway session to load with `--settings`, hands over only agents whose
// title starts with LAB_AGENT_PREFIX, and records every decision and note it produced.
// Doc: Documentation - General - Self-Testing (Eval Harness).md
import Foundation

@MainActor enum AgentWatchLab {
    actor Notes {
        var all: [[String: String]] = []
        func add(_ alert: AgentAlert) { all.append(["title": alert.title, "body": alert.body]) }
    }

    static func run() async {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["LAB_ROOT"], let prefix = env["LAB_AGENT_PREFIX"], !prefix.isEmpty else {
            Log("AGENT WATCH LAB: LAB_ROOT and LAB_AGENT_PREFIX are required"); return
        }
        let root = URL(fileURLWithPath: path, isDirectory: true), support = root.appendingPathComponent("support", isDirectory: true)
        let seconds = Double(env["LAB_SECONDS"] ?? "") ?? 120
        do {
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            try ClaudeHookInstaller.install(settings: root.appendingPathComponent("claude-settings.json"),
                                            script: root.appendingPathComponent("claude-hook.sh"), descriptor: support.appendingPathComponent("endpoint"))
        } catch { Log("AGENT WATCH LAB: setup failed \(ErrorLabel(error))"); return }

        let notes = Notes(), suite = "agent-watch-lab-" + UUID().uuidString
        UserDefaults(suiteName: suite)?.set(env["LAB_GUIDANCE"] ?? "", forKey: AgentRegistry.guidanceKey)
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let codex = CodexAgentConnector()
        let registry = AgentRegistry(connectors: [codex, CodexDesktopConnector(server: codex), ClaudeCodeAgentConnector(support: support, hooksPresent: { true })], suite: suite,
                                     supervisor: AgentSupervisor(engine: .live, store: AgentSupervisionStore(file: root.appendingPathComponent("supervision.json"))),
                                     log: AgentDecisionLog(file: root.appendingPathComponent("decisions.jsonl"))) { await notes.add($0) }
        await registry.start()
        try? Data("ready\n".utf8).write(to: root.appendingPathComponent("ready"))
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !FileManager.default.fileExists(atPath: root.appendingPathComponent("stop").path) {
            await registry.refresh()
            let picked = await registry.pickedIDs()
            for agent in await registry.current().agents where agent.title.hasPrefix(prefix) && !picked.contains(agent.id) {
                await registry.setPicked(agent.id, true)
                Log("AGENT WATCH LAB: handed over one \(agent.vendor.rawValue) agent, can decide=\(agent.canDecide)")
            }
            try? await Task.sleep(for: .seconds(1))
        }
        let decisions = await registry.decisions(100).map {
            ["agent": $0.agent, "kind": $0.kind.rawValue, "asked": $0.asked, "choice": $0.choice, "reason": $0.reason, "by": $0.by.rawValue]
        }
        let events = await registry.recentEvents(limit: 60).map { "\($0.kind.rawValue) \($0.agent.vendor.rawValue) \($0.agent.state.rawValue)" }
        var understood: [[String: Any]] = []
        for id in await registry.pickedIDs() {
            if let held = await registry.supervision(of: id) {
                understood.append(["goal": held.goal, "finished": held.finished, "turns": held.turns, "resumable": held.session != nil,
                                   "shown": held.shown, "standing": held.standing.rawValue, "note": held.note, "continued": held.continued, "sent": held.sent])
            }
        }
        let result: [String: Any] = ["decisions": decisions, "notes": await notes.all, "events": events, "understood": understood]
        try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("result.json"))
        await registry.stop()
        Log("AGENT WATCH LAB: finished with \(decisions.count) decision(s)")
    }
}
#endif
