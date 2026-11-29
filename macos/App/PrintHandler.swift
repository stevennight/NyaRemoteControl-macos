import AppKit

/// Handles remote PDF print jobs received from the host (`FILE_PURPOSE_PRINT`).
enum PrintHandler {
    static func handle(pdfUrl: URL, mode: String) {
        switch mode {
        case "save":
            return
        case "open":
            NSWorkspace.shared.open(pdfUrl)
        default: // "print" -> submit directly to macOS default CUPS printer via `lpr`
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/lpr")
            proc.arguments = [pdfUrl.path]
            do {
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus != 0 {
                    NSWorkspace.shared.open(pdfUrl)
                }
            } catch {
                NSWorkspace.shared.open(pdfUrl)
            }
        }
    }
}
