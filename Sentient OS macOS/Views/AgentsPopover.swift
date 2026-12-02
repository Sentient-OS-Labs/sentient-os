//
//  AgentsPopover.swift
//  Sentient OS macOS
//
//  Home's Agents dropdown, opened from the top bar beside Analysis: the agents running on this
//  Mac (Codex, Claude Code), each with a switch that hands it to Sentient. Sentient then keeps
//  that agent working until what the user asked for is done: it answers its questions, approves
//  or declines its actions, and tells it what to do next. A managed agent's row says what
//  Sentient thinks the user wants and where that stands, and opens to show what has to be true
//  for it to be done and what Sentient told the agent. Every switch starts off, and a switch
//  takes effect at once. Only the switch hands an agent over or takes it back: a managed row
//  with something to show is itself the button that opens and closes it, and any other row
//  does nothing when clicked, so looking at an agent can never take it back by accident.
//    AgentsPopover         owns the live list: opens and closes AgentRegistry's watch and reads it.
//    AgentsPopoverContent  the layout alone, so previews and the Home lab can show sample agents.
//  It speaks in AnalysisPopover's voice (HomePopovers.swift). Watching runs while this is open or
//  an agent is handed over (AgentRegistry.present / dismiss). Claude Code agents can only be
//  answered for once the user connects Claude Code, which adds Sentient's hooks to its settings.
//

import SwiftUI
import Combine
import UserNotifications

struct AgentsPopover: View {
    @State private var agents: [WatchedAgent] = []
    @State private var managed: Set<String> = []
    @State private var lastDecisions: [String: AgentDecisionRecord] = [:]
    @State private var understood: [String: AgentSupervision] = [:]
    @State private var told: [String: [AgentDecisionRecord]] = [:]
    @State private var loaded = false
    @State private var hooksInstalled = true
    @State private var hooksFailed = false
    @State private var notificationsAllowed = true
    /// Opening finishes before closing is applied, however quickly the dropdown comes and goes.
    @State private var opening: Task<Void, Never>?
    /// Switches still on their way to the registry; a refresh in between must not undo them.
    @State private var pending = 0
    /// The rows in the order they were first shown. A row keeps its place while the dropdown is
    /// open, and a new agent joins at the end, so a refresh never moves a switch under the pointer.
    @State private var order: [String] = []

    private let poll = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        AgentsPopoverContent(agents: agents, managed: managed, lastDecisions: lastDecisions, understood: understood, told: told, loaded: loaded,
                             hooksInstalled: hooksInstalled, hooksFailed: hooksFailed,
                             notificationsAllowed: notificationsAllowed,
                             onManage: manage, onConnectClaudeCode: connectClaudeCode)
            .onAppear {
                opening = Task {
                    await AgentRegistry.shared.present()
                    await refresh(animated: false)   // what is already known shows at once
                    await AgentRegistry.shared.refresh()
                    loaded = true
                    await refresh(animated: false)   // the first list arrives whole, with no cross-fade
                }
            }
            .onDisappear {
                let opened = opening
                Task { await opened?.value; await AgentRegistry.shared.dismiss() }
            }
            .onReceive(poll) { _ in
                guard loaded else { return }
                Task { await refresh() }
            }
    }

    private func refresh(animated: Bool = true) async {
        let listed = await AgentRegistry.shared.current().agents
        let registered = await AgentRegistry.shared.pickedIDs()
        let recent = await AgentRegistry.shared.decisions(60)
        var held: [String: AgentSupervision] = [:]
        for id in registered { held[id] = await AgentRegistry.shared.supervision(of: id) }
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        let placed = Self.placed(listed, after: order)
        withAnimation(animated ? .easeOut(duration: 0.18) : nil) {
            agents = placed
            order = placed.map(\.id)
            if pending == 0 { managed = registered }
            // Oldest first, so the newest decision Sentient made for each agent is the one kept.
            lastDecisions = recent.filter { $0.by == .sentient }
                .reduce(into: [:]) { $0[$1.agentID] = $1 }
            understood = held
            told = Dictionary(grouping: recent.filter { $0.kind == .instruction }, by: \.agentID).mapValues { Array($0.suffix(3)) }
        }
        hooksInstalled = ClaudeHookInstaller.isInstalled()
        notificationsAllowed = status == .authorized || status == .provisional
    }

    /// The listed agents with those already shown in the place they had, and the rest after them.
    static func placed(_ listed: [WatchedAgent], after order: [String]) -> [WatchedAgent] {
        let kept = order.compactMap { id in listed.first { $0.id == id } }
        return kept + listed.filter { agent in !order.contains(agent.id) }
    }

    private func manage(_ agent: WatchedAgent, _ on: Bool) {
        if on { managed.insert(agent.id) } else { managed.remove(agent.id) }
        pending += 1
        Task {
            await AgentRegistry.shared.setPicked(agent.id, on)
            pending -= 1
            if on { await Notify.ask() }   // the first hand-over is the moment to ask macOS for permission
            await refresh()
        }
    }

    private func connectClaudeCode() {
        do { try ClaudeHookInstaller.install(); hooksFailed = false }
        catch { hooksFailed = true; Log("agent watch: hook install failed \(ErrorLabel(error))") }
        hooksInstalled = ClaudeHookInstaller.isInstalled()
    }
}

struct AgentsPopoverContent: View {
    let agents: [WatchedAgent]
    let managed: Set<String>
    /// The newest decision Sentient made for each agent, by agent.
    var lastDecisions: [String: AgentDecisionRecord] = [:]
    /// What Sentient believes the user wants from each managed agent, and where that stands.
    var understood: [String: AgentSupervision] = [:]
    /// The latest instructions Sentient sent each agent, oldest first.
    var told: [String: [AgentDecisionRecord]] = [:]
    var loaded = true
    var hooksInstalled = true
    var hooksFailed = false
    var notificationsAllowed = true
    var onManage: (WatchedAgent, Bool) -> Void = { _, _ in }
    var onConnectClaudeCode: () -> Void = {}

    @State private var listHeight: CGFloat = 0
    @State private var hovered: String?
    /// The managed agents whose row is open.
    @State private var opened: Set<String> = []
    private static let tallestList: CGFloat = 400
    /// Where a row's text starts: past the status dot and its gap.
    private static let textInset: CGFloat = 17.5
    /// How far around a switch a click still counts as the switch.
    private static let switchMargin: CGFloat = 8
    /// The space a row keeps inside its edges.
    private static let gutter: CGFloat = 10
    private static let rowInset: CGFloat = 9

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MonoCaps("Agents", size: 10, tracking: 2.4, color: Theme.Ink.label)

            Text(headline)
                .display(21).foregroundStyle(.white)
                .padding(.top, 13)
            MonoCaps(whisper, size: 9, tracking: 1.6, color: Theme.Ink.deepMuted)
                .padding(.top, 7)

            if needsClaudeCode {
                PopoverPrimaryButton(title: "Connect Claude Code", action: onConnectClaudeCode)
                    .accessibilityIdentifier("agents.claudeCode.connect")
                    .padding(.top, 16)
                quiet(hooksFailed ? "Sentient could not change Claude Code’s settings."
                                  : "One time. Adds Sentient’s hooks to Claude Code’s settings; everything else there stays as it is.",
                      color: hooksFailed ? Theme.Ink.amber : Theme.Ink.body)
                    .padding(.top, 11)
            }

            if !agents.isEmpty {
                ScrollView {
                    VStack(spacing: 0) { ForEach(agents) { row($0) } }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(max(listHeight, 1), Self.tallestList))
                .padding(.horizontal, -Self.gutter)   // rows carry their own gutter, so the hover fill bleeds
                .padding(.top, 12)
            }

            Rectangle().fill(.white.opacity(0.06)).frame(height: 1).padding(.vertical, 16)

            quiet("Sentient keeps a managed agent working until what you asked for is done, answering its questions and deciding its actions for you.")
            if !managed.isEmpty, !notificationsAllowed {
                quiet("Notifications are off for Sentient OS, so you won’t hear what it decided. Turn them on in System Settings.",
                      color: Theme.Ink.amber)
                    .padding(.top, 10)
            }
        }
        .padding(20)
        .frame(width: 360)
        .background(Theme.Ink.cardBG)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Agents")
    }

    // MARK: - The two lines at the top

    private var managedCount: Int { agents.count { managed.contains($0.id) } }

    private var headline: String {
        if agents.isEmpty { return loaded ? "No agents running." : "Looking for agents." }
        let total = agents.count == 1 ? "1 agent" : "\(agents.count) agents"
        switch managedCount {
        case 0: return total + " running."
        case agents.count: return agents.count == 1 ? "Managing your agent." : "Managing all \(agents.count) agents."
        default: return "Managing \(managedCount) of \(total)."
        }
    }

    private var whisper: String {
        if agents.isEmpty { return loaded ? "Start Codex or Claude Code to see it here" : "Checking this Mac" }
        // "Needs you" counts only what is still the user's to answer.
        let waiting = agents.count { needsUser($0) }
        let working = agents.count { $0.state == .working }
        var parts: [String] = []
        if waiting > 0 { parts.append(waiting == 1 ? "1 needs you" : "\(waiting) need you") }
        if working > 0 { parts.append("\(working) working") }
        return parts.isEmpty ? "All waiting for their next task" : parts.joined(separator: " · ")
    }

    private func needsUser(_ agent: WatchedAgent) -> Bool {
        guard agent.state == .needsAnswer || agent.state == .needsApproval || agent.state == .failed else { return false }
        return agent.state == .failed || !(managed.contains(agent.id) && agent.canDecide)
    }

    // MARK: - One agent

    /// One row: a button that opens it, with the switch laid over its top right corner. The two
    /// never share a click. The switch, and a margin around it, always means the switch; the
    /// rest of a managed row with something to show opens or closes it; nothing else responds.
    private func row(_ agent: WatchedAgent) -> some View {
        let on = managed.contains(agent.id)
        let opens = on && hasDetails(agent)
        return Group {
            if opens {
                // To VoiceOver and the keyboard this is one button that reads the whole row.
                Button { toggleOpen(agent) } label: { rowContent(agent, on: on) }
                    .buttonStyle(.plain)
                    .accessibilityHint(isOpen(agent) ? "Hides what Sentient is doing for it" : "Shows what Sentient is doing for it")
                    .accessibilityIdentifier("agents.row." + agent.id)
            } else {
                rowContent(agent, on: on)
            }
        }
        .overlay(alignment: .topTrailing) {
            manageSwitch(isOn: Binding(get: { on }, set: { onManage(agent, $0) }))
                .accessibilityLabel("Let Sentient manage " + agent.title)
                .accessibilityIdentifier("agents.manage." + agent.id)
                // A small switch is easy to miss by a few points. A miss that close still
                // means the switch, and must never fall through to the row.
                .background {
                    Button { onManage(agent, !on) } label: { Color.clear.contentShape(Rectangle()) }
                        .buttonStyle(.plain).padding(-Self.switchMargin).accessibilityHidden(true)
                }
                .padding(.trailing, Self.gutter).padding(.top, Self.rowInset + 1)
        }
        // The fill follows the pointer only over a row that a click would open.
        .background(.white.opacity(opens && hovered == agent.id ? 0.035 : 0), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .onHover { hovered = $0 ? agent.id : (hovered == agent.id ? nil : hovered) }
        .animation(.easeOut(duration: 0.12), value: hovered)
    }

    private func manageSwitch(isOn: Binding<Bool>) -> some View {
        Toggle("", isOn: isOn).labelsHidden().toggleStyle(.switch).controlSize(.mini).tint(Theme.Ink.green)
    }

    private func rowContent(_ agent: WatchedAgent, on: Bool) -> some View {
        let folder = agent.cwd.isEmpty ? "" : " · " + URL(fileURLWithPath: agent.cwd).lastPathComponent
        var line = AttributedString(agent.state.plain.prefix(1).uppercased() + agent.state.plain.dropFirst())
        line.foregroundColor = Self.ink(agent.state)
        var place = AttributedString(" · " + agent.vendor.product + folder)
        place.foregroundColor = Theme.Ink.body
        line.append(place)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 11) {
                Group {
                    if agent.state == .idle { Circle().fill(.white.opacity(0.32)).frame(width: 6.5, height: 6.5) }
                    else { HealthDot(color: Self.led(agent.state)) }
                }
                .padding(.top, 5.5)
                VStack(alignment: .leading, spacing: 3.5) {
                    Text(agent.title)
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.Ink.statusInk).lineLimit(1)
                        .accessibilityIdentifier("agents.title." + agent.id)
                    Text(line).font(.system(size: 11.5)).lineLimit(1)
                    if on, let goal = understood[agent.id]?.goal, !goal.isEmpty {
                        Text(goal)
                            .font(.system(size: 11.5)).foregroundStyle(Theme.Ink.bright)
                            .lineSpacing(2.5).lineLimit(isOpen(agent) ? 5 : 2)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2.5)
                            .transition(.opacity)
                            .accessibilityIdentifier("agents.goal." + agent.id)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // Keeps the text clear of the switch, which lies over this exact place.
                manageSwitch(isOn: .constant(on)).hidden().accessibilityHidden(true)
            }
            // Under the dot's column, so these lines start where the title does and run to the row's edge.
            if on {
                let note = note(for: agent)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(note.text)
                        .font(.system(size: 11.5)).foregroundStyle(note.color)
                        .lineSpacing(2.5).lineLimit(isOpen(agent) ? 6 : 2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if hasDetails(agent) { chevron(agent) }
                }
                .padding(.leading, Self.textInset).padding(.top, 5)
                .transition(.opacity)
            }
            if on, isOpen(agent) { details(agent).padding(.leading, Self.textInset).padding(.top, 8).transition(.opacity) }
        }
        .padding(.horizontal, Self.gutter).padding(.vertical, Self.rowInset)
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    /// The line under a managed agent: what stands in Sentient's way, where keeping it going
    /// stands, or what Sentient last did for it.
    private func note(for agent: WatchedAgent) -> (text: String, color: Color) {
        let held = understood[agent.id]
        switch held?.standing {
        case .finished: return ("Done. " + (held?.note ?? ""), Theme.Ink.green)
        // The reason is written to the user and already says what is needed of them.
        case .needsPerson: return (held?.note.isEmpty == false ? held?.note ?? "" : "Needs you.", Theme.Ink.amber)
        case .paused: return ("Paused. " + (held?.note ?? ""), Theme.Ink.amber)
        case .watching, nil: break
        }
        var parts: [String] = []
        if held?.tested == true { parts.append("Testing it for real") }
        if let held, !held.finished.isEmpty, held.reviewed != nil { parts.append("\(held.shown.count) of \(held.finished.count) shown") }
        if let last = lastDecisions[agent.id] {
            let what: String
            switch last.kind {
            case .question: what = "Answered “" + AgentAlert.excerpt(last.choice, held == nil ? 40 : 22) + "”"
            case .approval: what = last.choice == "allowed" ? "Allowed an action" : "Declined an action"
            case .instruction: what = "Told it what’s next"
            }
            parts.append(what + " · " + Self.ago.localizedString(for: min(last.at, Date()), relativeTo: Date()))
        }
        if !parts.isEmpty { return (parts.joined(separator: " · "), Theme.Ink.label) }
        guard agent.canDecide else {
            switch agent.vendor {
            case .codexApp: return ("Sentient keeps this one going. It cannot answer prompts shown inside the Codex app.", Theme.Ink.label)
            case .claudeCode where !hooksInstalled: return ("Connect Claude Code above so Sentient can answer for it.", Theme.Ink.amber)
            // Running sessions pick the hooks up by themselves; one that has done nothing since has not been heard from.
            case .claudeCode, .codex: return ("Not heard from yet. Sentient can answer for it once it next does something.", Theme.Ink.amber)
            }
        }
        // Nothing has needed Sentient yet. The line still shows, so a managed row always says
        // where it stands and always has the place where it opens.
        return ("Watching it for you.", Theme.Ink.label)
    }

    // MARK: - A managed agent, opened

    private func isOpen(_ agent: WatchedAgent) -> Bool { opened.contains(agent.id) }

    private func hasDetails(_ agent: WatchedAgent) -> Bool {
        !(understood[agent.id]?.finished.isEmpty ?? true) || !(told[agent.id]?.isEmpty ?? true)
    }

    private func toggleOpen(_ agent: WatchedAgent) {
        withAnimation(.easeOut(duration: 0.16)) {
            if opened.contains(agent.id) { opened.remove(agent.id) } else { opened.insert(agent.id) }
        }
    }

    /// Shows which way a click on the row goes. The row is the button; this is only its mark.
    private func chevron(_ agent: WatchedAgent) -> some View {
        Image(systemName: isOpen(agent) ? "chevron.up" : "chevron.down")
            .font(.system(size: 9, weight: .medium)).foregroundStyle(Theme.Ink.label)
            .frame(width: 24, height: 16, alignment: .trailing)
            .accessibilityHidden(true)
    }

    /// What has to be true for the work to be done, each marked once the record shows it, and
    /// the latest things Sentient told the agent.
    private func details(_ agent: WatchedAgent) -> some View {
        let held = understood[agent.id]
        let shown = Set(held?.shown ?? [])
        return VStack(alignment: .leading, spacing: 5) {
            if let items = held?.finished, !items.isEmpty {
                MonoCaps("Done when", size: 8.5, tracking: 1.6, color: Theme.Ink.deepMuted)
                ForEach(items, id: \.self) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Image(systemName: shown.contains(item) ? "checkmark" : "circle")
                            .font(.system(size: shown.contains(item) ? 8 : 6.5, weight: .semibold))
                            .foregroundStyle(shown.contains(item) ? Theme.Ink.green : Theme.Ink.deepMuted)
                            .frame(width: 9)
                        Text(item).font(.system(size: 11.5))
                            .foregroundStyle(shown.contains(item) ? Theme.Ink.body : Theme.Ink.label)
                            .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel((shown.contains(item) ? "Shown: " : "Not shown yet: ") + item)
                }
            }
            if let sent = told[agent.id], !sent.isEmpty {
                MonoCaps("Sentient told it", size: 8.5, tracking: 1.6, color: Theme.Ink.deepMuted)
                    .padding(.top, held?.finished.isEmpty == false ? 5 : 0)
                ForEach(sent) { record in
                    Text("“" + record.choice + "”")
                        .font(.system(size: 11.5)).foregroundStyle(Theme.Ink.body)
                        .lineSpacing(2).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("agents.opened." + agent.id)
    }

    private static let ago: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    private static func led(_ state: WatchedAgent.State) -> Color {
        switch state {
        case .working: Theme.Ink.green
        case .needsApproval, .needsAnswer: HealthDot.warnAmber
        case .failed: Theme.Ink.red
        case .idle: .white.opacity(0.32)
        }
    }

    private static func ink(_ state: WatchedAgent.State) -> Color {
        switch state {
        case .working, .idle: Theme.Ink.body
        case .needsApproval, .needsAnswer: Theme.Ink.amber
        case .failed: Theme.Ink.red
        }
    }

    // MARK: - Below the list

    private var needsClaudeCode: Bool { !hooksInstalled && agents.contains { $0.vendor == .claudeCode } }

    private func quiet(_ text: String, color: Color = Theme.Ink.body) -> some View {
        Text(text)
            .font(.system(size: 11.5)).foregroundStyle(color)
            .lineSpacing(2.5)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#if DEBUG
extension AgentsPopoverContent {
    /// Sample agents for previews and the Home lab's picture.
    static let samples: [WatchedAgent] = [
        WatchedAgent(id: "claude_code:a", vendor: .claudeCode, nativeID: "a", title: "Fix the onboarding email retry",
                     cwd: "/Users/you/Projects/storefront", state: .working, updatedAt: .distantPast, canDecide: true),
        WatchedAgent(id: "claude_code:b", vendor: .claudeCode, nativeID: "b", title: "Write tests for the importer",
                     cwd: "/Users/you/Projects/importer", state: .needsAnswer, updatedAt: .distantPast),
        WatchedAgent(id: "codex:c", vendor: .codex, nativeID: "c", title: "Tidy the billing export",
                     cwd: "/Users/you/Projects/billing", state: .idle, updatedAt: .distantPast, canDecide: true),
    ]
    static let sampleDecisions: [String: AgentDecisionRecord] = [
        "claude_code:a": sampleTold[0],
    ]
    static let sampleTold: [AgentDecisionRecord] = [
        AgentDecisionRecord(at: Date().addingTimeInterval(-140), agentID: "claude_code:a",
            agent: "Fix the onboarding email retry", folder: "/Users/you/Projects/storefront", kind: .instruction,
            asked: "The retry is capped now.", choice: "Run the tests and show what they print.", reason: "", by: .sentient),
    ]
    /// What Sentient holds for the sample agents: one being kept going, one waiting for the user.
    static let sampleUnderstood: [String: AgentSupervision] = {
        var going = AgentSupervision(agentID: "claude_code:a", backend: "sample")
        going.goal = "You want the welcome email retried at most three times, with a test for it."
        going.finished = ["Retries stop after three attempts", "A test covers the limit", "The tests pass"]
        going.shown = ["Retries stop after three attempts", "A test covers the limit"]
        going.continued = 1; going.reviewed = Date()
        var waiting = AgentSupervision(agentID: "claude_code:b", backend: "sample")
        waiting.goal = "You want tests for the importer."
        waiting.standing = .needsPerson
        waiting.note = "You need to sign in to GitHub before it can open the pull request."
        return ["claude_code:a": going, "claude_code:b": waiting]
    }()
}

#Preview("Agents") {
    AgentsPopoverContent(agents: AgentsPopoverContent.samples, managed: ["claude_code:a", "claude_code:b"],
                         lastDecisions: AgentsPopoverContent.sampleDecisions, understood: AgentsPopoverContent.sampleUnderstood,
                         told: ["claude_code:a": AgentsPopoverContent.sampleTold], hooksInstalled: false)
}

#Preview("No agents") {
    AgentsPopoverContent(agents: [], managed: [])
}
#endif
