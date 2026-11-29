import AppKit
import CoreGraphics

/// Dynamic Objective-C runtime wrapper for macOS private `CGVirtualDisplay` API
/// and privacy screen simulation (blackout overlay + `CGEventTap` local input blocker).
final class VirtualDisplayAndPrivacy {
    private var virtualDisplays: [AnyObject] = []
    private var blackoutWindows: [NSWindow] = []
    private var eventTap: CFMachPort?

    /// Check whether the private `CGVirtualDisplay` class is available on this macOS version.
    static var isVirtualDisplaySupported: Bool {
        NSClassFromString("CGVirtualDisplay") != nil
    }

    /// Enable privacy blackout windows over all physical displays.
    func setPrivacyOverlay(enabled: Bool) {
        DispatchQueue.main.async {
            if !enabled {
                for w in self.blackoutWindows { w.close() }
                self.blackoutWindows.removeAll()
                return
            }
            if !self.blackoutWindows.isEmpty { return }
            for screen in NSScreen.screens {
                let win = NSWindow(
                    contentRect: screen.frame,
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
                win.backgroundColor = .black
                win.level = .screenSaver
                win.ignoresMouseEvents = true
                win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                win.orderFrontRegardless()
                self.blackoutWindows.append(win)
            }
        }
    }

    /// Block local hardware keyboard & mouse events while a remote operator has privacy mode enabled.
    func setBlockLocalInput(enabled: Bool) {
        if !enabled {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: false)
                eventTap = nil
            }
            return
        }
        guard eventTap == nil else { return }
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue)
        let cb: CGEventTapCallBack = { _, _, event, _ in
            // Allow synthetic events posted by our own InputInjector (eventSourceStateID == .privateState)
            // and drop physical HID events.
            if event.getIntegerValueField(.eventSourceUserData) == 0x4E5941 {
                return Unmanaged.passUnretained(event)
            }
            return nil
        }
        if let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: cb,
            userInfo: nil
        ) {
            let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            self.eventTap = tap
        }
    }

    func destroyAllVirtualDisplays() {
        virtualDisplays.removeAll()
    }
}
