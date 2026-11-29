import AppKit
import CoreVideo
import NyaMacCore

/// One remote display window (one per active display `slot`), hosting:
/// - `MetalVideoView` for zero-copy HDR/SDR rendering
/// - Hoverable floating top toolbar (mode, relative mouse, keyboard capture, fullscreen, disconnect)
/// - Drag-and-drop file upload to the remote host
/// - Keyboard & mouse event forwarding
final class RemoteDisplayWindowController: NSWindowController, NSWindowDelegate {
    let slot: UInt32
    let videoView: MetalVideoView
    private let session: NyaSessionClient
    private let toolbarPanel: NSVisualEffectView
    private let titleLabel: NSTextField
    private let statsLabel: NSTextField
    var swapCmdCtrl: Bool = false
    var relativeMouse: Bool = false
    var onDisconnect: (() -> Void)?

    init(slot: UInt32, hostTitle: String, session: NyaSessionClient, swapCmdCtrl: Bool) {
        self.slot = slot
        self.session = session
        self.swapCmdCtrl = swapCmdCtrl

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = slot == 0 ? hostTitle : "\(hostTitle) — 显示器 \(slot + 1)"
        win.center()
        win.acceptsMouseMovedEvents = true
        win.collectionBehavior = [.fullScreenPrimary]

        let root = RemoteInputContainerView(frame: win.contentView!.bounds)
        root.autoresizingMask = [.width, .height]
        win.contentView = root

        self.videoView = MetalVideoView(frame: root.bounds)
        self.videoView.autoresizingMask = [.width, .height]
        root.addSubview(self.videoView)

        // Floating pill toolbar at top center
        self.toolbarPanel = NSVisualEffectView(frame: NSRect(x: 340, y: 716, width: 600, height: 36))
        self.toolbarPanel.material = .hudWindow
        self.toolbarPanel.blendingMode = .withinWindow
        self.toolbarPanel.wantsLayer = true
        self.toolbarPanel.layer?.cornerRadius = 10
        self.toolbarPanel.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin]

        self.titleLabel = NSTextField(labelWithString: hostTitle)
        self.titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        self.titleLabel.textColor = .labelColor

        self.statsLabel = NSTextField(labelWithString: "-- ms")
        self.statsLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        self.statsLabel.textColor = .secondaryLabelColor

        super.init(window: win)
        win.delegate = self

        let stack = NSStackView(views: [
            titleLabel,
            statsLabel,
            makeToolbarButton("办公/游戏", action: #selector(toggleMode)),
            makeToolbarButton("相对鼠标", action: #selector(toggleRelativeMouse)),
            makeToolbarButton("Ctrl+Alt+Del", action: #selector(sendSas)),
            makeToolbarButton("全屏", action: #selector(toggleFullscreen)),
            makeToolbarButton("断开", action: #selector(disconnectClicked)),
        ])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 12)
        stack.frame = toolbarPanel.bounds
        stack.autoresizingMask = [.width, .height]
        toolbarPanel.addSubview(stack)
        root.addSubview(toolbarPanel)

        root.onKeyEvent = { [weak self] keyCode, down in
            guard let self else { return }
            if let sc = KeyMap.macToScancode(keyCode, swapCmdCtrl: self.swapCmdCtrl) {
                self.session.sendKey(scancode: sc.code, extended: sc.extended, down: down)
            }
        }
        root.onMouseMove = { [weak self] pt, dx, dy, bounds in
            guard let self else { return }
            if self.relativeMouse {
                self.session.sendMouseRel(dx: Int32(dx), dy: Int32(dy))
            } else if bounds.width > 0 && bounds.height > 0 {
                let nx = max(0, min(1, pt.x / bounds.width))
                let ny = max(0, min(1, 1.0 - pt.y / bounds.height))
                self.session.sendMouseAbs(
                    x: UInt32(nx * 65535.0),
                    y: UInt32(ny * 65535.0),
                    slot: self.slot
                )
            }
        }
        root.onMouseButton = { [weak self] btn, down in
            self?.session.sendMouseButton(btn, down: down)
        }
        root.onWheel = { [weak self] dx, dy in
            self?.session.sendWheel(dx: dx, dy: dy)
        }
        root.onFilesDropped = { [weak self] paths in
            guard let data = try? JSONSerialization.data(withJSONObject: paths),
                  let json = String(data: data, encoding: .utf8) else { return }
            self?.session.sendFiles(pathsJson: json)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private func makeToolbarButton(_ title: String, action: Selector) -> NSButton {
        let btn = NSButton(title: title, target: self, action: action)
        btn.bezelStyle = .rounded
        btn.controlSize = .small
        return btn
    }

    private var lastFps: Int = 0
    private var lastBitrateKbps: Int = 0
    private var lastRttMs: Double = 0

    func updateStats(fps: Int, bitrateKbps: Int, rttMs: Double) {
        lastFps = fps
        lastBitrateKbps = bitrateKbps
        if rttMs > 0 { lastRttMs = rttMs }
        renderStatsLabel()
    }

    func updateRtt(rttMs: Double) {
        lastRttMs = rttMs
        renderStatsLabel()
    }

    private func renderStatsLabel() {
        DispatchQueue.main.async {
            self.statsLabel.stringValue = String(format: "%d fps · %.1f Mbps · %.0f ms", self.lastFps, Double(self.lastBitrateKbps) / 1000.0, self.lastRttMs)
        }
    }

    private var isGameMode = false

    @objc private func toggleMode() {
        isGameMode.toggle()
        session.setMode(isGameMode ? "game" : "office")
    }

    @objc private func toggleRelativeMouse() {
        relativeMouse.toggle()
        CGAssociateMouseAndMouseCursorPosition(boolean_t(relativeMouse ? 0 : 1))
        if relativeMouse { NSCursor.hide() } else { NSCursor.unhide() }
    }

    @objc private func sendSas() {
        session.sendSas()
    }

    @objc private func toggleFullscreen() {
        window?.toggleFullScreen(nil)
    }

    @objc private func disconnectClicked() {
        close()
    }

    func windowWillClose(_ notification: Notification) {
        if relativeMouse {
            CGAssociateMouseAndMouseCursorPosition(1)
            NSCursor.unhide()
            relativeMouse = false
        }
        if slot == 0 {
            onDisconnect?()
        }
    }
}

/// Captures keyboard, mouse, scroll, and drag-and-drop file events over the video view.
private final class RemoteInputContainerView: NSView {
    var onKeyEvent: ((UInt16, Bool) -> Void)?
    var onMouseMove: ((NSPoint, CGFloat, CGFloat, NSRect) -> Void)?
    var onMouseButton: ((UInt32, Bool) -> Void)?
    var onWheel: ((Int32, Int32) -> Void)?
    var onFilesDropped: (([String]) -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func keyDown(with event: NSEvent) { onKeyEvent?(event.keyCode, true) }
    override func keyUp(with event: NSEvent) { onKeyEvent?(event.keyCode, false) }
    override func flagsChanged(with event: NSEvent) {
        let down: Bool
        switch event.keyCode {
        case 0x38, 0x3C: down = event.modifierFlags.contains(.shift)
        case 0x3B, 0x3E: down = event.modifierFlags.contains(.control)
        case 0x3A, 0x3D: down = event.modifierFlags.contains(.option)
        case 0x37, 0x36: down = event.modifierFlags.contains(.command)
        case 0x39: down = event.modifierFlags.contains(.capsLock)
        default: down = false
        }
        onKeyEvent?(event.keyCode, down)
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        onMouseMove?(p, event.deltaX, event.deltaY, bounds)
    }
    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func rightMouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func otherMouseDragged(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self); onMouseButton?(1, true) }
    override func mouseUp(with event: NSEvent) { onMouseButton?(1, false) }
    override func rightMouseDown(with event: NSEvent) { onMouseButton?(2, true) }
    override func rightMouseUp(with event: NSEvent) { onMouseButton?(2, false) }
    override func otherMouseDown(with event: NSEvent) { onMouseButton?(UInt32(event.buttonNumber == 2 ? 3 : 4), true) }
    override func otherMouseUp(with event: NSEvent) { onMouseButton?(UInt32(event.buttonNumber == 2 ? 3 : 4), false) }

    override func scrollWheel(with event: NSEvent) {
        let dx = Int32(event.scrollingDeltaX * (event.hasPreciseScrollingDeltas ? 4.0 : 120.0))
        let dy = Int32(event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 4.0 : 120.0))
        onWheel?(dx, dy)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] else {
            return false
        }
        let paths = urls.map { $0.path }
        if !paths.isEmpty {
            onFilesDropped?(paths)
            return true
        }
        return false
    }
}
