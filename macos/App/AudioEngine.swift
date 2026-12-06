import Foundation
import AVFoundation
import AudioToolbox
import NyaMacCore

/// Low-latency audio playback & microphone capture using AVAudioEngine +
/// our verified 10 ms (480-frame) `OpusCodec` (Apple AudioToolbox).
final class AudioEngine {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let codec = OpusCodec()
    private var isPlaying = false
    private var micActive = false
    private var micEncoder: AVAudioConverter?
    private let lock = NSLock()
    private var scheduledBuffers = 0
    private var loggedFirstAudio = false

    /// Mute / unmute remote audio playback.
    var isMuted: Bool = false {
        didSet {
            playerNode.volume = isMuted ? 0.0 : 1.0
        }
    }

    init() {
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: codec.pcmFormat)
        playerNode.volume = 1.0
    }

    func startPlayback() {
        guard !isPlaying else { return }
        do {
            try engine.start()
            playerNode.play()
            isPlaying = true
        } catch {
            NSLog("[NyaAudio] AudioEngine start error: %@", error.localizedDescription)
        }
    }

    func stop() {
        stopMicrophone()
        if isPlaying {
            playerNode.stop()
            engine.stop()
            isPlaying = false
        }
        lock.lock()
        scheduledBuffers = 0
        loggedFirstAudio = false
        lock.unlock()
    }

    /// Decode a raw `nya` audio datagram (`u8 type | u32 seq | u64 ts_us | Opus`)
    /// and schedule PCM playback with a tight 80ms cap so latency never drifts.
    func enqueueDatagram(_ datagram: Data) {
        guard isPlaying, !isMuted, datagram.count > 13 else { return }
        let opusPayload = datagram.subdata(in: 13..<datagram.count)
        guard let pcmBuf = codec.decode(opusPacket: opusPayload) else { return }

        lock.lock()
        if !loggedFirstAudio {
            loggedFirstAudio = true
            NSLog("[NyaAudio] first audio packet decoded: %u frames (%d bytes Opus)", pcmBuf.frameLength, opusPayload.count)
        }
        // Drop if queue already exceeds ~80 ms (8 x 10ms buffers) to prevent drift.
        if scheduledBuffers >= 8 {
            lock.unlock()
            return
        }
        scheduledBuffers += 1
        lock.unlock()

        if !playerNode.isPlaying {
            if !engine.isRunning {
                try? engine.start()
            }
            playerNode.play()
        }

        playerNode.scheduleBuffer(pcmBuf) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.scheduledBuffers = max(0, self.scheduledBuffers - 1)
            self.lock.unlock()
        }
    }

    func startMicrophone(onOpusPacket: @escaping (Data, UInt64) -> Void) {
        guard !micActive, let opusFmt = codec.opusFormat else { return }
        let inputNode = engine.inputNode
        let hwFmt = inputNode.outputFormat(forBus: 0)
        guard hwFmt.sampleRate > 0, hwFmt.channelCount > 0,
              let toOpus = AVAudioConverter(from: hwFmt, to: opusFmt) else { return }
        toOpus.bitRate = 64_000
        self.micEncoder = toOpus

        inputNode.installTap(onBus: 0, bufferSize: OpusCodec.framesPerPacket, format: hwFmt) { [weak self] buffer, _ in
            guard let self, let enc = self.micEncoder, let fmt = self.codec.opusFormat else { return }
            let compressed = AVAudioCompressedBuffer(format: fmt, packetCapacity: 1, maximumPacketSize: 1275)
            var delivered = false
            var err: NSError?
            enc.convert(to: compressed, error: &err) { _, outStatus in
                if delivered {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                delivered = true
                outStatus.pointee = .haveData
                return buffer
            }
            if err == nil && compressed.byteLength > 0 {
                let data = Data(bytes: compressed.data, count: Int(compressed.byteLength))
                let tsUs = UInt64(Date().timeIntervalSince1970 * 1_000_000)
                onOpusPacket(data, tsUs)
            }
        }
        if !engine.isRunning {
            try? engine.start()
        }
        micActive = true
    }

    func stopMicrophone() {
        guard micActive else { return }
        engine.inputNode.removeTap(onBus: 0)
        micActive = false
    }
}
