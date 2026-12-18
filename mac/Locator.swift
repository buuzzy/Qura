import AppKit
import ApplicationServices

/// Live model cancellations arrive directly on the socket. Remember them across
/// jobs, but not across sessions. IDs are not drawn, logged or persisted.
struct Revocations {
    private var ids: [String] = []
    mutating func record(calls: [String], response: String?) {
        for id in calls.suffix(256) where !id.isEmpty && id.utf8.count <= 1024 { ids.append("c:" + id) }
        if let response, !response.isEmpty, response.utf8.count <= 1024 { ids.append("r:" + response) }
        if ids.count > 256 { ids.removeFirst(ids.count - 256) }
    }
    func contains(call: String?, response: String?) -> Bool {
        if let call, ids.contains("c:" + call) { return true }
        if let response, ids.contains("r:" + response) { return true }
        return false
    }
}

/// A drag is one user action but two billable predictions. A fast follow-up
/// waits for the one-second interval rather than queuing more work.
struct ActionBudget {
    static let limit = 20
    private var accepted: Set<String> = []
    private var last: TimeInterval = -.infinity
    var available: Bool { accepted.count < Self.limit }
    mutating func claim(_ call: String, at time: TimeInterval, followUp: Bool = false) throws -> TimeInterval {
        guard available else { throw Problem("budget") }
        guard !accepted.contains(call) else { throw Problem("bad_tool") }
        let delay = max(0, last + 1 - time)
        guard delay == 0 || (followUp && delay <= 1) else { throw Problem("rate") }
        accepted.insert(call); last = time + delay
        return delay
    }
}

/// Validate intent on the host, independently of the tool declaration. nil
/// livePage means a local, one-shot probe, false = desktop, true = cropped page.
struct PointerPlan {
    let target: String
    let input: String?
    let destination: String
    let action: PointerAction
    let models: [String]
    let requests: [Packet]
    let step: PageStep?
    let execute: Bool
    let call: String?
    let response: String?
    var description: String { destination.isEmpty ? target : "起点：\(target)\n终点：\(destination)" }
    var comparison: Bool { models.count == 2 && action == .point }

    static func validID(_ value: String?) -> Bool {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.unicodeScalars.count <= 256 else { return false }
        return value.rangeOfCharacter(from: .controlCharacters) == nil
    }
    @MainActor init(_ packet: Packet, prefs: Preferences, probe: Probe?, livePage: Bool?) throws {
        guard let target = packet["target"] as? String, let destination = packet["destination"] as? String,
              let raw = packet["action"] as? String, let action = PointerAction(rawValue: raw),
              Spot.boolean(packet["click"]) == (action == .click),
              let incoming = packet["requests"] as? [Packet], let origin = packet["origin"] as? String,
              (action == .drag) == !destination.isEmpty else { throw Problem("protocol") }
        guard target.unicodeScalars.count <= 240, ClickGuard.eligible(target),
              destination.isEmpty || (destination.unicodeScalars.count <= 240 && ClickGuard.eligible(destination)
                  && destination.caseInsensitiveCompare(target) != .orderedSame) else { throw Problem("sensitive") }
        let call = packet["callID"] as? String, response = packet["responseID"] as? String
        if action.isField {
            guard livePage == false, prefs.allowClick, let body = packet["step"] as? Packet,
                  let step = PageStep(body), step.index > 1, let text = packet["text"] as? String,
                  FieldEntry.accepts(text), !target.localizedCaseInsensitiveContains(text) else { throw Problem("field") }
            input = text
        } else {
            guard packet["text"] == nil else { throw Problem("protocol") }
            input = nil
        }
        var expected = Array(repeating: prefs.primaryModel, count: action.arity)
        if let livePage {
            guard origin == "voice", probe == nil, Self.validID(call),
                  prefs.isGoogle ? response == nil : Self.validID(response) else { throw Problem("bad_tool") }
            if (livePage || packet["step"] != nil) && action != .point {
                guard prefs.allowClick, let body = packet["step"] as? Packet, let step = PageStep(body),
                      ClickGuard.eligible(step.goal) else { throw Problem("step") }
                self.step = step
            } else {
                guard packet["step"] == nil else { throw Problem("step") }
                step = nil
            }
        } else {
            guard origin == "manual", let probe, probe.target == target, call == nil, response == nil,
                  packet["step"] == nil, action == (probe.click && !probe.compare ? .click : .point)
            else { throw Problem("protocol") }
            if probe.compare { expected = [prefs.holo, prefs.qwen] }
            step = nil
        }
        guard incoming.count == expected.count, incoming.compactMap({ $0["model"] as? String }) == expected
        else { throw Problem("protocol") }
        self.target = target; self.destination = destination; self.action = action
        self.call = call; self.response = response; models = expected; requests = incoming
        execute = prefs.allowClick && action != .point
    }
    func rows(_ packet: Packet) throws -> [Packet] {
        guard packet["target"] as? String == target, packet["action"] as? String == action.rawValue,
              let rows = packet["rows"] as? [Packet], rows.count == models.count,
              rows.compactMap({ $0["model"] as? String }) == models,
              let executable = Spot.boolean(packet["executable"]),
              Spot.boolean(packet["click"]) == (action == .click && executable) else { throw Problem("protocol") }
        if action == .drag {
            for (slot, row) in rows.enumerated() where Spot.integer(row["slot"]) != slot { throw Problem("protocol") }
        }
        let spots = rows.compactMap { Spot(row: $0) }
        guard executable == (action != .point && spots.count == action.arity),
              action != .drag || spots.isEmpty || (spots.count == 2 && spots[0] != spots[1]) else { throw Problem("bad_point") }
        return rows
    }
}

@MainActor final class Locator {
    private final class Job {
        let id: String
        let callID: String?
        let responseID: String?
        let plan: PointerPlan?
        var source: ScreenSource?
        var frame: Still?
        var desktop: Desktop?
        var front: pid_t?
        var waiting = false
        var reviewing = false
        var posted = false
        var nativeStep: PageStep?
        var choice: WindowChoice?
        var navigation: WindowCommand?
        var field: ClickGuard.Control?
        var step: PageStep? { plan?.step ?? nativeStep }
        var activating = false
        var awaitingFeedback = false
        var summary = ""
        let localID = UUID()
        var activityTitle = "应用操作"
        init(_ id: String, call: String?, response: String?, plan: PointerPlan? = nil) {
            self.id = id; callID = call; responseID = response; self.plan = plan
        }
    }
    private struct Review {
        let spots: [Spot]
        let points: [CGPoint]
        let area: CGRect
        let surface: Surface
        let controls: [ClickGuard.Control]
        let deadline: TimeInterval
    }
    private let guides = Guides()
    private let pointer = PointerDriver()
    private var job: Job?
    private var pageRun: PageRun?
    private var binding: DesktopFocus?
    var switchingSpace: Bool { job?.activating == true }
    private var operation: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var previewID: String?
    private var previewCall: String?
    private var previewResponse: String?
    private var revoked = Revocations()
    private var manual: Probe?
    private var budget = ActionBudget()
    var scope = AppScope()
    var activity: (ActivityEvent) -> Void = { _ in }
    var avoid: (CGRect?) -> Void = { _ in }
    private func record(_ current: Job, _ stage: ActivityEvent.Stage, title: String? = nil) {
        guard job === current else { return }
        activity(ActivityEvent(localID: current.localID, step: current.step?.index,
                               action: title ?? current.activityTitle, stage: stage))
    }
    private func recordGoal(_ current: Job) {
        if let step = current.step, step.index == 1 {
            record(current, .goal, title: ActivityEvent.label(step.goal))
        }
    }
    func recordStop(_ stage: ActivityEvent.Stage) {
        guard busy else { return }
        if let current = job { record(current, stage) }
        else { activity(ActivityEvent(localID: UUID(), step: pageRun?.index,
                                      action: pageRun == nil ? "定位" : "连续任务", stage: stage)) }
    }
    var send: (Packet) -> Void = { _ in }
    var show: (String, String, Approval?) -> Void = { _, _, _ in }
    var dismiss: () -> Void = {}
    var notice: (String) -> Void = { _ in }
    var stopSharing: (String) -> Void = { _ in }
    var cancelTask: (String, ActivityEvent.Stage) -> Void = { _, _ in }
    var busy: Bool { manual != nil || job != nil || previewID != nil || pageRun != nil }
    var alreadyPosted: Bool { job?.posted == true || pageRun?.previous != nil }

    func resetSession() {
        reset(); scope = AppScope(); budget = ActionBudget(); revoked = Revocations()
    }
    func revoke(_ calls: [String] = [], response: String? = nil) {
        revoked.record(calls: calls, response: response)
        if revoked.contains(call: job?.callID ?? previewCall, response: job?.responseID ?? previewResponse) ||
            pageRun?.calls.contains(where: { revoked.contains(call: $0.0, response: $0.1) }) == true {
            recordStop(.revoked); reset(); dismiss()
        }
    }
    private func retireJob() {
        operation?.cancel(); operation = nil
        timer?.cancel(); timer = nil
        pointer.release()
        job?.source?.stream.release()
        job = nil; manual = nil; previewID = nil; previewCall = nil; previewResponse = nil
        guides.clear(); avoid(nil)
    }
    func reset() { retireJob(); pageRun = nil; binding = nil }
    func clear(_ id: String) {
        if job?.id == id || previewID == id { recordStop(.revoked); reset(); dismiss() }
    }
    func probe(_ request: Probe) {
        reset(); manual = request
        show("准备定位", request.target, nil)
        schedule(5) { [weak self] in
            guard let self, self.manual != nil else { return }
            self.cancelTask(Problem("timeout").label, .timeout)
        }
        send(request.packet)
    }
    private func schedule(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        timer?.cancel()
        timer = Task {
            do { try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)) }
            catch { return }
            if !Task.isCancelled { action() }
        }
    }
    private func timeout(_ current: Job, after seconds: TimeInterval, code: String = "timeout") {
        let remaining = pageRun.map { $0.deadline - now() } ?? seconds
        schedule(min(seconds, remaining)) { [weak self, weak current] in
            guard let self, let current, self.job === current else { return }
            if current.awaitingFeedback { self.cancelTask(Problem("feedback").label, .timeout) }
            else { self.fail(current, code, status: "timeout") }
        }
    }
    private func check(_ current: Job) throws {
        try Task.checkCancellation()
        guard job === current, !revoked.contains(call: current.callID, response: current.responseID) else {
            throw CancellationError()
        }
        if let run = pageRun, now() >= run.deadline { throw Problem("timeout") }
    }
    private func finish(_ id: String, _ status: String, recorded: Bool = false) {
        if !recorded && status == "rejected" {
            activity(ActivityEvent(localID: UUID(), step: nil, action: "操作请求", stage: .rejected))
        }
        send(["type": "finish", "id": id, "status": status])
    }
    private func fail(_ current: Job, _ code: String, status: String = "unavailable") {
        guard job === current else { return }
        if code == "pageChanged" || (code == "display" && current.source?.page != nil) {
            stopSharing((current.posted ? "操作已发出。" : "") + Problem("pageChanged").label)
            return
        }
        if current.posted { record(current, .partial) }
        if status == "timeout" || code == "timeout" { record(current, .timeout) }
        else if !current.posted {
            record(current, status == "rejected" ? .rejected : (code == "stale" ? .stale : .unavailable))
        }
        reset()
        // An interrupted double click or drag may already have posted events.
        // Never report it as safe to retry just because feedback failed.
        finish(current.id, current.posted ? "posted" : status, recorded: true)
        if current.nativeStep != nil && current.posted { notice(Problem("focus").label) }
        else { notice(current.posted ? Problem("partial").label : Problem(code).label) }
    }
    func hint(_ code: String) {
        if ["bad_tool", "bad_target", "sensitive", "step", "rate", "budget"].contains(code) {
            activity(ActivityEvent(localID: UUID(), step: nil, action: "操作请求", stage: .rejected))
        }
        if manual != nil { reset() }
        if !busy { notice(Problem(code).label) }
    }

    // MARK: Application and focused-window commands (no grounding request)
    func native(_ packet: Packet, prefs: Preferences, sharing: ScreenSource) {
        guard let id = packet["id"] as? String else { return }
        let response = packet["responseID"] as? String
        guard sharing.page == nil, job == nil, manual == nil,
              let action = packet["action"] as? String, let name = packet["app"] as? String,
              let call = packet["callID"] as? String, PointerPlan.validID(call),
              prefs.isGoogle ? response == nil : PointerPlan.validID(response),
              !revoked.contains(call: call, response: response) else { finish(id, "rejected"); return }
        if packet["step"] != nil {
            do {
                let selecting = action == "select_window"
                let navigating = ["go_back", "go_forward"].contains(action)
                guard prefs.allowClick, selecting || navigating || ["open_app", "switch_app", "restore_window"].contains(action),
                      (packet["window"] != nil) == selecting,
                      let body = packet["step"] as? Packet, let step = PageStep(body),
                      ClickGuard.eligible(step.goal), ClickGuard.eligible(name), !scope.entries.isEmpty
                else { throw Problem("step") }
                let entry = try scope.resolve(name)
                if step.index == 1 {
                    guard pageRun == nil, !navigating else { throw Problem("step") }
                    reset()
                    pageRun = PageRun(goal: step.goal, call: call, response: response, time: now())
                } else {
                    guard var run = pageRun, let binding, selecting || ((binding.entry.id == entry.id) == navigating),
                          run.consume(step, call: call, response: response, time: now()) else { throw Problem("step") }
                    try binding.validate()
                    pageRun = run
                }
                let delay = try budget.claim(call, at: now(), followUp: step.index > 1)
                let current = Job(id, call: call, response: response)
                current.nativeStep = step; current.source = sharing; current.reviewing = true; job = current
                var title = AppScope.commands[action] ?? "选择窗口"
                var context = ""
                if selecting {
                    guard let hint = packet["window"] as? String else { throw Problem("windowChoice") }
                    let choice = try WindowChoice(entry: entry, hint: hint)
                    if let binding, CFEqual(binding.focus.window, choice.window) { throw Problem("step") }
                    current.choice = choice
                    context = "\n标题包含：\(hint)"
                } else if navigating {
                    guard let front = FrontAction(rawValue: action), let binding else { throw Problem("step") }
                    let command = try WindowCommand(front, name: name, scope: scope)
                    guard CFEqual(binding.focus.window, command.focus.window) else { throw Problem("focus") }
                    current.navigation = command; title = front.title
                }
                current.activityTitle = title + " · " + ActivityEvent.label(name)
                recordGoal(current)
                let text = "任务：\(step.goal)\n\(title) · \(name)\(context)\n最多 8 步 / 90 秒"
                let until = min(now() + 15, pageRun?.deadline ?? .infinity)
                if step.index == 1 || selecting || navigating {
                    let approvalEnd = min(until, now() + ClickGuard.maxReview)
                    record(current, .review)
                    show("核对桌面任务", text, Approval(title: step.index == 1 ? "确认开始" : "确认操作") { [weak self, weak current] in
                        guard let self, let current, self.job === current else { return }
                        guard now() < approvalEnd else { self.fail(current, "reviewExpired", status: "timeout"); return }
                        self.executeNative(current, command: current.navigation, action: action, name: name, text: text, until: until, delay: delay)
                    })
                    timeout(current, after: approvalEnd - now(), code: "reviewExpired")
                } else {
                    executeNative(current, command: nil, action: action, name: name, text: text, until: until, delay: delay)
                }
            } catch { reset(); finish(id, "rejected"); notice(Problem(problemCode(error)).label) }
            return
        }
        guard pageRun == nil else { finish(id, "rejected"); return }
        reset()
        guard !scope.entries.isEmpty else {
            finish(id, "rejected"); notice("未授权 · 停止共享后从更多选择应用"); return
        }
        let current = Job(id, call: call, response: response)
        current.source = sharing; job = current
        do {
            _ = try budget.claim(call, at: now())
            let command: WindowCommand?
            let text: String
            if let front = FrontAction(rawValue: action) {
                guard prefs.allowClick else { throw Problem("enableActions") }
                let proposal = try WindowCommand(front, name: name, scope: scope)
                command = proposal; text = "\(proposal.displayName) · \(front.title)"
                current.activityTitle = front.title + " · " + ActivityEvent.label(proposal.displayName)
            } else if let title = AppScope.commands[action] {
                command = nil; text = "\(title)\(name)"
                current.activityTitle = title + ((try? scope.resolve(name)) == nil ? "应用" : ActivityEvent.label(name))
            } else { throw Problem("bad_tool") }
            current.reviewing = true
            let until = now() + ClickGuard.maxReview
            if let command, command.action.needsApproval(scope) {
                record(current, .review)
                let warning = command.action == .closeTab || command.action == .closeWindow ? "\n可能丢失未保存的内容。" : ""
                show("核对前台窗口", text + warning, Approval(title: "确认\(command.action.title)") { [weak self, weak current] in
                    if let current { self?.executeNative(current, command: command, action: action, name: name, text: text, until: until) }
                })
                timeout(current, after: until - now(), code: "reviewExpired")
            } else {
                executeNative(current, command: command, action: action, name: name, text: text, until: until)
            }
        } catch { fail(current, problemCode(error), status: "rejected") }
    }
    private func executeNative(_ current: Job, command: WindowCommand?, action: String, name: String,
                               text: String, until: TimeInterval, delay: TimeInterval = 0) {
        guard job === current, current.reviewing else { return }
        current.reviewing = false; record(current, .preparing); show("应用操作", text, nil)
        guard now() < until else { fail(current, "reviewExpired", status: "timeout"); return }
        timeout(current, after: 8)
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: UInt64(max(delay, 0.35) * 1_000_000_000))
                try self.check(current)
                try self.binding?.validate()
                try current.source?.validate()
                guard now() < until else { throw Problem("stale") }
                self.record(current, .native)
                current.activating = ["switch_app", "open_app", "restore_window", "select_window"].contains(action)
                current.source?.stream.reserve()
                if let choice = current.choice {
                    try choice.raise(until: until) { current.posted = true }
                } else if let command {
                    try await command.perform(deadline: until)
                } else {
                    let result = await self.scope.perform(action, app: name, deadline: until)
                    try self.check(current)
                    if result != "posted" {
                        self.record(current, result == "rejected" ? .rejected : (result == "timeout" ? .timeout : .unavailable))
                        self.reset(); self.finish(current.id, result, recorded: true)
                        self.notice(result == "rejected" ? "应用未授权或名称不唯一" : "操作不可用 · 请检查窗口数量和辅助功能")
                        return
                    }
                }
                try self.check(current)
                current.posted = true
                self.record(current, current.activating ? .accepted : .dispatched)
                if current.activating, let source = current.source {
                    // Even a single switch should not publish a pre-switch image.
                    if current.nativeStep == nil {
                        let entry = try self.scope.resolve(name)
                        let deadline = min(until, now() + 4)
                        while now() < deadline {
                            try self.check(current)
                            if let active = NSWorkspace.shared.frontmostApplication, entry.matches(active) { break }
                            try await Task.sleep(nanoseconds: 120_000_000)
                        }
                        guard let active = NSWorkspace.shared.frontmostApplication, entry.matches(active)
                        else { throw Problem("focus") }
                        self.record(current, .foreground)
                    } else {
                        let expected = try self.scope.resolve(name)
                        let front = try await DesktopFocus.wait(for: expected, on: source.map,
                                                               until: min(until, now() + 5), choice: current.choice)
                        try self.check(current)
                        self.binding = front
                    }
                }
                current.activating = false
                current.source?.stream.reserve()
                try await self.observe(current, before: nil, spots: [])
            } catch { if !Task.isCancelled { self.fail(current, problemCode(error), status: "stale") } }
        }
    }

    // MARK: One immutable screenshot, one or two ordered predictions
    func capture(_ packet: Packet, prefs: Preferences, sharing: ScreenSource?) {
        guard let id = packet["id"] as? String else { return }
        guard job == nil else { finish(id, "rejected"); return }
        let plan: PointerPlan
        var delay: TimeInterval = 0
        do {
            plan = try PointerPlan(packet, prefs: prefs, probe: manual, livePage: sharing.map { $0.page != nil })
            guard !revoked.contains(call: plan.call, response: plan.response) else { throw Problem("cancelled") }
            if let sharing, sharing.page == nil, plan.execute {
                if !scope.entries.isEmpty {
                    guard let app = NSWorkspace.shared.frontmostApplication,
                          scope.entries.contains(where: { $0.matches(app) }) else { throw Problem("appScope") }
                }
                if let step = plan.step {
                    guard step.index > 1, let binding else { throw Problem("step") }
                    try binding.validate()
                }
            }
            if let step = plan.step, step.index > 1 {
                guard let call = plan.call, var run = pageRun,
                      run.consume(step, call: call, response: plan.response, time: now()) else { throw Problem("step") }
                pageRun = run
            } else if pageRun != nil { throw Problem("step") }
            if let call = plan.call { delay = try budget.claim(call, at: now(), followUp: pageRun != nil) }
            try sharing?.validate()
        } catch {
            let code = problemCode(error)
            if code == "pageChanged" { stopSharing(Problem(code).label); return }
            reset(); finish(id, "rejected"); notice(Problem(code).label); return
        }
        let expectedFront = manual?.front ?? (sharing == nil ? nil : NSWorkspace.shared.frontmostApplication?.processIdentifier)
        retireJob()
        let current = Job(id, call: plan.call, response: plan.response, plan: plan)
        current.source = sharing; job = current
        current.activityTitle = plan.action.title + " · " + ActivityEvent.label(plan.target)
        if plan.action == .drag { current.activityTitle += " → " + ActivityEvent.label(plan.destination) }
        recordGoal(current); record(current, .locating)
        let step = plan.step.map { "第 \($0.index)/\(PageRun.limit) 步 · " } ?? ""
        let title = plan.comparison ? "同图对比中" : (plan.action == .drag ? "定位起点和终点" : "\(prefs.primaryTitle) 定位中")
        show(step + title, plan.description, nil)
        timeout(current, after: 18 + delay)
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                try self.check(current)
                let queries = try plan.requests.map { try Query($0, prefs: prefs) }
                try self.check(current)
                let source: ScreenSource
                if let sharing { source = sharing }
                else {
                    // Only an explicit manual probe can create its own full-screen source.
                    guard plan.call == nil, plan.step == nil else { throw Problem("protocol") }
                    try ScreenSource.requestPermission()
                    let limit = now() + 1.5
                    try await Task.sleep(nanoseconds: 260_000_000)
                    while NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier {
                        guard now() < limit else { throw Problem("stale") }
                        try await Task.sleep(nanoseconds: 60_000_000)
                    }
                    source = try await ScreenSource()
                }
                try self.check(current)
                current.source = source
                current.front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                if let expectedFront, current.front != expectedFront { throw Problem("stale") }
                if plan.execute { current.desktop = Desktop() }
                let still = try await source.capture(detail: true)
                let base64 = try await still.jpeg(detail: true)
                try self.check(current); try source.validate()
                guard current.front == NSWorkspace.shared.frontmostApplication?.processIdentifier else { throw Problem("stale") }
                current.frame = still
                let replies = await Query.batch(queries, jpegURL: "data:image/jpeg;base64," + base64)
                try self.check(current); try source.validate()
                guard replies.count == plan.models.count else { throw Problem("protocol") }
                let entries: [Packet] = replies.enumerated().map { slot, result in
                    var row = result.packet
                    if plan.action == .drag { row["slot"] = slot }
                    return row
                }
                current.waiting = true
                self.send(["type": "answers", "id": id, "entries": entries])
            } catch { if !Task.isCancelled { self.fail(current, problemCode(error)) } }
        }
    }

    func points(_ packet: Packet) {
        guard let current = job, current.id == packet["id"] as? String, current.waiting,
              let plan = current.plan, let frame = current.frame else { return }
        current.waiting = false
        let rows: [Packet]
        do {
            rows = try plan.rows(packet)
            try current.source?.validate()
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == current.front else { throw Problem("stale") }
        } catch { fail(current, problemCode(error), status: "stale"); return }
        var marks: [Guides.Mark] = [], lines: [String] = []
        for (index, row) in rows.enumerated() {
            let qwen = Models.vl.contains(plan.models[index])
            let drag = plan.action == .drag
            let name = drag ? (index == 0 ? "起点" : "终点") : (qwen ? "Qwen" : "Holo")
            let ms = row["ms"] as? Int ?? 0
            if let point = Spot(row: row) {
                marks.append(Guides.Mark(spot: point, label: "\(name)  \(ms) ms", secondary: drag ? index == 1 : qwen))
                lines.append("\(name)  (\(point.x), \(point.y))  ·  \(ms) ms")
            } else { lines.append("\(name)  ·  \(Problem(row["code"] as? String ?? "bad_point").label)") }
        }
        if marks.isEmpty {
            record(current, .missing)
            reset(); finish(current.id, "unavailable"); notice(lines.joined(separator: "\n")); return
        }
        record(current, .located)
        avoidMarks(marks, frame)
        guard plan.execute else { preview(current, marks, frame, lines.joined(separator: "\n")); return }
        guard marks.count == plan.action.arity, Spot.boolean(packet["executable"]) == true else {
            fail(current, "bad_point"); return
        }
        operation = Task { [weak self] in
            guard let self else { return }
            do { try await self.prepare(current, plan, marks, frame) }
            catch {
                guard self.job === current, !Task.isCancelled else { return }
                let code = problemCode(error)
                if plan.step == nil && ["control", "ax", "ownWindow", "blocked"].contains(code) {
                    self.preview(current, marks, frame, Problem(code).label)
                } else { self.fail(current, code, status: "stale") }
            }
        }
    }
    private func avoidMarks(_ marks: [Guides.Mark], _ frame: Still) {
        let points = marks.map { $0.spot.quartz(frame.viewport) }
        if let area = try? ClickGuard.bounds(points) {
            avoid(frame.display.cocoaRect(area).insetBy(dx: -70, dy: -48))
        }
    }
    private func preview(_ current: Job, _ marks: [Guides.Mark], _ frame: Still, _ detail: String) {
        let compare = current.plan?.comparison == true
        record(current, .preview)
        reset(); previewID = current.id; previewCall = current.callID; previewResponse = current.responseID
        avoidMarks(marks, frame)
        guides.show(marks, on: frame.display, viewport: frame.viewport)
        show(compare ? "同图对比 · 只预览" : "只预览 · 未操作", detail, nil)
        schedule(compare ? 10 : 6) { [weak self] in self?.reset(); self?.dismiss() }
        finish(current.id, "preview_only")
    }

    // MARK: Local review and guarded dispatch
    private func controls(_ plan: PointerPlan, on source: ScreenSource, surface: Surface,
                          points: [CGPoint]) throws -> [ClickGuard.Control] {
        if let page = source.page {
            guard plan.step != nil, page.surface == surface else { throw Problem("pageChanged") }
            try page.validateTargets(points)
            return []
        }
        if plan.step != nil {
            guard let binding, binding.surface == surface else { throw Problem("focus") }
            try binding.validate()
        }
        if !scope.entries.isEmpty {
            guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier == surface.pid,
                  scope.entries.contains(where: { $0.matches(app) }) else { throw Problem("appScope") }
        }
        if plan.action.isField {
            guard let binding, plan.input != nil, plan.step != nil, points.count == 1,
                  let point = points.first else { throw Problem("field") }
            return [try FieldEntry.inspect(point, binding: binding, search: plan.action == .search)]
        }
        let controls = try points.map { try ClickGuard.control(at: $0, pid: surface.pid, action: plan.action) }
        if let binding {
            for control in controls {
                guard let window = Access.element(control.element, "AXWindow"), CFEqual(window, binding.focus.window)
                else { throw Problem("focus") }
            }
        }
        return controls
    }
    private func prepare(_ current: Job, _ plan: PointerPlan, _ marks: [Guides.Mark], _ original: Still) async throws {
        try check(current)
        guard let desk = current.desktop, let source = current.source,
              now() - original.taken < ClickGuard.maxPredictionAge else { throw Problem("stale") }
        let spots = marks.map { $0.spot }, points = spots.map { $0.quartz(original.viewport) }
        _ = try plan.action.path(points)
        let area = try ClickGuard.bounds(points)
        let surface = try desk.uncovered(area)
        try ClickGuard.checkWindow(surface, display: original.display, area: area)
        var frame = original
        if now() - original.taken >= ClickGuard.maxAge - ClickGuard.maxReview {
            // Slow prediction: never just extend the deadline of an old image.
            let fresh = try await source.capture(detail: true)
            try check(current)
            guard fresh.taken - original.taken <= ClickGuard.maxPredictionAge,
                  spots.allSatisfy({ original.agrees(with: fresh, at: $0) }) else { throw Problem("stale") }
            frame = fresh; current.frame = fresh
        }
        if let run = pageRun, !run.consistent(frame, spots: spots, action: plan.action) { throw Problem("step") }
        try ClickGuard.checkWindow(surface, display: frame.display, area: area)
        let actual = try controls(plan, on: source, surface: surface, points: points)
        let until = min(frame.taken + ClickGuard.maxAge, now() + ClickGuard.maxReview, pageRun?.deadline ?? .infinity)
        guard until - now() > 1.5 else { throw Problem("stale") }
        let review = Review(spots: spots, points: points, area: area, surface: surface, controls: actual, deadline: until)
        current.reviewing = true
        let detail: String
        let title: String
        if let step = plan.step, source.page != nil {
            if step.index > 1 {
                guard pageRun?.index == step.index else { throw Problem("step") }
                confirm(current, review); return
            }
            guard pageRun == nil else { throw Problem("step") }
            title = "确认本次任务"
            detail = "任务：\(step.goal)\n首步：\(plan.action.title) · \(plan.description)\n仅限框内 · 共至多 8 步 / 90 秒"
        } else {
            if plan.action == .click, plan.call != nil, let control = actual.first,
               scope.allows(control, pid: surface.pid, target: plan.target) {
                confirm(current, review); return
            }
            title = "确认\(plan.action.title)"
            let labels = actual.map { "控件：" + $0.label }.joined(separator: "\n")
            let context = plan.step.map { "任务：\($0.goal) · 第 \($0.index) 步\n应用：\(binding?.focus.app.localizedName ?? "未知")\n" } ?? ""
            if let input = plan.input {
                guard let control = actual.first, plan.action.isField else { throw Problem("field") }
                current.field = control
                detail = context + labels + "\n将写入空框：『" + input + "』\n不按回车；应用可能即时联网。"
            } else {
                detail = context + labels + "\n" + plan.description
            }
        }
        guard Bar.reviewTextHeight(detail) + 110 <= frame.display.visible.height else { throw Problem("bad_target") }
        guides.show(marks, on: frame.display, viewport: frame.viewport)
        record(current, .review)
        show(source.page == nil ? "核对落点和控件" : "核对任务和首次落点", detail,
             Approval(title: title) { [weak self, weak current] in
                 if let current { self?.confirm(current, review) }
             })
        timeout(current, after: until - now(), code: "reviewExpired")
    }
    private func confirm(_ current: Job, _ review: Review) {
        guard job === current, current.reviewing, let plan = current.plan, plan.execute,
              let reference = current.frame, let source = current.source else { return }
        current.reviewing = false
        guard now() < review.deadline else { fail(current, "reviewExpired", status: "timeout"); return }
        if let step = plan.step, step.index == 1 {
            // Only the native review callback above can reach this first step.
            guard pageRun == nil, source.page != nil, let call = plan.call else { fail(current, "step"); return }
            pageRun = PageRun(goal: step.goal, call: call, response: plan.response, time: now())
        }
        guard (plan.step == nil && source.page == nil && pageRun == nil) ||
              (plan.step != nil && (source.page != nil || binding != nil) && pageRun?.index == plan.step?.index) else {
            fail(current, "step"); return
        }
        record(current, .checking)
        guides.clear(); source.stream.reserve()
        let step = plan.step.map { "第 \($0.index)/\(PageRun.limit) 步 · " } ?? "本机复核 · "
        show(step + plan.action.title, plan.description, nil)
        timeout(current, after: min(4, review.deadline - now()))
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                // Let the review panel settle and give cancel/voice events a turn.
                try await Task.sleep(nanoseconds: 120_000_000)
                try self.check(current)
                try ClickGuard.checkWindow(review.surface, display: reference.display, area: review.area)
                let before = try await source.capture(detail: true)
                try self.check(current)
                guard review.spots.allSatisfy({ reference.agrees(with: before, at: $0) }),
                      self.pageRun?.consistent(before, spots: review.spots, action: plan.action) != false
                else { throw Problem("stale") }
                await Task.yield()
                try self.check(current)
                let until = min(review.deadline, before.taken + 1.2, self.pageRun?.deadline ?? .infinity)
                if plan.action.isField {
                    guard let input = plan.input, let binding = self.binding, let field = current.field,
                          let point = review.points.first, source.page == nil else { throw Problem("field") }
                    try FieldEntry.write(input, at: point, binding: binding, search: plan.action == .search,
                                         expected: field, deadline: until) { current.posted = true }
                    self.record(current, .writing)
                    try await self.observe(current, before: before, spots: review.spots)
                    return
                }
                try await self.pointer.perform(plan.action, points: review.points, deadline: until,
                    didPost: {
                        if !current.posted { current.posted = true; self.record(current, .posted) }
                    }) { dragging in
                    try self.check(current)
                    if dragging { try source.page?.validate(checkEdges: false) }
                    else {
                        let actual = try self.controls(plan, on: source, surface: review.surface, points: review.points)
                        guard actual == review.controls else { throw Problem("stale") }
                    }
                    try ClickGuard.checkWindow(review.surface, display: before.display, area: review.area)
                }
                try self.check(current)
                try await self.observe(current, before: before, spots: review.spots)
            } catch { if !Task.isCancelled { self.fail(current, problemCode(error), status: "stale") } }
        }
    }

    // MARK: Post-action feedback. A posted event is not proof of success.
    private func observe(_ current: Job, before: Still?, spots: [Spot]) async throws {
        guard current.posted, let source = current.source else { throw Problem("feedback") }
        timeout(current, after: 4)
        record(current, .observing)
        show("已发出 · 正在复核", current.plan?.description ?? "检查最新画面", nil)
        let wait = max(0.36, source.stream.next - now())
        try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        try check(current)
        try binding?.validate()
        var after = try await source.capture(detail: before != nil || current.nativeStep != nil)
        var observation = before?.observation(after: after, spots: spots) ?? "unknown"
        if current.step != nil {
            // Poll for a stable result, never repeat the action. Each candidate
            // must still belong to the approved AX window and capture scope.
            let limit = now() + 1.65
            for attempt in 0..<6 {
                try check(current); try binding?.validate()
                let samples = binding?.stableSamples(in: after.viewport) ?? []
                let address = try current.navigation?.changedAddress()
                try await Task.sleep(nanoseconds: 180_000_000)
                try check(current)
                let settled = try await source.capture(detail: true)
                try check(current); try binding?.validate()
                observation = "unknown"
                let stable = spots.allSatisfy { after.agrees(with: settled, at: $0) }
                let windowStable = !samples.isEmpty && samples.allSatisfy { after.agrees(with: settled, at: $0) }
                if let command = current.navigation {
                    if let address, windowStable, try command.changedAddress() == address { observation = "navigated" }
                } else if current.nativeStep != nil {
                    guard binding != nil else { throw Problem("focus") }
                    if windowStable { observation = "focused" }
                } else if let plan = current.plan, let input = plan.input {
                    guard let binding, let field = current.field, let spot = spots.first else { throw Problem("field") }
                    let point = spot.quartz(settled.viewport)
                    try ClickGuard.checkWindow(binding.surface, display: settled.display, area: ClickGuard.bounds([point]))
                    if stable, (try? FieldEntry.inspect(point, binding: binding, search: plan.action == .search,
                                                       expected: field, value: input)) != nil { observation = "entered" }
                } else if stable, let before {
                    if let binding {
                        let points = spots.map { $0.quartz(settled.viewport) }
                        try ClickGuard.checkWindow(binding.surface, display: settled.display, area: ClickGuard.bounds(points))
                    }
                    observation = before.observation(after: settled, spots: spots)
                    if observation == "unchanged", windowStable,
                       before.observation(after: settled, spots: samples) == "changed" { observation = "window_changed" }
                }
                after = settled
                if !["unknown", "unchanged"].contains(observation) || now() >= limit { break }
                if attempt == 0 { record(current, .settling) }
            }
        }
        var report: Packet = ["type": "finish", "id": current.id, "status": "posted", "observation": observation]
        if current.callID != nil {
            report["frame"] = try await after.jpeg(detail: false)
            try check(current); try source.validate()
            try binding?.validate()
            guard now() - after.taken < 2 else { throw Problem("feedback") }
            source.stream.release(feedbackAt: now())
        }
        try check(current)
        record(current, .observation(observation))
        let summary: String
        switch observation {
        case "focused": summary = "已核对前台窗口 · 请查看新画面"
        case "entered": summary = "已核对输入 · 未按回车，请核对结果"
        case "navigated": summary = "浏览器文档已变化 · 请核对页面"
        case "window_changed": summary = "已发出操作 · 窗口其他区域有变化"
        case "changed": summary = "已发出操作 · 落点附近有变化"
        case "unchanged": summary = "已发出操作 · 落点附近无明显变化"
        default: summary = current.plan == nil ? "已请求应用操作，请核对结果" : "已发出操作 · 结果待核对"
        }
        if let step = current.step {
            guard var run = pageRun, run.index == step.index else { throw Problem("step") }
            if budget.available, let key = run.advance(observation: observation, frame: after, spots: spots, time: now()) {
                report["nextKey"] = key; pageRun = run
            }
            current.frame = nil; current.awaitingFeedback = true; current.summary = summary
            if !budget.available { current.summary += " · 本次额度已用完"; record(current, .limit) }
            else if step.index == PageRun.limit { current.summary += " · 已达 8 步"; record(current, .limit) }
            timeout(current, after: 4)
            send(report)
        } else {
            reset(); send(report); notice(summary)
        }
    }
    func pageReady(_ id: String) {
        guard let current = job, current.id == id, current.awaitingFeedback else { return }
        guard let run = pageRun, run.previous != nil, now() < run.deadline,
              run.index == current.step?.index else { cancelTask(Problem("step").label, .stopped); return }
        record(current, .waiting)
        retireJob()
        show("已发出 \(run.index) 步 · 核对中", run.goal, nil)
        schedule(min(18, run.deadline - now())) { [weak self] in
            guard let self, self.pageRun != nil, self.job == nil else { return }
            self.cancelTask("等待新决策超时，已停止任务", .timeout)
        }
    }
    func pageEnd(completed: Bool) {
        guard pageRun != nil || job?.plan?.step != nil else { return }
        let text = job?.summary ?? ""
        recordStop(completed ? .ended : .stopped)
        reset()
        if !text.isEmpty { notice(text) }
        else if completed { notice("本次任务已结束，请核对结果") }
        else { dismiss() }
    }

    /// This path needs no key or permissions; it samples the pointer only while
    /// the user is calibrating. Never moves it and never sends a probe.
    func calibrate() throws {
        reset()
        let screen = try DisplayMap.primary()
        let checks = [(150, 180), (500, 500), (850, 820)].compactMap { Spot($0.0, $0.1) }
        previewID = "calibration"
        operation = Task { [weak self] in
            guard let self else { return }
            var worst: CGFloat = 0
            for (index, spot) in checks.enumerated() {
                guard !Task.isCancelled, self.previewID == "calibration" else { return }
                self.guides.show([Guides.Mark(spot: spot, label: "\(index + 1) / 3 · \(spot.x), \(spot.y)")], on: screen)
                self.show("离线自检  \(index + 1) / 3", "把指针移到圆心，停留片刻。无需点击。", nil)
                let end = now() + 15
                var hits = 0
                while hits < 3 {
                    do { try await Task.sleep(nanoseconds: 80_000_000) } catch { return }
                    guard !Task.isCancelled, self.previewID == "calibration" else { return }
                    guard now() < end, let quartz = CGEvent(source: nil)?.location else {
                        self.reset(); self.notice("自检未完成，可重新尝试"); return
                    }
                    let cocoa = NSEvent.mouseLocation
                    let dest = spot.cocoa(screen.cocoa)
                    let q = spot.quartz(screen.quartz)
                    if hypot(cocoa.x - dest.x, cocoa.y - dest.y) <= 6 {
                        hits += 1
                        if hits == 3 { worst = max(worst, hypot(quartz.x - q.x, quartz.y - q.y)) }
                    } else { hits = 0 }
                }
            }
            self.reset()
            let summary = String(format: "最大指针偏差 %.1f pt", Double(worst))
            self.notice((worst <= 8 ? "三点对齐 · " : "请检查缩放 · ") + summary)
        }
    }
}
