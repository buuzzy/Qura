import AppKit
import ApplicationServices

/// The browser address stays here. No path, window title, DOM, browser
/// permission or code from the selected document is sent to the core.
enum PagePolicy {
    static func localHTML(_ address: String) -> Bool {
        guard address.lowercased().hasPrefix("file://"), let url = URL(string: address),
              url.isFileURL, url.path.hasPrefix("/"), !url.path.hasPrefix("//"), !url.path.contains("\\"),
              url.user == nil, url.password == nil, url.port == nil,
              ["", "localhost"].contains(url.host?.lowercased() ?? ""),
              ["html", "htm"].contains(url.pathExtension.lowercased()) else { return false }
        return true
    }
    static func accepts(_ area: CGRect, on display: DisplayMap) -> Bool {
        area.width >= 120 && area.height >= 90 && display.quartz.contains(area)
            && display.visible.insetBy(dx: 3, dy: 3).contains(display.cocoaRect(area))
    }
    static let contentRoles: Set<String> = ["AXWebArea", "AXGroup", "AXImage", "AXCanvas", "AXStaticText",
        "AXButton", "AXRadioButton", "AXCheckBox", "AXList", "AXListItem", "AXRow", "AXCell", "AXTable",
        "AXScrollArea", "AXHeading", "AXLayoutArea", "AXGenericContainer", "AXSection"]
}

/// Pin to a single frontmost window AND its original web accessibility subtree.
/// A tab switch inside the same browser window must invalidate this capability.
@MainActor struct PageScope {
    let display: DisplayMap
    let area: CGRect
    let surface: Surface
    let focus: FocusedWindow
    private let web: AXUIElement
    private let webURL: String?
    private let document: String?

    init(area: CGRect, display: DisplayMap, pid: pid_t) throws {
        let focus = try FocusedWindow()
        guard focus.pid == pid, FrontAction.browsers.contains(focus.app.bundleIdentifier ?? ""),
              PagePolicy.accepts(area, on: display) else { throw Problem("scope") }
        let surface = try Desktop().uncovered(area)
        guard surface.pid == pid else { throw Problem("scope") }
        let center = CGPoint(x: area.midX, y: area.midY)
        let web = try Self.webArea(at: center, focus: focus, inspect: false)
        let document = Access.address(focus.window, "AXDocument")
        let webURL = Access.address(web, "AXURL")
        guard let address = webURL ?? document, PagePolicy.localHTML(address) else { throw Problem("scope") }
        if let document, !PagePolicy.localHTML(document) { throw Problem("scope") }
        self.display = display; self.area = area; self.surface = surface; self.focus = focus
        self.web = web; self.webURL = webURL; self.document = document
        try validate()
    }

    private static func webArea(at p: CGPoint, focus: FocusedWindow, inspect: Bool) throws -> AXUIElement {
        var node = try Access.hit(p, root: focus.root)
        let until = now() + 0.35
        for _ in 0..<24 {
            guard now() < until, let role = Access.read(node, "AXRole") as? String else { throw Problem("scope") }
            if role == "AXWebArea" { return node }
            if inspect {
                guard PagePolicy.contentRoles.contains(role), Access.read(node, "AXEnabled") as? Bool != false,
                      Access.read(node, "AXModal") as? Bool != true else { throw Problem("blocked") }
                for key in ["AXTitle", "AXDescription", "AXHelp"] {
                    if let label = Access.read(node, key) as? String, !label.isEmpty, !ClickGuard.eligible(label) {
                        throw Problem("sensitive")
                    }
                }
            }
            guard let parent = Access.element(node, "AXParent"), !CFEqual(parent, node) else { throw Problem("scope") }
            node = parent
        }
        throw Problem("scope")
    }

    func validate(checkEdges: Bool = true) throws {
        do {
            try focus.validate()
            guard try DisplayMap.primary() == display, try Desktop().uncovered(area) == surface,
                  Access.address(focus.window, "AXDocument") == document,
                  Access.address(web, "AXURL") == webURL else { throw Problem("pageChanged") }
            var samples = [CGPoint(x: area.midX, y: area.midY)]
            if checkEdges {
                // Recheck after capture too: a toolbar/sidebar may have expanded
                // without moving the browser's outer window.
                for x in [area.minX + 1, area.maxX - 1] {
                    for y in [area.minY + 1, area.maxY - 1] { samples.append(CGPoint(x: x, y: y)) }
                }
            }
            let deadline = now() + 0.55
            for point in samples {
                let current = try Self.webArea(at: point, focus: focus, inspect: false)
                guard now() < deadline, CFEqual(web, current) else { throw Problem("pageChanged") }
            }
        } catch { throw Problem("pageChanged") }
    }
    func validateTargets(_ points: [CGPoint]) throws {
        try validate()
        guard area.contains(try ClickGuard.bounds(points)) else { throw Problem("blocked") }
        for point in points {
            let current = try Self.webArea(at: point, focus: focus, inspect: true)
            guard CFEqual(web, current) else { throw Problem("blocked") }
        }
    }
}

/// An unapproved first step has no PageRun. Only the native mouse-up handler
/// creates one. A fresh, single-use key is issued after each changed frame.
struct PageStep {
    let goal: String
    let index: Int
    let key: String
    init?(_ packet: Packet) {
        guard packet.count == 3, let goal = packet["goal"] as? String, !goal.isEmpty,
              goal == goal.trimmingCharacters(in: .whitespacesAndNewlines), goal.unicodeScalars.count <= 40,
              let index = Spot.integer(packet["index"]), (1...PageRun.limit).contains(index),
              let key = packet["key"] as? String,
              index == 1 ? key == "start" : key.range(of: #"\A[a-f0-9]{8}\z"#, options: .regularExpression) != nil
        else { return nil }
        self.goal = goal; self.index = index; self.key = key
    }
}

struct PageRun {
    static let limit = 8
    let goal: String
    let deadline: TimeInterval
    private(set) var index = 1
    private(set) var calls: [(String, String?)]
    private var expected: String?
    private var issued: Set<String> = []
    private(set) var previous: Still?
    private var lastSpots: [Spot] = []

    func consistent(_ frame: Still, spots: [Spot], action: PointerAction) -> Bool {
        guard expected == nil, frame.taken < deadline, action != .point,
              spots.count == action.arity, let first = spots.first else { return false }
        if index == 1 { return true }
        guard let previous, frame.taken > previous.taken,
              (lastSpots + spots).allSatisfy({ previous.agrees(with: frame, at: $0) }) else { return false }
        // An application activation has a verified window but no pointer location.
        guard let last = lastSpots.first else { return true }
        let point = first.quartz(frame.viewport), prior = last.quartz(frame.viewport)
        return action.scroll != nil || hypot(prior.x - point.x, prior.y - point.y) >= 5
    }
    init(goal: String, call: String, response: String?, time: TimeInterval) {
        self.goal = goal; deadline = time + 90; calls = [(call, response)]
    }
    mutating func advance(observation: String, frame: Still, spots: [Spot], time: TimeInterval) -> String? {
        let desktop = frame.viewport == frame.display.quartz
        let verified = desktop && ((["focused", "navigated"].contains(observation) && spots.isEmpty)
            || (observation == "entered" && spots.count == 1))
        let changed = observation == "changed" || (observation == "window_changed" && frame.viewport == frame.display.quartz)
        guard expected == nil, verified || (changed && (1...2).contains(spots.count)),
              time < deadline, (index < Self.limit), frame.taken > (previous?.taken ?? -.infinity),
              frame.taken <= time, time - frame.taken < 2 else { return nil }
        let key = String(UUID().uuidString.prefix(8)).lowercased()
        guard issued.insert(key).inserted else { return nil }
        previous = frame; lastSpots = spots; expected = key
        return key
    }
    mutating func consume(_ step: PageStep, call: String, response: String?, time: TimeInterval) -> Bool {
        guard time < deadline, index < Self.limit, step.goal == goal, step.index == index + 1,
              let previous, previous.taken <= time, !call.isEmpty,
              let expected, expected == step.key,
              !calls.contains(where: { $0.0 == call || (response != nil && $0.1 == response) }) else { return false }
        self.expected = nil; index += 1; calls.append((call, response))
        return true
    }
}
