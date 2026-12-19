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
        let map = layout(1512, 982)
        let dock = DisplayMap(id: map.id, quartz: map.quartz, cocoa: map.cocoa,
                              visible: map.visible.insetBy(dx: 0, dy: 30), scale: map.scale)
        try check(map != dock && map.sameGeometry(as: dock), "Dock does not move display pixels")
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
    static func cliAndSettings() throws {
        for args in [["demo"], ["models", "--online"], ["holo", "--online"],
                     ["qwen", "--suite", "--online"], ["compare", "--online"]] {
            try check(LabPlan(args) != nil, "lab allow")
        }
        let unsafe: [[String]] = [[], ["holo"], ["demo", "--online"], ["compare", "--suite"],
                                  ["models", "--suite", "--online"], ["qwen", "--online", "--online"]]
        for args in unsafe { try check(LabPlan(args) == nil, "lab reject") }
        var p = Preferences()
        try check(p.valid && !p.allowClick && p.primaryModel == Models.holo[0], "defaults")
        try check(Set(p.packet.keys) == Set(["type", "primary", "holo", "qwen"]), "core config")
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
        try check(AppScope.simpleButton("AXButton", "返回", "返回按钮"), "navigation")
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
        for text in ["", "a\nb", "a\u{202E}b", "密码", "ＰＡＳＳＷＯＲＤ", "123456", "a@b.cn", String(repeating: "界", count: 121)] {
            try check(!FieldEntry.accepts(text), "reject sensitive or multiline input")
        }
        try check(FieldEntry.permits(role: "AXTextField", subrole: "AXSearchField", labels: "搜索", search: true), "search role")
        try check(!FieldEntry.permits(role: "AXTextField", subrole: "AXSecureTextField", labels: "标题", search: false), "secure field")
        try check(!FieldEntry.permits(role: "AXTextField", subrole: "", labels: "地址栏", search: false), "address field")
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
        var gate = FrameGate()
        let ticket = gate.ticket(at: 0) ?? -1
        gate.reserve()
        try check(gate.ticket(at: 1) == nil, "reserved frame")
        gate.release(feedbackAt: 1)
        try check(gate.ticket(at: 1.9) == nil && !gate.commit(ticket, at: 2), "old capture after feedback")
        var run = PageRun(goal: "打开计算器", call: "one", response: nil, time: 0)
        try check(run.advance(observation: "unknown", frame: changed, spots: [], time: 1) == nil, "unverified app")
        guard let key = run.advance(observation: "focused", frame: changed, spots: [], time: 1),
              let step = PageStep(["index": 2, "key": key, "goal": run.goal]) else { throw CheckFailure(name: "verified app") }
        try check(run.consume(step, call: "two", response: nil, time: 2), "consume focus key")
        try check(!run.consume(step, call: "three", response: nil, time: 2), "no replay")
        let fresh = Still(image: black, display: screen, taken: 3)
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
