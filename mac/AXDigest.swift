import AppKit
import ApplicationServices

/// A compact, local reading of the bound window's accessibility tree: visible
/// static text, buttons/links and their pressed, selected or disabled state.
///
/// This is generic observation context for the planner (any app or web page),
/// so a dense status line or a list of controls can be read exactly instead of
/// relying on OCR of a screenshot alone. Nothing here knows about any specific
/// application or game; it only reports what the platform exposes.
@MainActor enum AXDigest {
    private static let controlRoles: Set<String> = [
        "AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXPopUpButton",
        "AXMenuItem", "AXMenuButton", "AXDisclosureTriangle", "AXTab", "AXSlider",
    ]
    private static let textRoles: Set<String> = ["AXStaticText", "AXHeading"]
    private static let fieldRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField"]

    static func text(for binding: DesktopFocus, limit: Int = 2600) -> String {
        var lines: [String] = []
        var total = 0
        var queue: [AXUIElement] = [binding.focus.window]
        var depths: [Int] = [0]
        var head = 0
        var visited = 0
        while head < queue.count, visited < 650, total < limit {
            let node = queue[head]
            let depth = depths[head]
            head += 1
            visited += 1
            if depth > 26 { continue }
            AXUIElementSetMessagingTimeout(node, 0.04)
            guard let role = Access.read(node, "AXRole") as? String else { continue }
            if role == "AXSecureTextField" || Access.read(node, "AXProtectedContent") as? Bool == true { continue }
            if let line = describe(node, role: role) {
                // Static text is de-duplicated when it repeats verbatim, but
                // every control is listed: two identical tiles or two buttons
                // with the same label are real, separately clickable targets.
                let repeated = lines.last == line
                if line.count + total + 1 <= limit, !repeated || isControlLine(line) {
                    lines.append(line)
                    total += line.count + 1
                }
            }
            if fieldRoles.contains(role) || controlRoles.contains(role) { continue }
            var count: CFIndex = 0
            guard AXUIElementGetAttributeValueCount(node, "AXChildren" as CFString, &count) == .success,
                  count > 0 else { continue }
            let room = 800 - queue.count
            guard room > 0, count <= 700 else { continue }
            let take = min(count, room)
            var raw: CFArray?
            guard AXUIElementCopyAttributeValues(node, "AXChildren" as CFString, 0, take, &raw) == .success,
                  let children = raw as? [AXUIElement], !children.isEmpty else { continue }
            for child in children {
                queue.append(child)
                depths.append(depth + 1)
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Relative readable-text view for the realtime operator: when only a few
    /// lines changed, list just the added/removed lines; otherwise resend the
    /// full text with an explicit marker. Generic across every app.
    static func delta(previous: String, current: String) -> String {
        if current.isEmpty { return "" }
        if previous.isEmpty { return "可读文本（当前完整）：\n" + current }
        let old = previous.components(separatedBy: "\n")
        let now = current.components(separatedBy: "\n")
        if old == now { return "可读文本与上一步完全相同，没有变化。" }
        var remainingOld: [String: Int] = [:]
        for line in old { remainingOld[line, default: 0] += 1 }
        var added: [String] = []
        for line in now {
            if let n = remainingOld[line], n > 0 { remainingOld[line] = n - 1 } else { added.append(line) }
        }
        var remainingNew: [String: Int] = [:]
        for line in now { remainingNew[line, default: 0] += 1 }
        var removed: [String] = []
        for line in old {
            if let n = remainingNew[line], n > 0 { remainingNew[line] = n - 1 } else { removed.append(line) }
        }
        if added.isEmpty && removed.isEmpty { return "可读文本与上一步相同，没有变化。" }
        let budget = max(10, now.count / 2)
        if added.count + removed.count > budget {
            return "可读文本（当前完整）：\n" + current
        }
        var out = ["可读文本变化（相对上一步，未列出的内容保持不变）："]
        for line in added { out.append("+ " + line) }
        for line in removed { out.append("- " + line) }
        out.append("（当前可读文本共 \(now.count) 行）")
        return out.joined(separator: "\n")
    }

    private static func isControlLine(_ line: String) -> Bool {
        guard line.hasPrefix("["), let end = line.firstIndex(of: "]") else { return false }
        let tag = line[line.index(after: line.startIndex)..<end]
        return !tag.hasPrefix("文本") && !tag.hasPrefix("输入框")
    }

    private static func clean(_ raw: String?) -> String {
        guard let raw else { return "" }
        var text = raw.replacingOccurrences(of: "\u{FFFC}", with: " ")
        text = text.replacingOccurrences(of: "\n", with: " ")
        text = text.replacingOccurrences(of: "\t", with: " ")
        while text.contains("  ") { text = text.replacingOccurrences(of: "  ", with: " ") }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func clip(_ value: String, _ limit: Int) -> String {
        value.count <= limit ? value : String(value.prefix(limit)) + "…"
    }

    private static func state(_ node: AXUIElement, role: String) -> String {
        var flags: [String] = []
        if let enabled = Access.read(node, "AXEnabled") as? Bool, !enabled { flags.append("禁用") }
        if let selected = Access.read(node, "AXSelected") as? Bool, selected { flags.append("已选") }
        if role != "AXSlider" {
            if let value = Access.read(node, "AXValue") as? NSNumber, value.intValue != 0 { flags.append("已选") }
            if let value = Access.read(node, "AXValue") as? String, ["1", "true", "selected"].contains(value.lowercased()) {
                if !flags.contains("已选") { flags.append("已选") }
            }
        }
        return flags.isEmpty ? "" : "·" + flags.joined(separator: "·")
    }

    private static func number(_ value: Double) -> String {
        abs(value - value.rounded()) < 0.005 ? String(Int(value.rounded())) : String(format: "%.2f", value)
    }

    private static func describe(_ node: AXUIElement, role: String) -> String? {
        if role == "AXSlider" {
            let labels = ["AXTitle", "AXDescription", "AXHelp"].compactMap { Access.read(node, $0) as? String }
                .map { clean($0) }.filter { !$0.isEmpty }
            let label = labels.first ?? "滑杆"
            let state = self.state(node, role: role)
            guard let raw = Access.read(node, "AXValue") as? NSNumber else {
                return "[滑杆\(state)] " + clip(label, 48)
            }
            let minimum = (Access.read(node, "AXMinValue") as? NSNumber)?.doubleValue ?? 0
            let maximum = (Access.read(node, "AXMaxValue") as? NSNumber)?.doubleValue ?? 100
            return "[滑杆\(state)] " + clip(label, 48) + " · 值 " + number(raw.doubleValue) +
                "（" + number(minimum) + "–" + number(maximum) + "）"
        }
        if textRoles.contains(role) {
            let candidates = ["AXValue", "AXTitle", "AXDescription"]
            for key in candidates {
                if let raw = Access.read(node, key) as? String, !clean(raw).isEmpty {
                    return "[文本] " + clip(clean(raw), 260)
                }
            }
            return nil
        }
        if controlRoles.contains(role) {
            let labels = ["AXTitle", "AXDescription", "AXValue"].compactMap { key -> String? in
                if let raw = Access.read(node, key) as? String {
                    let value = clean(raw)
                    return value.isEmpty ? nil : value
                }
                return nil
            }
            guard let label = labels.first else { return nil }
            let names: [String: String] = ["AXButton": "按钮", "AXLink": "链接", "AXCheckBox": "勾选",
                                           "AXRadioButton": "单选", "AXPopUpButton": "下拉",
                                           "AXMenuItem": "菜单项", "AXMenuButton": "菜单按钮",
                                           "AXDisclosureTriangle": "折叠", "AXTab": "标签"]
            return "[\(names[role] ?? role)\(state(node, role: role))] " + clip(label, 80)
        }
        if fieldRoles.contains(role) {
            let label = clean(Access.read(node, "AXTitle") as? String) + " " +
                clean(Access.read(node, "AXDescription") as? String)
            let value = clean(Access.read(node, "AXValue") as? String)
            let head = label.trimmingCharacters(in: .whitespaces)
            if value.isEmpty && head.isEmpty { return nil }
            let shown = head.isEmpty ? "" : clip(head, 40) + "="
            return "[输入框] " + shown + clip(value, 160)
        }
        return nil
    }
}
