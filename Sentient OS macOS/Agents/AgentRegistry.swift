// The app-lifetime table of the user's running coding agents. Polls each connector, turns
// state changes into numbered events, and parks `wait` callers until a matching event arrives.
// For the agents the user picked it also decides: a connector hands over a waiting agent's
// question or permission request, that agent's supervisor answers it, and the decision is logged
// and reported to the user. And it keeps them going: when a picked agent stops, its supervisor
// says whether what the user wants is done, and while it is not, the next instruction is sent
// to the agent. Watching itself uses no model. Off unless `enabledKey` is set, and
// nothing is picked until the user picks it. Home's Agents dropdown turns watching on while it is
// open (`present`); once it is closed with no agent handed over, watching ends itself.

import Foundation

actor AgentRegistry {
    static let shared: AgentRegistry = {
        let codex = CodexAgentConnector()
        return AgentRegistry(connectors: [codex, CodexDesktopConnector(server: codex), ClaudeCodeAgentConnector.shared],
                             supervisor: AgentSupervisor(engine: .live)) { alert in
            await Notify.now(title: alert.title, body: alert.body)
        }
    }()
    static let enabledKey = "agents.watchEnabled"
    static let pickedKey = "agents.pickedIDs"
    /// The user's own words on how to decide for them. Optional.
    static let guidanceKey = "agents.guidance"
    nonisolated static var isEnabled: Bool { forcedOn || UserDefaults.standard.bool(forKey: enabledKey) }
    /// DEBUG harnesses keep watching on without touching the preference.
    nonisolated private static var forcedOn: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["SENTIENT_AGENT_WATCH"] == "1"
        #else
        false
        #endif
    }

    private struct Waiter {
        let request: AgentWaitRequest
        let after: Int
        let began: Date
        let continuation: CheckedContinuation<AgentWaitResult, Error>
        let expiry: Task<Void, Never>
    }

    private let connectors: [any AgentConnector]
    private let supervisor: AgentSupervisor?
    private let log: AgentDecisionLog
    private let notify: @Sendable (AgentAlert) async -> Void
    /// Approvals decided for an agent during its current turn, by action and the guidance in force:
    /// the same action asked again in that turn gets the same answer without another model call.
    private var settled: [String: [String: AgentDecision]] = [:]
    /// When a picked agent was first missing from its vendor's listing. A pick is dropped only
    /// after the agent has stayed missing, never for one odd listing.
    private var missing: [String: Date] = [:]
    /// The agents whose latest stop is being looked at, and the stop last looked at for each.
    private var reviewing: Set<String> = []
    private var looked: [String: Date] = [:]
    /// One stop can be reported at slightly different times by a hook and by a listing.
    private static let sameStop: TimeInterval = 5
    private let forgetAfter: TimeInterval
    /// How long a "needs you" note is held back for an agent Sentient can decide for.
    static let settleWindow: TimeInterval = 80
    /// Where picks are kept: a named preferences suite, or the app's own when nil.
    private let suite: String?
    private var defaults: UserDefaults { suite.flatMap(UserDefaults.init(suiteName:)) ?? .standard }
    /// The agents the user asked to be told about. Nothing is picked for them.
    private var picked: Set<String>
    private var agents: [String: WatchedAgent] = [:]
    private var events: [AgentEvent] = []
    private var sequence = 0
    private var waiters: [UUID: Waiter] = [:]
    private var observers = 0
    /// The last handed-over agent has just gone; the loop checks whether anything is left to watch for.
    private var emptied = false
    private var loop: Task<Void, Never>?
    private var nap: Task<Void, Never>?
    private var pass: Task<Void, Never>?
    private var refreshAgain = false
    private var generation = 0
    /// The connectors still closing down from the last stop; a start waits for them.
    private var winding: Task<Void, Never>?

    init(connectors: [any AgentConnector], suite: String? = nil, supervisor: AgentSupervisor? = nil,
         log: AgentDecisionLog = AgentDecisionLog(), forgetAfter: TimeInterval = 60,
         notify: @escaping @Sendable (AgentAlert) async -> Void = { _ in }) {
        self.connectors = connectors; self.notify = notify; self.suite = suite
        self.supervisor = supervisor; self.log = log; self.forgetAfter = forgetAfter
        picked = Set((suite.flatMap(UserDefaults.init(suiteName:)) ?? .standard).stringArray(forKey: Self.pickedKey) ?? [])
    }

    // MARK: Lifecycle

    func start() {
        guard loop == nil else { return }
        let nudge: @Sendable () -> Void = { [weak self] in Task { await self?.refresh() } }
        let delegate = AgentDelegate(handles: { [weak self] agentID in await self?.handles(agentID) ?? false },
                                     decide: { [weak self] request in await self?.decide(request) },
                                     delivered: { [weak self] request, decision in await self?.delivered(request, decision) },
                                     learned: { [weak self] agentID, question, answer in await self?.learned(agentID, question, answer) })
        let closing = winding
        loop = Task { [weak self, connectors] in
            await closing?.value
            for connector in connectors { await connector.observe(nudge); await connector.attend(delegate) }
            while !Task.isCancelled {
                await self?.refresh()
                if await self?.lapse() != false { break }
                await self?.pause()
            }
        }
    }

    /// Ends watching. Parked callers are told plainly that it was turned off, and anything
    /// already under way (a look at the connectors, a decision, a held-back note) is discarded
    /// when it comes back, because the generation it started in is over.
    func stop() async {
        guard loop != nil else { await winding?.value; return }
        loop?.cancel(); loop = nil
        nap?.cancel(); nap = nil
        generation += 1
        for waiter in waiters.values {
            waiter.expiry.cancel()
            waiter.continuation.resume(throwing: AgentWatchError.turnedOff)
        }
        waiters.removeAll(); agents.removeAll(); settled.removeAll(); missing.removeAll()
        reviewing.removeAll(); looked.removeAll()
        emptied = false
        let closing = Task { [connectors] in for connector in connectors { await connector.shutdown() } }
        winding = closing
        await closing.value
        if winding == closing { winding = nil }
    }

    /// Close attention only while a caller is parked or a window is showing the table.
    private func pause() async {
        let seconds: Double = wantsCloseAttention ? 2 : 10
        let rest = Task<Void, Never> { try? await Task.sleep(for: .seconds(seconds)) }
        nap = rest
        await rest.value
        if nap == rest { nap = nil }
    }

    /// Reset and Uninstall: stop watching, forget the setting, and take Sentient's entries back
    /// out of Claude Code's settings so nothing of ours is left running in another app.
    @MainActor static func teardown(defaults: UserDefaults = .standard) async {
        defaults.removeObject(forKey: enabledKey)
        defaults.removeObject(forKey: pickedKey)
        defaults.removeObject(forKey: guidanceKey)
        defaults.removeObject(forKey: ClaudeHookInstaller.addedKey)
        await shared.stop()
        await shared.forget()
        do { try ClaudeHookInstaller.remove() } catch { Log("agent watch: hook removal failed \(ErrorLabel(error))") }
    }

    private var wantsCloseAttention: Bool { !waiters.isEmpty || observers > 0 || !picked.isEmpty }

    // MARK: Home's agent list

    /// The list of agents is on screen: watch while it shows, so there is a list to show.
    func present() {
        observers += 1
        defaults.set(true, forKey: Self.enabledKey)
        start()
        nap?.cancel()
    }

    /// The list closed. With no agent handed over there is nothing left to watch for.
    func dismiss() async {
        observers = max(0, observers - 1)
        await rest()
    }

    /// After the last handed-over agent has gone, watching ends itself. True when it did.
    private func lapse() async -> Bool {
        guard emptied else { return false }
        emptied = false
        return await rest()
    }

    /// Turns watching off when nobody is looking at the list, no caller is parked, and no agent
    /// is handed over. True when it did.
    @discardableResult private func rest() async -> Bool {
        guard loop != nil, observers == 0, waiters.isEmpty, picked.isEmpty, !Self.forcedOn else { return false }
        defaults.set(false, forKey: Self.enabledKey)
        await stop()
        return true
    }

    // MARK: Picking

    func pickedIDs() -> Set<String> { picked }

    func setPicked(_ agentID: String, _ on: Bool) {
        guard on != picked.contains(agentID) else { return }
        if on { picked.insert(agentID) } else { picked.remove(agentID); settled[agentID] = nil; missing[agentID] = nil; looked[agentID] = nil }
        defaults.set(picked.sorted(), forKey: Self.pickedKey)
        nap?.cancel()
        // Handing over starts the supervisor: an agent that has already stopped is picked up
        // where it stands, a working one is read so its first stop is understood. Taking back
        // ends what the supervisor held.
        if on {
            let stopped = agents[agentID]?.state == .idle
            Task { if stopped { await self.carryOn(agentID) } else { await self.understand(agentID) } }
        } else if let supervisor { Task { await supervisor.end(agentID) } }
    }

    /// Hands a running agent over or takes it back, for a caller that names it by id.
    func manage(_ agentID: String, _ on: Bool) throws -> WatchedAgent {
        let (agent, _) = try resolve(agentID)
        setPicked(agentID, on)
        return agent
    }

    /// Reset and Uninstall: no picks, no remembered decisions, no record.
    private func forget() async {
        picked.removeAll(); settled.removeAll(); missing.removeAll()
        await log.clear()
        await supervisor?.forgetAll()
    }

    /// Handed over, and watching is on.
    private func handles(_ agentID: String) -> Bool { loop != nil && picked.contains(agentID) }
    func addObserver() { observers += 1; nap?.cancel() }
    func removeObserver() { observers = max(0, observers - 1) }

    // MARK: Deciding

    /// A connector's hand-over of what one agent is waiting on. Nil leaves it with the user.
    /// Nothing is recorded here; that happens in `delivered`, once the decision reached the agent.
    func decide(_ request: AgentRequest) async -> AgentDecision? {
        guard handles(request.agentID), let supervisor else { return nil }
        let agent = agents[request.agentID] ?? Self.placeholder(request.agentID)
        let guidance = defaults.string(forKey: Self.guidanceKey) ?? ""
        if let memo = Self.memo(request, guidance: guidance), let earlier = settled[request.agentID]?[memo] { return earlier }
        let began = generation
        let evidence = await log.evidence(folder: agent.cwd, limit: 12)
        let made = await supervisor.decide(request, agent: agent, guidance: guidance, evidence: evidence,
                                           chat: { [weak self] in await self?.chat(of: agent.id) ?? [] })
        // Switched off or taken back while the model was thinking: the user decides after all.
        guard let made, generation == began, handles(request.agentID) else { return nil }
        return made
    }

    private func delivered(_ request: AgentRequest, _ decision: AgentDecision) async {
        guard handles(request.agentID) else { return }
        let agent = agents[request.agentID] ?? Self.placeholder(request.agentID)
        if let memo = Self.memo(request, guidance: defaults.string(forKey: Self.guidanceKey) ?? "") {
            // The same action again in this turn: already recorded and reported once.
            if settled[request.agentID]?[memo] == decision { return }
            if (settled[request.agentID]?.count ?? 0) >= 100 { settled[request.agentID] = nil }
            settled[request.agentID, default: [:]][memo] = decision
        }
        let began = generation
        for record in Self.records(decision, request, agent: agent, by: .sentient) {
            await log.add(record)
            guard generation == began else { return }
        }
        emit(.handled, agents[request.agentID] ?? agent)
        let notify = notify
        Task { await notify(AgentAlert(decision, for: request, agent: agent)) }
    }

    /// Only approvals are remembered, keyed by the exact action and the guidance it was decided under.
    nonisolated private static func memo(_ request: AgentRequest, guidance: String) -> String? {
        guard case .approval(let tool, let summary) = request.body else { return nil }
        return [tool, summary, guidance].joined(separator: "\u{1}")
    }

    private func learned(_ agentID: String, _ question: String, _ answer: String) async {
        guard loop != nil else { return }
        let agent = agents[agentID] ?? Self.placeholder(agentID)
        await log.add(AgentDecisionRecord(agentID: agentID, agent: agent.title, folder: agent.cwd, kind: .question,
                                          asked: question, choice: answer, reason: "", by: .user))
        await supervisor?.heard(agentID, "the person answered \(AgentSupervisor.quoted(question, 200)) themselves with \(AgentSupervisor.quoted(answer, 120))")
    }

    // MARK: Understanding

    /// What Sentient believes the person wants from an agent they handed over, once worked out.
    func supervision(of agentID: String) async -> AgentSupervision? {
        guard picked.contains(agentID) else { return nil }
        return await supervisor?.supervision(of: agentID)
    }

    /// Has the agent's supervisor read its chat and work out what the person wants.
    private func understand(_ agentID: String) async {
        guard handles(agentID), let supervisor, let agent = agents[agentID] else { return }
        let guidance = defaults.string(forKey: Self.guidanceKey) ?? ""
        let evidence = await log.evidence(folder: agent.cwd, limit: 12)
        await supervisor.begin(agent, guidance: guidance, evidence: evidence, chat: { [weak self] in await self?.chat(of: agentID) ?? [] })
    }

    // MARK: Keeping an agent going

    /// A handed-over agent stopped. Its supervisor says whether what the user wants is done;
    /// while it is not, the next instruction goes to the agent and nobody is interrupted. The
    /// user hears when it is done, needs them, or a limit was reached. `event` is the stop as
    /// first noticed, reported as it is when the supervisor has nothing to conclude.
    private func carryOn(_ agentID: String, after event: AgentEvent? = nil) async {
        guard handles(agentID), let supervisor, let agent = agents[agentID], agent.state == .idle,
              !reviewing.contains(agentID), let connector = connectors.first(where: { $0.vendor == agent.vendor }) else { return }
        let stop = agent.updatedAt
        if let seen = looked[agentID], stop <= seen { return }
        reviewing.insert(agentID)
        defer { reviewing.remove(agentID) }
        let began = generation
        if let reviewed = await supervisor.supervision(of: agentID)?.reviewed, stop <= reviewed { looked[agentID] = reviewed; return }
        // The user stopped it themselves: it stays stopped until they say more.
        if await connector.interrupted(agent) { looked[agentID] = stop; return }
        let messages = await chat(of: agentID)
        let guidance = defaults.string(forKey: Self.guidanceKey) ?? ""
        let evidence = await log.evidence(folder: agent.cwd, limit: 12)
        let actions = await connector.actions(of: agent, limit: 20)
        let step = await supervisor.review(agent, guidance: guidance, evidence: evidence, chat: messages, actions: actions)
        guard generation == began, handles(agentID) else { return }
        looked[agentID] = stop
        // Working again while the supervisor thought: its next stop is the one to look at.
        guard let now = agents[agentID], now.state == .idle else { return }
        guard now.updatedAt.timeIntervalSince(stop) <= Self.sameStop else {
            // It ran another turn and stopped again meanwhile, so the conclusion is about a turn that is over.
            reviewing.remove(agentID)
            return await carryOn(agentID, after: event)
        }
        looked[agentID] = max(stop, now.updatedAt)
        let notify = notify
        switch step {
        case nil:
            if let event { tell(event) }
        case .tell(let instruction, let reason, let test):
            do {
                _ = try await connector.send(instruction, to: now)
                await supervisor.told(agentID, instruction, stop: stop, test: test)
                let ending = messages.last { $0.role == .agent }?.text ?? ""
                await log.add(AgentDecisionRecord(agentID: agentID, agent: now.title, folder: now.cwd, kind: .instruction,
                                                  asked: AgentSupervisor.clipped(ending, 600), choice: instruction, reason: reason, by: .sentient))
                guard generation == began else { return }
                emit(.handled, agents[agentID] ?? now)
                // A message that travels slowly can be answered before it is confirmed sent. That
                // stop arrived while this one was still being dealt with, so it is looked at now.
                if let after = agents[agentID], after.state == .idle, after.updatedAt.timeIntervalSince(now.updatedAt) > Self.sameStop {
                    reviewing.remove(agentID)
                    return await carryOn(agentID, after: event)
                }
                Task { await self.refresh() }
            } catch {
                let note = "Sentient could not send it the next instruction, so it is waiting for you."
                await supervisor.stand(agentID, .needsPerson, note: note, stop: stop)
                guard generation == began else { return }
                Task { await notify(AgentAlert(title: "\(now.title) needs you", body: note)) }
            }
        case .waiting: break   // still at work on something of its own: its next stop is the one to look at
        case .finished, .needsPerson, .paused:
            if let step, let alert = AgentAlert(step, agent: now) { Task { await notify(alert) } }
        }
    }

    /// The agent's conversation as far back as its connector reads in one go.
    private func chat(of agentID: String) async -> [AgentMessage] {
        (try? await history(of: agentID, limit: 30).messages) ?? []
    }

    func decisions(_ limit: Int) async -> [AgentDecisionRecord] { await log.recent(limit) }

    nonisolated static func records(_ decision: AgentDecision, _ request: AgentRequest, agent: WatchedAgent,
                                    by source: AgentDecisionRecord.Source) -> [AgentDecisionRecord] {
        switch (decision, request.body) {
        case (.answers(let answers, let reason), .questions(let questions)):
            questions.map { AgentDecisionRecord(agentID: agent.id, agent: agent.title, folder: agent.cwd, kind: .question, asked: $0.text,
                                                choice: (answers[$0.id] ?? []).joined(separator: ", "), reason: reason, by: source) }
        case (.approval(let allow, let reason), .approval(let tool, let summary)):
            [AgentDecisionRecord(agentID: agent.id, agent: agent.title, folder: agent.cwd, kind: .approval,
                                 asked: AgentSupervisor.clipped(tool + ": " + summary, 600), choice: allow ? "allowed" : "declined", reason: reason, by: source)]
        default: []
        }
    }

    /// A request can arrive a moment before the agent's first listing.
    nonisolated private static func placeholder(_ agentID: String) -> WatchedAgent {
        let vendor = WatchedAgent.Vendor(rawValue: String(agentID.prefix { $0 != ":" })) ?? .claudeCode
        let native = String(agentID.drop { $0 != ":" }.dropFirst())
        return WatchedAgent(id: agentID, vendor: vendor, nativeID: native, title: vendor.product + " agent",
                            cwd: "", state: .working, updatedAt: Date())
    }

    // MARK: Reading

    func current() -> (agents: [WatchedAgent], cursor: Int) {
        (agents.values.sorted { ($0.vendor.rawValue, $0.title, $0.id) < ($1.vendor.rawValue, $1.title, $1.id) }, sequence)
    }

    func recentEvents(limit: Int = 30) -> [AgentEvent] { Array(events.suffix(limit)) }

    func history(of agentID: String, limit: Int) async throws -> (agent: WatchedAgent, messages: [AgentMessage]) {
        let (agent, connector) = try resolve(agentID)
        return (agent, try await connector.history(of: agent, limit: limit))
    }

    func send(_ text: String, to agentID: String) async throws -> (agent: WatchedAgent, method: String) {
        guard text.count <= 4_000 else { throw AgentWatchError.messageTooLong }
        let (agent, connector) = try resolve(agentID)
        let method = try await connector.send(text, to: agent)
        Task { await self.refresh() }
        return (agent, method)
    }

    private func resolve(_ agentID: String) throws -> (WatchedAgent, any AgentConnector) {
        guard let agent = agents[agentID], let connector = connectors.first(where: { $0.vendor == agent.vendor }) else {
            throw AgentWatchError.unknownAgent
        }
        return (agent, connector)
    }

    // MARK: Waiting

    /// Returns as soon as an event after the caller's cursor matches, or empty at the timeout.
    func wait(_ request: AgentWaitRequest) async throws -> AgentWaitResult {
        let after = min(request.after ?? sequence, sequence)
        let began = Date()
        let ready = matching(request, after: after)
        if !ready.isEmpty || request.timeout <= 0 { return AgentWaitResult(events: ready, cursor: sequence, waited: 0) }
        guard loop != nil else { throw AgentWatchError.turnedOff }   // nothing would ever wake this caller
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let expiry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(request.timeout)) } catch { return }
                    await self?.finish(id, events: [])
                }
                waiters[id] = Waiter(request: request, after: after, began: began, continuation: continuation, expiry: expiry)
                nap?.cancel()
            }
        } onCancel: { Task { await self.cancel(id) } }
    }

    private func matching(_ request: AgentWaitRequest, after: Int) -> [AgentEvent] {
        events.filter { $0.sequence > after && request.kinds.contains($0.kind)
            && (request.agents.isEmpty || request.agents.contains($0.agent.id)) }
    }

    private func finish(_ id: UUID, events: [AgentEvent]) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.expiry.cancel()
        waiter.continuation.resume(returning: AgentWaitResult(events: events, cursor: sequence,
            waited: Date().timeIntervalSince(waiter.began)))
    }

    private func cancel(_ id: UUID) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.expiry.cancel()
        waiter.continuation.resume(throwing: CancellationError())
    }

    // MARK: Polling

    /// Looks at every connector and returns once the table reflects it. A caller that arrives
    /// while a look is under way asks for one more and waits for that, so nobody returns on
    /// information older than its own request.
    func refresh() async {
        if let pass { refreshAgain = true; await pass.value; return }
        let task = Task { await self.look() }
        pass = task
        await task.value
    }

    private func look() async {
        defer { pass = nil }
        guard loop != nil else { return }   // watching is off: nothing is asked of the connectors
        repeat {
            refreshAgain = false
            let asked = generation
            let snapshots = await withTaskGroup(of: (WatchedAgent.Vendor, [WatchedAgent]?).self) { group in
                for connector in connectors { group.addTask { (connector.vendor, await connector.snapshot()) } }
                var result: [(WatchedAgent.Vendor, [WatchedAgent]?)] = []
                for await item in group { result.append(item) }
                return result
            }
            guard asked == generation else { return }   // watching stopped while the connectors answered
            for (vendor, list) in snapshots { if let list { apply(list, vendor: vendor) } }
        } while refreshAgain
        // A stop Sentient chose to wait out is looked at once more when the agent has still not moved.
        if let supervisor {
            for id in picked where agents[id]?.state == .idle && !reviewing.contains(id) {
                if await supervisor.overdue(id) { looked[id] = nil; Task { await self.carryOn(id) } }
            }
        }
        for (id, waiter) in waiters {
            let ready = matching(waiter.request, after: waiter.after)
            if !ready.isEmpty { finish(id, events: ready) }
        }
    }

    private func apply(_ list: [WatchedAgent], vendor: WatchedAgent.Vendor) {
        let seen = Set(list.map(\.id))
        for agent in list {
            guard let old = agents[agent.id] else {
                agents[agent.id] = agent; emit(.started, agent)
                // An agent first seen already waiting on the user, or failed, is news in itself.
                if agent.state != .working, agent.state != .idle { emit(Self.kind(entering: agent.state), agent) }
                // A handed-over agent that stopped while Sentient was not running is picked up now.
                else if agent.state == .idle, picked.contains(agent.id), supervisor != nil { Task { await self.carryOn(agent.id) } }
                continue
            }
            agents[agent.id] = agent
            if old.state != agent.state {
                emit(Self.kind(entering: agent.state), agent)
            } else if agent.state == .idle, agent.updatedAt > old.updatedAt {
                // A turn that began and ended between two looks never showed as working.
                emit(.done, agent)
            }
        }
        for (id, agent) in agents where agent.vendor == vendor && !seen.contains(id) {
            agents[id] = nil; emit(.ended, agent)
        }
        // A picked agent that has stayed out of its vendor's listing is gone; one odd listing is not.
        let hadPicks = !picked.isEmpty
        for id in picked where id.hasPrefix(vendor.rawValue + ":") {
            if seen.contains(id) { missing[id] = nil }
            else if let since = missing[id] { if Date().timeIntervalSince(since) >= forgetAfter { setPicked(id, false) } }
            else if forgetAfter <= 0 { setPicked(id, false) }
            else { missing[id] = Date() }
        }
        if hadPicks, picked.isEmpty { emptied = true }
    }

    /// Notifies the user, quoting what the agent last said when that can be read. For an agent
    /// Sentient can decide for, "needs you" is held back until it is clear Sentient did not settle it.
    private func tell(_ event: AgentEvent) {
        let connector = connectors.first { $0.vendor == event.agent.vendor }
        let notify = notify, began = generation, id = event.agent.id
        Task {
            if event.kind == .needsApproval || event.kind == .needsAnswer, event.agent.canDecide, self.supervisor != nil {
                var waited: TimeInterval = 0
                while waited < Self.settleWindow {
                    try? await Task.sleep(for: .seconds(2)); waited += 2
                    guard self.generation == began, self.picked.contains(id) else { return }
                    if self.events.contains(where: { $0.sequence > event.sequence && $0.agent.id == id && $0.kind == .handled }) { return }
                    if self.agents[id]?.state != event.agent.state { return }
                }
            }
            guard self.generation == began else { return }
            let last = try? await connector?.history(of: event.agent, limit: 1).last { $0.role == .agent }?.text
            guard let alert = AgentAlert(event, lastMessage: event.kind == .needsApproval ? nil : last), self.generation == began else { return }
            await notify(alert)
        }
    }

    nonisolated static func kind(entering state: WatchedAgent.State) -> AgentEvent.Kind {
        switch state {
        case .working: .resumed
        case .needsApproval: .needsApproval
        case .needsAnswer: .needsAnswer
        case .failed: .failed
        case .idle: .done
        }
    }

    private func emit(_ kind: AgentEvent.Kind, _ agent: WatchedAgent) {
        sequence += 1
        events.append(AgentEvent(sequence: sequence, kind: kind, agent: agent, at: Date()))
        if events.count > 256 { events.removeFirst(events.count - 256) }
        let line = "agent watch: \(kind.rawValue) vendor=\(agent.vendor.rawValue) state=\(agent.state.rawValue)"
        Task { @MainActor in Log(line) }
        if kind == .done || kind == .ended { settled[agent.id] = nil }   // remembered approvals last one turn
        guard picked.contains(agent.id), AgentAlert.kinds.contains(kind), let event = events.last else { return }
        // A stop goes to the agent's supervisor first, which may keep it going instead of telling the user.
        if kind == .done, supervisor != nil { Task { await self.carryOn(agent.id, after: event) } } else { tell(event) }
    }
}

extension AgentTools.Actions {
    /// One Sidekick task's view of the live table, with that task's own send budget. Watching
    /// follows the user's setting at the moment of each call: a task can never switch it back
    /// on, and once it is off, listing and waiting say so instead of hanging.
    nonisolated static func live(_ registry: AgentRegistry = .shared,
                                 enabled: @escaping @Sendable () -> Bool = { AgentRegistry.isEnabled }) -> Self {
        let budget = AgentSendBudget()
        let watching: @Sendable () async throws -> Void = {
            guard enabled() else { throw AgentWatchError.turnedOff }
            await registry.start()
        }
        return .init(
            list: { try await watching(); await registry.refresh(); return await registry.current() },
            read: { try await registry.history(of: $0, limit: $1) },
            send: { agent, text in try budget.spend(); return try await registry.send(text, to: agent) },
            wait: { try await watching(); return try await registry.wait($0) },
            manage: { agent, on in try await watching(); return try await registry.manage(agent, on) },
            managed: {
                var held: [String: AgentTools.Standing?] = [:]
                for id in await registry.pickedIDs() {
                    held[id] = .some(await registry.supervision(of: id).map {
                        .init(goal: $0.goal, standing: $0.standing.rawValue, reason: $0.note, shown: $0.shown.count,
                              needed: $0.finished.count, instructionsSent: $0.continued)
                    })
                }
                return held
            })
    }
}
