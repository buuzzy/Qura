import Foundation

/// A private, bounded stream rather than a localhost control port. The core has no
/// Keychain access through this protocol and returns descriptions, never OS events.
@MainActor final class CorePipe {
    private var process: Process?
    private var input: FileHandle?
    private let writer = DispatchQueue(label: "dev.qura.cmd", qos: .userInitiated)
    private let reader = DispatchQueue(label: "dev.qura.events", qos: .userInitiated)
    private var outstanding = 0
    private var pressureSince: Date?
    private var incarnation = 0
    var receive: (Packet) -> Void = { _ in }
    var ended: (String) -> Void = { _ in }

    func start(buildDirectory: URL? = nil) throws {
        stop()
        let stamp = incarnation
        let dir = buildDirectory ?? Bundle.main.bundleURL.deletingLastPathComponent()
        let file = dir.deletingLastPathComponent().appendingPathComponent("core/engine.py")
        let pythonFile = buildDirectory == nil ? "python-path" : "test-python-path"
        guard let python = try? String(contentsOf: dir.appendingPathComponent(pythonFile), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              python.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: python),
              FileManager.default.isReadableFile(atPath: file.path) else { throw Problem("core") }
        let child = Process(), stdinPipe = Pipe(), stdoutPipe = Pipe()
        child.executableURL = URL(fileURLWithPath: python)
        child.arguments = ["-B", "-I", "-S", "-u", file.path]
        var environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
        // Full diagnostics: the core writes its own untruncated model records
        // next to the host's, in the same session directory.
        if let session = Trace.session { environment["QURA_DIAG_DIR"] = session.path }
        child.environment = environment
        child.standardInput = stdinPipe
        child.standardOutput = stdoutPipe
        child.standardError = FileHandle.nullDevice
        try child.run()
        process = child
        input = stdinPipe.fileHandleForWriting
        let stream = stdoutPipe.fileHandleForReading
        reader.async { [weak self] in
            defer { try? stream.close() }
            var pending = Data()
            while true {
                let chunk = stream.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                if pending.count > 5 * 1024 * 1024 { break }
                var failed = false
                while let i = pending.firstIndex(of: 10) {
                    let line = pending[..<i]
                    guard let msg = try? JSONSerialization.jsonObject(with: Data(line)) as? Packet else {
                        failed = true; break
                    }
                    pending.removeSubrange(...i)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.incarnation == stamp else { return }
                        self.receive(msg)
                    }
                }
                if failed { break }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.incarnation == stamp else { return }
                self.stop()
                self.ended("core")
            }
        }
    }

    func send(_ packet: Packet, epoch: Int) {
        guard let input, process?.isRunning == true else { return }
        // A live session moves ~70 packets/s through this pipe (mic taps,
        // streamed model audio/captions, screen frames). A short queue while
        // the core drains is normal: a fixed 24-packet cliff killed healthy
        // sessions the moment the model spoke. Shed continuous media first
        // and only treat sustained backpressure as an overload.
        let kind = packet["type"] as? String ?? ""
        if kind == "mic" || kind == "frame" {
            if outstanding >= 24 { return }
        } else if outstanding >= 32 {
            let now = Date()
            let since = pressureSince ?? now
            pressureSince = since
            if outstanding >= 256 || now.timeIntervalSince(since) > 4 {
                Trace.log("core.overload", ["outstanding": outstanding, "kind": kind,
                                            "seconds": now.timeIntervalSince(since)])
                stop(); ended("overload"); return
            }
        }
        let stamp = incarnation
        outstanding += 1
        writer.async { [weak self] in
            var msg = packet
            msg["epoch"] = epoch
            do {
                var bytes = try JSONSerialization.data(withJSONObject: msg, options: [.withoutEscapingSlashes])
                bytes.append(10)
                try input.write(contentsOf: bytes)
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.incarnation == stamp else { return }
                    self.stop(); self.ended("core")
                }
                return
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.incarnation == stamp else { return }
                self.outstanding -= 1
                if self.outstanding < 32 { self.pressureSince = nil }
            }
        }
    }

    func stop() {
        incarnation &+= 1
        outstanding = 0
        pressureSince = nil
        let old = input
        input = nil
        writer.async { try? old?.close() }
        if let p = process, p.isRunning { p.terminate() }
        process = nil
    }
}
