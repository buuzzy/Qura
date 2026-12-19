import Foundation

private final class SameOriginOnly: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private func privateSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: config, delegate: SameOriginOnly(), delegateQueue: nil)
}

/// Connection and key have the same lifetime. Never reuse a preset key or
/// follow a redirect from a user-selected Chat Completions endpoint.
struct ChatConnection {
    static let requestTimeout: TimeInterval = 30
    let endpoint: URL
    let model: String
    let desktop: Bool
    fileprivate let key: String
    let vision: Bool

    init(base: String, model: String, key: String, desktop: Bool, vision: Bool = false) throws {
        self.vision = desktop && vision
        guard Preferences.validModel(model), base.utf8.count <= 1024,
              base.range(of: #"\Ahttps?://[a-zA-Z0-9.\-]+(?::[0-9]{1,5})?(?:/[a-zA-Z0-9._~-]+)*/?\z"#, options: .regularExpression) != nil,
              let parts = URLComponents(string: base), let host = parts.host, !host.isEmpty,
              parts.scheme == "https" || host == "127.0.0.1" || host == "localhost",
              (1...65535).contains(parts.port ?? 443),
              !parts.path.components(separatedBy: "/").contains(where: { [".", ".."].contains($0) }),
              !parts.path.hasSuffix("/chat/completions"), let root = parts.url else { throw Problem("chatAddress") }
        self.key = try Secret.checked(key)
        self.endpoint = root.appendingPathComponent("chat").appendingPathComponent("completions")
        self.model = model; self.desktop = desktop
    }

    func request(_ body: Packet) throws -> URLRequest {
        guard body["model"] as? String == model, body["stream"] as? Bool == false,
              Set(body.keys).isSubset(of: ["model", "stream", "messages", "tools"]),
              desktop || body["tools"] == nil, let messages = body["messages"] as? [Packet],
              !messages.isEmpty, messages.count <= 10,
              messages.allSatisfy({ msg in
                  guard msg.count == 2, let role = msg["role"] as? String else { return false }
                  if msg["content"] is String { return true }
                  guard vision, role == "user", let parts = msg["content"] as? [Packet], parts.count == 2,
                        parts[0]["type"] as? String == "text", parts[0]["text"] is String,
                        parts[1]["type"] as? String == "image_url", let image = parts[1]["image_url"] as? [String: String],
                        let uri = image["url"], uri.hasPrefix("data:image/jpeg;base64,"), uri.utf8.count <= 248100 else { return false }
                  return true
              })
        else { throw Problem("protocol") }
        var req = URLRequest(url: endpoint, timeoutInterval: Self.requestTimeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !key.isEmpty { req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return req
    }

    func perform(_ body: Packet, id: String) async throws -> Packet {
        let req = try request(body)
        let session = privateSession()
        defer { session.invalidateAndCancel() }
        try Task.checkCancellation()
        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse, http.url == endpoint else { throw Problem("network") }
        var envelope: Packet = ["requestID": id, "status": http.statusCode]
        guard http.statusCode == 200 else { return envelope }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 512 * 1024 else { throw Problem("protocol") }
            data.append(byte)
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? Packet, let choices = obj["choices"] as? [Packet]
        else { throw Problem("protocol") }
        envelope["body"] = ["choices": choices]
        return envelope
    }
}

/// Explicit, in-memory destination for image requests. No preset or chat grant is inherited.
struct VisualConnection {
    enum Format: String, CaseIterable {
        case object, pair, structured
        var title: String {
            switch self {
            case .object: return "标准 JSON 对象 · x, y"
            case .pair: return "标准 JSON 数组 · [x, y]"
            case .structured: return "结构化输出 · structured_outputs"
            }
        }
    }
    let format: Format
    fileprivate let connection: ChatConnection
    init(base: String, model: String, key: String, format: Format) throws {
        connection = try ChatConnection(base: base, model: model, key: key, desktop: false)
        self.format = format
    }
    init?(chat: ChatConnection) {
        guard chat.vision else { return nil }
        self.connection = chat; self.format = .object
    }
    var model: String { connection.model }
    var title: String { "\(model) · \(connection.endpoint.absoluteString)" }
    var profile: [String: String] { ["model": model, "format": format.rawValue] }
}

/// Typed result crosses the task group; the main actor serializes only the
/// small, sanitized choice to the core. Never pass headers or the image back.
struct GroundReply: Sendable {
    let model: String
    let ms: Int
    let text: String?
    let reason: String?
    let code: String?
    var packet: Packet {
        var row: Packet = ["model": model, "ms": ms]
        if let text, let reason {
            let choice: Packet = ["message": ["content": text], "finish_reason": reason]
            row["body"] = ["choices": [choice]]
        } else { row["code"] = code ?? "bad_point" }
        return row
    }
}

struct Query: Sendable {
    let model: String
    private let endpoint: URL
    private let secret: String
    private let body: Data

    init(_ job: Packet, prefs: Preferences, visual: VisualConnection? = nil) throws {
        guard let name = job["model"] as? String else { throw Problem("protocol") }
        model = name
        body = try JSONSerialization.data(withJSONObject: job)
        // Select the user-approved route BEFORE considering any preset model name.
        if let visual {
            var fields: Set<String> = ["model", "messages", "temperature", "max_tokens"]
            if visual.format == .structured { fields.formUnion(["structured_outputs", "chat_template_kwargs"]) }
            guard name == visual.model, Set(job.keys) == fields else { throw Problem("protocol") }
            endpoint = visual.connection.endpoint
            secret = visual.connection.key
            return
        }
        let url: String
        if name == prefs.holo, Models.holo.contains(name) {
            url = "https://api.hcompany.ai/v1/chat/completions"
            secret = try Secret.holo.read()
        } else if name == prefs.qwen, Models.vl.contains(name) {
            url = "https://\(try prefs.aliyunHost(requireSpace: false))/compatible-mode/v1/chat/completions"
            secret = try Secret.ali.read()
        } else { throw Problem("protocol") }
        guard let address = URL(string: url) else { throw Problem("protocol") }
        endpoint = address
    }

    private static let session = privateSession()

    /// One encoded image for all models. An individual error remains a result.
    static func batch(_ queries: [Query], jpegURL: String) async -> [GroundReply] {
        // Drag endpoints use the SAME model and bytes. Keep their request order
        // even when the destination returns first; completion order is not identity.
        await withTaskGroup(of: (Int, GroundReply).self, returning: [GroundReply].self) { group in
            for (slot, query) in queries.enumerated() {
                group.addTask { (slot, await query.run(jpegURL: jpegURL)) }
            }
            var results: [(Int, GroundReply)] = []
            for await result in group { results.append(result) }
            return results.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
    }

    static func catalog() async throws -> String {
        guard let endpoint = URL(string: "https://api.hcompany.ai/v1/models") else { throw Problem("protocol") }
        var request = URLRequest(url: endpoint, timeoutInterval: 10)
        request.setValue("Bearer " + (try Secret.holo.read()), forHTTPHeaderField: "Authorization")
        try Task.checkCancellation()
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw Problem("network") }
        guard http.statusCode == 200 else { throw Problem("http\(http.statusCode)") }
        return try catalogSummary(data)
    }

    // Do not include provider descriptions, keys or raw HTTP bodies in diagnostics.
    static func catalogSummary(_ data: Data) throws -> String {
        guard data.count < 1024 * 1024, let obj = try? JSONSerialization.jsonObject(with: data) as? Packet,
              let models = obj["data"] as? [Packet] else { throw Problem("protocol") }
        return Models.holo.map { id -> String in
            guard let item = models.first(where: { $0["id"] as? String == id }) else { return "\(id) · 未列出" }
            let state: String
            if let active = item["is_active"] as? Bool, let ready = item["is_ready"] as? Bool {
                state = !active ? "未启用" : (ready ? "已就绪" : "暂未就绪")
            } else { state = "已列出，状态未知" }
            var text = "\(id) · \(state)"
            if let value = item["deprecation_date"] as? String, !value.isEmpty {
                let day = String(value.prefix(10))
                if day.range(of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z"#, options: .regularExpression) != nil {
                    text += " · 计划下线 \(day)"
                } else { text += " · 已标注下线计划" }
            }
            return text
        }.joined(separator: "\n")
    }

    // Not main-actor isolated: base64, JSON and HTTP should not block audio capture.
    func run(jpegURL: String) async -> GroundReply {
        let start = now()
        do {
            try Task.checkCancellation()
            // Qwen VL routinely answers in 6-13 s on a full-size screenshot;
            // keep the per-request timeout below the 16 s prediction age.
            var r = URLRequest(url: endpoint, timeoutInterval: 15)
            r.httpMethod = "POST"
            if !secret.isEmpty { r.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization") }
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try Self.attach(jpegURL, to: body)
            try Task.checkCancellation()
            let (data, response) = try await Self.session.data(for: r)
            guard let http = response as? HTTPURLResponse else { throw Problem("network") }
            guard http.statusCode == 200 else { throw Problem("http\(http.statusCode)") }
            guard data.count < 1024 * 1024,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? Packet,
                  let choice = (obj["choices"] as? [Packet])?.first,
                  let message = choice["message"] as? Packet, let text = message["content"] as? String,
                  text.utf8.count <= 4096 else { throw Problem("bad_point") }
            guard choice["finish_reason"] as? String == "stop" else { throw Problem("incomplete") }
            return GroundReply(model: model, ms: millis(start), text: text, reason: "stop", code: nil)
        } catch {
            return GroundReply(model: model, ms: millis(start), text: nil, reason: nil, code: problemCode(error))
        }
    }

    static func attach(_ jpegURL: String, to body: Data) throws -> Data {
        let prefix = "data:image/jpeg;base64,"
        guard jpegURL.hasPrefix(prefix), jpegURL.utf8.count > prefix.utf8.count,
              var payload = try JSONSerialization.jsonObject(with: body) as? Packet,
              var messages = payload["messages"] as? [Packet], messages.count == 1,
              messages[0]["role"] as? String == "user",
              var parts = messages[0]["content"] as? [Packet], parts.count == 1,
              parts[0]["type"] as? String == "text", let prompt = parts[0]["text"] as? String,
              !prompt.isEmpty, prompt.utf8.count <= 8192 else { throw Problem("protocol") }
        parts.insert(["type": "image_url", "image_url": ["url": jpegURL]], at: 0)
        messages[0]["content"] = parts
        payload["messages"] = messages
        return try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
    }
}

@MainActor final class LiveLink {
    private let session = privateSession()
    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var sender: Task<Void, Never>?
    // Keep the queue testable without constructing a URLSession or a socket.
    @MainActor struct Outbox {
        private var entries: [(text: String, microphone: Bool)] = []
        mutating func append(_ body: Packet) throws {
            let microphone = LiveLink.isInput(body)
            // Microphone frames arrive ~16/s. A momentarily slow socket must
            // shed audio frames rather than kill a live session; control
            // packets (setup, tool replies) keep a higher hard cap.
            if entries.count >= 20 {
                if microphone { return }
                guard entries.count < 64 else { throw Problem("overload") }
            }
            guard let bytes = try? JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes]),
                  let text = String(data: bytes, encoding: .utf8) else { throw Problem("overload") }
            entries.append((text: text, microphone: microphone))
        }
        mutating func take() -> String? {
            guard !entries.isEmpty else { return nil }
            return entries.removeFirst().text
        }
        mutating func discardBufferedNonAudio() { entries.removeAll { !$0.microphone } }
    }
    private var queue = Outbox()
    var receive: (Packet) -> Void = { _ in }
    var ended: (String) -> Void = { _ in }

    // Interrupt synchronously, without waiting for a JSON-lines round trip.
    // Final input transcripts can be delayed; they are NOT activity events.
    static func interrupts(_ packet: Packet) -> Bool {
        packet["type"] as? String == "input_audio_buffer.speech_started" ||
        (packet["serverContent"] as? Packet)?["interrupted"] as? Bool == true ||
        (packet["voiceActivity"] as? Packet)?["type"] as? String == "ACTIVITY_START"
    }

    static func cancelledResponse(_ packet: Packet) -> String? {
        guard packet["type"] as? String == "response.done" else { return nil }
        let response = packet["response"] as? Packet
        // Missing status is not a successful completion. Clear the matching
        // review immediately; the core will report the malformed envelope.
        if response?["status"] as? String == "completed" { return nil }
        return response?["id"] as? String ?? packet["response_id"] as? String
    }

    // A provider error may contain request details. Forward only a bounded
    // numeric code and never the raw error envelope, message or headers.
    static func corePayload(_ body: Packet) -> Packet {
        guard body["error"] != nil || body["type"] as? String == "error" else { return body }
        let raw = (body["error"] as? Packet)?["code"]
        let code = (raw as? String) ?? (raw as? NSNumber)?.stringValue ?? ""
        let supported = ["400", "401", "402", "403", "404", "429", "503"]
        return ["type": "error", "error": ["code": supported.contains(code) ? code : ""]]
    }

    static func isInput(_ body: Packet) -> Bool {
        // Only a standalone microphone packet may cross an interruption boundary.
        if let media = body["realtimeInput"] as? Packet {
            guard body.count == 1, media.count == 1, let audio = media["audio"] as? Packet,
                  audio.count == 2, audio["mimeType"] as? String == "audio/pcm;rate=16000",
                  let bytes = audio["data"] as? String else { return false }
            return !bytes.isEmpty
        }
        guard body.count == 2, body["type"] as? String == "input_audio_buffer.append",
              let bytes = body["audio"] as? String else { return false }
        return !bytes.isEmpty
    }

    // Already-sent packets cannot be recalled. Drop stale frames, replies and
    // continuations that are still waiting behind an in-flight WebSocket send.
    func discardBufferedNonAudio() {
        queue.discardBufferedNonAudio()
    }

    static func endpoint(_ p: Preferences) throws -> URLRequest {
        guard p.valid else { throw Problem("protocol") }
        if p.isGoogle {
            var url = URLComponents()
            url.scheme = "wss"; url.host = "generativelanguage.googleapis.com"
            url.path = "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
            url.queryItems = [URLQueryItem(name: "key", value: try Secret.google.read())]
            guard let target = url.url else { throw Problem("protocol") }
            return URLRequest(url: target)
        }
        let space = try p.aliyunHost(requireSpace: p.requiresWorkspace)
        var url = URLComponents()
        url.scheme = "wss"; url.host = space; url.path = "/api-ws/v1/realtime"
        url.queryItems = [URLQueryItem(name: "model", value: p.live)]
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let target = url.url else { throw Problem("space") }
        var req = URLRequest(url: target)
        req.setValue("Bearer " + (try Secret.ali.read()), forHTTPHeaderField: "Authorization")
        return req
    }

    func open(_ request: URLRequest) {
        close()
        let ws = session.webSocketTask(with: request)
        ws.maximumMessageSize = 3 * 1024 * 1024
        socket = ws
        ws.resume()
        reader = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let msg = try await ws.receive()
                    guard let self, self.socket === ws else { return }
                    let bytes: Data
                    switch msg {
                    case .string(let text): bytes = Data(text.utf8)
                    case .data(let binary): bytes = binary
                    @unknown default: throw Problem("protocol")
                    }
                    guard let obj = try? JSONSerialization.jsonObject(with: bytes) as? Packet else { throw Problem("protocol") }
                    self.receive(obj)
                }
            } catch { self?.failed(ws, error) }
        }
    }

    func send(_ obj: Packet) {
        guard let ws = socket else { return }
        do { try queue.append(obj) } catch { failed(ws, error); return }
        guard sender == nil else { return }
        sender = Task { [weak self] in
            guard let self else { return }
            do {
                while self.socket === ws, !Task.isCancelled, let next = self.queue.take() {
                    try await ws.send(.string(next))
                }
                if self.socket === ws { self.sender = nil }
            } catch { self.failed(ws, error) }
        }
    }

    private func failed(_ ws: URLSessionWebSocketTask, _ error: Error) {
        guard socket === ws else { return }
        let status = (ws.response as? HTTPURLResponse)?.statusCode ?? 0
        close()
        // Do not print errors or URLs. A Gemini handshake URL contains a secret.
        ended(status >= 400 ? "http\(status)" : problemCode(error))
    }

    func close() {
        let old = socket
        socket = nil
        old?.cancel(with: .normalClosure, reason: nil)
        reader?.cancel(); reader = nil
        sender?.cancel(); sender = nil
        queue = Outbox()
    }
}
