import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Real-time hardware video encoder using Apple VideoToolbox:
/// - H.264 (`codecId = 1`), HEVC (`codecId = 2`), AV1 (`codecId = 3` on M3+ hardware if supported)
/// - Chroma 4:2:0 (`chromaId = 1`) and Office-mode 4:4:4 (`chromaId = 2`, HEVC Main 4:4:4 with auto fallback)
/// - 10-bit HDR10 PQ (`hdr10 = true`, HEVC Main10 BT.2020 PQ)
/// - Measures real per-frame hardware encode latency (`encodeUs`) for `ServerStats`.
final class VideoToolboxEncoder {
    static let av1CodecType: CMVideoCodecType = 0x61763031 // 'av01'

    private var session: VTCompressionSession?
    let codecType: CMVideoCodecType
    let activeCodecId: UInt8
    let activeChromaId: UInt8
    let activeHdr10: Bool

    private let timingLock = NSLock()
    private var pendingTimestamps: [Int64: CFAbsoluteTime] = [:]

    /// `(payload, isKeyframe, captureTsUs, encodeDurationUs)`
    var onEncodedFrame: ((Data, Bool, UInt64, UInt32) -> Void)?

    static var isAv1HardwareEncodeSupported: Bool {
        var s: VTCompressionSession?
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: 1280,
            height: 720,
            codecType: av1CodecType,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &s
        )
        if let s {
            VTCompressionSessionInvalidate(s)
        }
        return status == noErr && s != nil
    }

    init(
        width: Int32,
        height: Int32,
        requestedCodec: UInt8 = 2,
        requestedChroma: UInt8 = 1,
        hdr10: Bool = false,
        bitrateBps: Int = 10_000_000,
        allowSoftwareFallback: Bool = false
    ) throws {
        var targetCodec: CMVideoCodecType
        var cId: UInt8
        if requestedCodec == 3 && Self.isAv1HardwareEncodeSupported {
            targetCodec = Self.av1CodecType
            cId = 3
        } else if requestedCodec == 1 && !hdr10 && requestedChroma != 2 {
            targetCodec = kCMVideoCodecType_H264
            cId = 1
        } else {
            targetCodec = kCMVideoCodecType_HEVC
            cId = 2
        }

        let spec: [CFString: Any] = allowSoftwareFallback
            ? [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true]
            : [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
               kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true]

        var s: VTCompressionSession?
        var status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: targetCodec,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &s
        )
        if status != noErr || s == nil {
            // Retry without low-latency rate-control specification key on older macOS builds.
            let basicSpec: [CFString: Any] = [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            ]
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: width,
                height: height,
                codecType: targetCodec,
                encoderSpecification: basicSpec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &s
            )
        }
        guard status == noErr, let s else {
            throw NSError(
                domain: "VideoToolboxEncoder",
                code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "创建 VideoToolbox 硬件编码器失败 (\(status))"]
            )
        }

        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrateBps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: 300))

        var actualChroma: UInt8 = 1
        var actualHdr = false

        if targetCodec == kCMVideoCodecType_HEVC {
            if hdr10 {
                let rc = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main10_AutoLevel)
                if rc == noErr {
                    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCMFormatDescriptionColorPrimaries_ITU_R_2020)
                    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_TransferFunction, value: kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ)
                    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020)
                    actualHdr = true
                }
            } else if requestedChroma == 2 {
                let main444 = "HEVC_Main444_AutoLevel" as CFString
                if VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: main444) == noErr {
                    actualChroma = 2
                } else {
                    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
                }
            } else {
                VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
            }
        } else if targetCodec == kCMVideoCodecType_H264 {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        }

        VTCompressionSessionPrepareToEncodeFrames(s)
        self.session = s
        self.codecType = targetCodec
        self.activeCodecId = cId
        self.activeChromaId = actualChroma
        self.activeHdr10 = actualHdr
    }

    deinit {
        if let s = session {
            VTCompressionSessionInvalidate(s)
        }
    }

    func setBitrate(bps: Int) {
        if let s = session {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: max(500_000, bps)))
        }
    }

    func encode(pixelBuffer: CVPixelBuffer, pts: CMTime, forceKeyframe: Bool = false) {
        guard let s = session else { return }
        let props: CFDictionary? = forceKeyframe
            ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary)
            : nil
        let ptsKey = pts.value
        let t0 = CFAbsoluteTimeGetCurrent()
        timingLock.lock()
        if pendingTimestamps.count > 120 {
            pendingTimestamps.removeAll(keepingCapacity: true)
        }
        pendingTimestamps[ptsKey] = t0
        timingLock.unlock()

        VTCompressionSessionEncodeFrame(
            s,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: props,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard let self else { return }
            self.timingLock.lock()
            let started = self.pendingTimestamps.removeValue(forKey: ptsKey) ?? t0
            self.timingLock.unlock()
            let encodeUs = UInt32(max(50, ((CFAbsoluteTimeGetCurrent() - started) * 1_000_000.0).rounded()))
            guard status == noErr, let sb = sampleBuffer else { return }
            self.emitCompressed(sb, encodeUs: encodeUs)
        }
    }

    private func emitCompressed(_ sampleBuffer: CMSampleBuffer, encodeUs: UInt32) {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        let tsUs = UInt64(Date().timeIntervalSince1970 * 1_000_000)

        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var totalLen = 0
        var dataPtr: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(
            block,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLen,
            dataPointerOut: &dataPtr
        ) == kCMBlockBufferNoErr, let base = dataPtr, totalLen > 0 else { return }

        if codecType == Self.av1CodecType {
            // AV1 frames are raw OBU streams inside CMBlockBuffer.
            let raw = Data(bytes: base, count: totalLen)
            onEncodedFrame?(raw, isKeyframe, tsUs, encodeUs)
            return
        }

        // H.264 / HEVC: convert AVCC/HVCC length-prefixed NALUs -> Annex-B start codes.
        var out = Data(capacity: totalLen + 128)
        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]

        if isKeyframe, let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) {
            if codecType == kCMVideoCodecType_HEVC {
                var count = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                for i in 0..<max(3, count) {
                    var ptr: UnsafePointer<UInt8>?
                    var len = 0
                    if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                        fmt,
                        parameterSetIndex: i,
                        parameterSetPointerOut: &ptr,
                        parameterSetSizeOut: &len,
                        parameterSetCountOut: nil,
                        nalUnitHeaderLengthOut: nil
                    ) == noErr, let p = ptr, len > 0 {
                        out.append(contentsOf: startCode)
                        out.append(p, count: len)
                    }
                }
            } else {
                var count = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                for i in 0..<max(2, count) {
                    var ptr: UnsafePointer<UInt8>?
                    var len = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        fmt,
                        parameterSetIndex: i,
                        parameterSetPointerOut: &ptr,
                        parameterSetSizeOut: &len,
                        parameterSetCountOut: nil,
                        nalUnitHeaderLengthOut: nil
                    ) == noErr, let p = ptr, len > 0 {
                        out.append(contentsOf: startCode)
                        out.append(p, count: len)
                    }
                }
            }
        }

        var offset = 0
        while offset + 4 <= totalLen {
            var nalLen: UInt32 = 0
            memcpy(&nalLen, base.advanced(by: offset), 4)
            let len = Int(UInt32(bigEndian: nalLen))
            offset += 4
            guard len > 0, offset + len <= totalLen else { break }
            out.append(contentsOf: startCode)
            out.append(UnsafeRawPointer(base.advanced(by: offset)).assumingMemoryBound(to: UInt8.self), count: len)
            offset += len
        }
        onEncodedFrame?(out, isKeyframe, tsUs, encodeUs)
    }
}
