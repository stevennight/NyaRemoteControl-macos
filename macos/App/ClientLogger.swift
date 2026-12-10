import Foundation

/// Writes timestamped client logs to `~/Library/Logs/NyaRemoteControl/client.log`
/// (with simple 5 MB rotation) and mirrors to `NSLog`.
enum ClientLogger {
    private static let queue = DispatchQueue(label: "com.nyaremote.client.logger")
    private static let logDir: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/NyaRemoteControl", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    private static let logFile: URL = logDir.appendingPathComponent("client.log")
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func log(_ message: String) {
        NSLog("%@", message)
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        queue.async {
            rotateIfNeeded()
            guard let data = line.data(using: .utf8) else { return }
            if FileManager.default.fileExists(atPath: logFile.path) {
                if let fh = try? FileHandle(forWritingTo: logFile) {
                    _ = try? fh.seekToEnd()
                    try? fh.write(contentsOf: data)
                    try? fh.close()
                }
            } else {
                try? data.write(to: logFile)
            }
        }
    }

    private static func rotateIfNeeded() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: logFile.path),
              let size = attrs[.size] as? UInt64,
              size > 5 * 1024 * 1024 else { return }
        let backup = logDir.appendingPathComponent("client.log.1")
        try? FileManager.default.removeItem(at: backup)
        try? FileManager.default.moveItem(at: logFile, to: backup)
    }
}
