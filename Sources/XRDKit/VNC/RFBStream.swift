import CXRD
import Foundation

/// Buffered, blocking reads on top of the C stream.
final class RFBStream: @unchecked Sendable {
    let raw: OpaquePointer
    private var buffer = [UInt8](repeating: 0, count: 256 * 1024)
    private var start = 0, end = 0
    private let countLock = NSLock()
    private var _bytesIn: UInt64 = 0
    private(set) var waited: TimeInterval = 0   // time this thread spent waiting for data
    var bytesIn: UInt64 { countLock.withLock { _bytesIn } }

    init() throws {
        guard let s = xrd_stream_new() else { throw SessionError.network("Out of system resources") }
        raw = s
    }
    deinit { xrd_stream_free(raw) }

    func connect(host: String, port: Int, timeout: Int) throws {
        var err = [CChar](repeating: 0, count: 256)
        guard let p = UInt16(exactly: port) else { throw SessionError.network("The port is not valid") }
        if xrd_stream_connect(raw, host, p, Int32(timeout * 1000), &err, err.count) != 0 { throw SessionError.network(Self.text(err)) }
    }
    func startTLS(anonymous: Bool, host: String, timeout: Int) throws {
        guard start == end else { throw SessionError.protocolError("Unexpected data before TLS") }
        var err = [CChar](repeating: 0, count: 256)
        if xrd_stream_start_tls(raw, anonymous, host, Int32(timeout * 1000), &err, err.count) != 0 { throw SessionError.network(Self.text(err)) }
    }
    var fingerprint: String? {
        var out = [CChar](repeating: 0, count: 96)
        return xrd_stream_fingerprint(raw, &out) ? Self.text(out) : nil
    }
    var latency: Double? {
        let v = xrd_stream_rtt_ms(raw)
        return v >= 0 ? v : nil
    }
    func cancel() { xrd_stream_cancel(raw) }

    private static func text(_ c: [CChar]) -> String {
        String(decoding: c.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Set while the handshake runs, so a silent server cannot hold us forever.
    var readTimeout = -1

    private func receive(into p: UnsafeMutableRawPointer, max: Int) throws -> Int {
        let t = DispatchTime.now().uptimeNanoseconds
        let n = xrd_stream_read(raw, p, max, Int32(readTimeout))
        waited += Double(DispatchTime.now().uptimeNanoseconds - t) / 1e9
        if n == -2 { throw SessionError.network("The server did not answer in time") }
        if n <= 0 { throw SessionError.network("The connection was closed") }
        countLock.withLock { _bytesIn += UInt64(n) }
        return n
    }

    func read(into p: UnsafeMutableRawPointer, count: Int) throws {
        var done = 0
        while done < count {
            if start == end {
                let left = count - done
                if left >= buffer.count {   // large payloads skip the buffer
                    done += try receive(into: p + done, max: left)
                    continue
                }
                let n = try buffer.withUnsafeMutableBytes { try receive(into: $0.baseAddress!, max: $0.count) }
                (start, end) = (0, n)
            }
            let n = min(end - start, count - done)
            buffer.withUnsafeBytes { (p + done).copyMemory(from: $0.baseAddress! + start, byteCount: n) }
            start += n
            done += n
        }
    }
    func bytes(_ count: Int) throws -> [UInt8] {
        guard count > 0 else { return [] }
        return try [UInt8](unsafeUninitializedCapacity: count) { b, n in
            try read(into: b.baseAddress!, count: count)
            n = count
        }
    }
    func skip(_ count: Int) throws {
        var left = count
        while left > 0 {
            let n = min(left, 65536)
            _ = try bytes(n)
            left -= n
        }
    }
    func u8() throws -> UInt8 {
        var v: UInt8 = 0
        try read(into: &v, count: 1)
        return v
    }
    func u16() throws -> Int {
        let b = try bytes(2)
        return Int(b[0]) << 8 | Int(b[1])
    }
    func u32() throws -> UInt32 {
        let b = try bytes(4)
        return UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
    }
    func s32() throws -> Int32 { Int32(bitPattern: try u32()) }

    func write(_ data: [UInt8]) throws {
        if xrd_stream_write(raw, data, data.count) != 0 { throw SessionError.network("The connection was closed") }
    }
}

struct RFBMessage {
    var bytes: [UInt8]
    init(_ type: UInt8) { bytes = [type] }
    init() { bytes = [] }
    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func u16(_ v: Int) { bytes += [UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v)] }
    mutating func u32(_ v: UInt32) { bytes += [UInt8(truncatingIfNeeded: v >> 24), UInt8(truncatingIfNeeded: v >> 16), UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v)] }
    mutating func s32(_ v: Int32) { u32(UInt32(bitPattern: v)) }
    mutating func pad(_ n: Int) { bytes += [UInt8](repeating: 0, count: n) }
}

final class Inflater {
    private let z: OpaquePointer
    init() { z = xrd_inflate_new()! }
    deinit { xrd_inflate_free(z) }
    func reset() { xrd_inflate_reset(z) }
    func run(_ input: [UInt8], capacity: Int) throws -> [UInt8] {
        var ok = true
        // A few spare bytes let zlib finish its block markers and reveal output that is too long.
        let out = [UInt8](unsafeUninitializedCapacity: capacity + 64) { b, n in
            let r = xrd_inflate_run(z, input, input.count, b.baseAddress!, capacity + 64)
            ok = r >= 0 && r <= capacity
            n = ok ? r : 0
        }
        guard ok else { throw SessionError.protocolError("The server sent damaged compressed data") }
        return out
    }
}
