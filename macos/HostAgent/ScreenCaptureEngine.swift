import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import NyaMacCore
import ScreenCaptureKit

struct HostDisplayDesc {
    let id: CGDirectDisplayID
    let name: String
    let pixelWidth: Int
    let pixelHeight: Int
    let logicalBounds: CGRect
    let refreshHz: Int
    let primary: Bool
    let isVirtual: Bool
    let virtualIndex: Int
    let hdr: Bool

    func toJsonDict() -> [String: Any] {
        [
            "id": Int(id),
            "name": name,
            "width": pixelWidth,
            "height": pixelHeight,
            "logical_width": Int(logicalBounds.width),
            "logical_height": Int(logicalBounds.height),
            "x": Int(logicalBounds.origin.x),
            "y": Int(logicalBounds.origin.y),
            "refresh_hz": refreshHz,
            "primary": primary,
            "is_virtual": isVirtual,
            "virtual_index": virtualIndex,
            "hdr": hdr,
        ]
    }
}

/// Captures display video (4:2:0, 4:4:4, or 10-bit HDR10 PQ at Retina pixel resolution)
/// and system audio (encoded directly to 48 kHz stereo 10 ms Opus frames) using ScreenCaptureKit.
final class ScreenCaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let videoQueue = DispatchQueue(label: "com.nyaremote.host.capture.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "com.nyaremote.host.capture.audio", qos: .userInteractive)

    // System audio -> 480-frame (10ms @ 48kHz) Opus packetizer
    private let opus = OpusCodec()
    private var leftRing: [Float] = []
    private var rightRing: [Float] = []

    var onVideoBuffer: ((CVPixelBuffer, CMTime, UInt32) -> Void)?
    var onOpusAudio: ((Data, UInt64) -> Void)?

    private(set) var capturedPixelWidth: Int = 1920
    private(set) var capturedPixelHeight: Int = 1080
    private(set) var capturedDisplayId: CGDirectDisplayID = CGMainDisplayID()
    private(set) var capturedLogicalBounds: CGRect = CGRect(x: 0, y: 0, width: 1920, height: 1080)

    /// Enumerate all active macOS displays (physical + virtual) with Retina pixel dimensions and HDR capability.
    static func enumerateDisplays(virtualDisplayIds: [CGDirectDisplayID] = []) -> [HostDisplayDesc] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success, count > 0 else {
            let mainId = CGMainDisplayID()
            let b = CGDisplayBounds(mainId)
            return [
                HostDisplayDesc(
                    id: mainId,
                    name: "Mac Display",
                    pixelWidth: max(640, Int(b.width)),
                    pixelHeight: max(480, Int(b.height)),
                    logicalBounds: b,
                    refreshHz: 60,
                    primary: true,
                    isVirtual: false,
                    virtualIndex: 0,
                    hdr: false
                ),
            ]
        }

        let screensById: [CGDirectDisplayID: NSScreen] = {
            var map: [CGDirectDisplayID: NSScreen] = [:]
            for s in NSScreen.screens {
                if let num = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    map[CGDirectDisplayID(num.uint32Value)] = s
                }
            }
            return map
        }()

        let mainId = CGMainDisplayID()
        var out: [HostDisplayDesc] = []
        for i in 0..<Int(count) {
            let id = ids[i]
            let bounds = CGDisplayBounds(id)
            let mode = CGDisplayCopyDisplayMode(id)
            let screen = screensById[id]
            let scale = screen?.backingScaleFactor ?? 1.0
            let pxW = mode?.pixelWidth ?? Int((bounds.width * scale).rounded())
            let pxH = mode?.pixelHeight ?? Int((bounds.height * scale).rounded())
            var hz = Int((mode?.refreshRate ?? 60.0).rounded())
            if hz <= 0 { hz = 60 }
            let vIdx = virtualDisplayIds.firstIndex(of: id).map { $0 + 1 } ?? 0
            let isVirt = vIdx > 0
            let name = screen?.localizedName ?? (isVirt ? "NyaRemote Virtual Display #\(vIdx)" : "Display \(i + 1)")
            let isHdr = (screen?.maximumReferenceExtendedDynamicRangeColorComponentValue ?? 1.0) > 1.0
                || (screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0) > 1.0

            out.append(
                HostDisplayDesc(
                    id: id,
                    name: name,
                    pixelWidth: max(640, pxW & ~1),
                    pixelHeight: max(480, pxH & ~1),
                    logicalBounds: bounds,
                    refreshHz: hz,
                    primary: id == mainId,
                    isVirtual: isVirt,
                    virtualIndex: vIdx,
                    hdr: isHdr
                )
            )
        }
        return out
    }

    func start(
        displayId: CGDirectDisplayID? = nil,
        fps: Int = 60,
        captureAudio: Bool = true,
        yuv444: Bool = false,
        hdr10: Bool = false,
        virtualDisplayIds: [CGDirectDisplayID] = []
    ) async throws {
        // When displayId is 0 (auto/default) and virtual displays are active, prefer the first virtual display.
        let desiredId: CGDirectDisplayID = {
            if let id = displayId, id != 0 { return id }
            if let firstVirt = virtualDisplayIds.first { return firstVirt }
            return CGMainDisplayID()
        }()

        // A freshly created CGVirtualDisplay can take ~100–300 ms to appear in SCShareableContent.
        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        if desiredId != 0 && !content.displays.contains(where: { $0.displayID == desiredId }) {
            for _ in 0..<12 {
                try await Task.sleep(nanoseconds: 100_000_000)
                content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                if content.displays.contains(where: { $0.displayID == desiredId }) {
                    break
                }
            }
        }

        let target: SCDisplay
        if desiredId != 0, let matched = content.displays.first(where: { $0.displayID == desiredId }) {
            target = matched
        } else if let firstVirt = virtualDisplayIds.first,
                  let virtMatch = content.displays.first(where: { $0.displayID == firstVirt }) {
            target = virtMatch
        } else if let mainMatch = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) {
            target = mainMatch
        } else if let first = content.displays.first {
            target = first
        } else {
            throw NSError(domain: "ScreenCaptureEngine", code: 1, userInfo: [NSLocalizedDescriptionKey: "未找到可用显示器"])
        }

        let descs = Self.enumerateDisplays(virtualDisplayIds: virtualDisplayIds)
        let matchedDesc = descs.first(where: { $0.id == target.displayID })
        let pxW = matchedDesc?.pixelWidth ?? max(640, target.width & ~1)
        let pxH = matchedDesc?.pixelHeight ?? max(480, target.height & ~1)
        self.capturedPixelWidth = pxW
        self.capturedPixelHeight = pxH
        self.capturedDisplayId = target.displayID
        self.capturedLogicalBounds = matchedDesc?.logicalBounds ?? CGDisplayBounds(target.displayID)

        // Exclude our own blackout privacy windows if any exist in this process so remote operator sees the real desktop!
        let myPid = ProcessInfo.processInfo.processIdentifier
        let privacyWindows = content.windows.filter {
            $0.owningApplication?.processID == myPid && ($0.title == "NyaPrivacyShield")
        }
        let filter = SCContentFilter(display: target, excludingWindows: privacyWindows)

        let cfg = SCStreamConfiguration()
        cfg.width = pxW
        cfg.height = pxH
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(15, min(240, fps))))
        cfg.queueDepth = 4
        if hdr10 {
            cfg.pixelFormat = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            cfg.colorSpaceName = CGColorSpace.itur_2100_PQ
        } else if yuv444 {
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.colorSpaceName = CGColorSpace.sRGB
        } else {
            cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            cfg.colorSpaceName = CGColorSpace.sRGB
        }
        cfg.showsCursor = false
        cfg.capturesAudio = captureAudio
        if captureAudio {
            cfg.sampleRate = 48_000
            cfg.channelCount = 2
            cfg.excludesCurrentProcessAudio = true
        }

        leftRing.removeAll(keepingCapacity: true)
        rightRing.removeAll(keepingCapacity: true)

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if captureAudio {
            try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        }
        try await s.startCapture()
        self.stream = s
    }

    func stop() async {
        if let s = stream {
            try? await s.stopCapture()
            stream = nil
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        switch type {
        case .screen:
            // ScreenCaptureKit emits status-only idle frames without an imageBuffer when the desktop hasn't changed; skip them cleanly.
            guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            onVideoBuffer?(pb, pts, 350) // ~0.35 ms GPU surface handoff
        case .audio:
            handleSystemAudioSampleBuffer(sampleBuffer)
        default:
            break
        }
    }

    private func handleSystemAudioSampleBuffer(_ sb: CMSampleBuffer) {
        guard onOpusAudio != nil,
              let fmtDesc = CMSampleBufferGetFormatDescription(sb),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else { return }
        let asbd = asbdPtr.pointee
        let numFrames = CMSampleBufferGetNumSamples(sb)
        guard numFrames > 0 else { return }

        var blockBuffer: CMBlockBuffer?
        var ablSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb,
            bufferListSizeNeededOut: &ablSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard ablSize > 0 else { return }
        let rawAbl = UnsafeMutableRawPointer.allocate(
            byteCount: ablSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawAbl.deallocate() }
        let ablPtr = rawAbl.bindMemory(to: AudioBufferList.self, capacity: 1)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: ablSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

        if isNonInterleaved && buffers.count >= 2,
           let lPtr = buffers[0].mData?.assumingMemoryBound(to: Float.self),
           let rPtr = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
            let count = min(numFrames, Int(buffers[0].mDataByteSize) / 4, Int(buffers[1].mDataByteSize) / 4)
            leftRing.append(contentsOf: UnsafeBufferPointer(start: lPtr, count: count))
            rightRing.append(contentsOf: UnsafeBufferPointer(start: rPtr, count: count))
        } else if buffers.count >= 1,
                  let ptr = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
            let ch = max(1, Int(asbd.mChannelsPerFrame))
            let frames = min(numFrames, Int(buffers[0].mDataByteSize) / (4 * ch))
            for i in 0..<frames {
                let l = ptr[i * ch]
                let r = ch > 1 ? ptr[i * ch + 1] : l
                leftRing.append(l)
                rightRing.append(r)
            }
        }

        let frameChunk = Int(OpusCodec.framesPerPacket) // 480 samples = 10 ms @ 48 kHz
        while leftRing.count >= frameChunk && rightRing.count >= frameChunk {
            if let pcm = AVAudioPCMBuffer(pcmFormat: opus.pcmFormat, frameCapacity: OpusCodec.framesPerPacket),
               let chData = pcm.floatChannelData {
                pcm.frameLength = OpusCodec.framesPerPacket
                leftRing.withUnsafeBufferPointer { src in
                    _ = memcpy(chData[0], src.baseAddress!, frameChunk * 4)
                }
                rightRing.withUnsafeBufferPointer { src in
                    _ = memcpy(chData[1], src.baseAddress!, frameChunk * 4)
                }
                if let pkt = opus.encode(pcmBuffer: pcm) {
                    let tsUs = UInt64(Date().timeIntervalSince1970 * 1_000_000)
                    onOpusAudio?(pkt, tsUs)
                }
            }
            leftRing.removeFirst(frameChunk)
            rightRing.removeFirst(frameChunk)
        }
    }
}
