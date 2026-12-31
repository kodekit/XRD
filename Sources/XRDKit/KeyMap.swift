import Foundation

/// A key press, independent of AppKit so that it can be tested anywhere.
public struct KeyInput: Hashable, Sendable {
    public var code: UInt16           // macOS virtual key code
    public var text: String           // what the key types with its modifiers, without Control and Command
    public var commandAsControl: Bool // send the Command key as Control
    public init(code: UInt16, text: String = "", commandAsControl: Bool = false) {
        (self.code, self.text, self.commandAsControl) = (code, text, commandAsControl)
    }
}

public enum KeyMap {
    public static let command: Set<UInt16> = [54, 55]

    /// virtual key code: (PC set 1 scan code, extended)
    static let scancodes: [UInt16: (UInt32, Bool)] = [
        0: (0x1E, false), 1: (0x1F, false), 2: (0x20, false), 3: (0x21, false), 4: (0x23, false), 5: (0x22, false), 6: (0x2C, false), 7: (0x2D, false),
        8: (0x2E, false), 9: (0x2F, false), 10: (0x56, false), 11: (0x30, false), 12: (0x10, false), 13: (0x11, false), 14: (0x12, false), 15: (0x13, false),
        16: (0x15, false), 17: (0x14, false), 18: (0x02, false), 19: (0x03, false), 20: (0x04, false), 21: (0x05, false), 22: (0x07, false), 23: (0x06, false),
        24: (0x0D, false), 25: (0x0A, false), 26: (0x08, false), 27: (0x0C, false), 28: (0x09, false), 29: (0x0B, false), 30: (0x1B, false), 31: (0x18, false),
        32: (0x16, false), 33: (0x1A, false), 34: (0x17, false), 35: (0x19, false), 36: (0x1C, false), 37: (0x26, false), 38: (0x24, false), 39: (0x28, false),
        40: (0x25, false), 41: (0x27, false), 42: (0x2B, false), 43: (0x33, false), 44: (0x35, false), 45: (0x31, false), 46: (0x32, false), 47: (0x34, false),
        48: (0x0F, false), 49: (0x39, false), 50: (0x29, false), 51: (0x0E, false), 53: (0x01, false),
        54: (0x5C, true), 55: (0x5B, true), 56: (0x2A, false), 57: (0x3A, false), 58: (0x38, false), 59: (0x1D, false), 60: (0x36, false), 61: (0x38, true), 62: (0x1D, true),
        65: (0x53, false), 67: (0x37, false), 69: (0x4E, false), 71: (0x45, false), 75: (0x35, true), 76: (0x1C, true), 78: (0x4A, false), 81: (0x59, false),
        82: (0x52, false), 83: (0x4F, false), 84: (0x50, false), 85: (0x51, false), 86: (0x4B, false), 87: (0x4C, false), 88: (0x4D, false), 89: (0x47, false),
        91: (0x48, false), 92: (0x49, false), 93: (0x7D, false), 94: (0x73, false), 95: (0x7E, false),
        122: (0x3B, false), 120: (0x3C, false), 99: (0x3D, false), 118: (0x3E, false), 96: (0x3F, false), 97: (0x40, false), 98: (0x41, false), 100: (0x42, false),
        101: (0x43, false), 109: (0x44, false), 103: (0x57, false), 111: (0x58, false), 105: (0x64, false), 107: (0x65, false), 113: (0x66, false), 106: (0x67, false),
        64: (0x68, false), 79: (0x69, false), 80: (0x6A, false), 90: (0x6B, false),
        114: (0x52, true), 115: (0x47, true), 116: (0x49, true), 117: (0x53, true), 119: (0x4F, true), 121: (0x51, true),
        123: (0x4B, true), 124: (0x4D, true), 125: (0x50, true), 126: (0x48, true),
    ]

    public static func scancode(_ key: KeyInput) -> (UInt32, Bool)? {
        if key.commandAsControl, command.contains(key.code) { return (0x1D, key.code == 54) }
        return scancodes[key.code]
    }

    /// Keys that do not type a character: X11 keysyms.
    private static let special: [UInt16: UInt32] = [
        36: 0xFF0D, 48: 0xFF09, 51: 0xFF08, 53: 0xFF1B, 57: 0xFFE5, 56: 0xFFE1, 60: 0xFFE2, 59: 0xFFE3, 62: 0xFFE4, 76: 0xFF8D, 71: 0xFF7F,
        65: 0xFFAE, 67: 0xFFAA, 69: 0xFFAB, 75: 0xFFAF, 78: 0xFFAD, 82: 0xFFB0, 83: 0xFFB1, 84: 0xFFB2, 85: 0xFFB3, 86: 0xFFB4, 87: 0xFFB5, 88: 0xFFB6, 89: 0xFFB7, 91: 0xFFB8, 92: 0xFFB9,
        122: 0xFFBE, 120: 0xFFBF, 99: 0xFFC0, 118: 0xFFC1, 96: 0xFFC2, 97: 0xFFC3, 98: 0xFFC4, 100: 0xFFC5, 101: 0xFFC6, 109: 0xFFC7, 103: 0xFFC8, 111: 0xFFC9,
        105: 0xFFCA, 107: 0xFFCB, 113: 0xFFCC, 106: 0xFFCD, 64: 0xFFCE, 79: 0xFFCF, 80: 0xFFD0, 90: 0xFFD1,
        114: 0xFF63, 115: 0xFF50, 116: 0xFF55, 117: 0xFFFF, 119: 0xFF57, 121: 0xFF56, 123: 0xFF51, 124: 0xFF53, 125: 0xFF54, 126: 0xFF52,
    ]

    /// 0 = nothing to send.
    public static func keysym(_ key: KeyInput, appleServer: Bool) -> UInt32 {
        switch key.code {
        case 54, 55:
            // Apple's server reads Alt as Command and Meta as Option.
            if appleServer { return key.code == 55 ? 0xFFE9 : 0xFFEA }
            if key.commandAsControl { return key.code == 55 ? 0xFFE3 : 0xFFE4 }
            return key.code == 55 ? 0xFFEB : 0xFFEC
        case 58: return appleServer ? 0xFFE7 : 0xFFE9
        case 61: return appleServer ? 0xFFE8 : 0xFFEA
        default: break
        }
        if let s = special[key.code] { return s }
        guard let scalar = key.text.unicodeScalars.first, key.text.unicodeScalars.count == 1 else { return 0 }
        let v = scalar.value
        if v < 0x20 || (0xF700...0xF8FF).contains(v) { return 0 }   // control and AppKit function-key characters
        return v < 0x100 ? v : 0x0100_0000 | v
    }
}
