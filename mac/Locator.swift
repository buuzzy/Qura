import AppKit
import ApplicationServices
import ScreenCaptureKit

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

/// Host-only lineage. Never accept a model's continuation key in place of the last local job ID.
struct ResourceChain {
    private(set) var last: String?
    private var calls: [(String, String?)] = []
    private var deadline: TimeInterval = 0
    private var waitUntil: TimeInterval = 0
    var active: Bool { last != nil }
    mutating func begin(id: String, previous: String?, call: String, response: String?, at time: TimeInterval) throws {
        guard previous == last, !id.isEmpty, id != last, calls.count < 8,
              !calls.contains(where: { $0.0 == call }), !active || time < waitUntil else { throw Problem("stale") }
        if !active { deadline = time + 180 }
        last = id; calls.append((call, response)); waitUntil = 0
    }
    mutating func wait(at time: TimeInterval) -> TimeInterval {
        waitUntil = min(deadline, time + 35)
        return max(0, waitUntil - time)
    }
    func revoked(by list: Revocations) -> Bool {
        calls.contains { list.contains(call: $0.0, response: $0.1) }
    }
}

/// Jobs already serialize through their receipts. Account for calls without
/// making a verified follow-up wait for an unrelated wall-clock tick.
struct ActionBudget {
    static let limit = 20
    private var accepted: Set<String> = []
    var available: Bool { accepted.count < Self.limit }
    mutating func claim(_ call: String) throws {
        guard available else { throw Problem("budget") }
        guard accepted.insert(call).inserted else { throw Problem("bad_tool") }
    }
}

/// Validate intent on the host, independently of the tool declaration. nil
/// livePage means a local, one-shot probe, false = desktop, true = cropped page.
struct PointerPlan {
    let target: String
    let input: String?
    let controlRef: String?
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
    @MainActor var guideDescription: String {
        let start = Guides.targetLabel(target)
        return destination.isEmpty ? start : "起点：\(start)\n终点：\(Guides.targetLabel(destination))"
    }

    static func validID(_ value: String?) -> Bool {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.unicodeScalars.count <= 256 else { return false }
        return value.rangeOfCharacter(from: .controlCharacters) == nil
    }
    @MainActor init(_ packet: Packet, prefs: Preferences, probe: Probe?, livePage: Bool?, visual: VisualConnection? = nil, chat: Bool = false) throws {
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
        var expected = Array(repeating: visual?.model ?? prefs.primaryModel, count: action.arity)
        if let livePage {
            guard origin == (chat ? "chat" : "voice"), probe == nil, Self.validID(call),
                  (!chat && prefs.liveProtocol.requiresResponseID) ? Self.validID(response) : response == nil else { throw Problem("bad_tool") }
            if (livePage || packet["step"] != nil) && action != .point {
                guard prefs.allowClick, let body = packet["step"] as? Packet, let step = PageStep(body),
                      (!livePage || step.index <= PageRun.pageLimit), ClickGuard.eligible(step.goal) else { throw Problem("step") }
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
        if let value = packet["control"] {
            guard livePage == false, let step = self.step, step.index > 1,
                  action.isField || action == .click || action == .hover,
                  let ref = value as? String else { throw Problem("step") }
            _ = try NativeTarget.slot(ref, key: step.key, count: NativeTarget.capacity)
            controlRef = ref
        } else { controlRef = nil }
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
        var predictionViewport: CGRect?
        var nativeHit: NativeTarget.Hit?
        var priorIndex: NativeTarget.Index?
        var directAX = false
        var filter: SCContentFilter?
        var desktop: Desktop?
        var front: pid_t?
        var waiting = false
        var reviewing = false
        var posted = false
        var commandStarted = false
        var resuming = false
        var refreshing = false
        var currentWindow: DesktopFocus?
        var inspecting: Bool { resuming || currentWindow != nil }
        var nativeStep: PageStep?
        var choice: WindowChoice?
        var navigation: WindowCommand?
        var menu: MenuCommand?
        var keys: KeyCommand?
        var field: ClickGuard.Control?
        var step: PageStep? { plan?.step ?? nativeStep }
        var activating = false
        var awaitingFeedback = false
        var summary = ""
        let localID = UUID()
        let startedAt = now()
        var reviews = 0
        var observationStarted: TimeInterval?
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
    private let resources = ResourceWorkspace()
    private var resourceChain = ResourceChain()
    private var resourceNote: String?
    func endResources(_ id: String) {
        guard resourceChain.last == id, job == nil else { return }
        let note = resourceNote
        reset(); dismiss()
        if let note { notice(note) }
    }
    func hideArtwork() { resources.hide() }
    var showingArtwork: Bool { resources.visible }
    private let pointer = PointerDriver()
    private var job: Job?
    private var pageRun: PageRun?
    private var binding: DesktopFocus?
    private var needsGeometryRefresh = false
    private var controlsForNextStep: (key: String, index: NativeTarget.Index)?
    var switchingSpace: Bool { job?.activating == true }
    private var operation: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var focusWatch: Task<Void, Never>?
    private var mouseWatch: Any?
    private var watchID: UUID?
    private var waitStarted: TimeInterval?

    var watchingDesktop: Bool { watchID != nil }
    // The live uploader must not replace a background task's observation with
    // an unrelated foreground display between decisions.
    var backgroundSurface: Surface? {
        guard let binding, binding.background else { return nil }
        return binding.surface
    }
    var dispatchUnverified: Bool {
        guard let job, !job.awaitingFeedback else { return false }
        return job.posted || job.activating || job.commandStarted
    }
    // Only during a desktop operation. Keep input monitoring through deliberate
    // app switches, but do not check the old window during activation. Never
    // collect key values, field contents or mouse coordinates here.
    private func stopWatching() {
        watchID = nil; waitStarted = nil
        focusWatch?.cancel(); focusWatch = nil
        if let mouseWatch { NSEvent.removeMonitor(mouseWatch); self.mouseWatch = nil }
    }
    private func watchForIntervention() {
        guard watchID == nil, pauseKey == nil else { return }
        let id = UUID()
        watchID = id; waitStarted = now()
        mouseWatch = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]) { [weak self] event in
            // AppKit delivers event monitors on the main thread. Do not ignore
            // a user's click just because it was close to our last dispatch.
            MainActor.assumeIsolated {
                guard let self, self.watchID == id, !PointerOrigin.isOwn(event.cgEvent) else { return }
                self.cancelTask("检测到你的鼠标操作，已停止后续步骤。", .stopped)
            }
        }
        guard mouseWatch != nil else {
            cancelTask("无法检测手动操作，已停止任务。", .stopped)
            return
        }
        focusWatch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 180_000_000) } catch { return }
                guard let self, self.watchID == id, self.checkWaitingWindow() else { return }
            }
        }
    }
    private func checkUserInput() throws {
        guard let start = waitStarted else { return }
        let elapsed = now() - start
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        if idle.isFinite && idle >= 0 && idle < elapsed {
            cancelTask("检测到键盘操作，已停止后续步骤。", .stopped)
            throw CancellationError()
        }
    }
    /// A new window of the bound app (new document, dialog, sheet) replaces the
    /// surface; it may need a few frames to appear in both AX and CGWindowList.
    private func adoptFreshSurface(_ binding: DesktopFocus) -> DesktopFocus? {
        guard !binding.background else { return nil }
        for attempt in 0..<8 {
            if let map = try? DisplayMap.primary(),
               let fresh = try? DesktopFocus(entry: binding.entry, display: map),
               (try? fresh.validate()) != nil { return fresh }
            if attempt < 7 { Thread.sleep(forTimeInterval: 0.09) }
        }
        return nil
    }
    @discardableResult private func checkWaitingWindow() -> Bool {
        guard watchingDesktop else { return true }
        do { try checkUserInput() } catch { return false }
        do {
            guard job?.activating != true, let binding else { return true }
            var latest: Surface?
            do { latest = try binding.latestSurface() }
            catch { latest = nil }
            if latest == nil || latest != binding.surface {
                // A menu item or shortcut can open a new document, dialog or
                // sheet of the same app: follow that new frontmost window
                // instead of treating the switch as the user taking over.
                if let fresh = adoptFreshSurface(binding) {
                    self.binding = fresh
                    controlsForNextStep = nil
                    needsGeometryRefresh = true
                    return true
                }
                guard let latest, job == nil || job?.awaitingFeedback == true,
                      scope.allowsTask(binding.entry), pageRun?.previous != nil else { throw Problem("focus") }
                self.binding = try binding.updatingGeometry(to: latest)
                controlsForNextStep = nil
                needsGeometryRefresh = true
            }
        } catch {
            cancelTask("原窗口已变化，已停止后续步骤，可重新下达指令。", .stopped)
            return false
        }
        return true
    }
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
        if stage == .review { current.reviews += 1 }
        if stage == .observing { current.observationStarted = now() }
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
                                      action: resourceChain.active ? "作品任务" : (pageRun == nil ? "定位" : "连续任务"), stage: stage)) }
    }
    var send: (Packet) -> Void = { _ in }
    var show: (String, String, Approval?) -> Void = { _, _, _ in }
    var dismiss: () -> Void = {}
    var notice: (String) -> Void = { _ in }
    var stopSharing: (String) -> Void = { _ in }
    var cancelTask: (String, ActivityEvent.Stage) -> Void = { _, _ in }
    private var activeOperation: Bool { manual != nil || job != nil || previewID != nil || pageRun != nil }
    var busy: Bool { activeOperation || resourceChain.active }
    var showingGuide: Bool {
        previewID != nil && previewCall != nil && job == nil && manual == nil && pageRun == nil
    }
    func dismissGuide() {
        // The preview receipt was sent when the mark appeared. Do not send a
        // second result or cancel a new turn while clearing the old drawing.
        guard showingGuide else { return }
        retireJob(); dismiss()
    }
    var alreadyPosted: Bool { dispatchUnverified || job?.posted == true || pageRun?.previous != nil }

    func resetSession() {
        reset(); resources.reset(); scope = AppScope(); budget = ActionBudget(); revoked = Revocations()
    }
    func revoke(_ calls: [String] = [], response: String? = nil) {
        revoked.record(calls: calls, response: response)
        if resourceChain.revoked(by: revoked) || revoked.contains(call: job?.callID ?? previewCall, response: job?.responseID ?? previewResponse) ||
            pageRun?.calls.contains(where: { revoked.contains(call: $0.0, response: $0.1) }) == true {
            recordStop(.revoked); reset(); dismiss()
        }
    }
    private func retireJob(keepingWatch: Bool = false) {
        if !keepingWatch { stopWatching() }
        operation?.cancel(); operation = nil
        resources.cancelPending()
        timer?.cancel(); timer = nil
        pointer.release()
        job?.source?.stream.release()
        if Trace.enabled, let current = job, let step = current.step {
            let end = now()
            var metrics: Packet = ["id": current.id, "step": step.index, "reviews": current.reviews,
                                   "posted": current.posted, "refreshAttempt": current.refreshing,
                                   "hostMs": Int((end - current.startedAt) * 1000)]
            if let start = current.observationStarted { metrics["feedbackMs"] = Int((end - start) * 1000) }
            Trace.log("step.timing", metrics)
        }
        job = nil; manual = nil; previewID = nil; previewCall = nil; previewResponse = nil
        guides.clear(); avoid(nil)
    }
    private var pauseKey: String?
    private var pauseDeadline: TimeInterval?
    func reset() {
        retireJob(); pageRun = nil; binding = nil; controlsForNextStep = nil; needsGeometryRefresh = false
        resourceChain = ResourceChain(); resourceNote = nil
        pauseKey = nil; pauseDeadline = nil; scope.endTask()
    }

    var resumeCheckpoint: String? {
        guard let until = pauseDeadline, now() < until else { return nil }
        return pauseKey
    }
    private var recoverable: Bool {
        guard let run = pageRun, binding != nil, run.previous != nil,
              run.index < run.limit, now() < run.deadline else { return false }
        return job == nil || (job?.plan?.step != nil && job?.posted == false && job?.awaitingFeedback == false)
    }
    var canPause: Bool { pauseKey == nil && recoverable }
    func interrupt() -> Packet? {
        guard recoverable, var run = pageRun, let key = run.pause(at: now()) else {
            if let current = job, current.posted || current.activating { record(current, .partial) }
            recordStop(.interrupted); reset(); dismiss(); return nil
        }
        retireJob(); pageRun = run; pauseKey = key; controlsForNextStep = nil
        // Speech during a task freezes it quietly. The next instruction from the
        // model starts a fresh task; "继续" can still resume this checkpoint
        // within its window. No blocking banner and no timeout cancellation.
        let until = pauseDeadline ?? min(now() + 30, run.deadline)
        pauseDeadline = until
        return ["index": run.index, "key": key, "first": run.calls.first?.0 ?? ""]
    }
    func interruptedByCore(paused: Bool) {
        if paused && pauseKey != nil { return }
        recordStop(.interrupted); reset(); dismiss()
    }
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
        try checkUserInput()
        if let run = pageRun, now() >= run.deadline { throw Problem("timeout") }
    }
    private func finish(_ id: String, _ status: String, recorded: Bool = false) {
        if !recorded && status == "rejected" {
            activity(ActivityEvent(localID: UUID(), step: nil, action: "操作请求", stage: .rejected))
        }
        send(["type": "finish", "id": id, "status": status])
    }
    // Recover a consumed step only before dispatch. The next action is chosen
    // by the planner from a new snapshot, never replayed by the host.
    private func refreshTarget(_ current: Job, code: String) -> Bool {
        guard job === current, !current.refreshing, !current.awaitingFeedback,
              !current.posted, !current.commandStarted, !current.activating,
              ["stale", "not_found", "ambiguousControl", "fieldBusy"].contains(code),
              let plan = current.plan, plan.execute, let step = plan.step,
              let run = pageRun, run.canRefresh, run.index == step.index, now() < run.deadline,
              let source = current.source, source.page == nil, let binding,
              scope.allowsTask(binding.entry), budget.available, watchingDesktop, pauseKey == nil else { return false }
        current.refreshing = true; current.waiting = false; current.reviewing = false
        current.nativeHit = nil; current.field = nil; controlsForNextStep = nil
        guides.clear(); source.stream.reserve()
        Trace.log("operation.refresh", ["id": current.id, "code": code])
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                try self.check(current); try binding.validate(); try source.validate()
                try await self.observe(current, before: nil, spots: [])
            } catch { if !Task.isCancelled { self.fail(current, problemCode(error), status: "stale") } }
        }
        return true
    }
    private func fail(_ current: Job, _ code: String, status: String = "unavailable") {
        guard job === current else { return }
        if status != "rejected", status != "timeout", refreshTarget(current, code: code) { return }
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
        Trace.log("operation.failed", ["id": current.id, "code": code, "posted": current.posted])
        if current.nativeStep != nil && current.posted { notice(Problem(["startupPanel", "windowChoice"].contains(code) ? code : "focus").label) }
        else { notice(current.posted ? Problem("partial").label : Problem(code).label) }
    }
    func hint(_ code: String) {
        if ["bad_tool", "bad_target", "sensitive", "step", "rate", "budget"].contains(code) {
            activity(ActivityEvent(localID: UUID(), step: nil, action: "操作请求", stage: .rejected))
        }
        if manual != nil { reset() }
        if !busy { notice(Problem(code).label) }
    }

    // Grant only from a live button bound to this job, never on discovery.
    /// Follow the bound app's new frontmost window (dialog, sheet or new
    /// document) within the task; other apps or missing focus still fail.
    private func syncBinding(_ map: DisplayMap) throws {
        guard let binding else { return }
        do { try binding.validate() }
        catch {
            guard !binding.background, let front = NSWorkspace.shared.frontmostApplication,
                  binding.entry.matches(front) else { throw error }
            // New windows of the bound app take a few frames to appear in both
            // AX and CGWindowList; wait briefly before giving up on the step.
            for attempt in 0..<8 {
                if let fresh = try? DesktopFocus(entry: binding.entry, display: map),
                   (try? fresh.validate()) != nil {
                    self.binding = fresh
                    controlsForNextStep = nil
                    return
                }
                if attempt < 7 { Thread.sleep(forTimeInterval: 0.09) }
            }
            throw error
        }
    }
    private func reviewApp(_ current: Job, entry: AppScope.Entry, text: String, until: TimeInterval,
                           execute: @escaping @MainActor () -> Void) throws {
        let fresh = !scope.entries.contains { $0.url == entry.url && $0.id == entry.id }
        let detail = text + "\n" + entry.url.path + (fresh ? "\n记住应用仅在本次会话有效。" : "")
        guard let display = current.source?.map, Bar.reviewTextHeight(detail) + 110 <= display.visible.height else { throw Problem("bad_target") }
        let accept: (Bool) -> Void = { [weak self, weak current] remember in
            guard let self, let current, self.job === current, current.reviewing else { return }
            guard now() < until else { self.fail(current, "reviewExpired", status: "timeout"); return }
            guard AppScope.Entry(entry.url)?.id == entry.id else { self.fail(current, "appScope"); return }
            if current.nativeStep != nil {
                do {
                    try ClickGuard.checkAccess()
                    try current.currentWindow?.validate()
                } catch { self.fail(current, problemCode(error), status: "rejected"); return }
            }
            self.scope.grant(entry, remember: remember)
            if current.nativeStep != nil { self.scope.approveTask(entry) }
            execute()
        }
        record(current, .review)
        let button = current.nativeStep != nil ? "允许本任务" : (fresh ? "仅允许这次" : "确认操作")
        let approval = Approval(title: button, remember: fresh ? { accept(true) } : nil, perform: { accept(false) })
        show(current.step == nil ? "核对应用操作" : "核对桌面任务", detail, approval)
        timeout(current, after: until - now(), code: "reviewExpired")
    }

    // Resource proposals participate in the same identity, revocation and cancellation boundary as UI jobs.
    func resource(_ packet: Packet, sharing: ScreenSource, requiresResponse: Bool) {
        guard let id = packet["id"] as? String else { return }
        let response = packet["responseID"] as? String
        dismissGuide()
        guard !activeOperation, sharing.page == nil, let call = packet["callID"] as? String, PointerPlan.validID(call),
              (requiresResponse ? PointerPlan.validID(response) : response == nil),
              !revoked.contains(call: call, response: response), let action = packet["action"] as? String,
              let title = ResourceWorkspace.titles[action], let supplied = packet["data"] as? Packet
        else {
            if resourceChain.active && !activeOperation {
                cancelTask("无法核对作品任务，已停止后续步骤。", .stopped)
            } else { finish(id, "rejected") }
            return
        }
        do {
            guard packet["previousJob"] == nil || packet["previousJob"] is String else { throw Problem("stale") }
            try resourceChain.begin(id: id, previous: packet["previousJob"] as? String, call: call, response: response, at: now())
            timer?.cancel(); timer = nil
            try checkUserInput()
        } catch {
            if resourceChain.active { cancelTask("作品任务已失效，已停止后续步骤。", .stopped) }
            else { finish(id, "rejected") }
            return
        }
        // Only the metadata query may bind to the host's latest revision.
        let data: Packet = action == "asset_status" && supplied.isEmpty ? ["version": resources.version] : supplied
        guard Spot.integer(data["version"]) == resources.version else {
            reset(); dismiss()
            send(["type": "finish", "id": id, "status": "stale", "version": resources.version]); return
        }
        let current = Job(id, call: call, response: response)
        current.source = sharing; current.activityTitle = title; current.reviewing = true; job = current
        do {
            try sharing.validate()
            let detail = try resources.review(action, data)
            watchForIntervention()
            guard job === current else { return }
            try budget.claim(call)
            let deadline = now() + 25
            let run: () -> Void = { [weak self, weak current] in
                guard let self, let current, self.job === current, current.reviewing else { return }
                guard now() < deadline else { self.fail(current, "reviewExpired", status: "timeout"); return }
                current.reviewing = false
                self.record(current, .preparing); self.show(title, "本机处理中，可随时取消", nil)
                self.timeout(current, after: 180)
                self.operation = Task { [weak self] in
                    guard let self else { return }
                    do {
                        await Task.yield()
                        try self.check(current)
                        let (evidence, stage, note) = try await self.resources.perform(action, data, map: sharing.map, check: {
                            try self.check(current); try sharing.validate()
                        }, choosing: { opening in
                            try self.check(current)
                            // The system file panel is deliberately operated by the user.
                            if opening { self.stopWatching() }
                            else { self.watchForIntervention(); try self.check(current) }
                        }, dispatch: { current.posted = true })
                        try self.check(current)
                        self.record(current, stage)
                        var result = evidence; result["id"] = id; result["status"] = "posted"; result["type"] = "finish"
                        // Keep the intervention monitor and cancel button alive while the model decides.
                        // The system share picker takes over immediately and cannot continue a chain.
                        if action == "share_options" {
                            self.reset(); self.send(result); self.notice(note)
                            return
                        }
                        self.retireJob(keepingWatch: true)
                        self.resourceNote = note
                        self.show("等待下一步 · 可取消", note, nil)
                        let remaining = self.resourceChain.wait(at: now())
                        self.schedule(remaining > 0 ? remaining : 2) { [weak self] in
                            guard let self, self.resourceChain.last == id, self.job == nil else { return }
                            self.cancelTask("等待下一步超时，已停止后续操作。", .timeout)
                        }
                        self.send(result)
                    } catch {
                        guard self.job === current, !Task.isCancelled else { return }
                        self.fail(current, problemCode(error), status: problemCode(error) == "cancelled" ? "cancelled" : "unavailable")
                    }
                }
            }
            // Only metadata reads and reversible, in-memory drafts need no additional prompt.
            // An overlay, file, media selection, OS change or share sheet always gets its own review.
            if ResourceWorkspace.automatic.contains(action) {
                run(); return
            }
            record(current, .review)
            show(title, detail, Approval(title: "允许本次操作", cancel: { [weak self, weak current] in
                guard let self, let current, self.job === current, current.reviewing else { return }
                self.cancelTask("已取消后续操作", .cancelled)
            }, perform: run))
            timeout(current, after: deadline - now(), code: "reviewExpired")
        } catch { fail(current, problemCode(error), status: "rejected") }
    }

    // MARK: Application and focused-window commands (no grounding request)
    func native(_ packet: Packet, prefs: Preferences, sharing: ScreenSource, requiresResponseID: Bool? = nil) {
        guard let id = packet["id"] as? String else { return }
        let response = packet["responseID"] as? String
        guard sharing.page == nil, job == nil, manual == nil,
              let action = packet["action"] as? String, let name = packet["app"] as? String,
              let call = packet["callID"] as? String, PointerPlan.validID(call),
              (requiresResponseID ?? prefs.liveProtocol.requiresResponseID) ? PointerPlan.validID(response) : response == nil,
              !revoked.contains(call: call, response: response) else { finish(id, "rejected"); return }
        if action == "resume" {
            do {
                guard prefs.allowClick, let binding, var run = pageRun, let key = pauseKey,
                      let until = pauseDeadline, now() < until,
                      let body = packet["step"] as? Packet, let step = PageStep(body), key == step.key,
                      (name == "当前" || binding.entry.names.contains(name.lowercased())), packet["window"] == nil,
                      run.consume(step, call: call, response: response, time: now()) else { throw Problem("step") }
                try binding.validate(); try sharing.validate()
                guard budget.available else { throw Problem("budget") }
                pageRun = run; pauseKey = nil; pauseDeadline = nil
                let current = Job(id, call: call, response: response)
                current.source = sharing; current.nativeStep = step; current.resuming = true
                current.activityTitle = "恢复任务 · 核对原窗口"; job = current
                watchForIntervention()
                guard job === current else { return }
                record(current, .checking); sharing.stream.reserve()
                show("重新核对原窗口", step.goal, nil)
                operation = Task { [weak self] in
                    guard let self else { return }
                    do { try self.check(current); try await self.observe(current, before: nil, spots: []) }
                    catch { if !Task.isCancelled { self.fail(current, problemCode(error), status: "stale") } }
                }
            } catch { reset(); finish(id, "rejected"); notice(Problem(problemCode(error)).label) }
            return
        }
        if pauseKey != nil {
            // Only a fresh task start supersedes the frozen checkpoint here;
            // its resume path was handled above.
            let body = packet["step"] as? Packet
            guard body.flatMap(PageStep.init)?.index == 1 else { finish(id, "rejected"); return }
            pageRun = nil; pauseKey = nil; pauseDeadline = nil; controlsForNextStep = nil
        }
        dismissGuide()
        guard checkWaitingWindow() else { return }
        if packet["step"] != nil {
            do {
                let selecting = action == "select_window"
                let background = action == "bind_background"
                let inspecting = action == "bind_current" || background
                let navigating = ["go_back", "go_forward"].contains(action)
                let menuAction = action == "menu"
                let keyAction = action == "press_keys"
                guard prefs.allowClick, inspecting || selecting || navigating || menuAction || keyAction || ["open_app", "switch_app", "restore_window"].contains(action),
                      (packet["window"] != nil) == selecting, packet["control"] == nil,
                      let body = packet["step"] as? Packet, let step = PageStep(body),
                      ClickGuard.eligible(step.goal), ClickGuard.eligible(name),
                      action == "bind_current" ? name == "当前" : (name != "当前" || navigating || menuAction || keyAction)
                else { throw Problem("step") }
                controlsForNextStep = nil
                let entry = try scope.candidate(name)
                if step.index == 1 {
                    guard pageRun == nil, !navigating else { throw Problem("step") }
                    reset()
                    pageRun = PageRun(goal: step.goal, call: call, response: response, time: now(), desktop: true)
                } else {
                    let switching = ["open_app", "switch_app", "restore_window", "bind_current", "select_window"].contains(action)
                    guard var run = pageRun, let binding,
                          switching || menuAction || keyAction || (navigating && binding.entry.id == entry.id) ||
                          (binding.background && action == "switch_app"),
                          run.consume(step, call: call, response: response, time: now()) else { throw Problem("step") }
                    try syncBinding(sharing.map)
                    pageRun = run
                }
                try budget.claim(call)
                let current = Job(id, call: call, response: response)
                current.nativeStep = step; current.source = sharing; current.reviewing = true; job = current
                var title = AppScope.commands[action] ?? "选择窗口"
                var context = ""
                if menuAction {
                    guard let raw = packet["menu"] as? String, let active = self.binding else { throw Problem("step") }
                    let path = raw.split(separator: ">").map { $0.trimmingCharacters(in: .whitespaces) }
                    current.menu = try MenuCommand(path: path, focus: active.focus)
                    title = "菜单操作"
                    context = " · " + raw
                } else if keyAction {
                    guard let raw = packet["keys"] as? String, let combo = KeyCommand.combo(raw), let active = self.binding else { throw Problem("step") }
                    current.keys = KeyCommand(combo: combo, focus: active.focus)
                    title = "按键操作"
                    context = " · " + raw
                } else if background {
                    current.currentWindow = try DesktopFocus(background: entry, display: sharing.map)
                    title = "后台绑定 · 不切换前台"
                } else if inspecting {
                    // Pin the exact focused window before review. Never reactivate or raise it.
                    let front = try FocusedWindow()
                    current.currentWindow = try DesktopFocus(entry: entry, display: sharing.map, current: front)
                    title = "核对当前窗口"
                    context = " · " + ActivityEvent.label(front.app.localizedName ?? entry.id)
                } else if selecting {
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
                let text = "任务：\(step.goal)\n\(title) · \(name)\(context)\n最多 \(PageRun.desktopLimit) 步 / \(PageRun.desktopSeconds) 秒"
                let until = min(now() + 15, pageRun?.deadline ?? .infinity)
                if step.index == 1 || selecting || !scope.allowsTask(entry) {
                    let policy = background
                        ? "本任务内只在后台使用该窗口的原生控件点击和空框输入，不移动鼠标、不切换前台。不按回车，输入可能即时联网。可随时接管。"
                        : "本任务内可在此应用连续导航、点击普通控件、悬停、滚动及填写空框。不按回车，输入可能即时联网。可随时接管。"
                    // A spoken task starts immediately; the app is granted for
                    // this task only and is not remembered across tasks.
                    scope.grant(entry, remember: false)
                    scope.approveTask(entry)
                    Trace.log("task.auto", ["action": action, "app": name, "step": step.index])
                    show(step.index == 1 ? "开始桌面任务" : "开始应用操作", text + "\n" + policy, nil)
                    executeNative(current, command: current.navigation, action: action, name: name, text: text, until: until)
                } else {
                    executeNative(current, command: current.navigation, action: action, name: name, text: text, until: until)
                }
            } catch { reset(); finish(id, "rejected"); notice(Problem(problemCode(error)).label) }
            return
        }
        guard pageRun == nil else { finish(id, "rejected"); return }
        reset()
        guard prefs.allowClick, ClickGuard.eligible(name) else { finish(id, "rejected"); return }
        let current = Job(id, call: call, response: response)
        current.source = sharing; job = current
        do {
            try budget.claim(call)
            let entry = try scope.candidate(name)
            let fresh = !scope.entries.contains { $0.url == entry.url }
            var proposalScope = scope
            proposalScope.grant(entry, remember: false) // detached copy for inspection only
            let command: WindowCommand?
            let text: String
            if let front = FrontAction(rawValue: action) {
                let proposal = try WindowCommand(front, name: name, scope: proposalScope)
                command = proposal; text = "\(proposal.displayName) · \(front.title)"
                current.activityTitle = front.title + " · " + ActivityEvent.label(proposal.displayName)
            } else if let title = AppScope.commands[action] {
                command = nil; text = "\(title)\(name)"
                current.activityTitle = title + ((try? scope.resolve(name)) == nil ? "应用" : ActivityEvent.label(name))
            } else { throw Problem("bad_tool") }
            current.reviewing = true
            let until = now() + ClickGuard.maxReview
            if command?.action.needsApproval(scope) == true {
                let warning = command?.action == .closeTab || command?.action == .closeWindow ? "\n可能丢失未保存的内容。" : ""
                try reviewApp(current, entry: entry, text: text + warning, until: until) { [weak self, weak current] in
                    if let current { self?.executeNative(current, command: command, action: action, name: name, text: text, until: until) }
                }
            } else {
                // Opening or using a discovered app needs no per-task click.
                if fresh { scope.grant(entry, remember: false) }
                executeNative(current, command: command, action: action, name: name, text: text, until: until)
            }
        } catch { fail(current, problemCode(error), status: "rejected") }
    }

    private func executeNative(_ current: Job, command: WindowCommand?, action: String, name: String,
                               text: String, until: TimeInterval) {
        guard job === current, current.reviewing else { return }
        watchForIntervention()
        guard job === current else { return }
        current.reviewing = false; record(current, .preparing); show("应用操作", text, nil)
        guard now() < until else { fail(current, "reviewExpired", status: "timeout"); return }
        timeout(current, after: 8)
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                await Task.yield()
                try self.check(current)
                try self.binding?.validate()
                try current.source?.validate()
                guard now() < until else { throw Problem("stale") }
                guard self.checkWaitingWindow() else { return }
                if action == "bind_current" || action == "bind_background" {
                    guard let pinned = current.currentWindow,
                          self.binding == nil || pinned.background || action == "bind_current",
                          self.scope.entries.contains(where: { $0.matches(pinned.focus.app) }) else { throw Problem("appScope") }
                    try pinned.validate(); try self.check(current)
                    self.binding = pinned
                    self.record(current, .checking); current.source?.stream.reserve()
                    try await self.observe(current, before: nil, spots: [])
                    return
                }
                self.record(current, .native)
                current.activating = ["switch_app", "open_app", "restore_window", "select_window"].contains(action)
                current.source?.stream.reserve()
                if let menu = current.menu {
                    try await menu.perform(deadline: until) { try self.check(current); current.posted = true }
                } else if let keys = current.keys {
                    try await keys.perform(deadline: until) { try self.check(current); current.posted = true }
                } else if let choice = current.choice {
                    try choice.raise(until: until) { try self.check(current); current.posted = true }
                } else if let command {
                    try await command.perform(deadline: until) {
                        try self.check(current)
                        current.posted = true
                    }
                } else {
                    current.commandStarted = true
                    let result = await self.scope.perform(action, app: name, deadline: until)
                    try self.check(current)
                    if result != "posted" {
                        if result == "unavailable",
                           await self.retryFailedNative(current, action: action, code: "appUnavailable") { return }
                        self.record(current, result == "rejected" ? .rejected : (result == "timeout" ? .timeout : .unavailable))
                        self.reset(); self.finish(current.id, result, recorded: true)
                        self.notice(result == "rejected" ? "应用未授权或名称不唯一" :
                                    (result == "timeout" ? "操作超时，请重试" : "应用当前不可用 · 请检查是否已退出或窗口未打开"))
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
                                                               until: min(until, now() + 10), choice: current.choice)
                        try self.check(current)
                        self.binding = front
                    }
                }
                current.activating = false
                current.source?.stream.reserve()
                try await self.observe(current, before: nil, spots: [])
            } catch {
                if !Task.isCancelled {
                    let code = problemCode(error)
                    if code == "menuItem", await self.retryFailedNative(current, action: action, code: code) { return }
                    self.fail(current, code, status: "stale")
                }
            }
        }
    }

    // A native command that never reached the app (unknown menu path, app not
    // running, …) keeps the task alive with a fresh key so the planner can try
    // another route instead of losing the approved task.
    private func retryFailedNative(_ current: Job, action: String, code: String) async -> Bool {
        let retryable = ["menu", "press_keys", "open_app", "switch_app", "restore_window"]
        guard job === current, !current.posted, retryable.contains(action), let step = current.step,
              let run0 = pageRun, run0.index == step.index, now() < run0.deadline else { return false }
        var frame: Still?
        if run0.previous == nil {
            guard let source = current.source else { return false }
            do { frame = try await source.capture(detail: true, isolated: nil) } catch { return false }
        }
        guard job === current, !current.posted, var run = pageRun, run.index == step.index,
              let key = run.retry(at: now(), frame: frame) else { return false }
        pageRun = run
        current.awaitingFeedback = true
        current.summary = code == "menuItem" ? "原生命令不可用 · 请换一种方式" : "应用当前不可用 · 请换一种方式"
        record(current, .unavailable)
        Trace.log("operation.retry", ["id": current.id, "step": step.index, "code": code])
        send(["type": "finish", "id": current.id, "status": "unavailable", "nextKey": key])
        timeout(current, after: 4)
        return true
    }

    // MARK: One immutable screenshot, one or two ordered predictions
    func capture(_ packet: Packet, prefs: Preferences, sharing: ScreenSource?, visual: VisualConnection? = nil,
                 chat: Bool = false, allowVision: Bool = true) {
        guard let id = packet["id"] as? String else { return }
        guard job == nil, pauseKey == nil else { finish(id, "rejected"); return }
        guard checkWaitingWindow() else { return }
        let plan: PointerPlan
        do {
            plan = try PointerPlan(packet, prefs: prefs, probe: manual, livePage: sharing.map { $0.page != nil }, visual: visual, chat: chat)
            guard !revoked.contains(call: plan.call, response: plan.response) else { throw Problem("cancelled") }
            // A spoken task may start directly with a gesture or field write on
            // the window the user is looking at: bind that frontmost window the
            // same way bind_current does, then run the gesture under the task.
            let autoBind = plan.execute && plan.call != nil && plan.step?.index == 1 && sharing?.page == nil
            if autoBind, let sharing, let step = plan.step, let call = plan.call {
                guard pageRun == nil else { throw Problem("step") }
                let front = try FocusedWindow()
                let entry = try scope.candidate("当前")
                self.binding = try DesktopFocus(entry: entry, display: sharing.map, current: front)
                scope.grant(entry, remember: false)
                scope.approveTask(entry)
                pageRun = PageRun(goal: step.goal, call: call, response: plan.response, time: now(), desktop: true)
                Trace.log("task.auto", ["action": plan.action.rawValue, "app": "当前", "step": step.index])
            }
            if let sharing, sharing.page == nil, plan.execute {
                if let binding, binding.background {
                    guard plan.step != nil, plan.controlRef != nil, plan.action == .click || plan.action.isField,
                          scope.allowsTask(binding.entry) else { throw Problem("step") }
                } else if scope.discover || !scope.entries.isEmpty {
                    guard let app = NSWorkspace.shared.frontmostApplication,
                          scope.entries.contains(where: { $0.matches(app) }) else { throw Problem("appScope") }
                }
                if let step = plan.step {
                    guard step.index > 1 || autoBind, let binding else { throw Problem("step") }
                    if step.index > 1 {
                        try syncBinding(sharing.map)
                        try binding.validate()
                    }
                }
            }
            if let step = plan.step, step.index > 1 {
                guard let call = plan.call, var run = pageRun,
                      run.consume(step, call: call, response: plan.response, time: now(), batchRoot: packet["batchRoot"] as? String) else { throw Problem("step") }
                pageRun = run
            } else if pageRun != nil, !autoBind { throw Problem("step") }
            if let call = plan.call { try budget.claim(call) }
            try sharing?.validate()
        } catch {
            let code = problemCode(error)
            if code == "pageChanged" { stopSharing(Problem(code).label); return }
            reset(); finish(id, "rejected"); notice(Problem(code).label); return
        }
        let previousControls = controlsForNextStep
        controlsForNextStep = nil
        let expectedFront = manual?.front ?? (sharing == nil ? nil : NSWorkspace.shared.frontmostApplication?.processIdentifier)
        retireJob(keepingWatch: plan.step != nil && watchingDesktop)
        let current = Job(id, call: plan.call, response: plan.response, plan: plan)
        current.source = sharing; current.priorIndex = previousControls?.index; job = current
        current.activityTitle = plan.action.title + " · " + ActivityEvent.label(plan.target)
        if plan.action == .drag { current.activityTitle += " → " + ActivityEvent.label(plan.destination) }
        recordGoal(current); record(current, .locating)
        if needsGeometryRefresh, plan.step != nil {
            fail(current, "stale", status: "stale"); return
        }
        let step = plan.step.map { "第 \($0.index)/\(pageRun?.limit ?? PageRun.pageLimit) 步 · " } ?? ""
        let title = plan.comparison ? "同图对比中" : (plan.action == .drag ? "定位起点和终点" : (plan.call == nil ? "\(visual == nil ? prefs.primaryTitle : "自定义模型") 定位中" : "正在查找目标"))
        show(step + title, plan.call == nil ? plan.description : plan.guideDescription, nil)
        timeout(current, after: 18)
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                await Task.yield()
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
                if let binding = self.binding, plan.execute, plan.step != nil, source.page == nil {
                    let direct = try NativeTarget.supportsDirect(plan, index: current.priorIndex)
                    if binding.background || direct {
                        try binding.validate()
                        current.filter = try await source.windowFilter(binding.surface)
                        try self.check(current); try binding.validate()
                    }
                }
                let still = try await source.capture(detail: true, isolated: current.filter)
                try self.check(current); try source.validate()
                guard current.front == NSWorkspace.shared.frontmostApplication?.processIdentifier else { throw Problem("stale") }
                current.frame = still
                var prediction = still
                if let binding = self.binding, source.page == nil, plan.step != nil, let call = plan.call {
                    try binding.validate()
                    let match: NativeTarget.Hit?
                    if let ref = plan.controlRef {
                        guard let previousControls, previousControls.key == plan.step?.key else { throw Problem("stale") }
                        match = try NativeTarget.referenced(ref, key: previousControls.key, index: previousControls.index,
                                                            in: binding, action: plan.action, target: plan.target, viewport: still.viewport)
                    } else {
                        match = try await NativeTarget.find(in: binding, action: plan.action, target: plan.target, viewport: still.viewport)
                    }
                    if let hit = match {
                        try self.check(current); try source.validate()
                        current.nativeHit = hit; current.waiting = true
                        self.send(["type": "local_point", "id": id, "callID": call, "target": plan.target,
                                   "action": plan.action.rawValue, "x": hit.0.x, "y": hit.0.y])
                        return
                    }
                    try self.check(current); try binding.validate()
                    guard allowVision, !binding.background else { throw Problem("not_found") }
                    let area = binding.surface.frame.intersection(still.viewport)
                    guard !area.isNull, area.width > 4, area.height > 4 else { throw Problem("outsideWindow") }
                    prediction = try still.cropped(to: area)
                    current.predictionViewport = prediction.viewport
                }
                // An explicit reference cannot silently turn into a fresh visual guess.
                guard plan.controlRef == nil else { throw Problem("stale") }
                let route = plan.comparison ? nil : visual
                let queries = try plan.requests.map { try Query($0, prefs: prefs, visual: route) }
                let base64 = try await prediction.jpeg(detail: true)
                try self.check(current); try source.validate(); try self.binding?.validate()
                guard current.front == NSWorkspace.shared.frontmostApplication?.processIdentifier else { throw Problem("stale") }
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
            let drag = plan.action == .drag
            let name = drag ? (index == 0 ? "起点" : "终点") : String(plan.models[index].prefix(30))
            let ms = row["ms"] as? Int ?? 0
            if let raw = Spot(row: row) {
                let point: Spot
                if let crop = current.predictionViewport {
                    guard let mapped = Spot.projecting(raw.quartz(crop), in: frame.viewport),
                          crop.contains(mapped.quartz(frame.viewport)) else { fail(current, "outsideWindow"); return }
                    point = mapped
                } else { point = raw }
                guard (packet["source"] as? String == "ax") == (current.nativeHit != nil),
                      current.nativeHit == nil || current.nativeHit?.0 == point else { fail(current, "protocol"); return }
                let label: String
                if plan.call == nil {
                    label = "\(name)  \(ms) ms"
                    lines.append("\(name)  (\(point.x), \(point.y))  ·  \(ms) ms")
                } else {
                    let target = Guides.targetLabel(index == 0 ? plan.target : plan.destination)
                    label = drag ? "\(name) · \(target)" : target
                    lines.append(label)
                }
                marks.append(Guides.Mark(spot: point, label: label, secondary: index == 1 && (drag || plan.comparison)))
            } else {
                let error = Problem(row["code"] as? String ?? "bad_point").label
                lines.append(plan.call == nil ? "\(name)  ·  \(error)" : error)
            }
        }
        if marks.isEmpty {
            record(current, .missing)
            if rows.contains(where: { $0["code"] as? String == "not_found" }), refreshTarget(current, code: "not_found") { return }
            reset(); finish(current.id, "unavailable"); notice(lines.joined(separator: "\n")); return
        }
        record(current, .located)
        avoidMarks(marks, frame)
        if !plan.execute {
            let detail = lines.joined(separator: "\n")
            if plan.call == nil { preview(current, marks, frame, detail) }
            else { verifyGuide(current, marks, frame, detail) }
            return
        }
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
                    if plan.call == nil { self.preview(current, marks, frame, Problem(code).label) }
                    else { self.verifyGuide(current, marks, frame, Problem(code).label) }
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
    // A guide is a read-only observation, never a reusable action or coordinate.
    // Verify locally after a slow prediction; do not send another model request.
    private func verifyGuide(_ current: Job, _ marks: [Guides.Mark], _ frame: Still, _ detail: String) {
        guard job === current, let source = current.source, current.callID != nil else { return }
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                try self.check(current)
                guard now() - frame.taken < ClickGuard.maxPredictionAge,
                      current.front == NSWorkspace.shared.frontmostApplication?.processIdentifier else { throw Problem("stale") }
                let fresh = try await source.capture(detail: true)
                try self.check(current); try source.validate()
                guard current.front == NSWorkspace.shared.frontmostApplication?.processIdentifier,
                      now() - frame.taken < ClickGuard.maxPredictionAge,
                      marks.allSatisfy({ frame.agrees(with: fresh, at: $0.spot) }) else { throw Problem("stale") }
                self.preview(current, marks, fresh, detail)
            } catch {
                if !Task.isCancelled { self.fail(current, problemCode(error), status: "stale") }
            }
        }
    }
    private func preview(_ current: Job, _ marks: [Guides.Mark], _ frame: Still, _ detail: String) {
        let compare = current.plan?.comparison == true
        record(current, .preview)
        reset(); previewID = current.id; previewCall = current.callID; previewResponse = current.responseID
        avoidMarks(marks, frame)
        guides.show(marks, on: frame.display, viewport: frame.viewport)
        show(compare ? "同图对比 · 只预览" : "只预览 · 未操作", detail, nil)
        let shownID = current.id
        if current.callID != nil {
            let front = current.front
            operation = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: 180_000_000) } catch { return }
                    guard let self, self.previewID == shownID else { return }
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier != front {
                        self.dismissGuide(); return
                    }
                }
            }
        }
        schedule(compare ? 10 : 6) { [weak self] in
            guard let self, self.previewID == shownID else { return }
            self.reset(); self.dismiss()
        }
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
        if scope.discover || !scope.entries.isEmpty {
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
        Trace.log("target.resolved", ["id": current.id, "source": current.nativeHit == nil ? "vision" : "ax",
                                      "viewport": NSStringFromRect(current.predictionViewport ?? original.viewport),
                                      "window": binding.map { NSStringFromRect($0.surface.frame) } ?? "",
                                      "quartz": points.map { [Double($0.x), Double($0.y)] }])
        if let binding, !binding.surface.frame.contains(area) { throw Problem("outsideWindow") }
        if current.filter != nil {
            guard let binding, let hit = current.nativeHit, let index = current.priorIndex,
                  let step = plan.step, step.index == pageRun?.index, scope.allowsTask(binding.entry)
            else { throw Problem("stale") }
            try check(current); try binding.validate(); try source.validate()
            var ambiguous = false
            do {
                guard try NativeTarget.dispatch(plan, hit: hit, index: index, binding: binding, willPost: {
                    try self.check(current)
                    current.directAX = true; current.posted = true; source.stream.reserve()
                }) else { throw Problem("stale") }
                record(current, plan.action.isField ? .writing : .posted)
            } catch {
                guard current.posted, problemCode(error) == "partial" else { throw error }
                ambiguous = true; record(current, .partial)
            }
            try await observe(current, before: original, spots: spots, ambiguous: ambiguous)
            return
        }
        guard binding?.background != true else { throw Problem("not_found") }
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
        if let run = pageRun, !run.consistent(frame, spots: spots, action: plan.action) { throw Problem("stale") }
        try ClickGuard.checkWindow(surface, display: frame.display, area: area)
        let actual = try controls(plan, on: source, surface: surface, points: points)
        if let hit = current.nativeHit {
            guard actual.count == 1, let control = actual.first, CFEqual(control.element, hit.element),
                  hit.item.role == control.role, hit.item.label == control.label
            else { throw Problem("stale") }
        }
        if plan.action.isField {
            guard let control = actual.first, plan.input != nil else { throw Problem("field") }
            current.field = control
        }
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
            if let binding, scope.allowsTask(binding.entry),
               let step = plan.step, step.index == pageRun?.index, step.index > 0,
               actual.count == 1, let control = actual.first,
               AppScope.taskGesture(plan.action, role: control.role, label: control.label,
                                    target: plan.target, native: current.nativeHit != nil) {
                confirm(current, review); return
            }
            if plan.action == .click, plan.call != nil, let control = actual.first,
               scope.allows(control, pid: surface.pid, target: plan.target) {
                confirm(current, review); return
            }
            title = "确认\(plan.action.title)"
            let labels = actual.map { "控件：" + $0.label }.joined(separator: "\n")
            let context = plan.step.map { "任务：\($0.goal) · 第 \($0.index) 步\n应用：\(binding?.focus.app.localizedName ?? "未知")\n" } ?? ""
            if let input = plan.input {
                guard current.field != nil, plan.action.isField else { throw Problem("field") }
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
                 if let current { self?.confirm(current, review, fromPanel: true) }
             })
        timeout(current, after: until - now(), code: "reviewExpired")
    }
    private func confirm(_ current: Job, _ review: Review, fromPanel: Bool = false) {
        guard job === current, current.reviewing, let plan = current.plan, plan.execute,
              let reference = current.frame, let source = current.source else { return }
        current.reviewing = false
        guard now() < review.deadline else { fail(current, "reviewExpired", status: "timeout"); return }
        if let step = plan.step, step.index == 1, source.page != nil {
            // Only the native review callback above can reach a page's first step.
            guard pageRun == nil, let call = plan.call else { fail(current, "step"); return }
            pageRun = PageRun(goal: step.goal, call: call, response: plan.response, time: now())
        }
        guard (plan.step == nil && source.page == nil && pageRun == nil) ||
              (plan.step != nil && (source.page != nil || binding != nil) && pageRun?.index == plan.step?.index) else {
            fail(current, "step"); return
        }
        if plan.call != nil {
            watchForIntervention()
            guard job === current, checkWaitingWindow() else { return }
        }
        record(current, .checking)
        guides.clear(); source.stream.reserve()
        let step = plan.step.map { "第 \($0.index)/\(pageRun?.limit ?? PageRun.pageLimit) 步 · " } ?? "本机复核 · "
        show(step + plan.action.title, plan.description, nil)
        timeout(current, after: min(4, review.deadline - now()))
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                if fromPanel { try await Task.sleep(nanoseconds: 120_000_000) }
                else { await Task.yield() }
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
                                         expected: field, deadline: until) { try self.check(current); current.posted = true }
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
                    try self.check(current)  // AX validation may have blocked the main actor.
                }
                try self.check(current)
                try await self.observe(current, before: before, spots: review.spots)
            } catch { if !Task.isCancelled { self.fail(current, problemCode(error), status: "stale") } }
        }
    }

    // MARK: Post-action feedback. A posted event is not proof of success.
    private func observe(_ current: Job, before: Still?, spots: [Spot], ambiguous: Bool = false) async throws {
        guard current.posted || current.inspecting || current.refreshing, let source = current.source else { throw Problem("feedback") }
        timeout(current, after: 4)
        record(current, .observing)
        let reviewTitle = binding?.background == true ? "核对后台窗口" : "核对前台窗口"
        let title = current.refreshing ? "未执行 · 正在重新观察" : (current.inspecting ? reviewTitle : "已发出 · 正在复核")
        show(title, current.plan?.description ?? "检查最新画面", nil)
        // A reserved receipt is independent of the idle uploader. Single-shot
        // gestures don't have a stability loop, so allow a short render interval.
        if current.step == nil { try await Task.sleep(nanoseconds: 120_000_000) }
        else { await Task.yield() }
        try check(current)
        try syncBinding(source.map)
        if let binding, binding.background, current.filter == nil {
            // Bind, resume or refresh without an action. Never change scope mid-comparison.
            guard before == nil else { throw Problem("feedback") }
            current.filter = try await source.windowFilter(binding.surface)
            try check(current); try binding.validate()
        }
        let isolated = current.filter
        guard !current.directAX || isolated != nil else { throw Problem("feedback") }
        var after = try await source.capture(detail: current.refreshing || before != nil || current.nativeStep != nil, isolated: isolated)
        var observation = before?.observation(after: after, spots: spots) ?? "unknown"
        var stableReceipt = false
        if current.step != nil {
            // Poll for a stable result, never repeat the action. Each candidate
            // must still belong to the approved AX window and capture scope.
            let limit = now() + 1.65
            for (attempt, ms) in [70, 100, 150, 210, 260, 300, 300, 300].enumerated() {
                try check(current); try syncBinding(source.map)
                let samples = binding?.stableSamples(in: after.viewport) ?? []
                let address = try current.navigation?.changedAddress()
                try await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
                try check(current)
                let settled = try await source.capture(detail: true, isolated: isolated)
                try check(current); try syncBinding(source.map)
                observation = "unknown"
                let stable = spots.allSatisfy { after.agrees(with: settled, at: $0) }
                let windowStable = !samples.isEmpty && samples.allSatisfy { after.agrees(with: settled, at: $0) }
                if current.refreshing {
                    if windowStable { observation = "refreshed" }
                } else if let command = current.navigation {
                    if let address, windowStable, try command.changedAddress() == address { observation = "navigated" }
                } else if current.nativeStep != nil {
                    guard binding != nil else { throw Problem("focus") }
                    if windowStable { observation = binding?.background == true ? "background" : "focused" }
                } else if current.directAX, let input = current.plan?.input {
                    guard let binding, let hit = current.nativeHit else { throw Problem("field") }
                    if stable, await NativeTarget.confirms(hit, input: input, in: binding) { observation = "entered" }
                } else if let input = current.plan?.input {
                    guard let binding, let field = current.field, let spot = spots.first else { throw Problem("field") }
                    let point = spot.quartz(settled.viewport)
                    try ClickGuard.checkWindow(binding.surface, display: settled.display, area: ClickGuard.bounds([point]))
                    if stable, (try? FieldEntry.inspect(point, binding: binding, search: current.plan?.action == .search,
                                                       expected: field, value: input)) != nil { observation = "entered" }
                } else if stable, let before {
                    if let binding, !current.directAX {
                        let points = spots.map { $0.quartz(settled.viewport) }
                        try ClickGuard.checkWindow(binding.surface, display: settled.display, area: ClickGuard.bounds(points))
                    }
                    observation = before.observation(after: settled, spots: spots)
                    if observation == "unchanged", windowStable,
                       before.observation(after: settled, spots: samples) == "changed" { observation = "window_changed" }
                }
                stableReceipt = stable && windowStable
                if ambiguous && observation != "entered" { observation = "unknown" }
                after = settled
                if !["unknown", "unchanged"].contains(observation) || now() >= limit { break }
                if attempt == 0 { record(current, .settling) }
            }
            if let run = pageRun, binding != nil, source.page == nil {
                observation = run.feedback(observation, posted: current.posted, stable: stableReceipt,
                                           actionable: current.plan != nil || current.navigation != nil)
            }
        }
        var nextIndex: NativeTarget.Index?
        if let step = current.step, let run = pageRun, step.index < run.limit, budget.available, source.page == nil,
           let binding, !["unknown", "unchanged"].contains(observation) {
            nextIndex = try await NativeTarget.index(in: binding, viewport: after.viewport,
                                                     until: min(now() + 0.35, after.taken + 1.1),
                                                     prior: current.priorIndex)
            try check(current); try syncBinding(source.map)
        }
        if current.refreshing, observation != "refreshed" { throw Problem("stale") }
        let status = current.refreshing ? "not_executed" : (current.inspecting ? "rechecked" : "posted")
        var report: Packet = ["type": "finish", "id": current.id, "status": status, "observation": observation]
        if current.callID != nil {
            report["frame"] = try await after.jpeg(detail: false)
            try check(current); try source.validate()
            try syncBinding(source.map)
            if observation == "entered" {
                // Encoding suspends. A user edit or window change invalidates the
                // receipt for any field.
                guard let input = current.plan?.input, let binding else { throw Problem("feedback") }
                if current.directAX {
                    guard let hit = current.nativeHit, await NativeTarget.confirms(hit, input: input, in: binding)
                    else { throw Problem("feedback") }
                } else {
                    guard let field = current.field, let spot = spots.first else { throw Problem("feedback") }
                    let point = spot.quartz(after.viewport)
                    try ClickGuard.checkWindow(binding.surface, display: after.display, area: ClickGuard.bounds([point]))
                    _ = try FieldEntry.inspect(point, binding: binding, search: current.plan?.action == .search,
                                               expected: field, value: input)
                }
            }
            guard now() - after.taken < 2 else { throw Problem("feedback") }
            source.stream.release(feedbackAt: now())
        }
        try check(current)
        record(current, .observation(observation))
        let summary: String
        switch observation {
        case "refreshed": summary = "本步未执行 · 已重新观察窗口"
        case "focused": summary = "已核对前台窗口 · 请查看新画面"
        case "background": summary = "已核对后台窗口 · 未请求切换前台"
        case "uncertain": summary = "已发出操作 · 未能核实结果，不会自动重放"
        case "entered": summary = "已核对输入内容，未按回车"
        case "unknown" where current.plan?.input != nil: summary = "没能核对输入结果，不会重复写入。"
        case "navigated": summary = "浏览器文档已变化 · 请核对页面"
        case "window_changed": summary = "已发出操作 · 窗口其他区域有变化"
        case "changed": summary = "已发出操作 · 落点附近有变化"
        case "unchanged": summary = "已发出操作 · 落点附近无明显变化"
        default: summary = current.inspecting ? "未能核对窗口，任务已停止" : (current.plan == nil ? "已请求应用操作，请核对结果" : "已发出操作 · 结果待核对")
        }
        if let step = current.step {
            guard var run = pageRun, run.index == step.index else { throw Problem("step") }
            if budget.available, let key = run.advance(observation: observation, frame: after, spots: spots, time: now(), resuming: current.resuming) {
                if current.resuming { record(current, .resumed) }
                report["nextKey"] = key; pageRun = run; needsGeometryRefresh = false
                if let nextIndex {
                    controlsForNextStep = (key, nextIndex)
                    report["controls"] = nextIndex.rows
                }
            }
            current.frame = nil; current.awaitingFeedback = true; current.summary = summary
            if !budget.available { current.summary += " · 本次额度已用完"; record(current, .limit) }
            else if step.index == run.limit { current.summary += " · 已达 \(run.limit) 步"; record(current, .limit) }
            timeout(current, after: 4)
            send(report)
        } else {
            reset(); send(report); notice(summary)
        }
    }
    func pageReady(_ id: String, chat: Bool = false) {
        guard let current = job, current.id == id, current.awaitingFeedback else { return }
        guard let run = pageRun, run.previous != nil, now() < run.deadline,
              run.index == current.step?.index else { cancelTask(Problem("step").label, .stopped); return }
        record(current, .waiting)
        guard checkWaitingWindow() else { return }
        retireJob(keepingWatch: watchingDesktop)
        show("第 \(run.index) 步 · 等待下一步", run.goal, nil)
        let wait: TimeInterval = chat ? ChatConnection.requestTimeout + 2 : 18
        schedule(min(wait, run.deadline - now())) { [weak self] in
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
