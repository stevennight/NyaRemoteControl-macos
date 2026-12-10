import Foundation

/// Unix domain socket client talking to `nya-host-daemon` (`/var/run/nyaremote-control.sock`,
/// with `/tmp/nyaremote-control.sock` fallback for standalone development mode).
final class HostDaemonClient {
    private let socketPaths: [String]

    init(socketPaths: [String] = ["/var/run/nyaremote-control.sock", "/tmp/nyaremote-control.sock"]) {
        self.socketPaths = socketPaths
    }

    var isReachable: Bool {
        if case .success = send(cmd: "status_public") {
            return true
        }
        return false
    }

    func send(cmd: String, args: [String: Any] = [:]) -> Result<Any, Error> {
        for path in socketPaths {
            guard FileManager.default.fileExists(atPath: path) else { continue }
            let res = sendOnce(socketPath: path, cmd: cmd, args: args)
            if case .success = res {
                return res
            }
            if case .failure(let err as NSError) = res, err.code == 5 {
                // Daemon answered with an explicit application error; don't fall through.
                return res
            }
        }
        return .failure(NSError(domain: "HostDaemon", code: 2, userInfo: [NSLocalizedDescriptionKey: "本机被控服务未运行"]))
    }

    private func sendOnce(socketPath: String, cmd: String, args: [String: Any]) -> Result<Any, Error> {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return .failure(NSError(domain: "HostDaemon", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建 Unix Socket"]))
        }
        defer { close(fd) }

        var tv = timeval(tv_sec: 4, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = socketPath.utf8CString
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            bytes.withUnsafeBytes { src in
                let count = min(raw.count - 1, src.count)
                raw.copyBytes(from: src.prefix(count))
            }
        }

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            return .failure(NSError(domain: "HostDaemon", code: 2, userInfo: [NSLocalizedDescriptionKey: "本机被控服务未运行"]))
        }

        var payload = args
        payload["cmd"] = cmd
        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
              var line = String(data: jsonData, encoding: .utf8) else {
            return .failure(NSError(domain: "HostDaemon", code: 3, userInfo: [NSLocalizedDescriptionKey: "请求编码失败"]))
        }
        line.append("\n")
        let written = line.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            var off = 0
            while off < buf.count {
                let n = Darwin.write(fd, base.advanced(by: off), buf.count - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        } ?? false
        guard written else {
            return .failure(NSError(domain: "HostDaemon", code: 3, userInfo: [NSLocalizedDescriptionKey: "发送控制命令失败"]))
        }

        // Read until newline so large responses (e.g. inline QR SVG) never get truncated.
        var acc = Data()
        var chunk = [UInt8](repeating: 0, count: 16384)
        while acc.count < 512 * 1024 {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            acc.append(chunk, count: n)
            if acc.contains(0x0A) { break }
        }
        guard !acc.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: acc) as? [String: Any] else {
            return .failure(NSError(domain: "HostDaemon", code: 4, userInfo: [NSLocalizedDescriptionKey: "未收到服务响应"]))
        }
        if obj["ok"] as? Bool == true {
            return .success(obj["data"] ?? NSNull())
        }
        let msg = obj["error"] as? String ?? "未知错误"
        return .failure(NSError(domain: "HostDaemon", code: 5, userInfo: [NSLocalizedDescriptionKey: msg]))
    }
}
