//
//  HomePopovers.swift
//  Sentient OS macOS
//
//  Two glanceable, on-demand dropdowns for Home and Knowledge:
//   · AnalysisPopover — the work glance: things understood, vault size, an Analyze Now control
//     with the last/next-run footer, the overnight-on-battery preference, and the source chips
//     (sources are the INPUTS to analysis, so they live under "Analysis").
//   · ShareKnowledgePopover — Knowledge's "Use with your AIs" entry opens optional connection
//     setup. ConnectAIsView owns consent, sharing on/off, the link, and the prompt.
//  Pure presentation; harvested from the retired Constellation home. The vault counts ARE real
//  (disk); the demo deck substitutes its showcase last-run stamp.
//

import SwiftUI
import AppKit

/// Which sources are armed to run — drives the Analysis popover's chips.
struct HomeSources {
    var files = true
    var whatsapp = false
    var imessage = false
    var notes = false
    var whatsappAvailable = true   // false → WhatsApp isn't installed on this Mac; hide its chip entirely
}

// MARK: - Analysis

struct AnalysisPopover: View {
    let thingsUnderstood: Int
    let sources: HomeSources               // for whatsappAvailable (hide the chip when WhatsApp isn't installed)
    let lastRun: String                    // last full cycle, pre-formatted by HomeView (deck-aware)
    var nextWakeAt: Date? = nil
    var schedulerEnabled = false
    var schedulerNeedsSetup = false
    @State private var processing = ProcessingCoordinator.shared
    var onAnalyze: () -> Void
    var onPickWhatsApp: () -> Void = {}    // tapping WhatsApp / iMessage opens the chat picker (in HomeView)
    var onPickIMessage: () -> Void = {}
    var onPickGmail: () -> Void = {}       // tapping Gmail / Calendar opens the connect sheet (in HomeView)
    var onPickAppleMail: () -> Void = {}
    var onPickCalendar: () -> Void = {}
    var customRoots: [URL] = []            // session folders added in Dev Tools — shown so this mirrors the picker exactly

    // Live source selection — the SAME keys SourceSelection / DevTools use. @AppStorage so a tap toggles
    // the real selection AND the chip updates instantly. FDA is still enforced at run time (Analyze Now).
    @AppStorage("dbg.run.downloads")      private var runDownloads = false
    @AppStorage("dbg.run.desktop")        private var runDesktop = false
    @AppStorage("dbg.run.documents")      private var runDocuments = false
    @AppStorage("dbg.run.notes")          private var runNotes = false
    @AppStorage(SiYuanSource.enabledKey)  private var runSiYuan = false
    @AppStorage(AppleMailSelection.key)    private var appleMailAccounts = ""
    @AppStorage("dbg.whatsapp.chats")     private var whatsappCSV = ""
    @AppStorage("dbg.imessage.chats")     private var imessageCSV = ""
    @AppStorage("dbg.run.gmail")          private var runGmail = false
    @AppStorage("dbg.run.calendar")       private var runCalendar = false

    // The overnight run's battery preference — the production scheduler key, so the 3 AM gate and this
    // switch are one truth. Battery processing is on by default; an explicit off choice is retained.
    @AppStorage(OvernightScheduler.allowBatteryKey) private var overnightOnBattery = true

    @State private var vault: (notes: Int, domains: Int)?
    @State private var hasBattery = false   // desktop Macs hide the battery row entirely

    private func hostedSelected(_ service: String) -> Bool {
        HostedConnectorStore.accounts().contains { $0.service == service && ConnectorRegistry.isKBEnabled($0.slug) }
    }

    private var anyArmed: Bool {
        runDownloads || runDesktop || runDocuments || runNotes || (runSiYuan && SiYuanSource.isInstalled)
            || !customRoots.isEmpty
            || !whatsappCSV.isEmpty || !imessageCSV.isEmpty
            || !appleMailAccounts.isEmpty || (ModelBackend.current != .sentient && (runGmail || runCalendar)) || !MCPSource.kbSlugs().isEmpty
    }
    private var armed: Bool {
        anyArmed || processing.isBusy || processing.record.status == .scheduled || processing.record.status == .requested
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MonoCaps("Analysis", size: 10, tracking: 2.4, color: Theme.Ink.label)

            Text(understoodLine)
                .display(21).foregroundStyle(.white)
                .padding(.top, 13)
            MonoCaps(vaultLine, size: 9, tracking: 1.6, color: Theme.Ink.deepMuted)
                .padding(.top, 7)

            analyzeButton.padding(.top, 16)
            runFooter.padding(.top, 11)
            if armed && hasBattery { batteryToggleLine.padding(.top, 13) }

            Rectangle().fill(.white.opacity(0.06)).frame(height: 1).padding(.vertical, 16)

            MonoCaps("Sources", size: 9, tracking: 2.2, color: Theme.Ink.label)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    SourceChip("Downloads", on: runDownloads) { runDownloads.toggle() }
                    SourceChip("Desktop",   on: runDesktop)   { runDesktop.toggle() }
                    SourceChip("Documents", on: runDocuments) { runDocuments.toggle() }
                }
                // Session folders added in Dev Tools — shown (✓) so the popover mirrors the picker
                // exactly; add/remove still lives in Dev Tools (the owner of the session roots).
                ForEach(Array(stride(from: 0, to: customRoots.count, by: 2)), id: \.self) { i in
                    HStack(spacing: 8) {
                        ForEach(customRoots[i..<min(i + 2, customRoots.count)], id: \.self) { url in
                            SourceChip(url.lastPathComponent, on: true)
                        }
                    }
                }
                HStack(spacing: 8) {
                    if sources.whatsappAvailable { SourceChip("WhatsApp", on: !whatsappCSV.isEmpty, action: onPickWhatsApp) }
                    SourceChip("iMessage", on: !imessageCSV.isEmpty, action: onPickIMessage)
                }
                HStack(spacing: 8) {
                    SourceChip("Notes", on: runNotes) { runNotes.toggle() }
                    SourceChip("Apple Mail", on: !appleMailAccounts.isEmpty, action: onPickAppleMail)
                }
                if SiYuanSource.isInstalled {
                    HStack(spacing: 8) {
                        SourceChip("SiYuan", on: runSiYuan) { runSiYuan.toggle() }
                    }
                }
                HStack(spacing: 8) {
                    SourceChip("Gmail",    on: ModelBackend.current == .sentient ? hostedSelected("gmail") : runGmail,
                               locked: CodexAuth.connectorsLocked, action: onPickGmail)
                    SourceChip("Calendar", on: ModelBackend.current == .sentient ? hostedSelected("google-calendar") : runCalendar,
                               locked: CodexAuth.connectorsLocked, action: onPickCalendar)
                }
            }
            .padding(.top, 11)
        }
        .padding(20)
        .frame(width: 360)
        .background(Theme.Ink.cardBG)
        .task {
            vault = HomeStats.countVault()
            hasBattery = PowerState.batteryPercent() != nil
        }
    }

    private var understoodLine: String {
        switch thingsUnderstood {
        case 0:  "Ready to begin."
        case 1:  "1 thing understood."
        default: "\(thingsUnderstood.formatted()) things understood."
        }
    }
    private var vaultLine: String {
        guard let v = vault, v.notes > 0 else { return "No vault yet · your first analysis builds it" }
        return "\(v.notes) notes · \(v.domains) domains in your knowledge"
    }
    /// Under the button: last run + when the next one comes, or the reason nothing can run.
    private var runFooter: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(processing.statusLine).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.secondary)
            if case .waiting = processing.state {
                Text(processing.waitingDetail).font(.system(size: 11.5))
                    .foregroundStyle(processing.state == .waiting(.idle) && processing.record.notice == nil ? Theme.Ink.body : Theme.Ink.amber)
            }
            if let notice = processing.record.notice, !notice.isEmpty, processing.state != .waiting(.idle) {
                Text(notice).font(.system(size: 11.5)).foregroundStyle(Theme.Ink.amber)
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    MonoCaps("Last run", size: 9, tracking: 1.6, color: Theme.Ink.deepMuted)
                    footerValue(lastRun)
                }
                GridRow {
                    MonoCaps("Next run", size: 9, tracking: 1.6, color: Theme.Ink.deepMuted)
                    footerValue(nextRunLine)
                }
                if let nextWakeAt, schedulerEnabled {
                    GridRow {
                        MonoCaps("Night wake", size: 9, tracking: 1.6, color: Theme.Ink.deepMuted)
                        footerValue(ProcessingCoordinator.scheduleLabel(nextWakeAt))
                    }
                }
            }
            if hasBattery {
                footerValue("Overnight on battery: \(PowerState.initialBatteryFloor)% for first analysis, \(PowerState.iterativeBatteryFloor)% for updates. Pauses at \(PowerState.reserveBatteryFloor)% to save power. Run now has no battery requirement.")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var nextRunLine: String {
        if processing.paused { return "Paused until you resume" }
        if schedulerNeedsSetup { return "Set up overnight wake in Settings" }
        if processing.record.status == .awaitingIdle { return "When plugged in and away for 4½ minutes" }
        if schedulerEnabled { return "Every 4 hours while plugged in and away" }
        return "Automatic analysis is off"
    }

    /// The battery preference for the 3 AM run — one quiet line + a small switch, hidden on desktop
    /// Macs. Both initial and iterative thresholds are shown above.
    private var batteryToggleLine: some View {
        HStack(spacing: 12) {
            Text("Overnight on battery")
                .font(.system(size: 11.5)).foregroundStyle(Theme.Ink.body)
            Spacer(minLength: 12)
            Toggle("", isOn: $overnightOnBattery)
                .labelsHidden().toggleStyle(.switch).controlSize(.mini).tint(Theme.Ink.green)
        }
    }

    /// The footer's value voice — quiet plain sans next to the mono-caps labels. The infinity
    /// frame makes the Grid's value column claim the full width right of the labels.
    private func footerValue(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5)).foregroundStyle(Theme.Ink.body)
            .lineSpacing(2.5)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var analyzeButton: some View {
        PopoverPrimaryButton(title: analyzeButtonTitle, enabled: armed, action: onAnalyze)
    }

    private var analyzeButtonTitle: String {
        if processing.isBusy || processing.record.status == .requested { return "View progress" }
        if processing.paused { return "Resume Analysis" }
        return processing.record.status == .scheduled ? "Start now" : "Analyze Now"
    }
}

/// A Home dropdown's one primary action: a full-width white pill with the halo, dimmed while it
/// cannot act. Shared by the Analysis and Agents dropdowns.
struct PopoverPrimaryButton: View {
    let title: String
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(enabled ? .black : .white.opacity(0.35))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(Capsule(style: .continuous)
                    .fill(enabled ? Color.white : Color.white.opacity(0.08)))
                .overlay(Capsule(style: .continuous)
                    .stroke(enabled ? .clear : .white.opacity(0.1), lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(PressScaleStyle())
        .background(GlowHalo(active: enabled, intensity: 0.28))
        .disabled(!enabled)
    }
}

// MARK: - Knowledge's optional AI connections

/// A user-opened explanation of optional sharing. The CTA opens the existing setup window;
/// ConnectAIsView owns consent, sharing on/off, the private link, and the system prompt.
struct ShareKnowledgePopover: View {
    @Environment(\.openWindow) private var openWindow

    @State private var enabled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MonoCaps("Use with your AIs", size: 10, tracking: 2.4, color: Theme.Ink.label)

            Text("Bring your knowledge to ChatGPT, Claude, and other AIs.")
                .display(20).foregroundStyle(.white)
                .padding(.top, 11)

            GlowButton(title: enabled ? "Manage connections" : "Connect an AI",
                       systemImage: "link", glowIntensity: 0.28) {
                openWindow(id: ConnectAIsView.windowID)
            }
            .padding(.top, 18)

            Text(enabled ? "Sharing is on. You can turn it off in connection settings."
                         : "Optional. Setup explains what’s shared before you enable it.")
                .font(.system(size: 11)).foregroundStyle(Theme.Ink.body)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 13)
        }
        .padding(20)
        .frame(width: 300)
        .background(Theme.Ink.cardBG)
        .task { enabled = await MirrorClient.shared.isEnabled }
    }
}

// MARK: - Shared bits

/// A source pill (✓ when armed). Tappable when an `action` is set (toggles a source / opens a
/// chat or connect sheet). `locked` (knowledge-base-only mode's Gmail/Calendar) renders a dim
/// lock chip that ignores its action and explains itself on hover. Harvested from the Constellation.
struct SourceChip: View {
    let name: String
    let on: Bool
    var locked: Bool = false
    var action: (() -> Void)? = nil    // tappable when set (toggles a source / opens the chat picker)

    @State private var hover = false

    init(_ name: String, on: Bool, locked: Bool = false, action: (() -> Void)? = nil) {
        self.name = name; self.on = on; self.locked = locked; self.action = action
    }

    var body: some View {
        let chip = HStack(spacing: 5) {
            if locked {
                Image(systemName: "lock.fill")
                    .font(.system(size: 7))
                    .foregroundStyle(.white.opacity(0.28))
            } else if on {
                Text("✓").foregroundStyle(Theme.Ink.green)
            }
            Text(name).foregroundStyle(on && !locked ? Theme.Ink.chipInk : .white.opacity(0.28))
        }
        .font(.system(size: 9, weight: .medium, design: .monospaced)).tracking(0.8)
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Capsule().fill(.white.opacity(hover && action != nil && !locked ? 0.06 : 0)))
        .overlay(Capsule().strokeBorder(Theme.Ink.chipBorder, lineWidth: 1))
        .contentShape(Capsule())

        if locked {
            chip
                .onHover { hover = $0 }
                .overlay(alignment: .top) {
                    if hover { LockedChipTip().offset(y: -26) }
                }
                .animation(.easeInOut(duration: 0.15), value: hover)
        } else if let action {
            Button(action: action) { chip }
                .buttonStyle(.plain)
                .onHover { hover = $0 }
        } else {
            chip
        }
    }
}

enum HomeStats {
    /// Counts the real vault on disk (notes = .md files, domains = top-level folders).
    static func countVault() -> (notes: Int, domains: Int)? {
        let fm = FileManager.default
        let root = VaultGenerator.vaultRoot
        guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { return nil }
        var notes = 0
        for case let url as URL in walker where url.pathExtension == "md" { notes += 1 }
        let domains = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])
            .filter {
                !$0.lastPathComponent.hasPrefix(".")
                    && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }.count) ?? 0
        return (notes, domains)
    }
}

#Preview("Analysis") {
    ZStack { Theme.bg
        AnalysisPopover(thingsUnderstood: 3339, sources: .init(files: true, whatsapp: true, imessage: true, notes: true),
                        lastRun: "3:41 AM", onAnalyze: {})
    }.frame(width: 380, height: 460).preferredColorScheme(.dark)
}

#Preview("Give AIs Knowledge") {
    ZStack { Theme.bg
        ShareKnowledgePopover()
    }.frame(width: 360, height: 300).preferredColorScheme(.dark)
}
