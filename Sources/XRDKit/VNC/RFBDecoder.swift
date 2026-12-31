import CXRD
import Foundation

enum RFBEncoding {
    static let raw: Int32 = 0, copyRect: Int32 = 1, hextile: Int32 = 5, tight: Int32 = 7, zrle: Int32 = 16
    static let desktopSize: Int32 = -223, lastRect: Int32 = -224, cursor: Int32 = -239
    static let desktopName: Int32 = -307, extendedDesktopSize: Int32 = -308
    static let fence: Int32 = -312, continuousUpdates: Int32 = -313, cursorWithAlpha: Int32 = -314
    static let extendedClipboard = Int32(bitPattern: 0xC0A1_E5CE)

    static func name(_ e: Int32) -> String? {
        switch e {
        case raw: "Raw"
        case hextile: "Hextile"
        case tight: "Tight"
        case zrle: "ZRLE"
        default: nil
        }
    }
}

/// Little-endian true colour, either BGRX or RGB565.
enum RFBPixelFormat {
    case bgrx, rgb565
    var bytes: Int { self == .bgrx ? 4 : 2 }
    var compactBytes: Int { self == .bgrx ? 3 : 2 }   // CPIXEL and TPIXEL
    var wire: [UInt8] {
        switch self {
        case .bgrx: [32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0]
        case .rgb565: [16, 16, 0, 1, 0, 31, 0, 63, 0, 31, 11, 5, 0, 0, 0, 0]
        }
    }
    @inline(__always) static func expand(_ v: Int) -> UInt32 {
        let r = (v >> 11) & 31, g = (v >> 5) & 63, b = v & 31
        let r8 = (r << 3) | (r >> 2), g8 = (g << 2) | (g >> 4), b8 = (b << 3) | (b >> 2)
        return pack(r8, g8, b8)
    }
    @inline(__always) static func pack(_ r: Int, _ g: Int, _ b: Int) -> UInt32 {
        0xFF00_0000 | (UInt32(truncatingIfNeeded: r) << 16) | (UInt32(truncatingIfNeeded: g) << 8) | UInt32(truncatingIfNeeded: b)
    }
    /// A full pixel as it appears in Raw and Hextile.
    @inline(__always) func pixel(_ p: UnsafePointer<UInt8>) -> UInt32 {
        self == .bgrx ? Self.pack(Int(p[2]), Int(p[1]), Int(p[0])) : Self.expand(Int(p[0]) | (Int(p[1]) << 8))
    }
    /// ZRLE leaves out the padding byte; the rest keeps its order.
    @inline(__always) func cpixel(_ p: UnsafePointer<UInt8>) -> UInt32 { pixel(p) }
    /// Tight sends red, green, blue instead.
    @inline(__always) func tpixel(_ p: UnsafePointer<UInt8>) -> UInt32 {
        self == .bgrx ? Self.pack(Int(p[0]), Int(p[1]), Int(p[2])) : Self.expand(Int(p[0]) | (Int(p[1]) << 8))
    }
}

/// Turns the rectangles of a framebuffer update into pixels. Every size comes from the server, so every size is checked.
final class RFBDecoder {
    private let stream: RFBStream
    private let fb: Framebuffer
    let format: RFBPixelFormat
    private var tight = (0..<4).map { _ in Inflater() }
    private var zrle = Inflater()

    init(stream: RFBStream, framebuffer: Framebuffer, format: RFBPixelFormat) {
        (self.stream, self.fb, self.format) = (stream, framebuffer, format)
    }

    private static let damaged = SessionError.protocolError("The server sent a damaged screen update")

    func decode(_ encoding: Int32, _ r: PixelRect) throws {
        let size = fb.size
        guard r.x + r.width <= size.width, r.y + r.height <= size.height else { throw Self.damaged }
        guard !r.isEmpty else {
            if encoding == RFBEncoding.copyRect { try stream.skip(4) }
            if encoding == RFBEncoding.zrle { try stream.skip(Int(try stream.u32())) }
            return
        }
        switch encoding {
        case RFBEncoding.raw: try raw(r)
        case RFBEncoding.copyRect: try copyRect(r)
        case RFBEncoding.hextile: try hextile(r)
        case RFBEncoding.tight: try tight(r)
        case RFBEncoding.zrle: try zrle(r)
        default: throw SessionError.protocolError("The server used an encoding that XRD did not offer (\(encoding))")
        }
    }

    // MARK: Drawing helpers

    @inline(__always) private static func row(_ base: UnsafeMutablePointer<UInt8>, _ stride: Int, _ x: Int, _ y: Int) -> UnsafeMutablePointer<UInt32> {
        UnsafeMutableRawPointer(base + y * stride + x * 4).assumingMemoryBound(to: UInt32.self)
    }
    private func fill(_ r: PixelRect, _ color: UInt32) {
        fb.write(r) { base, stride in
            for y in r.y..<r.y + r.height { Self.row(base, stride, r.x, y).update(repeating: color, count: r.width) }
        }
    }

    // MARK: Encodings

    private func raw(_ r: PixelRect) throws {
        // Row by row, so a slow link never blocks the view behind the framebuffer lock.
        let rows = max(1, 65536 / (r.width * format.bytes))
        var y = r.y
        while y < r.y + r.height {
            let n = min(rows, r.y + r.height - y)
            let data = try stream.bytes(n * r.width * format.bytes)
            let part = PixelRect(x: r.x, y: y, width: r.width, height: n)
            fb.write(part) { base, stride in
                data.withUnsafeBufferPointer { src in
                    var p = src.baseAddress!
                    for line in 0..<n {
                        let out = Self.row(base, stride, r.x, y + line)
                        for x in 0..<r.width { out[x] = format.pixel(p); p += format.bytes }
                    }
                }
            }
            y += n
        }
    }

    private func copyRect(_ r: PixelRect) throws {
        let sx = try stream.u16(), sy = try stream.u16()
        let size = fb.size
        guard sx + r.width <= size.width, sy + r.height <= size.height else { throw Self.damaged }
        fb.write(r) { base, stride in
            let up = sy < r.y
            for i in 0..<r.height {
                let line = up ? r.height - 1 - i : i
                memmove(base + (r.y + line) * stride + r.x * 4, base + (sy + line) * stride + sx * 4, r.width * 4)
            }
        }
    }

    private func hextile(_ r: PixelRect) throws {
        var background: UInt32 = 0xFF00_0000, foreground: UInt32 = 0xFF00_0000
        let bpp = format.bytes
        func color() throws -> UInt32 { try stream.bytes(bpp).withUnsafeBufferPointer { format.pixel($0.baseAddress!) } }
        for ty in stride(from: 0, to: r.height, by: 16) {
            for tx in stride(from: 0, to: r.width, by: 16) {
                let t = PixelRect(x: r.x + tx, y: r.y + ty, width: min(16, r.width - tx), height: min(16, r.height - ty))
                let flags = try stream.u8()
                if flags & 1 != 0 { try raw(t); continue }
                if flags & 2 != 0 { background = try color() }
                if flags & 4 != 0 { foreground = try color() }
                fill(t, background)
                guard flags & 8 != 0 else { continue }
                let count = Int(try stream.u8())
                let coloured = flags & 16 != 0
                let data = try stream.bytes(count * (2 + (coloured ? bpp : 0)))
                try data.withUnsafeBufferPointer { b in
                    guard var p = b.baseAddress else { return }
                    for _ in 0..<count {
                        var c = foreground
                        if coloured { c = format.pixel(p); p += bpp }
                        let x = Int(p[0] >> 4), y = Int(p[0] & 15), w = Int(p[1] >> 4) + 1, h = Int(p[1] & 15) + 1
                        p += 2
                        guard x + w <= t.width, y + h <= t.height else { throw Self.damaged }
                        fill(PixelRect(x: t.x + x, y: t.y + y, width: w, height: h), c)
                    }
                }
            }
        }
    }

    private func compactLength() throws -> Int {
        var n = 0
        for shift in [0, 7, 14] {
            let b = Int(try stream.u8())
            n |= (shift == 14 ? b : b & 127) << shift
            if b & 128 == 0 { break }
        }
        return n
    }

    private func tight(_ r: PixelRect) throws {
        let control = try stream.u8()
        for i in 0..<4 where control & (1 << i) != 0 { tight[i].reset() }
        let kind = control >> 4
        let tp = format.compactBytes
        if kind == 8 {
            fill(r, try stream.bytes(tp).withUnsafeBufferPointer { format.tpixel($0.baseAddress!) })
            return
        }
        if kind == 9 {
            let data = try stream.bytes(try compactLength())
            guard let image = JPEGDecoder.decode(data, width: r.width, height: r.height) else { throw Self.damaged }
            fb.write(r) { base, stride in
                image.withUnsafeBytes { src in
                    for y in 0..<r.height {
                        memcpy(base + (r.y + y) * stride + r.x * 4, src.baseAddress! + y * r.width * 4, r.width * 4)
                    }
                }
            }
            return
        }
        guard kind < 8 else { throw Self.damaged }
        let filter = kind & 4 != 0 ? try stream.u8() : 0
        var palette: [UInt32] = []
        var rowBytes = r.width * tp
        switch filter {
        case 0: break
        case 1:
            let count = Int(try stream.u8()) + 1
            let raw = try stream.bytes(count * tp)
            raw.withUnsafeBufferPointer { b in for i in 0..<count { palette.append(format.tpixel(b.baseAddress! + i * tp)) } }
            rowBytes = count <= 2 ? (r.width + 7) / 8 : r.width
        case 2: break
        default: throw Self.damaged
        }
        let total = rowBytes * r.height
        let data: [UInt8]
        if total < 12 {
            data = try stream.bytes(total)
        } else {
            let packed = try stream.bytes(try compactLength())
            data = try tight[Int(kind & 3)].run(packed, capacity: total)
        }
        guard data.count == total else { throw Self.damaged }
        try fb.write(r) { base, stride in
            try data.withUnsafeBufferPointer { b in
                let src = b.baseAddress!
                var above = [Int](repeating: 0, count: filter == 2 ? r.width * 3 : 0)
                for y in 0..<r.height {
                    let out = Self.row(base, stride, r.x, r.y + y)
                    let line = src + y * rowBytes
                    switch filter {
                    case 1 where palette.count <= 2:
                        for x in 0..<r.width {
                            let i = Int((line[x >> 3] >> UInt8(7 - (x & 7))) & 1)
                            guard i < palette.count else { throw Self.damaged }
                            out[x] = palette[i]
                        }
                    case 1:
                        for x in 0..<r.width {
                            let i = Int(line[x])
                            guard i < palette.count else { throw Self.damaged }
                            out[x] = palette[i]
                        }
                    case 2: gradient(line, out, r.width, &above)
                    default:
                        for x in 0..<r.width { out[x] = format.tpixel(line + x * tp) }
                    }
                }
            }
        }
    }

    /// Each value is the difference from left + above - upper-left, per colour.
    private func gradient(_ line: UnsafePointer<UInt8>, _ out: UnsafeMutablePointer<UInt32>, _ width: Int, _ above: inout [Int]) {
        let full = format == .bgrx
        let limits = full ? [255, 255, 255] : [31, 63, 31]
        var left = [0, 0, 0], corner = [0, 0, 0]
        for x in 0..<width {
            let delta: [Int]
            if full {
                delta = [Int(line[x * 3]), Int(line[x * 3 + 1]), Int(line[x * 3 + 2])]
            } else {
                let v = Int(line[x * 2]) | (Int(line[x * 2 + 1]) << 8)
                delta = [(v >> 11) & 31, (v >> 5) & 63, v & 31]
            }
            var c = [0, 0, 0]
            for k in 0..<3 {
                let up = above[x * 3 + k]
                let guess = min(max(left[k] + up - corner[k], 0), limits[k])
                c[k] = (guess + delta[k]) & limits[k]
                corner[k] = up
                left[k] = c[k]
                above[x * 3 + k] = c[k]
            }
            out[x] = full ? RFBPixelFormat.pack(c[0], c[1], c[2]) : RFBPixelFormat.expand((c[0] << 11) | (c[1] << 5) | c[2])
        }
    }

    private func zrle(_ r: PixelRect) throws {
        let packed = try stream.bytes(try checkedLength(try stream.u32()))
        let cp = format.compactBytes
        let tiles = ((r.width + 63) / 64) * ((r.height + 63) / 64)
        let data = try zrle.run(packed, capacity: tiles * (1 + 127 * cp) + r.width * r.height * (cp + 1))
        try data.withUnsafeBufferPointer { b in
            guard let base = b.baseAddress else { throw Self.damaged }
            var at = 0
            func need(_ n: Int) throws -> UnsafePointer<UInt8> {
                guard at + n <= b.count else { throw Self.damaged }
                defer { at += n }
                return base + at
            }
            func runLength() throws -> Int {
                var n = 1
                while true {
                    let v = try need(1)[0]
                    n += Int(v)
                    if v != 255 { return n }
                }
            }
            var tile = [UInt32](repeating: 0, count: 64 * 64)
            for ty in stride(from: 0, to: r.height, by: 64) {
                for tx in stride(from: 0, to: r.width, by: 64) {
                    let w = min(64, r.width - tx), h = min(64, r.height - ty)
                    let t = PixelRect(x: r.x + tx, y: r.y + ty, width: w, height: h)
                    let kind = Int(try need(1)[0])
                    if kind == 1 { fill(t, format.cpixel(try need(cp))); continue }
                    let paletteSize = kind & 127
                    var palette: [UInt32] = []
                    if paletteSize > 0 {
                        let p = try need(paletteSize * cp)
                        for i in 0..<paletteSize { palette.append(format.cpixel(p + i * cp)) }
                    }
                    if kind == 0 {
                        let p = try need(w * h * cp)
                        for i in 0..<w * h { tile[i] = format.cpixel(p + i * cp) }
                    } else if kind <= 16 {
                        let bits = kind == 2 ? 1 : kind <= 4 ? 2 : 4
                        let rowBytes = (w * bits + 7) / 8
                        let p = try need(rowBytes * h)
                        for y in 0..<h {
                            for x in 0..<w {
                                let bit = x * bits
                                let i = Int(p[y * rowBytes + (bit >> 3)] >> UInt8(8 - bits - (bit & 7))) & ((1 << bits) - 1)
                                guard i < palette.count else { throw Self.damaged }
                                tile[y * w + x] = palette[i]
                            }
                        }
                    } else if kind >= 128, kind != 129 {
                        var n = 0
                        while n < w * h {
                            let color: UInt32
                            var run = 1
                            if kind == 128 {
                                color = format.cpixel(try need(cp))
                                run = try runLength()
                            } else {
                                let v = Int(try need(1)[0])
                                guard v & 127 < palette.count else { throw Self.damaged }
                                color = palette[v & 127]
                                if v & 128 != 0 { run = try runLength() }
                            }
                            guard n + run <= w * h else { throw Self.damaged }
                            for i in n..<n + run { tile[i] = color }
                            n += run
                        }
                    } else {
                        throw Self.damaged
                    }
                    fb.write(t) { out, stride in
                        tile.withUnsafeBufferPointer { src in
                            for y in 0..<h { Self.row(out, stride, t.x, t.y + y).update(from: src.baseAddress! + y * w, count: w) }
                        }
                    }
                }
            }
        }
    }

    private func checkedLength(_ n: UInt32) throws -> Int {
        guard n <= 256 << 20 else { throw Self.damaged }
        return Int(n)
    }

    // MARK: Cursor

    /// Pixels plus a one-bit mask.
    func cursor(_ r: PixelRect) throws -> RemoteCursor? {
        guard !r.isEmpty else { return nil }
        guard r.width <= 512, r.height <= 512 else { throw Self.damaged }
        let pixels = try stream.bytes(r.width * r.height * format.bytes)
        let maskRow = (r.width + 7) / 8
        let mask = try stream.bytes(maskRow * r.height)
        var out = Data(count: r.width * r.height * 4)
        out.withUnsafeMutableBytes { dst in
            pixels.withUnsafeBufferPointer { src in
                let o = dst.bindMemory(to: UInt32.self)
                for y in 0..<r.height {
                    for x in 0..<r.width where (mask[y * maskRow + (x >> 3)] >> UInt8(7 - (x & 7))) & 1 != 0 {
                        o[y * r.width + x] = format.pixel(src.baseAddress! + (y * r.width + x) * format.bytes)
                    }
                }
            }
        }
        return RemoteCursor(width: r.width, height: r.height, hotX: r.x, hotY: r.y, pixels: out)
    }

    func alphaCursor(_ r: PixelRect) throws -> RemoteCursor? {
        let encoding = try stream.s32()
        guard encoding == RFBEncoding.raw else { throw SessionError.protocolError("The server sent a pointer in an unknown format") }
        guard !r.isEmpty else { return nil }
        guard r.width <= 512, r.height <= 512 else { throw Self.damaged }
        var p = try stream.bytes(r.width * r.height * 4)
        for i in Swift.stride(from: 0, to: p.count, by: 4) { p.swapAt(i, i + 2) }  // RGBA to BGRA, already premultiplied
        return RemoteCursor(width: r.width, height: r.height, hotX: r.x, hotY: r.y, pixels: Data(p))
    }
}
