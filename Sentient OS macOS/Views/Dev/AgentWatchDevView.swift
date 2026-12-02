//
//  AgentWatchDevView.swift
//  Sentient OS macOS  ·  Views/Dev/
//
//  The dev bench for Agent Watch, in its own window (opened from DEV TOOLS → "Agent Watch…").
//  One switch and one list: turn watching on and tick an agent to hand it over. Sentient then
//  keeps it working until what you asked it for is done: it answers its questions, decides its
//  permission requests and tells it what to do next. Under a ticked agent: what Sentient thinks
//  you want and where that stands. Nothing is ticked for you. Below the list: what Sentient
//  decided and what it told each agent.
//  The "Advanced" section holds the test controls: message or read one agent, hand Sidekick a
//  watch request, the Claude Code hooks, and the event log. Everything drives AgentRegistry.
//

import SwiftUI
import Combine
import UserNotifications

struct AgentWatchDevView: View {
    static let windowID = "agent-watch-dev"
    static let defaultRequest = "Watch my agents. When one of them finishes or needs me, tell me which one and what it said."

    @Environment(AppState.self) private var appState
    @AppStorage(AgentRegistry.enabledKey) private var enabled = false

    @State private var agents: [WatchedAgent] = []
    @State private var picked: Set<String> = []
    @State private var notificationsAllowed = true
    @State private var showAdvanced = false
    @State private var decisions: [AgentDecisionRecord] = []
    /// What Sentient believes the person wants from each handed-over agent.
    @State private var understood: [String: AgentSupervision] = [:]
    /// Turning watching on and off is applied strictly in the order the switch was flipped.
    @State private var switching: Task<Void, Never>?
    /// Ticks still on their way to the registry; a refresh in between must not undo them.
    @State private var ticking = 0
    @AppStorage(AgentRegistry.guidanceKey) private var guidance = ""

    // Advanced
    @State private var target = ""
    @State private var draft = ""
    @State private var transcript: [AgentMessage] = []
    @State private var notice = ""
    @State private var request = Self.defaultRequest
    @State private var requestNotice = ""
    @State private var hooksInstalled = false
    @State private var hookNotice = ""
    @State private var events: [AgentEvent] = []

    private let poll = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Agent Watch").font(.system(.largeTitle, design: .serif).weight(.semibold))
                watchCard
                if enabled { decisionsCard }
                DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                    VStack(alignment: .leading, spacing: 16) {
                        messageCard
                        sidekickCard
                        hooksCard
                        eventsCard
                    }
                    .padding(.top, 12)
                }
                .font(.callout).foregroundStyle(.secondary)
            }
            .padding(28)
            .frame(maxWidth: 720, alignment: .leading)
        }
        .frame(minWidth: 620, minHeight: 520)
        .background(Theme.bg)
        .preferredColorScheme(.dark)
        .task {
            await AgentRegistry.shared.addObserver()
            await refresh()
        }
        .onDisappear { Task { await AgentRegistry.shared.removeObserver() } }
        .onReceive(poll) { _ in Task { await refresh() } }
    }

    // MARK: - The switch and the list

    private var watchCard: some View {
        card {
            Toggle(isOn: $enabled) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Watch my agents").font(.headline)
                    Text("Tick an agent to hand it over. Sentient answers its questions and approves or declines its actions for you, including ones that can't be undone, and tells you after each one.")
                        .font(.caption).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch)
            .onChange(of: enabled) { _, on in
                let earlier = switching
                switching = Task {
                    await earlier?.value
                    if on { await AgentRegistry.shared.start() } else { await AgentRegistry.shared.stop() }
                    await refresh()
                }
            }

            if enabled {
                Divider().overlay(Theme.stroke)
                if agents.isEmpty {
                    Text("No agents are running right now. Start Codex or Claude Code and it shows up here.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(agents) { agent in
                    Toggle(isOn: Binding(get: { picked.contains(agent.id) }, set: { pick(agent, $0) })) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(agent.title).font(.subheadline.weight(.medium)).lineLimit(1)
                                Text(agent.vendor.product + " · " + URL(fileURLWithPath: agent.cwd).lastPathComponent)
                                    .font(.caption).foregroundStyle(Theme.faint).lineLimit(1)
                                if let held = understood[agent.id], !held.goal.isEmpty {
                                    Text("Sentient thinks you want: " + held.goal)
                                        .font(.caption2).foregroundStyle(Theme.Ink.green).fixedSize(horizontal: false, vertical: true)
                                }
                                if let held = understood[agent.id], !held.finished.isEmpty {
                                    Text("Shown so far: \(held.shown.count) of \(held.finished.count)")
                                        .font(.caption2).foregroundStyle(Theme.faint)
                                }
                                if let held = understood[agent.id], let standing = Self.standing(held) {
                                    Text(standing).font(.caption2).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
                                }
                                if !agent.canDecide {
                                    Text(agent.vendor == .codexApp ? "Sentient keeps this one going. It cannot answer prompts shown inside the Codex app."
                                         : hooksInstalled ? "Not heard from yet. Sentient can answer for it once it next does something."
                                         : "Sentient can only tell you about this one until the Claude Code hooks are added.")
                                        .font(.caption2).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer()
                            Text(agent.state.plain).font(.caption).foregroundStyle(Self.color(agent.state))
                        }
                    }
                    .toggleStyle(.checkbox)
                }
                if !hooksInstalled {
                    HStack(spacing: 10) {
                        Text("To let Sentient decide for Claude Code agents, add its hooks to Claude Code's settings. Your other settings stay as they are.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Button("Add hooks") {
                            do { try ClaudeHookInstaller.install(); hookNotice = "Installed." }
                            catch { hookNotice = error.localizedDescription }
                            hooksInstalled = ClaudeHookInstaller.isInstalled()
                        }
                    }
                }
                TextField("How should Sentient decide for you? (optional)", text: $guidance, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(1...4)
                if !picked.isEmpty, !notificationsAllowed {
                    Text("Notifications are off for Sentient OS, so you will not be told. Allow them in System Settings → Notifications.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        }
    }

    // MARK: - What Sentient decided

    private var decisionsCard: some View {
        card("DECIDED FOR YOU") {
            if decisions.isEmpty { Text("Nothing yet.").font(.subheadline).foregroundStyle(.secondary) }
            ForEach(decisions.reversed()) { record in
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.asked).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        Text(record.choice).font(.subheadline.weight(.medium)).lineLimit(2)
                        Text([record.agent, record.by == .user ? "you answered" : record.reason].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption2).foregroundStyle(Theme.faint).lineLimit(3)
                    }
                    Spacer()
                    if record.by == .sentient, agents.contains(where: { $0.id == record.agentID }) {
                        Button("Change") {
                            target = record.agentID
                            draft = "About \"\(record.asked.prefix(120))\": I have changed my mind. "
                            showAdvanced = true
                        }
                        .controlSize(.small)
                    }
                }
                .padding(.vertical, 3)
            }
        }
    }

    // MARK: - Advanced

    private var messageCard: some View {
        card("MESSAGE OR READ ONE AGENT") {
            Picker("Agent", selection: $target) {
                Text("Choose an agent").tag("")
                ForEach(agents) { Text($0.title).tag($0.id) }
            }
            HStack(spacing: 8) {
                TextField("Message", text: $draft).textFieldStyle(.roundedBorder)
                Button("Send") { send() }
                    .disabled(target.isEmpty || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Read") { read() }.disabled(target.isEmpty)
            }
            if !notice.isEmpty { Text(notice).font(.caption).foregroundStyle(.secondary) }
            ForEach(Array(transcript.enumerated()), id: \.offset) { _, message in
                Text((message.role == .agent ? "agent: " : "user: ") + message.text)
                    .font(.caption.monospaced()).foregroundStyle(.white.opacity(0.75))
                    .lineLimit(6).textSelection(.enabled)
            }
        }
    }

    private var sidekickCard: some View {
        card("ASK SIDEKICK") {
            Text("Starts an ordinary Sidekick task. With watching on, it can list agents, wait for one to change, read it and message it.")
                .font(.caption).foregroundStyle(Theme.faint)
            TextField("Request", text: $request, axis: .vertical).textFieldStyle(.roundedBorder).lineLimit(2...4)
            HStack(spacing: 10) {
                Button("Ask Sidekick") {
                    let started = appState.commandCoordinator.submit(request, mode: .computer, source: .promptBar)
                    requestNotice = started ? "Started. Follow it in the notch or on Home." : "Sidekick could not start it (a task may already be running)."
                }
                .disabled(!enabled || request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Text(requestNotice).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var hooksCard: some View {
        card("CLAUDE CODE HOOKS") {
            Text("Optional. Adds Sentient's entries to ~/.claude/settings.json so Claude Code reports changes the moment they happen. Your other settings and hooks are left as they are. Only new Claude Code sessions pick them up.")
                .font(.caption).foregroundStyle(Theme.faint)
            HStack(spacing: 10) {
                Button(hooksInstalled ? "Reinstall" : "Install") {
                    do { try ClaudeHookInstaller.install(); hookNotice = "Installed." }
                    catch { hookNotice = error.localizedDescription }
                    hooksInstalled = ClaudeHookInstaller.isInstalled()
                }
                Button("Remove") {
                    do { try ClaudeHookInstaller.remove(); hookNotice = "Removed." }
                    catch { hookNotice = error.localizedDescription }
                    hooksInstalled = ClaudeHookInstaller.isInstalled()
                }
                .disabled(!hooksInstalled)
                Text(hooksInstalled ? "installed" : "not installed")
                    .font(.caption.monospaced()).foregroundStyle(hooksInstalled ? Theme.Ink.green : .secondary)
                Text(hookNotice).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var eventsCard: some View {
        card("RECENT EVENTS") {
            if events.isEmpty { Text("None yet.").font(.caption).foregroundStyle(.secondary) }
            ForEach(events.reversed(), id: \.sequence) { event in
                HStack {
                    Text(event.kind.rawValue).font(.caption.monospaced())
                    Text(event.agent.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Text(event.at, style: .time).font(.caption2.monospaced()).foregroundStyle(Theme.faint)
                }
            }
        }
    }

    /// Where keeping an agent going stands, in a line. Nil before Sentient has sent or concluded anything.
    private static func standing(_ held: AgentSupervision) -> String? {
        switch held.standing {
        case .watching: held.continued == 0 ? nil : "Kept it going \(held.continued) time\(held.continued == 1 ? "" : "s") since you last wrote to it."
        case .finished: "Done. " + held.note
        case .needsPerson: "Needs you. " + held.note
        case .paused: "Paused. " + held.note
        }
    }

    // MARK: - Actions

    private func refresh() async {
        guard enabled else { agents = []; picked = []; decisions = []; understood = [:]; return }
        agents = await AgentRegistry.shared.current().agents
        let registered = await AgentRegistry.shared.pickedIDs()
        if ticking == 0 { picked = registered }
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        notificationsAllowed = status == .authorized || status == .provisional
        if !agents.contains(where: { $0.id == target }) { target = "" }
        hooksInstalled = ClaudeHookInstaller.isInstalled()
        decisions = await AgentRegistry.shared.decisions(8)
        var held: [String: AgentSupervision] = [:]
        for id in registered { held[id] = await AgentRegistry.shared.supervision(of: id) }
        understood = held
        guard showAdvanced else { return }
        events = await AgentRegistry.shared.recentEvents(limit: 12)
    }

    private func pick(_ agent: WatchedAgent, _ on: Bool) {
        if on { picked.insert(agent.id) } else { picked.remove(agent.id) }
        ticking += 1
        Task {
            await AgentRegistry.shared.setPicked(agent.id, on)
            ticking -= 1
            if on { await Notify.ask() }   // the first tick is the moment to ask macOS for permission
            await refresh()
        }
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines), agent = target
        notice = "Sending…"
        Task {
            do {
                notice = "Sent: " + (try await AgentRegistry.shared.send(text, to: agent)).method + "."
                draft = ""
            } catch { notice = error.localizedDescription }
        }
    }

    private func read() {
        let agent = target
        Task {
            do { transcript = try await AgentRegistry.shared.history(of: agent, limit: 2).messages; notice = "" }
            catch { notice = error.localizedDescription }
        }
    }

    // MARK: - Pieces

    private func card<Content: View>(_ title: String? = nil, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title { Text(title).font(.caption2.weight(.bold)).tracking(2).foregroundStyle(Theme.faint) }
            content()
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
    }

    private static func color(_ state: WatchedAgent.State) -> Color {
        switch state {
        case .working: Theme.Ink.green
        case .needsApproval, .needsAnswer: .orange
        case .failed: .red
        case .idle: .secondary
        }
    }
}
