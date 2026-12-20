import AVFoundation
import Foundation

/// One converter for the lifetime of one tap. Its state is only touched on the
/// tap callback thread, not on the UI actor or a queue receiving reused buffers.
final class MicConverter {
    private let converter: AVAudioConverter
    private let dest: AVAudioFormat
    private let ratio: Double

    init(from input: AVAudioFormat) throws {
        guard input.sampleRate > 0, input.channelCount > 0,
              let out = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                      channels: 1, interleaved: false),
              let c = AVAudioConverter(from: input, to: out) else { throw Problem("microphone") }
        converter = c
        dest = out
        ratio = 16_000 / input.sampleRate
    }
    func encode(_ buffer: AVAudioPCMBuffer) throws -> (String, CGFloat)? {
        guard buffer.frameLength > 0 else { return nil }
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio) + 128)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: dest, frameCapacity: capacity) else {
            throw Problem("microphone")
        }
        var given = false
        var err: NSError?
        let status = converter.convert(to: pcm, error: &err) { _, state in
            if given { state.pointee = .noDataNow; return nil }
            given = true; state.pointee = .haveData
            return buffer
        }
        guard status != .error, err == nil, let samples = pcm.int16ChannelData?[0] else {
            throw Problem("microphone")
        }
        let count = Int(pcm.frameLength)
        if count == 0 { return nil }
        var peak = 0
        for i in stride(from: 0, to: count, by: 4) { peak = max(peak, abs(Int(samples[i]))) }
        let encoded = Data(bytes: samples, count: count * 2).base64EncodedString()
        return (encoded, min(1, CGFloat(peak) / 9_000))
    }
    func install(on node: AVAudioInputNode, format: AVAudioFormat,
                 deliver: @escaping @MainActor (String?, CGFloat) -> Void) {
        let frames = AVAudioFrameCount(max(256, format.sampleRate * 0.06))
        node.installTap(onBus: 0, bufferSize: frames, format: format) { [self] buffer, _ in
            do {
                if let (base64, peak) = try encode(buffer) {
                    DispatchQueue.main.async { deliver(base64, peak) }
                }
            } catch { DispatchQueue.main.async { deliver(nil, 0) } }
        }
    }
}

@MainActor final class VoiceIO {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var format: AVAudioFormat?
    private var observer: NSObjectProtocol?
    private var outputVersion = 0
    private var scheduled = 0
    private var openedAt = Date.distantPast
    var onInput: (String, CGFloat) -> Void = { _, _ in }
    var failed: (String) -> Void = { _ in }

    static func requestPermission() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return
        case .notDetermined:
            if await AVCaptureDevice.requestAccess(for: .audio) { return }
        default: break
        }
        throw Problem("microphone")
    }
    func start() throws {
        stop()
        // On built-in speakers the microphone picks up Qura's own voice.
        // Without voice processing the server VAD hears Qura as the user,
        // interrupts the reply mid-sentence and answers the echo instead.
        // Prefer Apple's acoustic echo cancellation; fall back to the raw input
        // if the audio device refuses voice processing.
        do {
            try open(voiceProcessing: true)
        } catch {
            Trace.log("audio.vp_failed", ["error": "\(error)"])
            stop()
            try open(voiceProcessing: false)
        }
    }
    private func open(voiceProcessing: Bool) throws {
        let audio = AVAudioEngine(), output = AVAudioPlayerNode()
        let input = audio.inputNode
        var saved: AVAudioFormat?
        if voiceProcessing {
            do { try input.setVoiceProcessingEnabled(true) } catch { throw Problem("microphone") }
            // Save the negotiated output format before attaching/connecting the
            // 24 kHz player. Otherwise AVAudioEngine rewrites the output client
            // format (e.g. to 44.1 kHz) while voice processing stays at 48 kHz,
            // and kAUInitialize fails with -10875.
            let outIn = audio.outputNode.inputFormat(forBus: 0)
            if outIn.sampleRate > 0, outIn.channelCount > 0 { saved = outIn }
        }
        let source = input.outputFormat(forBus: 0)
        // With voice processing the input node exposes a multi-channel internal
        // format (5-7 ch). Downmixing it through AVAudioConverter yields no
        // usable speech; tap the negotiated rate as mono instead.
        let tap: AVAudioFormat
        if voiceProcessing, let mono = AVAudioFormat(standardFormatWithSampleRate: source.sampleRate, channels: 1) {
            tap = mono
        } else {
            tap = source
        }
        let converter = try MicConverter(from: tap)
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1) else {
            throw Problem("output")
        }
        let mixer = audio.mainMixerNode
        if let saved { audio.connect(mixer, to: audio.outputNode, format: saved) }
        audio.attach(output)
        audio.connect(output, to: mixer, format: fmt)
        converter.install(on: input, format: tap) { [weak self, weak audio] data, level in
            guard let self, let audio, self.engine === audio else { return }
            if let data { self.onInput(data, level) } else { self.failed("microphone") }
        }
        engine = audio; player = output; format = fmt
        audio.prepare()
        do { try audio.start() } catch {
            Trace.log("audio.start_failed", ["vp": voiceProcessing, "error": "\(error)"])
            stop()
            throw Problem("microphone")
        }
        Trace.log("audio.open", ["vp": voiceProcessing, "rate": source.sampleRate,
                                  "channels": source.channelCount, "tap": tap.channelCount])
        openedAt = Date()
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                object: audio, queue: .main) { [weak self, weak audio] _ in
            DispatchQueue.main.async {
                guard let self, let audio, self.engine === audio else { return }
                let age = Date().timeIntervalSince(self.openedAt)
                Trace.log("audio.config_change", ["running": audio.isRunning, "age": age])
                // Voice processing renegotiates the route right after start and
                // posts this notification even though the device is usable.
                if audio.isRunning { return }
                if age < 2.5 {
                    // Give the voice-processing route time to settle, then
                    // restart the engine if it really stopped.
                    Task { @MainActor [weak self, weak audio] in
                        try? await Task.sleep(nanoseconds: 2_500_000_000)
                        guard let self, let audio, self.engine === audio else { return }
                        if audio.isRunning { return }
                        do {
                            try audio.start()
                            Trace.log("audio.config_restarted", [:])
                        } catch {
                            Trace.log("audio.config_restart_failed", ["error": "\(error)"])
                            self.failed("output")
                        }
                    }
                    return
                }
                Trace.log("audio.device_lost", [:])
                self.failed("output")
            }
        }
    }

    static func decode(_ data: Data, format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard data.count > 0, data.count <= 24_000 * 2 * 12, data.count % 2 == 0 else {
            throw Problem("output")
        }
        let frames = data.count / 2
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let samples = pcm.floatChannelData?[0] else { throw Problem("output") }
        pcm.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for i in 0..<frames {
                let value = bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                samples[i] = Float(Int16(littleEndian: value)) / 32768
            }
        }
        return pcm
    }
    /// Restart an engine stopped by a route change. Voice processing renegotiates
    /// the route right after start, so playback can arrive while the engine is
    /// still down; the caller degrades to silent instead of ending the session.
    @discardableResult func revive() -> Bool {
        guard let engine else { return false }
        if engine.isRunning { return true }
        do {
            try engine.start()
            Trace.log("audio.revived", [:])
            return true
        } catch {
            Trace.log("audio.revive_failed", ["error": "\(error)"])
            return false
        }
    }
    func play(_ base64: String) throws {
        guard let player, let format, let data = Data(base64Encoded: base64) else { throw Problem("output") }
        if engine?.isRunning != true, !revive() { throw Problem("output") }
        let buffer = try Self.decode(data, format: format)
        let n = Int(buffer.frameLength), version = outputVersion
        // Gemini can deliver a long reply faster than real time; allow two
        // minutes of queued speech before treating the stream as runaway.
        guard n + scheduled <= 24_000 * 120 else {
            Trace.log("audio.overload", ["queued": scheduled, "n": n])
            throw Problem("overload")
        }
        scheduled += n
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, version == self.outputVersion else { return }
                self.scheduled -= n
            }
        }
        if !player.isPlaying { player.play() }
    }
    func interrupt() {
        if scheduled > 0 { Trace.log("audio.interrupt", ["queued": scheduled]) }
        outputVersion &+= 1
        scheduled = 0
        player?.stop()
    }
    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        interrupt()
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil; player = nil; format = nil
    }
}
