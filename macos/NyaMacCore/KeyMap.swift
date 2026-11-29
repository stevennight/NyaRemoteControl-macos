import Foundation

/// Bidirectional mapping between macOS Carbon virtual keycodes (`kVK_*`)
/// and PC/AT Set-1 scancodes used by `nya.v1.Key`.
public struct Scancode: Equatable, Hashable, Sendable {
    public let code: UInt32
    public let extended: Bool

    public init(_ code: UInt32, extended: Bool = false) {
        self.code = code
        self.extended = extended
    }
}

public enum KeyMap {
    /// macOS virtual keycode -> PC/AT Set-1 scancode.
    /// When `swapCmdCtrl` is true, Command (0x37/0x36) maps to Left/Right Ctrl,
    /// and Control (0x3B/0x3E) maps to Left/Right Win.
    public static func macToScancode(_ keyCode: UInt16, swapCmdCtrl: Bool = false) -> Scancode? {
        if swapCmdCtrl {
            switch keyCode {
            case 0x37: return Scancode(0x1D)                  // Left Cmd -> Left Ctrl
            case 0x36: return Scancode(0x1D, extended: true)  // Right Cmd -> Right Ctrl
            case 0x3B: return Scancode(0x5B, extended: true)  // Left Ctrl -> Left Win
            case 0x3E: return Scancode(0x5C, extended: true)  // Right Ctrl -> Right Win
            default: break
            }
        }
        return macToScanTable[keyCode]
    }

    /// PC/AT Set-1 scancode -> macOS virtual keycode (used by Phase 2 macOS Host injector).
    public static func scancodeToMac(_ scan: Scancode, swapCmdCtrl: Bool = false) -> UInt16? {
        if swapCmdCtrl {
            switch scan {
            case Scancode(0x1D): return 0x37                  // Left Ctrl -> Left Cmd
            case Scancode(0x1D, extended: true): return 0x36  // Right Ctrl -> Right Cmd
            case Scancode(0x5B, extended: true): return 0x3B  // Left Win -> Left Ctrl
            case Scancode(0x5C, extended: true): return 0x3E  // Right Win -> Right Ctrl
            default: break
            }
        }
        return scanToMacTable[scan]
    }

    private static let macToScanTable: [UInt16: Scancode] = [
        // Letters (ANSI)
        0x00: Scancode(0x1E), // A
        0x0B: Scancode(0x30), // B
        0x08: Scancode(0x2E), // C
        0x02: Scancode(0x20), // D
        0x0E: Scancode(0x12), // E
        0x03: Scancode(0x21), // F
        0x05: Scancode(0x22), // G
        0x04: Scancode(0x23), // H
        0x22: Scancode(0x17), // I
        0x26: Scancode(0x24), // J
        0x28: Scancode(0x25), // K
        0x25: Scancode(0x26), // L
        0x2E: Scancode(0x32), // M
        0x2D: Scancode(0x31), // N
        0x1F: Scancode(0x18), // O
        0x23: Scancode(0x19), // P
        0x0C: Scancode(0x10), // Q
        0x0F: Scancode(0x13), // R
        0x01: Scancode(0x1F), // S
        0x11: Scancode(0x14), // T
        0x20: Scancode(0x16), // U
        0x09: Scancode(0x2F), // V
        0x0D: Scancode(0x11), // W
        0x07: Scancode(0x2D), // X
        0x10: Scancode(0x15), // Y
        0x06: Scancode(0x2C), // Z

        // Numbers
        0x12: Scancode(0x02), // 1
        0x13: Scancode(0x03), // 2
        0x14: Scancode(0x04), // 3
        0x15: Scancode(0x05), // 4
        0x17: Scancode(0x06), // 5
        0x16: Scancode(0x07), // 6
        0x1A: Scancode(0x08), // 7
        0x1C: Scancode(0x09), // 8
        0x19: Scancode(0x0A), // 9
        0x1D: Scancode(0x0B), // 0

        // Punctuation & Editing
        0x24: Scancode(0x1C), // Return
        0x35: Scancode(0x01), // Escape
        0x33: Scancode(0x0E), // Backspace
        0x30: Scancode(0x0F), // Tab
        0x31: Scancode(0x39), // Space
        0x1B: Scancode(0x0C), // -
        0x18: Scancode(0x0D), // =
        0x21: Scancode(0x1A), // [
        0x1E: Scancode(0x1B), // ]
        0x2A: Scancode(0x2B), // \
        0x29: Scancode(0x27), // ;
        0x27: Scancode(0x28), // '
        0x32: Scancode(0x29), // `
        0x2B: Scancode(0x33), // ,
        0x2F: Scancode(0x34), // .
        0x2C: Scancode(0x35), // /
        0x39: Scancode(0x3A), // Caps Lock

        // Modifiers (default 1:1 physical)
        0x38: Scancode(0x2A),                  // Left Shift
        0x3C: Scancode(0x36),                  // Right Shift
        0x3B: Scancode(0x1D),                  // Left Control
        0x3E: Scancode(0x1D, extended: true),  // Right Control
        0x3A: Scancode(0x38),                  // Left Option -> Left Alt
        0x3D: Scancode(0x38, extended: true),  // Right Option -> Right Alt
        0x37: Scancode(0x5B, extended: true),  // Left Command -> Left Win
        0x36: Scancode(0x5C, extended: true),  // Right Command -> Right Win

        // Function keys
        0x7A: Scancode(0x3B), // F1
        0x78: Scancode(0x3C), // F2
        0x63: Scancode(0x3D), // F3
        0x76: Scancode(0x3E), // F4
        0x60: Scancode(0x3F), // F5
        0x61: Scancode(0x40), // F6
        0x62: Scancode(0x41), // F7
        0x64: Scancode(0x42), // F8
        0x65: Scancode(0x43), // F9
        0x6D: Scancode(0x44), // F10
        0x67: Scancode(0x57), // F11
        0x6F: Scancode(0x58), // F12

        // Navigation
        0x75: Scancode(0x53, extended: true), // Forward Delete
        0x73: Scancode(0x47, extended: true), // Home
        0x77: Scancode(0x4F, extended: true), // End
        0x74: Scancode(0x49, extended: true), // Page Up
        0x79: Scancode(0x51, extended: true), // Page Down
        0x7B: Scancode(0x4B, extended: true), // Left Arrow
        0x7C: Scancode(0x4D, extended: true), // Right Arrow
        0x7D: Scancode(0x50, extended: true), // Down Arrow
        0x7E: Scancode(0x48, extended: true), // Up Arrow
    ]

    private static let scanToMacTable: [Scancode: UInt16] = {
        var inv: [Scancode: UInt16] = [:]
        for (mac, scan) in macToScanTable {
            inv[scan] = mac
        }
        return inv
    }()
}
