import AppKit

/// AppKit, permissions, media and action decisions stay in this process. A new
/// epoch fences off work already in either direction of the child process pipes.
@MainActor final class Controller: NSObject, NSApplicationDelegate {
    private let pipe = CorePipe()
    private let link = LiveLink()
    private let audio = VoiceIO()
    private let locator = Locator()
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
    private var lastCaption = ""
    private var captionAt: TimeInterval = 0
    private var defaultLine: String {
        let mode = prefs.allowClick ? "需确认" : "预览"
        return ready ? "\(prefs.liveTitle) · \(prefs.primaryTitle) · \(mode)" : "核心未就绪"
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        bar.onLive = { [weak self] in self?.toggleLive() }
        bar.onMenu = { [weak self] button in self?.openMenu(button) }
        bar.onProbe = { [weak self] in self?.probe() }
        bar.onCancel = { [weak self] in self?.cancel() }
        locator.send = { [weak self] in self?.send($0) }
        locator.notice = { [weak self] in self?.message($0) }
        locator.dismiss = { [weak self] in self?.restore() }
        locator.show = { [weak self] title, text, consent in
            guard let self else { return }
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
                self.lastCaption = ""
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
        if locator.busy { cancel() }
    }
    @objc private func displayChanged(_ notification: Notification) {
        if phase != .idle || locator.busy { halt(Problem("display").label) }
        bar.home()
    }
    private func send(_ packet: Packet) {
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
        if phase == .live && now() - captionAt < 4 && !lastCaption.isEmpty {
            message(lastCaption, duration: 4 - (now() - captionAt))
        } else { bar.render(phase, defaultLine) }
    }
    private func message(_ text: String, duration: TimeInterval = 5) {
        guard !locator.busy else { return }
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
        epoch &+= 1
        phase = .idle; liveSince = nil
        handshake?.cancel(); handshake = nil
        frames?.cancel(); frames = nil
        watchdog?.cancel(); watchdog = nil
        hideText?.cancel(); hideText = nil
        source = nil; lastCaption = ""; lastInput = 0; lastFrame = 0
        locator.resetSession(); link.close(); audio.stop()
        send(["type": "close"])
        bar.setMeter(0); bar.render(.idle, defaultLine)
        status?.button?.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "Qura")
        status?.button?.toolTip = "Qura · 未共享"
        if let label { message(label) }
    }
    @objc private func cancel() {
        guard locator.busy else { return }
        epoch &+= 1
        link.discardBufferedNonAudio()
        locator.reset(); send(["type": "cancel"])
        audio.interrupt(); lastCaption = ""
        message("已取消定位", duration: 1.4)
    }

    @objc private func toggleLive() {
        if phase != .idle { halt("已停止共享"); return }
        halt()
        guard ready else { message(Problem("notReady").label); return }
        do {
            if consented != prefs {
                let prior = epoch
                let answer = Dialogs.consent(prefs)
                guard answer.approved, epoch == prior else { return }
                if answer.remember { consented = prefs }
            }
            let beforeKeys = epoch
            let req = try LiveLink.endpoint(prefs)
            guard ready, epoch == beforeKeys else { return }
            phase = .connecting; bar.render(.connecting, prefs.liveTitle + " · 检查权限")
            let stamp = epoch
            handshake = Task { [weak self] in
                guard let self, self.epoch == stamp, !Task.isCancelled else { return }
                do {
                    try ScreenSource.requestPermission()
                    try Task.checkCancellation()
                    try await VoiceIO.requestPermission()
                    try Task.checkCancellation()
                    let screen = try await ScreenSource()
                    guard self.epoch == stamp, !Task.isCancelled else { return }
                    self.source = screen
                    self.bar.render(.connecting, self.prefs.liveTitle + " · 等待握手")
                    self.link.open(req)
                    self.send(["type": "open", "model": self.prefs.live])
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
        phase = .live; liveSince = epoch; lastInput = 0; lastFrame = 0
        bar.render(.live, defaultLine)
        status?.button?.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: "正在共享主屏和麦克风")
        status?.button?.toolTip = "Qura · 共享中，点按停止"
        let start = now()
        frames = Task { [weak self] in
            do {
                while let self, self.source === screen, !Task.isCancelled {
                    if self.lastInput == 0 {
                        try await Task.sleep(nanoseconds: 50_000_000)
                        continue
                    }
                    let frameEpoch = self.epoch
                    let still = try await screen.capture(detail: false)
                    let data = try await still.jpeg(detail: false)
                    guard self.source === screen, self.phase == .live, !Task.isCancelled else { return }
                    // A capture started before barge-in must not be relabelled as a new frame.
                    if frameEpoch == self.epoch {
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
                if t - max(start, self.lastFrame) > 8 { self.halt(Problem("capture").label); return }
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
                lastCaption = String(words.replacingOccurrences(of: "\n", with: " ").suffix(40))
                captionAt = now(); message(lastCaption, duration: 4)
            }
        case "interrupt", "dismiss":
            audio.interrupt(); lastCaption = ""; locator.reset(); restore()
        case "clear":
            if let id = packet["id"] as? String { locator.clear(id) }
        case "capture": locator.capture(packet, prefs: prefs, sharing: phase == .live ? source : nil)
        case "points": locator.points(packet)
        case "hint": locator.hint(packet["code"] as? String ?? "protocol")
        case "fault": halt(Problem(packet["code"] as? String ?? "protocol").label)
        default: coreFailed("protocol")
        }
    }

    @objc private func probe() {
        halt()
        guard ready else { message(Problem("notReady").label); return }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let targetApp = front == ProcessInfo.processInfo.processIdentifier ? nil : front
        let stamp = epoch
        guard var req = Dialogs.probe(prefs), ready, stamp == epoch else { return }
        req.front = targetApp
        guard !req.target.isEmpty, req.target.unicodeScalars.count <= 240,
              req.target.rangeOfCharacter(from: .newlines) == nil else { message(Problem("bad_target").label); return }
        locator.probe(req)
    }
    @objc private func calibrate() {
        halt(); bar.home()
        do { try locator.calibrate() } catch { message(Problem(problemCode(error)).label) }
    }
    @objc private func settings() {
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
        if locator.busy { add("取消定位", #selector(cancel)) }
        add(prefix + "定位测试 / 同图对比…", #selector(probe))
        add(prefix + "离线坐标自检", #selector(calibrate))
        menu.addItem(.separator())
        add(prefix + "打开设置…", #selector(settings))
        add(prefix + "申请辅助功能…", #selector(requestAX))
        add(prefix + "移除本机密钥…", #selector(forget))
        add(prefix + "重载核心", #selector(reloadCore))
        add("悬浮窗归位", #selector(home))
        menu.addItem(.separator()); add("退出 Qura", #selector(quit))
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.isFlipped ? button.bounds.maxY + 4 : -4), in: button)
    }
}
