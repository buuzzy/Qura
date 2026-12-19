import AppKit
import ServiceManagement

struct Probe {
    let target: String
    let compare: Bool
    let click: Bool
    var front: pid_t? = nil
    var packet: Packet { ["type": "probe", "target": target, "compare": compare, "click": click] }
}

@MainActor private final class Fields: NSView {
    override var isFlipped: Bool { true }
    func put(_ view: NSView, at y: CGFloat, height: CGFloat = 24, heading: String = "") {
        let left: CGFloat = heading.isEmpty ? 0 : 100
        if !heading.isEmpty {
            let title = NSTextField(labelWithString: heading)
            title.textColor = .secondaryLabelColor
            title.frame = NSRect(x: 0, y: y + 3, width: 98, height: 21)
            addSubview(title)
            view.setAccessibilityLabel(heading)
        }
        view.frame = NSRect(x: left, y: y, width: bounds.width - left, height: height)
        addSubview(view)
    }
    func choice(_ heading: String, _ options: [String], _ value: String, y: CGFloat) -> NSPopUpButton {
        let pop = NSPopUpButton(frame: .zero, pullsDown: false)
        pop.addItems(withTitles: options); pop.selectItem(withTitle: value)
        put(pop, at: y, height: 26, heading: heading)
        return pop
    }
    func check(_ title: String, on: Bool, y: CGFloat) -> NSButton {
        let box = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        box.state = on ? .on : .off
        put(box, at: y)
        return box
    }
}

@MainActor enum Dialogs {
    private static func dialog(_ title: String, _ text: String, actions: [String]) -> NSAlert {
        let box = NSAlert()
        box.messageText = title; box.informativeText = text
        if let icon = NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: "Qura") {
            box.icon = icon
        }
        for title in actions { box.addButton(withTitle: title) }
        box.buttons.last?.keyEquivalent = "\u{1b}"
        return box
    }

    /// These are the only windows that activate Qura. Finish text editing before
    /// capturing anything, and never replace an unrelated app newly selected by the user.
    private static func run(_ box: NSAlert, first: NSView? = nil) -> NSApplication.ModalResponse {
        let other = NSWorkspace.shared.frontmostApplication
        NSApp.activate()
        box.window.level = .modalPanel
        if let first { box.window.initialFirstResponder = first }
        let answer = box.runModal()
        box.window.orderOut(nil)
        if NSApp.isActive, let other, other.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            _ = other.activate(options: [])
        }
        return answer
    }

    static func welcome() -> NSApplication.ModalResponse {
        run(dialog("你想怎样使用 Qura？", "实时语音需要连接服务，设置后不会自动共享。也可以用自己的本地或远程模型进行文字对话，或先看离线演示。", actions: ["连接实时语音", "使用自己的模型", "看演示", "稍后"]))
    }

    static func daily(_ current: Preferences, mode: ActivityLog.Mode) -> (Preferences, ActivityLog.Mode)? {
        let box = dialog("日常设置", "关闭电脑操作时，Qura 只回答和指示位置。开启后需要辅助功能权限，首次操作应用时会询问你。", actions: ["保存", "取消"])
        let fields = Fields(frame: NSRect(x: 0, y: 0, width: 350, height: 208))
        let defaults = UserDefaults.standard
        let sound = fields.check("播放语音回复", on: current.sound, y: 0)
        let subtitles = fields.check("自动显示字幕", on: !defaults.bool(forKey: "hideCaptions"), y: 32)
        let size = fields.choice("字幕大小", ["标准", "大字"], defaults.bool(forKey: "largeCaptions") ? "大字" : "标准", y: 64)
        let action = fields.check("允许 Qura 操作电脑", on: current.allowClick, y: 102)
        let modes = ActivityLog.Mode.allCases
        let display = fields.choice("操作记录", modes.map { $0.title }, mode.title, y: 134)
        let service = SMAppService.mainApp
        let status = service.status
        let requested = status == .enabled || status == .requiresApproval
        let login = fields.check(status == .requiresApproval ? "登录时启动 Qura（等待系统批准）" : "登录时启动 Qura", on: requested, y: 172)
        box.accessoryView = fields
        guard run(box) == .alertFirstButtonReturn, modes.indices.contains(display.indexOfSelectedItem) else { return nil }
        var next = current
        next.sound = sound.state == .on; next.allowClick = action.state == .on
        defaults.set(subtitles.state != .on, forKey: "hideCaptions")
        defaults.set(size.indexOfSelectedItem == 1, forKey: "largeCaptions")
        next.saveDaily()
        let wanted = login.state == .on
        if wanted != requested {
            do {
                if wanted { try service.register() } else { try service.unregister() }
            } catch {
                if service.status != .requiresApproval {
                    _ = run(dialog("登录项未能更改", "其他偏好已保存。请在系统设置的“登录项”中检查 Qura。", actions: ["知道了"]))
                    return (next, modes[display.indexOfSelectedItem])
                }
            }
        }
        if wanted && service.status == .requiresApproval {
            if run(dialog("还需要系统批准", "请在系统设置的“登录项”中允许 Qura。登录时启动不会自动共享屏幕。", actions: ["打开登录项", "稍后"])) == .alertFirstButtonReturn {
                SMAppService.openSystemSettingsLoginItems()
            }
        } else if wanted != (service.status == .enabled) || (!wanted && service.status == .requiresApproval) {
            _ = run(dialog("请检查登录项", "系统尚未确认这项更改，其他偏好已保存。", actions: ["知道了"]))
        }
        return (next, modes[display.indexOfSelectedItem])
    }

    static func chatConnection(allowActions: Bool) throws -> ChatConnection? {
        let control = allowActions ? "\n\n允许操作后发送授权窗口的控件名称、层级与状态。可选向同一服务发送任务画面并请求视觉定位。可返回画布对象标识、位置和样式，不含标签文字。发送草稿原文需另行确认。执行时本机会检测点击、滚动和最近按键时间，不读取按键内容。选择“我来操作”后，本次仅文字问答。" : ""
        let box = dialog("使用自己的模型", "兼容 Chat Completions。向此地址发送测试样例、输入及最近四轮问答，不发送声音，默认不发送画面。连接测试最多两次，服务商可能计费。密钥仅本次使用。" + control, actions: ["测试并连接", "取消"])
        let fields = Fields(frame: NSRect(x: 0, y: 0, width: 394, height: 170))
        let base = NSTextField(string: "http://127.0.0.1:11434/v1")
        let model = NSTextField(string: ""), key = NSSecureTextField(frame: .zero)
        defer { key.stringValue = "" }
        key.placeholderString = "无密钥可留空"
        fields.put(base, at: 0, heading: "服务地址")
        fields.put(model, at: 34, heading: "模型名称")
        fields.put(key, at: 68, heading: "API Key")
        let actions = fields.check(allowActions ? "允许桌面操作和作品编辑，发送控件与作品状态" : "仅文字问答（电脑操作已关闭）", on: false, y: 104)
        actions.isEnabled = allowActions
        let vision = fields.check("允许发送任务画面（需同时允许桌面操作）", on: false, y: 136)
        vision.isEnabled = allowActions
        box.accessoryView = fields
        guard run(box, first: model) == .alertFirstButtonReturn else { return nil }
        return try ChatConnection(base: base.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                                  model: model.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                                  key: key.stringValue, desktop: allowActions && actions.state == .on, vision: vision.state == .on)
    }

    static func typedRequest(_ detail: String) -> String? {
        let box = dialog("输入文字", detail, actions: ["发送", "取消"])
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 26))
        input.placeholderString = "输入一句话（最多 240 字）"
        box.accessoryView = input
        guard run(box, first: input) == .alertFirstButtonReturn else { return nil }
        return input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func connect(_ current: Preferences) throws -> Preferences? {
        let saved = Preferences.configured().map { "已配置：\($0.liveTitle)。" } ?? ""
        let choice = run(dialog("选择对话服务", saved + "测试版使用你自己的密钥，服务商可能计费。通义千问可以同时提供对话和画面定位。", actions: ["通义千问", "Gemini", "取消"]))
        guard choice == .alertFirstButtonReturn || choice == .alertSecondButtonReturn else { return nil }
        let ali = choice == .alertFirstButtonReturn
        let key: Secret = ali ? .ali : .google
        let visual: Secret = current.primary == "holo" ? .holo : .ali
        let info = ali ? "请填写百炼密钥，地域和业务空间须与服务商一致。" : "Gemini 用于对话。需要用画面定位时还需 \(visual.title) 密钥，可稍后补填。"
        let setup = dialog(ali ? "连接通义千问" : "连接 Gemini", info + "\n密钥仅存本机钥匙串，留空沿用已有值。首次对话时验证连接。", actions: ["保存", "取消"])
        let form = Fields(frame: NSRect(x: 0, y: 0, width: 358, height: ali ? 105 : 72))
        let input = NSSecureTextField(frame: .zero), extra = NSSecureTextField(frame: .zero)
        defer { input.stringValue = ""; extra.stringValue = "" }
        form.put(input, at: 0, heading: key.title + " 密钥")
        let space = NSTextField(string: current.workspace)
        var region: NSPopUpButton?
        if ali {
            region = form.choice("地域", ["北京", "新加坡"], current.region == Models.regions[0] ? "北京" : "新加坡", y: 35)
            form.put(space, at: 70, heading: "业务空间 ID")
        } else {
            extra.placeholderString = "选填，用于画面定位"
            form.put(extra, at: 35, heading: visual.title + " 密钥")
        }
        setup.accessoryView = form
        guard run(setup, first: input) == .alertFirstButtonReturn else { return nil }
        var next = current
        if ali {
            if next.isGoogle { next.selectPreset(Models.ali[0]) }
            next.primary = "qwen"
            guard let index = region?.indexOfSelectedItem, Models.regions.indices.contains(index) else { throw Problem("space") }
            next.region = Models.regions[index]
            next.workspace = space.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try next.aliyunHost(requireSpace: next.requiresWorkspace)
        } else if !next.isGoogle { next.selectPreset(Models.google[0]) }
        let value = try Secret.checked(input.stringValue)
        let optional = try Secret.checked(extra.stringValue)
        if value.isEmpty { _ = try key.read() } else { try key.save(value) }
        if !ali && !optional.isEmpty { try visual.save(optional) }
        next.save()
        return next
    }

    static func settings(_ current: Preferences) throws -> Preferences? {
        let box = dialog("开发者 · 模型与密钥", "密钥仅存本机钥匙串，留空保留原值。切换模型无需重新编译。",
                         actions: ["保存", "取消"])
        let fields = Fields(frame: NSRect(x: 0, y: 0, width: 398, height: 336))
        let custom = ["Gemini 协议 · 自定义", "通义实时协议 · 自定义"]
        let selected = current.explicitProtocol == nil ? current.live : custom[current.isGoogle ? 0 : 1]
        let live = fields.choice("实时视听", Models.google + Models.ali + custom, selected, y: 0)
        let model = NSTextField(string: current.explicitProtocol == nil ? "" : current.live)
        model.placeholderString = "仅自定义时填写，不含服务地址"
        fields.put(model, at: 300, heading: "自定义型号")
        let primary = fields.choice("默认定位", ["Holo", "Qwen VL"], current.primaryTitle, y: 33)
        let holo = fields.choice("Holo 型号", Models.holo, current.holo, y: 66)
        let vl = fields.choice("Qwen 视觉", Models.vl, current.qwen, y: 99)
        let region = fields.choice("百炼地域", Models.regions, current.region, y: 132)
        let workspace = NSTextField(string: current.workspace)
        workspace.placeholderString = "业务空间 ID（Qwen 3.8 必填）"
        fields.put(workspace, at: 165, heading: "业务空间")
        var secrets: [(Secret, NSSecureTextField)] = []
        for (i, key) in Secret.allCases.enumerated() {
            let field = NSSecureTextField(frame: .zero)
            field.placeholderString = "输入新 Key，留空不改"
            fields.put(field, at: 201 + CGFloat(i) * 32, heading: key.title + " Key")
            secrets.append((key, field))
        }
        box.accessoryView = fields
        defer { for (_, field) in secrets { field.stringValue = "" } }
        guard run(box) == .alertFirstButtonReturn else { return nil }
        var next = current
        let name = live.titleOfSelectedItem ?? ""
        if let index = custom.firstIndex(of: name) {
            next.explicitProtocol = index == 0 ? .bidi : .omni
            next.live = model.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        } else { next.selectPreset(name) }
        next.primary = primary.indexOfSelectedItem == 0 ? "holo" : "qwen"
        next.holo = holo.titleOfSelectedItem ?? ""
        next.qwen = vl.titleOfSelectedItem ?? ""
        next.region = region.titleOfSelectedItem ?? ""
        next.workspace = workspace.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard next.valid else { throw Problem("protocol") }
        _ = try next.aliyunHost(requireSpace: next.requiresWorkspace)
        for (_, field) in secrets { _ = try Secret.checked(field.stringValue) }
        for (key, field) in secrets { try key.save(field.stringValue) }
        next.save()
        return next
    }

    static func forgetKey() throws -> Bool {
        let box = dialog("移除本机保存的服务密钥？", "只移除 Qura 保存的本机副本，不会撤销服务商端的密钥。",
                         actions: ["移除", "取消"])
        let fields = Fields(frame: NSRect(x: 0, y: 0, width: 300, height: 30))
        let pop = fields.choice("选择密钥", Secret.allCases.map { $0.title }, Secret.google.title, y: 0)
        box.accessoryView = fields
        box.buttons.first?.keyEquivalent = ""
        guard run(box) == .alertFirstButtonReturn, Secret.allCases.indices.contains(pop.indexOfSelectedItem)
        else { return false }
        try Secret.allCases[pop.indexOfSelectedItem].clear()
        return true
    }

    static func visualConnection() throws -> VisualConnection? {
        let box = dialog("自定义视觉定位", "仅在需要画面定位时，向此地址发送清晰截图和目标描述。需支持 Chat Completions 图片输入和 0–1000 归一化坐标。不会自动切换到其他服务。配置和密钥仅在本次运行有效。", actions: ["使用此服务", "取消"])
        let fields = Fields(frame: NSRect(x: 0, y: 0, width: 414, height: 136))
        let base = NSTextField(string: "http://127.0.0.1:11434/v1")
        let model = NSTextField(string: ""), key = NSSecureTextField(frame: .zero)
        defer { key.stringValue = "" }
        key.placeholderString = "无密钥可留空，不沿用其他服务密钥"
        fields.put(base, at: 0, heading: "服务地址")
        fields.put(model, at: 34, heading: "视觉模型")
        fields.put(key, at: 68, heading: "API Key")
        let formats = VisualConnection.Format.allCases
        let choice = fields.choice("坐标输出", formats.map { $0.title }, formats[0].title, y: 102)
        box.accessoryView = fields
        guard run(box, first: model) == .alertFirstButtonReturn, formats.indices.contains(choice.indexOfSelectedItem) else { return nil }
        return try VisualConnection(base: base.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                                    model: model.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                                    key: key.stringValue, format: formats[choice.indexOfSelectedItem])
    }

    static func pageConsent(_ p: Preferences, visual: VisualConnection? = nil) -> Bool {
        let box = dialog("框选本地网页", "请用主屏浏览器直接打开可信的 .html 文件（file://），拖框只选网页内容，不含地址栏。右键取消。\n\n本机按窗口过滤并裁剪，只把框内画面和麦克风发给 \(p.liveTitle)。定位用框内清晰截图发给 \(visual?.title ?? p.primaryTitle)，拖动会定位两次，可能计费。\n\n每项任务首次操作由你确认，之后框内最多共 8 步、90 秒。执行期间本机检测点击、滚动和最近按键时间，不读取按键内容。接管后只对话，仍会共享框选区域和麦克风。勿框入敏感内容。Control + Option + Q 停止共享。", actions: ["开始框选", "取消"])
        return run(box) == .alertFirstButtonReturn
    }

    static func consent(_ p: Preferences, visual: VisualConnection? = nil) -> (approved: Bool, remember: Bool) {
        let control = p.allowClick ? "提出任务后本机会直接开始执行，不再逐项弹出确认：在本任务已授权应用内连续导航、点击普通控件、悬停、滚动和填写空框。输入不按回车，应用可能即时联网。可向对话模型返回已授权前台或后台窗口的控件名称、类型、位置、层级、状态和临时编号，以及作品状态、画布对象标识、位置和样式。单独发送草稿原文、关闭窗口或标签页等操作仍需另行确认。执行和等待下一步时，本机检查窗口变化、点击、滚动和最近按键时间，不读取按键内容。动鼠标或键盘、语音打断或选“我来操作”后立即停止后续操作，按 Control + Option + Q 可紧急停止共享。" : "目前只回答和指示位置，不会操作电脑。"
        let box = dialog("共享主屏和麦克风？", "你的声音和整个主屏画面（通常每秒一帧，静止时可能降低频率）会发送给 \(p.liveTitle)。指定应用不会隐藏其他窗口。需要画面定位时，清晰截图和目标描述还会发送给 \(visual?.title ?? p.primaryTitle)。拖动需定位两次，服务可能计费。\n\n\(control)\n请先关闭敏感内容。点红色停止键结束共享，本次最多 10 分钟。",
                         actions: ["开始共享", "取消"])
        box.showsSuppressionButton = true
        box.suppressionButton?.title = "本次运行、相同设置下不再提示"
        let accepted = run(box) == .alertFirstButtonReturn
        return (accepted, accepted && box.suppressionButton?.state == .on)
    }

    static func approveTrace() -> Bool {
        run(dialog("开启本机诊断日志？", "本次运行将记录应用名称、操作阶段、坐标和错误信息。日志保存在 ~/Library/Logs/Qura/trace.jsonl，退出后不会自动删除。", actions: ["开启", "取消"])) == .alertFirstButtonReturn
    }

    static func help() {
        let choice = run(dialog("用语音操作 Mac", "点麦克风，确认共享后直接说出目标。Qura 会根据当前窗口和可用控件逐步操作。如需执行，请先在日常设置允许操作电脑。\n\n只想知道位置，可以问“搜索框在哪里？”\n\n暂停后说“继续”可请求重新核对。选“我来操作”后本次只能对话，不能恢复任务。两者都不会停止共享。点红色停止键结束共享并清除本次记录和应用授权。启用操作时也可按 Control + Option + Q。\n\n反馈时请写明操作、预期和实际结果，不要附上密钥或敏感画面。反馈入口需要仓库访问权限。", actions: ["打开反馈页面", "关闭"]))
        if choice == .alertFirstButtonReturn, let url = URL(string: "https://github.com/buuzzy/qura-macos/issues/new") {
            NSWorkspace.shared.open(url)
        }
    }

    static func probe(_ p: Preferences, visual: VisualConnection? = nil) -> Probe? {
        let box = dialog("定位测试", "上传一张主屏截图及目标描述，不用麦克风。单模型发给 \(visual?.title ?? p.primaryModel)；同图对比只发给预设的 Holo 与 Qwen VL，分别计费，只预览。请先关闭敏感内容。",
                         actions: ["单模型定位", "同图对比", "取消"])
        let fields = Fields(frame: NSRect(x: 0, y: 0, width: 380, height: p.allowClick ? 67 : 38))
        let target = NSTextField(string: "")
        target.placeholderString = "例如：当前窗口工具栏右侧的搜索按钮"
        target.setAccessibilityLabel("可见控件描述")
        fields.put(target, at: 3, height: 26)
        let want = p.allowClick ? fields.check("这一次请求单击（仅限单模型，仍须确认）", on: false, y: 36) : nil
        box.accessoryView = fields
        let answer = run(box, first: target)
        guard answer == .alertFirstButtonReturn || answer == .alertSecondButtonReturn else { return nil }
        let compare = answer == .alertSecondButtonReturn
        return Probe(target: target.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                     compare: compare, click: !compare && want?.state == .on)
    }
}
