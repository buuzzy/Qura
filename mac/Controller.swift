import AppKit

/// AppKit, permissions, media and action decisions stay in this process. A new
/// epoch fences off work already in either direction of the child process pipes.
@MainActor final class Controller: NSObject, NSApplicationDelegate {
    private let pipe = CorePipe()
    private let link = LiveLink()
    private let audio = VoiceIO()
    private let locator = Locator()
    private let runner = TaskRunner()
    private let shortcut = StopShortcut()
    private var picker: RegionPicker?
    private lazy var bar = Bar()
    private var status: NSStatusItem?
    private var prefs = Preferences.load()
    private var visual: VisualConnection?
    private var groundingPacket: Packet { prefs.groundingPacket(visual) }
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
    // Audio is a side channel for the live operator. When the route breaks we
    // stay silent for the rest of the session instead of dropping the task.
    private var muted = false
    // Repeat guard: an action that already failed or changed nothing is refused
    // when the model asks for it again, so a stuck step cannot loop forever.
    private var opRepeats: [String: Int] = [:]
    // Doubt about the last real step. While it stands, a `completed` claim is
    // refused: the model must first make a step that actually takes effect.
    private var opDoubt: String?
    private var opLastReal = ""
    // Realtime operator: actions run one at a time, executed locally by
    // TaskRunner.act while the live model keeps watching the shared screen. A
    // streamed turn may queue several actions; the queue stops at the first
    // miss or window switch. A real user's mouse/keyboard takes over at once.
    private struct PendingAct {
        let id: String
        let action: String
        let target: String
        let nth: Int?
        let command: Command
    }
    private var liveCall: String?
    private var thinkCall: String?
    private var operatorActive = false
    private var operatorWork: Task<Void, Never>?
    private var operatorWatch: Task<Void, Never>?
    private var opQueue: [PendingAct] = []
    private var opBaseline = ""
    private var opLastDigest = ""
    private var takeoverWatch: Any?
    private var lastOpTick: TimeInterval = 0
    private var lastShot: TimeInterval = 0
    private var nudgeStreak = 0
    private var operatorStep = 0
    private var chat: ChatConnection?
    private var chatHTTP: Task<Void, Never>?
    private var chatActions = false
    private var chatPending = false
    // Opt-in local test driver (QURA_AUTOMATION=1): starts a desktop session
    // and accepts typed requests on stdin so an end-to-end run can be repeated
    // without a person speaking into the microphone.
    private let automation = ProcessInfo.processInfo.environment["QURA_AUTOMATION"] == "1"
    private var autoBuffer = ""
    // Untagged live responses can arrive after cancellation. After a manual
    // takeover this connection may answer, but cannot start a new action.
    private var userInControl = false
    @objc private func history() { if !locator.busy { bar.answers.open() } }
    @objc private func hideArtwork() { locator.hideArtwork() }
    private var defaultLine: String {
        if chat != nil {
            if userInControl { return chatPending ? "仅文字 · 等待回复…" : "你已接管 · 仅文字问答" }
            if phase == .connecting { return "正在测试模型…" }
            if chatPending { return "正在等待模型回复…" }
            return chatActions ? (chat?.vision == true ? "文字 · 任务画面与控件" : "文字 · 仅发送控件状态") : "文字 · 未共享屏幕或声音"
        }
        let mode = prefs.allowClick ? "按需授权" : "预览"
        guard ready else { return "核心未就绪" }
        if userInControl { return source?.page == nil ? "主屏和麦克风 · 仅对话" : "框选网页和麦克风 · 仅对话" }
        if phase == .idle { return Preferences.configured() == nil ? "点麦克风连接服务" : "随时开始 · \(mode)" }
        if source == nil { return "正在连接…" }
        if source?.page != nil { return "框选网页 · 任务确认" }
        if !locator.scope.entries.isEmpty {
            if locator.scope.closeTabs { return "共享中 · 关标签免确认" }
            return locator.scope.quick ? "共享中 · 导航免确认" : "共享中 · 应用已授权"
        }
        return "主屏和麦克风 · \(mode)"
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Trace.log("app.launch", ["trace": Trace.enabled])
        Trace.begin(["trace": Trace.enabled, "full": Trace.full,
                     "session": Trace.session?.lastPathComponent ?? "",
                     "live": prefs.live, "protocol": prefs.liveProtocol.rawValue,
                     "primary": prefs.primaryModel, "region": prefs.region,
                     "allowClick": prefs.allowClick, "sound": prefs.sound])
        bar.onLive = { [weak self] in
            Trace.log("user.action", ["name": "mic"])
            self?.toggleLive()
        }
        bar.onMenu = { [weak self] button in self?.openMenu(button) }
        bar.onSettings = { [weak self] in self?.settings() }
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
            var fields: [String: Any] = ["stage": event.stage.rawValue]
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
            Trace.log("prompt", ["title": title, "detail": String(text.prefix(200)), "needsConsent": consent != nil])
            self.hideText?.cancel()
            self.bar.render(self.phase, title, detail: text, busy: true, consent: consent)
        }
        runner.onUpdate = { [weak self] text in
            guard let self, self.phase == .live else { return }
            Trace.log("task.update", ["text": String(text.prefix(60))])
            self.bar.render(self.phase, "正在执行任务", detail: text, busy: true)
        }
        runner.onFinish = { [weak self] id, status, summary in
            guard let self else { return }
            Trace.log("task.done", ["id": id, "status": status, "summary": String(summary.prefix(80))])
            guard self.phase == .live else { return }
            self.send(["type": "task_done", "id": id, "status": status, "summary": String(summary.prefix(120))])
            self.restore()
            self.message(status == "completed" ? "任务完成：" + summary : "任务未完成：" + summary, duration: 6)
        }
        pipe.receive = { [weak self] packet in self?.event(packet) }
        pipe.ended = { [weak self] in self?.coreFailed($0) }
        link.receive = { [weak self] packet in
            guard let self, self.chat == nil, self.phase != .idle else { return }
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
            var envelope: Packet = ["type": "remote", "payload": payload]
            if self.phase == .live, LiveLink.interrupts(packet) {
                self.epoch &+= 1
                self.link.discardBufferedNonAudio()
                self.audio.interrupt()
                self.bar.answers.hide()
                if let checkpoint = self.locator.interrupt() { envelope["checkpoint"] = checkpoint }
                self.restore()
            }
            self.send(envelope)
        }
        link.ended = { [weak self] in self?.halt(Problem($0).label) }
        audio.onInput = { [weak self] data, level in
            guard let self, self.phase == .live, self.chat == nil else { return }
            self.lastInput = now()
            if self.lastInput - self.lastMeter >= 0.05 {
                self.bar.setMeter(level); self.lastMeter = self.lastInput
            }
            self.send(["type": "mic", "data": data])
        }
        audio.failed = { [weak self] in self?.degradeAudio($0) }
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
        if automation {
            consented = prefs
            listenAutomation()
        }
        reloadCore()
    }
    private func listenAutomation() {
        FileHandle.standardInput.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            guard let text = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in self?.receiveAutomation(text) }
        }
        Trace.log("auto.ready", [:])
    }
    private func receiveAutomation(_ chunk: String) {
        autoBuffer += chunk
        while let cut = autoBuffer.firstIndex(of: "\n") {
            let line = String(autoBuffer[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
            autoBuffer = String(autoBuffer[autoBuffer.index(after: cut)...])
            handleAutomation(line)
        }
    }
    private func handleAutomation(_ line: String) {
        guard !line.isEmpty else { return }
        Trace.log("auto.command", ["text": String(line.prefix(120))])
        if line.hasPrefix("say ") {
            automationSay(String(line.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines))
        } else if line == "cancel" {
            cancel()
        } else if line == "stop" {
            stopSharing()
        } else if line == "quit" {
            NSApp.terminate(nil)
        } else if line.hasPrefix("closeall ") {
            // Test-driver only: close every window of the named app so an
            // automated run does not leave restored documents behind.
            let name = String(line.dropFirst(9)).trimmingCharacters(in: .whitespaces)
            automationCloseWindows(name)
        }
    }
    private func automationCloseWindows(_ name: String) {
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == name }) else { return }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.25)
        let windows = (Access.read(root, "AXWindows") as? [AXUIElement]) ?? []
        for window in windows {
            if let close = Access.children(window, limit: 40).first(where: {
                (Access.read($0, "AXSubrole") as? String) == "AXCloseButton"
            }) {
                AXUIElementPerformAction(close, "AXPress" as CFString)
                Thread.sleep(forTimeInterval: 0.35)
                automationDiscardTestDocument(root)
            }
        }
        Trace.log("auto.closeall", ["app": name, "windows": windows.count])
    }
    /// Discard the save prompt of an untitled test document opened by this run.
    private func automationDiscardTestDocument(_ root: AXUIElement) {
        var queue = [root], visited = 0
        var seen: [String] = []
        while !queue.isEmpty, visited < 500 {
            let node = queue.removeFirst(); visited += 1
            let role = Access.read(node, "AXRole") as? String ?? ""
            if role == "AXButton" {
                let title = Access.read(node, "AXTitle") as? String ?? ""
                seen.append(title)
                if ["删除", "Delete", "不保存", "Don't Save"].contains(title) {
                    AXUIElementPerformAction(node, "AXPress" as CFString)
                    Thread.sleep(forTimeInterval: 0.25)
                    Trace.log("auto.discard", ["pressed": title, "seen": seen.joined(separator: "|")])
                    return
                }
            }
            queue += Access.children(node, limit: 60)
            if let sheets = Access.read(node, "AXSheets") as? [AXUIElement] { queue += sheets }
        }
        Trace.log("auto.discard", ["pressed": "", "seen": seen.joined(separator: "|"), "visited": visited])
    }
    private func automationSay(_ text: String) {
        guard phase == .live, chat == nil, prefs.liveProtocol.acceptsText else {
            Trace.log("auto.say", ["ok": false, "why": "notReady"]); return
        }
        guard !text.isEmpty, text.unicodeScalars.count <= 240, !text.unicodeScalars.contains(where: {
            [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
        }) else { Trace.log("auto.say", ["ok": false, "why": "text"]); return }
        Trace.log("auto.say", ["ok": true, "text": text])
        send(["type": "text", "text": text])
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
        halt(chat == nil ? "已停止共享" : "文字会话已结束")
    }
    @objc private func spaceChanged(_ notification: Notification) {
        if picker != nil || source?.page != nil { halt(Problem("pageChanged").label) }
        else if locator.busy && !locator.switchingSpace { desktopChanged() }
    }
    private func desktopChanged() {
        if locator.watchingDesktop {
            cancelOperation("桌面已变化，后续操作已停止。", stage: .stopped)
        } else { cancel() }
    }
    @objc private func displayChanged(_ notification: Notification) {
        if phase == .live, let source, source.page == nil,
           let current = try? DisplayMap.primary(), source.map.sameGeometry(as: current) {
            if locator.busy && !locator.switchingSpace { desktopChanged() }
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
    private func resetOperator(cancelled: Bool) {
        let wasActive = operatorActive || liveCall != nil || thinkCall != nil || !opQueue.isEmpty
        operatorWork?.cancel(); operatorWork = nil
        operatorWatch?.cancel(); operatorWatch = nil
        stopTakeoverWatch()
        opQueue.removeAll(); opBaseline = ""; opLastDigest = ""
        nudgeStreak = 0; operatorStep = 0
        opRepeats.removeAll(); opDoubt = nil; opLastReal = ""
        liveCall = nil; thinkCall = nil; operatorActive = false
        source?.stream.minInterval = 1
        if cancelled && wasActive {
            Trace.log("task.done", ["id": "", "status": "cancelled", "summary": "已取消"])
        }
    }
    private func actionLabel(_ action: String, _ target: String, _ arg: String = "") -> String {
        switch action {
        case "click": return "点击「\(target)」"
        case "double_click": return "双击「\(target)」"
        case "type": return "输入文字"
        case "press": return "按键 \(arg)"
        case "menu": return "菜单 \(arg)"
        case "open_app": return "打开 \(arg)"
        case "wait": return "等待画面变化"
        case "inspect": return "读取完整界面文本"
        case "drag": return "拖动「\(target)」到「\(arg)」"
        case "long_press": return "长按「\(target)」"
        case "slide": return "滑动「\(target)」到 \(arg)"
        default: return action
        }
    }
    private func touchOperator() {
        lastOpTick = now()
        nudgeStreak = 0
        if operatorWatch == nil, operatorActive { startOperatorWatch() }
    }
    /// Physical input wins: any mouse or keyboard event that was not injected
    /// by this app cancels the running action and the queued chain, tells the
    /// model to stop operating, and leaves the screen to the user.
    private func startTakeoverWatch() {
        guard takeoverWatch == nil else { return }
        takeoverWatch = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.phase == .live, self.operatorActive,
                      !PointerOrigin.isOwn(event.cgEvent) else { return }
                self.userTakeover()
            }
        }
    }
    private func stopTakeoverWatch() {
        if let watch = takeoverWatch { NSEvent.removeMonitor(watch); takeoverWatch = nil }
    }
    private func userTakeover() {
        guard phase == .live, operatorActive else { return }
        let running = liveCall
        let dropped = ([running].compactMap { $0 }) + opQueue.map { $0.id }
        Trace.log("op.takeover", ["call": running ?? "", "queued": opQueue.count])
        operatorWork?.cancel(); operatorWork = nil
        operatorWatch?.cancel(); operatorWatch = nil
        stopTakeoverWatch()
        opQueue.removeAll(); liveCall = nil; thinkCall = nil
        opBaseline = ""; opLastDigest = ""; nudgeStreak = 0
        operatorActive = false
        source?.stream.minInterval = 1
        Trace.log("task.done", ["id": "", "status": "failed", "summary": "用户接管操作"])
        for id in dropped {
            send(["type": "op_result", "id": id, "status": "not_executed", "observation": "failed",
                  "outcome": id == running ? "用户接管了鼠标或键盘，当前操作已停止"
                                           : "用户接管了鼠标或键盘，排队动作已取消", "digest": ""])
        }
        send(["type": "text", "text": "【系统通知】用户接管了鼠标或键盘，当前桌面操作已停止。除非用户明确要求继续，不要继续调用 desktop_act。"])
        message("你已接管操作，任务已停止", duration: 4)
    }
    /// A realtime model can end its turn with speech alone in the middle of an
    /// operation. Since the host owns the loop, nudge it to continue with a
    /// tool call; after repeated silence end the operation as failed.
    private func startOperatorWatch() {
        operatorWatch?.cancel()
        lastOpTick = now()
        nudgeStreak = 0
        operatorWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled else { return }
                guard self.phase == .live, self.operatorActive, self.liveCall == nil,
                      self.thinkCall == nil else { continue }
                guard now() - self.lastOpTick >= 4.5 else { continue }
                self.lastOpTick = now()
                self.nudgeStreak += 1
                if self.nudgeStreak > 6 {
                    Trace.log("op.nudge_limit", ["n": self.nudgeStreak])
                    self.resetOperator(cancelled: false)
                    Trace.log("task.done", ["id": "", "status": "failed", "summary": "模型长时间没有继续操作"])
                    self.message("任务未完成：模型长时间没有继续操作", duration: 5)
                    return
                }
                Trace.log("op.nudge", ["n": self.nudgeStreak])
                self.send(["type": "text", "text": "请继续完成当前操作：直接调用 desktop_act 执行下一步，或调用 finish_task 结束；不要只用语音回复。界面可能还在变化时可以先调用 wait。"])
            }
        }
    }
    private func liveAct(_ packet: Packet) {
        guard phase == .live, chat == nil, prefs.allowClick, let source,
              let id = packet["id"] as? String, let action = packet["action"] as? String else {
            if let id = packet["id"] as? String, phase == .live {
                send(["type": "op_result", "id": id, "status": "rejected", "outcome": "当前无法操作桌面"])
            }
            return
        }
        guard thinkCall == nil else {
            send(["type": "op_result", "id": id, "status": "rejected", "outcome": "正在等待思考结果，请拿到建议后再操作"])
            return
        }
        if !operatorActive {
            operatorActive = true
            source.stream.minInterval = 0.32
            runner.beginOperator()
            startTakeoverWatch()
        }
        let target = packet["target"] as? String ?? ""
        let verb = action
        var arg = ""
        var destination = ""
        var value: Double = 0
        var ms: Int = 0
        switch action {
        case "click", "double_click": arg = target
        case "type":
            arg = packet["text"] as? String ?? ""
            destination = target
        case "press": arg = packet["keys"] as? String ?? ""
        case "menu": arg = packet["menu"] as? String ?? ""
        case "open_app": arg = packet["app"] as? String ?? ""
        case "drag":
            arg = target
            destination = packet["destination"] as? String ?? ""
        case "long_press":
            arg = target
            ms = (packet["ms"] as? NSNumber)?.intValue ?? 700
        case "slide":
            arg = target
            value = (packet["value"] as? NSNumber)?.doubleValue ?? .nan
        case "wait", "inspect": break
        default:
            send(["type": "op_result", "id": id, "status": "rejected", "outcome": "不支持的操作 \(action)"])
            return
        }
        let hint = action == "type" ? target : ""
        let nth = action == "click" || action == "double_click" ? packet["nth"] as? Int : nil
        let command = Command(verb: verb, arg: arg, destination: destination, value: value, ms: ms)
        let signature = [verb, arg, destination, value.isNaN ? "" : String(value)].joined(separator: "｜")
        if let seen = opRepeats[signature], seen >= 2 {
            Trace.log("op.repeat_blocked", ["action": action, "arg": String(arg.prefix(60)), "seen": seen])
            send(["type": "op_result", "id": id, "status": "not_executed", "observation": "failed",
                  "outcome": "同一动作「\(actionLabel(action, target, arg))」已连续 \(seen) 次没有效果，本机拒绝重复执行；请先 inspect 看清当前状态，或换一种方式（换目标名、换控件、先滚动或先按键）",
                  "digest": "", "app": "", "window": ""])
            touchOperator()
            return
        }
        opQueue.append(PendingAct(id: id, action: action, target: hint, nth: nth, command: command))
        touchOperator()
        pumpOperator()
    }
    /// Start the next queued action when the operator is idle.
    private func pumpOperator() {
        guard liveCall == nil, phase == .live, chat == nil, operatorActive, let source else { return }
        guard !opQueue.isEmpty else { operatorWork = nil; return }
        let next = opQueue.removeFirst()
        liveCall = next.id
        operatorStep += 1
        bar.render(.live, "正在执行任务",
                   detail: "第 \(operatorStep) 步 · " + actionLabel(next.action, next.target, next.command.arg), busy: true)
        Trace.log("op.request", ["id": next.id, "action": next.action, "arg": String(next.command.arg.prefix(80)),
                                 "queued": opQueue.count])
        Trace.detail("op.request", ["id": next.id, "action": next.action, "target": next.target,
                                    "arg": next.command.arg, "destination": next.command.destination,
                                    "value": next.command.value.isNaN ? "" : String(next.command.value),
                                    "ms": next.command.ms, "nth": next.nth ?? 0,
                                    "step": operatorStep, "queued": opQueue.count])
        let prefs = self.prefs
        let runner = self.runner
        operatorWork?.cancel()
        operatorWork = Task { [weak self] in
            let result = await runner.act(next.command, target: next.target, source: source, prefs: prefs,
                                          nth: next.nth)
            guard let self, !Task.isCancelled, self.liveCall == next.id, self.phase == .live else { return }
            self.finishedOperatorStep(next, result)
        }
    }
    private func finishedOperatorStep(_ done: PendingAct, _ result: TaskRunner.ActResult) {
        liveCall = nil
        touchOperator()
        let windowKey = result.app + "｜" + result.window
        let wasFirst = opBaseline.isEmpty
        if wasFirst { opBaseline = windowKey }
        let screen = AXDigest.delta(previous: opLastDigest, current: result.digest)
        if !result.digest.isEmpty { opLastDigest = result.digest }
        bar.render(.live, "正在执行任务",
                   detail: (result.ok ? "✓ " : "✗ ") + String(result.outcome.prefix(48)), busy: true)
        Trace.log("op.result", ["id": done.id, "ok": result.ok, "obs": result.observation,
                                "outcome": String(result.outcome.prefix(100)), "digest": result.digest.count,
                                "queued": opQueue.count])
        Trace.detail("op.result", ["id": done.id, "action": done.action, "target": done.target,
                                   "arg": done.command.arg, "destination": done.command.destination,
                                   "ok": result.ok, "obs": result.observation, "outcome": result.outcome,
                                   "app": result.app, "window": result.window,
                                   "digest": result.digest, "queued": opQueue.count])
        send(["type": "op_result", "id": done.id, "status": result.ok ? "posted" : "not_executed",
              "observation": result.observation, "outcome": String(result.outcome.prefix(240)),
              "digest": screen, "app": result.app, "window": result.window])
        // Streaming guard: cancel a queued chain at the first miss or when the
        // bound window changed under it, and report each cancelled call.
        let ineffective = result.ok && result.observation == "unchanged"
            && done.command.verb != "wait" && done.command.verb != "inspect"
        let switched = !wasFirst && windowKey != opBaseline
        // Track doubt and repeats for real steps only; reads never count.
        if done.command.verb != "wait" && done.command.verb != "inspect" {
            let signature = [done.command.verb, done.command.arg, done.command.destination,
                             done.command.value.isNaN ? "" : String(done.command.value)].joined(separator: "｜")
            opLastReal = done.command.summary
            if !result.ok || ineffective {
                opRepeats[signature, default: 0] += 1
                opDoubt = !result.ok
                    ? "上一步「\(done.command.summary)」失败：\(String(result.outcome.prefix(60)))"
                    : "上一步「\(done.command.summary)」没有让界面产生任何变化"
            } else {
                opRepeats[signature] = nil
                opDoubt = nil
            }
        }
        if !opQueue.isEmpty {
            if !result.ok || ineffective || switched {
                let why = !result.ok ? "上一步「\(done.command.summary)」没有成功"
                    : (ineffective ? "上一步「\(done.command.summary)」没有让界面变化" : "窗口已切换")
                let dropped = opQueue
                opQueue.removeAll()
                for item in dropped {
                    Trace.log("op.cancel", ["id": item.id, "why": "chain_stopped"])
                    send(["type": "op_result", "id": item.id, "status": "not_executed", "observation": "failed",
                          "outcome": "\(why)，本机已取消后续排队动作；请根据最新可读文本重新决定", "digest": ""])
                }
            } else {
                pumpOperator()
                return
            }
        }
        if opQueue.isEmpty { opBaseline = "" }
    }
    private func liveThink(_ packet: Packet) {
        guard phase == .live, chat == nil, prefs.allowClick, let source,
              let id = packet["id"] as? String, let question = packet["question"] as? String else {
            if let id = packet["id"] as? String, phase == .live {
                send(["type": "think_result", "id": id, "ok": false])
            }
            return
        }
        guard liveCall == nil, thinkCall == nil else {
            send(["type": "think_result", "id": id, "ok": false])
            return
        }
        thinkCall = id
        if !operatorActive {
            operatorActive = true
            source.stream.minInterval = 0.32
            runner.beginOperator()
            startTakeoverWatch()
        }
        touchOperator()
        self.bar.render(.live, "正在思考", detail: "请教决策顾问：" + String(question.prefix(36)), busy: true)
        let prefs = self.prefs
        Trace.log("think.request", ["id": id, "q": String(question.prefix(120))])
        Trace.detail("think.request", ["id": id, "q": question])
        operatorWork?.cancel()
        operatorWork = Task { [weak self] in
            guard let self else { return }
            let result = await self.runner.think(question, prefs: prefs, source: source)
            guard !Task.isCancelled, self.thinkCall == id, self.phase == .live else { return }
            self.thinkCall = nil
            self.touchOperator()
            self.bar.render(.live, "已获建议",
                            detail: result.ok ? "顾问：" + String(result.advice.prefix(52)) : "顾问暂不可用，继续自己判断",
                            busy: true)
            Trace.log("think.result", ["id": id, "ok": result.ok, "chars": result.advice.count,
                                        "advice": String(result.advice.prefix(140))])
            Trace.detail("think.result", ["id": id, "ok": result.ok, "advice": result.advice])
            self.send(["type": "think_result", "id": id, "ok": result.ok,
                       "advice": String(result.advice.prefix(1500))])
        }
    }
    private func operatorDone(_ packet: Packet) {
        let status = packet["status"] as? String ?? "completed"
        let summary = packet["summary"] as? String ?? ""
        if status == "completed", let doubt = opDoubt, phase == .live, liveCall == nil, opQueue.isEmpty {
            // The last real step did not take effect, so a completion claim would
            // be a false report. Keep the task open and make the model re-check.
            Trace.log("task.finish_blocked", ["reason": doubt, "summary": String(summary.prefix(80))])
            Trace.detail("task.finish_blocked", ["reason": doubt, "summary": summary,
                                                  "steps": operatorStep, "screen": opLastDigest])
            touchOperator()
            bar.render(.live, "正在执行任务", detail: "完成声明被本机驳回：" + String(doubt.prefix(40)), busy: true)
            send(["type": "text", "text": "不能报告完成：" + doubt
                  + "。请先用 desktop_act(action=inspect) 复核当前界面；若目标已达成，先做一次能真正生效的操作再调用 finish_task；若确实做不到，用 finish_task(status=failed) 如实结束。"])
            return
        }
        let lastScreen = String(opLastDigest.suffix(260))
        Trace.detail("task.done", ["id": packet["id"] ?? "", "status": status, "summary": summary,
                                   "steps": operatorStep, "screen": opLastDigest,
                                   "baseline": opBaseline, "doubt": opDoubt ?? ""])
        resetOperator(cancelled: false)
        Trace.log("task.done", ["id": packet["id"] ?? "", "status": status, "summary": String(summary.prefix(80)),
                                "screen": lastScreen])
        guard phase == .live else { return }
        message(status == "completed" ? "任务完成：" + summary : "任务未完成：" + summary, duration: 6)
    }
    private func restore() {
        hideText?.cancel(); hideText = nil
        if locator.busy { return }
        bar.render(phase, defaultLine, busy: chatPending)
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
    /// Keep the live session running when audio breaks: the operator still sees
    /// the screen and acts, it just stops speaking for the rest of the session.
    private func degradeAudio(_ code: String) {
        guard !muted else { return }
        muted = true
        Trace.log("audio.degraded", ["code": code, "phase": "\(phase)"])
        audio.stop()
        bar.setMeter(0)
        if phase == .live { message("语音播报已停用，继续以文字和屏幕操作") }
    }
    private func halt(_ label: String? = nil) {
        Trace.log("session.halt", ["reason": label ?? "reset", "phase": "\(phase)"])
        epoch &+= 1
        picker?.dismiss(); picker = nil; shortcut.remove()
        phase = .idle; liveSince = nil; bar.textSession = false; userInControl = false
        handshake?.cancel(); handshake = nil
        chatHTTP?.cancel(); chatHTTP = nil; chat = nil; chatActions = false; chatPending = false
        frames?.cancel(); frames = nil; source?.stopLive()
        watchdog?.cancel(); watchdog = nil
        hideText?.cancel(); hideText = nil
        resetOperator(cancelled: true)
        source = nil; bar.activity.clear(); bar.answers.clear(); lastInput = 0; lastFrame = 0
        runner.cancel()
        locator.resetSession(); link.close(); audio.stop()
        send(["type": "close"])
        if ready { send(groundingPacket) }
        bar.setMeter(0); bar.render(.idle, defaultLine)
        status?.button?.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "Qura")
        status?.button?.toolTip = "Qura · 未共享"
        if let label { message(label) }
    }
    @objc private func requestResume(_ item: NSMenuItem) {
        guard phase == .live, chat != nil || prefs.liveProtocol.acceptsText, let checkpoint = item.representedObject as? String,
              locator.resumeCheckpoint == checkpoint else { return }
        if chat != nil { chatPending = true }
        send(["type": "request_resume", "checkpoint": checkpoint])
        bar.render(.live, "已请求继续 · 共享中", detail: "等待核对原窗口，仍可取消任务。", busy: true)
    }
    @objc private func pauseTask() {
        // Recheck after menu tracking: a step may already have been posted.
        guard phase == .live, ready, locator.canPause else { return }
        let checkpoint = locator.interrupt()
        if chat != nil { chatHTTP?.cancel(); chatHTTP = nil; chatPending = false }
        epoch &+= 1
        link.discardBufferedNonAudio(); audio.interrupt(); bar.answers.hide()
        guard let checkpoint else { send(["type": "cancel"]); restore(); return }
        send(["type": "pause", "checkpoint": checkpoint])
    }
    @objc private func cancel() {
        cancelOperation(locator.alreadyPosted ? "已停止后续操作，已发出的操作无法撤回" : "已取消当前操作")
    }
    @objc private func takeControl() {
        relinquishControl("你已接管。", stage: .takenOver)
    }
    private func relinquishControl(_ reason: String, stage: ActivityEvent.Stage) {
        guard phase == .live, !userInControl else { return }
        // Lock before cleanup. New provider calls can carry the current epoch.
        userInControl = true
        epoch &+= 1
        let uncertain = locator.dispatchUnverified
        if uncertain { locator.recordStop(.partial) }
        if locator.busy { locator.recordStop(stage) }
        else { locator.activity(ActivityEvent(localID: UUID(), step: nil, action: "本次会话", stage: stage)) }
        runner.cancel()
        locator.resetSession()
        if chat != nil {
            chatHTTP?.cancel(); chatHTTP = nil; chatPending = false; chatActions = false
            source = nil
        } else {
            link.discardBufferedNonAudio(); audio.interrupt()
        }
        bar.answers.hide()
        send(["type": "takeover"])
        let privacy = chat != nil ? "仅文字问答。" : (source?.page == nil ? "主屏和麦克风仍在共享。" : "框选区域和麦克风仍在共享。")
        let result = uncertain ? "已发出的操作无法撤回，请核对结果。" : ""
        message(reason + result + privacy + "如需再次操作，请重新连接。", duration: 7)
    }
    private func cancelOperation(_ reason: String, stage: ActivityEvent.Stage = .cancelled) {
        if stage == .takenOver {
            relinquishControl(reason, stage: stage)
            return
        }
        Trace.log("user.cancel", ["reason": reason, "stage": stage.rawValue])
        if operatorActive || liveCall != nil || thinkCall != nil {
            resetOperator(cancelled: true)
            if phase == .live { send(["type": "cancel"]); restore(); message(reason, duration: 3) }
            return
        }
        if runner.active {
            runner.cancel()
            if phase == .live { restore(); message(reason, duration: 3) }
            if !locator.busy { return }
        }
        if chat != nil, phase == .live, chatPending || locator.busy {
            // Invalidate old pipe packets before releasing the native job. HTTP
            // completions must also match their launch epoch and core request ID.
            let uncertain = locator.alreadyPosted || locator.switchingSpace
            epoch &+= 1
            chatHTTP?.cancel(); chatHTTP = nil; chatPending = false
            locator.recordStop(stage); locator.reset(); bar.answers.hide()
            send(["type": "cancel"])
            message(uncertain ? "已停止后续操作。请核对刚才的结果，不会自动重试。" : reason + " · 可以继续输入", duration: 4)
            return
        }
        guard locator.busy else { return }
        if locator.showingGuide { locator.dismissGuide(); return }
        locator.recordStop(stage)
        epoch &+= 1
        link.discardBufferedNonAudio()
        locator.reset(); send(["type": "cancel"])
        audio.interrupt(); bar.answers.hide()
        message(reason, duration: 3)
    }

    @objc private func stopSharing() {
        if phase != .idle { halt(chat == nil ? "已停止共享" : "文字会话已结束") }
    }
    @objc private func helpAndFeedback() { if phase == .idle { Dialogs.help() } }
    @objc private func toggleTrace() {
        guard phase == .idle else { return }
        if Trace.enabled { Trace.enabled = false }
        else if Dialogs.approveTrace() { Trace.enabled = true }
        message(Trace.enabled ? "本次运行正在记录诊断日志" : "诊断日志已关闭")
    }
    private func canChooseScope() -> Bool {
        guard phase == .idle, !locator.busy, picker == nil else { return false }
        guard ready else { message(Problem("notReady").label); return false }
        guard Preferences.configured() != nil else { connectService(); return false }
        guard prefs.allowClick else { message(Problem("enableActions").label); return false }
        return true
    }
    @objc private func authorizeApps() {
        guard canChooseScope() else { return }
        let stamp = epoch
        do { try ClickGuard.checkAccess() }
        catch { message(Problem(problemCode(error)).label); return }
        guard let scope = AppScope.choose(clicks: prefs.allowClick), epoch == stamp else { return }
        start(scope)
    }
    @objc private func selectPage() {
        guard canChooseScope() else { return }
        let stamp = epoch
        do {
            try ClickGuard.checkAccess()
            let focus = try FocusedWindow()
            let display = try DisplayMap.primary()
            guard FrontAction.browsers.contains(focus.app.bundleIdentifier ?? "") else { throw Problem("scope") }
            guard Dialogs.pageConsent(prefs, visual: visual), epoch == stamp else { return }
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
    @objc private func toggleLive() { start(AppScope(discover: true)) }
    private func start(_ scope: AppScope, page: PageScope? = nil) {
        if phase != .idle { halt(chat == nil ? "已停止共享" : "文字会话已结束"); return }
        if Preferences.configured() == nil {
            switch Dialogs.welcome() {
            case .alertFirstButtonReturn: connectService()
            case .alertSecondButtonReturn: connectChat()
            case .alertThirdButtonReturn: previewAnswers()
            default: break
            }
            return
        }
        halt()
        guard ready else { message(Problem("notReady").label); return }
        let mode = page != nil ? "page" : (prefs.allowClick ? "desktop" : "plain")
        Trace.log("session.start", ["mode": mode, "model": prefs.live,
                                     "apps": scope.entries.map { $0.url.lastPathComponent },
                                     "quick": scope.quick, "closeTabs": scope.closeTabs])
        Trace.detail("session.start", ["mode": mode, "model": prefs.live, "protocol": prefs.liveProtocol.rawValue,
                                       "primary": prefs.primaryModel, "allowClick": prefs.allowClick,
                                       "apps": scope.entries.map { $0.url.lastPathComponent },
                                       "quick": scope.quick, "closeTabs": scope.closeTabs,
                                       "page": page != nil])
        do {
            if page == nil && consented != prefs {
                let prior = epoch
                let answer = Dialogs.consent(prefs, visual: visual)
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
                    self.send(["type": "open", "model": self.prefs.live, "protocol": self.prefs.liveProtocol.rawValue, "page": page != nil,
                               "desktop": self.prefs.allowClick && page == nil, "resourceTracking": true])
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
        muted = false
        // A missing or broken audio route must not block a screen task: the
        // session continues silently and the model still sees and acts.
        do { try audio.start() } catch { degradeAudio(problemCode(error)) }
        Trace.log("session.online", ["model": prefs.live])
        phase = .live; liveSince = epoch; lastInput = 0; lastFrame = 0
        screen.stream.minInterval = 1
        bar.render(.live, defaultLine)
        let shared = screen.page == nil ? "正在共享主屏和麦克风" : "正在共享框选网页和麦克风"
        status?.button?.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: shared)
        status?.button?.toolTip = "Qura · 共享中，点按停止"
        let start = now()
        frames = Task { [weak self] in
            defer { screen.stopLive() }
            do {
                try await screen.startLive()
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
                    let surface = self.locator.backgroundSurface
                    let still: Still
                    if let surface {
                        do {
                            let filter = try await screen.windowFilter(surface)
                            guard surface == self.locator.backgroundSurface, frameEpoch == self.epoch else { continue }
                            still = try await screen.capture(detail: false, isolated: filter)
                        } catch {
                            guard !Task.isCancelled, self.source === screen else { return }
                            if surface == self.locator.backgroundSurface, frameEpoch == self.epoch {
                                self.cancelOperation("后台窗口不可用，已停止本次任务。")
                            }
                            continue
                        }
                    } else {
                        still = try await screen.backgroundFrame()
                    }
                    let data = try await still.jpeg(detail: false)
                    guard self.source === screen, self.phase == .live, !Task.isCancelled else { return }
                    guard surface == self.locator.backgroundSurface else { continue }
                    try screen.validate()
                    // A capture started before an action or interruption cannot overtake its feedback.
                    let reduce = screen.page == nil && !self.locator.busy && self.prefs.liveProtocol.permitsFrameCoalescing
                    if frameEpoch == self.epoch, screen.stream.shouldUpload(ticket, jpeg: data, epoch: frameEpoch,
                                                                         coalesce: reduce, at: now()) {
                        self.lastFrame = now()
                        Trace.log("frame.upload", ["bytes": data.count, "busy": self.locator.busy,
                                                   "coalesce": reduce])
                        // Full diagnostics keeps a throttled sample of what the
                        // model actually saw, without storing every frame.
                        if Trace.full, now() - self.lastShot >= 1.0 {
                            self.lastShot = now()
                            if let file = Trace.shot(data, "frame") {
                                Trace.detail("frame.shot", ["file": file, "bytes": data.count])
                            }
                        }
                        self.send(["type": "frame", "data": data])
                    }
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
                // No fixed session length: a user-started session keeps running
                // until the user stops it, the screen source fails, or the
                // microphone stops delivering input for a long while.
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
            ready = true; send(groundingPacket); restore()
            if automation {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self, self.phase == .idle else { return }
                    Trace.log("auto.start", [:])
                    self.toggleLive()
                }
            }
            return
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
                else if chat == nil, type == "wire", let body = packet["payload"] as? Packet, LiveLink.isInput(body) {
                    link.send(body)
                }
            }
            return
        }
        // Do not depend on the core's lock or on response identities alone.
        if userInControl && ["native", "capture", "points", "page_ready", "resource"].contains(type) { return }
        if type == "resource_end" {
            if let id = packet["id"] as? String { locator.endResources(id) }
            return
        }
        if type == "resource" {
            guard phase == .live, prefs.allowClick, let source, source.page == nil,
                  chat == nil || (chatActions && chatPending) else { halt(Problem("protocol").label); return }
            locator.resource(packet, sharing: source, requiresResponse: chat == nil && prefs.liveProtocol.requiresResponseID)
            return
        }
        if chat != nil {
            // Desktop continuations stay on the selected connection. Never fall through to live media.
            switch type {
            case "chat_request": chatRequest(packet); return
            case "chat_ready": chatReady(packet); return
            case "chat_receipt":
                chatPending = false
                // Keep the more specific local notice (including an uncertain
                // result) visible. A transport receipt cannot prove success.
                if hideText == nil { restore() }
                return
            case "caption":
                chatPending = false; restore()
                if phase == .live, let id = packet["reply"] as? Int, let delta = packet["delta"] as? String {
                    bar.answers.append(id, delta, show: true); bar.answers.open()
                }
                return
            case "native":
                guard phase == .live, chatActions, chatPending, prefs.allowClick, let source,
                      let action = packet["action"] as? String,
                      packet["step"] != nil || ["open_app", "switch_app", "restore_window"].contains(action)
                else { halt(Problem("protocol").label); return }
                locator.native(packet, prefs: prefs, sharing: source, requiresResponseID: false)
                return
            case "capture":
                guard phase == .live, chatActions, chatPending, prefs.allowClick, let source, let chat,
                      packet["step"] != nil else { halt(Problem("protocol").label); return }
                locator.capture(packet, prefs: prefs, sharing: source, visual: VisualConnection(chat: chat) ?? visual, chat: true, allowVision: chat.vision)
                return
            case "points", "page_ready":
                guard chatActions, chatPending, phase == .live else { return }
            case "page_end", "interrupt": break
            case "hint": chatPending = false; restore()
            case "clear", "fault": break
            default: halt(Problem("protocol").label); return
            }
        }
        traceEvent(type, packet)
        switch type {
        case "wire":
            if let body = packet["payload"] as? Packet {
                if body["setup"] != nil {
                    Trace.log("wire.setup", [:])
                } else if let tool = body["toolResponse"] as? Packet {
                    let rows = tool["functionResponses"] as? [Packet] ?? []
                    Trace.log("wire.tool", ["rows": rows.count,
                                            "scheduling": rows.first?["scheduling"] ?? "",
                                            "keys": (rows.first?["response"] as? Packet)?.keys.sorted() ?? []])
                } else if let input = body["realtimeInput"] as? Packet {
                    if input["audio"] == nil { Trace.log("wire.input", ["keys": input.keys.sorted(),
                                                                        "text": String(describing: input["text"] ?? "").prefix(120)]) }
                } else if body["type"] != nil {
                    Trace.log("wire.other", ["type": body["type"] ?? ""])
                }
            }
            if phase != .idle, let body = packet["payload"] as? Packet { link.send(body) }
        case "online": online()
        case "audio":
            if phase == .live, prefs.sound, !muted, let bytes = packet["data"] as? String {
                // Playback is optional for the live operator: a route change must
                // never end a running desktop task. Degrade to silent instead.
                do { try audio.play(bytes) } catch { degradeAudio(problemCode(error)) }
            }
        case "caption":
            if phase == .live, let words = packet["text"] as? String {
                if let id = packet["reply"] as? Int, let delta = packet["delta"] as? String {
                    bar.answers.append(id, delta, show: !locator.busy)
                } else { message(words) }
            }
        case "interrupt":
            audio.interrupt(); bar.answers.hide()
            locator.interruptedByCore(paused: Spot.boolean(packet["paused"]) == true)
            restore()
        case "dismiss":
            resetOperator(cancelled: true)
            runner.cancel()
            locator.recordStop(.cancelled)
            audio.interrupt(); bar.answers.hide(); locator.reset(); restore()
        case "clear":
            if let id = packet["id"] as? String { locator.clear(id) }
        case "live_act":
            liveAct(packet)
        case "live_think":
            liveThink(packet)
        case "op_cancel":
            Trace.log("op.cancel", ["id": packet["id"] ?? ""])
            // The engine cancels every outstanding operator call at once.
            operatorWork?.cancel(); operatorWork = nil
            opQueue.removeAll(); opBaseline = ""; opLastDigest = ""
            liveCall = nil; thinkCall = nil
        case "operator_done":
            operatorDone(packet)
        case "task":
            guard phase == .live, chat == nil, prefs.allowClick, let source,
                  let id = packet["id"] as? String, let goal = packet["goal"] as? String else { return }
            Trace.log("task.start", ["id": id, "goal": String(goal.prefix(120))])
            runner.start(id: id, goal: goal, source: source, prefs: prefs)
            bar.render(phase, "正在执行任务", detail: goal, busy: true)
        case "native":
            guard phase == .live, let source else { return }
            locator.native(packet, prefs: prefs, sharing: source)
        case "page_ready":
            guard phase == .live, source != nil, let id = packet["id"] as? String else { return }
            locator.pageReady(id, chat: chat != nil)
        case "page_end":
            if phase == .live { locator.pageEnd(completed: Spot.boolean(packet["completed"]) == true) }
        case "capture": locator.capture(packet, prefs: prefs, sharing: phase == .live ? source : nil, visual: visual)
        case "points": locator.points(packet)
        case "hint": locator.hint(packet["code"] as? String ?? "protocol")
        case "fault": halt(Problem(packet["code"] as? String ?? "protocol").label)
        default: coreFailed("protocol")
        }
    }

    private func traceEvent(_ type: String, _ packet: Packet) {
        switch type {
        case "capture":
            var fields: [String: Any] = ["id": packet["id"] ?? "", "action": packet["action"] ?? ""]
            if let target = packet["target"] as? String { fields["target"] = String(target.prefix(120)) }
            if let text = packet["text"] as? String { fields["text"] = String(text.prefix(120)) }
            if let origin = packet["origin"] as? String { fields["origin"] = origin }
            if let step = packet["step"] as? Packet { fields["step"] = step["index"] }
            Trace.log("model.capture", fields)
        case "points":
            let rows = packet["rows"] as? [[String: Any]] ?? []
            var fields: [String: Any] = ["id": packet["id"] ?? "", "action": packet["action"] ?? "",
                                         "executable": packet["executable"] ?? false,
                                         "click": packet["click"] ?? false,
                                         "rows": rows.count,
                                         "codes": rows.compactMap { $0["code"] as? String }]
            fields["source"] = packet["source"] as? String ?? "vision"
            fields["front"] = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
            Trace.log("model.points", fields)
        case "native":
            var nf: [String: Any] = ["id": packet["id"] ?? "", "app": packet["app"] ?? "",
                                     "action": packet["action"] ?? "", "step": packet["step"] != nil]
            if let menu = packet["menu"] as? String { nf["menu"] = menu }
            if let keys = packet["keys"] as? String { nf["keys"] = keys }
            if let window = packet["window"] as? String { nf["window"] = window }
            if let step = packet["step"] as? Packet { nf["index"] = step["index"] }
            Trace.log("model.native", nf)
        case "caption":
            var cf: [String: Any] = ["reply": packet["reply"] ?? 0]
            if let delta = packet["delta"] as? String { cf["delta"] = delta }
            else if let text = packet["text"] as? String { cf["delta"] = text }
            Trace.log("model.caption", cf)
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
        guard var req = Dialogs.probe(prefs, visual: visual), ready, stamp == epoch else { return }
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
        // The live menu explicitly identifies actions which end sharing.
        if phase != .idle || locator.busy { halt() }
        guard let (next, mode) = Dialogs.daily(prefs, mode: bar.activity.mode) else { return }
        if prefs.allowClick != next.allowClick { consented = nil }
        prefs = next
        bar.activity.select(mode, showEmpty: false)
        message("日常设置已保存", duration: 2)
    }
    @objc private func connectChat() {
        guard ready, phase == .idle, !locator.busy, picker == nil else { return }
        let before = epoch
        do {
            guard let connection = try Dialogs.chatConnection(allowActions: prefs.allowClick),
                  before == epoch, phase == .idle, ready else { return }
            halt()
            chat = connection; bar.textSession = true; phase = .connecting
            bar.render(.connecting, defaultLine)
            send(prefs.groundingPacket(VisualConnection(chat: connection) ?? visual))
            send(["type": "open", "protocol": "chat-completions", "model": connection.model, "desktop": connection.desktop, "vision": connection.vision, "resourceTracking": true])
            // Session lifetime is independent of individual cancelled turns.
            // halt() cancels this task before another connection can start.
            watchdog = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 600_000_000_000) } catch { return }
                if let self, !Task.isCancelled, self.chat != nil { self.halt("文字会话已结束") }
            }
        } catch { message(Problem(problemCode(error)).label) }
    }

    private func chatRequest(_ packet: Packet) {
        guard let connection = chat, phase != .idle, chatHTTP == nil,
              let body = packet["payload"] as? Packet, !userInControl || body["tools"] == nil,
              let id = packet["requestID"] as? String
        else { halt(Problem("protocol").label); return }
        let stamp = epoch
        chatHTTP = Task { [weak self] in
            do {
                let response = try await connection.perform(body, id: id)
                guard let self, self.epoch == stamp, self.chat != nil, !Task.isCancelled else { return }
                self.chatHTTP = nil
                self.send(["type": "remote", "payload": response])
            } catch {
                if let self, self.epoch == stamp, !Task.isCancelled { self.halt(Problem(problemCode(error)).label) }
            }
        }
    }

    private func chatReady(_ packet: Packet) {
        guard let connection = chat, phase == .connecting, let tools = Spot.boolean(packet["desktop"]),
              !tools || (connection.desktop && prefs.allowClick) else { halt(Problem("protocol").label); return }
        let stamp = epoch
        handshake = Task { [weak self] in
            guard let self, self.epoch == stamp, !Task.isCancelled else { return }
            do {
                if tools {
                    try ScreenSource.requestPermission()
                    try Task.checkCancellation()
                    let screen = try await ScreenSource(page: nil)
                    guard self.epoch == stamp, !Task.isCancelled else { return }
                    guard self.shortcut.install({ [weak self] in self?.halt("已停止本次会话") }) else { throw Problem("shortcut") }
                    self.source = screen; self.locator.scope = AppScope(discover: true)
                }
                self.chatActions = tools; self.phase = .live; self.liveSince = stamp; self.handshake = nil
                self.status?.button?.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: "结束文字会话")
                self.status?.button?.toolTip = "Qura · 点击结束文字会话"
                self.restore()
                self.typeRequest()
            } catch {
                if self.epoch == stamp, !Task.isCancelled { self.halt(Problem(problemCode(error)).label) }
            }
        }
    }

    @objc private func reviseRequest() {
        // Stop first, even if the user later dismisses the input dialog.
        guard phase == .live, chat != nil, chatPending || locator.busy else { return }
        let uncertain = locator.alreadyPosted || locator.switchingSpace
        cancel()
        if !uncertain { typeRequest() }
    }
    @objc private func typeRequest() {
        guard phase == .live, !chatPending, chat != nil || prefs.liveProtocol.acceptsText else { return }
        locator.dismissGuide()
        guard !locator.busy else { return }
        let stamp = epoch
        let detail: String
        if let chat {
            let mode = userInControl ? "你已接管，仅文字问答。" : chatActions ? (chat.vision ? "桌面任务会发送主屏或目标窗口画面、控件与作品状态。" : "可连续操作桌面并编辑作品。发送控件名称、状态与作品信息，不发送截图。") :
                (chat.desktop ? "工具测试未通过，已切换为仅文字问答。" : "仅文字问答。")
            detail = (chat.endpoint.host ?? "") + " · " + mode + " 通过菜单可继续输入。"
        } else { detail = "继续当前对话。输入时仍在共享画面和麦克风。" }
        guard let text = Dialogs.typedRequest(detail), stamp == epoch, phase == .live, !locator.busy else { return }
        guard !text.isEmpty, text.unicodeScalars.count <= 240, !text.unicodeScalars.contains(where: {
            [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
        }) else { message("请用 1 至 240 字的单行文字"); return }
        if chat != nil { chatPending = true; restore() }
        send(["type": "text", "text": text])
    }

    @objc private func connectService() {
        guard phase == .idle, !locator.busy, picker == nil else { return }
        do {
            if let next = try Dialogs.connect(prefs) {
                consented = nil; prefs = next; send(groundingPacket)
                message("已保存服务配置，点麦克风开始对话", duration: 4)
            }
        } catch { message(Problem(problemCode(error)).label) }
    }
    @objc private func configureVisual() {
        guard phase == .idle, !locator.busy, picker == nil else { return }
        let stamp = epoch
        do {
            guard let connection = try Dialogs.visualConnection(), stamp == epoch,
                  phase == .idle, !locator.busy, picker == nil else { return }
            visual = connection; consented = nil; send(groundingPacket)
            message("已选择自定义定位服务，尚未发送截图", duration: 3)
        } catch { message(Problem(problemCode(error)).label) }
    }
    @objc private func resetVisual() {
        guard phase == .idle, !locator.busy, picker == nil else { return }
        visual = nil; consented = nil; send(groundingPacket)
        message("已恢复预设定位服务：" + prefs.primaryTitle, duration: 3)
    }
    @objc private func custom() {
        halt(); consented = nil
        do {
            if let next = try Dialogs.settings(prefs) {
                prefs = next; send(groundingPacket); message("已保存设置", duration: 2)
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
        if phase != .idle { halt(chat == nil ? "已停止共享" : "文字会话已结束") } else { openMenu(button) }
    }
    private func openMenu(_ button: NSButton) {
        let menu = NSMenu(title: "Qura")
        menu.autoenablesItems = false
        @discardableResult func add(_ parent: NSMenu, _ text: String, _ selector: Selector, enabled: Bool = true) -> NSMenuItem {
            let item = parent.addItem(withTitle: text, action: selector, keyEquivalent: "")
            item.target = self; item.isEnabled = enabled
            return item
        }
        func group(_ parent: NSMenu, _ title: String) -> NSMenu {
            let child = NSMenu(title: title)
            child.autoenablesItems = false
            parent.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = child
            return child
        }
        let idle = phase == .idle && !locator.busy && picker == nil
        if idle {
            add(menu, "开始对话…", #selector(toggleLive))
            add(menu, "使用自己的模型…", #selector(connectChat), enabled: ready)
        }
        if phase == .live && (chat != nil || prefs.liveProtocol.acceptsText) {
            add(menu, "输入文字…", #selector(typeRequest), enabled: (!locator.busy || locator.showingGuide) && !chatPending)
        }
        if phase != .idle { add(menu, chat == nil ? "停止共享" : "结束文字会话", #selector(stopSharing)) }
        if phase == .live, !userInControl, prefs.allowClick, chat == nil || chatActions {
            add(menu, chat == nil ? "我来操作（继续共享）" : "我来操作（仅文字问答）", #selector(takeControl))
        }
        if phase == .live && locator.canPause { add(menu, "暂停任务（保持共享）", #selector(pauseTask)) }
        if phase == .live, chat != nil || prefs.liveProtocol.acceptsText, let checkpoint = locator.resumeCheckpoint {
            add(menu, "继续任务（先核对窗口）", #selector(requestResume(_:))).representedObject = checkpoint
        }
        if locator.busy || chatPending {
            add(menu, locator.showingGuide ? "收起标记" : "取消任务", #selector(cancel))
            if chat != nil, phase == .live, !locator.alreadyPosted, !locator.switchingSpace {
                add(menu, "停止并改口…", #selector(reviseRequest))
            }
        }
        menu.addItem(.separator())
        if locator.showingArtwork { add(menu, "收起作品预览", #selector(hideArtwork)) }
        if phase == .live { add(menu, "回看本次回答", #selector(history), enabled: !locator.busy) }
        let display = group(menu, "操作记录")
        for mode in ActivityLog.Mode.allCases {
            let item = add(display, mode.title, #selector(activityMode(_:)))
            item.representedObject = mode.rawValue
            item.state = bar.activity.mode == mode ? .on : .off
        }
        menu.addItem(.separator())
        let options = group(menu, "设置")
        if idle {
            add(options, "日常设置…", #selector(settings))
            let privacy = group(options, "隐私与权限")
            add(privacy, "申请辅助功能…", #selector(requestAX))
            add(privacy, "指定可操作的应用并共享主屏…", #selector(authorizeApps))
            add(privacy, "仅共享框选的本地网页…", #selector(selectPage))
            privacy.addItem(.separator())
            add(privacy, "移除本机服务密钥…", #selector(forget))
            add(options, "连接服务…", #selector(connectService))
            let vision = group(options, "视觉定位 · " + (visual == nil ? prefs.primaryTitle : "自定义"))
            add(vision, "使用自己的视觉模型…", #selector(configureVisual), enabled: ready)
            if visual != nil { add(vision, "恢复预设：" + prefs.primaryTitle, #selector(resetVisual)) }
            add(vision, "定位测试 / 同图对比…", #selector(probe), enabled: ready)
            let help = group(menu, "帮助与反馈")
            add(help, "使用说明与反馈…", #selector(helpAndFeedback))
            add(help, "体验字幕演示", #selector(previewAnswers))
            add(help, "悬浮窗归位", #selector(home))
            if NSEvent.modifierFlags.contains(.option) || Trace.enabled {
                let tools = group(menu, "开发者工具")
                add(tools, "模型与密钥…", #selector(custom))
                add(tools, "离线坐标自检", #selector(calibrate))
                add(tools, "重载核心", #selector(reloadCore))
                add(tools, "本次运行记录诊断日志", #selector(toggleTrace)).state = Trace.enabled ? .on : .off
            }
        } else {
            let settingsTitle = chat == nil ? "停止共享并打开日常设置…" : "结束文字会话并打开日常设置…"
            add(options, phase == .idle ? "取消任务并打开日常设置…" : settingsTitle, #selector(settings), enabled: picker == nil)
            if phase == .live && source != nil && source?.page == nil && prefs.allowClick {
                let privacy = group(options, "隐私与权限")
                for entry in locator.scope.entries {
                    let duration = locator.scope.temporary.contains(entry.url) ? "本次任务" : "本次会话"
                    let item = privacy.addItem(withTitle: entry.url.deletingPathExtension().lastPathComponent + " · " + duration, action: nil, keyEquivalent: "")
                    item.isEnabled = false; item.toolTip = entry.url.path
                }
                if locator.scope.entries.isEmpty {
                    privacy.addItem(withTitle: "尚未授权应用", action: nil, keyEquivalent: "").isEnabled = false
                }
                add(privacy, "结束会话并清除全部应用授权", #selector(stopSharing))
            }
        }
        menu.addItem(.separator()); add(menu, "退出 Qura", #selector(quit))
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.isFlipped ? button.bounds.maxY + 4 : -4), in: button)
    }
}
