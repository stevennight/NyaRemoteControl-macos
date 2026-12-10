import Foundation

/// Parses AV1 low-overhead OBU bitstreams to extract `OBU_SEQUENCE_HEADER`
/// metadata and construct the ISO BMFF `av1C` configuration box required by
/// Apple VideoToolbox (`kCMVideoCodecType_AV1`).
public enum Av1ObuParser {
    public struct SequenceInfo: Equatable {
        public let width: Int32
        public let height: Int32
        public let seqProfile: UInt8
        public let seqLevelIdx0: UInt8
        public let seqTier0: UInt8
        public let highBitdepth: Bool
        public let twelveBit: Bool
        public let monochrome: Bool
        public let subsamplingX: UInt8
        public let subsamplingY: UInt8
        public let chromaSamplePosition: UInt8
        /// Full `OBU_SEQUENCE_HEADER` bytes (including OBU header + size + payload).
        public let rawObu: Data
        /// ISO BMFF `av1C` box payload (4-byte header + `rawObu`).
        public let av1C: Data
    }

    /// Scans an AV1 OBU frame and returns parsed info for the first
    /// `OBU_SEQUENCE_HEADER` (obu_type == 1), if present.
    public static func extractSequenceHeader(from data: Data) -> SequenceInfo? {
        let bytes = [UInt8](data)
        var offset = 0
        let count = bytes.count

        while offset < count {
            let obuStart = offset
            let header = bytes[offset]
            offset += 1

            // Bit 7: obu_forbidden_bit (must be 0)
            if (header & 0x80) != 0 { return nil }
            let obuType = (header >> 3) & 0x0F
            let hasExtension = (header & 0x04) != 0
            let hasSizeField = (header & 0x02) != 0

            if hasExtension {
                guard offset < count else { return nil }
                offset += 1
            }

            let payloadSize: Int
            if hasSizeField {
                guard let (val, consumed) = readLeb128(bytes, offset: offset) else { return nil }
                offset += consumed
                payloadSize = Int(val)
            } else {
                payloadSize = count - offset
            }

            guard payloadSize >= 0, offset + payloadSize <= count else { return nil }
            let payloadStart = offset
            let obuEnd = offset + payloadSize
            offset = obuEnd

            if obuType == 1 { // OBU_SEQUENCE_HEADER
                let payload = Array(bytes[payloadStart..<obuEnd])
                let rawObu = Data(bytes[obuStart..<obuEnd])
                return parseSequenceHeaderPayload(payload, rawObu: rawObu)
            }
        }
        return nil
    }

    private static func readLeb128(_ bytes: [UInt8], offset: Int) -> (UInt64, Int)? {
        var value: UInt64 = 0
        for i in 0..<8 {
            guard offset + i < bytes.count else { return nil }
            let b = bytes[offset + i]
            value |= UInt64(b & 0x7F) << (i * 7)
            if (b & 0x80) == 0 {
                return (value, i + 1)
            }
        }
        return nil
    }

    private struct BitReader {
        let bytes: [UInt8]
        var bitPos: Int = 0

        var remainingBits: Int { bytes.count * 8 - bitPos }

        mutating func readBit() -> UInt32? {
            guard bitPos < bytes.count * 8 else { return nil }
            let byteIdx = bitPos >> 3
            let shift = 7 - (bitPos & 7)
            bitPos += 1
            return UInt32((bytes[byteIdx] >> shift) & 1)
        }

        mutating func readBits(_ n: Int) -> UInt32? {
            guard n >= 0, n <= 32, remainingBits >= n else { return nil }
            var v: UInt32 = 0
            for _ in 0..<n {
                guard let b = readBit() else { return nil }
                v = (v << 1) | b
            }
            return v
        }

        mutating func skipBits(_ n: Int) -> Bool {
            guard n >= 0, remainingBits >= n else { return false }
            bitPos += n
            return true
        }

        mutating func readUvlc() -> UInt32? {
            var leadingZeros = 0
            while true {
                guard let done = readBit() else { return nil }
                if done != 0 { break }
                leadingZeros += 1
                if leadingZeros >= 32 { return UInt32.max }
            }
            guard let val = readBits(leadingZeros) else { return nil }
            return val + (1 << leadingZeros) - 1
        }
    }

    private static func parseSequenceHeaderPayload(_ payload: [UInt8], rawObu: Data) -> SequenceInfo? {
        var r = BitReader(bytes: payload)
        guard let seqProfileU32 = r.readBits(3),
              let _ = r.readBit(), // still_picture
              let reducedStillPicture = r.readBit() else { return nil }

        let seqProfile = UInt8(seqProfileU32)
        var seqLevelIdx0: UInt8 = 0
        var seqTier0: UInt8 = 0

        if reducedStillPicture != 0 {
            guard let lvl = r.readBits(5) else { return nil }
            seqLevelIdx0 = UInt8(lvl)
        } else {
            guard let timingInfoPresent = r.readBit() else { return nil }
            var decoderModelInfoPresent: UInt32 = 0
            var bufferDelayLengthMinus1: UInt32 = 0
            if timingInfoPresent != 0 {
                // num_units_in_display_tick (32) + time_scale (32)
                guard r.skipBits(64), let equalPictureInterval = r.readBit() else { return nil }
                if equalPictureInterval != 0 {
                    guard r.readUvlc() != nil else { return nil }
                }
                guard let dmi = r.readBit() else { return nil }
                decoderModelInfoPresent = dmi
                if decoderModelInfoPresent != 0 {
                    guard let bd = r.readBits(5) else { return nil }
                    bufferDelayLengthMinus1 = bd
                    // num_units_in_decoding_tick(32) + buffer_removal_time_length_minus_1(5) + frame_presentation_time_length_minus_1(5)
                    guard r.skipBits(42) else { return nil }
                }
            }
            guard let initialDisplayDelayPresent = r.readBit(),
                  let opPointsCntMinus1 = r.readBits(5) else { return nil }
            for i in 0...Int(opPointsCntMinus1) {
                // operating_point_idc (12) + seq_level_idx (5)
                guard r.skipBits(12), let lvl = r.readBits(5) else { return nil }
                var tier: UInt32 = 0
                if lvl > 7 {
                    guard let t = r.readBit() else { return nil }
                    tier = t
                }
                if i == 0 {
                    seqLevelIdx0 = UInt8(lvl)
                    seqTier0 = UInt8(tier)
                }
                if decoderModelInfoPresent != 0 {
                    guard let presentForOp = r.readBit() else { return nil }
                    if presentForOp != 0 {
                        let n = Int(bufferDelayLengthMinus1) + 1
                        guard r.skipBits(n * 2 + 1) else { return nil }
                    }
                }
                if initialDisplayDelayPresent != 0 {
                    guard let presentForOp = r.readBit() else { return nil }
                    if presentForOp != 0 {
                        guard r.skipBits(4) else { return nil }
                    }
                }
            }
        }

        guard let widthBitsMinus1 = r.readBits(4),
              let heightBitsMinus1 = r.readBits(4),
              let maxWidthMinus1 = r.readBits(Int(widthBitsMinus1) + 1),
              let maxHeightMinus1 = r.readBits(Int(heightBitsMinus1) + 1) else { return nil }
        let width = Int32(maxWidthMinus1 + 1)
        let height = Int32(maxHeightMinus1 + 1)

        if reducedStillPicture == 0 {
            guard let frameIdPresent = r.readBit() else { return nil }
            if frameIdPresent != 0 {
                // delta_frame_id_length_minus_2 (4) + additional_frame_id_length_minus_1 (3)
                guard r.skipBits(7) else { return nil }
            }
        }

        // use_128x128_superblock(1), enable_filter_intra(1), enable_intra_edge_filter(1)
        guard r.skipBits(3) else { return nil }
        if reducedStillPicture == 0 {
            // enable_interintra_compound(1), enable_masked_compound(1), enable_warped_motion(1), enable_dual_filter(1)
            guard r.skipBits(4), let enableOrderHint = r.readBit() else { return nil }
            if enableOrderHint != 0 {
                // enable_jnt_comp(1), enable_ref_frame_mvs(1)
                guard r.skipBits(2) else { return nil }
            }
            guard let seqChooseScreenContentTools = r.readBit() else { return nil }
            let seqForceScreenContentTools: UInt32
            if seqChooseScreenContentTools != 0 {
                seqForceScreenContentTools = 2 // SELECT_SCREEN_CONTENT_TOOLS
            } else {
                guard let v = r.readBit() else { return nil }
                seqForceScreenContentTools = v
            }
            if seqForceScreenContentTools > 0 {
                guard let seqChooseIntegerMv = r.readBit() else { return nil }
                if seqChooseIntegerMv == 0 {
                    guard r.skipBits(1) else { return nil }
                }
            }
            if enableOrderHint != 0 {
                guard r.skipBits(3) else { return nil } // order_hint_bits_minus_1
            }
        }
        // enable_superres(1), enable_cdef(1), enable_restoration(1)
        guard r.skipBits(3) else { return nil }

        // color_config()
        guard let highBitdepthBit = r.readBit() else { return nil }
        let highBitdepth = highBitdepthBit != 0
        var twelveBit = false
        if seqProfile == 2 && highBitdepth {
            guard let tb = r.readBit() else { return nil }
            twelveBit = tb != 0
        }
        let monochrome: Bool
        if seqProfile == 1 {
            monochrome = false
        } else {
            guard let m = r.readBit() else { return nil }
            monochrome = m != 0
        }

        guard let colorDescPresent = r.readBit() else { return nil }
        var colorPrimaries: UInt32 = 2
        var transferCharacteristics: UInt32 = 2
        var matrixCoefficients: UInt32 = 2
        if colorDescPresent != 0 {
            guard let cp = r.readBits(8), let tc = r.readBits(8), let mc = r.readBits(8) else { return nil }
            colorPrimaries = cp
            transferCharacteristics = tc
            matrixCoefficients = mc
        }

        var subsamplingX: UInt8 = 1
        var subsamplingY: UInt8 = 1
        var chromaSamplePosition: UInt8 = 0

        if monochrome {
            _ = r.readBit() // color_range
            subsamplingX = 1
            subsamplingY = 1
        } else if colorPrimaries == 1 && transferCharacteristics == 13 && matrixCoefficients == 0 {
            subsamplingX = 0
            subsamplingY = 0
        } else {
            _ = r.readBit() // color_range
            if seqProfile == 0 {
                subsamplingX = 1
                subsamplingY = 1
            } else if seqProfile == 1 {
                subsamplingX = 0
                subsamplingY = 0
            } else if twelveBit {
                guard let sx = r.readBit() else { return nil }
                subsamplingX = UInt8(sx)
                if sx != 0 {
                    guard let sy = r.readBit() else { return nil }
                    subsamplingY = UInt8(sy)
                } else {
                    subsamplingY = 0
                }
            } else {
                subsamplingX = 1
                subsamplingY = 0
            }
            if subsamplingX == 1 && subsamplingY == 1 {
                if let csp = r.readBits(2) {
                    chromaSamplePosition = UInt8(csp)
                }
            }
        }

        var av1C = Data(capacity: 4 + rawObu.count)
        av1C.append(0x81) // marker=1, version=1
        av1C.append(((seqProfile & 0x07) << 5) | (seqLevelIdx0 & 0x1F))
        let b2: UInt8 =
            ((seqTier0 & 0x01) << 7)
            | ((highBitdepth ? 1 : 0) << 6)
            | ((twelveBit ? 1 : 0) << 5)
            | ((monochrome ? 1 : 0) << 4)
            | ((subsamplingX & 0x01) << 3)
            | ((subsamplingY & 0x01) << 2)
            | (chromaSamplePosition & 0x03)
        av1C.append(b2)
        av1C.append(0x00) // initial_presentation_delay_present = 0
        av1C.append(rawObu)

        return SequenceInfo(
            width: width,
            height: height,
            seqProfile: seqProfile,
            seqLevelIdx0: seqLevelIdx0,
            seqTier0: seqTier0,
            highBitdepth: highBitdepth,
            twelveBit: twelveBit,
            monochrome: monochrome,
            subsamplingX: subsamplingX,
            subsamplingY: subsamplingY,
            chromaSamplePosition: chromaSamplePosition,
            rawObu: rawObu,
            av1C: av1C
        )
    }
}
