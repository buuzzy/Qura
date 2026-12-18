import AppKit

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

/// Holds the only action capability. Python may propose a labelled point; it
/// cannot acknowledge a review, supply an endpoint, or trigger a mouse event.
@MainActor final class Locator {
    private final class Job {
        let id: String
        let target: String
        let models: [String]
        let wantsClick: Bool
        let callID: String?
        var source: ScreenSource?
        var frame: Still?
        var desktop: Desktop?
        var front: pid_t?
        var waiting = false
        var reviewing = false
        let responseID: String?
        init(id: String, target: String, models: [String], click: Bool, callID: String?, responseID: String?) {
            self.id = id; self.target = target; self.models = models; self.wantsClick = click
            self.callID = callID; self.responseID = responseID
        }
    }
    private struct Review {
        let spot: Spot
        let surface: Surface
        let control: ClickGuard.Control
        let deadline: TimeInterval
    }
    private let guides = Guides()
    private var job: Job?
    private var operation: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var previewID: String?
    private var previewCall: String?
    private var previewResponse: String?
    // The socket may report a cancellation before the pipe delivers its capture.
    private var revoked = Revocations()
    private var manual: Probe?
    private var voiceCount = 0
    private var lastVoice: TimeInterval = -.infinity
    var send: (Packet) -> Void = { _ in }
    var show: (String, String, (() -> Void)?) -> Void = { _, _, _ in }
    var dismiss: () -> Void = {}
    var notice: (String) -> Void = { _ in }
    var busy: Bool { manual != nil || job != nil || previewID != nil }

    func resetSession() {
        reset()
        voiceCount = 0; lastVoice = -.infinity
        revoked = Revocations()
    }
    func revoke(_ calls: [String] = [], response: String? = nil) {
        revoked.record(calls: calls, response: response)
        if revoked.contains(call: job?.callID ?? previewCall, response: job?.responseID ?? previewResponse) {
            reset(); dismiss()
        }
    }
    func reset() {
        operation?.cancel(); operation = nil
        timer?.cancel(); timer = nil
        job = nil; manual = nil; previewID = nil; previewCall = nil; previewResponse = nil
        guides.clear()
    }
    func clear(_ id: String) {
        if job?.id == id || previewID == id { reset(); dismiss() }
    }
    func probe(_ request: Probe) {
        reset()
        manual = request
        show("准备定位", request.target, nil)
        schedule(5) { [weak self] in
            guard let self, self.manual != nil else { return }
            self.reset(); self.send(["type": "cancel"]); self.notice(Problem("timeout").label)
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
    private func finish(_ id: String, _ status: String) {
        send(["type": "finish", "id": id, "status": status])
    }
    private func fail(_ current: Job, _ code: String, status: String = "unavailable") {
        guard job === current else { return }
        reset(); finish(current.id, status); notice(Problem(code).label)
    }
    func hint(_ code: String) {
        if manual != nil { reset() }
        if !busy { notice(Problem(code).label) }
    }

    func capture(_ packet: Packet, prefs: Preferences, sharing: ScreenSource?) {
        guard let id = packet["id"] as? String, let target = packet["target"] as? String,
              let origin = packet["origin"] as? String, let incoming = packet["requests"] as? [Packet],
              let requested = packet["click"] as? Bool else { return }
        let expected: [String]
        let allow: Bool
        let expectedFront = origin == "manual" ? manual?.front : NSWorkspace.shared.frontmostApplication?.processIdentifier
        let callID = packet["callID"] as? String, responseID = packet["responseID"] as? String
        if origin == "manual", let manual, sharing == nil, manual.target == target,
           callID == nil, responseID == nil {
            expected = manual.compare ? [prefs.holo, prefs.qwen] : [prefs.primaryModel]
            allow = manual.click && !manual.compare
        } else if origin == "voice", sharing != nil, manual == nil, let callID, !callID.isEmpty,
                  prefs.isGoogle || responseID != nil {
            guard !revoked.contains(call: callID, response: responseID) else { return }
            guard voiceCount < 20, now() - lastVoice >= 1 else {
                finish(id, "rejected")
                hint(voiceCount >= 20 ? "budget" : "rate")
                return
            }
            voiceCount += 1; lastVoice = now()
            expected = [prefs.primaryModel]; allow = true
        } else { finish(id, "rejected"); return }
        reset()
        guard incoming.count == expected.count, incoming.compactMap({ $0["model"] as? String }) == expected else {
            finish(id, "rejected"); hint("protocol"); return
        }
        guard ClickGuard.eligible(target) else { finish(id, "rejected"); hint("sensitive"); return }
        let current = Job(id: id, target: target, models: expected,
                          click: allow && prefs.allowClick && requested && expected.count == 1,
                          callID: callID, responseID: responseID)
        job = current
        show(expected.count == 2 ? "同图对比中" : "\(prefs.primaryTitle) 定位中", target, nil)
        schedule(16) { [weak self, weak current] in
            if let current { self?.fail(current, "timeout", status: "timeout") }
        }
        operation = Task { [weak self] in
            guard let self, self.job === current, !Task.isCancelled else { return }
            do {
                // Check both keys *before* either HTTP request in comparison mode.
                let queries = try incoming.map { try Query($0, prefs: prefs) }
                guard self.job === current, !Task.isCancelled else { return }
                let source: ScreenSource
                if let sharing { source = sharing }
                else {
                    try ScreenSource.requestPermission()
                    // AppKit can restore focus asynchronously after closing an alert.
                    // Allow only Qura -> the expected app, never activate a new target.
                    let limit = now() + 1.5
                    try await Task.sleep(nanoseconds: 260_000_000)
                    while NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier {
                        guard now() < limit else { throw Problem("stale") }
                        try await Task.sleep(nanoseconds: 60_000_000)
                    }
                    source = try await ScreenSource()
                }
                guard self.job === current, !Task.isCancelled else { return }
                current.source = source
                current.front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                if let expectedFront, current.front != expectedFront { throw Problem("stale") }
                if current.wantsClick { current.desktop = Desktop() }
                let still = try await source.capture(detail: true)
                let base64 = try await still.jpeg(detail: true)
                guard self.job === current, !Task.isCancelled,
                      current.front == NSWorkspace.shared.frontmostApplication?.processIdentifier else {
                    throw Problem("stale")
                }
                current.frame = still
                let dataURL = "data:image/jpeg;base64," + base64
                // Both requests share the very same encoded bytes; a failure on one
                // side must not discard the other model's position or timing.
                let replies = await Query.batch(queries, jpegURL: dataURL)
                guard self.job === current, !Task.isCancelled else { return }
                current.waiting = true
                self.send(["type": "answers", "id": id, "entries": replies.map { $0.packet }])
            } catch {
                if !Task.isCancelled { self.fail(current, problemCode(error)) }
            }
        }
    }

    func points(_ packet: Packet) {
        guard let current = job, current.id == packet["id"] as? String, current.waiting,
              current.target == packet["target"] as? String, let frame = current.frame else { return }
        current.waiting = false
        guard let rows = packet["rows"] as? [Packet], rows.count == current.models.count,
              rows.compactMap({ $0["model"] as? String }) == current.models else {
            fail(current, "protocol"); return
        }
        guard (try? DisplayMap.primary()) == frame.display,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == current.front else {
            fail(current, "stale", status: "stale"); return
        }
        var marks: [Guides.Mark] = [], lines: [String] = []
        for (index, row) in rows.enumerated() {
            let qwen = Models.vl.contains(current.models[index])
            let name = qwen ? "Qwen" : "Holo"
            let ms = row["ms"] as? Int ?? 0
            if let point = Spot(row: row) {
                marks.append(Guides.Mark(spot: point, label: "\(name)  \(ms) ms", secondary: qwen))
                lines.append("\(name)  (\(point.x), \(point.y))  ·  \(ms) ms")
            } else {
                let code = row["code"] as? String ?? "bad_point"
                lines.append("\(name)  ·  \(Problem(code).label)")
            }
        }
        if marks.isEmpty {
            reset(); finish(current.id, "unavailable"); notice(lines.joined(separator: "\n")); return
        }
        if current.wantsClick, rows.count == 1, packet["click"] as? Bool == true, let mark = marks.first {
            do {
                let p = mark.spot.quartz(frame.display.quartz)
                guard let desk = current.desktop else { throw Problem("blocked") }
                let surface = try desk.covering(p)
                try ClickGuard.checkWindow(surface, display: frame.display, spot: mark.spot)
                let control = try ClickGuard.control(at: p, pid: surface.pid)
                let until = min(frame.taken + ClickGuard.maxAge, now() + ClickGuard.maxReview)
                guard until - now() > 1.5 else { throw Problem("stale") }
                let review = Review(spot: mark.spot, surface: surface, control: control, deadline: until)
                current.reviewing = true
                guides.show(marks, on: frame.display)
                show("核对落点和控件", "控件：\(control.label)\n目标：\(current.target)", { [weak self, weak current] in
                    if let current { self?.confirm(current, review: review) }
                })
                schedule(until - now()) { [weak self, weak current] in
                    if let current { self?.fail(current, "reviewExpired", status: "timeout") }
                }
                return
            } catch { lines = [Problem(problemCode(error)).label] }
        }
        // Marks remain briefly. Release the full image immediately for previews.
        let compare = rows.count > 1
        reset(); previewID = current.id
        previewCall = current.callID; previewResponse = current.responseID
        guides.show(marks, on: frame.display)
        show(compare ? "同图对比 · 只预览" : "只预览 · 未单击", lines.joined(separator: "\n"), nil)
        schedule(compare ? 10 : 6) { [weak self] in
            self?.reset(); self?.dismiss()
        }
        finish(current.id, "preview_only")
    }

    private func confirm(_ current: Job, review: Review) {
        guard job === current, current.reviewing, current.wantsClick,
              let reference = current.frame, let source = current.source else { return }
        current.reviewing = false
        guides.clear()
        show("正在本机复核", current.target, nil)
        operation = Task { [weak self] in
            guard let self, self.job === current, !Task.isCancelled else { return }
            do {
                let point = review.spot.quartz(reference.display.quartz)
                guard now() < review.deadline else { throw Problem("stale") }
                try ClickGuard.checkWindow(review.surface, display: reference.display, spot: review.spot)
                let recent = try await source.capture(detail: true)
                guard self.job === current, !Task.isCancelled else { return }
                guard reference.agrees(with: recent, at: review.spot),
                      try ClickGuard.control(at: point, pid: review.surface.pid) == review.control
                else { throw Problem("stale") }
                // Give pending stop / speech-start events one last opportunity.
                await Task.yield()
                guard self.job === current, !Task.isCancelled else { return }
                try ClickGuard.checkWindow(review.surface, display: reference.display, spot: review.spot)
                try ClickGuard.post(at: point, deadline: min(review.deadline, recent.taken + 1.2))
                self.reset(); self.finish(current.id, "posted"); self.notice("已发出一次单击，请核对结果")
            } catch {
                if !Task.isCancelled { self.fail(current, problemCode(error), status: "stale") }
            }
        }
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
