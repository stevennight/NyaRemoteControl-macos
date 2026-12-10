import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import NyaMacCore

/// Decodes incoming 48 kHz Opus microphone packets from the remote client and plays
/// them exclusively into the installed CoreAudio virtual cable (`BlackHole 2ch` or `NyaVirtualMic`)
/// so apps on the host Mac receive the remote client's voice without playing through speakers.
final class VirtualMicPlayer {
    private let opus = OpusCodec()
    private var audioUnit: AudioComponentInstance?
    private let ringLock = NSLock()
    private var leftSamples: [Float] = []
    private var rightSamples: [Float] = []
    private let maxBufferedSamples = 48_000 // 1 second cap
    private var started = false

    deinit {
        stop()
    }

    func pushOpusPacket(_ data: Data) {
        if !started {
            startIfVirtualCablePresent()
        }
        guard started, let pcm = opus.decode(opusPacket: data),
              let ch = pcm.floatChannelData else { return }
        let n = Int(pcm.frameLength)
        guard n > 0 else { return }

        ringLock.lock()
        if leftSamples.count + n > maxBufferedSamples {
            let dropCount = (leftSamples.count + n) - (48_000 / 5)
            if dropCount > 0 && dropCount <= leftSamples.count {
                leftSamples.removeFirst(dropCount)
                rightSamples.removeFirst(dropCount)
            } else {
                leftSamples.removeAll(keepingCapacity: true)
                rightSamples.removeAll(keepingCapacity: true)
            }
        }
        leftSamples.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: n))
        let rIdx = pcm.format.channelCount > 1 ? 1 : 0
        rightSamples.append(contentsOf: UnsafeBufferPointer(start: ch[rIdx], count: n))
        ringLock.unlock()
    }

    func stop() {
        if let au = audioUnit {
            AudioOutputUnitStop(au)
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
            audioUnit = nil
        }
        started = false
        ringLock.lock()
        leftSamples.removeAll()
        rightSamples.removeAll()
        ringLock.unlock()
    }

    private func startIfVirtualCablePresent() {
        guard audioUnit == nil, let devId = Self.findVirtualCableDeviceId() else { return }

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else { return }
        var au: AudioComponentInstance?
        guard AudioComponentInstanceNew(comp, &au) == noErr, let au else { return }

        var deviceId = devId
        guard AudioUnitSetProperty(
            au,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceId,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        ) == noErr else {
            AudioComponentInstanceDispose(au)
            return
        }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        guard AudioUnitSetProperty(
            au,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            0,
            &asbd,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        ) == noErr else {
            AudioComponentInstanceDispose(au)
            return
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        var cbStruct = AURenderCallbackStruct(
            inputProc: { refCon, _, _, _, inNumberFrames, ioData -> OSStatus in
                guard let ioData else { return noErr }
                let me = Unmanaged<VirtualMicPlayer>.fromOpaque(refCon).takeUnretainedValue()
                me.render(frames: Int(inNumberFrames), ioData: ioData)
                return noErr
            },
            inputProcRefCon: selfPtr
        )
        guard AudioUnitSetProperty(
            au,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &cbStruct,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        ) == noErr else {
            AudioComponentInstanceDispose(au)
            return
        }

        guard AudioUnitInitialize(au) == noErr,
              AudioOutputUnitStart(au) == noErr else {
            AudioComponentInstanceDispose(au)
            return
        }

        self.audioUnit = au
        self.started = true
        NSLog("[NyaVirtualMic] Bound incoming remote microphone stream to CoreAudio device ID=%u", devId)
    }

    private func render(frames: Int, ioData: UnsafeMutablePointer<AudioBufferList>) {
        let abl = UnsafeMutableAudioBufferListPointer(ioData)
        guard abl.count >= 2,
              let outL = abl[0].mData?.assumingMemoryBound(to: Float.self),
              let outR = abl[1].mData?.assumingMemoryBound(to: Float.self) else { return }

        ringLock.lock()
        let avail = min(frames, leftSamples.count, rightSamples.count)
        if avail > 0 {
            leftSamples.withUnsafeBufferPointer { src in
                _ = memcpy(outL, src.baseAddress!, avail * 4)
            }
            rightSamples.withUnsafeBufferPointer { src in
                _ = memcpy(outR, src.baseAddress!, avail * 4)
            }
            leftSamples.removeFirst(avail)
            rightSamples.removeFirst(avail)
        }
        ringLock.unlock()

        if avail < frames {
            memset(outL.advanced(by: avail), 0, (frames - avail) * 4)
            memset(outR.advanced(by: avail), 0, (frames - avail) * 4)
        }
    }

    private static func findVirtualCableDeviceId() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return nil }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devices) == noErr else {
            return nil
        }

        for dev in devices {
            // Check output stream channels > 0
            var streamAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            if AudioObjectGetPropertyDataSize(dev, &streamAddr, 0, nil, &streamSize) != noErr || streamSize == 0 {
                continue
            }

            var nameAddr = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var cfName: CFString = "" as CFString
            var nameSize = UInt32(MemoryLayout<CFString>.size)
            let status = withUnsafeMutablePointer(to: &cfName) { ptr in
                AudioObjectGetPropertyData(dev, &nameAddr, 0, nil, &nameSize, ptr)
            }
            if status == noErr {
                let name = cfName as String
                if name.localizedCaseInsensitiveContains("BlackHole")
                    || name.localizedCaseInsensitiveContains("NyaVirtualMic") {
                    return dev
                }
            }
        }
        return nil
    }
}
