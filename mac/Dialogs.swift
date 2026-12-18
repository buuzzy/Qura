import AppKit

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
        run(dialog("先试试 Qura", "看看长回答如何展开和回看。演示不用密钥，不读取主屏或麦克风。连接服务后，再由你决定何时共享。", actions: ["看演示", "连接服务", "稍后"]))
    }

    static func simple(_ current: Preferences) throws -> Preferences? {
        let fresh = UserDefaults.standard.data(forKey: "models.v1") == nil
        let box = dialog("偏好设置", "当前：\(current.liveTitle) 对话 · \(current.primaryTitle) 定位。更换服务会进入下一步，不会自动开始共享。", actions: ["继续", "取消"])
        let fields = Fields(frame: NSRect(x: 0, y: 0, width: 358, height: 172))
        let defaults = UserDefaults.standard
        let choices = [fresh ? "暂不连接，只调显示" : "保持当前服务", "通义千问 · 对话和定位", "Gemini · 保留当前定位", "自定义模型与密钥"]
        let service = fields.choice("服务", choices, choices[fresh ? 1 : 0], y: 0)
        let sound = fields.check("播放语音回复", on: current.sound, y: 34)
        let subtitles = fields.check("自动显示字幕", on: !defaults.bool(forKey: "hideCaptions"), y: 63)
        let size = fields.choice("字幕大小", ["标准", "大字"], defaults.bool(forKey: "largeCaptions") ? "大字" : "标准", y: 93)
        let action = fields.choice("屏幕操作", ["仅圈出位置", "默认确认后操作"], current.allowClick ? "默认确认后操作" : "仅圈出位置", y: 129)
        box.accessoryView = fields
        guard run(box) == .alertFirstButtonReturn else { return nil }
        var next = current
        next.sound = sound.state == .on; next.allowClick = action.indexOfSelectedItem == 1
        switch service.indexOfSelectedItem {
        case 1, 2:
            let ali = service.indexOfSelectedItem == 1
            let key: Secret = ali ? .ali : .google
            let info = ali ? "使用同一把百炼密钥对话和定位。业务空间 ID 必填，地域须匹配。" : "先连接 Gemini 对话。定位保留 \(next.primaryTitle)，需要对应密钥，可在高级设置配置。"
            let setup = dialog(ali ? "连接通义千问" : "连接 Gemini", info + "\n密钥仅存本机钥匙串，留空沿用已有值。服务可能计费。", actions: ["保存", "取消"])
            let form = Fields(frame: NSRect(x: 0, y: 0, width: 358, height: ali ? 112 : 38))
            let input = NSSecureTextField(frame: .zero)
            form.put(input, at: 0, heading: key.title + " Key")
            defer { input.stringValue = "" }
            let space = NSTextField(string: current.workspace)
            var region: NSPopUpButton?
            if ali {
                region = form.choice("地域", Models.regions, next.region, y: 35)
                form.put(space, at: 72, heading: "业务空间 ID")
            }
            setup.accessoryView = form
            guard run(setup, first: input) == .alertFirstButtonReturn else { return nil }
            if ali {
                next.live = Models.ali[0]; next.primary = "qwen"
                next.region = region?.titleOfSelectedItem ?? ""
                next.workspace = space.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                _ = try next.aliyunHost(requireSpace: true)
            } else { next.live = Models.google[0] }
            let value = try Secret.checked(input.stringValue)
            if value.isEmpty { _ = try key.read() } else { try key.save(value) }
        case 3:
            guard let custom = try settings(next) else { return nil }
            next = custom
        default: break
        }
        defaults.set(subtitles.state != .on, forKey: "hideCaptions")
        defaults.set(size.indexOfSelectedItem == 1, forKey: "largeCaptions")
        if fresh && service.indexOfSelectedItem == 0 { return nil }
        next.save()
        return next
    }

    static func settings(_ current: Preferences) throws -> Preferences? {
        let box = dialog("Qura 设置", "密钥仅存本机钥匙串，留空保留原值。切换模型无需重新编译。",
                         actions: ["保存", "取消"])
        let fields = Fields(frame: NSRect(x: 0, y: 0, width: 398, height: 388))
        let live = fields.choice("实时视听", Models.google + Models.ali, current.live, y: 0)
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
        let speaker = fields.check("播放语音回复（建议戴耳机）", on: current.sound, y: 303)
        let clicks = fields.check("开启屏幕操作，默认需要我按按钮确认", on: current.allowClick, y: 331)
        let hint = NSTextField(labelWithString: "需辅助功能。连续操作请从“更多”选择应用或框选本地网页。")
        hint.font = .systemFont(ofSize: 11.5); hint.textColor = .secondaryLabelColor
        fields.put(hint, at: 361)
        box.accessoryView = fields
        defer { for (_, field) in secrets { field.stringValue = "" } }
        guard run(box) == .alertFirstButtonReturn else { return nil }
        var next = current
        next.live = live.titleOfSelectedItem ?? ""
        next.primary = primary.indexOfSelectedItem == 0 ? "holo" : "qwen"
        next.holo = holo.titleOfSelectedItem ?? ""
        next.qwen = vl.titleOfSelectedItem ?? ""
        next.region = region.titleOfSelectedItem ?? ""
        next.workspace = workspace.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        next.sound = speaker.state == .on; next.allowClick = clicks.state == .on
        guard next.valid else { throw Problem("protocol") }
        _ = try next.aliyunHost(requireSpace: next.live.hasPrefix("qwen3.8-"))
        for (_, field) in secrets { _ = try Secret.checked(field.stringValue) }
        for (key, field) in secrets { try key.save(field.stringValue) }
        next.save()
        return next
    }

    static func forgetKey() throws -> Bool {
        let box = dialog("从钥匙串移除一把 Key？", "只移除 Qura 保存的本机副本，不会撤销服务商端的密钥。",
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

    static func pageConsent(_ p: Preferences) -> Bool {
        let box = dialog("框选本地网页", "请用主屏浏览器直接打开可信的 .html 文件（file://），拖框只选网页内容，不含地址栏。右键取消。\n\n本机按窗口过滤并裁剪，只把框内画面和麦克风发给 \(p.live)。定位用框内清晰截图发给 \(p.primaryModel)，拖动会定位两次，可能计费。\n\n每项任务首次操作由你确认，之后框内最多共 8 步、90 秒。画布控件可能无法识别，勿框入敏感内容。Control + Option + Q 停止共享。", actions: ["开始框选", "取消"])
        return run(box) == .alertFirstButtonReturn
    }

    static func consent(_ p: Preferences) -> (approved: Bool, remember: Bool) {
        let cost = p.primary == "qwen" ? "Qwen VL 高清输入可能增加用量。" : ""
        let box = dialog("共享主屏和麦克风？", "声音和主屏画面（约每秒一帧）会发给 \(p.live)。每次定位另发清晰截图和目标描述给 \(p.primaryModel)，拖动会用同图定位两次。\(cost)\n\n请先关闭敏感内容。模型可能计费；按红色停止键结束，本次最多 10 分钟。启用操作时也可按 Control + Option + Q 停止。",
                         actions: ["开始共享", "取消"])
        box.showsSuppressionButton = true
        box.suppressionButton?.title = "本次运行、相同设置下不再提示"
        let accepted = run(box) == .alertFirstButtonReturn
        return (accepted, accepted && box.suppressionButton?.state == .on)
    }

    static func probe(_ p: Preferences) -> Probe? {
        let box = dialog("定位测试", "上传一张主屏截图，不用麦克风。单模型发给 \(p.primaryModel)；同图对比同时发给 Holo 与 Qwen VL，分别计费，只预览。Qwen VL 使用高清输入，可能增加用量。请先关闭敏感内容。",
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
