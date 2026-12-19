import AppKit
import ApplicationServices

/// Narrow AX reads only. Do not enumerate web contents or read field values.
@MainActor enum Access {
    static func read(_ item: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(item, key as CFString, &result) == .success else { return nil }
        return result
    }
    static func element(_ item: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = read(item, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let child = value as! AXUIElement
        AXUIElementSetMessagingTimeout(child, 0.10)
        return child
    }
    static func children(_ item: AXUIElement, limit: Int) -> [AXUIElement] {
        var count: CFIndex = 0
        guard AXUIElementGetAttributeValueCount(item, "AXChildren" as CFString, &count) == .success,
              count > 0, count <= limit,
              let items = read(item, "AXChildren") as? [AXUIElement], items.count <= limit else { return [] }
        return items
    }
    static func hit(_ point: CGPoint, root: AXUIElement) throws -> AXUIElement {
        var item: AXUIElement?
        guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &item) == .success,
              let item else { throw Problem("control") }
        AXUIElementSetMessagingTimeout(item, 0.10)
        return item
    }
    static func address(_ item: AXUIElement, _ key: String) -> String? {
        let value = read(item, key)
        return (value as? URL)?.absoluteString ?? (value as? String)
    }
}

/// No global Cmd-W or arbitrary key combinations. Even if a browser exposes
/// only a Close Window item, a request for Close Tab must never select it.
enum FrontAction: String, CaseIterable {
    case closeWindow = "close_window", closeTab = "close_tab", back = "go_back", forward = "go_forward"
    var title: String {
        switch self {
        case .closeWindow: return "关闭窗口"
        case .closeTab: return "关闭标签页"
        case .back: return "后退"
        case .forward: return "前进"
        }
    }
    func accepts(_ label: String) -> Bool {
        let value = label.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        switch self {
        case .closeWindow: return false
        case .closeTab: return ["关闭标签页", "关闭标签", "关闭选项卡", "close tab"].contains(value)
        case .back: return ["后退", "返回", "上一页", "back", "go back"].contains(value)
        case .forward: return ["前进", "下一页", "forward", "go forward"].contains(value)
        }
    }
    func needsApproval(_ scope: AppScope) -> Bool {
        switch self {
        case .closeWindow: return true
        case .closeTab: return !scope.closeTabs
        case .back, .forward: return !scope.quick
        }
    }
    static let browsers: Set<String> = ["com.apple.Safari", "com.apple.SafariTechnologyPreview",
        "com.google.Chrome", "com.microsoft.edgemac", "org.chromium.Chromium", "org.mozilla.firefox", "com.brave.Browser"]
}

@MainActor struct FocusedWindow {
    let app: NSRunningApplication
    let root: AXUIElement
    let window: AXUIElement
    var pid: pid_t { app.processIdentifier }

    init() throws {
        guard AXIsProcessTrusted() else { throw Problem("ax") }
        guard let app = NSWorkspace.shared.frontmostApplication, app.activationPolicy == .regular,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let bundle = app.bundleIdentifier, !Desktop.excluded.contains(bundle) else { throw Problem("blocked") }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.12)
        guard let window = Access.element(root, "AXFocusedWindow"),
              Access.read(window, "AXSubrole") as? String == "AXStandardWindow" else { throw Problem("blocked") }
        self.app = app; self.root = root; self.window = window
        try validate()
    }
    init(background entry: AppScope.Entry) throws {
        guard AXIsProcessTrusted() else { throw Problem("ax") }
        let apps = NSWorkspace.shared.runningApplications.filter { entry.matches($0) && $0.activationPolicy == .regular }
        guard apps.count == 1, let app = apps.first else { throw Problem("windowChoice") }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.12)
        guard let windows = Access.read(root, "AXWindows") as? [AXUIElement], windows.count <= 12 else {
            throw Problem("windowChoice")
        }
        var standard: [AXUIElement] = []
        for item in windows {
            AXUIElementSetMessagingTimeout(item, 0.08)
            guard let role = Access.read(item, "AXSubrole") as? String else { throw Problem("windowChoice") }
            if role == "AXStandardWindow" { standard.append(item) }
        }
        guard standard.count == 1, let window = standard.first,
              Access.read(window, "AXMinimized") as? Bool != true else { throw Problem("windowChoice") }
        self.app = app; self.root = root; self.window = window
        try validate(background: true)
    }
    func validate(background: Bool = false) throws {
        if !background {
            guard app.isActive, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  let focused = Access.element(root, "AXFocusedWindow"), CFEqual(focused, window) else { throw Problem("stale") }
        }
        guard AXIsProcessTrusted(), !app.isTerminated,
              Access.read(window, "AXSubrole") as? String == "AXStandardWindow",
              Access.read(window, "AXMinimized") as? Bool != true,
              Access.read(window, "AXModal") as? Bool != true,
              (Access.read(window, "AXSheets") as? [AXUIElement] ?? []).isEmpty else { throw Problem("stale") }
    }
}

@MainActor struct WindowCommand {
    let action: FrontAction
    let focus: FocusedWindow
    let entry: AppScope.Entry
    let displayName: String
    // Never sent to the model, shown in logs, or persisted.
    private let originalTitle: String?
    private let document: String?

    init(_ action: FrontAction, name: String, scope: AppScope) throws {
        let front = try FocusedWindow()
        let candidates = scope.entries.filter { entry in
            name == "当前" ? entry.matches(front.app) : entry.names.contains(name.lowercased())
        }
        guard candidates.count == 1, let entry = candidates.first, entry.matches(front.app),
              action == .closeWindow || FrontAction.browsers.contains(entry.id) else { throw Problem("blocked") }
        self.action = action; self.entry = entry; self.focus = front
        displayName = front.app.localizedName ?? name
        originalTitle = Access.read(front.window, "AXTitle") as? String
        document = Access.address(front.window, "AXDocument")
        guard action == .closeWindow || originalTitle?.isEmpty == false || document?.isEmpty == false
        else { throw Problem("blocked") }
    }

    func changedAddress() throws -> String? {
        try focus.validate()
        guard action == .back || action == .forward, let document, !document.isEmpty,
              let current = Access.address(focus.window, "AXDocument"), !current.isEmpty,
              current != document else { return nil }
        return current
    }

    private func target() throws -> AXUIElement {
        if action == .closeWindow {
            guard Access.read(focus.window, "AXEdited") as? Bool != true,
                  Access.read(focus.window, "AXDocumentEdited") as? Bool != true,
                  let button = Access.element(focus.window, "AXCloseButton"),
                  Access.read(button, "AXSubrole") as? String == "AXCloseButton" else { throw Problem("blocked") }
            return button
        }
        guard let bar = Access.element(focus.root, "AXMenuBar") else { throw Problem("control") }
        let names = action == .closeTab ? ["文件", "file", "标签页", "tab"] :
            ["历史记录", "历史", "前往", "导航", "history", "go", "navigate"]
        let until = now() + 0.65
        for heading in Access.children(bar, limit: 28) {
            guard now() < until else { throw Problem("timeout") }
            AXUIElementSetMessagingTimeout(heading, 0.08)
            guard let name = Access.read(heading, "AXTitle") as? String, names.contains(name.lowercased()),
                  let menu = Access.children(heading, limit: 2).first else { continue }
            AXUIElementSetMessagingTimeout(menu, 0.08)
            for item in Access.children(menu, limit: 100).prefix(40) {
                guard now() < until else { throw Problem("timeout") }
                AXUIElementSetMessagingTimeout(item, 0.08)
                guard let label = Access.read(item, "AXTitle") as? String, action.accepts(label),
                      Access.read(item, "AXRole") as? String == "AXMenuItem" else { continue }
                return item
            }
        }
        throw Problem("menuItem")
    }
    func perform(deadline: TimeInterval, willPress: () throws -> Void) async throws {
        try focus.validate()
        let button = try target()
        await Task.yield()
        try Task.checkCancellation()
        try focus.validate()
        if action == .closeWindow {
            guard CFEqual(try target(), button) else { throw Problem("stale") }
        } else {
            guard let title = Access.read(button, "AXTitle") as? String, action.accepts(title)
            else { throw Problem("stale") }
        }
        var pid: pid_t = 0
        guard entry.matches(focus.app), AXUIElementGetPid(button, &pid) == .success, pid == focus.pid,
              (Access.read(focus.window, "AXTitle") as? String) == originalTitle,
              Access.address(focus.window, "AXDocument") == document,
              Access.read(button, "AXEnabled") as? Bool == true,
              NSEvent.pressedMouseButtons == 0,
              NSEvent.modifierFlags.intersection([.option, .command, .shift, .control]).isEmpty,
              now() < deadline else { throw Problem("stale") }
        try willPress()
        guard AXUIElementPerformAction(button, "AXPress" as CFString) == .success else { throw Problem("menuItem") }
    }
}
