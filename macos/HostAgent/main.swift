import AppKit
import CoreGraphics

/// Entry point for `nya-host-agent` (runs as Aqua / LoginWindow LaunchAgent).
/// Bridges `ScreenCaptureEngine` + `VideoToolboxEncoder` + `InputInjector`
/// to `nya-host-daemon` over `/var/run/nyaremote-agent.sock`.
let agentApp = NSApplication.shared
agentApp.setActivationPolicy(.prohibited)

let hasScreenRecording = CGPreflightScreenCaptureAccess()
let hasAccessibility = AXIsProcessTrusted()

NSLog("nya-host-agent started (screenRecording=\(hasScreenRecording), accessibility=\(hasAccessibility), virtualDisplay=\(VirtualDisplayAndPrivacy.isVirtualDisplaySupported))")

if CommandLine.arguments.contains("--check") {
    print("screenRecording=\(hasScreenRecording) accessibility=\(hasAccessibility) virtualDisplay=\(VirtualDisplayAndPrivacy.isVirtualDisplaySupported)")
    exit(0)
}

let agentSock = ProcessInfo.processInfo.environment["NYA_AGENT_SOCK"] ?? "/var/run/nyaremote-agent.sock"
let bridge = DaemonBridge(socketPath: agentSock)
let capture = ScreenCaptureEngine()
let injector = InputInjector()
let privacy = VirtualDisplayAndPrivacy()

var encoder: VideoToolboxEncoder?
var forceNextKeyframe = false
var lastCursorPt = CGPoint(x: 100, y: 100)
var activeCodecByte: UInt8 = 2 // HEVC

bridge.onStartCapture = { cfg in
    let fps = cfg["fps"] as? Int ?? 60
    let hevc = cfg["hevc"] as? Bool ?? true
    let bitrate = cfg["bitrate_bps"] as? Int ?? 8_000_000
    activeCodecByte = hevc ? 2 : 1
    injector.wakeDisplay()

    Task {
        await capture.stop()
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        let w = Int32(max(640, Int(mainBounds.width)))
        let h = Int32(max(480, Int(mainBounds.height)))
        do {
            let enc = try VideoToolboxEncoder(width: w, height: h, hevc: hevc, bitrateBps: bitrate)
            enc.onEncodedFrame = { annexB, isKey, tsUs in
                bridge.sendVideoFrame(
                    width: UInt32(w),
                    height: UInt32(h),
                    codec: activeCodecByte,
                    isKeyframe: isKey,
                    tsUs: tsUs,
                    annexB: annexB
                )
            }
            encoder = enc
            capture.onVideoBuffer = { pb, pts in
                let fk = forceNextKeyframe
                forceNextKeyframe = false
                encoder?.encode(pixelBuffer: pb, pts: pts, forceKeyframe: fk)
            }
            try await capture.start(fps: fps, captureAudio: true)
            NSLog("nya-host-agent capture started (%dx%d @ %dfps, hevc=%d)", w, h, fps, hevc ? 1 : 0)
        } catch {
            NSLog("nya-host-agent capture start failed: %@", error.localizedDescription)
        }
    }
}

bridge.onStopCapture = {
    Task {
        await capture.stop()
        encoder = nil
        privacy.setPrivacyOverlay(enabled: false)
        privacy.setBlockLocalInput(enabled: false)
    }
}

bridge.onForceKeyframe = {
    forceNextKeyframe = true
}

bridge.onInputEvent = { ev in
    guard let kind = ev["kind"] as? String else { return }
    let bounds = CGDisplayBounds(CGMainDisplayID())
    switch kind {
    case "mouse_abs":
        let nx = UInt32(ev["x"] as? Int ?? 0)
        let ny = UInt32(ev["y"] as? Int ?? 0)
        lastCursorPt = CGPoint(
            x: bounds.origin.x + (CGFloat(nx) / 65535.0) * bounds.width,
            y: bounds.origin.y + (CGFloat(ny) / 65535.0) * bounds.height
        )
        injector.moveMouseAbs(normX: nx, normY: ny, displayBounds: bounds)
    case "mouse_btn":
        let btn = UInt32(ev["button"] as? Int ?? 1)
        let down = ev["down"] as? Bool ?? false
        injector.mouseButton(btn, down: down, at: lastCursorPt)
    case "wheel":
        let dx = Int32(ev["dx"] as? Int ?? 0)
        let dy = Int32(ev["dy"] as? Int ?? 0)
        injector.scroll(dx: dx, dy: dy)
    case "key":
        let sc = UInt32(ev["scancode"] as? Int ?? 0)
        let ext = ev["extended"] as? Bool ?? false
        let down = ev["down"] as? Bool ?? false
        injector.key(scancode: sc, extended: ext, down: down)
    case "text":
        if let text = ev["text"] as? String {
            injector.typeUnicode(text)
        }
    default:
        break
    }
}

bridge.start()
agentApp.run()
