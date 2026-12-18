import AppKit
import ApplicationServices

/// A point must be covered by the same frontmost ordinary window before capture,
/// at preview, and again after the local verification screenshot. No titles kept.
struct Surface: Equatable {
    let pid: pid_t
    let number: CGWindowID
    let frame: CGRect
    let layer: Int
}

struct Desktop {
    let front: pid_t?
    private let stack: [Surface]

    @MainActor init() {
        let app = NSWorkspace.shared.frontmostApplication
        let deny: Set<String> = ["com.apple.systempreferences", "com.apple.keychainaccess",
            "com.apple.Passwords", "com.apple.SecurityAgent", "com.apple.loginwindow",
            "com.apple.Terminal", "com.googlecode.iterm2", "com.1password.1password"]
        let me = ProcessInfo.processInfo.processIdentifier
        if let app, let bundle = app.bundleIdentifier, !deny.contains(bundle),
           app.activationPolicy == .regular, app.processIdentifier != me { front = app.processIdentifier }
        else { front = nil }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                              kCGNullWindowID) as? [Packet] ?? []
        // Newer macOS keeps a full-screen Dock-owned backdrop at layer 20 above
        // ordinary windows. Only that backdrop is ignored; Dock menus and panels
        // keep blocking like any other non-target window.
        let main = NSScreen.main?.frame ?? .zero
        stack = list.compactMap { info -> Surface? in
            guard let pid = info[kCGWindowOwnerPID as String] as? NSNumber, pid.int32Value != me,
                  let number = info[kCGWindowNumber as String] as? NSNumber,
                  let layer = info[kCGWindowLayer as String] as? NSNumber,
                  let box = info[kCGWindowBounds as String] as? Packet,
                  let x = box["X"] as? NSNumber, let y = box["Y"] as? NSNumber,
                  let w = box["Width"] as? NSNumber, let h = box["Height"] as? NSNumber else { return nil }
            if let alpha = info[kCGWindowAlpha as String] as? NSNumber, alpha.doubleValue <= 0 { return nil }
            let surface = Surface(pid: pid.int32Value, number: number.uint32Value,
                frame: CGRect(x: x.doubleValue, y: y.doubleValue, width: w.doubleValue, height: h.doubleValue),
                layer: layer.intValue)
            if surface.layer == 20, !main.isEmpty, surface.frame.contains(main),
               NSRunningApplication(processIdentifier: surface.pid)?.bundleIdentifier == "com.apple.dock" {
                return nil
            }
            return surface
        }
    }
    func covering(_ point: CGPoint) throws -> Surface {
        guard let front, let top = stack.first(where: { $0.frame.contains(point) }),
              top.pid == front, top.layer == 0 else { throw Problem("blocked") }
        return top
    }
}

@MainActor enum ClickGuard {
    static let maxAge: TimeInterval = 10
    static let maxReview: TimeInterval = 7
    static func eligible(_ label: String) -> Bool {
        let denied = "密码|口令|验证码|支付|删除|清空|废纸篓|付款|充值|购买|转账|汇款|交易|授权|允许|信任|同意|提交|发送|发布|确认订单|订阅|安装|登录|解锁|退出账号|注销|格式化|永久|抹掉|password|passcode|unlock|authenticat|authoriz|allow|approve|trust|install|sign in|log in|delete|erase|remove|trash|purchase|pay|checkout|buy|submit|send|publish|transfer|subscribe|otp"
        let normal = label.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        let invisible = label.unicodeScalars.contains { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate: return true
            default: return false
            }
        }
        return !normal.isEmpty && !invisible
            && normal.range(of: denied, options: [.regularExpression, .caseInsensitive]) == nil
    }
    static func checkAccess() throws {
        guard AXIsProcessTrusted() else {
            let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
            throw Problem("ax")
        }
    }
    static func checkWindow(_ surface: Surface, display: DisplayMap, spot: Spot) throws {
        let target = spot.cocoa(display.cocoa)
        guard try DisplayMap.primary() == display, display.visible.insetBy(dx: 3, dy: 3).contains(target),
              try Desktop().covering(spot.quartz(display.quartz)) == surface else { throw Problem("stale") }
        if NSApp.windows.contains(where: {
            $0.isVisible && !$0.ignoresMouseEvents && $0.frame.insetBy(dx: -2, dy: -2).contains(target)
        }) { throw Problem("ownWindow") }
    }

    /// Never read an editable field or substitute a similarly named AX node.
    /// Restrict actions to enabled, labelled controls at the exact predicted point.
    struct Control: Equatable {
        let element: AXUIElement
        let role: String
        let label: String
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.label == rhs.label && lhs.role == rhs.role && CFEqual(lhs.element, rhs.element)
        }
    }
    static func control(at point: CGPoint, pid: pid_t) throws -> Control {
        guard AXIsProcessTrusted() else { throw Problem("ax") }
        var hit: AXUIElement?
        let root = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(root, 0.25)
        guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit) == .success,
              let item = hit else { throw Problem("control") }
        AXUIElementSetMessagingTimeout(item, 0.20)
        var owner: pid_t = 0
        guard AXUIElementGetPid(item, &owner) == .success, owner == pid else { throw Problem("blocked") }
        func attr(_ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(item, key as CFString, &value) == .success else { return nil }
            return value
        }
        let permitted: Set<String> = ["AXButton", "AXRadioButton", "AXCheckBox", "AXPopUpButton",
                                      "AXLink", "AXDisclosureTriangle", "AXMenuButton"]
        guard let role = attr("AXRole") as? String, permitted.contains(role),
              (attr("AXEnabled") as? Bool) == true else { throw Problem("control") }
        let labels = ["AXTitle", "AXDescription", "AXHelp"].compactMap { attr($0) as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard let label = labels.first, label.count <= 48, !label.contains("\n"),
              eligible(labels.joined(separator: " ")), Bar.canShowControl(label) else { throw Problem("control") }
        return Control(element: item, role: role, label: label)
    }

    /// Called synchronously on the main actor, only after a local button release,
    /// re-capture, identical patch, same AX identity, window and action generation.
    static func post(at p: CGPoint, deadline: TimeInterval) throws {
        guard now() < deadline, AXIsProcessTrusted(), NSEvent.pressedMouseButtons == 0,
              NSEvent.modifierFlags.intersection([.option, .command, .shift, .control]).isEmpty,
              let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                 mouseCursorPosition: p, mouseButton: .left),
              let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                               mouseCursorPosition: p, mouseButton: .left) else { throw Problem("blocked") }
        for event in [down, up] {
            event.flags = []
            event.setIntegerValueField(.mouseEventClickState, value: 1)
        }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}
