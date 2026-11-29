import AppKit

/// Menu bar status item (`NSStatusItem`) keeping the app alive in the background
/// when the launcher window is closed (`close_to_tray`).
final class TrayController: NSObject {
    private let statusItem: NSStatusItem
    private let onShow: () -> Void
    private let onQuit: () -> Void

    init(onShow: @escaping () -> Void, onQuit: @escaping () -> Void) {
        self.onShow = onShow
        self.onQuit = onQuit
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "display", accessibilityDescription: "NyaRemoteControl")
            button.toolTip = "NyaRemoteControl"
        }

        let menu = NSMenu()
        let showItem = NSMenuItem(title: "打开 NyaRemoteControl", action: #selector(handleShow), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        statusItem.menu = menu
    }

    @objc private func handleShow() { onShow() }
    @objc private func handleQuit() { onQuit() }
}
