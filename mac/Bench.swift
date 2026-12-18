import Foundation

/// The CLI runs in the same signed executable, without a second Keychain identity.
/// Only an exact, explicit --online command may look up a key or start a request.
struct LabPlan {
    let mode: String
    let suite: Bool
    var simulated: Bool { mode == "demo" }
    var compare: Bool { simulated || mode == "compare" }

    init?(_ args: [String]) {
        guard let command = args.first else { return nil }
        mode = command
        if args == ["demo"] { suite = true; return }
        if args == ["models", "--online"] { suite = false; return }
        guard ["holo", "qwen", "compare"].contains(command) else { return nil }
        if args == [command, "--online"] { suite = false; return }
        if args == [command, "--suite", "--online"] { suite = true; return }
        return nil
    }
}

/// Single outstanding round-trip, with the same Python flags and JSON-lines
/// transport as the desktop. Also used by the native offline checks.
@MainActor final class LabBridge {
    private let pipe = CorePipe()
    private var waiting: CheckedContinuation<Packet, Error>?
    private var timeout: Task<Void, Never>?
    private var failed = false
    private let epoch = 71

    private func resolve(_ result: Result<Packet, Error>) {
        timeout?.cancel(); timeout = nil
        let waiter = waiting
        waiting = nil
        if case .failure = result { failed = true }
        waiter?.resume(with: result)
    }

    private func next(_ action: () throws -> Void) async throws -> Packet {
        guard !failed, waiting == nil else { throw Problem("core") }
        return try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Packet, Error>) in
            waiting = waiter
            timeout = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 6_000_000_000) } catch { return }
                self?.resolve(.failure(Problem("timeout")))
            }
            do { try action() } catch { resolve(.failure(Problem("core"))) }
        }
    }
    func start(buildDirectory: URL? = nil) async throws {
        pipe.receive = { [weak self] packet in self?.resolve(.success(packet)) }
        pipe.ended = { [weak self] code in self?.resolve(.failure(Problem(code))) }
        let first = try await next { try self.pipe.start(buildDirectory: buildDirectory) }
        guard first["type"] as? String == "ready", first["version"] as? Int == 1 else { throw Problem("protocol") }
    }
    func send(_ packet: Packet) { pipe.send(packet, epoch: epoch) }
    func exchange(_ packet: Packet, expecting type: String) async throws -> Packet {
        let result = try await next { self.send(packet) }
        guard result["type"] as? String == type, result["epoch"] as? Int == epoch else { throw Problem("protocol") }
        return result
    }
    func stop() {
        timeout?.cancel(); timeout = nil
        pipe.stop()
    }
}

@MainActor enum Bench {
    private static func log(_ value: String) {
        try? FileHandle.standardError.write(contentsOf: Data((value + "\n").utf8))
    }

    static func run(_ args: [String], buildDirectory: URL? = nil) async -> Int32 {
        guard let plan = LabPlan(args), buildDirectory == nil || plan.simulated else {
            log("命令无效。离线：bash dev.sh lab demo。在线选项见 bash dev.sh help。")
            return 2
        }
        do {
            if plan.mode == "models" {
                log("仅查询 H Models 目录，不提供图片、音频或推理任务。目录状态不等于账户付费权限。")
                let summary = try await Query.catalog()
                print(summary)
                return 0
            }
            var prefs = plan.simulated ? Preferences() : Preferences.load()
            prefs.allowClick = false
            prefs.primary = plan.mode == "qwen" ? "qwen" : "holo"
            let models = plan.compare ? [prefs.holo, prefs.qwen] : [prefs.primaryModel]
            let cases = Array(LabBoard.cases.prefix(plan.suite ? LabBoard.cases.count : 1))
            if plan.simulated { log("离线演练 · 合成界面和模拟坐标，不表示模型能力。") }
            else {
                log("合成图 · \(models.joined(separator: " / ")) · 最多 \(cases.count * models.count) 次推理，可能计费。")
                if models.contains(prefs.qwen) { log("Qwen VL 使用标准请求参数，可能产生图片用量。") }
            }
            let pipe = LabBridge()
            defer { pipe.stop() }
            try await pipe.start(buildDirectory: buildDirectory)
            pipe.send(prefs.packet)
            let image = try LabBoard.image()
            let base64 = try await Still.jpeg(image, detail: true)
            let uri = "data:image/jpeg;base64," + base64
            var invalid = false
            for sample in cases {
                let request = Probe(target: sample.target, compare: plan.compare, click: false)
                let capture = try await pipe.exchange(request.packet, expecting: "capture")
                guard capture["origin"] as? String == "manual", capture["click"] as? Bool == false,
                      capture["target"] as? String == sample.target, let id = capture["id"] as? String,
                      let tasks = capture["requests"] as? [Packet], tasks.count == models.count,
                      tasks.compactMap({ $0["model"] as? String }) == models else { throw Problem("protocol") }
                let replies: [GroundReply]
                if plan.simulated {
                    for task in tasks {
                        _ = try Query.attach(uri, to: JSONSerialization.data(withJSONObject: task))
                    }
                    let (x, y) = sample.simulatedPoint
                    replies = models.map { GroundReply(model: $0, ms: 0, text: "{\"x\":\(x),\"y\":\(y)}", reason: "stop", code: nil) }
                } else {
                    // Validate all required credentials before sending either half of a pair.
                    let queries = try tasks.map { try Query($0, prefs: prefs) }
                    replies = await Query.batch(queries, jpegURL: uri)
                }
                let input: Packet = ["type": "answers", "id": id, "entries": replies.map { $0.packet }]
                let result = try await pipe.exchange(input, expecting: "points")
                guard result["id"] as? String == id, result["click"] as? Bool == false,
                      result["target"] as? String == sample.target,
                      let rows = result["rows"] as? [Packet], rows.count == models.count,
                      rows.compactMap({ $0["model"] as? String }) == models else { throw Problem("protocol") }
                pipe.send(["type": "finish", "id": id, "status": "preview_only"])
                try emit(sample, rows: rows, simulated: plan.simulated, total: cases.count)
                if rows.contains(where: { row in
                    guard let code = row["code"] as? String else { return false }
                    return code != "not_found"
                }) { invalid = true }
                // Do not burn the rest of the suite on auth, quota or transport errors.
                if let code = replies.compactMap({ $0.code }).first(where: { $0 != "bad_point" && $0 != "incomplete" }) {
                    log("已停止后续样例：\(Problem(code).label)（\(code)），不自动重试。")
                    return 3
                }
            }
            // A geometrical miss is a measurement, not a failed API call.
            return invalid ? 4 : 0
        } catch {
            let code = problemCode(error)
            if code == "capture" || code == "oversize" {
                log("合成图绘制或编码失败（\(code)），此实验不需要录屏权限。")
            } else if plan.simulated {
                log("离线演练未完成（\(code)）。请先运行 bash dev.sh test。")
            } else {
                log("未完成：\(Problem(code).label)（\(code)）。未自动重试。")
            }
            return 1
        }
    }

    /// Narrow, auditable output: no target text, prompt, API response, URL or JPEG.
    private static func emit(_ sample: LabCase, rows: [Packet], simulated: Bool, total: Int) throws {
        let safe = try rows.map { row -> Packet in
            guard let model = row["model"] as? String, let ms = row["ms"] as? Int, ms >= 0 else { throw Problem("protocol") }
            var item: Packet = ["model": model, "ms": ms]
            if let point = Spot(row: row) {
                item["x"] = point.x; item["y"] = point.y
            } else if let code = row["code"] as? String,
                      code.range(of: #"\A(?:http[0-9]{3}|not_found|bad_point|incomplete|unavailable|protocol|network|timeout)\z"#, options: .regularExpression) != nil {
                item["code"] = code
            } else { throw Problem("protocol") }
            return item
        }
        var record: Packet = ["kind": simulated ? "simulated" : "synthetic", "case": sample.id,
                              "total": total, "size": [LabBoard.width, LabBoard.height], "box": NSNull(), "rows": safe]
        if let r = sample.box { record["box"] = [Int(r.minX), Int(r.minY), Int(r.maxX), Int(r.maxY)] }
        var bytes = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
        bytes.append(10)
        try FileHandle.standardOutput.write(contentsOf: bytes)
    }
}
