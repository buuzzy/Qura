import AppKit
import ApplicationServices
import CoreGraphics

/// One generic menu command: press the menu item at a title path
/// (e.g. ["文件", "新建"]) of the bound app. The model never passes
/// coordinates, keyboard shortcuts or app-specific logic.
@MainActor struct MenuCommand {
    let focus: FocusedWindow
    let path: [String]
    init(path: [String], focus: FocusedWindow) throws {
        guard (1...4).contains(path.count),
              path.allSatisfy({ !$0.isEmpty && $0.count <= 40 && ClickGuard.eligible($0) }) else { throw Problem("menuItem") }
        self.path = path; self.focus = focus
    }
    private static func title(_ item: AXUIElement) -> String? {
        (Access.read(item, "AXTitle") as? String)?
            .precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    private func target() throws -> AXUIElement {
        guard let bar = Access.element(focus.root, "AXMenuBar") else { throw Problem("menuItem") }
        let deadline = now() + 0.9
        var node = bar
        for (depth, part) in path.enumerated() {
            guard now() < deadline else { throw Problem("menuItem") }
            let wanted = part.precomposedStringWithCompatibilityMapping
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let children = Access.children(node, limit: depth == 0 ? 28 : 160)
            var found: AXUIElement?
            for item in children {
                guard now() < deadline else { throw Problem("menuItem") }
                AXUIElementSetMessagingTimeout(item, 0.06)
                guard Self.title(item) == wanted else { continue }
                guard found == nil else { throw Problem("menuItem") }
                found = item
            }
            guard let hit = found else { throw Problem("menuItem") }
            if depth == path.count - 1 {
                guard Access.read(hit, "AXRole") as? String == "AXMenuItem" else { throw Problem("menuItem") }
                return hit
            }
            guard let menu = Access.children(hit, limit: 2).first else { throw Problem("menuItem") }
            node = menu
        }
        throw Problem("menuItem")
    }
    func perform(deadline: TimeInterval, willPress: () throws -> Void) async throws {
        try focus.validate()
        let item = try target()
        await Task.yield()
        try Task.checkCancellation()
        try focus.validate()
        guard CFEqual(try target(), item) else { throw Problem("stale") }
        var pid: pid_t = 0
        guard AXUIElementGetPid(item, &pid) == .success, pid == focus.pid,
              Access.read(item, "AXEnabled") as? Bool == true,
              NSEvent.pressedMouseButtons == 0,
              NSEvent.modifierFlags.intersection([.option, .command, .shift, .control]).isEmpty,
              now() < deadline else { throw Problem("menuItem") }
        try willPress()
        guard AXUIElementPerformAction(item, "AXPress" as CFString) == .success else { throw Problem("menuItem") }
    }
}

/// Whitelisted keys and shortcuts, sent only to the bound app process.
@MainActor struct KeyCommand {
    struct Combo: Equatable {
        let code: CGKeyCode
        let flags: CGEventFlags
    }
    static func combo(_ raw: String) -> Combo? {
        switch raw.lowercased() {
        case "enter": return Combo(code: 36, flags: [])
        case "tab": return Combo(code: 48, flags: [])
        case "escape": return Combo(code: 53, flags: [])
        case "backspace": return Combo(code: 51, flags: [])
        case "up": return Combo(code: 126, flags: [])
        case "down": return Combo(code: 125, flags: [])
        case "left": return Combo(code: 123, flags: [])
        case "right": return Combo(code: 124, flags: [])
        case "cmd+a": return Combo(code: 0, flags: .maskCommand)
        case "cmd+c": return Combo(code: 8, flags: .maskCommand)
        case "cmd+v": return Combo(code: 9, flags: .maskCommand)
        case "cmd+x": return Combo(code: 7, flags: .maskCommand)
        case "cmd+z": return Combo(code: 6, flags: .maskCommand)
        case "cmd+s": return Combo(code: 1, flags: .maskCommand)
        case "cmd+shift+z": return Combo(code: 6, flags: [.maskCommand, .maskShift])
        default: return nil
        }
    }
    let combo: Combo
    let focus: FocusedWindow
    init(combo: Combo, focus: FocusedWindow) {
        self.combo = combo; self.focus = focus
    }
    func perform(deadline: TimeInterval, willPost: () throws -> Void) async throws {
        try focus.validate()
        guard now() < deadline else { throw Problem("stale") }
        try willPost()
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: combo.code, keyDown: down) else { throw Problem("key") }
            event.flags = combo.flags
            event.postToPid(focus.pid)
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }
}
