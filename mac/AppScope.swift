import AppKit
import UniformTypeIdentifiers
import ApplicationServices

/// Local, single-session capability. Remote arguments are never interpreted as paths.
struct AppScope {
    struct Entry {
        let id: String
        let url: URL
        let names: Set<String>
        init?(_ selected: URL) {
            let path = selected.resolvingSymlinksInPath().standardizedFileURL
            guard path.isFileURL, path.pathExtension == "app", let bundle = Bundle(url: path),
                  let identifier = bundle.bundleIdentifier, identifier != Bundle.main.bundleIdentifier,
                  !Desktop.excluded.contains(identifier), bundle.executableURL != nil else { return nil }
            id = identifier; url = path
            var labels = [path.deletingPathExtension().lastPathComponent]
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                if let label = bundle.object(forInfoDictionaryKey: key) as? String { labels.append(label) }
            }
            let aliases = [["飞书", "feishu"], ["微信", "wechat"], ["计算器", "calculator"], ["文本编辑", "textedit"],
                           ["google chrome", "chrome", "谷歌浏览器"], ["safari", "safari浏览器"], ["microsoft edge", "edge"]]
            var keys = Set(labels.map { $0.lowercased() })
            for group in aliases where !keys.isDisjoint(with: group) { keys.formUnion(group) }
            names = keys
        }
        func matches(_ app: NSRunningApplication) -> Bool {
            app.bundleIdentifier == id && app.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == url && !app.isTerminated
        }
    }
    var entries: [Entry] = []
    var quick = false
    var closeTabs = false

    @MainActor static func choose(clicks: Bool) -> AppScope? {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.applicationBundle]
        picker.directoryURL = URL(fileURLWithPath: "/Applications")
        picker.allowsMultipleSelection = true
        picker.treatsFilePackagesAsDirectories = false
        picker.message = "整个主屏（包括其他可见窗口）将共享。仅所选应用可免确认启动、切换、最小化和恢复。启用屏幕操作后可跨应用逐步执行（每项最多 8 步 / 90 秒），普通鼠标操作逐步确认。填写空白框会本地核对内容，搜索可能即时联网。只选可信应用。"
        picker.prompt = "授权并开始共享"
        let option = NSButton(checkboxWithTitle: "免确认返回、前进及切换侧栏", target: nil, action: nil)
        let tabs = NSButton(checkboxWithTitle: "免确认关闭前台浏览器标签（可能丢失网页进度）", target: nil, action: nil)
        let options = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 56))
        for (i, box) in [option, tabs].enumerated() {
            box.state = .off; box.frame = NSRect(x: 0, y: 28 - CGFloat(i) * 26, width: 380, height: 24)
            options.addSubview(box)
        }
        if clicks { picker.accessoryView = options; picker.isAccessoryViewDisclosed = true }
        guard picker.runModal() == .OK else { return nil }
        let selected = picker.urls.compactMap { Entry($0) }
        guard !selected.isEmpty, selected.count == picker.urls.count else { return nil }
        return AppScope(entries: selected, quick: clicks && option.state == .on, closeTabs: clicks && tabs.state == .on)
    }

    static func simpleButton(_ role: String, _ label: String, _ target: String) -> Bool {
        let key = label.lowercased()
        return role == "AXButton" && ["返回", "后退", "前进", "显示侧栏", "隐藏侧栏", "back", "forward", "show sidebar", "hide sidebar"].contains(key)
            && [key, key + "按钮", "点击" + key, "点击" + key + "按钮"].contains(target.lowercased())
    }
    @MainActor func allows(_ control: ClickGuard.Control, pid: pid_t, target: String) -> Bool {
        guard quick, Self.simpleButton(control.role, control.label, target),
              let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier == pid else { return false }
        return entries.contains { $0.matches(app) }
    }

    static let commands = ["open_app": "打开", "switch_app": "切换到", "minimize_window": "最小化", "restore_window": "恢复"]

    func resolve(_ name: String) throws -> Entry {
        let matches = entries.filter { $0.names.contains(name.lowercased()) }
        guard matches.count == 1, let entry = matches.first else { throw Problem("appScope") }
        return entry
    }

    @MainActor func perform(_ action: String, app name: String, deadline: TimeInterval) async -> String {
        guard Self.commands[action] != nil, let entry = try? resolve(name),
              !Task.isCancelled, now() < deadline else { return "rejected" }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: entry.id)
        if action == "open_app", running.isEmpty {
            guard Entry(entry.url)?.id == entry.id else { return "rejected" }
            do {
                let launched = try await NSWorkspace.shared.openApplication(at: entry.url, configuration: NSWorkspace.OpenConfiguration())
                return entry.matches(launched) ? "posted" : "unavailable"
            } catch { return "unavailable" }
        }
        guard running.count == 1, let app = running.first, entry.matches(app) else { return "unavailable" }
        let activating = action == "switch_app" || action == "open_app"
        if activating {
            if app.isHidden { _ = app.unhide() }
            guard !Task.isCancelled, now() < deadline else { return "timeout" }
            // Activating a process alone may leave its only window in the Dock.
            let root = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.15)
            if AXIsProcessTrusted(), let items = Access.read(root, "AXWindows") as? [AXUIElement],
               items.count == 1, let window = items.first,
               Access.read(window, "AXSubrole") as? String == "AXStandardWindow",
               Access.read(window, "AXMinimized") as? Bool == true {
                return await perform("restore_window", app: name, deadline: deadline)
            }
            guard !Task.isCancelled, now() < deadline, entry.matches(app) else { return "timeout" }
            return app.isActive || app.activate(options: []) ? "posted" : "unavailable"
        }
        guard ["minimize_window", "restore_window"].contains(action), AXIsProcessTrusted() else { return "unavailable" }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.3)
        func read(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
            return value
        }
        let minimize = action == "minimize_window"
        guard let windows = read(root, "AXWindows") as? [AXUIElement], windows.count <= 12 else { return "unavailable" }
        var eligible: [AXUIElement] = []
        for window in windows {
            await Task.yield()
            guard !Task.isCancelled, now() < deadline else { return "timeout" }
            AXUIElementSetMessagingTimeout(window, 0.15)
            guard let role = read(window, "AXSubrole") as? String else { return "unavailable" }
            if role != "AXStandardWindow" { continue }
            guard let state = read(window, "AXMinimized") as? Bool else { return "unavailable" }
            if state != minimize { eligible.append(window) }
        }
        guard eligible.count == 1, let window = eligible.first, entry.matches(app),
              read(window, "AXMinimized") as? Bool == !minimize,
              read(window, "AXModal") as? Bool != true,
              (read(window, "AXSheets") as? [AXUIElement] ?? []).isEmpty,
              !Task.isCancelled, now() < deadline else { return "unavailable" }
        let value: CFBoolean = minimize ? kCFBooleanTrue : kCFBooleanFalse
        guard AXUIElementSetAttributeValue(window, "AXMinimized" as CFString, value) == .success else { return "unavailable" }
        if !minimize, !Task.isCancelled, now() < deadline, entry.matches(app) {
            _ = app.activate(options: [])
            _ = AXUIElementPerformAction(window, "AXRaise" as CFString)
        }
        return "posted"
    }
}

/// Bind the next prediction to a single visible standard window. Never pass
/// window titles, AX objects, paths or process IDs to the remote model.
@MainActor struct DesktopFocus {
    let entry: AppScope.Entry
    let focus: FocusedWindow
    let surface: Surface
    let display: DisplayMap

    private let explicitWindow: Bool
    init(entry: AppScope.Entry, display: DisplayMap, choice: WindowChoice? = nil) throws {
        let front = try FocusedWindow()
        guard entry.matches(front.app) else { throw Problem("focus") }
        if let choice {
            guard CFEqual(front.window, choice.window), front.pid == choice.app.processIdentifier else { throw Problem("focus") }
            try choice.validate()
        }
        explicitWindow = choice != nil
        self.entry = entry; self.display = display; focus = front
        surface = try Desktop().foregroundSurface(on: display)
        try validate()
    }
    func validate() throws {
        try focus.validate()
        guard entry.matches(focus.app), surface.pid == focus.pid,
              try Desktop().foregroundSurface(on: display) == surface,
              Access.read(focus.window, "AXMinimized") as? Bool == false,
              let windows = Access.read(focus.root, "AXWindows") as? [AXUIElement], windows.count <= 12
        else { throw Problem("focus") }
        var count = 0
        for item in windows {
            AXUIElementSetMessagingTimeout(item, 0.08)
            guard let role = Access.read(item, "AXSubrole") as? String else { throw Problem("focus") }
            if role == "AXStandardWindow" { count += 1 }
        }
        guard (count == 1 || (explicitWindow && count > 0)),
              Access.read(focus.window, "AXSubrole") as? String == "AXStandardWindow",
              windows.contains(where: { CFEqual($0, focus.window) }) else { throw Problem("windowChoice") }
    }
    func stableSamples(in viewport: CGRect) -> [Spot] {
        let area = surface.frame.intersection(viewport).insetBy(dx: 52, dy: 52)
        guard !area.isNull, !area.isEmpty else { return [] }
        let desk = Desktop()
        var samples: [Spot] = []
        for x in [area.minX, area.midX, area.maxX] {
            for y in [area.minY, area.midY, area.maxY] {
                guard let spot = Spot(Int(((x - viewport.minX) * 1000 / viewport.width).rounded()),
                                      Int(((y - viewport.minY) * 1000 / viewport.height).rounded())) else { continue }
                let p = spot.quartz(viewport)
                let patch = CGRect(x: p.x - 50, y: p.y - 50, width: 100, height: 100)
                if (try? desk.uncovered(patch)) == surface { samples.append(spot) }
            }
        }
        return samples
    }
    static func wait(for entry: AppScope.Entry, on display: DisplayMap, until deadline: TimeInterval,
                     choice: WindowChoice? = nil) async throws -> Self {
        var reason = "focus"
        while now() < deadline {
            try Task.checkCancellation()
            do {
                let layout = try DisplayMap.primary()
                guard display.sameGeometry(as: layout) else { throw Problem("display") }
                let front = try Self(entry: entry, display: layout, choice: choice)
                try await Task.sleep(nanoseconds: 220_000_000)
                try front.validate()
                if try DisplayMap.primary() == layout, now() < deadline { return front }
            } catch is CancellationError { throw CancellationError() }
            catch { reason = problemCode(error) == "windowChoice" ? "windowChoice" : "focus" }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        throw Problem(reason)
    }
}
