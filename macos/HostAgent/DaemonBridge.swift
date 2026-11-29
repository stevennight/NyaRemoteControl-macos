import Foundation

/// Binary Unix domain socket bridge between `nya-host-agent` and `nya-host-daemon`.
/// Framing: `[u8 tag][u32 LE len][payload]`.
final class DaemonBridge {
    private let socketPath: String
    private var fd: Int32 = -1
    private let writeLock = NSLock()
    private var running = false

    var onStartCapture: (([String: Any]) -> Void)?
    var onStopCapture: (() -> Void)?
    var onForceKeyframe: (() -> Void)?
    var onInputEvent: (([String: Any]) -> Void)?

    init(socketPath: String) {
        self.socketPath = socketPath
    }

    func start() {
        running = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.runLoop()
        }
    }

    func stop() {
        running = false
        closeFd()
    }

    func sendVideoFrame(width: UInt32, height: UInt32, codec: UInt8, isKeyframe: Bool, tsUs: UInt64, annexB: Data) {
        var payload = Data(capacity: 18 + annexB.count)
        var w = width.littleEndian
        var h = height.littleEndian
        var ts = tsUs.littleEndian
        withUnsafeBytes(of: &w) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &h) { payload.append(contentsOf: $0) }
        payload.append(codec)
        payload.append(isKeyframe ? 1 : 0)
        withUnsafeBytes(of: &ts) { payload.append(contentsOf: $0) }
        payload.append(annexB)
        sendPacket(tag: 1, payload: payload)
    }

    private func sendPacket(tag: UInt8, payload: Data) {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard fd >= 0 else { return }
        var hdr = Data(capacity: 5)
        hdr.append(tag)
        var len = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &len) { hdr.append(contentsOf: $0) }
        _ = writeAll(fd, hdr)
        _ = writeAll(fd, payload)
    }

    private func runLoop() {
        while running {
            guard let sock = connectSocket() else {
                Thread.sleep(forTimeInterval: 1.0)
                continue
            }
            writeLock.lock()
            fd = sock
            writeLock.unlock()
            NSLog("nya-host-agent connected to daemon at %@", socketPath)

            while running {
                guard let hdr = readExact(sock, count: 5) else { break }
                let tag = hdr[0]
                var rawLen: UInt32 = 0
                _ = withUnsafeMutableBytes(of: &rawLen) { dst in
                    hdr.copyBytes(to: dst, from: 1..<5)
                }
                let len = Int(UInt32(littleEndian: rawLen))
                if len > 4 * 1024 * 1024 { break }
                let body = len > 0 ? (readExact(sock, count: len) ?? Data()) : Data()

                switch tag {
                case 10: // START_CAPTURE
                    let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                    onStartCapture?(obj)
                case 11: // STOP_CAPTURE
                    onStopCapture?()
                case 12: // FORCE_KEYFRAME
                    onForceKeyframe?()
                case 13: // INPUT_JSON
                    if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                        onInputEvent?(obj)
                    }
                default:
                    break
                }
            }

            onStopCapture?()
            closeFd()
            Thread.sleep(forTimeInterval: 1.0)
        }
    }

    private func connectSocket() -> Int32? {
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = socketPath.utf8CString
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            bytes.withUnsafeBytes { src in
                raw.copyBytes(from: src.prefix(min(raw.count - 1, src.count)))
            }
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(s, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc != 0 {
            close(s)
            return nil
        }
        return s
    }

    private func closeFd() {
        writeLock.lock()
        if fd >= 0 {
            close(fd)
            fd = -1
        }
        writeLock.unlock()
    }

    private func writeAll(_ sock: Int32, _ data: Data) -> Bool {
        var sent = 0
        let total = data.count
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            while sent < total {
                let n = Darwin.write(sock, base.advanced(by: sent), total - sent)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    private func readExact(_ sock: Int32, count: Int) -> Data? {
        var buf = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = Darwin.read(sock, &buf[got], count - got)
            if n <= 0 { return nil }
            got += n
        }
        return Data(buf)
    }
}
