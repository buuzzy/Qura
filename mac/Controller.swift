import AppKit

/// AppKit, permissions, media and action decisions stay in this process. A new
/// epoch fences off work already in either direction of the child process pipes.
@MainActor final class Controller: NSObject, NSApplicationDelegate {
    private let pipe = CorePipe()
    private let link = LiveLink()
    private let audio = VoiceIO()
    private let locator = Locator()
    private let shortcut = StopShortcut()
    private var picker: RegionPicker?
    private lazy var bar = Bar()
    private var status: NSStatusItem?
    private var prefs = Preferences.load()
    private var consented: Preferences?
    private var phase = Bar.Phase.idle
    private var epoch = 0
    private var liveSince: Int?
    private var ready = false
    private var source: ScreenSource?
    private var launchWatch: Task<Void, Never>?
    private var handshake: Task<Void, Never>?
    private var frames: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var hideText: Task<Void, Never>?
    private var lastInput: TimeInterval = 0
    private var lastFrame: TimeInterval = 0
    private var lastMeter: TimeInterval = 0
    @objc private func history() { if !locator.busy { bar.answers.open() } }
    private var defaultLine: String {
        let mode = prefs.allowClick ? "需确认" : "预览"
        guard ready else { return "核心未就绪" }
        if phase == .idle { return UserDefaults.standard.data(forKey: "models.v1") == nil ? "点麦克风开始设置" : "随时开始 · \(mode)" }
        if source == nil { return "正在连接…" }
        if source?.page != nil { return "框选网页 · 任务确认" }
        if !locator.scope.entries.isEmpty {
            if locator.scope.closeTabs { return "共享中 · 关标签免确认" }
            return locator.scope.quick ? "共享中 · 导航免确认" : "共享中 · 应用已授权"
        }
        return "主屏和麦克风 · \(mode)"
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        bar.onLive = { [weak self] in
            Trace.log("user.action", ["name": "mic"])
            self?.toggleLive()
        }
        bar.onMenu = { [weak self] button in self?.openMenu(button) }
        bar.onProbe = { [weak self] in self?.probe() }
        bar.onCancel = { [weak self] in self?.cancel() }
        locator.send = { [weak self] packet in
            guard let self else { return }
            if packet["frame"] != nil {
                guard self.phase == .live, self.source != nil else { return }
                self.lastFrame = now()
            }
            self.send(packet)
        }
        locator.activity = { [weak self] event in
            var fields: [String: Any] = ["action": event.action, "stage": event.stage.rawValue]
            if let step = event.step { fields["step"] = step }
            Trace.log("activity", fields)
            self?.bar.activity.append(event)
        }
        locator.avoid = { [weak self] area in self?.bar.activity.avoid(area) }
        locator.stopSharing = { [weak self] in self?.halt($0) }
        locator.cancelTask = { [weak self] reason, stage in self?.cancelOperation(reason, stage: stage) }
        locator.notice = { [weak self] in self?.message($0) }
        locator.dismiss = { [weak self] in
            guard let self else { return }
            if self.phase == .idle { self.shortcut.remove() }
            self.restore()
        }
        locator.show = { [weak self] title, text, consent in
            guard let self else { return }
            Trace.log("prompt", ["title": title, "detail": String(text.prefix(240)), "needsConsent": consent != nil])
            self.hideText?.cancel()
            self.bar.render(self.phase, title, detail: text, busy: true, consent: consent)
        }
        pipe.receive = { [weak self] packet in self?.event(packet) }
        pipe.ended = { [weak self] in self?.coreFailed($0) }
        link.receive = { [weak self] packet in
            guard let self, self.phase != .idle else { return }
            let payload = LiveLink.corePayload(packet)
            // A terminal error must stop sharing even if an interruption would
            // invalidate the corresponding Python reply before it is read.
            if payload["type"] as? String == "error" {
                let code = (payload["error"] as? Packet)?["code"] as? String ?? ""
                self.halt(Problem(code.isEmpty ? "protocol" : "http" + code).label)
                return
            }
            if payload["goAway"] != nil {
                self.halt(Problem("expired").label)
                return
            }
            // Stop output immediately; the ordered core will also revoke the job
            // and decide whether a provider needs a cancellation response.
            if self.phase == .live, let ids = (packet["toolCallCancellation"] as? Packet)?["ids"] as? [String] {
                self.locator.revoke(ids)
            }
            if self.phase == .live, let id = LiveLink.cancelledResponse(packet) {
                self.locator.revoke(response: id)
            }
            if self.phase == .live, LiveLink.interrupts(packet) {
                self.epoch &+= 1
                self.link.discardBufferedNonAudio()
                self.audio.interrupt()
                self.bar.answers.hide()
                self.locator.recordStop(.interrupted)
                self.locator.reset()
                self.restore()
            }
            self.send(["type": "remote", "payload": payload])
        }
        link.ended = { [weak self] in self?.halt(Problem($0).label) }
        audio.onInput = { [weak self] data, level in
            guard let self, self.phase == .live else { return }
            self.lastInput = now()
            if self.lastInput - self.lastMeter >= 0.05 {
                self.bar.setMeter(level); self.lastMeter = self.lastInput
            }
            self.send(["type": "mic", "data": data])
        }
        audio.failed = { [weak self] in self?.halt(Problem($0).label) }
        installMenus()
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(self, selector: #selector(pauseForPrivacy(_:)), name: name, object: nil)
        }
        workspace.addObserver(self, selector: #selector(spaceChanged(_:)),
                              name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(displayChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(pauseForPrivacy(_:)),
            name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        reloadCore()
    }
    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        launchWatch?.cancel(); ready = false
        halt(); pipe.stop()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        bar.home(); return true
    }
    @objc private func pauseForPrivacy(_ notification: Notification) {
        consented = nil
        halt("已停止共享")
    }
    @objc private func spaceChanged(_ notification: Notification) {
        if picker != nil || source?.page != nil { halt(Problem("pageChanged").label) }
        else if locator.busy && !locator.switchingSpace { cancel() }
    }
    @objc private func displayChanged(_ notification: Notification) {
        if phase == .live, let source, source.page == nil,
           let current = try? DisplayMap.primary(), source.map.sameGeometry(as: current) {
            if locator.busy && !locator.switchingSpace { cancel() }
            return
        }
        if phase != .idle || locator.busy || picker != nil { halt(Problem("display").label) }
        bar.home()
    }
    private func send(_ packet: Packet) {
        if let type = packet["type"] as? String {
            switch type {
            case "finish":
                var fields: [String: Any] = ["id": packet["id"] ?? "", "status": packet["status"] ?? ""]
                if let observation = packet["observation"] as? String { fields["observation"] = observation }
                Trace.log("ui.finish", fields)
            case "open":
                Trace.log("session.open", ["model": packet["model"] ?? "",
                                            "page": packet["page"] ?? false,
                                            "desktop": packet["desktop"] ?? false])
            case "cancel":
                Trace.log("user.cancel", [:])
            case "close":
                Trace.log("session.close", [:])
            default: break
            }
        }
        if ready { pipe.send(packet, epoch: epoch) }
    }
    private func coreFailed(_ code: String) {
        launchWatch?.cancel(); ready = false
        pipe.stop(); halt(Problem(code).label)
    }
    @objc private func reloadCore() {
        ready = false; launchWatch?.cancel(); halt()
        bar.render(.idle, "加载核心…")
        do {
            try pipe.start()
            launchWatch = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 6_000_000_000) } catch { return }
                if let self, !self.ready { self.coreFailed("core") }
            }
        } catch { coreFailed("core") }
    }
    private func restore() {
        hideText?.cancel(); hideText = nil
        if locator.busy { return }
        bar.render(phase, defaultLine)
    }
    private func message(_ text: String, duration: TimeInterval = 5) {
        Trace.log("notice", ["text": text])
        guard !locator.busy else { return }
        if phase == .idle { shortcut.remove() }
        hideText?.cancel()
        bar.render(phase, defaultLine, detail: text)
        hideText = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(max(0, duration) * 1_000_000_000)) }
            catch { return }
            guard let self, !self.locator.busy else { return }
            self.bar.render(self.phase, self.defaultLine)
        }
    }
    private func halt(_ label: String? = nil) {
        Trace.log("session.halt", ["reason": label ?? "reset", "phase": "\(phase)"])
        epoch &+= 1
        picker?.dismiss(); picker = nil; shortcut.remove()
        phase = .idle; liveSince = nil
        handshake?.cancel(); handshake = nil
        frames?.cancel(); frames = nil
        watchdog?.cancel(); watchdog = nil
        hideText?.cancel(); hideText = nil
        source = nil; bar.activity.clear(); bar.answers.clear(); lastInput = 0; lastFrame = 0
        locator.resetSession(); link.close(); audio.stop()
        send(["type": "close"])
        bar.setMeter(0); bar.render(.idle, defaultLine)
        status?.button?.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "Qura")
        status?.button?.toolTip = "Qura · 未共享"
        if let label { message(label) }
    }
    @objc private func cancel() {
        cancelOperation(locator.alreadyPosted ? "已停止后续操作，已发出的操作无法撤回" : "已取消当前操作")
    }
    private func cancelOperation(_ reason: String, stage: ActivityEvent.Stage = .cancelled) {
        Trace.log("user.cancel", ["reason": reason, "stage": stage.rawValue])
        guard locator.busy else { return }
        locator.recordStop(stage)
        epoch &+= 1
        link.discardBufferedNonAudio()
        locator.reset(); send(["type": "cancel"])
        audio.interrupt(); bar.answers.hide()
        message(reason, duration: 3)
    }

    @objc private func authorizeApps() {
        let stamp = epoch
        guard phase == .idle, !locator.busy, ready else { return }
        if prefs.allowClick {
            do { try ClickGuard.checkAccess() }
            catch { message(Problem(problemCode(error)).label); return }
        }
        guard let scope = AppScope.choose(clicks: prefs.allowClick), epoch == stamp else { return }
        start(scope)
    }
    @objc private func selectPage() {
        guard ready, phase == .idle, picker == nil, !locator.busy else { return }
        guard prefs.allowClick else { message(Problem("enableActions").label); return }
        let stamp = epoch
        do {
            try ClickGuard.checkAccess()
            let focus = try FocusedWindow()
            let display = try DisplayMap.primary()
            guard FrontAction.browsers.contains(focus.app.bundleIdentifier ?? "") else { throw Problem("scope") }
            guard Dialogs.pageConsent(prefs), epoch == stamp else { return }
            let selection = RegionPicker(display: display)
            picker = selection
            selection.begin { [weak self, weak selection] area in
                guard let self, let selection, self.picker === selection, self.epoch == stamp else { return }
                self.picker = nil
                guard let area else { self.restore(); return }
                do {
                    try focus.validate()
                    let page = try PageScope(area: area, display: display, pid: focus.pid)
                    self.start(AppScope(), page: page)
                } catch { self.message(Problem(problemCode(error)).label) }
            }
        } catch { message(Problem(problemCode(error)).label) }
    }
    @objc private func toggleLive() { start(AppScope()) }
    private func start(_ scope: AppScope, page: PageScope? = nil) {
        if phase != .idle { halt("已停止共享"); return }
        if UserDefaults.standard.data(forKey: "models.v1") == nil {
            switch Dialogs.welcome() {
            case .alertFirstButtonReturn: previewAnswers()
            case .alertSecondButtonReturn: settings()
            default: break
            }
            return
        }
        halt()
        guard ready else { message(Problem("notReady").label); return }
        let mode = page != nil ? "page" : (prefs.allowClick && !scope.entries.isEmpty ? "desktop" : "plain")
        Trace.log("session.start", ["mode": mode, "model": prefs.live,
                                     "apps": scope.entries.map { $0.url.lastPathComponent },
                                     "quick": scope.quick, "closeTabs": scope.closeTabs])
        do {
            if page == nil && consented != prefs {
                let prior = epoch
                let answer = Dialogs.consent(prefs)
                Trace.log("user.consent", ["approved": answer.approved, "remember": answer.remember])
                guard answer.approved, epoch == prior else { return }
                if answer.remember { consented = prefs }
            }
            let beforeKeys = epoch
            let req = try LiveLink.endpoint(prefs)
            guard ready, epoch == beforeKeys else { return }
            if prefs.allowClick || !scope.entries.isEmpty {
                guard shortcut.install({ [weak self] in self?.halt("已紧急停止共享，已发出的操作无法撤回") })
                else { throw Problem("shortcut") }
            }
            locator.scope = scope
            phase = .connecting; bar.render(.connecting, prefs.liveTitle + " · 检查权限")
            let stamp = epoch
            handshake = Task { [weak self] in
                guard let self, self.epoch == stamp, !Task.isCancelled else { return }
                do {
                    try ScreenSource.requestPermission()
                    try Task.checkCancellation()
                    try await VoiceIO.requestPermission()
                    try Task.checkCancellation()
                    let screen = try await ScreenSource(page: page)
                    guard self.epoch == stamp, !Task.isCancelled else { return }
                    self.source = screen
                    self.bar.render(.connecting, self.prefs.liveTitle + " · 等待握手")
                    self.link.open(req)
                    self.send(["type": "open", "model": self.prefs.live, "page": page != nil,
                               "desktop": self.prefs.allowClick && !scope.entries.isEmpty && page == nil])
                    try await Task.sleep(nanoseconds: 18_000_000_000)
                    if self.epoch == stamp, self.phase == .connecting { self.halt(Problem("timeout").label) }
                } catch {
                    if self.epoch == stamp, !Task.isCancelled { self.halt(Problem(problemCode(error)).label) }
                }
            }
        } catch { message(Problem(problemCode(error)).label) }
    }
    private func online() {
        guard phase == .connecting, let screen = source else { return }
        handshake?.cancel(); handshake = nil
        do { try audio.start() } catch { halt(Problem(problemCode(error)).label); return }
        Trace.log("session.online", ["model": prefs.live])
        phase = .live; liveSince = epoch; lastInput = 0; lastFrame = 0
        bar.render(.live, defaultLine)
        let shared = screen.page == nil ? "正在共享主屏和麦克风" : "正在共享框选网页和麦克风"
        status?.button?.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: shared)
        status?.button?.toolTip = "Qura · 共享中，点按停止"
        let start = now()
        frames = Task { [weak self] in
            do {
                while let self, self.source === screen, !Task.isCancelled {
                    if self.lastInput == 0 {
                        try await Task.sleep(nanoseconds: 50_000_000)
                        continue
                    }
                    guard let ticket = screen.stream.ticket(at: now()) else {
                        try await Task.sleep(nanoseconds: 80_000_000)
                        continue
                    }
                    let frameEpoch = self.epoch
                    let still = try await screen.capture(detail: false)
                    let data = try await still.jpeg(detail: false)
                    guard self.source === screen, self.phase == .live, !Task.isCancelled else { return }
                    try screen.validate()
                    // A capture started before an action or interruption cannot overtake its feedback.
                    if frameEpoch == self.epoch, screen.stream.commit(ticket, at: now()) {
                        self.lastFrame = now()
                        self.send(["type": "frame", "data": data])
                    }
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                }
            } catch {
                if let self, self.source === screen, !Task.isCancelled { self.halt(Problem(problemCode(error)).label) }
            }
        }
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard let self, self.source === screen else { return }
                let t = now()
                if t - start >= 600 { self.halt("已到 10 分钟上限，停止共享"); return }
                if t - max(start, self.lastInput) > 5 { self.halt(Problem("microphone").label); return }
                // A reserved feedback frame temporarily replaces the periodic stream.
                let frameLimit: TimeInterval = screen.stream.isReserved ? 14 : 8
                if t - max(start, self.lastFrame) > frameLimit { self.halt(Problem("capture").label); return }
            }
        }
    }

    private func event(_ packet: Packet) {
        guard let type = packet["type"] as? String else { coreFailed("protocol"); return }
        if type == "ready" {
            guard !ready, packet["version"] as? Int == 1 else { coreFailed("protocol"); return }
            launchWatch?.cancel(); launchWatch = nil
            ready = true; send(prefs.packet); restore(); return
        }
        if type == "fault" && packet["epoch"] == nil { coreFailed("protocol"); return }
        guard ready, let packetEpoch = packet["epoch"] as? Int else { return }
        if packetEpoch != epoch {
            // Barge-in fences off prior actions and playback, not the microphone
            // packets containing the start of the user's interruption. Never
            // forward anything from before this particular live session.
            if phase == .live, let start = liveSince, packetEpoch >= start, packetEpoch < epoch {
                // A protocol fault terminates this codec. Do not keep recording
                // into a stopped codec just because a newer VAD event arrived.
                if type == "fault" { halt(Problem(packet["code"] as? String ?? "protocol").label) }
                else if type == "wire", let body = packet["payload"] as? Packet, LiveLink.isInput(body) {
                    link.send(body)
                }
            }
            return
        }
        traceEvent(type, packet)
        switch type {
        case "wire":
            if phase != .idle, let body = packet["payload"] as? Packet { link.send(body) }
        case "online": online()
        case "audio":
            if phase == .live, prefs.sound, let bytes = packet["data"] as? String {
                do { try audio.play(bytes) } catch { halt(Problem(problemCode(error)).label) }
            }
        case "caption":
            if phase == .live, let words = packet["text"] as? String {
                if let id = packet["reply"] as? Int, let delta = packet["delta"] as? String {
                    bar.answers.append(id, delta, show: !locator.busy)
                } else { message(words) }
            }
        case "interrupt", "dismiss":
            locator.recordStop(type == "interrupt" ? .interrupted : .cancelled)
            audio.interrupt(); bar.answers.hide(); locator.reset(); restore()
        case "clear":
            if let id = packet["id"] as? String { locator.clear(id) }
        case "native":
            guard phase == .live, let source else { return }
            locator.native(packet, prefs: prefs, sharing: source)
        case "page_ready":
            guard phase == .live, source != nil, let id = packet["id"] as? String else { return }
            locator.pageReady(id)
        case "page_end":
            if phase == .live { locator.pageEnd(completed: Spot.boolean(packet["completed"]) == true) }
        case "capture": locator.capture(packet, prefs: prefs, sharing: phase == .live ? source : nil)
        case "points": locator.points(packet)
        case "hint": locator.hint(packet["code"] as? String ?? "protocol")
        case "fault": halt(Problem(packet["code"] as? String ?? "protocol").label)
        default: coreFailed("protocol")
        }
    }

    private func traceEvent(_ type: String, _ packet: Packet) {
        switch type {
        case "capture":
            var fields: [String: Any] = ["id": packet["id"] ?? "", "action": packet["action"] ?? "",
                                          "target": packet["target"] ?? ""]
            if let origin = packet["origin"] as? String { fields["origin"] = origin }
            if let step = packet["step"] { fields["step"] = step }
            Trace.log("model.capture", fields)
        case "points":
            let rows = packet["rows"] as? [[String: Any]] ?? []
            var fields: [String: Any] = ["id": packet["id"] ?? "", "action": packet["action"] ?? "",
                                         "executable": packet["executable"] ?? false,
                                         "click": packet["click"] ?? false,
                                         "rows": rows.count,
                                         "codes": rows.compactMap { $0["code"] as? String }]
            if let layout = try? DisplayMap.primary() {
                fields["quartz"] = rows.compactMap { row -> [Int]? in
                    guard let spot = Spot(row: row) else { return nil }
                    let point = spot.quartz(layout.visible)
                    return [Int(point.x), Int(point.y)]
                }
            }
            fields["front"] = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
            Trace.log("model.points", fields)
        case "native":
            Trace.log("model.native", ["id": packet["id"] ?? "", "app": packet["app"] ?? "",
                                        "action": packet["action"] ?? "",
                                        "step": packet["step"] != nil])
        case "caption":
            Trace.log("model.caption", ["reply": packet["reply"] ?? 0, "delta": packet["delta"] ?? ""])
        case "hint":
            var fields: [String: Any] = ["code": packet["code"] ?? ""]
            if let why = packet["why"] as? String { fields["why"] = why }
            Trace.log("core.hint", fields)
        case "fault":
            Trace.log("core.fault", ["code": packet["code"] ?? ""])
        case "interrupt", "turn_cancelled":
            Trace.log("core.\(type)", [:])
        case "page_ready":
            Trace.log("core.page_ready", ["id": packet["id"] ?? ""])
        case "page_end":
            Trace.log("core.page_end", ["completed": packet["completed"] ?? false])
        case "clear":
            Trace.log("core.clear", ["id": packet["id"] ?? ""])
        default:
            break
        }
    }

    @objc private func probe() {
        Trace.log("user.action", ["name": "probe"])
        halt()
        guard ready else { message(Problem("notReady").label); return }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let targetApp = front == ProcessInfo.processInfo.processIdentifier ? nil : front
        let stamp = epoch
        guard var req = Dialogs.probe(prefs), ready, stamp == epoch else { return }
        req.front = targetApp
        guard !req.target.isEmpty, req.target.unicodeScalars.count <= 240,
              req.target.rangeOfCharacter(from: .newlines) == nil else { message(Problem("bad_target").label); return }
        if req.click && !shortcut.install({ [weak self] in self?.halt("已紧急停止") }) {
            message(Problem("shortcut").label); return
        }
        locator.probe(req)
    }
    @objc private func calibrate() {
        halt(); bar.home()
        do { try locator.calibrate() } catch { message(Problem(problemCode(error)).label) }
    }
    @objc private func previewAnswers() {
        guard phase == .idle, !locator.busy else { return }
        bar.answers.preview()
    }
    @objc private func settings() {
        halt(); consented = nil
        do {
            if let next = try Dialogs.simple(prefs) {
                prefs = next; send(prefs.packet); message("偏好已保存", duration: 2)
            }
        } catch { message(Problem(problemCode(error)).label) }
    }
    @objc private func custom() {
        halt(); consented = nil
        do {
            if let next = try Dialogs.settings(prefs) {
                prefs = next; send(prefs.packet); message("已保存设置", duration: 2)
            }
        } catch { message(Problem(problemCode(error)).label) }
    }
    @objc private func forget() {
        halt(); consented = nil
        do { if try Dialogs.forgetKey() { message("已移除本机密钥") } }
        catch { message(Problem(problemCode(error)).label) }
    }
    @objc private func requestAX() {
        halt()
        do { try ClickGuard.checkAccess(); message("辅助功能已授权") }
        catch { message(Problem(problemCode(error)).label) }
    }
    @objc private func activityMode(_ item: NSMenuItem) {
        guard let value = item.representedObject as? String, let mode = ActivityLog.Mode(rawValue: value) else { return }
        bar.activity.select(mode)
    }
    @objc private func home() { bar.home() }
    @objc private func quit() { NSApp.terminate(nil) }
    private func installMenus() {
        let root = NSMenu()
        let appMenu = NSMenu(title: "Qura"), edit = NSMenu(title: "编辑")
        for menu in [appMenu, edit] {
            let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
            root.addItem(item); item.submenu = menu
        }
        appMenu.addItem(withTitle: "退出 Qura", action: #selector(quit), keyEquivalent: "q").target = self
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = root
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self; item.button?.action = #selector(statusPressed(_:))
        status = item
    }
    @objc private func statusPressed(_ button: NSButton) {
        if phase != .idle { halt("已停止共享") } else { openMenu(button) }
    }
    private func openMenu(_ button: NSButton) {
        let menu = NSMenu(title: "Qura")
        menu.autoenablesItems = false
        func add(_ text: String, _ selector: Selector) {
            menu.addItem(withTitle: text, action: selector, keyEquivalent: "").target = self
        }
        let prefix = phase == .idle ? "" : "停止并"
        add(phase == .idle ? "开始实时共享…" : "停止共享", #selector(toggleLive))
        if phase == .idle && !locator.busy && picker == nil {
            add("整个主屏 · 选择授权应用…", #selector(authorizeApps))
            add("仅框选本地网页…", #selector(selectPage))
        }
        if locator.busy { add("取消操作", #selector(cancel)) }
        if phase == .live && !locator.busy { add("本次回答", #selector(history)) }
        let display = NSMenu(title: "操作记录")
        display.autoenablesItems = false
        menu.addItem(withTitle: display.title, action: nil, keyEquivalent: "").submenu = display
        for mode in ActivityLog.Mode.allCases {
            let item = display.addItem(withTitle: mode.title, action: #selector(activityMode(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = mode.rawValue
            item.state = bar.activity.mode == mode ? .on : .off
        }
        if phase == .idle { add("体验字幕演示", #selector(previewAnswers)) }
        add(prefix + "偏好设置…", #selector(settings))
        let tools = NSMenu(title: "高级与诊断")
        tools.autoenablesItems = false
        let parent = menu.addItem(withTitle: tools.title, action: nil, keyEquivalent: "")
        parent.submenu = tools
        for (title, action) in [(prefix + "模型与密钥…", #selector(custom)),
                                (prefix + "定位测试 / 同图对比…", #selector(probe)),
                                (prefix + "离线坐标自检", #selector(calibrate)),
                                (prefix + "申请辅助功能…", #selector(requestAX)),
                                (prefix + "移除本机密钥…", #selector(forget)),
                                (prefix + "重载核心", #selector(reloadCore)),
                                ("悬浮窗归位", #selector(home))] {
            tools.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        menu.addItem(.separator()); add("退出 Qura", #selector(quit))
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.isFlipped ? button.bounds.maxY + 4 : -4), in: button)
    }
}
