import Foundation
import AVFoundation
import AudioToolbox

/// Low-latency audio playback & microphone capture using AVAudioEngine +
/// Apple's built-in AudioToolbox Opus converter (`kAudioFormatOpus`).
final class AudioEngine {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let pcmFormat: AVAudioFormat
    private var opusDecoder: AVAudioConverter?
    private var opusEncoder: AVAudioConverter?
    private var opusFormat: AVAudioFormat?
    private var isPlaying = false
    private var micActive = false

    init() {
        self.pcmFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 960, // 20 ms at 48 kHz
            mBytesPerFrame: 0,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        if let opusFmt = AVAudioFormat(streamDescription: &asbd) {
            self.opusFormat = opusFmt
            self.opusDecoder = AVAudioConverter(from: opusFmt, to: pcmFormat)
            self.opusEncoder = AVAudioConverter(from: pcmFormat, to: opusFmt)
        }
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: pcmFormat)
    }

    func startPlayback() {
        guard !isPlaying else { return }
        do {
            try engine.start()
            playerNode.play()
            isPlaying = true
        } catch {
            NSLog("AudioEngine start error: \(error)")
        }
    }

    func stop() {
        stopMicrophone()
        if isPlaying {
            playerNode.stop()
            engine.stop()
            isPlaying = false
        }
    }

    func startMicrophone(onOpusPacket: @escaping (Data, UInt64) -> Void) {
        guard !micActive, let opusFmt = opusFormat else { return }
        let inputNode = engine.inputNode
        let hwFmt = inputNode.outputFormat(forBus: 0)
        guard hwFmt.sampleRate > 0, hwFmt.channelCount > 0,
              let toOpus = AVAudioConverter(from: hwFmt, to: opusFmt) else { return }
        self.opusEncoder = toOpus
        inputNode.installTap(onBus: 0, bufferSize: 960, format: hwFmt) { [weak self] buffer, _ in
            guard let self, let enc = self.opusEncoder, let fmt = self.opusFormat else { return }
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

    /// Decode a raw `nya` audio datagram (`u8 type | u32 seq | u64 ts_us | Opus`) and schedule PCM playback.
    func enqueueDatagram(_ datagram: Data) {
        guard isPlaying, datagram.count > 13,
              let opusFmt = opusFormat,
              let converter = opusDecoder else { return }
        let opusPayload = datagram.subdata(in: 13..<datagram.count)
        let compressed = AVAudioCompressedBuffer(format: opusFmt, packetCapacity: 1, maximumPacketSize: opusPayload.count)
        compressed.packetCount = 1
        compressed.byteLength = UInt32(opusPayload.count)
        compressed.packetDescriptions?.pointee = AudioStreamPacketDescription(
            mStartOffset: 0,
            mVariableFramesInPacket: 960,
            mDataByteSize: UInt32(opusPayload.count)
        )
        opusPayload.withUnsafeBytes { raw in
            if let src = raw.baseAddress {
                memcpy(compressed.data, src, opusPayload.count)
            }
        }

        guard let pcmBuf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: 960) else { return }
        var delivered = false
        var err: NSError?
        converter.convert(to: pcmBuf, error: &err) { _, outStatus in
            if delivered {
                outStatus.pointee = .noDataNow
                return nil
            }
            delivered = true
            outStatus.pointee = .haveData
            return compressed
        }
        if err == nil && pcmBuf.frameLength > 0 {
            playerNode.scheduleBuffer(pcmBuf, completionHandler: nil)
        }
    }
}
