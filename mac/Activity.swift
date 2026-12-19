import AppKit

/// Only locally observed stages enter this stream. Never store packets, window
/// titles, AX values, coordinates, screenshots, or provider identifiers here.
struct ActivityEvent: Equatable {
    enum Stage: String {
        case goal = "收到任务提议", locating = "正在定位", located = "已取得候选落点"
        case review = "等待你确认", checking = "正在复核目标", preparing = "准备操作"
        case native = "正在调用系统", accepted = "系统已受理或应用已在前台", dispatched = "已发出窗口操作"
        case posted = "已发出鼠标事件", observing = "正在获取新画面"
        case foreground = "已核对前台应用", focused = "已核对前台窗口"
        case writing = "已请求写入，等待核对", entered = "已核对输入内容，未按回车"
        case navigated = "已核对浏览器文档变化", settling = "等待界面稳定"
        case changed = "落点附近有变化", otherChange = "窗口其他区域有变化"
        case unchanged = "落点附近无明显变化", unknown = "结果待核对"
        case refreshed = "这一步未执行，已重新观察窗口"
        case waiting = "等待下一步决策", preview = "仅预览，未操作"
        case rejected = "请求被拒绝", unavailable = "操作不可用", stale = "目标已失效"
        case timeout = "等待超时", partial = "已发出操作，未能复核"
        case cancelled = "已取消后续操作", interrupted = "语音打断，已停止后续操作"
        case paused = "任务已暂停", resumed = "已重新核对，继续任务"
        case takenOver = "你已接管，本次会话不再操作"
        case focusLost = "原窗口已变化，本次会话不再操作"
        case revoked = "请求已撤销", ended = "任务已结束，请核对结果", stopped = "连续操作已停止"
        case limit = "已达操作上限", missing = "未取得有效落点"
        case edited = "本机工作区版本已更新", exported = "已核对导出文件", background = "已核对主屏背景"
        case inspected = "已读取作品状态", presented = "已请求预览", sharing = "已请求分享选项，未代发"

        static func observation(_ value: String) -> Self {
            switch value {
            case "refreshed": return .refreshed
            case "background": return .checking
            case "uncertain": return .unknown
            case "focused": return .focused
            case "entered": return .entered
            case "navigated": return .navigated
            case "window_changed": return .otherChange
            case "changed": return .changed
            case "unchanged": return .unchanged
            default: return .unknown
            }
        }
        var caution: Bool {
            switch self {
            case .review, .unchanged, .unknown, .rejected, .unavailable, .stale, .timeout,
                 .partial, .cancelled, .interrupted, .takenOver, .focusLost, .paused, .revoked, .stopped, .limit, .missing: return true
            default: return false
            }
        }
    }
    let localID: UUID
    let step: Int?
    let action: String
    let stage: Stage
    var title: String { (step.map { "第 \($0) 步  ·  " } ?? "") + action }

    @MainActor static func label(_ value: String) -> String {
        let s = value.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.unicodeScalars.count <= 96, ClickGuard.eligible(value), ClickGuard.eligible(s),
              s.range(of: #"(?i)@|[/\\]|\.[a-z]{2,}\b|[0-9][0-9 -]{3,}[0-9]|[a-z0-9_-]{20,}|token|secret|api[ _-]?key|bearer|密钥|身份证|银行卡|手机号码"#, options: .regularExpression) == nil
        else { return "（内容已隐藏）" }
        return String(s.prefix(48)) + (s.count > 48 ? "…" : "")
    }
}

struct ActivityLog {
    struct Entry {
        let time: Date
        let event: ActivityEvent
    }
    enum Mode: String, CaseIterable {
        case expanded, compact, hidden
        var title: String {
            switch self {
            case .expanded: return "展开时间轴"
            case .compact: return "收起为最新一条"
            case .hidden: return "不展示"
            }
        }
    }
    static let limit = 160
    private(set) var entries: [Entry] = []
    private(set) var unread = 0
    private(set) var paused = false
    private(set) var mode: Mode
    init(mode: Mode) { self.mode = mode }
    mutating func select(_ next: Mode) { mode = next; follow() }
    mutating func pause() { if mode == .expanded { paused = true } }
    mutating func follow() { paused = false; unread = 0 }
    mutating func append(_ event: ActivityEvent, at time: Date = Date()) -> Bool {
        guard entries.last?.event != event else { return false }
        if entries.count == Self.limit { entries.removeFirst() }
        entries.append(Entry(time: time, event: event))
        if paused { unread += 1 }
        return true
    }
    // All rectangles are in Cocoa screen coordinates. Keep the entire drag
    // corridor, approval bar and visible answer panel clear, or yield the space.
    static func placement(size: CGSize, anchor: CGRect, screen: CGRect, excluding: [CGRect]) -> CGRect? {
        let box = screen.insetBy(dx: 8, dy: 8)
        guard box.width >= size.width, box.height >= size.height else { return nil }
        let right = box.maxX - size.width, top = box.maxY - size.height
        let xs = [anchor.maxX + 10, anchor.minX - size.width - 10, right, box.minX, anchor.midX - size.width / 2]
        let ys = [anchor.maxY - size.height, anchor.minY - size.height - 10, anchor.maxY + 10, top, box.minY]
        for y in ys {
            for x in xs {
                let r = CGRect(x: min(right, max(box.minX, x)), y: min(top, max(box.minY, y)), width: size.width, height: size.height)
                if !([anchor] + excluding).contains(where: { $0.insetBy(dx: -6, dy: -6).intersects(r) }) { return r }
            }
        }
        return nil
    }
}

@MainActor private final class ActivityRows: NSView {
    override var isFlipped: Bool { true }
}

@MainActor final class ActivityPanel: NSObject {
    private static let preference = "activityMode.v1"
    private weak var anchor: NSPanel?
    private let panel = FloatingPanel(size: CGSize(width: 352, height: 94), interactive: true)
    private let heading = NSTextField(labelWithString: "操作记录")
    private let resize = NSButton(), hideButton = NSButton(), latest = NSButton()
    private let scroll = NSScrollView(frame: .zero)
    private let rows = ActivityRows(frame: .zero)
    private let clock = DateFormatter()
    private var log: ActivityLog
    private var renderedCount = 0
    private var redraw: Task<Void, Never>?
    private var requested = false
    private var target: CGRect?
    var answerFrame: () -> CGRect? = { nil }
    var mode: ActivityLog.Mode { log.mode }
    private let width: CGFloat = 352, strideY: CGFloat = 50

    init(anchor: NSPanel) {
        let saved = UserDefaults.standard.string(forKey: Self.preference) ?? ""
        log = ActivityLog(mode: ActivityLog.Mode(rawValue: saved) ?? .compact)
        self.anchor = anchor
        super.init()
        clock.locale = Locale(identifier: "en_US_POSIX"); clock.dateFormat = "HH:mm:ss"
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isMovableByWindowBackground = false
        let root = NSView(frame: CGRect(origin: .zero, size: panel.frame.size))
        root.wantsLayer = true; root.layer?.cornerRadius = 17
        root.layer?.backgroundColor = NSColor(white: 0.105, alpha: 0.98).cgColor
        panel.contentView = root
        heading.font = .systemFont(ofSize: 13, weight: .semibold); heading.textColor = .white
        root.addSubview(heading)
        for (button, title, action) in [(resize, "展开", #selector(fold)), (hideButton, "不展示", #selector(hideActivity)), (latest, "最新", #selector(follow))] {
            button.title = title; button.target = self; button.action = action
            button.isBordered = false; button.refusesFirstResponder = true
            button.font = .systemFont(ofSize: 12, weight: .medium); button.contentTintColor = .systemMint
            root.addSubview(button)
        }
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay; scroll.autohidesScrollers = true
        scroll.documentView = rows; root.addSubview(scroll)
        let nc = NotificationCenter.default
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            nc.addObserver(self, selector: #selector(moved(_:)), name: name, object: anchor)
        }
        nc.addObserver(self, selector: #selector(reading(_:)), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        nc.addObserver(self, selector: #selector(scrolled(_:)), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
    }
    func clear() {
        redraw?.cancel(); redraw = nil
        requested = false; target = nil; panel.orderOut(nil)
        log = ActivityLog(mode: mode); renderedCount = 0
        rows.subviews.forEach { $0.removeFromSuperview() }
    }
    func select(_ next: ActivityLog.Mode, showEmpty: Bool = true) {
        log.select(next); UserDefaults.standard.set(next.rawValue, forKey: Self.preference)
        requested = next != .hidden && (showEmpty || !log.entries.isEmpty)
        if requested { render() } else { panel.orderOut(nil) }
    }
    func toggle() { select(requested && mode == .expanded ? .compact : .expanded) }
    func append(_ event: ActivityEvent) {
        guard log.append(event), mode != .hidden else { return }
        requested = true
        if log.paused { updateLatest(); return }
        // Never build rows synchronously inside the mouse driver's didPost.
        guard redraw == nil else { return }
        redraw = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.redraw = nil
            if self.requested && !self.log.paused { self.render() }
        }
    }
    @objc private func fold() { toggle() }
    @objc private func hideActivity() { select(.hidden) }
    @objc private func follow() { log.follow(); render() }
    @objc private func reading(_ note: Notification) { log.pause() }
    @objc private func scrolled(_ note: Notification) {
        if log.paused && rows.bounds.maxY - scroll.documentVisibleRect.maxY <= 3 { follow() }
    }
    @objc private func moved(_ note: Notification) { position() }
    func avoid(_ area: CGRect?) { target = area; position() }
    func position() {
        guard requested, mode != .hidden, let anchor, let screen = anchor.screen?.visibleFrame,
              let frame = ActivityLog.placement(size: panel.frame.size, anchor: anchor.frame, screen: screen,
                  excluding: [target, answerFrame()].compactMap({ $0 })) else {
            if panel.isVisible { panel.orderOut(nil) }; return
        }
        if frame != panel.frame { panel.setFrame(frame, display: true) }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
    private func updateLatest() { latest.title = log.unread == 0 ? "最新" : "最新 +\(log.unread)" }
    private func render() {
        let full = mode == .expanded
        let h: CGFloat = full ? 344 : 94
        panel.setContentSize(CGSize(width: width, height: h))
        heading.frame = CGRect(x: 16, y: h - 30, width: 142, height: 19)
        heading.stringValue = full ? "操作记录  ·  本次" : "最新操作"
        resize.title = full ? "收起" : "展开"
        latest.isHidden = !full; updateLatest()
        latest.frame = CGRect(x: 145, y: h - 34, width: 82, height: 26)
        resize.frame = CGRect(x: 228, y: h - 34, width: 48, height: 26)
        hideButton.frame = CGRect(x: 278, y: h - 34, width: 62, height: 26)
        scroll.frame = CGRect(x: 10, y: 6, width: width - 20, height: h - 44)
        let visible = log.entries.suffix(full ? ActivityLog.limit : 1)
        // Only append new rows in the common case. Rebuild when switching
        // modes, evicting the oldest entry, or replacing the empty state.
        if !full || renderedCount == 0 || renderedCount >= visible.count || visible.count == ActivityLog.limit {
            rows.subviews.forEach { $0.removeFromSuperview() }; renderedCount = 0
        }
        rows.setFrameSize(CGSize(width: scroll.contentSize.width, height: max(scroll.contentSize.height, CGFloat(visible.count) * strideY)))
        func label(_ string: String, x: CGFloat, y: CGFloat, w: CGFloat, color: NSColor, font: NSFont) {
            let field = NSTextField(labelWithString: string)
            field.frame = CGRect(x: x, y: y, width: w, height: 19)
            field.font = font; field.textColor = color; field.lineBreakMode = .byTruncatingTail
            field.toolTip = string; rows.addSubview(field)
        }
        if visible.isEmpty {
            label("还没有操作。收到操作请求后会在这里显示。", x: 5, y: 12, w: 315, color: .secondaryLabelColor, font: .systemFont(ofSize: 13))
        }
        for (index, entry) in visible.enumerated().dropFirst(renderedCount) {
            let y = CGFloat(index) * strideY, e = entry.event
            label(clock.string(from: entry.time), x: 5, y: y + 5, w: 68, color: .secondaryLabelColor, font: .monospacedDigitSystemFont(ofSize: 11, weight: .regular))
            label(e.title, x: 76, y: y + 3, w: 244, color: .white, font: .systemFont(ofSize: 13, weight: .medium))
            label(e.stage.rawValue, x: 76, y: y + 23, w: 244, color: e.stage.caution ? .systemOrange : .systemMint, font: .systemFont(ofSize: 12))
        }
        renderedCount = full ? visible.count : 0
        scroll.contentView.scroll(to: CGPoint(x: 0, y: max(0, rows.frame.height - scroll.contentSize.height)))
        scroll.reflectScrolledClipView(scroll.contentView); position()
    }
}
