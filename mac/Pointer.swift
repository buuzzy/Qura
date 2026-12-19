import AppKit
import ApplicationServices

/// Only this finite set crosses the pipe. Neither provider specifies a key,
/// pixel coordinate, click count, scroll distance, drag path or duration.
enum PointerAction: String, CaseIterable {
    case point, click, doubleClick = "double_click", rightClick = "right_click", hover
    case up = "scroll_up", down = "scroll_down", drag
    case typeText = "type_text", search
    var isField: Bool { self == .typeText || self == .search }

    var title: String {
        switch self {
        case .point: return "标记"
        case .click: return "单击"
        case .doubleClick: return "双击"
        case .rightClick: return "右键"
        case .hover: return "悬停"
        case .up: return "向上滚动"
        case .down: return "向下滚动"
        case .drag: return "拖动"
        case .typeText: return "填写文本"
        case .search: return "填写搜索词"
        }
    }
    var arity: Int { self == .drag ? 2 : 1 }
    var scroll: Int32? { self == .up ? 300 : (self == .down ? -300 : nil) }

    func path(_ points: [CGPoint]) throws -> [CGPoint] {
        guard self != .point, points.count == arity,
              points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { throw Problem("bad_point") }
        if self != .drag { return points }
        let a = points[0], b = points[1], dx = b.x - a.x, dy = b.y - a.y
        guard hypot(dx, dy) >= 6 else { throw Problem("bad_point") }
        // Endpoints are exact. The host, not the model, owns interpolation.
        return [a] + (1..<16).map { i -> CGPoint in
            let t = CGFloat(i) / 16
            return CGPoint(x: a.x + dx * t, y: a.y + dy * t)
        } + [b]
    }
}

/// Mark only events created by this driver. Never suppress all mouse input
/// during a time window: the user may click immediately after our click.
enum PointerOrigin {
    private static let marker = Int64.random(in: 1...Int64.max)
    static func mark(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: marker)
    }
    static func isOwn(_ event: CGEvent?) -> Bool {
        event?.getIntegerValueField(.eventSourceUserData) == marker
    }
}

/// All down/up pairs are allocated before the down is posted. A cancelled
/// drag releases at the last emitted position, never at an unvisited end.
@MainActor final class PointerDriver {
    private var held: CGEvent?
    func release() {
        let up = held
        held = nil
        up?.post(tap: .cghidEventTap)
    }
    private static func mouse(_ type: CGEventType, _ point: CGPoint, right: Bool = false,
                              count: Int64 = 1) throws -> CGEvent {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point,
                                  mouseButton: right ? .right : .left) else { throw Problem("blocked") }
        event.flags = []
        PointerOrigin.mark(event)
        event.setIntegerValueField(.mouseEventClickState, value: count)
        return event
    }
    func perform(_ action: PointerAction, points: [CGPoint], deadline: TimeInterval,
                 didPost: () -> Void, check: (_ dragging: Bool) throws -> Void) async throws {
        guard !action.isField else { throw Problem("blocked") }
        let path = try action.path(points), p = path[0]
        func validate(dragging: Bool = false) throws {
            try Task.checkCancellation()
            try check(dragging)
            try Task.checkCancellation()
            let buttons = NSEvent.pressedMouseButtons
            guard now() < deadline, AXIsProcessTrusted(),
                  buttons == 0 || (dragging && buttons == 1),
                  NSEvent.modifierFlags.intersection([.option, .command, .shift, .control]).isEmpty
            else { throw Problem("blocked") }
        }
        guard held == nil else { throw Problem("blocked") }
        if let distance = action.scroll {
            guard let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                      wheel1: distance, wheel2: 0, wheel3: 0) else { throw Problem("blocked") }
            wheel.flags = []; wheel.location = p
            PointerOrigin.mark(wheel)
            try validate()
            wheel.post(tap: .cghidEventTap); didPost()
        } else if action == .hover {
            let move = try Self.mouse(.mouseMoved, p, count: 0)
            try validate()
            move.post(tap: .cghidEventTap); didPost()
        } else if action == .drag {
            let down = try Self.mouse(.leftMouseDown, p), up = try Self.mouse(.leftMouseUp, p)
            let moves = try path.dropFirst().map { try Self.mouse(.leftMouseDragged, $0) }
            try validate()
            held = up
            defer { if held === up { release() } }
            down.post(tap: .cghidEventTap); didPost()
            for move in moves {
                try await Task.sleep(nanoseconds: 14_000_000)
                guard held === up else { throw CancellationError() }
                try validate(dragging: true)
                up.location = move.location
                move.post(tap: .cghidEventTap)
            }
        } else {
            let right = action == .rightClick
            let pairs: Int64 = action == .doubleClick ? 2 : 1
            // Local interpolation: slide the pointer to the target along an
            // ease-out path instead of teleporting, so hover states and the
            // visible cursor follow a human-like approach.
            if let start = CGEvent(source: nil)?.location {
                let dx = p.x - start.x, dy = p.y - start.y
                let dist = hypot(dx, dy)
                if dist > 10 {
                    let steps = min(8, max(3, Int(dist / 110)))
                    for i in 1...steps {
                        let t = CGFloat(i) / CGFloat(steps)
                        let ease = 1 - pow(1 - t, 2.2)
                        let q = CGPoint(x: start.x + dx * ease, y: start.y + dy * ease)
                        let move = try Self.mouse(.mouseMoved, q, count: 0)
                        try validate()
                        move.post(tap: .cghidEventTap)
                        try await Task.sleep(nanoseconds: 11_000_000)
                    }
                }
            }
            for count in 1...pairs {
                if count > 1 { try await Task.sleep(nanoseconds: 65_000_000) }
                let down = try Self.mouse(right ? .rightMouseDown : .leftMouseDown, p, right: right, count: count)
                let up = try Self.mouse(right ? .rightMouseUp : .leftMouseUp, p, right: right, count: count)
                try validate()
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap); didPost()
            }
        }
    }
}
