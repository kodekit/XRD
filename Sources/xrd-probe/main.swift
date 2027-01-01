// Command-line test client: connects, runs a few steps and saves what the remote screen shows.
import Foundation
import XRDKit

setvbuf(stdout, nil, _IOLBF, 0)
var opts: [String: String] = [:]
var steps: [String] = []
var args = CommandLine.arguments.dropFirst().makeIterator()
while let a = args.next() {
    if a.hasPrefix("--") { opts[String(a.dropFirst(2))] = args.next() ?? "" } else { steps.append(a) }
}
if opts["tailscale"] != nil {
    guard let path = Tailscale.executable else { print("Tailscale is not installed"); exit(1) }
    let status = try Tailscale.status(executable: path)
    print("state \(status.state)")
    for p in status.peers { print(p.name, p.host, p.address, p.system, p.online == true ? "online" : "offline") }
    exit(0)
}
guard let address = opts["host"], let parsed = HostParser.parse(address), let proto = parsed.proto else {
    print("""
    usage: xrd-probe --host rdp://user@host:port [--quality low|balanced|high|best] [--depth 16|32] [--encoding auto|tight|zrle|hextile|raw]
                     [--size WxH] [--h264 0|1] [--folder path] step...
           xrd-probe --tailscale 1    lists the computers in your tailnet
    The password comes from XRD_PASSWORD.
    steps: wait:SECONDS  shot:FILE.ppm  type:TEXT  key:CODE  click:X,Y  copy:TEXT  expect-clip:TEXT  size:WxH  quality:NAME  expect-size:WxH  hide  show  adaptive:SECONDS
    """)
    exit(2)
}
func quality(_ s: String) -> Quality { Quality.allCases.first { $0.title.lowercased() == s } ?? .balanced }
func size(_ s: String) -> (Int, Int) { let p = s.split(separator: "x").compactMap { Int($0) }; return p.count == 2 ? (p[0], p[1]) : (1280, 800) }

let target = ConnectionTarget(host: parsed.host, port: parsed.port ?? proto.defaultPort, username: parsed.username ?? "",
                              password: ProcessInfo.processInfo.environment["XRD_PASSWORD"] ?? "")
let q = quality(opts["quality"] ?? "balanced")
let session: RemoteSession
if proto == .rdp {
    var c = RDPConfiguration(target: target)
    (c.width, c.height) = size(opts["size"] ?? "1280x800")
    c.quality = q
    c.scalePercent = Int(opts["scale"] ?? "100")!
    c.colorDepth = Int(opts["depth"] ?? "32")!
    c.h264 = opts["h264"] != "0"
    c.sharedFolder = opts["folder"] ?? ""
    session = RDPSession(c)
} else {
    var c = VNCConfiguration(target: target)
    c.quality = q
    c.colorDepth = Int(opts["depth"] ?? "32")!
    c.encoding = VNCEncoding(rawValue: opts["encoding"] ?? "auto")!
    session = try VNCSession(c)
}

final class State: @unchecked Sendable {
    let lock = NSLock()
    var clip = "", ended: SessionError?, connected = false
}
let state = State()
let up = DispatchSemaphore(value: 0)
session.start { e in
    switch e {
    case .connected: state.lock.withLock { state.connected = true }; print("connected"); up.signal()
    case .ended(let error): state.lock.withLock { state.ended = error }; print("ended: \(error)"); up.signal()
    case .trust(let r): print("certificate \(r.fingerprint) \(r.subject)"); r.reply(opts["trust"] != "0")
    case .clipboardText(let t): state.lock.withLock { state.clip = t }; print("clipboard: \(t.count) characters")
    case .resized(let w, let h): print("size \(w)x\(h)")
    case .resizeSupport(let s): print("resize support: \(s)")
    case .screens(let s): print("screens: \(s.count)")
    case .clipboardNotice(let n): print("clipboard notice: \(n)")
    case .clipboardAvailable: print("clipboard ready")
    default: break
    }
}
func fail(_ s: String) -> Never { print("FAIL \(s)"); session.stop(); exit(1) }
if up.wait(timeout: .now() + 100) == .timedOut { fail("no answer after 100 seconds: \(session.stats)") }
if let e = state.lock.withLock({ state.ended }) { fail(e.message) }

func until(_ seconds: Double, _ test: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { if test() { return true }; Thread.sleep(forTimeInterval: 0.05) }
    return test()
}
func press(_ code: UInt16, _ text: String = "") { session.key(KeyInput(code: code, text: text), down: true); session.key(KeyInput(code: code, text: text), down: false); Thread.sleep(forTimeInterval: 0.03) }
let letters: [Character: UInt16] = ["a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
    "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, ";": 41,
    ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, " ": 49, "\n": 36, "'": 39]
let shifted: [Character: UInt16] = [">": 47, "<": 43, "|": 42, ":": 41, "_": 27, "\"": 39, "&": 26, "$": 21, "!": 18]
for step in steps {
    let parts = step.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
    let name = String(parts[0]), value = parts.count > 1 ? String(parts[1]) : ""
    print("> \(step.prefix(80))")
    switch name {
    case "wait": Thread.sleep(forTimeInterval: Double(value)!)
    case "shot":
        guard let s = session.framebuffer.snapshot() else { fail("no picture") }
        var out = Data("P6 \(s.width) \(s.height) 255\n".utf8)
        s.data.withUnsafeBytes { b in
            var rgb = [UInt8](); rgb.reserveCapacity(s.width * s.height * 3)
            for i in stride(from: 0, to: b.count, by: 4) { rgb += [b[i + 2], b[i + 1], b[i]] }
            out += rgb
        }
        try out.write(to: URL(fileURLWithPath: value))
    case "type":
        for ch in value.replacingOccurrences(of: "\\n", with: "\n") {
            if let code = letters[ch] { press(code, ch == "\n" ? "" : String(ch)); continue }
            guard let code = shifted[ch] ?? letters[Character(ch.lowercased())] else { fail("cannot type \(ch)") }
            session.key(KeyInput(code: 56), down: true)
            press(code, String(ch))
            session.key(KeyInput(code: 56), down: false)
        }
    case "key": press(UInt16(value)!, letters.first { $0.value == UInt16(value)! && $0.key != "\n" }.map { String($0.key) } ?? "")
    case "sym-down": (session as? VNCSession)?.keysym(UInt32(value, radix: 16)!, down: true)
    case "sym-up": (session as? VNCSession)?.keysym(UInt32(value, radix: 16)!, down: false)
    case "down": session.key(KeyInput(code: UInt16(value)!), down: true)
    case "up": session.key(KeyInput(code: UInt16(value)!), down: false)
    case "click":
        let p = value.split(separator: ",").map { Int($0)! }
        session.pointer(x: p[0], y: p[1], buttons: []); session.pointer(x: p[0], y: p[1], buttons: .left); session.pointer(x: p[0], y: p[1], buttons: [])
    case "copy": session.setClipboard(value)
    case "expect-clip":
        if !until(8, { state.lock.withLock { state.clip == value } }) { fail("clipboard is \(state.lock.withLock { state.clip }.debugDescription)") }
    case "size": let s = size(value); session.requestSize(width: s.0, height: s.1, scalePercent: 100)
    case "expect-size": let s = size(value); if !until(8, { session.framebuffer.size == s }) { fail("size is \(session.framebuffer.size)") }
    case "quality": session.setQuality(quality(value))
    case "adaptive":   // the same loop as in the app, once a second
        guard let vnc = session as? VNCSession else { fail("adaptive quality is for VNC") }
        var control = AdaptiveController(ceiling: q), before = session.stats
        for second in 1...Int(value)! {
            Thread.sleep(forTimeInterval: 1)
            let now = session.stats, load = vnc.takeLoad()
            if let new = control.sample(latency: now.latency, receiveTime: load.slowest, saturated: load.saturated) { session.setQuality(new) }
            print(second, control.level.title, "\((now.bytesIn - before.bytesIn) / 1000) KB/s, \(now.frames - before.frames) updates, slowest \(Int(load.slowest)) ms\(load.saturated ? ", saturated" : ""), latency \(Int(now.latency ?? 0)) ms")
            before = now
        }
    case "hide": session.setVisible(false)
    case "show": session.setVisible(true)
    case "stats": print(session.stats)
    default: fail("unknown step \(name)")
    }
    if let e = state.lock.withLock({ state.ended }) { fail(e.message) }
}
print(session.stats)
session.stop()
print("OK")
