import Foundation
import Testing
@testable import XRDKit
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A scripted server on a loopback port: sends fixed bytes, keeps what the client writes.
final class ScriptedServer: @unchecked Sendable {
    let port: Int
    private let lock = NSLock()
    private var _received: [UInt8] = []
    var received: [UInt8] { lock.withLock { _received } }

    init(_ bytes: [UInt8]) {
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = UInt32(0x7F000001).bigEndian
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = bind(fd, $0, len); listen(fd, 1); getsockname(fd, $0, &len) } }
        port = Int(UInt16(bigEndian: a.sin_port))
        let listener = fd
        Thread.detachNewThread { [self] in
            let c = accept(listener, nil, nil)
            close(listener)
            guard c >= 0 else { return }
            bytes.withUnsafeBytes { var at = 0; while at < $0.count { let n = write(c, $0.baseAddress! + at, $0.count - at); if n <= 0 { return }; at += n } }
            var b = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = read(c, &b, b.count)
                if n <= 0 { break }
                lock.withLock { _received += b[0..<n] }
            }
            close(c)
        }
    }
}

func be16(_ v: Int) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 255)] }
func be32(_ v: Int) -> [UInt8] { be16(v >> 16 & 0xFFFF) + be16(v & 0xFFFF) }
/// Joins byte lists; long chains of "+" take the compiler minutes.
func join(_ parts: [UInt8]...) -> [UInt8] { parts.flatMap { $0 } }
let version38 = Array("RFB 003.008\n".utf8)
/// Version, no authentication, 8x8 screen called "t".
let hello: [UInt8] = join(version38, [1, 1], be32(0), be16(8), be16(8), [UInt8](repeating: 0, count: 16), be32(1), [116])
func rect(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ encoding: Int32, _ body: [UInt8]) -> [UInt8] {
    join(be16(x), be16(y), be16(w), be16(h), be32(Int(UInt32(bitPattern: encoding))), body)
}
func update(_ rects: [[UInt8]]) -> [UInt8] { join([0, 0], be16(rects.count), rects.flatMap { $0 }) }

func play(_ bytes: [UInt8], user: String = "", password: String = "", until done: @escaping (SessionEvent) -> Bool = { _ in false }) throws -> (VNCSession, ScriptedServer, [SessionEvent]) {
    let server = ScriptedServer(bytes)
    var c = VNCConfiguration(target: ConnectionTarget(host: "127.0.0.1", port: server.port, username: user, password: password))
    c.timeout = 2
    let s = try VNCSession(c)
    final class Box: @unchecked Sendable { var events: [SessionEvent] = []; let lock = NSLock() }
    let box = Box(), wake = DispatchSemaphore(value: 0)
    let check = unsafeBitCast(done, to: (@Sendable (SessionEvent) -> Bool).self)
    s.start { e in
        box.lock.withLock { box.events.append(e) }
        if case .ended = e { wake.signal() } else if check(e) { wake.signal() }
    }
    _ = wake.wait(timeout: .now() + 5)
    return (s, server, box.lock.withLock { box.events })
}
func ending(_ events: [SessionEvent]) -> SessionError? { if case .ended(let e)? = events.last { e } else { nil } }

@Suite struct VNCTests {
    @Test func hostileUpdatesEndTheSession() throws {
        let cases: [(String, [UInt8])] = [
            ("rectangle outside the screen", update([rect(4, 4, 8, 8, 0, [])])),
            ("copy from outside", update([rect(0, 0, 8, 8, 1, be16(5) + be16(0))])),
            ("unknown encoding", update([rect(0, 0, 8, 8, 99, [])])),
            ("huge screen", update([rect(0, 0, 65535, 65535, -223, [])])),
            ("empty screen", update([rect(0, 0, 0, 0, -223, [])])),
            ("huge cursor", update([rect(0, 0, 5000, 5000, -239, [])])),
            ("hextile past the tile", update([rect(0, 0, 8, 8, 5, [2 | 8, 1, 2, 3, 0, 1, 0x77, 0xFF])])),
            ("zrle rubbish", update([rect(0, 0, 8, 8, 16, be32(4) + [1, 2, 3, 4])])),
            ("zrle size", update([rect(0, 0, 8, 8, 16, be32(0x7FFFFFFF))])),
            ("tight jpeg rubbish", update([rect(0, 0, 8, 8, 7, [0x90, 3, 1, 2, 3])])),
            ("tight unknown filter", update([rect(0, 0, 8, 8, 7, [0x40, 9])])),
            ("tight palette index", update([rect(0, 0, 3, 1, 7, join([0x40, 1, 2], [UInt8](repeating: 9, count: 9), [0, 1, 200]))])),
            ("unknown message", [77]),
            ("clipboard length", join([3, 0, 0, 0], be32(0x80000001))),
        ]
        for (name, bytes) in cases {
            let (s, _, events) = try play(hello + bytes)
            if case .protocolError? = ending(events) {} else { Issue.record("\(name): \(String(describing: ending(events)))") }
            s.stop()
        }
    }
    @Test func drawsAndCopies() throws {
        let red: [UInt8] = [0, 0, 255, 0], green: [UInt8] = [0, 255, 0, 0]
        let raw = (0..<64).flatMap { $0 % 8 < 4 ? red : green }
        let (s, server, _) = try play(hello + update([rect(0, 0, 8, 8, 0, raw), rect(1, 0, 6, 8, 1, be16(0) + be16(0))])) { if case .frame = $0 { true } else { false } }
        let p = [UInt8](s.framebuffer.snapshot()!.data)
        let row = (0..<8).map { p[$0 * 4 + 2] == 255 ? "r" : "g" }.joined()
        #expect(row == "rrrrrggg")
        s.pointer(x: 100, y: -5, buttons: .right)
        s.key(KeyInput(code: 0, text: "a"), down: true)
        Thread.sleep(forTimeInterval: 0.3)
        s.stop()
        let tail = Array(server.received.suffix(14))
        #expect(tail == [5, 4, 0, 7, 0, 0, 4, 1, 0, 0, 0, 0, 0, 0x61])   // the position is kept inside the screen
    }
    @Test func explainsRefusals() throws {
        let (a, _, e1) = try play(join(version38, [0], be32(4), Array("full".utf8)))
        #expect(ending(e1)?.message.contains("full") == true)
        a.stop()
        let (b, _, e2) = try play(join(version38, [2, 5, 6]))
        if case .unsupported? = ending(e2) {} else { Issue.record("RealVNC types") }
        b.stop()
        let (c, _, e3) = try play(Array("SSH-2.0-OpenSSH_9".utf8))
        if case .protocolError? = ending(e3) {} else { Issue.record("not VNC") }
        c.stop()
        let (d, _, e4) = try play(join(version38, [1, 2], [UInt8](repeating: 7, count: 16), be32(1), be32(5), Array("wrong".utf8)), password: "x")
        #expect(ending(e4) == .authentication("wrong"))
        d.stop()
        let (e, _, e5) = try play(Array("RFB 0".utf8))   // silent server
        #expect(ending(e5)?.isTransient == true)
        e.stop()
    }
    @Test func neverSendsPasswordsInTheClear() throws {
        // VeNCrypt that offers only "Plain" (256) without TLS
        let (s, server, events) = try play(join(version38, [1, 19, 0, 2, 0, 1], be32(256)), user: "u", password: "geheim")
        if case .unsupported? = ending(events) {} else { Issue.record("plain accepted") }
        s.stop()
        #expect(!String(decoding: server.received, as: UTF8.self).contains("geheim"))
    }
    @Test func clipboardTextArrives() throws {
        final class Box: @unchecked Sendable { var text = "" }
        let box = Box()
        let (s, _, _) = try play(join(hello, [3, 0, 0, 0], be32(5), [0x66, 0xFC, 0x72, 13, 10])) { if case .clipboardText(let t) = $0 { box.text = t; return true } else { return false } }
        #expect(box.text == "für\n")
        s.stop()
    }
    @Test func appleClipboard() throws {
        let message = try #require(ApplePasteboard.message("für 5 €"))
        #expect(Array(message[..<8]) == [0x1F, 0, 0, 0, 0, 0, 0, 0])
        let size = message[8..<12].reduce(0) { $0 << 8 | Int($1) }, packed = message[12..<16].reduce(0) { $0 << 8 | Int($1) }
        #expect(message.count == 16 + packed)
        let archive = try Inflater().run(Array(message[16...]), capacity: size)
        #expect(archive.count == size)
        #expect(ApplePasteboard.text(in: archive) == "für 5 €")
        for n in 0..<archive.count { #expect(ApplePasteboard.text(in: Array(archive[..<n])) == nil) }
        func block(_ s: String) -> [UInt8] { be32(s.utf8.count) + Array(s.utf8) }
        let picture: [[UInt8]] = [be32(1), block("public.png"), be32(0), be32(1), block("a"), block("b"), block("x")]
        let words: [[UInt8]] = [be32(1), block("public.utf8-plain-text"), be32(0), be32(0), block("two")]
        let mixed = Array((picture + words).joined())
        #expect(ApplePasteboard.text(in: mixed) == "two")
        #expect(ApplePasteboard.text(in: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]) == nil)
    }
    @Test func stopWorksAtAnyTime() throws {
        for delay in [0, 0.05, 0.3] {
            let server = ScriptedServer(Array("RFB 003.008\n".utf8))
            let s = try VNCSession(VNCConfiguration(target: ConnectionTarget(host: "127.0.0.1", port: server.port)))
            s.start { _ in }
            Thread.sleep(forTimeInterval: delay)
            let t = Date()
            s.stop()
            s.stop()
            #expect(Date().timeIntervalSince(t) < 1)
        }
    }
}
