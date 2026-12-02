// Which chats are open in the Codex desktop app right now, read from its windows through the
// accessibility tree: each window's web page is titled with the chat it shows. This says only
// what is open on screen; the saved conversation is the source for what was said. Needs
// Sentient's Accessibility permission, and answers with nothing when that is missing.

import AppKit
@preconcurrency import ApplicationServices

nonisolated enum CodexAppWindows {
    static let bundleIdentifier = "com.openai.codex"

    static var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty
    }

    /// The names of the chats showing in the app's windows. A window on the new-chat screen has none.
    static func openChatNames() -> Set<String> {
        guard AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first else { return [] }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.25)
        let windows = attribute(root, "AXWindows") as? [AXUIElement] ?? []
        let titles = windows.map(pageTitle)
        if !windows.isEmpty, titles.allSatisfy({ $0 == nil }) {
            // A Chromium app builds its page's accessibility tree only once an assistive client
            // asks. The next look will find it.
            for name in ["AXManualAccessibility", "AXEnhancedUserInterface"] where (attribute(root, name) as? Bool) != true {
                AXUIElementSetAttributeValue(root, name as CFString, kCFBooleanTrue)
            }
        }
        return Set(titles.compactMap { $0.flatMap(chatName) })
    }

    /// The page's title names the open chat; with no chat open it is just the app's name.
    static func chatName(fromPageTitle title: String) -> String? {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || ["ChatGPT", "Codex"].contains(name) ? nil : String(name.prefix(80))
    }

    /// The title of the web page a window holds. The page sits a few levels under the window,
    /// inside the browser frame, so the search is shallow and small.
    private static func pageTitle(_ window: AXUIElement) -> String? {
        var level: [AXUIElement] = [window], visited = 0
        for _ in 0..<14 {
            var next: [AXUIElement] = []
            for element in level {
                visited += 1
                guard visited <= 400 else { return nil }
                AXUIElementSetMessagingTimeout(element, 0.1)
                if attribute(element, "AXRole") as? String == "AXWebArea" {
                    return attribute(element, "AXTitle") as? String ?? ""
                }
                next += attribute(element, "AXChildren") as? [AXUIElement] ?? []
            }
            if next.isEmpty { return nil }
            level = next
        }
        return nil
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
}
