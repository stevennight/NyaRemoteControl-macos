import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo

/// Real-time hardware video encoder using Apple VideoToolbox (H.264 / HEVC).
final class VideoToolboxEncoder {
    private var session: VTCompressionSession?
    private let codec: CMVideoCodecType
    var onEncodedFrame: ((Data, Bool, UInt64) -> Void)?

    init(width: Int32, height: Int32, hevc: Bool = true, bitrateBps: Int = 8_000_000) throws {
        self.codec = hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        var s: VTCompressionSession?
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: codec,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &s
        )
        guard status == noErr, let s else {
            throw NSError(domain: "VideoToolboxEncoder", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "创建 VideoToolbox 编码器失败"])
        }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrateBps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: 240))
        VTCompressionSessionPrepareToEncodeFrames(s)
        self.session = s
    }

    deinit {
        if let s = session {
            VTCompressionSessionInvalidate(s)
        }
    }

    func setBitrate(bps: Int) {
        if let s = session {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bps))
        }
    }

    func encode(pixelBuffer: CVPixelBuffer, pts: CMTime, forceKeyframe: Bool = false) {
        guard let s = session else { return }
        let props: CFDictionary? = forceKeyframe
            ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary)
            : nil
        VTCompressionSessionEncodeFrame(
            s,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: props,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard status == noErr, let sb = sampleBuffer, let self else { return }
            self.emitAnnexB(sb)
        }
    }

    private func emitAnnexB(_ sampleBuffer: CMSampleBuffer) {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        var out = Data()
        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]

        if isKeyframe, let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) {
            if codec == kCMVideoCodecType_HEVC {
                for i in 0..<3 {
                    var ptr: UnsafePointer<UInt8>?
                    var len = 0
                    if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &len, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                       let p = ptr, len > 0 {
                        out.append(contentsOf: startCode)
                        out.append(p, count: len)
                    }
                }
            } else {
                for i in 0..<2 {
                    var ptr: UnsafePointer<UInt8>?
                    var len = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &len, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                       let p = ptr, len > 0 {
                        out.append(contentsOf: startCode)
                        out.append(p, count: len)
                    }
                }
            }
        }

        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var totalLen = 0
        var dataPtr: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &dataPtr) == kCMBlockBufferNoErr,
              let base = dataPtr else { return }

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
        let tsUs = UInt64(Date().timeIntervalSince1970 * 1_000_000)
        onEncodedFrame?(out, isKeyframe, tsUs)
    }
}
