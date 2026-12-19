import Foundation

/// Silent local acceptance trace for supervised field tests.
/// Appends JSON lines to ~/Library/Logs/Qura/trace.jsonl. Records user actions,
/// model events and local state names only; never keys, audio or screenshots.
enum Trace {
    private static let queue = DispatchQueue(label: "dev.qura.trace", qos: .utility)
    private static let url: URL? = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Qura", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("trace.jsonl")
    }()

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
    static func log(_ event: String, _ fields: [String: Any] = [:]) {
        guard enabled else { return }
        var body: [String: Any] = ["ts": Date().timeIntervalSince1970, "event": event]
        for (key, value) in fields { body[key] = value }
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return }
        let line = data + Data([0x0A])
        queue.async {
            guard let url = url else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
            } else {
                try? line.write(to: url)
            }
        }
    }
}
