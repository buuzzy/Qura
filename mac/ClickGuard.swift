import AppKit
import ApplicationServices

/// A point must be covered by the same frontmost ordinary window before capture,
/// at preview, and again after the local verification screenshot. No titles kept.
struct Surface: Equatable {
    let pid: pid_t
    let number: CGWindowID
    let frame: CGRect
    let layer: Int

    func sameWindow(as other: Surface) -> Bool {
        pid == other.pid && number == other.number && layer == other.layer
    }
}

struct Desktop {
    let front: pid_t?
    private let stack: [Surface]

    static let excluded: Set<String> = ["com.apple.systempreferences", "com.apple.keychainaccess",
        "com.apple.Passwords", "com.apple.SecurityAgent", "com.apple.loginwindow", "dev.qura.desktop",
        "com.apple.Terminal", "com.googlecode.iterm2", "com.1password.1password"]

    @MainActor init() {
        let app = NSWorkspace.shared.frontmostApplication
        let me = ProcessInfo.processInfo.processIdentifier
        if let app, let bundle = app.bundleIdentifier, !Self.excluded.contains(bundle),
           app.activationPolicy == .regular, app.processIdentifier != me { front = app.processIdentifier }
        else { front = nil }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                              kCGNullWindowID) as? [Packet] ?? []
        // Newer macOS keeps a full-screen Dock-owned backdrop at layer 20 above
        // ordinary windows. Only that backdrop is ignored; Dock menus and panels
        // keep blocking like any other non-target window.
        let main = CGDisplayBounds(CGMainDisplayID())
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
    func uniqueSurface(pid: pid_t, on display: DisplayMap) throws -> Surface {
        let candidates = stack.filter { $0.pid == pid && $0.layer == 0 && $0.frame.intersects(display.quartz) }
        guard candidates.count == 1, let item = candidates.first else { throw Problem("windowChoice") }
        return item
    }
    func foregroundSurface(on display: DisplayMap) throws -> Surface {
        guard let front else { throw Problem("focus") }
        let own = stack.filter { $0.pid == front && $0.layer >= 0 && $0.layer <= 25 && $0.frame.intersects(display.quartz) }
        guard let surface = own.first(where: { $0.layer == 0 }) ?? own.first else { throw Problem("focus") }
        return surface
    }
    func uncovered(_ area: CGRect) throws -> Surface {
        let top = stack.first(where: { $0.frame.intersects(area) })
        guard let front, !area.isEmpty, let top,
              top.pid == front, top.layer >= 0, top.layer <= 25, top.frame.contains(area) else {
            Trace.log("guard.blocked", [
                "area": NSStringFromRect(area),
                "front": Int(front ?? 0),
                "frontApp": NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "",
                "top": top.map { "\($0.pid):\($0.layer):\(NSStringFromRect($0.frame))" } ?? "none",
            ])
            throw Problem("blocked")
        }
        return top
    }
}

@MainActor enum ClickGuard {
    // A slow prediction is only a proposal. Refresh it once on-device after
    // checking the original pixels, then require a separate pre-action capture.
    static let maxPredictionAge: TimeInterval = 16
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
    static func bounds(_ points: [CGPoint]) throws -> CGRect {
        guard let p = points.first, let q = points.last, (1...2).contains(points.count),
              points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { throw Problem("bad_point") }
        return CGRect(x: min(p.x, q.x) - 2, y: min(p.y, q.y) - 2,
                      width: abs(p.x - q.x) + 4, height: abs(p.y - q.y) + 4)
    }
    static func checkWindow(_ surface: Surface, display: DisplayMap, area: CGRect) throws {
        // Check the entire drag corridor, not just two endpoints.
        let target = display.cocoaRect(area)
        guard try DisplayMap.primary() == display, display.visible.insetBy(dx: 3, dy: 3).contains(target),
              try Desktop().uncovered(area) == surface else { throw Problem("stale") }
        if NSApp.windows.contains(where: {
            $0.isVisible && !$0.ignoresMouseEvents && $0.frame.intersects(target)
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
    static let namedRoles: Set<String> = ["AXButton", "AXRadioButton", "AXCheckBox", "AXPopUpButton",
                                          "AXLink", "AXDisclosureTriangle", "AXMenuButton"]
    static func control(at point: CGPoint, pid: pid_t, action: PointerAction) throws -> Control {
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
        let controls = namedRoles
        let items: Set<String> = ["AXImage", "AXStaticText", "AXCell", "AXRow", "AXListItem", "AXIcon"]
        guard let role = attr("AXRole") as? String,
              attr("AXSubrole") as? String != "AXCloseButton" else { throw Problem("control") }
        let scrollArea = action.scroll != nil && ["AXScrollArea", "AXWebArea", "AXList", "AXTable"].contains(role)
        guard controls.contains(role) || (action != .click && items.contains(role)) || scrollArea,
              controls.contains(role) ? (attr("AXEnabled") as? Bool == true) : (attr("AXEnabled") as? Bool != false)
        else { throw Problem("control") }
        var labels = ["AXTitle", "AXDescription", "AXHelp"].compactMap { attr($0) as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if labels.isEmpty, scrollArea { labels.append("滚动区域") }
        guard let label = labels.first, label.count <= 48, !label.contains("\n"),
              eligible(labels.joined(separator: " ")), Bar.canShowControl(label) else { throw Problem("control") }
        return Control(element: item, role: role, label: label)
    }

}
