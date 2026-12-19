import AppKit

/// None of the overlay windows activates Qura in place of the user's foreground app.
@MainActor class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        if ignoresMouseEvents { return frameRect }
        return super.constrainFrameRect(frameRect, to: screen)
    }
    convenience init(size: CGSize, interactive: Bool) {
        self.init(contentRect: CGRect(origin: .zero, size: size),
                   styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isFloatingPanel = true; hidesOnDeactivate = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false; backgroundColor = .clear
        ignoresMouseEvents = !interactive; hasShadow = interactive
        isMovableByWindowBackground = interactive
        animationBehavior = .none
    }
}

private extension NSColor {
    static var foam: NSColor { NSColor(srgbRed: 0.44, green: 0.95, blue: 0.80, alpha: 1) }
    static var lilac: NSColor { NSColor(srgbRed: 0.79, green: 0.70, blue: 1.0, alpha: 1) }
    static var ink: NSColor { NSColor(srgbRed: 0.071, green: 0.086, blue: 0.108, alpha: 1) }
}

/// White outer stroke and dark halo remain visible on both light and dark desktops.
@MainActor final class Guides {
    struct Mark {
        let spot: Spot
        let label: String
        var secondary = false
    }
    static func targetLabel(_ target: String) -> String {
        let safe = ActivityEvent.label(target)
        guard !safe.isEmpty, safe != "（内容已隐藏）" else { return "目标位置" }
        return safe.count > 14 ? String(safe.prefix(13)) + "…" : safe
    }
    static func bubble(at p: CGPoint, width: CGFloat, bounds: CGRect, secondary: Bool) -> CGRect? {
        guard bounds.width >= 40, bounds.height >= 72 else { return nil }
        let w = min(width, bounds.width - 8)
        let x = max(bounds.minX + 4, min(bounds.maxX - w - 4, p.x - w / 2))
        let gap: CGFloat = secondary ? 48 : 22
        let above = p.y + gap, below = p.y - gap - 22
        let y: CGFloat
        if above + 26 <= bounds.maxY { y = above }
        else if below >= bounds.minY + 4 { y = below }
        else if p.y + 48 <= bounds.maxY { y = p.y + 22 }
        else if p.y - 48 >= bounds.minY { y = p.y - 44 }
        else { return nil }
        return CGRect(x: x, y: y, width: w, height: 22)
    }
    private final class Canvas: NSView {
        var marks: [Mark] = []
        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            if marks.count == 2, marks[0].label.hasPrefix("起点") {
                let path = NSBezierPath()
                path.move(to: marks[0].spot.cocoa(bounds)); path.line(to: marks[1].spot.cocoa(bounds))
                path.lineWidth = 2; NSColor.foam.withAlphaComponent(0.8).setStroke(); path.stroke()
            }
            for mark in marks {
                let p = mark.spot.cocoa(bounds)
                let r: CGFloat = mark.secondary ? 16 : 11
                let tone: NSColor = mark.secondary ? .lilac : .foam
                let ring = NSBezierPath(ovalIn: NSRect(x: p.x - r, y: p.y - r, width: 2*r, height: 2*r))
                NSColor.black.withAlphaComponent(0.8).setStroke(); ring.lineWidth = 4; ring.stroke()
                tone.setStroke(); ring.lineWidth = 2.2; ring.stroke()
                let dot = NSBezierPath(ovalIn: NSRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4))
                dot.lineWidth = 1.5; NSColor.black.setStroke(); dot.stroke(); tone.setFill(); dot.fill()
                let attrs: [NSAttributedString.Key: Any] = [
                    .foregroundColor: tone, .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)]
                let label = mark.label as NSString
                let w = label.size(withAttributes: attrs).width + 16
                guard let bubble = Guides.bubble(at: p, width: w, bounds: bounds, secondary: mark.secondary) else { continue }
                NSColor.ink.withAlphaComponent(0.96).setFill()
                NSBezierPath(roundedRect: bubble, xRadius: 11, yRadius: 11).fill()
                label.draw(with: bubble.insetBy(dx: 8, dy: 3), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs, context: nil)
            }
        }
    }
    private var window: FloatingPanel?
    func show(_ marks: [Mark], on map: DisplayMap, viewport: CGRect? = nil) {
        clear()
        let rect = map.cocoaRect(viewport ?? map.quartz)
        let layer = FloatingPanel(size: rect.size, interactive: false)
        let canvas = Canvas(frame: CGRect(origin: .zero, size: rect.size))
        canvas.marks = marks
        layer.contentView = canvas
        layer.level = .floating
        layer.setFrame(rect, display: true)
        layer.orderFrontRegardless()
        window = layer
    }
    func clear() { window?.orderOut(nil); window = nil }
}

@MainActor private final class Glass: NSView {
    var hot = false
    var peak: CGFloat = 0
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let r: CGFloat = bounds.height > 58 ? 21 : 28
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.6, dy: 0.6), xRadius: r, yRadius: r)
        NSColor.ink.withAlphaComponent(0.97).setFill(); shape.fill()
        (hot ? NSColor.foam : NSColor.white).withAlphaComponent(hot ? 0.46 : 0.18).setStroke()
        shape.lineWidth = 1; shape.stroke()
        // Five level bars; only the live signal changes their amplitude.
        let heights: [CGFloat] = [7, 14, 20, 11, 6]
        for i in heights.indices {
            let h = hot ? heights[i] * (0.52 + peak * 0.95) : heights[i]
            NSColor.foam.withAlphaComponent(i == 0 || i == 4 ? 0.65 : 1).setFill()
            NSBezierPath(roundedRect: NSRect(x: 18 + CGFloat(i) * 5, y: 28 - h / 2,
                                             width: 3.2, height: h), xRadius: 1.6, yRadius: 1.6).fill()
        }
        (hot ? NSColor(srgbRed: 1, green: 0.52, blue: 0.5, alpha: 1) : .foam).setFill()
        NSBezierPath(ovalIn: NSRect(x: 201, y: 10, width: 36, height: 36)).fill()
        if bounds.height > 58 {
            NSColor.white.withAlphaComponent(0.12).setFill()
            NSRect(x: 16, y: 55, width: bounds.width - 32, height: 1).fill()
        }
    }
}

@MainActor private final class DragLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor private class PanelButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Bind to the job visible at mouse-down. A new prediction arriving between
/// mouse-down and mouse-up must never inherit the previous user's consent.
@MainActor private final class ReviewButton: PanelButton {
    var consent: (() -> Void)?
    private var held: (() -> Void)?
    override func mouseDown(with event: NSEvent) {
        guard event.type == .leftMouseDown, event.clickCount == 1 else { return }
        held = consent
        defer { held = nil }
        super.mouseDown(with: event)
    }
    @objc func releaseConsent() {
        let once = held; held = nil
        once?()
    }
}

struct Approval {
    let title: String
    let remember: (() -> Void)?
    let cancel: (() -> Void)?
    let perform: () -> Void
    init(title: String, remember: (() -> Void)? = nil, cancel: (() -> Void)? = nil, perform: @escaping () -> Void) {
        self.title = title; self.remember = remember; self.cancel = cancel; self.perform = perform
    }
}

@MainActor final class Bar: NSObject {
    enum Phase { case idle, connecting, live }
    private let panel = FloatingPanel(size: CGSize(width: 356, height: 56), interactive: true)
    lazy var answers = Answers(anchor: panel)
    lazy var activity = ActivityPanel(anchor: panel)
    private let timeline = PanelButton(frame: .zero)
    private let glass = Glass(frame: NSRect(x: 0, y: 0, width: 356, height: 56))
    private let name = DragLabel(labelWithString: "Qura")
    private let sub = DragLabel(labelWithString: "")
    private let extra = DragLabel(wrappingLabelWithString: "")
    private let mic = PanelButton(frame: .zero), focus = PanelButton(frame: .zero), more = PanelButton(frame: .zero)
    private let review = ReviewButton(frame: .zero)
    private let rememberApp = ReviewButton(frame: .zero)
    private var pending = false
    var textSession = false
    var onLive: () -> Void = {}
    var onSettings: () -> Void = {}
    var onCancel: () -> Void = {}
    var onMenu: (NSButton) -> Void = { _ in }

    override init() {
        super.init()
        panel.contentView = glass
        panel.appearance = NSAppearance(named: .darkAqua)
        name.frame = NSRect(x: 54, y: 9, width: 141, height: 19)
        name.font = .systemFont(ofSize: 14, weight: .semibold)
        name.textColor = .white
        sub.frame = NSRect(x: 54, y: 29, width: 142, height: 17)
        sub.font = .systemFont(ofSize: 11.5, weight: .medium)
        sub.textColor = NSColor(white: 0.77, alpha: 1)
        sub.lineBreakMode = .byTruncatingTail
        extra.font = .systemFont(ofSize: 12.5, weight: .regular)
        extra.textColor = NSColor(white: 0.94, alpha: 1)
        extra.maximumNumberOfLines = 2; extra.lineBreakMode = .byTruncatingTail
        for label in [name, sub, extra] { glass.addSubview(label) }
        for (button, x, action) in [(mic, 201, #selector(toggle)), (focus, 242, #selector(aim)),
                                    (timeline, 278, #selector(showTimeline)), (more, 314, #selector(menu))] {
            button.frame = NSRect(x: CGFloat(x), y: 10, width: 36, height: 36)
            button.isBordered = false; button.imagePosition = .imageOnly
            button.refusesFirstResponder = true
            button.target = self; button.action = action
            button.contentTintColor = .white
            glass.addSubview(button)
        }
        mic.contentTintColor = .ink
        icon(timeline, "list.bullet.rectangle", "展开或收起操作记录")
        icon(more, "ellipsis", "更多选项")
        activity.answerFrame = { [weak self] in self?.answers.visibleFrame }
        answers.onLayout = { [weak self] in self?.activity.position() }
        review.frame = NSRect(x: 202, y: 67, width: 105, height: 30)
        review.title = "确认操作"; review.bezelStyle = .rounded
        review.target = review; review.action = #selector(ReviewButton.releaseConsent)
        review.refusesFirstResponder = true; review.isHidden = true
        glass.addSubview(review)
        rememberApp.title = "允许并记住应用"
        rememberApp.toolTip = "允许这次操作，并在本次会话期间记住此应用；新任务仍需确认"
        rememberApp.bezelStyle = .rounded; rememberApp.refusesFirstResponder = true
        rememberApp.target = rememberApp; rememberApp.action = #selector(ReviewButton.releaseConsent)
        rememberApp.isHidden = true; glass.addSubview(rememberApp)
        home()
    }
    private func icon(_ button: NSButton, _ symbol: String, _ hint: String) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: hint)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .semibold))
        button.toolTip = hint
    }
    @objc private func toggle() { onLive() }
    @objc private func aim() {
        if pending { onCancel() }
        else if glass.hot { answers.toggle() }
        else { onSettings() }
    }
    @objc private func showTimeline() { activity.toggle() }
    @objc private func menu() { onMenu(more) }

    func home() {
        guard let box = try? DisplayMap.primary().visible else { return }
        panel.setFrameTopLeftPoint(NSPoint(x: box.midX - panel.frame.width / 2, y: box.maxY - 16))
        panel.orderFrontRegardless()
    }
    static func canShowControl(_ label: String) -> Bool {
        // The first line of a review must show the entire actual AX label.
        let text = "控件：" + label
        return (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12.5)]).width <= 278
    }
    static func reviewTextHeight(_ detail: String) -> CGFloat {
        let measured = (detail as NSString).boundingRect(with: NSSize(width: 278, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: NSFont.systemFont(ofSize: 12.5)]).height
        return max(37, ceil(measured) + 8)
    }
    func setMeter(_ peak: CGFloat) {
        glass.peak = peak; glass.needsDisplay = true
    }
    func render(_ phase: Phase, _ subtitle: String, detail: String = "", busy: Bool = false,
                consent: Approval? = nil) {
        pending = busy
        if busy { answers.hide() }
        mic.contentTintColor = phase == .idle ? .ink : .systemRed
        let active = phase != .idle
        glass.hot = active
        let liveTitle = textSession ? "Qura  ·  文字对话" : "Qura  ·  共享中"
        name.stringValue = phase == .live ? liveTitle : (active ? "Qura  ·  连接中" : "Qura")
        sub.stringValue = subtitle
        extra.stringValue = detail
        glass.toolTip = subtitle + (detail.isEmpty ? "" : "\n" + detail)
        rememberApp.title = consent?.cancel == nil ? "允许并记住应用" : "取消"
        rememberApp.toolTip = consent?.cancel == nil ? "允许这次操作，并在本次会话期间记住此应用；新任务仍需确认" : "取消本次任务，不写入"
        rememberApp.consent = consent?.cancel ?? consent?.remember
        rememberApp.isHidden = rememberApp.consent == nil
        review.consent = consent?.perform
        review.isHidden = consent == nil
        review.title = consent?.title ?? "确认操作"
        extra.maximumNumberOfLines = consent == nil ? 2 : 0
        extra.lineBreakMode = consent == nil ? .byTruncatingTail : .byCharWrapping
        let textHeight: CGFloat = consent == nil ? 37 : Self.reviewTextHeight(detail)
        extra.frame = NSRect(x: 17, y: 65, width: 286, height: textHeight)
        extra.isHidden = detail.isEmpty
        rememberApp.frame = NSRect(x: 10, y: extra.frame.maxY + 3, width: 151, height: 30)
        review.frame = NSRect(x: 164, y: extra.frame.maxY + 3, width: 143, height: 30)
        let stopTitle = textSession ? "结束文字会话" : "停止共享"
        icon(mic, active ? "stop.fill" : "mic.fill", active ? stopTitle : "开始对话并共享屏幕和麦克风")
        icon(focus, busy ? "xmark" : (active ? "text.bubble" : "gearshape"),
             busy ? "取消当前任务" : (active ? "显示或隐藏本次回答" : "日常设置"))
        let h: CGFloat = consent != nil ? review.frame.maxY + 10 : (detail.isEmpty ? 56 : 110)
        if panel.frame.height != h {
            var rect = panel.frame
            rect.origin.y = rect.maxY - h
            rect.size.height = h
            if let box = panel.screen?.visibleFrame { rect.origin.y = max(box.minY, rect.minY) }
            panel.setFrame(rect, display: true)
            panel.invalidateShadow()
        }
        glass.needsDisplay = true
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
}

