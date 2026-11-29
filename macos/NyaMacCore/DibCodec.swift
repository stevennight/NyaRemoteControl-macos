import Foundation

/// Minimal 32-bit BGRA CF_DIB (BITMAPINFOHEADER + bottom-up pixels) codec
/// for bidirectional clipboard image sync with Windows hosts.
public enum DibCodec {
    public struct RgbaImage: Equatable {
        public let width: Int
        public let height: Int
        /// Row-major top-down RGBA8888 bytes (`width * height * 4`).
        public let rgba: Data

        public init(width: Int, height: Int, rgba: Data) {
            self.width = width
            self.height = height
            self.rgba = rgba
        }
    }

    public static func encodeDib(from img: RgbaImage) -> Data? {
        guard img.width > 0, img.height > 0, img.rgba.count == img.width * img.height * 4 else {
            return nil
        }
        let headerSize: UInt32 = 40
        let pixelBytes = img.width * img.height * 4
        var out = Data(capacity: Int(headerSize) + pixelBytes)
        out.appendLE(headerSize)
        out.appendLE(Int32(img.width))
        out.appendLE(Int32(img.height)) // positive = bottom-up
        out.appendLE(UInt16(1))         // planes
        out.appendLE(UInt16(32))        // bpp
        out.appendLE(UInt32(0))         // BI_RGB
        out.appendLE(UInt32(pixelBytes))
        out.appendLE(Int32(0))          // xPelsPerMeter
        out.appendLE(Int32(0))          // yPelsPerMeter
        out.appendLE(UInt32(0))         // clrUsed
        out.appendLE(UInt32(0))         // clrImportant

        img.rgba.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var rowBuf = [UInt8](repeating: 0, count: img.width * 4)
            for y in stride(from: img.height - 1, through: 0, by: -1) {
                let rowOff = y * img.width * 4
                for x in 0..<img.width {
                    let s = rowOff + x * 4
                    let d = x * 4
                    rowBuf[d + 0] = base[s + 2] // B
                    rowBuf[d + 1] = base[s + 1] // G
                    rowBuf[d + 2] = base[s + 0] // R
                    rowBuf[d + 3] = base[s + 3] // A
                }
                out.append(contentsOf: rowBuf)
            }
        }
        return out
    }

    public static func decodeDib(_ data: Data) -> RgbaImage? {
        guard data.count >= 40 else { return nil }
        let headerSize = Int(data.readLE(UInt32.self, at: 0))
        guard headerSize >= 40, data.count >= headerSize else { return nil }
        let width = Int(data.readLE(Int32.self, at: 4))
        let rawHeight = Int(data.readLE(Int32.self, at: 8))
        let bpp = Int(data.readLE(UInt16.self, at: 14))
        let compression = data.readLE(UInt32.self, at: 16)
        guard width > 0, rawHeight != 0, bpp == 32 || bpp == 24, compression == 0 || compression == 3 else {
            return nil
        }
        let height = abs(rawHeight)
        let topDown = rawHeight < 0
        let srcStride = ((width * (bpp / 8) + 3) / 4) * 4
        let pixelOffset = headerSize + (compression == 3 && headerSize == 40 ? 12 : 0)
        guard data.count >= pixelOffset + srcStride * height else { return nil }

        var rgba = Data(count: width * height * 4)
        data.withUnsafeBytes { srcRaw in
            rgba.withUnsafeMutableBytes { dstRaw in
                guard let src = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let dst = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let bytesPerPixel = bpp / 8
                for y in 0..<height {
                    let srcY = topDown ? y : (height - 1 - y)
                    let sRow = pixelOffset + srcY * srcStride
                    let dRow = y * width * 4
                    for x in 0..<width {
                        let s = sRow + x * bytesPerPixel
                        let d = dRow + x * 4
                        dst[d + 0] = src[s + 2] // R
                        dst[d + 1] = src[s + 1] // G
                        dst[d + 2] = src[s + 0] // B
                        dst[d + 3] = bytesPerPixel == 4 ? src[s + 3] : 255
                    }
                }
            }
        }
        return RgbaImage(width: width, height: height, rgba: rgba)
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    func readLE<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        var val: T = 0
        _ = Swift.withUnsafeMutableBytes(of: &val) { dst in
            copyBytes(to: dst, from: offset..<(offset + MemoryLayout<T>.size))
        }
        return T(littleEndian: val)
    }
}
