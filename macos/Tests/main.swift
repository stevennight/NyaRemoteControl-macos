import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo
import NyaMacCore

func expect(_ cond: Bool, _ msg: String, file: String = #fileID, line: Int = #line) {
    if !cond {
        fputs("FAIL [\(file):\(line)] \(msg)\n", stderr)
        exit(1)
    }
}

// 1. KeyMap bidirectional & Cmd/Ctrl swap
expect(KeyMap.macToScancode(0x00) == Scancode(0x1E), "A -> 0x1E")
expect(KeyMap.macToScancode(0x37) == Scancode(0x5B, extended: true), "Left Cmd -> Left Win")
expect(KeyMap.macToScancode(0x3B) == Scancode(0x1D), "Left Ctrl -> Left Ctrl")
expect(KeyMap.macToScancode(0x37, swapCmdCtrl: true) == Scancode(0x1D), "Swap: Left Cmd -> Left Ctrl")
expect(KeyMap.macToScancode(0x3B, swapCmdCtrl: true) == Scancode(0x5B, extended: true), "Swap: Left Ctrl -> Left Win")
expect(KeyMap.scancodeToMac(Scancode(0x1E)) == 0x00, "Reverse: 0x1E -> A")
expect(KeyMap.scancodeToMac(Scancode(0x5B, extended: true)) == 0x37, "Reverse: Left Win -> Left Cmd")
expect(KeyMap.scancodeToMac(Scancode(0x1D), swapCmdCtrl: true) == 0x37, "Reverse Swap: Left Ctrl -> Left Cmd")
print("PASS testKeyMapPhysicalAndSwap")

// 2. CF_DIB 32-bit BGRA roundtrip
let rgba = Data([
    255, 0, 0, 255,    0, 255, 0, 255,
    0, 0, 255, 255,    255, 255, 255, 128,
])
let img = DibCodec.RgbaImage(width: 2, height: 2, rgba: rgba)
let dib = DibCodec.encodeDib(from: img)
expect(dib != nil && dib!.count == 56, "DIB header + 2x2 BGRA = 56 bytes")
expect(DibCodec.decodeDib(dib!) == img, "DIB roundtrip matches RGBA")
print("PASS testDibCodecRoundTrip")

// 3. Annex-B NAL split & AVCC length-prefix
let stream = Data([
    0x00, 0x00, 0x00, 0x01, 0x67, 0x64, 0x00, 0x1F,
    0x00, 0x00, 0x01, 0x68, 0xEE, 0x3C,
    0x00, 0x00, 0x00, 0x01, 0x65, 0x88,
])
let nals = AnnexBParser.splitNalUnits(stream)
expect(nals.count == 3, "3 NAL units")
expect(AnnexBParser.h264NalType(nals[0]) == 7, "SPS")
expect(AnnexBParser.h264NalType(nals[1]) == 8, "PPS")
expect(AnnexBParser.h264NalType(nals[2]) == 5, "IDR")
expect(AnnexBParser.toLengthPrefixed([nals[2]]) == Data([0x00, 0x00, 0x00, 0x02, 0x65, 0x88]), "AVCC length-prefix")
print("PASS testAnnexBParserSplitsAndLengthPrefixes")

// 4. Swift -> Rust C FFI roundtrip
let tmp = NSTemporaryDirectory() + "nya-swift-ffi-\(ProcessInfo.processInfo.processIdentifier)"
defer { try? FileManager.default.removeItem(atPath: tmp) }
let app = NyaAppClient(dataDir: tmp, decodeSummary: "VideoToolbox HEVC/H264")
let resp = app.call(cmd: "state", argsJson: "null")
expect(resp.contains("\"platform\":\"macos\""), "FFI state reports platform=macos")
expect(resp.contains("\"ok\":true"), "FFI state ok=true")
print("PASS testRustAppFfiRoundTrip")

// 5. Real VideoToolbox H.264 & HEVC encode -> Annex-B -> VideoToolboxDecoder decode test
func verifyVideoToolboxRoundTrip(codecType: CMVideoCodecType, nyaCodecId: UInt32, label: String) {
    let width: Int32 = 320
    let height: Int32 = 180
    var encSession: VTCompressionSession?
    let encRc = VTCompressionSessionCreate(
        allocator: kCFAllocatorDefault,
        width: width,
        height: height,
        codecType: codecType,
        encoderSpecification: nil,
        imageBufferAttributes: nil,
        compressedDataAllocator: nil,
        outputCallback: nil,
        refcon: nil,
        compressionSessionOut: &encSession
    )
    expect(encRc == noErr && encSession != nil, "\(label) VTCompressionSessionCreate failed: \(encRc)")
    let enc = encSession!
    VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
    VTCompressionSessionPrepareToEncodeFrames(enc)

    var pb: CVPixelBuffer?
    let pbRc = CVPixelBufferCreate(kCFAllocatorDefault, Int(width), Int(height), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb)
    expect(pbRc == kCVReturnSuccess && pb != nil, "\(label) CVPixelBufferCreate failed")

    var encodedAnnexB = Data()
    let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
    let semEnc = DispatchSemaphore(value: 0)
    VTCompressionSessionEncodeFrame(
        enc,
        imageBuffer: pb!,
        presentationTimeStamp: CMTime(value: 1, timescale: 60),
        duration: CMTime(value: 1, timescale: 60),
        frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary,
        infoFlagsOut: nil
    ) { status, _, sampleBuf in
        defer { semEnc.signal() }
        guard status == noErr, let sb = sampleBuf, let fmt = CMSampleBufferGetFormatDescription(sb) else { return }
        if codecType == kCMVideoCodecType_HEVC {
            for i in 0..<3 {
                var p: UnsafePointer<UInt8>?; var l = 0
                if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &l, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let ptr = p {
                    encodedAnnexB.append(contentsOf: startCode)
                    encodedAnnexB.append(ptr, count: l)
                }
            }
        } else {
            for i in 0..<2 {
                var p: UnsafePointer<UInt8>?; var l = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &l, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let ptr = p {
                    encodedAnnexB.append(contentsOf: startCode)
                    encodedAnnexB.append(ptr, count: l)
                }
            }
        }
        if let block = CMSampleBufferGetDataBuffer(sb) {
            var total = 0; var ptr: UnsafeMutablePointer<CChar>?
            if CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &total, dataPointerOut: &ptr) == kCMBlockBufferNoErr, let base = ptr {
                var off = 0
                while off + 4 <= total {
                    var be: UInt32 = 0
                    memcpy(&be, base.advanced(by: off), 4)
                    let n = Int(UInt32(bigEndian: be))
                    off += 4
                    if n > 0 && off + n <= total {
                        encodedAnnexB.append(contentsOf: startCode)
                        encodedAnnexB.append(UnsafeRawPointer(base.advanced(by: off)).assumingMemoryBound(to: UInt8.self), count: n)
                        off += n
                    }
                }
            }
        }
    }
    VTCompressionSessionCompleteFrames(enc, untilPresentationTimeStamp: .invalid)
    _ = semEnc.wait(timeout: .now() + 3)
    VTCompressionSessionInvalidate(enc)
    expect(!encodedAnnexB.isEmpty, "\(label) encoded Annex-B should not be empty")

    let decoder = VideoToolboxDecoder()
    var decodedW = 0
    var decodedH = 0
    var decodeErr: String? = nil
    decoder.onError = { decodeErr = $0 }
    decoder.onFrameDecoded = { outPb, _ in
        decodedW = CVPixelBufferGetWidth(outPb)
        decodedH = CVPixelBufferGetHeight(outPb)
    }
    decoder.decode(payload: encodedAnnexB, codec: nyaCodecId, chroma: 1, hdr: false)
    expect(decodeErr == nil, "\(label) decoder error: \(decodeErr ?? "")")
    expect(decodedW == Int(width) && decodedH == Int(height), "\(label) decoded \(decodedW)x\(decodedH) expected \(width)x\(height)")
    print("PASS testVideoToolboxRoundTrip(\(label)): \(decodedW)x\(decodedH)")
}

verifyVideoToolboxRoundTrip(codecType: kCMVideoCodecType_H264, nyaCodecId: 1, label: "H264")
verifyVideoToolboxRoundTrip(codecType: kCMVideoCodecType_HEVC, nyaCodecId: 2, label: "HEVC")

print("All 6 Swift NyaMacCore tests passed.")
