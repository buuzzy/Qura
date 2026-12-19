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
            labels.append(FileManager.default.displayName(atPath: path.path))
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                if let raw = bundle.infoDictionary?[key] as? String { labels.append(raw) }
            }
            names = Set(labels.map { $0.lowercased() }.filter { !$0.isEmpty })
        }
        func matches(_ app: NSRunningApplication) -> Bool {
            app.bundleIdentifier == id && app.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == url && !app.isTerminated
        }
    }
    var entries: [Entry] = []
    var quick = false
    var closeTabs = false
    // Only the microphone entry point opts into discovery. A picker scope never expands.
    var discover = false
    var temporary: Set<URL> = []
    // Only the current task review grants ordinary interaction. Remembering
    // the app or selecting quick navigation is not a grant for future tasks.
    private(set) var taskApps: [URL: String] = [:]
    mutating func approveTask(_ entry: Entry) {
        guard entries.contains(where: { $0.url == entry.url && $0.id == entry.id }) else { return }
        taskApps[entry.url] = entry.id
    }
    func allowsTask(_ entry: Entry) -> Bool {
        taskApps[entry.url] == entry.id && entries.contains(where: { $0.url == entry.url && $0.id == entry.id })
    }
    func allowsNavigation(_ entry: Entry) -> Bool {
        allowsTask(entry) || (quick && !discover && entries.contains(where: { $0.url == entry.url && $0.id == entry.id }))
    }
    mutating func endTask() {
        taskApps.removeAll()
        let expired = temporary
        entries.removeAll { expired.contains($0.url) }
        temporary.removeAll()
    }
    mutating func grant(_ entry: Entry, remember: Bool) {
        guard discover, !entries.contains(where: { $0.url == entry.url }) else { return }
        entries.append(entry)
        if !remember { temporary.insert(entry.url) }
    }
    @MainActor func candidate(_ name: String) throws -> Entry {
        let key = name.lowercased()
        if key == "当前", let front = NSWorkspace.shared.frontmostApplication, let url = front.bundleURL,
           let entry = Entry(url), entry.matches(front), discover || entries.contains(where: { $0.matches(front) }) {
            return entry
        }
        if !discover || entries.contains(where: { $0.names.contains(key) }) { return try resolve(name) }
        guard !key.isEmpty, !key.contains("/"), !key.contains(":"), key.count <= 64 else { throw Problem("appScope") }
        let roots = ["/System/Applications", "/System/Applications/Utilities", "/Applications", "/Applications/Utilities"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } + [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
        var urls = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap { $0.bundleURL }
        for root in roots {
            urls += (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        }
        var matches: [URL: Entry] = [:]
        for url in Set(urls) where url.pathExtension == "app" {
            guard let entry = Entry(url), entry.names.contains(key) else { continue }
            matches[entry.url] = entry
            if matches.count > 1 { throw Problem("ambiguousApp") }
        }
        guard let entry = matches.values.first else { throw Problem("missingApp") }
        return entry
    }

    @MainActor static func choose(clicks: Bool) -> AppScope? {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.applicationBundle]
        picker.directoryURL = URL(fileURLWithPath: "/Applications")
        picker.allowsMultipleSelection = true
        picker.treatsFilePackagesAsDirectories = false
        picker.message = "本次只允许操作所选应用，但仍会共享整个主屏和麦克风。所选应用可免确认启动、切换、最小化和恢复。请只选可信应用，停止共享后授权失效。"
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
    @MainActor static func taskGesture(_ action: PointerAction, role: String, label: String, target: String, native: Bool) -> Bool {
        if action.scroll != nil { return ["AXScrollArea", "AXWebArea", "AXList", "AXTable"].contains(role) }
        // An AX hit on a visual prediction must still name the predicted control.
        // Blank-field writes require the original AX match, not just a coordinate.
        guard native || action == .click || action == .hover else { return false }
        let item = NativeTarget.Item(role, label, search: action == .search)
        guard (try? NativeTarget.resolve([item], target: target, action: action)) == 0 else { return false }
        if action == .click {
            let effects = #"保存|覆盖|替换|导出|上传|分享|关闭|退出|重置|丢弃|清除|确认|确定|\b(save|overwrite|replace|export|upload|share|close|quit|reset|discard|clear|confirm|ok)\b"#
            return label.precomposedStringWithCompatibilityMapping.range(of: effects, options: [.regularExpression, .caseInsensitive]) == nil
        }
        return action == .hover || action.isField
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
    private(set) var surface: Surface
    let display: DisplayMap

    // Preserve the original AX object and explicit-window selection policy.
    // Only a read-only observation may adopt the new geometry.
    func updatingGeometry(to latest: Surface) throws -> Self {
        guard surface.sameWindow(as: latest) else { throw Problem("focus") }
        var copy = self
        copy.surface = latest
        try copy.validate()
        return copy
    }

    private(set) var background = false
    func latestSurface() throws -> Surface {
        try focus.validate(background: background)
        let desk = Desktop()
        if background { return try desk.uniqueSurface(pid: focus.pid, on: display) }
        return try desk.foregroundSurface(on: display)
    }
    init(background entry: AppScope.Entry, display: DisplayMap) throws {
        let pinned = try FocusedWindow(background: entry)
        self.entry = entry; self.display = display; focus = pinned
        explicitWindow = false; background = true
        surface = try Desktop().uniqueSurface(pid: pinned.pid, on: display)
        try validate()
    }
    private let explicitWindow: Bool
    init(entry: AppScope.Entry, display: DisplayMap, choice: WindowChoice? = nil, current: FocusedWindow? = nil) throws {
        let front = try FocusedWindow()
        guard entry.matches(front.app) else { throw Problem("focus") }
        if let choice {
            guard CFEqual(front.window, choice.window), front.pid == choice.app.processIdentifier else { throw Problem("focus") }
            try choice.validate()
        }
        if let current {
            try current.validate()
            guard choice == nil, current.pid == front.pid, CFEqual(current.window, front.window) else { throw Problem("focus") }
        }
        explicitWindow = choice != nil || current != nil
        self.entry = entry; self.display = display; focus = front
        surface = try Desktop().foregroundSurface(on: display)
        try validate()
    }
    func validate() throws {
        guard entry.matches(focus.app), surface.pid == focus.pid,
              try latestSurface() == surface,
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
                if background || (try? desk.uncovered(patch)) == surface { samples.append(spot) }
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
        if let app = NSWorkspace.shared.frontmostApplication, entry.matches(app) {
            let root = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.12)
            if let window = Access.element(root, "AXFocusedWindow"),
               Access.read(window, "AXModal") as? Bool == true ||
               ["AXDialog", "AXSystemDialog"].contains(Access.read(window, "AXSubrole") as? String ?? "") ||
               !(Access.read(window, "AXSheets") as? [AXUIElement] ?? []).isEmpty {
                throw Problem("startupPanel")
            }
        }
        throw Problem(reason)
    }
}
