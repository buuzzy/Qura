import AppKit
import ApplicationServices

/// An approved edit of one empty AX control. No clipboard, simulated keys,
/// Return, AXConfirm or fallback to a different field. Never log an AX value.
@MainActor enum FieldEntry {
    static func accepts(_ text: String) -> Bool {
        let normal = text.precomposedStringWithCompatibilityMapping
        return (1...120).contains(text.unicodeScalars.count) && ClickGuard.eligible(text)
            && text == text.trimmingCharacters(in: .whitespacesAndNewlines)
            && normal.range(of: #"(?i)@|[/\\]|[<>`$;|&]|^[-=+]|\.[a-z]{2,}\b|\d[\d -]{3,}\d|[a-z0-9_-]{20,}|token|secret|api[ _-]?key|bearer|密钥|身份证|银行卡|手机号|账号|pin\b|\w+:"#, options: .regularExpression) == nil
    }
    static func permits(role: String, subrole: String, labels: String, search: Bool) -> Bool {
        guard ["AXTextField", "AXTextArea", "AXSearchField"].contains(role),
              ["", "AXUnknown", "AXSearchField", "AXStandardTextField"].contains(subrole),
              ClickGuard.eligible(labels),
              labels.precomposedStringWithCompatibilityMapping.range(of: #"(?i)secure|private|token|secret|passphrase|code\b|pin\b|credit|card|account|email|phone|address|url|command|console|terminal|shell|密|验证|账号|帐号|手机|电话|银行卡|身份证|邮箱|地址|网址|命令|终端"#, options: .regularExpression) == nil
        else { return false }
        let isSearch = role == "AXSearchField" || subrole == "AXSearchField" ||
            labels.range(of: #"(?i)搜索|查找|检索|\b(search|find)\b"#, options: .regularExpression) != nil
        return isSearch == search
    }
    static func inspect(_ point: CGPoint, binding: DesktopFocus, search: Bool,
                        expected: ClickGuard.Control? = nil, value: String = "") throws -> ClickGuard.Control {
        try binding.validate()
        let root = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(root, 0.15)
        let item = try Access.hit(point, root: root)
        var pid: pid_t = 0
        guard AXUIElementGetPid(item, &pid) == .success, pid == binding.focus.pid,
              let window = Access.element(item, "AXWindow"), CFEqual(window, binding.focus.window),
              let role = Access.read(item, "AXRole") as? String,
              // Document bodies such as TextEdit's AXTextArea do not report
              // AXEnabled at all; treat a missing value as usable and only
              // reject an explicit false.
              Access.read(item, "AXEnabled") as? Bool != false,
              Access.read(item, "AXProtectedContent") as? Bool != true else { throw Problem("field") }
        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(item, "AXSubrole" as CFString, &raw)
        guard status == .attributeUnsupported || status == .noValue || (status == .success && (raw as? String) != nil) else { throw Problem("field") }
        let subrole = raw as? String ?? ""
        let labels = ["AXTitle", "AXDescription", "AXHelp", "AXPlaceholderValue"].compactMap { Access.read(item, $0) as? String }.filter { !$0.isEmpty }
        // TextEdit-style document bodies expose an untitled AXTextArea. Its
        // only label is the window title, so name the plain document body
        // explicitly; text fields and search fields still require a label.
        let fallback = (role == "AXSearchField" || subrole == "AXSearchField") ? "搜索框"
            : (role == "AXTextArea" ? "文档正文" : "")
        let label = labels.first ?? fallback
        guard !label.isEmpty,
              permits(role: role, subrole: subrole, labels: labels.isEmpty ? label : labels.joined(separator: " "), search: search),
              Bar.canShowControl(label) else { throw Problem("field") }
        let control = ClickGuard.Control(element: item, role: role, label: label)
        if let expected, expected != control { throw Problem("stale") }
        var writable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(item, "AXValue" as CFString, &writable) == .success,
              writable.boolValue, let actual = Access.read(item, "AXValue") as? String,
              actual.utf8.elementsEqual(value.utf8) else { throw Problem("field") }
        return control
    }
    static func write(_ text: String, at point: CGPoint, binding: DesktopFocus, search: Bool,
                      expected: ClickGuard.Control, deadline: TimeInterval, willWrite: () -> Void) throws {
        guard accepts(text) else { throw Problem("sensitive") }
        let item = try inspect(point, binding: binding, search: search, expected: expected)
        try ClickGuard.checkWindow(binding.surface, display: binding.display, area: ClickGuard.bounds([point]))
        try Task.checkCancellation()
        guard now() < deadline, NSEvent.pressedMouseButtons == 0,
              NSEvent.modifierFlags.intersection([.option, .command, .shift, .control]).isEmpty else { throw Problem("stale") }
        // Even a timeout can mean a write was delivered. Do not retry it.
        willWrite()
        guard AXUIElementSetAttributeValue(item.element, "AXValue" as CFString, text as CFString) == .success
        else { throw Problem("partial") }
    }
}
