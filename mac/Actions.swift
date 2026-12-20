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
        guard let raw = Access.read(item, "AXTitle") as? String else { return nil }
        return normalize(raw)
    }
    private static func normalize(_ raw: String) -> String {
        var value = raw.precomposedStringWithCompatibilityMapping
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for suffix in ["…", "..."] where value.hasSuffix(suffix) {
            value.removeLast(suffix.count)
            break
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// Walk a title path starting at a menu container. Returns nil when a
    /// segment is missing or matches more than one sibling.
    private static func walk(_ parts: [String], from start: AXUIElement, topLimit: Int, deadline: TimeInterval) -> AXUIElement? {
        var node = start
        for (offset, wanted) in parts.enumerated() {
            guard now() < deadline else { return nil }
            let children = Access.children(node, limit: offset == 0 ? topLimit : 160)
            var found: AXUIElement?
            for item in children {
                guard now() < deadline else { return nil }
                AXUIElementSetMessagingTimeout(item, 0.06)
                guard title(item) == wanted else { continue }
                guard found == nil else { return nil }
                found = item
            }
            guard let hit = found else { return nil }
            if offset == parts.count - 1 {
                guard Access.read(hit, "AXRole") as? String == "AXMenuItem" else { return nil }
                return hit
            }
            guard let menu = Access.children(hit, limit: 2).first else { return nil }
            node = menu
        }
        return nil
    }
    private func target() throws -> AXUIElement {
        guard let bar = Access.element(focus.root, "AXMenuBar") else { throw Problem("menuItem") }
        let deadline = now() + 1.4
        let wanted = path.map(Self.normalize)
        if let exact = Self.walk(wanted, from: bar, topLimit: 28, deadline: deadline) { return exact }
        // A short path such as "新建" or a wrong/translated top-level title is
        // resolved inside each top-level menu only when the match is unique.
        var hits: [AXUIElement] = []
        for top in Access.children(bar, limit: 28) {
            guard now() < deadline else { break }
            guard let menu = Access.children(top, limit: 2).first else { continue }
            var candidates = [wanted]
            if wanted.count > 1 { candidates.append(Array(wanted.dropFirst())) }
            for parts in candidates {
                guard let hit = Self.walk(parts, from: menu, topLimit: 160, deadline: deadline),
                      !hits.contains(where: { CFEqual($0, hit) }) else { continue }
                hits.append(hit)
            }
        }
        guard hits.count == 1 else { throw Problem("menuItem") }
        return hits[0]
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
        case "enter", "return": return Combo(code: 36, flags: [])
        case "tab": return Combo(code: 48, flags: [])
        case "escape": return Combo(code: 53, flags: [])
        case "backspace": return Combo(code: 51, flags: [])
        case "space": return Combo(code: 49, flags: [])
        case "delete": return Combo(code: 117, flags: [])
        case "home": return Combo(code: 115, flags: [])
        case "end": return Combo(code: 119, flags: [])
        case "pageup": return Combo(code: 116, flags: [])
        case "pagedown": return Combo(code: 121, flags: [])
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
        default: break
        }
        // cmd+<letter> / cmd+shift+<letter> cover the everyday menu shortcuts
        // (cmd+n new, cmd+w close, cmd+t, cmd+f, …) without app-specific rules.
        // cmd+q (quit) stays unavailable to the planner.
        let parts = raw.lowercased().split(separator: "+").map(String.init)
        let letters: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34,
            "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
        ]
        if parts.count == 2, parts[0] == "cmd", let code = letters[parts[1]] {
            return Combo(code: code, flags: .maskCommand)
        }
        if parts.count == 3, parts[0] == "cmd", parts[1] == "shift", let code = letters[parts[2]] {
            return Combo(code: code, flags: [.maskCommand, .maskShift])
        }
        return nil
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
            PointerOrigin.mark(event)
            event.postToPid(focus.pid)
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }
}
