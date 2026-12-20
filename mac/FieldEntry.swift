import AppKit
import ApplicationServices

/// Only filtered control metadata leaves the host. Opaque node IDs link adjacent tables locally.
@MainActor enum NativeTarget {
    static let capacity = 150
    struct Item: Equatable {
        let role: String
        let label: String
        let search: Bool
        init(_ role: String, _ label: String, search: Bool = false) {
            self.role = role; self.label = label; self.search = search
        }
    }
    private static func key(_ value: String) -> String {
        value.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespaces).lowercased()
    }
    static func resolve(_ items: [Item], target: String, action: PointerAction, nth: Int? = nil) throws -> Int? {
        let wanted = key(target)
        guard !wanted.isEmpty, ClickGuard.eligible(target) else { throw Problem("sensitive") }
        let genericSearch = ["搜索框", "搜索栏", "查找框", "搜索", "search", "search field", "search box"].contains(wanted)
        let genericArea = ["正文", "文档正文", "编辑区", "文本区", "text area"].contains(wanted)
        var matched: [Int] = []
        for (index, item) in items.enumerated() {
            let label = key(item.label)
            let matches: Bool
            switch action {
            case .typeText:
                matches = !item.search && ["AXTextArea", "AXTextField"].contains(item.role) &&
                    (label == wanted || (genericArea && item.role == "AXTextArea"))
            case .search:
                matches = item.search && ["AXTextField", "AXSearchField"].contains(item.role) && (genericSearch || label == wanted)
            case .click, .hover:
                matches = ClickGuard.namedRoles.contains(item.role) && (label == wanted ||
                    (item.role == "AXButton" && (label + "按钮" == wanted || label + " button" == wanted)))
            default: continue
            }
            guard matches else { continue }
            guard !label.isEmpty, ClickGuard.eligible(item.label), item.label.count <= 48 else { throw Problem("control") }
            matched.append(index)
        }
        if matched.count <= 1 { return matched.first }
        // Several controls share the same label. The model may pick a specific
        // occurrence (1-based, readable-text order) when identical labels are
        // not interchangeable; otherwise the choice stays ambiguous.
        guard let nth, (1...matched.count).contains(nth) else { throw Problem("ambiguousControl") }
        return matched[nth - 1]
    }
    typealias Hit = (spot: Spot, element: AXUIElement, item: Item)
    fileprivate struct Entry {
        let node: AXUIElement
        let item: Item
        let rect: CGRect
        var depth = 0
        var parent = ""
        var identity = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        var flags: [String: Bool] = [:]
    }
    struct Index {
        fileprivate let window: AXUIElement
        fileprivate let surface: Surface
        fileprivate let display: DisplayMap
        fileprivate let entries: [Entry]
        fileprivate let spots: [Spot]
        let background: Bool
        var rows: [Packet] {
            zip(entries, spots).map { entry, spot in
                var row: Packet = ["role": entry.item.search ? "AXSearchField" : entry.item.role,
                    "name": entry.item.label, "depth": entry.depth, "parent": entry.parent,
                    "node": entry.identity, "background": background, "x": spot.x, "y": spot.y]
                for (key, flag) in entry.flags { row[key] = flag }
                return row
            }
        }
    }
    static func slot(_ ref: String, key: String, count: Int) throws -> Int {
        guard (1...capacity).contains(count), key.range(of: #"\A[a-f0-9]{8}\z"#, options: .regularExpression) != nil,
              let slot = (1...count).first(where: { ref == "\(key):\($0)" }) else { throw Problem("stale") }
        return slot - 1
    }
    private static func project(_ entry: Entry, surface: Surface, viewport: CGRect) -> Spot? {
        let rect = entry.rect.intersection(surface.frame).intersection(viewport)
        guard !rect.isNull, rect.width > 6, rect.height > 6,
              let spot = Spot.projecting(CGPoint(x: rect.midX, y: rect.midY), in: viewport),
              rect.contains(spot.quartz(viewport)) else { return nil }
        return spot
    }
    private static func entry(_ node: AXUIElement, role: String, action: PointerAction, binding: DesktopFocus) throws -> Entry? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(node, &pid) == .success, pid == binding.focus.pid,
              let owner = Access.element(node, "AXWindow"), CFEqual(owner, binding.focus.window),
              Access.read(node, "AXSubrole") as? String != "AXCloseButton",
              Access.read(node, "AXProtectedContent") as? Bool != true else { return nil }
        let item: Item
        if action.isField {
            item = try FieldEntry.metadata(node, role: role, search: action == .search)
        } else {
            let labels = ["AXTitle", "AXDescription"].compactMap { Access.read(node, $0) as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard let label = labels.first(where: { !$0.isEmpty }) else { return nil }
            item = Item(role, label)
        }
        guard let origin = Access.read(node, "AXPosition"), CFGetTypeID(origin) == AXValueGetTypeID(),
              let size = Access.read(node, "AXSize"), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        guard AXValueGetValue(origin as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s),
              p.x.isFinite, p.y.isFinite, s.width.isFinite, s.height.isFinite, s.width > 0, s.height > 0 else { return nil }
        var result = Entry(node: node, item: item, rect: CGRect(origin: p, size: s))
        result.flags["enabled"] = Access.read(node, "AXEnabled") as? Bool != false
        result.flags["focused"] = Access.read(node, "AXFocused") as? Bool
        result.flags["selected"] = Access.read(node, "AXSelected") as? Bool
        result.flags["expanded"] = Access.read(node, "AXExpanded") as? Bool
        if action.isField {
            result.flags["empty"] = (Access.read(node, "AXValue") as? String)?.isEmpty == true
            result.flags["native"] = true
        } else {
            if ["AXRadioButton", "AXCheckBox"].contains(role), let state = Access.read(node, "AXValue") as? NSNumber {
                result.flags["selected"] = state.boolValue
            }
            var names: CFArray?
            let supported = AXUIElementCopyActionNames(node, &names) == .success && (names as? [String])?.contains("AXPress") == true
            result.flags["native"] = supported && AppScope.taskGesture(.click, role: role, label: item.label, target: item.label, native: true)
        }
        return result
    }
    private static func scan(in binding: DesktopFocus, action: PointerAction?, viewport: CGRect, until end: TimeInterval) async throws -> [Entry]? {
        try binding.validate()
        var queue = [(binding.focus.window, 0, "")], index = 0
        var table: [Entry] = []
        let cutoff = action == nil ? end - 0.09 : end
        while index < queue.count {
            await Task.yield(); try Task.checkCancellation()
            if now() >= cutoff || table.count >= capacity {
                if action != nil { return nil }
                break
            }
            let (node, depth, parent) = queue[index]; index += 1
            AXUIElementSetMessagingTimeout(node, 0.06)
            guard let role = Access.read(node, "AXRole") as? String else {
                if action != nil { return nil }
                continue
            }
            if role == "AXSecureTextField" || Access.read(node, "AXProtectedContent") as? Bool == true { continue }
            if role == "AXSheet" || role == "AXDialog" { throw Problem("stale") }
            let field = ["AXTextField", "AXSearchField", "AXTextArea"].contains(role)
            if (field && action?.isField != false) || (action?.isField != true && ClickGuard.namedRoles.contains(role)) {
                let choices: [PointerAction] = action.map { [$0] } ?? (field ? [.search, .typeText] : [.click])
                for choice in choices {
                    guard now() < end else { return nil }
                    if var candidate = try? entry(node, role: role, action: choice, binding: binding),
                       candidate.rect.intersects(binding.surface.frame), candidate.rect.intersects(viewport),
                       action == nil || candidate.flags["enabled"] == true {
                        candidate.depth = depth; candidate.parent = parent
                        table.append(candidate); break
                    }
                }
            }
            if field { continue }
            var count: CFIndex = 0
            let status = AXUIElementGetAttributeValueCount(node, "AXChildren" as CFString, &count)
            if status == .attributeUnsupported || status == .noValue { continue }
            guard status == .success, count >= 0, depth < 64 else {
                if action != nil { return nil }; continue
            }
            let take = min(count, 640 - queue.count)
            if take != count && action != nil { return nil }
            if take > 0 {
                var raw: CFArray?
                guard AXUIElementCopyAttributeValues(node, "AXChildren" as CFString, 0, take, &raw) == .success,
                      let children = raw as? [AXUIElement], children.count == take else {
                    if action != nil { return nil }; continue
                }
                queue += children.map { ($0, depth + 1, role) }
            }
        }
        try Task.checkCancellation(); try binding.validate()
        return now() < end ? table : nil
    }
    static func index(in binding: DesktopFocus, viewport: CGRect, until end: TimeInterval, prior: Index? = nil) async throws -> Index? {
        guard viewport == binding.display.quartz, now() < end,
              let table = try await scan(in: binding, action: nil, viewport: viewport, until: end) else { return nil }
        var entries: [Entry] = [], spots: [Spot] = []
        let root = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(root, 0.04)
        for var candidate in table {
            await Task.yield(); try Task.checkCancellation()
            if now() >= end || entries.count == capacity { break }
            guard ClickGuard.eligible(candidate.item.label), candidate.item.label.unicodeScalars.count <= 48,
                  let spot = project(candidate, surface: binding.surface, viewport: viewport),
                  !spots.contains(spot), !entries.contains(where: { CFEqual($0.node, candidate.node) }) else { continue }
            if !binding.background && candidate.flags["native"] != true {
                guard let hit = try? Access.hit(spot.quartz(viewport), root: root), CFEqual(hit, candidate.node) else { continue }
            }
            if let prior, prior.surface == binding.surface, CFEqual(prior.window, binding.focus.window),
               let old = prior.entries.first(where: { CFEqual($0.node, candidate.node) && $0.item == candidate.item }) {
                candidate.identity = old.identity
            }
            entries.append(candidate); spots.append(spot)
        }
        guard !entries.isEmpty else { return nil }
        try binding.validate()
        return Index(window: binding.focus.window, surface: binding.surface, display: binding.display,
                     entries: entries, spots: spots, background: binding.background)
    }
    static func referenced(_ ref: String, key: String, index: Index?, in binding: DesktopFocus,
                           action: PointerAction, target: String, viewport: CGRect) throws -> Hit {
        try binding.validate()
        guard let index, index.display == binding.display, viewport == index.display.quartz,
              index.surface == binding.surface, CFEqual(index.window, binding.focus.window) else { throw Problem("stale") }
        let i = try slot(ref, key: key, count: index.entries.count)
        let entry = index.entries[i]
        guard try resolve([entry.item], target: target, action: action) == 0 else { throw Problem("stale") }
        let hit = try recheck(entry, in: binding, action: action, viewport: viewport)
        guard hit.spot == index.spots[i] else { throw Problem("stale") }
        return hit
    }
    static func supportsDirect(_ plan: PointerPlan, index: Index?) throws -> Bool {
        guard let index, let ref = plan.controlRef, let key = plan.step?.key,
              plan.action.isField || plan.action == .click else { return false }
        let position = try slot(ref, key: key, count: index.entries.count)
        return index.entries[position].flags["native"] == true
    }
    // A false result means unsupported BEFORE dispatch. AX errors after dispatch
    // must never fall back to a second physical click.
    static func dispatch(_ plan: PointerPlan, hit: Hit, index: Index, binding: DesktopFocus,
                         willPost: () throws -> Void) throws -> Bool {
        guard let ref = plan.controlRef, let key = plan.step?.key, plan.action.isField || plan.action == .click else { return false }
        guard try supportsDirect(plan, index: index) else { return false }
        let fresh = try referenced(ref, key: key, index: index, in: binding, action: plan.action,
                                   target: plan.target, viewport: binding.display.quartz)
        guard CFEqual(hit.element, fresh.element), hit.spot == fresh.spot,
              AppScope.taskGesture(plan.action, role: fresh.item.role, label: fresh.item.label, target: plan.target, native: true)
        else { throw Problem("stale") }
        if plan.action.isField {
            guard let input = plan.input, FieldEntry.accepts(input),
                  (Access.read(fresh.element, "AXValue") as? String)?.isEmpty == true else { throw Problem("fieldBusy") }
            try willPost()
            guard AXUIElementSetAttributeValue(fresh.element, "AXValue" as CFString, input as CFString) == .success else { throw Problem("partial") }
        } else {
            try willPost()
            guard AXUIElementPerformAction(fresh.element, "AXPress" as CFString) == .success else { throw Problem("partial") }
        }
        return true
    }
    /// Confirm a write by reading the control's own value. Web and Electron
    /// fields publish AXValue lazily, so poll briefly instead of failing on the
    /// first read. Metadata is not re-derived: once a field holds text its label
    /// can legitimately change, and that must not fail an accepted write.
    static func confirms(_ hit: Hit, input: String, in binding: DesktopFocus) async -> Bool {
        var pid: pid_t = 0
        guard AXUIElementGetPid(hit.element, &pid) == .success, pid == binding.focus.pid,
              let owner = Access.element(hit.element, "AXWindow"), CFEqual(owner, binding.focus.window) else { return false }
        let end = now() + 1.2
        repeat {
            if let value = Access.read(hit.element, "AXValue") as? String,
               value.utf8.elementsEqual(input.utf8) { return true }
            if Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 120_000_000)
        } while now() < end
        return false
    }
    struct SliderHit {
        let element: AXUIElement
        let label: String
        let rect: CGRect
        let value: Double
        let minimum: Double
        let maximum: Double
    }
    /// Find a labelled slider in the bound window and read its value range.
    /// Works for native sliders and web/Electron range inputs that expose the
    /// AXSlider role; used by the realtime `slide` action.
    static func slider(in binding: DesktopFocus, target: String, viewport: CGRect) async throws -> SliderHit? {
        try binding.validate()
        let wanted = key(target)
        guard !wanted.isEmpty else { return nil }
        let end = now() + 0.7
        var queue: [AXUIElement] = [binding.focus.window]
        var index = 0, visited = 0
        var exact: SliderHit?
        var partial: SliderHit?
        while index < queue.count, visited < 650, now() < end {
            await Task.yield(); try Task.checkCancellation()
            let node = queue[index]; index += 1; visited += 1
            AXUIElementSetMessagingTimeout(node, 0.06)
            guard let role = Access.read(node, "AXRole") as? String else { continue }
            if role == "AXSecureTextField" || Access.read(node, "AXProtectedContent") as? Bool == true { continue }
            if role == "AXSlider" || role == "AXScrollBar" {
                let labels = ["AXTitle", "AXDescription", "AXHelp", "AXPlaceholderValue"]
                    .compactMap { Access.read(node, $0) as? String }
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                let label = labels.first ?? "滑杆"
                let names = labels.map(key) + [key(label)]
                let isExact = names.contains(wanted)
                let isPartial = names.contains(where: { !$0.isEmpty && ($0.contains(wanted) || wanted.contains($0)) })
                if (isExact || isPartial), Access.read(node, "AXEnabled") as? Bool != false,
                   let origin = Access.read(node, "AXPosition"), CFGetTypeID(origin) == AXValueGetTypeID(),
                   let size = Access.read(node, "AXSize"), CFGetTypeID(size) == AXValueGetTypeID() {
                    var p = CGPoint.zero, s = CGSize.zero
                    if AXValueGetValue(origin as! AXValue, .cgPoint, &p),
                       AXValueGetValue(size as! AXValue, .cgSize, &s),
                       p.x.isFinite, p.y.isFinite, s.width > 0, s.height > 0 {
                        let rect = CGRect(origin: p, size: s)
                        if rect.intersects(binding.surface.frame), rect.intersects(viewport) {
                            let value = (Access.read(node, "AXValue") as? NSNumber)?.doubleValue ?? 0
                            let minimum = (Access.read(node, "AXMinValue") as? NSNumber)?.doubleValue ?? 0
                            let maximum = (Access.read(node, "AXMaxValue") as? NSNumber)?.doubleValue ?? 100
                            let hit = SliderHit(element: node, label: label, rect: rect, value: value,
                                                minimum: minimum, maximum: maximum)
                            if isExact { exact = hit; break }
                            if partial == nil { partial = hit }
                        }
                    }
                }
                continue
            }
            var count: CFIndex = 0
            guard AXUIElementGetAttributeValueCount(node, "AXChildren" as CFString, &count) == .success,
                  count > 0 else { continue }
            let room = 640 - queue.count
            guard room > 0 else { break }
            let take = min(count, room)
            var raw: CFArray?
            guard AXUIElementCopyAttributeValues(node, "AXChildren" as CFString, 0, take, &raw) == .success,
                  let children = raw as? [AXUIElement], !children.isEmpty else { continue }
            queue.append(contentsOf: children)
        }
        return exact ?? partial
    }

    static func find(in binding: DesktopFocus, action: PointerAction, target: String, viewport: CGRect,
                     nth: Int? = nil) async throws -> Hit? {
        guard action.isField || action == .click || action == .hover else { return nil }
        let end = now() + 0.65
        guard let table = try await scan(in: binding, action: action, viewport: viewport, until: end),
              let slot = try resolve(table.map(\.item), target: target, action: action, nth: nth), now() < end else { return nil }
        return try recheck(table[slot], in: binding, action: action, viewport: viewport)
    }
    private static func recheck(_ hit: Entry, in binding: DesktopFocus, action: PointerAction, viewport: CGRect) throws -> Hit {
        guard let role = Access.read(hit.node, "AXRole") as? String,
              let fresh = try entry(hit.node, role: role, action: action, binding: binding),
              fresh.item == hit.item, fresh.rect == hit.rect, fresh.flags["enabled"] == true,
              fresh.flags["selected"] == hit.flags["selected"], fresh.flags["expanded"] == hit.flags["expanded"],
              fresh.flags["empty"] == hit.flags["empty"], fresh.flags["native"] == hit.flags["native"]
        else { throw Problem("stale") }
        guard let spot = project(hit, surface: binding.surface, viewport: viewport) else { throw Problem("stale") }
        try Task.checkCancellation(); try binding.validate()
        return (spot, hit.node, hit.item)
    }
}

/// Blank fields only. No return, clipboard, submission or automatic retry.
@MainActor enum FieldEntry {
    static func accepts(_ text: String) -> Bool {
        guard (1...300).contains(text.count),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return text.unicodeScalars.allSatisfy { scalar in
            scalar.value == 10 || scalar.value == 9 || !CharacterSet.controlCharacters.contains(scalar)
        }
    }
    /// A writable text field of the bound window. Local security screening is
    /// intentionally relaxed while the operator is evaluated end to end;
    /// password fields stay excluded by role.
    static func permits(role: String, subrole: String, labels: String, search: Bool) -> Bool {
        guard ["AXTextField", "AXTextArea", "AXSearchField"].contains(role),
              ["", "AXUnknown", "AXSearchField", "AXStandardTextField"].contains(subrole) else { return false }
        let isSearch = role == "AXSearchField" || subrole == "AXSearchField" ||
            labels.range(of: #"(?i)搜索|查找|检索|\b(search|find)\b"#, options: .regularExpression) != nil
        return isSearch == search
    }
    static func metadata(_ item: AXUIElement, role: String, search: Bool) throws -> NativeTarget.Item {
        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(item, "AXSubrole" as CFString, &raw)
        guard status == .attributeUnsupported || status == .noValue || (status == .success && (raw as? String) != nil) else { throw Problem("field") }
        let subrole = raw as? String ?? ""
        let labels = ["AXTitle", "AXDescription", "AXPlaceholderValue"].compactMap { Access.read(item, $0) as? String }.filter { !$0.isEmpty }
        let fallback = (role == "AXSearchField" || subrole == "AXSearchField") ? "搜索框" : (role == "AXTextArea" ? "文档正文" : "")
        let label = labels.first ?? fallback
        let checks = (labels.isEmpty ? [label] : labels) + [Access.read(item, "AXHelp") as? String ?? ""].filter { !$0.isEmpty }
        guard !label.isEmpty, permits(role: role, subrole: subrole, labels: checks.joined(separator: " "), search: search),
              Bar.canShowControl(label) else { throw Problem("field") }
        var writable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(item, "AXValue" as CFString, &writable) == .success,
              writable.boolValue else { throw Problem("readOnly") }
        return NativeTarget.Item(role, label, search: search)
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
              Access.read(item, "AXEnabled") as? Bool != false,
              Access.read(item, "AXProtectedContent") as? Bool != true else { throw Problem("field") }
        let info = try metadata(item, role: role, search: search)
        let control = ClickGuard.Control(element: item, role: role, label: info.label)
        if let expected, expected != control { throw Problem("stale") }
        guard let actual = Access.read(item, "AXValue") as? String else { throw Problem("field") }
        guard actual.utf8.elementsEqual(value.utf8) else { throw Problem(value.isEmpty ? "fieldBusy" : "field") }
        return control
    }
    static func write(_ text: String, at point: CGPoint, binding: DesktopFocus, search: Bool,
                      expected: ClickGuard.Control, deadline: TimeInterval, willWrite: () throws -> Void) throws {
        guard accepts(text) else { throw Problem("sensitive") }
        let item = try inspect(point, binding: binding, search: search, expected: expected)
        try ClickGuard.checkWindow(binding.surface, display: binding.display, area: ClickGuard.bounds([point]))
        try Task.checkCancellation()
        guard now() < deadline, NSEvent.pressedMouseButtons == 0,
              NSEvent.modifierFlags.intersection([.option, .command, .shift, .control]).isEmpty else { throw Problem("stale") }
        guard let last = Access.read(item.element, "AXValue") as? String else { throw Problem("field") }
        guard last.isEmpty else { throw Problem("fieldBusy") }
        guard now() < deadline else { throw Problem("stale") }
        try willWrite()
        guard AXUIElementSetAttributeValue(item.element, "AXValue" as CFString, text as CFString) == .success
        else { throw Problem("partial") }
    }
}
