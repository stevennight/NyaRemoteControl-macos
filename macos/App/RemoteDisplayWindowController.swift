import AppKit
import CoreVideo
import NyaMacCore

struct RemoteDisplayItem {
    let id: UInt32
    let name: String
    let width: Int
    let height: Int
    let primary: Bool
}

/// One remote display window (one per active display `slot`), hosting:
/// - `MetalVideoView` for zero-copy aspect-ratio-preserving HDR/SDR rendering
/// - Floating top toolbar (display switcher, mode, relative mouse, mic, send file, Ctrl+Alt+Del, fullscreen, disconnect)
/// - Remote cursor shape rendering (`NSCursor`)
/// - `Ctrl+Option+Shift+...` session hotkeys & drag-and-drop file upload
final class RemoteDisplayWindowController: NSWindowController, NSWindowDelegate {
    let slot: UInt32
    let videoView: MetalVideoView
    private let session: NyaSessionClient
    private let toolbarPanel: NSVisualEffectView
    private let titleLabel: NSTextField
    private let statsLabel: NSTextField
    private let displayPopup: NSPopUpButton
    private let micButton: NSButton
    private var displays: [RemoteDisplayItem] = []
    private var cursorCache: [UInt32: NSCursor] = [:]
    var swapCmdCtrl: Bool = false
    var relativeMouse: Bool = false
    var micEnabled: Bool = false
    var onMicToggle: ((Bool) -> Void)?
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
        self.toolbarPanel = NSVisualEffectView(frame: NSRect(x: 200, y: 716, width: 880, height: 36))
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

        self.displayPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        self.displayPopup.controlSize = .small
        self.displayPopup.addItem(withTitle: "主显示器")

        self.micButton = NSButton(title: "麦克风", target: nil, action: nil)
        self.micButton.bezelStyle = .rounded
        self.micButton.controlSize = .small

        super.init(window: win)
        win.delegate = self

        self.displayPopup.target = self
        self.displayPopup.action = #selector(displaySelected)
        self.micButton.target = self
        self.micButton.action = #selector(toggleMic)

        let stack = NSStackView(views: [
            titleLabel,
            statsLabel,
            displayPopup,
            makeToolbarButton("办公/游戏", action: #selector(toggleMode)),
            makeToolbarButton("相对鼠标", action: #selector(toggleRelativeMouse)),
            micButton,
            makeToolbarButton("发文件", action: #selector(pickAndSendFiles)),
            makeToolbarButton("Ctrl+Alt+Del", action: #selector(sendSas)),
            makeToolbarButton("全屏", action: #selector(toggleFullscreen)),
            makeToolbarButton("断开", action: #selector(disconnectClicked)),
        ])
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)
        stack.frame = toolbarPanel.bounds
        stack.autoresizingMask = [.width, .height]
        toolbarPanel.addSubview(stack)
        root.addSubview(toolbarPanel)

        root.onHotkey = { [weak self] keyCode in
            self?.handleSessionHotkey(keyCode) ?? false
        }
        root.onKeyEvent = { [weak self] keyCode, down in
            guard let self else { return }
            if let sc = KeyMap.macToScancode(keyCode, swapCmdCtrl: self.swapCmdCtrl) {
                self.session.sendKey(scancode: sc.code, extended: sc.extended, down: down)
            }
        }
        root.onMouseMove = { [weak self] pt, dx, dy in
            guard let self else { return }
            if self.relativeMouse {
                self.session.sendMouseRel(dx: Int32(dx), dy: Int32(dy))
            } else {
                let rect = self.videoView.videoRectInBounds()
                guard rect.width > 0 && rect.height > 0 else { return }
                let nx = max(0, min(1, (pt.x - rect.origin.x) / rect.width))
                let ny = max(0, min(1, 1.0 - (pt.y - rect.origin.y) / rect.height))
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
            self?.sendFilePaths(paths)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private func makeToolbarButton(_ title: String, action: Selector) -> NSButton {
        let btn = NSButton(title: title, target: self, action: action)
        btn.bezelStyle = .rounded
        btn.controlSize = .small
        return btn
    }

    func updateDisplays(_ items: [RemoteDisplayItem]) {
        self.displays = items
        DispatchQueue.main.async {
            self.displayPopup.removeAllItems()
            if items.isEmpty {
                self.displayPopup.addItem(withTitle: "主显示器")
                return
            }
            for (idx, d) in items.enumerated() {
                let label = "屏 \(idx + 1) (\(d.width)×\(d.height))"
                self.displayPopup.addItem(withTitle: label)
            }
        }
    }

    func updateCursorShape(id: UInt32, width: Int, height: Int, hotX: Int, hotY: Int, rgba: Data) {
        guard width > 0, height > 0, rgba.count >= width * height * 4 else { return }
        DispatchQueue.main.async {
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: width,
                pixelsHigh: height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: width * 4,
                bitsPerPixel: 32
            ), let dst = rep.bitmapData else { return }
            rgba.copyBytes(to: dst, count: width * height * 4)
            let img = NSImage(size: NSSize(width: width, height: height))
            img.addRepresentation(rep)
            let hot = NSPoint(x: max(0, min(width - 1, hotX)), y: max(0, min(height - 1, hotY)))
            self.cursorCache[id] = NSCursor(image: img, hotSpot: hot)
        }
    }

    func updateCursorState(shapeId: UInt32, visible: Bool) {
        DispatchQueue.main.async {
            guard !self.relativeMouse, self.window?.isKeyWindow == true else { return }
            if !visible {
                NSCursor.hide()
                return
            }
            NSCursor.unhide()
            if let cur = self.cursorCache[shapeId] {
                cur.set()
            }
        }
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

    @objc private func displaySelected() {
        let idx = displayPopup.indexOfSelectedItem
        guard idx >= 0 && idx < displays.count else { return }
        session.switchDisplay(slot: slot, displayId: displays[idx].id)
    }

    @objc private func toggleMode() {
        isGameMode.toggle()
        session.setMode(isGameMode ? "game" : "office")
    }

    @objc private func toggleRelativeMouse() {
        relativeMouse.toggle()
        CGAssociateMouseAndMouseCursorPosition(boolean_t(relativeMouse ? 0 : 1))
        if relativeMouse { NSCursor.hide() } else { NSCursor.unhide() }
    }

    @objc private func toggleMic() {
        micEnabled.toggle()
        micButton.title = micEnabled ? "麦克风(开)" : "麦克风"
        onMicToggle?(micEnabled)
    }

    @objc private func pickAndSendFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            sendFilePaths(panel.urls.map { $0.path })
        }
    }

    private func sendFilePaths(_ paths: [String]) {
        guard !paths.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: paths),
              let json = String(data: data, encoding: .utf8) else { return }
        session.sendFiles(pathsJson: json)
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

    /// Ctrl + Option + Shift + Key hotkeys (matching Windows Ctrl+Alt+Shift+...)
    private func handleSessionHotkey(_ keyCode: UInt16) -> Bool {
        switch keyCode {
        case 0x11: // T: toggle toolbar visibility
            toolbarPanel.isHidden.toggle()
            return true
        case 0x2E: // M: office/game mode
            toggleMode()
            return true
        case 0x0F: // R: relative mouse
            toggleRelativeMouse()
            return true
        case 0x03: // F: fullscreen
            toggleFullscreen()
            return true
        case 0x02: // D: Ctrl+Alt+Del
            sendSas()
            return true
        case 0x07: // X: disconnect
            disconnectClicked()
            return true
        default:
            return false
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        session.sendReleaseAll()
    }

    func windowWillClose(_ notification: Notification) {
        if relativeMouse {
            CGAssociateMouseAndMouseCursorPosition(1)
            NSCursor.unhide()
            relativeMouse = false
        }
        if slot == 0 {
            onDisconnect?()
        } else {
            session.stopStream(slot: slot)
        }
    }
}

/// Captures keyboard, mouse, scroll, session hotkeys, and drag-and-drop file events over the video view.
private final class RemoteInputContainerView: NSView {
    var onHotkey: ((UInt16) -> Bool)?
    var onKeyEvent: ((UInt16, Bool) -> Void)?
    var onMouseMove: ((NSPoint, CGFloat, CGFloat) -> Void)?
    var onMouseButton: ((UInt32, Bool) -> Void)?
    var onWheel: ((Int32, Int32) -> Void)?
    var onFilesDropped: (([String]) -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.control, .option, .shift])
        if mods == [.control, .option, .shift], onHotkey?(event.keyCode) == true {
            return
        }
        onKeyEvent?(event.keyCode, true)
    }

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
        onMouseMove?(p, event.deltaX, event.deltaY)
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
