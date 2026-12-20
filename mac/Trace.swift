import Foundation

/// Silent local acceptance trace for supervised field tests.
/// Appends JSON lines to ~/Library/Logs/Qura/trace.jsonl. Records user actions,
/// model events and local state names only; never keys, audio or screenshots.
///
/// Full diagnostics is a separate, explicitly enabled mode for debugging a
/// failed run: it keeps untruncated fields, the model's own text and the
/// screenshots both sides looked at, in one directory per launch.
enum Trace {
    private static let queue = DispatchQueue(label: "dev.qura.trace", qos: .utility)
    private static let root: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Qura", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    private static let url: URL? = root.appendingPathComponent("trace.jsonl")
    private static let marker: URL = root.appendingPathComponent("diagnostics.on")

    // Diagnostics are opt-in for this launch only, independent of the user's timeline.
    private static let lock = NSLock()
    // Acceptance builds (the Qura.app bundle) record by default; offline
    // checks run as a bare executable with no bundle and stay opt-in.
    // QURA_TRACE=0/1 overrides either way.
    private static var recording: Bool = {
        if let flag = ProcessInfo.processInfo.environment["QURA_TRACE"] { return flag == "1" }
        return Bundle.main.bundleIdentifier != nil
    }()
    static var enabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return recording }
        set { lock.lock(); defer { lock.unlock() }; recording = newValue }
    }

    /// Full diagnostics for one launch. Opt in with QURA_DIAG=1, or leave the
    /// diagnostics.on marker file in place so an ordinary launch by the user
    /// records without any environment setup. Never on for offline checks.
    static let full: Bool = {
        guard Bundle.main.bundleIdentifier != nil else { return false }
        if let flag = ProcessInfo.processInfo.environment["QURA_DIAG"] { return flag == "1" }
        return FileManager.default.fileExists(atPath: marker.path)
    }()

    /// One directory per launch: trace.jsonl plus the shots the run looked at.
    static let session: URL? = {
        guard full else { return nil }
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        stamp.locale = Locale(identifier: "en_US_POSIX")
        let dir = root.appendingPathComponent("sessions/\(stamp.string(from: Date()))", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("shots", isDirectory: true),
                                                 withIntermediateDirectories: true)
        return dir
    }()

    private static var shots = 0

    private static func write(_ event: String, _ fields: [String: Any], to target: URL) {
        var body: [String: Any] = ["ts": Date().timeIntervalSince1970, "event": event]
        for (key, value) in fields { body[key] = value }
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return }
        let line = data + Data([0x0A])
        queue.async {
            if let handle = try? FileHandle(forWritingTo: target) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
            } else {
                try? line.write(to: target)
            }
        }
    }

    static func log(_ event: String, _ fields: [String: Any] = [:]) {
        guard enabled else { return }
        if let url { write(event, fields, to: url) }
        // The session file keeps the same order, so a summary line and its
        // untruncated detail stay next to each other when reading a failure.
        if let session { write(event, fields, to: session.appendingPathComponent("trace.jsonl")) }
    }

    /// Untruncated record for the diagnostics session. A no-op unless full.
    static func detail(_ event: String, _ fields: [String: Any] = [:]) {
        guard full, let session else { return }
        write(event, fields, to: session.appendingPathComponent("trace.jsonl"))
    }

    /// Save a JPEG that the model or the host actually looked at. Returns the
    /// path relative to the session directory, or nil when diagnostics are off.
    @discardableResult
    static func shot(_ base64: String, _ label: String) -> String? {
        guard full, let session, let data = Data(base64Encoded: base64) else { return nil }
        lock.lock(); shots += 1; let index = shots; lock.unlock()
        let safe = String(label.unicodeScalars.map { scalar in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : "-"
        })
        let relative = "shots/" + String(format: "%04d-", index) + String(safe.prefix(40)) + ".jpg"
        let file = session.appendingPathComponent(relative)
        queue.async { try? data.write(to: file) }
        return relative
    }

    /// Environment a session started with, so a log can be read on its own.
    static func begin(_ fields: [String: Any]) {
        guard full, let session else { return }
        var body = fields
        body["started"] = Date().timeIntervalSince1970
        body["system"] = ProcessInfo.processInfo.operatingSystemVersionString
        body["pid"] = ProcessInfo.processInfo.processIdentifier
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .prettyPrinted])
        else { return }
        queue.async { try? data.write(to: session.appendingPathComponent("session.json")) }
    }
}
