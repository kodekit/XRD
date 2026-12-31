import CXRD
import Foundation

/// The clipboard messages of Apple's Screen Sharing. It ignores the ones of the VNC standard in one direction and
/// garbles anything but ASCII in the other.
enum ApplePasteboard {
    /// Says that this viewer understands message 20, "the clipboard changed".
    static let viewerInfo: [UInt8] = {
        var m = RFBMessage(0x21)
        m.pad(1)
        m.u16(62)
        m.u16(1)
        m.u32(0)                                    // which viewer
        for v in [1, 0, 0, 26, 0, 0] as [UInt32] { m.u32(v) }   // versions of the viewer and of macOS
        var understood = [UInt8](repeating: 0, count: 32)
        for type in [0, 2, 3, 20, 31] { understood[type / 8] |= 0x80 >> (type % 8) }
        m.bytes += understood
        return m.bytes
    }()
    static let watch: [UInt8] = [0x15, 0, 0, 1, 0, 0, 0, 0]
    static let fetch: [UInt8] = [0x0B, 0, 0, 0, 0, 0, 0, 0]
    private static let utf8 = "public.utf8-plain-text"

    /// A clipboard with one piece of text. The Mac wants the compressed data left open, without a final block.
    static func message(_ text: String) -> [UInt8]? {
        let data = Array(text.utf8), type = Array(utf8.utf8)
        var archive = RFBMessage()
        archive.u32(1)
        archive.u32(UInt32(type.count))
        archive.bytes += type
        archive.u32(0)
        archive.u32(0)
        archive.u32(UInt32(data.count))
        archive.bytes += data
        var packed = [UInt8](repeating: 0, count: archive.bytes.count + archive.bytes.count / 100 + 128)
        let n = xrd_deflate(archive.bytes, archive.bytes.count, &packed, packed.count, false)
        guard n > 0 else { return nil }
        var m = RFBMessage(0x1F)
        m.pad(7)
        m.u32(UInt32(archive.bytes.count))
        m.u32(UInt32(n))
        return m.bytes + packed[..<n]
    }

    /// Finds the text in an unpacked clipboard: items of [type, flags, name and value pairs, data].
    static func text(in archive: [UInt8]) -> String? {
        var at = 0
        func number() -> Int? {
            guard archive.count - at >= 4 else { return nil }
            defer { at += 4 }
            return archive[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
        }
        func block() -> ArraySlice<UInt8>? {
            guard let n = number(), n <= archive.count - at else { return nil }
            defer { at += n }
            return archive[at..<at + n]
        }
        while let count = number() {
            for _ in 0..<count {
                guard let type = block(), number() != nil, let pairs = number() else { return nil }
                for _ in 0..<pairs { guard block() != nil, block() != nil else { return nil } }
                guard let data = block() else { return nil }
                if type.elementsEqual(utf8.utf8) { return String(decoding: data, as: UTF8.self) }
            }
        }
        return nil
    }
}
