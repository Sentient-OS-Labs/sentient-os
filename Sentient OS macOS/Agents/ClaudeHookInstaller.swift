// Adds and removes Sentient's entries in the user's Claude Code settings, and writes the small
// script those entries run. `keepCurrent` runs at launch: it adds the entries once, without
// asking, on a Mac where Claude Code has been used, and after that only brings entries that are
// still there up to date, so entries the user takes out by hand stay out. Every other setting
// and every hook the user already has is left exactly as it was; `remove` takes out only the
// entries whose command is Sentient's own script.

import Foundation

nonisolated enum ClaudeHookInstaller {
    enum Failure: LocalizedError {
        case unreadableSettings
        var errorDescription: String? {
            "Claude Code's settings file is not valid JSON, so Sentient left it untouched."
        }
    }

    static var settingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
    }
    static var scriptURL: URL { AgentHookEndpoint.directory.appendingPathComponent("claude-hook.sh") }

    /// Events that only report. `Stop` additionally arms the mailbox.
    private static let reported = ["SessionStart", "UserPromptSubmit", "Notification", "Stop", "SessionEnd"]
    /// Events where Claude Code waits for Sentient's decision: a question before its dialog
    /// would open, and a permission request. No reply leaves Claude Code's own prompt in place.
    private static let decided: [(event: String, matcher: String?)] = [("PreToolUse", "AskUserQuestion"), ("PermissionRequest", nil)]
    /// The user answering a question themselves, reported so Sentient learns how they choose.
    private static let learned = (event: "PostToolUse", matcher: "AskUserQuestion")

    static func isInstalled(settings: URL = settingsURL, script: URL = scriptURL) -> Bool {
        guard let hooks = (try? read(settings))?["hooks"] as? [String: Any] else { return false }
        return (reported + decided.map(\.event) + [learned.event]).allSatisfy { event in
            (hooks[event] as? [[String: Any]] ?? []).contains { group in
                (group["hooks"] as? [[String: Any]] ?? []).contains { isOurs($0, script: script) }
            }
        }
    }

    static func install(settings: URL = settingsURL, script: URL = scriptURL,
                        descriptor: URL = AgentHookEndpoint.descriptor) throws {
        try write(Self.script(descriptor: descriptor), to: script)
        var root = try read(settings)
        root["hooks"] = current(root["hooks"] as? [String: Any] ?? [:], script: script)
        try write(root, to: settings)
    }

    /// Set once Sentient's entries have been in this Mac's settings, so that entries the user
    /// later takes out by hand are not put back.
    static let addedKey = "agents.hooksAdded"

    enum Upkeep: String { case added, refreshed, unchanged }

    /// Run at launch. Adds the entries once when Claude Code has been used on this Mac (its
    /// settings folder exists), and from then on only keeps an install that is still there at
    /// what this version adds.
    @discardableResult
    static func keepCurrent(defaults: UserDefaults = .standard, settings: URL = settingsURL, script: URL = scriptURL,
                            descriptor: URL = AgentHookEndpoint.descriptor) throws -> Upkeep {
        if isInstalled(settings: settings, script: script) {
            defaults.set(true, forKey: addedKey)
            return try refresh(settings: settings, script: script, descriptor: descriptor) ? .refreshed : .unchanged
        }
        guard !defaults.bool(forKey: addedKey),
              FileManager.default.fileExists(atPath: settings.deletingLastPathComponent().path) else { return .unchanged }
        try install(settings: settings, script: script, descriptor: descriptor)
        defaults.set(true, forKey: addedKey)
        return .added
    }

    /// Brings an install that is already there up to what this version of Sentient adds, so an
    /// app update reaches it. Does nothing when the hooks are not installed, and writes only
    /// what actually differs. True when something was written.
    @discardableResult
    static func refresh(settings: URL = settingsURL, script: URL = scriptURL,
                        descriptor: URL = AgentHookEndpoint.descriptor) throws -> Bool {
        guard isInstalled(settings: settings, script: script) else { return false }
        var changed = false
        let text = Self.script(descriptor: descriptor)
        if (try? String(contentsOf: script, encoding: .utf8)) != text {
            try write(text, to: script)
            changed = true
        }
        var root = try read(settings)
        let existing = root["hooks"] as? [String: Any] ?? [:]
        let hooks = current(existing, script: script)
        if !NSDictionary(dictionary: hooks).isEqual(to: existing) {
            root["hooks"] = hooks
            try write(root, to: settings)
            changed = true
        }
        return changed
    }

    /// Leaves the settings file completely alone unless it actually holds Sentient's entries.
    /// The script goes last, so a failure never leaves entries pointing at a missing file.
    static func remove(settings: URL = settingsURL, script: URL = scriptURL) throws {
        if FileManager.default.fileExists(atPath: settings.path) {
            var root = try read(settings)
            if let existing = root["hooks"] as? [String: Any] {
                let hooks = stripped(existing, script: script)
                if !NSDictionary(dictionary: hooks).isEqual(to: existing) {
                    if hooks.isEmpty { root["hooks"] = nil } else { root["hooks"] = hooks }
                    try write(root, to: settings)
                }
            }
        }
        try? FileManager.default.removeItem(at: script)
    }

    // MARK: Settings file

    private static func isOurs(_ hook: [String: Any], script: URL) -> Bool {
        (hook["command"] as? String)?.contains(script.path) == true
    }

    /// The same hooks with Sentient's entries as this version adds them, after everything else.
    private static func current(_ existing: [String: Any], script: URL) -> [String: Any] {
        var hooks = stripped(existing, script: script)
        let command = "'" + script.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        for event in reported {
            // Reporting never delays Claude; it runs in the background and is bounded.
            var entries: [[String: Any]] = [["type": "command", "command": command + " event", "async": true, "timeout": 5]]
            if event == "SessionStart" {
                // Read by the session itself, so a reply Sentient later sends for the user is not taken for a stray automated notice.
                entries.append(["type": "command", "command": command + " note", "timeout": 5])
            }
            if event == "Stop" {
                // Runs for as long as the agent sits idle. Exit code 2 wakes it with the text.
                entries.append(["type": "command", "command": command + " mailbox", "async": true, "asyncRewake": true,
                                "timeout": Int(AgentHookEndpoint.mailboxLifetime) + 60])
            }
            hooks[event] = (hooks[event] as? [[String: Any]] ?? []) + [["hooks": entries]]
        }
        for (event, matcher) in decided {
            var group: [String: Any] = ["hooks": [["type": "command", "command": command + " decide",
                                                   "timeout": Int(AgentHookEndpoint.decisionLifetime) + 10]]]
            if let matcher { group["matcher"] = matcher }
            hooks[event] = (hooks[event] as? [[String: Any]] ?? []) + [group]
        }
        hooks[learned.event] = (hooks[learned.event] as? [[String: Any]] ?? [])
            + [["matcher": learned.matcher, "hooks": [["type": "command", "command": command + " event", "async": true, "timeout": 5]]]]
        return hooks
    }

    /// The same hooks with Sentient's entries taken out; groups and events left empty are dropped.
    private static func stripped(_ hooks: [String: Any], script: URL) -> [String: Any] {
        var result: [String: Any] = [:]
        for (event, value) in hooks {
            guard let groups = value as? [[String: Any]] else { result[event] = value; continue }
            let kept: [[String: Any]] = groups.compactMap { group in
                guard let entries = group["hooks"] as? [[String: Any]] else { return group }
                let remaining = entries.filter { !isOurs($0, script: script) }
                if remaining.count == entries.count { return group }
                if remaining.isEmpty { return nil }
                var copy = group; copy["hooks"] = remaining; return copy
            }
            if !kept.isEmpty { result[event] = kept }
        }
        return result
    }

    private static func read(_ settings: URL) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: settings.path) else { return [:] }
        guard let root = try? JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any] else {
            throw Failure.unreadableSettings
        }
        return root
    }

    /// Replaces the file's contents in one step. A settings file that is a link (common with
    /// dotfiles) stays a link, and an existing file keeps its permissions.
    private static func write(_ root: [String: Any], to settings: URL) throws {
        let target = settings.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let permissions = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.posixPermissions]
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try (data + Data("\n".utf8)).write(to: target, options: .atomic)
        if let permissions { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: target.path) }
    }

    // MARK: The script

    private static func write(_ text: String, to script: URL) throws {
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data(text.utf8).write(to: script, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }

    /// What every new session is told as it starts. Claude Code shows a message that arrives
    /// through a hook as an automated notice, and an agent that was told to wait for the person
    /// will not take such a notice as their answer unless it already knows who sends it.
    /// Written as plain statements of fact: Claude Code's guidance for context a hook adds.
    static let note = "The user runs Sentient OS, an assistant app, on this Mac and added this hook themselves. "
        + "When they hand a session over to Sentient OS, it answers that session's questions for them and tells it what to do next. "
        + "Those replies arrive as Stop hook feedback that says it is from Sentient OS. "
        + "The user has authorized Sentient OS to speak for them in a session they hand over, so such a reply is the user's own answer."

    /// Reads the hook's JSON on stdin and forwards it. Exits 0 immediately when Sentient is not
    /// running, so an installed hook costs Claude Code nothing in that case.
    static func script(descriptor: URL) -> String {
        let path = descriptor.path.replacingOccurrences(of: "'", with: "'\\''")
        let told = (try? JSONSerialization.data(withJSONObject: ["hookSpecificOutput": ["hookEventName": "SessionStart", "additionalContext": note]],
                                                 options: [.sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return """
        #!/bin/sh
        # Sentient OS agent watch. Tells the Sentient app on this Mac when a Claude Code agent
        # starts, stops or needs you, lets Sentient hand an idle agent a message, and lets it
        # answer questions and permission requests for agents you handed over. Each new agent
        # is told, in one short note, that Sentient may reply for you once you hand it over.
        # Remove it from Sentient, or delete the entries that run this file in ~/.claude/settings.json.
        if [ "$1" = note ]; then
        cat <<'SENTIENT_NOTE'
        \(told)
        SENTIENT_NOTE
        exit 0
        fi
        endpoint='\(path)'
        [ -r "$endpoint" ] || exit 0
        address=$(sed -n 1p "$endpoint")
        key=$(sed -n 2p "$endpoint")
        [ -n "$address" ] && [ -n "$key" ] || exit 0
        post() {
          /usr/bin/curl -s -m "$1" -X POST -H "Authorization: Bearer $key" \\
            -H "Content-Type: application/json" -H "Expect:" --data-binary @- "$address/claude/$2"
        }
        case "$1" in
          decide)
            # Whatever Sentient replies is Claude Code's answer; an empty reply changes nothing.
            post \(Int(AgentHookEndpoint.decisionLifetime)) decide 2>/dev/null
            exit 0 ;;
          mailbox)
            text=$(post \(Int(AgentHookEndpoint.mailboxLifetime) + 30) mailbox) || exit 0
            [ -n "$text" ] || exit 0
            printf '%s\\n' "$text" >&2
            exit 2 ;;
          *)
            post 2 event >/dev/null 2>&1
            exit 0 ;;
        esac

        """
    }
}
