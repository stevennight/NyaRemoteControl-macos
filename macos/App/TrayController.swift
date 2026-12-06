import AppKit

/// Menu bar status item (`NSStatusItem`) with a crisp monochrome template
/// cat-ear monitor icon matching the official NyaRemoteControl mark.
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
            button.image = Self.makeCatMonitorTemplateIcon()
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

    /// Vector template icon (18x18pt) using the same 108-unit coordinates as `common/scripts/gen-icons.py`.
    private static func makeCatMonitorTemplateIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: true) { rect in
            NSColor.black.setFill()
            // Map 24..84 (60 units) -> 0..18pt
            let view0: CGFloat = 24.0
            let scale = rect.width / 60.0
            func pt(_ u: CGFloat, _ v: CGFloat) -> NSPoint {
                NSPoint(x: (u - view0) * scale, y: (v - view0) * scale)
            }
            func poly(_ coords: [(CGFloat, CGFloat)]) -> NSBezierPath {
                let p = NSBezierPath()
                if let first = coords.first {
                    p.move(to: pt(first.0, first.1))
                    for c in coords.dropFirst() { p.line(to: pt(c.0, c.1)) }
                    p.close()
                }
                return p
            }

            // Monitor bezel with hollow screen (even-odd winding)
            let bezel = NSBezierPath()
            let outer = NSRect(
                x: (28 - view0) * scale,
                y: (36 - view0) * scale,
                width: 52 * scale,
                height: 32 * scale
            )
            let inner = NSRect(
                x: (34 - view0) * scale,
                y: (40 - view0) * scale,
                width: 40 * scale,
                height: 22 * scale
            )
            bezel.appendRoundedRect(outer, xRadius: 4 * scale, yRadius: 4 * scale)
            bezel.appendRect(inner)
            bezel.windingRule = .evenOdd
            bezel.fill()

            // Cat ears
            poly([(36, 38), (41, 26), (47, 38)]).fill()
            poly([(61, 38), (67, 26), (72, 38)]).fill()

            // Stand & base
            poly([(48, 68), (60, 68), (62, 76), (46, 76)]).fill()
            NSBezierPath(rect: NSRect(
                x: (42 - view0) * scale,
                y: (76 - view0) * scale,
                width: 24 * scale,
                height: 3.5 * scale
            )).fill()

            // Cursor inside screen
            poly([(50, 44), (50, 58), (53.5, 54.5), (56, 60), (58.5, 59), (56, 53.5), (61, 53.5)]).fill()
            return true
        }
        img.isTemplate = true
        return img
    }
}
