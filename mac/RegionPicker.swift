import AppKit

/// The user draws the boundary, never the model. This panel does not take
/// focus from the browser, save a screenshot or install a global mouse tap.
@MainActor final class RegionPicker: NSView {
    private let display: DisplayMap
    private var layerPanel: FloatingPanel?
    private var completion: ((CGRect?) -> Void)?
    private var timeout: Task<Void, Never>?
    private var anchor: CGPoint?
    private var selection: CGRect?
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    required init?(coder: NSCoder) { return nil }
    init(display: DisplayMap) {
        self.display = display
        super.init(frame: CGRect(origin: .zero, size: display.visible.size))
    }
    func begin(_ result: @escaping (CGRect?) -> Void) {
        completion = result
        let panel = FloatingPanel(size: display.visible.size, interactive: true)
        panel.isMovableByWindowBackground = false; panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.contentView = self; panel.setFrame(display.visible, display: true)
        layerPanel = panel
        panel.orderFrontRegardless()
        timeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
            self?.complete(nil)
        }
    }
    func dismiss() {
        timeout?.cancel(); timeout = nil; completion = nil
        layerPanel?.orderOut(nil); layerPanel?.contentView = nil; layerPanel = nil
    }
    private func complete(_ rect: CGRect?) {
        let done = completion
        dismiss()
        done?(rect)
    }
    override func rightMouseDown(with event: NSEvent) { complete(nil) }
    override func mouseDown(with event: NSEvent) {
        anchor = convert(event.locationInWindow, from: nil); selection = nil; needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard let anchor else { return }
        let b = convert(event.locationInWindow, from: nil)
        let a = CGRect(x: min(anchor.x, b.x), y: min(anchor.y, b.y), width: abs(anchor.x - b.x), height: abs(anchor.y - b.y))
        selection = a.intersection(bounds)
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        guard let selection, selection.width >= 120, selection.height >= 90,
              let window, (try? DisplayMap.primary()) == display else { complete(nil); return }
        // The flipped view starts at the top of the *visible* frame, not at
        // the top of the screen. Use the actual window origin (menu bar/Dock).
        let screenRect = window.convertToScreen(convert(selection, to: nil))
        complete(display.quartzRect(screenRect))
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.black.withAlphaComponent(0.36).setFill(); bounds.fill()
        if let selection, !selection.isEmpty {
            NSColor.black.withAlphaComponent(0.04).setFill()
            NSRectFillUsingOperation(selection, .copy)
            let stroke = NSBezierPath(rect: selection); stroke.lineWidth = 2
            NSColor.systemMint.setStroke(); stroke.stroke()
        }
        let label = "拖框选择网页内容 · 不含地址栏 · 右键取消" as NSString
        let attrs: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.white,
            .font: NSFont.systemFont(ofSize: 14, weight: .medium)]
        let size = label.size(withAttributes: attrs)
        let box = CGRect(x: bounds.midX - size.width / 2 - 16, y: 54, width: size.width + 32, height: size.height + 18)
        NSColor.black.withAlphaComponent(0.9).setFill()
        NSBezierPath(roundedRect: box, xRadius: box.height / 2, yRadius: box.height / 2).fill()
        label.draw(at: CGPoint(x: box.minX + 16, y: box.minY + 9), withAttributes: attrs)
    }
}
