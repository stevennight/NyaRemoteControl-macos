import Foundation
import CoreGraphics
import IOKit.pwr_mgt
import NyaMacCore

/// Injects remote mouse, keyboard (PC/AT scancode -> macOS keycode) and Unicode text
/// into the active macOS GUI session via CoreGraphics (`CGEvent`).
final class InputInjector {
    private var wakeAssertion: IOPMAssertionID = 0

    /// Wake the display if it is asleep (important for unattended remote access).
    func wakeDisplay() {
        IOPMAssertionDeclareUserActivity("NyaRemoteControl remote input" as CFString, kIOPMUserActiveLocal, &wakeAssertion)
    }

    func moveMouseAbs(normX: UInt32, normY: UInt32, displayBounds: CGRect) {
        let x = displayBounds.origin.x + (CGFloat(normX) / 65535.0) * displayBounds.width
        let y = displayBounds.origin.y + (CGFloat(normY) / 65535.0) * displayBounds.height
        let pt = CGPoint(x: x, y: y)
        if let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
            ev.post(tap: .cghidEventTap)
        }
    }

    func mouseButton(_ button: UInt32, down: Bool, at pt: CGPoint) {
        let (type, cgBtn): (CGEventType, CGMouseButton) = {
            switch button {
            case 2: return (down ? .rightMouseDown : .rightMouseUp, .right)
            case 3: return (down ? .otherMouseDown : .otherMouseUp, .center)
            default: return (down ? .leftMouseDown : .leftMouseUp, .left)
            }
        }()
        if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: cgBtn) {
            ev.post(tap: .cghidEventTap)
        }
    }

    func scroll(dx: Int32, dy: Int32) {
        if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy / 4, wheel2: dx / 4, wheel3: 0) {
            ev.post(tap: .cghidEventTap)
        }
    }

    func key(scancode: UInt32, extended: Bool, down: Bool) {
        guard let macKey = KeyMap.scancodeToMac(Scancode(scancode, extended: extended)) else { return }
        if let ev = CGEvent(keyboardEventSource: nil, virtualKey: macKey, keyDown: down) {
            ev.post(tap: .cghidEventTap)
        }
    }

    func typeUnicode(_ text: String) {
        let utf16 = Array(text.utf16)
        guard !utf16.isEmpty else { return }
        if let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
           let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
            utf16.withUnsafeBufferPointer { buf in
                down.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
                up.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
            }
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }
}
