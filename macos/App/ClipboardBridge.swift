import AppKit
import NyaMacCore

/// Bidirectional macOS `NSPasteboard` bridge (text, CF_DIB images, and file offers).
final class ClipboardBridge {
    private let session: NyaSessionClient
    private var timer: Timer?
    private var lastChangeCount: Int
    private var suppressNext = false

    init(session: NyaSessionClient) {
        self.session = session
        self.lastChangeCount = NSPasteboard.general.changeCount
    }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            self?.pollLocalPasteboard()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func applyRemoteText(_ text: String) {
        DispatchQueue.main.async {
            self.suppressNext = true
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
            self.lastChangeCount = pb.changeCount
        }
    }

    func applyRemoteDibImage(_ dib: Data) {
        guard let img = DibCodec.decodeDib(dib) else { return }
        DispatchQueue.main.async {
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: img.width,
                pixelsHigh: img.height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: img.width * 4,
                bitsPerPixel: 32
            ), let dst = rep.bitmapData else { return }
            img.rgba.copyBytes(to: dst, count: img.rgba.count)
            guard let png = rep.representation(using: .png, properties: [:]) else { return }
            self.suppressNext = true
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setData(png, forType: .png)
            self.lastChangeCount = pb.changeCount
        }
    }

    func applyRemoteFiles(_ paths: [String]) {
        let urls = paths.map { URL(fileURLWithPath: $0) as NSURL }
        guard !urls.isEmpty else { return }
        DispatchQueue.main.async {
            self.suppressNext = true
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects(urls)
            self.lastChangeCount = pb.changeCount
        }
    }

    private func pollLocalPasteboard() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChangeCount else { return }
        lastChangeCount = pb.changeCount
        if suppressNext {
            suppressNext = false
            return
        }

        if let urls = pb.readObjects(forClasses: [NSURL.self]) as? [URL], !urls.isEmpty {
            let paths = urls.filter { $0.isFileURL }.map { $0.path }
            if !paths.isEmpty,
               let data = try? JSONSerialization.data(withJSONObject: paths),
               let json = String(data: data, encoding: .utf8) {
                session.offerClipboardFiles(pathsJson: json)
                return
            }
        }
        if let str = pb.string(forType: .string), !str.isEmpty {
            session.setClipboardText(str)
            return
        }
        if let img = NSImage(pasteboard: pb),
           let tiff = img.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let rgba = extractRgba(rep),
           let dib = DibCodec.encodeDib(from: rgba) {
            session.setClipboardImageDib(dib)
        }
    }

    private func extractRgba(_ rep: NSBitmapImageRep) -> DibCodec.RgbaImage? {
        let w = rep.pixelsWide
        let h = rep.pixelsHigh
        guard w > 0, h > 0, let cg = rep.cgImage else { return nil }
        var data = Data(count: w * h * 4)
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? DibCodec.RgbaImage(width: w, height: h, rgba: data) : nil
    }
}
