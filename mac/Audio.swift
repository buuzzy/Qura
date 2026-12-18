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
        let audio = AVAudioEngine(), output = AVAudioPlayerNode()
        let input = audio.inputNode
        let source = input.outputFormat(forBus: 0)
        let converter = try MicConverter(from: source)
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1) else {
            throw Problem("output")
        }
        audio.attach(output)
        audio.connect(output, to: audio.mainMixerNode, format: fmt)
        converter.install(on: input, format: source) { [weak self, weak audio] data, level in
            guard let self, let audio, self.engine === audio else { return }
            if let data { self.onInput(data, level) } else { self.failed("microphone") }
        }
        engine = audio; player = output; format = fmt
        audio.prepare()
        do { try audio.start() } catch { stop(); throw Problem("microphone") }
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                object: audio, queue: .main) { [weak self, weak audio] _ in
            DispatchQueue.main.async {
                guard let self, let audio, self.engine === audio else { return }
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
    func play(_ base64: String) throws {
        guard let player, let format, engine?.isRunning == true,
              let data = Data(base64Encoded: base64) else { throw Problem("output") }
        let buffer = try Self.decode(data, format: format)
        let n = Int(buffer.frameLength), version = outputVersion
        guard n + scheduled <= 24_000 * 20 else { throw Problem("overload") }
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
