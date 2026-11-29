import AppKit

/// Entry point for `nya-host-agent` (runs as Aqua / LoginWindow LaunchAgent).
/// Coordinates ScreenCaptureKit, VideoToolboxEncoder, InputInjector and
/// VirtualDisplayAndPrivacy on behalf of `nya-host-daemon`.
let agentApp = NSApplication.shared
agentApp.setActivationPolicy(.prohibited)

let injector = InputInjector()
let privacy = VirtualDisplayAndPrivacy()
let hasScreenRecording = CGPreflightScreenCaptureAccess()
let hasAccessibility = AXIsProcessTrusted()

NSLog("nya-host-agent started (screenRecording=\(hasScreenRecording), accessibility=\(hasAccessibility), virtualDisplay=\(VirtualDisplayAndPrivacy.isVirtualDisplaySupported))")

if CommandLine.arguments.contains("--check") {
    print("screenRecording=\(hasScreenRecording) accessibility=\(hasAccessibility) virtualDisplay=\(VirtualDisplayAndPrivacy.isVirtualDisplaySupported)")
    exit(0)
}

agentApp.run()
