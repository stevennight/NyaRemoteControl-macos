import Foundation

/// Splits Annex-B H.264 / HEVC byte streams into NAL units and converts
/// to length-prefixed AVCC / HVCC payloads required by VideoToolbox.
public enum AnnexBParser {
    public struct NalUnit: Equatable {
        public let data: Data
        public init(_ data: Data) { self.data = data }
    }

    /// Split an Annex-B buffer (`00 00 01` or `00 00 00 01` start codes) into raw NAL units.
    public static func splitNalUnits(_ buffer: Data) -> [NalUnit] {
        let bytes = [UInt8](buffer)
        let n = bytes.count
        var starts: [(startCodePos: Int, payloadPos: Int)] = []
        var i = 0
        while i + 3 <= n {
            if bytes[i] == 0 && bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 {
                    starts.append((i, i + 3))
                    i += 3
                    continue
                } else if i + 4 <= n && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                    starts.append((i, i + 4))
                    i += 4
                    continue
                }
            }
            i += 1
        }
        guard !starts.isEmpty else { return [] }
        var out: [NalUnit] = []
        out.reserveCapacity(starts.count)
        for idx in 0..<starts.count {
            let begin = starts[idx].payloadPos
            let end = (idx + 1 < starts.count) ? starts[idx + 1].startCodePos : n
            if end > begin {
                out.append(NalUnit(Data(bytes[begin..<end])))
            }
        }
        return out
    }

    /// Convert NAL units into 4-byte big-endian length-prefixed format (AVCC / HVCC).
    public static func toLengthPrefixed(_ nals: [NalUnit]) -> Data {
        var out = Data()
        for nal in nals {
            var len = UInt32(nal.data.count).bigEndian
            withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
            out.append(nal.data)
        }
        return out
    }

    /// H.264 NAL unit type (lower 5 bits of first byte).
    public static func h264NalType(_ nal: NalUnit) -> UInt8? {
        guard let b = nal.data.first else { return nil }
        return b & 0x1F
    }

    /// HEVC NAL unit type (bits 1..6 of first byte).
    public static func hevcNalType(_ nal: NalUnit) -> UInt8? {
        guard let b = nal.data.first else { return nil }
        return (b >> 1) & 0x3F
    }
}
