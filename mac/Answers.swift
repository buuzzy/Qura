import AppKit

struct AnswerLog {
    struct Entry {
        let id: Int
        var text = ""
        var clipped = false
    }
    private(set) var entries: [Entry] = []
    mutating func append(_ id: Int, _ delta: String) {
        guard id > 0, id >= (entries.last?.id ?? 0), !delta.isEmpty else { return }
        if entries.last?.id != id {
            if entries.count >= 50 { entries.removeFirst() }
            entries.append(Entry(id: id))
        }
        let i = entries.count - 1
        guard !entries[i].clipped else { return }
        let room = 262144 - entries[i].text.utf8.count
        if delta.utf8.count > room {
            entries[i].clipped = true
            entries[i].text += "\n[回答超出本次回看上限]"
        } else { entries[i].text.append(contentsOf: delta) }
    }
}

@MainActor final class Answers: NSObject {
    private weak var anchor: NSPanel?
    private let panel = FloatingPanel(size: CGSize(width: 420, height: 160), interactive: true)
    private let scroll = NSScrollView(frame: .zero)
    private let text = NSTextView(frame: .zero)
    private let heading = NSTextField(labelWithString: "本次回答")
    private let previous = NSButton(), next = NSButton(), expand = NSButton(), copyButton = NSButton(), closeButton = NSButton()
    private var log = AnswerLog()
    private var index = 0
    private var expanded = false
    private var dismissed: Int?
    private var expiry: Task<Void, Never>?
    private var paused = false
    private var lastRendered: Int?
    private var demo = false
    var visibleFrame: CGRect? { panel.isVisible ? panel.frame : nil }
    var onLayout: () -> Void = {}

    init(anchor: NSPanel) {
        self.anchor = anchor
        super.init()
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isMovableByWindowBackground = false
        let root = NSView(frame: NSRect(origin: .zero, size: panel.frame.size))
        root.wantsLayer = true
        root.layer?.cornerRadius = 19
        root.layer?.backgroundColor = NSColor(white: 0.105, alpha: 0.98).cgColor
        panel.contentView = root
        heading.font = .systemFont(ofSize: 12, weight: .medium)
        heading.textColor = .secondaryLabelColor
        root.addSubview(heading)
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay; scroll.autohidesScrollers = true
        text.drawsBackground = false; text.isEditable = false; text.isSelectable = false
        text.isVerticallyResizable = true; text.isHorizontallyResizable = false
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.lineFragmentPadding = 0
        text.textColor = .white
        scroll.documentView = text; root.addSubview(scroll)
        for (button, title, action) in [(previous, "上一条", #selector(older)), (next, "最新", #selector(latest)),
            (expand, "看全文", #selector(resize)), (copyButton, "复制", #selector(copyReply)), (closeButton, "收起", #selector(dismiss))] {
            button.title = title; button.target = self; button.action = action
            button.isBordered = false; button.font = .systemFont(ofSize: 13, weight: .medium)
            button.contentTintColor = .systemMint; button.refusesFirstResponder = true
            root.addSubview(button)
        }
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(moved(_:)), name: NSWindow.didMoveNotification, object: anchor)
        nc.addObserver(self, selector: #selector(moved(_:)), name: NSWindow.didResizeNotification, object: anchor)
        nc.addObserver(self, selector: #selector(scrolled(_:)), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        nc.addObserver(self, selector: #selector(startScroll(_:)), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
    }
    @objc private func startScroll(_ note: Notification) { paused = true }
    @objc private func scrolled(_ note: Notification) {
        paused = text.bounds.maxY - scroll.documentVisibleRect.maxY > 4
        if !paused && !expanded { scheduleHide() }
    }
    @objc private func moved(_ note: Notification) { if panel.isVisible { position(); onLayout() } }
    private func position() {
        guard let anchor, let box = anchor.screen?.visibleFrame else { return }
        let a = anchor.frame, size = panel.frame.size
        let x = max(box.minX, min(a.midX - size.width / 2, box.maxX - size.width))
        let below = a.minY - size.height - 8
        let y = below >= box.minY ? below : a.maxY + 8
        panel.setFrameOrigin(NSPoint(x: x, y: max(box.minY, min(y, box.maxY - size.height))))
    }
    func append(_ id: Int, _ delta: String, show: Bool) {
        let old = log.entries.last?.id
        let selected = log.entries.indices.contains(index) ? log.entries[index].id : nil
        let reading = panel.isVisible && (paused || (expanded && selected != old))
        log.append(id, delta)
        guard log.entries.last?.id == id else { return }
        if reading, let selected, let i = log.entries.firstIndex(where: { $0.id == selected }) { index = i }
        else { index = log.entries.count - 1 }
        guard show, dismissed != id,
              panel.isVisible || !UserDefaults.standard.bool(forKey: "hideCaptions") else { return }
        if old != id && !reading { paused = false }
        drawReply(follow: !paused && index == log.entries.count - 1)
        scheduleHide()
    }
    func preview() {
        clear(); demo = true
        log.append(1, "你可以随时打断我，或点字幕按钮回看本次回答。")
        log.append(2, "飞书的搜索框在窗口上方，放大镜旁边。\n\n想找昨天收到的文件？先搜索文件名中的关键词，选择「文件」，再按发送人和日期筛选。\n\n如果不记得文件名，打开对应聊天，在聊天记录里选「文件」，从最近的记录往前找。\n\n这是一段示例字幕，没有读取你的屏幕或麦克风。")
        index = 1; drawReply(follow: false)
    }
    func toggle() { if panel.isVisible { dismiss() } else { open() } }
    func open() { expanded = true; latest() }
    func clear() {
        hide(); log = AnswerLog(); index = 0; dismissed = nil; lastRendered = nil; demo = false
        text.string = ""
    }
    func hide() {
        expiry?.cancel(); expiry = nil; panel.orderOut(nil); expanded = false; paused = false
        onLayout()
    }
    @objc private func dismiss() { dismissed = log.entries.last?.id; hide() }
    @objc private func older() { index = max(0, index - 1); expanded = true; paused = true; drawReply(follow: false) }
    @objc private func latest() {
        index = max(0, log.entries.count - 1); dismissed = nil; paused = false
        drawReply(follow: true); scheduleHide()
    }
    @objc private func resize() {
        expanded.toggle(); paused = expanded
        if expanded { lastRendered = nil }
        drawReply(follow: !expanded); scheduleHide()
    }
    @objc private func copyReply() {
        guard log.entries.indices.contains(index) else { return }
        let board = NSPasteboard.general
        board.clearContents()
        if board.setString(log.entries[index].text, forType: .string) { copyButton.title = "已复制" }
    }
    private func scheduleHide() {
        expiry?.cancel()
        guard !expanded, !demo else { return }
        expiry = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 12_000_000_000) } catch { return }
            guard let self, !self.expanded, !self.paused else { return }
            if self.panel.frame.contains(NSEvent.mouseLocation) { self.scheduleHide() }
            else { self.hide() }
        }
    }
    private func drawReply(follow: Bool) {
        let item = log.entries.indices.contains(index) ? log.entries[index] : nil
        let oldY = lastRendered == item?.id && panel.isVisible ? scroll.documentVisibleRect.minY : 0
        lastRendered = item?.id
        let font: CGFloat = UserDefaults.standard.bool(forKey: "largeCaptions") ? 18 : 15
        let w: CGFloat = expanded ? 440 : 420
        let width = w - 46
        let content = item?.text ?? "还没有回答。试着问：这个窗口里有什么？"
        if text.string != content { text.string = content; copyButton.title = "复制" }
        text.font = .systemFont(ofSize: font)
        text.setFrameSize(NSSize(width: width, height: 1))
        text.textContainer?.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        guard let layout = text.layoutManager, let container = text.textContainer else { return }
        layout.ensureLayout(for: container)
        let needed = ceil(layout.usedRect(for: container).height) + 8
        var available: CGFloat = 420
        if let a = anchor, let area = a.screen?.visibleFrame {
            available = max(a.frame.minY - area.minY, area.maxY - a.frame.maxY) - 12
        }
        let h = min(max(150, available), expanded ? 420 : min(198, max(128, needed + 82)))
        panel.setContentSize(NSSize(width: w, height: h)); position()
        heading.frame = NSRect(x: 20, y: h - 33, width: w - 102, height: 19)
        heading.stringValue = (demo ? "离线演示" : "本次回答") + (item == nil ? "" : "   \(index + 1) / \(log.entries.count)")
        closeButton.frame = NSRect(x: w - 68, y: h - 36, width: 53, height: 26)
        scroll.frame = NSRect(x: 20, y: 40, width: w - 40, height: h - 82)
        text.setFrameSize(NSSize(width: width, height: max(needed, scroll.contentSize.height)))
        let end = max(0, text.frame.height - scroll.contentSize.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: follow ? end : min(oldY, end)))
        scroll.reflectScrolledClipView(scroll.contentView)
        for (button, x) in [(expand, CGFloat(11)), (previous, 85), (next, 152), (copyButton, w - 78)] {
            button.frame = NSRect(x: x, y: 8, width: 65, height: 26)
        }
        expand.title = expanded ? "精简" : "看全文"
        previous.isEnabled = index > 0; next.isEnabled = item != nil; copyButton.isEnabled = item != nil
        if !panel.isVisible { panel.orderFrontRegardless() }
        onLayout()
    }
}
