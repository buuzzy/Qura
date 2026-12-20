import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import ImageIO

// Link the app sources except main.swift. This entry point never creates an
// NSApplication, audio engine, screen source, Keychain query or HTTP request.
private struct CheckFailure: Error {
    let name: String
}

@main enum MacChecks {
    static func check(_ condition: Bool, _ name: String) throws {
        if !condition { throw CheckFailure(name: name) }
    }
    static func mustFail(_ name: String, _ action: () throws -> Void) throws {
        do { try action() } catch { return }
        throw CheckFailure(name: name)
    }
    static func layout(_ width: CGFloat, _ height: CGFloat, scale: CGFloat = 2) -> DisplayMap {
        let r = CGRect(x: 0, y: 0, width: width, height: height)
        return DisplayMap(id: 42, quartz: r, cocoa: r, visible: r, scale: scale)
    }
    static func coordinates() throws {
        guard let generated = CGEvent(source: nil), let other = CGEvent(source: nil) else {
            throw CheckFailure(name: "offline pointer events")
        }
        PointerOrigin.mark(generated)
        try check(PointerOrigin.isOwn(generated) && !PointerOrigin.isOwn(other) && !PointerOrigin.isOwn(nil),
                  "only marked pointer events belong to Qura")
        try check(ActivityEvent.Stage.takenOver.caution && ActivityEvent.Stage.focusLost.caution, "takeover feedback")
        let map = layout(1512, 982)
        let dock = DisplayMap(id: map.id, quartz: map.quartz, cocoa: map.cocoa,
                              visible: map.visible.insetBy(dx: 0, dy: 30), scale: map.scale)
        try check(map != dock && map.sameGeometry(as: dock), "Dock does not move display pixels")
        let r = map.quartz
        let original = Surface(pid: 17, number: 42, frame: r, layer: 0)
        let shifted = Surface(pid: 17, number: 42, frame: r.insetBy(dx: 35, dy: 10), layer: 0)
        try check(original != shifted && original.sameWindow(as: shifted), "geometry invalidates coordinates, not identity")
        try check(!original.sameWindow(as: Surface(pid: 17, number: 43, frame: r, layer: 0)), "another window in same app")
        try check(!original.sameWindow(as: Surface(pid: 18, number: 42, frame: r, layer: 0)), "window number reuse")
        try check(!map.sameGeometry(as: layout(1512, 982, scale: 1)), "changed scale")
        guard let spot = Spot(500, 250), let edge = Spot(1000, 1000) else { throw CheckFailure(name: "spot") }
        try check(Spot(0, 0) == nil && Spot(-1, 1) == nil && Spot(1, 1001) == nil, "invalid coordinates")
        try check(spot.quartz(map.quartz) == CGPoint(x: 756, y: 245.5), "Quartz point")
        try check(spot.cocoa(map.cocoa) == CGPoint(x: 756, y: 736.5), "AppKit point")
        try check(spot.pixels(width: 3024, height: 1964) == CGPoint(x: 1512, y: 491), "Retina pixel")
        try check(edge.pixels(width: 3024, height: 1964) == CGPoint(x: 3023, y: 1963), "last pixel")
        try check(spot.quartz(map.quartz.offsetBy(dx: -1500, dy: 20)) == CGPoint(x: -744, y: 265.5), "offset")
        let row = try JSONSerialization.jsonObject(with: Data("{\"x\":500,\"y\":250}".utf8)) as? Packet
        try check(Spot(row: row ?? [:]) == spot, "integer channel")
        let badPoints: [Packet] = [["x": true, "y": 42], ["x": 100.0, "y": 10],
                                   ["x": 77, "y": 1, "code": "bad_point"]]
        for bad in badPoints { try check(Spot(row: bad) == nil, "invalid channel type") }
        for screen in [map, layout(2560, 1440), layout(1691, 3201), layout(853, 480, scale: 1)] {
            let (w, h) = screen.size(detail: true)
            let (u, v) = screen.size(detail: false)
            try check(w > 0 && h > 0 && max(w, h) <= 3456 && w * h <= 7_000_000, "detail budget")
            try check(u > 0 && v > 0 && u <= 1280 && v <= 720, "live budget")
        }
    }
    @MainActor static func cliAndSettings() throws {
        for args in [["demo"], ["models", "--online"], ["holo", "--online"],
                     ["qwen", "--suite", "--online"], ["compare", "--online"]] {
            try check(LabPlan(args) != nil, "lab allow")
        }
        let unsafe: [[String]] = [[], ["holo"], ["demo", "--online"], ["compare", "--suite"],
                                  ["models", "--suite", "--online"], ["qwen", "--online", "--online"]]
        for args in unsafe { try check(LabPlan(args) == nil, "lab reject") }
        let suite = "dev.qura.checks." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw CheckFailure(name: "test defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }
        try check(!Trace.enabled, "trace must be opt-in on every launch")
        var daily = Preferences.load(from: defaults)
        try check(daily.sound && !daily.allowClick, "new install is preview only")
        daily.sound = false; daily.allowClick = true
        daily.saveDaily(in: defaults)
        try check(Preferences.configured(in: defaults) == nil, "daily changes do not skip onboarding")
        try check(Preferences.load(from: defaults) == daily, "daily preferences survive restart")
        var saved = Preferences()
        saved.live = Models.ali[0]; saved.primary = "qwen"; saved.region = Models.regions[1]
        saved.workspace = "lab-123"; saved.holo = Models.holo[1]
        defaults.set(try JSONEncoder().encode(saved), forKey: "models.v1")
        try check(Preferences.load(from: defaults) == saved, "existing configuration wins")
        daily.saveDaily(in: defaults)
        saved.sound = false; saved.allowClick = true
        try check(Preferences.configured(in: defaults) == saved, "daily changes preserve custom models and region")
        defaults.set(Data([0]), forKey: "models.v1")
        daily.saveDaily(in: defaults)
        try check(Preferences.configured(in: defaults) == nil, "corrupt configuration requires onboarding")
        var p = Preferences()
        try check(p.valid && !p.allowClick && p.primaryModel == Models.holo[0], "defaults")
        let localChat = try ChatConnection(base: "http://127.0.0.1:11434/v1/", model: "local:v2", key: "", desktop: false)
        let bodyForChat: Packet = ["model": "local:v2", "messages": [["role": "user", "content": "OK"]], "stream": false]
        let chatRequest = try localChat.request(bodyForChat)
        let visionChat = try ChatConnection(base: "http://127.0.0.1:11434/v1/", model: "local:v2", key: "", desktop: true, vision: true)
        let parts: [Packet] = [["type": "text", "text": "state"], ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,/9j/dGVzdP/Z"]]]
        let visualBody: Packet = ["model": "local:v2", "stream": false, "messages": [["role": "user", "content": parts] as Packet]]
        try check((try? localChat.request(visualBody)) == nil, "no implicit image uploads")
        try check((try? visionChat.request(visualBody)) != nil && VisualConnection(chat: visionChat)?.model == visionChat.model, "explicit vision route")
        try check(try NativeTarget.slot("1234abcd:150", key: "1234abcd", count: 150) == 149, "semantic table capacity")
        try check(chatRequest.url?.absoluteString == "http://127.0.0.1:11434/v1/chat/completions" && chatRequest.value(forHTTPHeaderField: "Authorization") == nil, "chat local no auth")
        for url in ["http://example.com/v1", "http://localhost.example.org/v1", "https://a@b/v1", "https://x/v1?key=oops", "https://x/../v1"] {
            try check((try? ChatConnection(base: url, model: "x", key: "", desktop: false)) == nil, "reject invalid chat URL")
        }
        var future = p
        future.live = "org/future-9:4b"
        try check(!future.valid, "unknown model requires protocol")
        future.explicitProtocol = .bidi
        try check(future.valid && future.liveProtocol.acceptsText, "custom bidi")
        future.explicitProtocol = .omni
        try check(future.valid && !future.liveProtocol.acceptsText && future.requiresWorkspace, "custom omni")
        future.live = "bad?x=y"
        try check(!future.valid, "model is not a query")
        future.selectPreset(Models.google[0])
        try check(future.isGoogle && future.explicitProtocol == nil, "reset protocol")
        try check(Set(p.packet.keys) == Set(["type", "grounding", "comparison"]), "core config")
        for name in ["lab/visual:v5", p.holo, p.qwen] {
            let visual = try VisualConnection(base: "http://localhost:11434/v1", model: name, key: "", format: .object)
            let config = p.groundingPacket(visual)
            try check(config["grounding"] as? [String: String] == ["model": name, "format": "object"], "explicit format")
            try check(!String(describing: config).contains("localhost"), "host stays native")
            let job: Packet = ["model": name, "temperature": 0, "max_tokens": 96, "messages": []]
            let query = try Query(job, prefs: p, visual: visual)
            try check(query.model == name, "no preset key lookup for custom route")
            try mustFail("custom route rejects mismatched name") {
                var other = job; other["model"] = "different"
                _ = try Query(other, prefs: p, visual: visual)
            }
        }
        try check(try p.aliyunHost(requireSpace: false) == "dashscope.aliyuncs.com", "legacy host")
        try mustFail("missing workspace") { _ = try p.aliyunHost(requireSpace: true) }
        for invalid in ["workspaceid", "foo.bar", "a/b", "name\n", "-foo", "sk-test", String(repeating: "x", count: 64)] {
            p.workspace = invalid
            try mustFail("workspace validation") { _ = try p.aliyunHost(requireSpace: false) }
        }
        p.workspace = "example-123"
        try check(try p.aliyunHost(requireSpace: true) == "example-123.cn-beijing.maas.aliyuncs.com", "workspace host")
        p.region = "ap-southeast-1"
        try check(try p.aliyunHost(requireSpace: true) == "example-123.ap-southeast-1.maas.aliyuncs.com", "regional workspace")
        p.workspace = ""
        try mustFail("no shared 3.8 endpoint") { _ = try p.aliyunHost(requireSpace: true) }
        try check(try p.aliyunHost(requireSpace: false) == "dashscope-intl.aliyuncs.com", "regional legacy host")
        p.region = "invalid"
        try mustFail("region guard") { _ = try p.aliyunHost(requireSpace: false) }
        try mustFail("bad key syntax") { _ = try Secret.checked("Bearer value") }
        let demo: Packet = ["data": [["id": Models.holo[0], "is_active": true, "is_ready": true,
                                       "description": "opaque", "deprecation_date": "invalid date opaque"] as Packet]]
        let summary = try Query.catalogSummary(JSONSerialization.data(withJSONObject: demo))
        try check(!summary.contains("opaque") && summary.contains("已就绪") && summary.contains("未列出"), "catalog privacy")
        try mustFail("empty catalog") { _ = try Query.catalogSummary(Data("{}".utf8)) }
    }
    @MainActor static func cancellations() throws {
        var revoked = Revocations()
        revoked.record(calls: ["one"], response: "r1")
        try check(revoked.contains(call: "one", response: nil), "call revocation")
        try check(revoked.contains(call: nil, response: "r1"), "response revocation")
        try check(!revoked.contains(call: "r1", response: "one"), "different ID spaces")
        var chain = ResourceChain()
        try mustFail("orphaned resource step") { try chain.begin(id: "9", previous: "8", call: "old", response: nil, at: 0) }
        try chain.begin(id: "10", previous: nil, call: "one", response: "r1", at: 1)
        try mustFail("no continuation before feedback") { try chain.begin(id: "11", previous: "10", call: "two", response: nil, at: 2) }
        try check(chain.wait(at: 3) == 35, "bounded decision interval")
        try mustFail("no unrelated task while waiting") { try chain.begin(id: "11", previous: nil, call: "two", response: nil, at: 4) }
        try chain.begin(id: "11", previous: "10", call: "two", response: "r2", at: 5)
        try check(chain.revoked(by: revoked) && chain.last == "11", "revocation includes parent")
        try check(chain.wait(at: 170) == 11, "decision cannot extend chain deadline")
        try mustFail("expired resource chain") { try chain.begin(id: "12", previous: "11", call: "three", response: nil, at: 181) }
        revoked.record(calls: (0..<300).map { String($0) }, response: nil)
        try check(!revoked.contains(call: "one", response: nil) && revoked.contains(call: "299", response: nil), "bounded history")
        try check(LiveLink.interrupts(["voiceActivity": ["type": "ACTIVITY_START"]]), "Gemini VAD")
        try check(LiveLink.interrupts(["serverContent": ["interrupted": true]]), "Gemini interrupt")
        try check(!LiveLink.interrupts(["serverContent": ["inputTranscription": ["text": "old"]]]), "delayed transcript")
        try check(LiveLink.interrupts(["type": "input_audio_buffer.speech_started"]), "Qwen VAD")
        let cancelled: Packet = ["type": "response.done", "response": ["id": "a", "status": "cancelled"]]
        try check(LiveLink.cancelledResponse(cancelled) == "a", "Qwen cancellation")
        try check(LiveLink.cancelledResponse(["type": "response.done", "response": ["id": "a"]]) == "a", "unknown completion")
        try check(LiveLink.cancelledResponse(["type": "response.done", "response": ["id": "a", "status": "completed"]]) == nil, "normal completion")
        let sanitized = LiveLink.corePayload(["type": "error", "error": ["code": "429", "message": "opaque"]])
        let detail = sanitized["error"] as? Packet
        try check(detail?["code"] as? String == "429" && detail?["message"] == nil, "no raw error text")
        let mic: Packet = ["audio": ["mimeType": "audio/pcm;rate=16000", "data": "AA=="]]
        try check(LiveLink.isInput(["type": "input_audio_buffer.append", "audio": "AA=="]), "Qwen microphone continuity")
        try check(LiveLink.isInput(["realtimeInput": mic]), "Gemini microphone continuity")
        try check(!LiveLink.isInput(["type": "input_audio_buffer.append", "audio": ""]), "empty microphone")
        try check(!LiveLink.isInput(["realtimeInput": mic, "toolResponse": ["id": "old"]]), "no combined packets")
        var mixed = mic
        mixed["video"] = ["data": "AA=="]
        try check(!LiveLink.isInput(["realtimeInput": mixed]), "no mixed input")
        try check(!LiveLink.isInput(["type": "response.create"]), "no old replies")
        try check(!LiveLink.isInput(["realtimeInput": ["video": ["data": "AA=="]]]), "no old frames")
        var outbox = LiveLink.Outbox()
        try outbox.append(["type": "input_audio_buffer.append", "audio": "AA=="])
        try outbox.append(["type": "input_image_buffer.append", "image": "old"])
        try outbox.append(["type": "conversation.item.create", "item": ["call_id": "old"]])
        try outbox.append(["type": "response.create"])
        try outbox.append(["type": "input_audio_buffer.append", "audio": "AQ=="])
        try outbox.append(["realtimeInput": mixed])
        try outbox.append(["realtimeInput": mic])
        try outbox.append(["toolResponse": ["id": "old"]])
        outbox.discardBufferedNonAudio()
        var retained: [String] = []
        while let text = outbox.take() {
            guard let body = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Packet,
                  LiveLink.isInput(body) else { throw CheckFailure(name: "stale outbox entry") }
            retained.append(body["audio"] as? String ?? "gemini")
        }
        try check(retained == ["AA==", "AQ==", "gemini"], "barge-in retains only microphone FIFO")
        for _ in 0..<64 { try outbox.append(["type": "response.create"]) }
        try mustFail("outbox limit") { try outbox.append(["type": "response.create"]) }
        outbox.discardBufferedNonAudio()
        try check(outbox.take() == nil, "empty outbox")
        var pressured = LiveLink.Outbox()
        for _ in 0..<20 { try pressured.append(["type": "response.create"]) }
        try pressured.append(["type": "input_audio_buffer.append", "audio": "AA=="])
        var kept = 0
        while pressured.take() != nil { kept += 1 }
        try check(kept == 20, "microphone shed under pressure")
        for unsafe in ["删除", "确认订单", "ＰＡＹ", "p\u{202e}ay", "A\nB"] {
            try check(!ClickGuard.eligible(unsafe), "sensitive label")
        }
        try check(ClickGuard.eligible("打开侧栏"), "plain label")
        if let calculator = AppScope.Entry(URL(fileURLWithPath: "/System/Applications/Calculator.app")) {
            var automatic = AppScope(discover: true)
            automatic.grant(calculator, remember: false)
            try check(automatic.entries.count == 1, "temporary grant")
            automatic.endTask()
            try check(automatic.entries.isEmpty, "temporary grant expires")
            automatic.grant(calculator, remember: true)
            try check(!automatic.allowsNavigation(calculator), "app grant alone cannot navigate")
            automatic.approveTask(calculator)
            try check(automatic.allowsTask(calculator), "task review grants ordinary interaction")
            try check(automatic.allowsNavigation(calculator), "review grants task navigation")
            automatic.endTask()
            try check(!automatic.allowsNavigation(calculator), "navigation expires even when app remembered")
            try check(automatic.entries.count == 1, "session grant survives task")
            var restricted = AppScope()
            restricted.grant(calculator, remember: true)
            restricted.approveTask(calculator)
            try check(restricted.entries.isEmpty && !restricted.allowsTask(calculator), "picker cannot expand")
            var selected = AppScope(entries: [calculator], quick: true)
            try check(selected.allowsNavigation(calculator) && !selected.allowsTask(calculator), "quick is not a task")
            selected.approveTask(calculator)
            try check(selected.allowsTask(calculator), "picker task grant")
            selected.endTask()
            try check(!selected.allowsTask(calculator), "picker task grant expires")
        }
        try check(try NativeTarget.slot("1234abcd:2", key: "1234abcd", count: 2) == 1, "control slot")
        for ref in ["1234abcd:0", "1234abcd:3", "1234abcd:02", "abcd1234:1", "1234abcd:1\n", "1"] {
            do {
                _ = try NativeTarget.slot(ref, key: "1234abcd", count: 2)
                throw Problem("acceptedInvalidControl")
            } catch { try check(problemCode(error) == "stale", "invalid control reference") }
        }
        let indexed: [NativeTarget.Item] = [.init("AXButton", "刷新"), .init("AXCheckBox", "显示细节"),
            .init("AXTextField", "搜索资料", search: true), .init("AXLink", "About"), .init("AXStaticText", "刷新")]
        try check(try NativeTarget.resolve(indexed, target: "刷新按钮", action: .click) == 0, "named button")
        try check(try NativeTarget.resolve(indexed, target: "显示细节", action: .hover) == 1, "named checkbox")
        try check(try NativeTarget.resolve(indexed, target: "搜索框", action: .search) == 2, "unique search")
        try check(try NativeTarget.resolve(indexed, target: "ＡＢＯＵＴ", action: .click) == 3, "normalized link")
        try check(try NativeTarget.resolve(indexed, target: "细节", action: .click) == nil, "no substring")
        try check(try NativeTarget.resolve(indexed, target: "搜索资料", action: .click) == nil, "no field click")
        try check(try NativeTarget.resolve(indexed, target: "刷新", action: .drag) == nil, "no native drag")
        for (role, label, action) in [("AXButton", "刷新", PointerAction.click), ("AXSearchField", "搜索框", .search)] {
            do {
                _ = try NativeTarget.resolve(indexed + [.init(role, label, search: action == .search)], target: label, action: action)
                throw Problem("missedDuplicate")
            } catch { try check(problemCode(error) == "ambiguousControl", "ambiguous native control") }
        }
        for label in ["7", "查看", "Library"] {
            let cells = [NativeTarget.Item("AXButton", label)]
            try check(try NativeTarget.resolve(cells, target: label, action: .click) == 0, "uniform label lookup")
            try check(try NativeTarget.resolve(cells, target: label, action: .typeText) == nil, "not writable")
        }
        try check(!AppScope.simpleButton("AXButton", "7", "7"), "numeric labels confer no special permission")
        let desktop = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let textWindow = CGRect(x: 612, y: 64, width: 586, height: 416)
        guard let center = Spot(500, 500), let mapped = Spot.projecting(center.quartz(textWindow), in: desktop) else { throw CheckFailure(name: "crop transform") }
        let hit = mapped.quartz(desktop)
        try check(abs(hit.x - 905) <= 0.72 && abs(hit.y - 272) <= 0.45, "window to desktop")
        try check(Spot.projecting(CGPoint(x: 512, y: 292), in: textWindow) == nil, "T04 outside window")
        try check(AppScope.simpleButton("AXButton", "返回", "返回按钮"), "navigation")
        try check(AppScope.taskGesture(.down, role: "AXScrollArea", label: "列表", target: "列表", native: false), "scroll surface")
        try check(!AppScope.taskGesture(.up, role: "AXButton", label: "列表", target: "列表", native: false), "no scroll on buttons")
        try check(AppScope.taskGesture(.click, role: "AXButton", label: "后退", target: "后退", native: false), "vision with matching AX hit")
        try check(AppScope.taskGesture(.click, role: "AXCheckBox", label: "显示网格", target: "显示网格", native: true), "ordinary task click")
        try check(!AppScope.taskGesture(.click, role: "AXButton", label: "重排", target: "网格", native: false), "different AX label")
        for label in ["保存", "导出", "删除", "Save As", "发送"] {
            try check(!AppScope.taskGesture(.click, role: "AXButton", label: label, target: label, native: true), "no automatic side effect")
        }
        try check(AppScope.taskGesture(.typeText, role: "AXTextArea", label: "输入", target: "输入", native: true), "native field grant")
        try check(AppScope.taskGesture(.search, role: "AXTextField", label: "查找", target: "搜索框", native: true), "native search grant")
        try check(!AppScope.taskGesture(.typeText, role: "AXTextArea", label: "输入", target: "输入", native: false), "vision-only field")
        try check(!AppScope.taskGesture(.doubleClick, role: "AXButton", label: "打开", target: "打开", native: true), "double click needs review")
        var burst = ActionBudget()
        try burst.claim("first"); try burst.claim("second")
        try mustFail("duplicate call") { try burst.claim("first") }
        for i in 2..<ActionBudget.limit { try burst.claim("call-\(i)") }
        try check(!burst.available, "consecutive calls still count")
        try mustFail("budget exhausted") { try burst.claim("extra") }
        try check(!AppScope.simpleButton("AXButton", "发送", "发送"), "no quick send")
        try check(!AppScope.simpleButton("AXButton", "返回", "前进"), "wrong target")
        try check(!AppScope.simpleButton("AXLink", "返回", "返回"), "no quick links")
    }
    @MainActor static func activityChecks() throws {
        try check(WindowChoice.unique("游记", in: ["工作", "旅行游记"]) == 1, "unique window")
        try check(WindowChoice.unique("Book", in: ["book one", "BOOK two"]) == nil, "ambiguous title")
        try check(WindowChoice.unique("不存在", in: ["工作"]) == nil, "missing title")
        try check(WindowChoice.unique("项目", in: Array(repeating: "项目", count: 13)) == nil, "window limit")
        try check(FieldEntry.accepts("春日笔记"), "plain text")
        try check(KeyCommand.combo("cmd+c") != nil && KeyCommand.combo("enter") != nil, "key whitelist")
        try check(KeyCommand.combo("cmd+q") == nil && KeyCommand.combo("cmd+space") == nil && KeyCommand.combo("") == nil, "key deny")
        try check(KeyCommand.combo("cmd+c")?.flags.contains(.maskCommand) == true, "key flags")
        try check(KeyCommand.combo("cmd+n")?.flags == .maskCommand && KeyCommand.combo("cmd+shift+a")?.flags.contains(.maskShift) == true, "key letters")
        try check(KeyCommand.combo("cmd+q") == nil && KeyCommand.combo("cmd+shift+q") == nil, "key letters deny quit")
        let batch = Command.parseAll("click \"梅花2\"\nclick \"出牌\"\ndone\n")
        try check(batch.count == 3 && batch[0].arg == "梅花2" && batch[1].arg == "出牌" && batch[2].verb == "done", "batch commands")
        try check(Command.parseAll("click \"未闭合\nwait").count == 1, "unclosed command skipped")
        try check(Command.parseAll("1. click \"不出\"\n2. wait").map(\.verb) == ["click", "wait"], "numbered batch")
        let shape: Packet = ["id": "box", "kind": "rect", "points": [0, 0, 400, 250]]
        let scene = try Artwork().applying([shape])
        try check(scene.shapes.count == 1, "add one object")
        let titleShape: Packet = ["id": "heading", "kind": "label", "label": "private heading", "points": [42, 150], "rotation": 12]
        let layered = try scene.applying([titleShape])
        let changedLayer = try layered.applying([["kind": "update", "id": "heading", "color": "#246800"]])
        try check(changedLayer.shapes[0] == scene.shapes[0] && changedLayer.shapes[1].label == "private heading" &&
                  changedLayer.shapes[1].rotation == 12 && changedLayer.shapes[1].coords == [42, 150] &&
                  changedLayer.shapes[1].color == "#246800", "partial edit preserves order, text and geometry")
        let page = try changedLayer.page(offset: 1)
        let summaryRows = page["objects"] as? [Packet]
        try check(summaryRows?.count == 1 && summaryRows?.first?["id"] as? String == "heading" && !String(describing: page).contains("private heading"), "object summary without labels")
        try mustFail("end of layers") { _ = try layered.page(offset: 2) }
        try mustFail("unknown partial edit") { _ = try scene.applying([["id": "missing", "kind": "update", "width": 9]]) }
        try mustFail("wrong points for existing shape") { _ = try scene.applying([["id": "box", "kind": "update", "points": [0, 1]]]) }
        try mustFail("no partial commit") { _ = try layered.applying([["id": "box", "kind": "update", "width": 9], ["id": "missing", "kind": "remove"]]) }
        try check(layered.shapes[0] == scene.shapes[0], "original scene preserved")
        var excerptDraft = Draft(); excerptDraft.text = "甲\u{20000}\n乙甲"
        let slice = try excerptDraft.excerpt(["offset": 1, "length": 2])
        try check(slice["text"] as? String == "\u{20000}\n", "non-BMP scalar offset and newline")
        try mustFail("range past end") { _ = try excerptDraft.excerpt(["offset": 4, "length": 2]) }
        try check(!ResourceWorkspace.automatic.contains("text_read"), "text disclosure requires explicit review")
        try check(try excerptDraft.revisedText("text_patch", ["original": "乙甲", "replacement": "丙"]) == "甲\u{20000}\n丙", "local exact edit")
        try mustFail("ambiguous edit") { _ = try excerptDraft.revisedText("text_patch", ["original": "甲", "replacement": "丙"]) }
        excerptDraft.text = "aaa"
        try mustFail("overlapping matches") { _ = try excerptDraft.revisedText("text_patch", ["original": "aa", "replacement": "b"]) }
        try mustFail("empty draft") { _ = try excerptDraft.revisedText("text_patch", ["original": "aaa", "replacement": ""]) }
        try mustFail("duplicate object ids") { _ = try scene.applying([shape, shape]) }
        try mustFail("boolean is not a point") { _ = try scene.applying([["id": "a", "kind": "line", "points": [true, 0, 1, 2] as [Any]]]) }
        try check(try scene.applying([["kind": "remove", "id": "box"]]).shapes.isEmpty, "remove object")
        var store = RevisionStore(), draft = Draft(); draft.scene = scene
        try store.edit(draft, at: 0)
        let file = LocalAsset(url: URL(fileURLWithPath: "/not-opened"), digest: Data(), id: "sample")
        try store.register(file, as: "scene", at: 1)
        try store.move(undo: true, at: 1)
        try check(store.files.isEmpty && store.version == 2 && store.draft.scene.shapes.isEmpty, "undo invalidates files")
        try mustFail("late result") { try store.register(file, as: "scene", at: 1) }
        try store.move(undo: false, at: 2)
        try check(store.files.isEmpty && store.version == 3 && store.draft == draft, "redo cannot resurrect a grant")
        try mustFail("old edit") { try store.edit(Draft(), at: 1) }
        try store.register(file, as: "scene", at: 3)
        draft.text = "变化的另一份草稿"
        try store.edit(draft, at: 3)
        try check(store.files["scene"] == file, "independent output survives unrelated edit")
        try store.register(file, as: "text", at: 4)
        try store.move(undo: true, at: 4)
        try check(store.files["text"] == nil && store.files["scene"] == file, "undo invalidates only changed output")
        try store.move(undo: false, at: 5)
        try check(store.files["text"] == nil && store.files["scene"] == file, "redo preserves unrelated output only")
        try check(try store.resolve("scene", artifact: file.id) == file, "current file identity")
        try mustFail("missing identity") { _ = try store.resolve("scene", artifact: nil) }
        let replacement = LocalAsset(url: file.url, digest: Data(), id: "replacement")
        try store.register(replacement, as: "scene", at: 6)
        try mustFail("same version, different output") { _ = try store.resolve("scene", artifact: file.id) }
        let state = store.snapshot
        try check(state["exports"] as? [String: String] == ["scene": replacement.id], "current export only")
        try check(!String(describing: state).contains(draft.text) && !String(describing: state).contains(file.url.path), "no paths or text in snapshot")
        let fields: [NativeTarget.Item] = [.init("AXTextField", "标题"), .init("AXTextArea", "内容"),
                                           .init("AXSearchField", "查找", search: true), .init("AXSecureTextField", "私有")]
        try check(try NativeTarget.resolve(fields, target: "标题", action: .typeText) == 0, "exact field")
        try check(try NativeTarget.resolve(fields, target: "正文", action: .typeText) == 1, "unique text area")
        try check(try NativeTarget.resolve(fields, target: "查找", action: .typeText) == nil, "not a search")
        try check(try NativeTarget.resolve(fields, target: "私有", action: .typeText) == nil, "protected role")
        do {
            _ = try NativeTarget.resolve(fields + [.init("AXTextArea", "注释")], target: "正文", action: .typeText)
            throw Problem("testFailed")
        } catch { try check(problemCode(error) == "ambiguousControl", "never guess between fields") }
        // Local screening is relaxed during evaluation: emails, numbers,
        // multi-line notes and long text are valid field input.
        for text in ["a@b.cn", "123456", "密码", "a\nb", String(repeating: "界", count: 200)] {
            try check(FieldEntry.accepts(text), "rich input accepted")
        }
        for text in ["", "   ", "a\u{0007}b"] {
            try check(!FieldEntry.accepts(text), "reject empty or control characters")
        }
        try check(KeyCommand.combo("space") != nil && KeyCommand.combo("delete") != nil &&
                  KeyCommand.combo("home") != nil && KeyCommand.combo("pagedown") != nil, "extended keys")
        try check(FieldEntry.permits(role: "AXTextField", subrole: "AXSearchField", labels: "搜索", search: true), "search role")
        try check(!FieldEntry.permits(role: "AXTextField", subrole: "AXSecureTextField", labels: "标题", search: false), "secure field")
        try check(FieldEntry.permits(role: "AXTextField", subrole: "", labels: "地址栏", search: false), "address field allowed")
        try check(!FieldEntry.permits(role: "AXTextField", subrole: "", labels: "标题", search: true), "not search")
        try check(FieldEntry.permits(role: "AXTextArea", subrole: "", labels: "文档正文", search: false), "document body")
        try check(ActivityEvent.Stage.observation("entered") == .entered, "field readback")
        try check(ActivityEvent.Stage.observation("navigated") == .navigated, "navigation readback")
        let id = UUID()
        func event(_ stage: ActivityEvent.Stage) -> ActivityEvent {
            ActivityEvent(localID: id, step: 2, action: "单击 · 数字七", stage: stage)
        }
        var log = ActivityLog(mode: .compact)
        try check(log.append(event(.locating)), "first activity")
        try check(!log.append(event(.locating)), "no duplicate callback")
        log.pause()
        try check(!log.paused && log.mode == .compact, "compact follows latest")
        log.select(.expanded); log.pause()
        for stage: ActivityEvent.Stage in [.review, .checking, .posted, .observing, .changed, .waiting] {
            try check(log.append(event(stage)), "distinct stages")
        }
        try check(log.paused && log.unread == 6, "reading position stays paused")
        try check(log.entries.map { $0.event.stage } == [.locating, .review, .checking, .posted, .observing, .changed, .waiting], "activity order")
        log.follow()
        try check(!log.paused && log.unread == 0, "return to latest")
        log.select(.hidden)
        try check(log.append(event(.interrupted)), "hidden activity retained locally")
        try check(log.mode == .hidden && log.entries.last?.event.stage == .interrupted, "no reopen on interrupt")
        log.select(.compact)
        try check(log.append(event(.cancelled)), "cancel stage")
        try check(log.mode == .compact && log.entries.last?.event.stage == .cancelled, "stay compact on update")
        for i in 0...ActivityLog.limit {
            _ = log.append(ActivityEvent(localID: UUID(), step: nil, action: String(i), stage: .preview))
        }
        try check(log.entries.count == ActivityLog.limit && log.entries.first?.event.action == "1", "bounded activity")
        try check(ActivityEvent.Stage.observation("posted") == .unknown, "posted is not success")
        try check(ActivityEvent.Stage.observation("window_changed") == .otherChange, "window observation")
        try check(ActivityEvent.Stage.observation("focused") == .focused, "verified window")
        try check(ActivityEvent.Stage.observation("unchanged") == .unchanged, "unchanged observation")
        try check(ActivityEvent.label("数字 7 按钮") == "数字 7 按钮", "ordinary activity label")
        try check(Guides.targetLabel("刷新按钮") == "刷新按钮", "plain guide label")
        try check(Guides.targetLabel("用户@example.com") == "目标位置", "guide redaction")
        try check(Guides.targetLabel(String(repeating: "位置", count: 16)).count == 14, "guide truncation")
        let viewport = CGRect(x: 0, y: 0, width: 120, height: 140)
        for p in [CGPoint.zero, CGPoint(x: 119, y: 139), CGPoint(x: 60, y: 70)] {
            guard let label = Guides.bubble(at: p, width: 300, bounds: viewport, secondary: true) else {
                throw CheckFailure(name: "guide layout")
            }
            try check(viewport.contains(label) && !label.contains(p), "guide stays visible and off target")
        }
        for value in ["密码", "a@b.test", "file:///private", "API Key", "１２３４５６", "A\nB", "A\u{202e}B"] {
            try check(ActivityEvent.label(value) == "（内容已隐藏）", "redacted activity")
        }
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let bar = CGRect(x: 542, y: 700, width: 356, height: 176)
        let answers = CGRect(x: 500, y: 270, width: 440, height: 420)
        let corridor = CGRect(x: 900, y: 0, width: 540, height: 900)
        let size = CGSize(width: 352, height: 344)
        guard let rect = ActivityLog.placement(size: size, anchor: bar, screen: screen, excluding: [answers, corridor])
        else { throw CheckFailure(name: "activity placement") }
        try check(screen.contains(rect) && !bar.intersects(rect) && !answers.intersects(rect) && !corridor.intersects(rect), "avoid panels and drag path")
        try check(ActivityLog.placement(size: size, anchor: bar, screen: screen, excluding: [screen]) == nil, "yield to target")
        let locator = Locator()
        var stages: [ActivityEvent.Stage] = []
        locator.activity = { stages.append($0.stage) }
        locator.hint("bad_tool")
        locator.resetSession(); locator.recordStop(.cancelled)
        locator.pageReady("retired"); locator.pageEnd(completed: true)
        locator.points(["id": "retired"]); locator.clear("retired")
        try check(stages == [.rejected], "no events after session reset for late replies")
    }
    static func images() async throws {
        let board = try LabBoard.image()
        try check(board.width == 2880 && board.height == 1800 && LabBoard.cases.count == 6, "fixture geometry")
        let screen = layout(1440, 900)
        let reference = Still(image: board, display: screen, taken: 0)
        guard let spot = Spot(500, 500), let ctx = CGContext(data: nil, width: board.width, height: board.height,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CheckFailure(name: "local patch") }
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 2880, height: 1800))
        guard let black = ctx.makeImage() else { throw CheckFailure(name: "bitmap") }
        let changed = Still(image: black, display: screen, taken: 1)
        var periodic = FrameGate()
        func sends(_ time: Double, _ image: String, epoch: Int = 3, reduce: Bool = true) -> Bool {
            guard let token = periodic.ticket(at: time) else { return false }
            return periodic.shouldUpload(token, jpeg: image, epoch: epoch, coalesce: reduce, at: time)
        }
        try check(sends(0, "A") && !sends(1, "A") && sends(2, "B"), "identical idle frame only")
        try check(!sends(3, "B") && sends(6, "B"), "static heartbeat")
        try check(sends(7, "B", epoch: 4), "first frame after interruption")
        periodic.reserve(); periodic.release(feedbackAt: 8)
        try check(sends(9, "B", epoch: 4), "post-action baseline reset")
        try check(sends(10, "B", epoch: 4, reduce: false), "AV input not suppressed")
        var gate = FrameGate()
        let ticket = gate.ticket(at: 0) ?? -1
        gate.reserve()
        try check(gate.ticket(at: 1) == nil, "reserved frame")
        gate.release(feedbackAt: 1)
        try check(gate.ticket(at: 1.9) == nil && !gate.commit(ticket, at: 2), "old capture after feedback")
        let croppedRun = PageRun(goal: "框选操作", call: "page", response: nil, time: 0)
        try check(croppedRun.limit == 8 && croppedRun.deadline == 90, "cropped run budget unchanged")
        var run = PageRun(goal: "打开计算器", call: "one", response: nil, time: 0, desktop: true)
        try check(run.limit == 16 && run.deadline == 150, "desktop task budget")
        try check(run.advance(observation: "unknown", frame: changed, spots: [], time: 1) == nil, "unverified app")
        guard let key = run.advance(observation: "focused", frame: changed, spots: [], time: 1),
              let step = PageStep(["index": 2, "key": key, "goal": run.goal]) else { throw CheckFailure(name: "verified app") }
        var paused = run
        guard let replacement = paused.pause(at: 1.2),
              let recovery = PageStep(["index": 2, "key": replacement, "goal": run.goal]) else { throw CheckFailure(name: "pause") }
        try check(!paused.consume(step, call: "old", response: nil, time: 2), "pause invalidates old key")
        try check(paused.consume(recovery, call: "recheck", response: nil, time: 2), "consume local recovery key")
        try check(paused.pause(at: run.deadline) == nil, "pause never extends deadline")
        try check(run.consume(step, call: "two", response: nil, time: 2), "consume focus key")
        try check(!run.consume(step, call: "three", response: nil, time: 2), "no replay")
        let fresh = Still(image: black, display: screen, taken: 3)
        try check(run.feedback("unchanged", posted: true, stable: true, actionable: true) == "uncertain", "stable effect unknown")
        try check(run.feedback("unknown", posted: true, stable: false, actionable: true) == "unknown", "do not plan on moving frames")
        try check(run.feedback("unknown", posted: false, stable: true, actionable: true) == "unknown", "not posted is not uncertain")
        try check(run.feedback("unknown", posted: true, stable: true, actionable: false) == "unknown", "failed focus not recoverable")
        try check(croppedRun.feedback("unchanged", posted: true, stable: true, actionable: true) == "unchanged", "page scope unchanged")
        var uncertainRun = run
        guard let nextKey = uncertainRun.advance(observation: "uncertain", frame: fresh, spots: [spot], time: 3),
              let third = PageStep(["index": 3, "goal": run.goal, "key": nextKey]) else { throw CheckFailure(name: "replan after dispatch") }
        try check(!uncertainRun.consume(third, call: "child", response: nil, time: 3, batchRoot: "missing"), "no orphan batch")
        try check(uncertainRun.consume(third, call: "retry-plan", response: nil, time: 3), "fresh decision after uncertainty")
        var backgroundRun = PageRun(goal: "查看控件", call: "background", response: "r0", time: 0, desktop: true)
        guard let bg = backgroundRun.advance(observation: "background", frame: changed, spots: [], time: 1),
              let second = PageStep(["index": 2, "key": bg, "goal": backgroundRun.goal]),
              backgroundRun.consume(second, call: "root", response: "r1", time: 2),
              let newKey = backgroundRun.advance(observation: "changed", frame: fresh, spots: [spot], time: 3),
              let child = PageStep(["index": 3, "key": newKey, "goal": backgroundRun.goal]) else { throw CheckFailure(name: "background batch") }
        try check(!backgroundRun.consume(child, call: "duplicate", response: "r1", time: 3), "no duplicate response")
        try check(backgroundRun.consume(child, call: "child", response: "r1", time: 3, batchRoot: "root"), "same plan, new job")
        var refreshRun = run
        try check(refreshRun.canRefresh, "consumed step can refresh")
        try check(refreshRun.advance(observation: "refreshed", frame: changed, spots: [], time: 3) == nil, "old frame cannot refresh")
        try check(refreshRun.advance(observation: "refreshed", frame: fresh, spots: [spot], time: 3) == nil, "refresh has no dispatch point")
        for i in 3...4 {
            let updated = Still(image: board, display: screen, taken: Double(i))
            guard let token = refreshRun.advance(observation: "refreshed", frame: updated, spots: [], time: Double(i)),
                  let next = PageStep(["index": i, "key": token, "goal": run.goal]) else { throw CheckFailure(name: "refresh key") }
            try check(!refreshRun.canRefresh && token != key, "new decision required")
            try check(refreshRun.consume(next, call: "follow-\(i)", response: nil, time: Double(i)), "consume refreshed key")
        }
        try check(!refreshRun.canRefresh, "two consecutive refreshes only")
        let latest = Still(image: black, display: screen, taken: 5)
        try check(refreshRun.advance(observation: "refreshed", frame: latest, spots: [], time: 5) == nil, "no refresh loop")
        try check(refreshRun.advance(observation: "changed", frame: latest, spots: [spot], time: 5) != nil, "progress after refresh")
        try check(run.consistent(fresh, spots: [spot], action: .click), "first pointer after switch")
        try check(!run.consistent(Still(image: board, display: screen, taken: 3), spots: [spot], action: .click), "changed target")
        try check(run.advance(observation: "entered", frame: fresh, spots: [], time: 3) == nil, "missing input point")
        try check(run.advance(observation: "navigated", frame: fresh, spots: [spot], time: 3) == nil, "navigation cannot have pointer")
        try check(run.advance(observation: "entered", frame: fresh, spots: [spot], time: 3) != nil, "verified field")
        try check(reference.agrees(with: reference, at: spot), "same uncompressed patch")
        try check(!reference.agrees(with: changed, at: spot), "different uncompressed patch")
        let b64 = try await Still.jpeg(board, detail: true)
        guard let bytes = Data(base64Encoded: b64), bytes.count <= 4_000_000,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw CheckFailure(name: "JPEG decode") }
        try check(decoded.width == board.width && decoded.height == board.height, "JPEG dimensions")
        let part: Packet = ["type": "text", "text": "查找"]
        let msg: Packet = ["role": "user", "content": [part]]
        let body = try JSONSerialization.data(withJSONObject: ["messages": [msg]])
        let uri = "data:image/jpeg;base64," + b64
        let attached = try Query.attach(uri, to: body)
        let object = try JSONSerialization.jsonObject(with: attached) as? Packet
        let messages = object?["messages"] as? [Packet]
        let parts = messages?.first?["content"] as? [Packet]
        let first = parts?.first?["image_url"] as? Packet
        try check(first?["url"] as? String == uri && parts?.count == 2, "same bytes and one prompt")
        try mustFail("duplicate image") { _ = try Query.attach(uri, to: attached) }
        try mustFail("non-data image") { _ = try Query.attach("not-a-data-uri", to: body) }
    }
    @MainActor static func pcm() throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1),
              let input = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 4800),
              let samples = buffer.floatChannelData?[0] else { throw CheckFailure(name: "PCM allocation") }
        let decoded = try VoiceIO.decode(Data([0, 128, 0, 0, 255, 127]), format: format)
        guard let output = decoded.floatChannelData?[0] else { throw CheckFailure(name: "PCM float") }
        try check(decoded.frameLength == 3 && output[0] == -1 && output[1] == 0 && output[2] > 0.999, "PCM16 LE")
        try mustFail("odd byte count") { _ = try VoiceIO.decode(Data([1]), format: format) }
        try mustFail("empty audio") { _ = try VoiceIO.decode(Data(), format: format) }
        let converter = try MicConverter(from: input)
        buffer.frameLength = 4800
        for i in 0..<4800 { samples[i] = 0.2 * sin(Float(i) * 0.05) }
        var frames = 0
        for _ in 0..<4 {
            if let (raw, level) = try converter.encode(buffer), let data = Data(base64Encoded: raw) {
                try check(data.count % 2 == 0 && level > 0 && level <= 1, "simulated microphone")
                frames += data.count / 2
            }
        }
        try check((6000...6500).contains(frames), "48k to 16k resampling")
    }
    @MainActor static func main() async {
        signal(SIGPIPE, SIG_IGN)
        do {
            guard CommandLine.arguments.count == 2 else { throw CheckFailure(name: "build directory argument") }
            let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            var replies = AnswerLog()
            let long = String(repeating: "段落\n", count: 301)
            replies.append(1, long); replies.append(1, " 结尾")
            guard replies.entries.first?.text == long + " 结尾" else { throw CheckFailure(name: "caption assembly") }
            for id in 2...51 { replies.append(id, "回答") }
            replies.append(1, "迟到")
            guard replies.entries.count == 50, replies.entries.first?.id == 2, replies.entries.last?.text == "回答" else { throw CheckFailure(name: "caption retention") }
            try coordinates()
            try cliAndSettings()
            try cancellations()
            try activityChecks()
            try await images()
            try pcm()
            // End to end: generated JPEG -> isolated Python child -> simulated
            // coordinates -> JSONL on stdout -> tools/score.py in dev.sh.
            let result = await Bench.run(["demo"], buildDirectory: dir)
            exit(result)
        } catch {
            let code = (error as? CheckFailure)?.name ?? (error as? Problem)?.code ?? "internal"
            try? FileHandle.standardError.write(contentsOf: Data("Mac 离线自检失败：\(code)\n".utf8))
            exit(1)
        }
    }
}
