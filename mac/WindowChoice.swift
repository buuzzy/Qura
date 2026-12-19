import AppKit
import ApplicationServices

/// A title fragment provided by the user, not a remote enumeration of windows.
/// Resolve a second time after approval; never pick the first ambiguous match.
@MainActor struct WindowChoice {
    let entry: AppScope.Entry
    let hint: String
    let app: NSRunningApplication
    let window: AXUIElement
    private let title: String

    static func unique(_ hint: String, in titles: [String]) -> Int? {
        guard (2...64).contains(hint.unicodeScalars.count), FieldEntry.accepts(hint),
              (1...12).contains(titles.count) else { return nil }
        let key = hint.precomposedStringWithCompatibilityMapping.lowercased()
        let indices = titles.indices.filter { titles[$0].precomposedStringWithCompatibilityMapping.lowercased().contains(key) }
        return indices.count == 1 ? indices.first : nil
    }
    init(entry: AppScope.Entry, hint: String) throws {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: entry.id)
        guard AXIsProcessTrusted(), apps.count == 1, let app = apps.first, entry.matches(app) else { throw Problem("windowChoice") }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.12)
        guard let windows = Access.read(root, "AXWindows") as? [AXUIElement], windows.count <= 12 else { throw Problem("windowChoice") }
        var candidates: [AXUIElement] = [], titles: [String] = []
        let limit = now() + 0.65
        for item in windows {
            AXUIElementSetMessagingTimeout(item, 0.08)
            guard now() < limit, let role = Access.read(item, "AXSubrole") as? String else { throw Problem("windowChoice") }
            if role != "AXStandardWindow" { continue }
            guard let label = Access.read(item, "AXTitle") as? String else { throw Problem("windowChoice") }
            candidates.append(item); titles.append(label)
        }
        guard let i = Self.unique(hint, in: titles), ClickGuard.eligible(titles[i]),
              Access.read(candidates[i], "AXModal") as? Bool != true,
              (Access.read(candidates[i], "AXSheets") as? [AXUIElement] ?? []).isEmpty else { throw Problem("windowChoice") }
        self.entry = entry; self.hint = hint; self.app = app; window = candidates[i]; title = titles[i]
    }
    func validate() throws {
        let fresh = try Self(entry: entry, hint: hint)
        guard fresh.app.processIdentifier == app.processIdentifier, CFEqual(fresh.window, window), fresh.title == title
        else { throw Problem("stale") }
    }
    func raise(until deadline: TimeInterval, willPost: () throws -> Void) throws {
        try validate()
        guard let minimized = Access.read(window, "AXMinimized") as? Bool else { throw Problem("windowChoice") }
        func check() throws {
            try Task.checkCancellation()
            guard now() < deadline, entry.matches(app) else { throw Problem("stale") }
        }
        try check(); try willPost()
        if app.isHidden { _ = app.unhide() }
        try check()
        if minimized, AXUIElementSetAttributeValue(window, "AXMinimized" as CFString, kCFBooleanFalse) != .success { throw Problem("focus") }
        try check()
        guard app.isActive || app.activate(options: []) else { throw Problem("focus") }
        try check()
        guard AXUIElementPerformAction(window, "AXRaise" as CFString) == .success else { throw Problem("focus") }
    }
}
