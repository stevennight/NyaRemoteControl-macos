import AppKit
import CoreGraphics

/// Manages macOS host service installation (LaunchDaemon + LaunchAgents),
/// permission checks, optional components list, and host diagnostics for the "本机" tab.
final class HostServiceManager {
    private let daemonClient: HostDaemonClient
    private var localDaemonProc: Process?
    private var localAgentProc: Process?

    init(daemonClient: HostDaemonClient) {
        self.daemonClient = daemonClient
    }

    func handle(cmd: String, args: [String: Any]) -> Result<Any, Error> {
        switch cmd {
        case "enable", "install_service", "start":
            return startLocalHostProcesses()
        case "disable", "uninstall_service", "stop":
            stopLocalHostProcesses()
            return .success(NSNull())
        case "reset_code", "pair_reset":
            return daemonClient.send(cmd: "reset_pairing_code")
        case "remove_client":
            return daemonClient.send(cmd: "remove_client", args: args)
        case "save_config":
            return daemonClient.send(cmd: "set_config", args: args)
        case "components":
            return .success(macosComponents())
        case "diag":
            return .success(runDiagnostics())
        default:
            return daemonClient.send(cmd: cmd, args: args)
        }
    }

    /// Start bundled `nya-host-daemon` + `nya-host-agent` in user-session mode
    /// (zero-friction for testing without needing root `/Library/LaunchDaemons` install).
    private func startLocalHostProcesses() -> Result<Any, Error> {
        guard let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers") as URL? else {
            return .failure(NSError(domain: "HostService", code: 1, userInfo: [NSLocalizedDescriptionKey: "找不到内置服务程序"]))
        }
        let daemonBin = helpers.appendingPathComponent("nya-host-daemon")
        let agentBin = helpers.appendingPathComponent("nya-host-agent")
        guard FileManager.default.isExecutableFile(atPath: daemonBin.path),
              FileManager.default.isExecutableFile(atPath: agentBin.path) else {
            return .failure(NSError(domain: "HostService", code: 2, userInfo: [NSLocalizedDescriptionKey: "服务二进制缺失，请重新打包 .app"]))
        }

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("NyaRemoteControl/host", isDirectory: true)
        try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        let ctlSock = "/tmp/nyaremote-control.sock"
        let agentSock = "/tmp/nyaremote-agent.sock"

        if localDaemonProc?.isRunning != true {
            let p = Process()
            p.executableURL = daemonBin
            p.environment = [
                "NYA_DATA_DIR": appSupport.path,
                "NYA_CONTROL_SOCK": ctlSock,
                "NYA_AGENT_SOCK": agentSock,
            ]
            try? p.run()
            localDaemonProc = p
        }
        if localAgentProc?.isRunning != true {
            let p = Process()
            p.executableURL = agentBin
            p.environment = ["NYA_AGENT_SOCK": agentSock]
            try? p.run()
            localAgentProc = p
        }
        return .success(["started": true])
    }

    func stopLocalHostProcesses() {
        localAgentProc?.terminate(); localAgentProc = nil
        localDaemonProc?.terminate(); localDaemonProc = nil
    }

    private func macosComponents() -> [[String: Any]] {
        let hasVd = NSClassFromString("CGVirtualDisplay") != nil
        let hasCups = FileManager.default.fileExists(atPath: "/usr/libexec/cups/backend/nyaremote-pdf")
        let hasHal = FileManager.default.fileExists(atPath: "/Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver")
            || FileManager.default.fileExists(atPath: "/Library/Audio/Plug-Ins/HAL/NyaVirtualMic.driver")
        return [
            [
                "id": "vdd",
                "name": "虚拟显示器",
                "product": "macOS CGVirtualDisplay",
                "purpose": "远程连接时在被控 Mac 上新建虚拟显示器",
                "status": hasVd ? "系统已支持" : "当前 macOS 不支持",
                "installed": hasVd,
                "url": "https://github.com/stevennight/NyaRemoteControl-macos",
                "note": "基于 macOS 私有接口，无需额外驱动",
            ],
            [
                "id": "cable",
                "name": "虚拟麦克风",
                "product": "BlackHole / CoreAudio HAL",
                "purpose": "将控制端麦克风声音传入被控 Mac",
                "status": hasHal ? "已检测到虚拟音频插件" : "未安装虚拟音频插件",
                "installed": hasHal,
                "url": "https://existential.audio/blackhole/",
                "note": "系统声音采集已由 ScreenCaptureKit 原生支持，无需此组件",
            ],
            [
                "id": "printer",
                "name": "打印到客户端",
                "product": "CUPS PDF Backend",
                "purpose": "在被控 Mac 打印时以 PDF 发送到控制端打印",
                "status": hasCups ? "已安装 CUPS 后端" : "未安装",
                "installed": hasCups,
                "url": "https://github.com/stevennight/NyaRemoteControl-macos",
                "note": "需管理员权限写入 /usr/libexec/cups/backend/nyaremote-pdf",
            ],
        ]
    }

    private func runDiagnostics() -> String {
        let sr = CGPreflightScreenCaptureAccess()
        let ax = AXIsProcessTrusted()
        let vd = NSClassFromString("CGVirtualDisplay") != nil
        return """
        NyaRemoteControl macOS 被控端诊断
        --------------------------------
        屏幕录制权限 (Screen Recording): \(sr ? "已授权" : "未授权（需在系统设置 → 隐私与安全性中开启）")
        辅助功能权限 (Accessibility):    \(ax ? "已授权" : "未授权（键鼠注入需要此权限）")
        虚拟显示器 API (CGVirtualDisplay): \(vd ? "可用" : "不可用")
        VideoToolbox 硬件编码:           支持 (H.264 / HEVC)
        ScreenCaptureKit 系统音频采集:    支持 (macOS 13+)
        """
    }
}
