import Foundation

/// Unix domain socket client talking to `nya-host-daemon` (`/var/run/nyaremote-control.sock`)
/// to power the "本机" (Host) management page inside `common/web`.
final class HostDaemonClient {
    private let socketPaths: [String]

    init(socketPaths: [String] = ["/tmp/nyaremote-control.sock", "/var/run/nyaremote-control.sock"]) {
        self.socketPaths = socketPaths
    }

    func send(cmd: String, args: [String: Any] = [:]) -> Result<Any, Error> {
        for path in socketPaths {
            let res = sendOnce(socketPath: path, cmd: cmd, args: args)
            if case .success = res {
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
        _ = line.withCString { Darwin.write(fd, $0, strlen($0)) }

        var buf = [UInt8](repeating: 0, count: 65536)
        let n = Darwin.read(fd, &buf, buf.count)
        guard n > 0,
              let obj = try? JSONSerialization.jsonObject(with: Data(buf[0..<n])) as? [String: Any] else {
            return .failure(NSError(domain: "HostDaemon", code: 4, userInfo: [NSLocalizedDescriptionKey: "未收到服务响应"]))
        }
        if obj["ok"] as? Bool == true {
            return .success(obj["data"] ?? NSNull())
        }
        let msg = obj["error"] as? String ?? "未知错误"
        return .failure(NSError(domain: "HostDaemon", code: 5, userInfo: [NSLocalizedDescriptionKey: msg]))
    }
}
