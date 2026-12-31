import CXRD
import Foundation

public struct VNCConfiguration: Sendable {
    public var target: ConnectionTarget
    public var quality = Quality.balanced
    public var colorDepth = 32
    public var encoding = VNCEncoding.auto
    public var timeout = 15
    public init(target: ConnectionTarget) { self.target = target }
}

/// RFB 3.3 to 3.8 client.
public final class VNCSession: RemoteSession, @unchecked Sendable {
    public let framebuffer = Framebuffer()
    private let config: VNCConfiguration
    private let stream: RFBStream
    private var handler: (@Sendable (SessionEvent) -> Void)?
    private let finished = DispatchSemaphore(value: 0)
    private var started = false

    private let lock = NSLock()   // guards everything down to the next mark
    private var _stats = SessionStats()
    private var ready = false
    private var stopping = false
    private var visible = true
    private var quality: Quality
    private var pendingTrust: TrustRequest?
    private var localText: String?
    private var extendedClipboard = false
    private var serverClipFlags: UInt32 = 0
    private var canResize = false
    private var screens: [RemoteScreen] = []
    private var wantedSize: (Int, Int)?
    private var continuous = false
    private var requestPending = false
    private var _receiveTime: Double = 0, busyTime: Double = 0, busyBytes = 0.0
    // ----

    private var isApple = false
    private var fenceSupported = false
    private var decoder: RFBDecoder!
    private let input = DispatchQueue(label: "xrd.vnc.send")

    public init(_ config: VNCConfiguration) throws {
        self.config = config
        quality = config.quality
        stream = try RFBStream()
    }

    public var stats: SessionStats {
        var s = lock.withLock { _stats }
        s.bytesIn = stream.bytesIn
        s.latency = lock.withLock { ready } ? stream.latency : nil
        return s
    }
    /// For the adaptive controller, which calls this once a second. slowest: how long the slowest large update took to arrive, in
    /// milliseconds. saturated: updates of any size kept the network busy most of that second, below 1 MB/s. Without that limit a fast
    /// network with a server that draws slowly would count too.
    public func takeLoad() -> (slowest: Double, saturated: Bool) {
        lock.withLock {
            defer { (_receiveTime, busyTime, busyBytes) = (0, 0, 0) }
            return (_receiveTime, busyTime > 0.6 && busyBytes / busyTime < 1_000_000)
        }
    }

    public func start(_ handler: @escaping @Sendable (SessionEvent) -> Void) {
        self.handler = handler
        started = true
        let thread = Thread { [self] in
            var failure = SessionError.ended("The remote computer ended the session")
            do { try run() } catch let e as SessionError { failure = e } catch { failure = .protocolError("\(error)") }
            let cancelled = lock.withLock { ready = false; return stopping }
            stream.cancel()
            handler(.ended(cancelled ? .cancelled : failure))
            finished.signal()
        }
        thread.name = "XRD VNC"
        thread.stackSize = 1 << 20
        thread.start()
    }

    public func stop() {
        guard started else { return }
        let trust = lock.withLock { stopping = true; ready = false; return pendingTrust }
        trust?.reply(false)
        stream.cancel()
        finished.wait()
        finished.signal()
        input.sync {}
    }

    // MARK: Handshake

    private func run() throws {
        try stream.connect(host: config.target.host, port: config.target.port, timeout: config.timeout)
        stream.readTimeout = config.timeout * 1000
        let version = try stream.bytes(12)
        guard version.starts(with: Array("RFB ".utf8)), version[7] == 46, version[11] == 10,
              let major = Int(String(decoding: version[4..<7], as: UTF8.self)), let minor = Int(String(decoding: version[8..<11], as: UTF8.self)),
              major >= 3 else { throw SessionError.protocolError("This is not a VNC server") }
        isApple = major == 3 && minor == 889
        let level = major > 3 || minor >= 8 ? 8 : minor == 7 ? 7 : 3
        try stream.write(Array("RFB 003.00\(level)\n".utf8))
        try authenticate(level)
        stream.readTimeout = max(config.timeout, 45) * 1000

        try stream.write([1])   // share the screen with other viewers
        let width = try stream.u16(), height = try stream.u16()
        try stream.skip(16)
        let nameLength = Int(try stream.u32())
        guard nameLength <= 65536 else { throw SessionError.protocolError("The server sent a damaged name") }
        let name = String(decoding: try stream.bytes(nameLength), as: UTF8.self)
        guard framebuffer.resize(width: width, height: height) else { throw SessionError.protocolError("The server reports an impossible screen size") }

        let format: RFBPixelFormat = config.colorDepth <= 16 ? .rgb565 : .bgrx
        decoder = RFBDecoder(stream: stream, framebuffer: framebuffer, format: format)
        try stream.write([0, 0, 0, 0] + format.wire)
        try sendEncodings()
        if isApple { try stream.write(ApplePasteboard.viewerInfo + ApplePasteboard.watch) }
        lock.withLock {
            _stats.server = isApple ? "macOS Screen Sharing" : name
            ready = true
        }
        stream.readTimeout = -1
        handler?(.resized(width: width, height: height))
        handler?(.connected)
        if isApple { handler?(.resizeSupport(.unavailable("macOS Screen Sharing keeps the resolution of the remote display."))) }
        handler?(.clipboardAvailable)
        try requestUpdate(incremental: false)
        while true { try message() }
    }

    private func failureReason() throws -> String {
        let n = Int(try stream.u32())
        return n > 0 && n <= 4096 ? String(decoding: try stream.bytes(n), as: UTF8.self) : ""
    }

    private func authenticate(_ level: Int) throws {
        var offered: [UInt8]
        if level == 3 {
            let t = try stream.u32()
            if t == 0 { throw SessionError.authentication(try failureReason()) }
            offered = [UInt8(truncatingIfNeeded: t)]
        } else {
            offered = try stream.bytes(Int(try stream.u8()))
            if offered.isEmpty { throw SessionError.authentication("The server refused the connection. \(try failureReason())") }
        }
        let hasUser = !config.target.username.isEmpty
        let order: [UInt8] = hasUser ? [19, 30, 2, 1] : [19, 2, 1, 30]
        guard let choice = order.first(where: offered.contains) else {
            throw SessionError.unsupported("The server only offers sign-in methods that XRD does not support (\(offered.map(String.init).joined(separator: ", "))). On RealVNC servers, set Encryption to \"Prefer off\" and Authentication to \"VNC password\".")
        }
        if level > 3 { try stream.write([choice]) }
        switch choice {
        case 19: try veNCrypt()
        case 30:
            try appleAuth()
            note(security: "Mac account sign-in; the screen itself is not encrypted", encrypted: false)
        case 2:
            try vncAuth()
            note(security: "VNC password; the connection is not encrypted", encrypted: false)
        default: note(security: "No password; the connection is not encrypted", encrypted: false)
        }
        if choice != 1 || level == 8 {
            guard try stream.u32() == 0 else {
                let reason = level == 8 ? (try? failureReason()) ?? "" : ""
                throw SessionError.authentication(reason.isEmpty ? "The server did not accept the user name or password." : reason)
            }
        }
    }

    private func note(security: String, encrypted: Bool) { lock.withLock { (_stats.security, _stats.encrypted) = (security, encrypted) } }

    private func requirePassword() throws {
        if config.target.password.isEmpty { throw SessionError.authentication("This computer needs a password.") }
    }

    private func vncAuth() throws {
        let challenge = try stream.bytes(16)
        try requirePassword()
        var out = [UInt8](repeating: 0, count: 16)
        guard xrd_vnc_des(config.target.password, challenge, &out) else { throw SessionError.unsupported("VNC password sign-in is not available") }
        try stream.write(out)
    }

    private func appleAuth() throws {
        let generator = try stream.u16(), keyLength = try stream.u16()
        guard (16...1024).contains(keyLength) else { throw SessionError.protocolError("The Mac sent a damaged key") }
        let prime = try stream.bytes(keyLength), peer = try stream.bytes(keyLength)
        guard !config.target.username.isEmpty, !config.target.password.isEmpty else {
            throw SessionError.authentication("This Mac needs the user name and password of a Mac account.")
        }
        guard config.target.username.utf8.count < 64, config.target.password.utf8.count < 64 else {
            throw SessionError.authentication("Screen Sharing accepts at most 63 characters for the user name and for the password.")
        }
        var mine = [UInt8](repeating: 0, count: keyLength), sealed = [UInt8](repeating: 0, count: 128)
        guard xrd_ard_auth(UInt16(generator), prime, peer, keyLength, config.target.username, config.target.password, &mine, &sealed) else {
            throw SessionError.protocolError("The Mac sent an unsafe key")
        }
        // The Mac prepares the desktop now, which can take longer than any network answer.
        stream.readTimeout = max(config.timeout, 45) * 1000
        try stream.write(sealed + mine)
    }

    private func veNCrypt() throws {
        let major = try stream.u8(), minor = try stream.u8()
        guard major > 0 || minor >= 2 else { throw SessionError.unsupported("The server uses an old version of VeNCrypt") }
        try stream.write([0, 2])
        guard try stream.u8() == 0 else { throw SessionError.unsupported("The server refused VeNCrypt 0.2") }
        let offered = try (0..<Int(try stream.u8())).map { _ in try stream.u32() }
        // X509 first: only a certificate can show that this is the same server as last time.
        let hasUser = !config.target.username.isEmpty
        let order: [UInt32] = hasUser ? [262, 261, 260, 259, 258, 257] : [261, 260, 258, 257, 262, 259]
        guard let choice = order.first(where: offered.contains) else { throw SessionError.unsupported("The server offers no encrypted sign-in that XRD supports") }
        var m = RFBMessage()
        m.u32(choice)
        try stream.write(m.bytes)
        guard try stream.u8() == 1 else { throw SessionError.protocolError("The server could not start TLS") }
        let certified = choice >= 260
        try stream.startTLS(anonymous: !certified, host: config.target.host, timeout: config.timeout)
        if certified {
            guard let print = stream.fingerprint else { throw SessionError.untrustedServer }
            try confirm(fingerprint: print, subject: config.target.host)
            note(security: "TLS with a trusted certificate", encrypted: true)
        } else {
            note(security: "TLS without a certificate; the server's identity is not verified", encrypted: true)
        }
        switch choice {
        case 258, 261: try vncAuth()
        case 259, 262:
            guard hasUser else { throw SessionError.authentication("This computer needs a user name and password.") }
            try requirePassword()
            let user = Array(config.target.username.utf8), password = Array(config.target.password.utf8)
            var p = RFBMessage()
            p.u32(UInt32(user.count))
            p.u32(UInt32(password.count))
            try stream.write(p.bytes + user + password)
        default: break
        }
    }

    private func confirm(fingerprint: String, subject: String) throws {
        let request = TrustRequest(fingerprint: fingerprint, subject: subject)
        let stopped = lock.withLock { pendingTrust = request; return stopping }
        if stopped { throw SessionError.cancelled }
        handler?(.trust(request))
        let ok = request.wait()
        lock.withLock { pendingTrust = nil }
        guard ok else { throw SessionError.untrustedServer }
    }

    // MARK: Client messages

    private func sendEncodings() throws {
        let q = lock.withLock { quality }
        let all: [Int32]
        switch config.encoding {
        case .auto: all = q == .best ? [RFBEncoding.zrle, RFBEncoding.tight, RFBEncoding.hextile] : [RFBEncoding.tight, RFBEncoding.zrle, RFBEncoding.hextile]
        case .tight: all = [RFBEncoding.tight, RFBEncoding.zrle, RFBEncoding.hextile]
        case .zrle: all = [RFBEncoding.zrle, RFBEncoding.hextile]
        case .hextile: all = [RFBEncoding.hextile]
        case .raw: all = []
        }
        var list = [RFBEncoding.copyRect] + all + [RFBEncoding.raw]
        list += [RFBEncoding.desktopSize, RFBEncoding.extendedDesktopSize, RFBEncoding.lastRect, RFBEncoding.cursor, RFBEncoding.cursorWithAlpha,
                 RFBEncoding.fence, RFBEncoding.continuousUpdates, RFBEncoding.extendedClipboard]
        // JPEG quality 0...9 is -32...-23 and compression 0...9 is -256...-247; leaving them out keeps the picture lossless.
        switch q {
        case .low: list += [Int32(-30), -250]
        case .balanced: list += [Int32(-26), -254]
        case .high: list += [Int32(-23), -255]
        case .best: list += [Int32(-255)]
        }
        var m = RFBMessage(2)
        m.pad(1)
        m.u16(list.count)
        list.forEach { m.s32($0) }
        try stream.write(m.bytes)
    }

    private func requestUpdate(incremental: Bool) throws {
        let size = framebuffer.size
        var m = RFBMessage(3)
        m.u8(incremental ? 1 : 0)
        m.u16(0); m.u16(0); m.u16(size.width); m.u16(size.height)
        lock.withLock { requestPending = true }
        try stream.write(m.bytes)
    }

    private func setContinuous(_ on: Bool) throws {
        let size = framebuffer.size
        var m = RFBMessage(150)
        m.u8(on ? 1 : 0)
        m.u16(0); m.u16(0); m.u16(size.width); m.u16(size.height)
        try stream.write(m.bytes)
    }

    /// Queues a message; the caller (the user interface) never waits for the network.
    private func send(_ make: @escaping (VNCSession) throws -> Void) {
        guard lock.withLock({ ready }) else { return }
        input.async { [weak self] in
            guard let self, self.lock.withLock({ self.ready }) else { return }
            try? make(self)
        }
    }

    public func pointer(x: Int, y: Int, buttons: PointerButtons) {
        // RFB: 1 left, 2 middle, 3 right, 8 back, 9 forward. The last one needs an extension.
        var mask = buttons.rawValue & 7
        if buttons.contains(.back) { mask |= 128 }
        send { try $0.sendPointer(mask, x, y) }
    }
    private func sendPointer(_ mask: UInt8, _ x: Int, _ y: Int) throws {
        let size = framebuffer.size
        var m = RFBMessage(5)
        m.u8(mask)
        m.u16(min(max(x, 0), size.width - 1))
        m.u16(min(max(y, 0), size.height - 1))
        try stream.write(m.bytes)
    }
    public func scroll(x: Int, y: Int, stepsX: Int, stepsY: Int) {
        send { s in
            for (steps, positive, negative) in [(stepsY, UInt8(8), UInt8(16)), (stepsX, UInt8(32), UInt8(64))] {
                for _ in 0..<min(abs(steps), 20) {
                    try s.sendPointer(steps > 0 ? positive : negative, x, y)
                    try s.sendPointer(0, x, y)
                }
            }
        }
    }
    public func key(_ key: KeyInput, down: Bool) {
        keysym(KeyMap.keysym(key, appleServer: isApple), down: down)
    }
    public func keysym(_ keysym: UInt32, down: Bool) {
        guard keysym != 0 else { return }
        send { s in
            var m = RFBMessage(4)
            m.u8(down ? 1 : 0)
            m.pad(2)
            m.u32(keysym)
            try s.stream.write(m.bytes)
        }
    }

    public func setQuality(_ q: Quality) {
        let changed = lock.withLock { defer { quality = q }; return quality != q }
        if changed { send { try $0.sendEncodings() } }
    }

    public func setVisible(_ v: Bool) {
        let changed = lock.withLock { defer { visible = v }; return visible != v }
        guard changed else { return }
        send { s in
            if s.lock.withLock({ s.continuous }) { try s.setContinuous(v) }
            if v, !s.lock.withLock({ s.requestPending }) { try s.requestUpdate(incremental: true) }
        }
    }

    public func requestSize(width: Int, height: Int, scalePercent: Int) {
        let now = lock.withLock { () -> Bool in
            wantedSize = (width, height)
            return canResize
        }
        if now { send { try $0.applyWantedSize() } }
    }

    private func applyWantedSize() throws {
        let (want, screen) = lock.withLock { () -> ((Int, Int)?, RemoteScreen?) in
            defer { wantedSize = nil }
            return (wantedSize, screens.first)
        }
        guard let want, (64...Framebuffer.maximumSide).contains(want.0), (64...Framebuffer.maximumSide).contains(want.1), framebuffer.size != want else { return }
        var m = RFBMessage(251)
        m.pad(1)
        m.u16(want.0); m.u16(want.1)
        m.u8(1); m.pad(1)
        m.u32(screen?.id ?? 0)
        m.u16(0); m.u16(0); m.u16(want.0); m.u16(want.1)
        m.u32(screen?.flags ?? 0)
        try stream.write(m.bytes)
    }

    // MARK: Clipboard

    private enum Clip {
        static let text: UInt32 = 1, caps: UInt32 = 1 << 24, request: UInt32 = 1 << 25, peek: UInt32 = 1 << 26, notify: UInt32 = 1 << 27, provide: UInt32 = 1 << 28
    }

    public func setClipboard(_ text: String) {
        guard text.utf8.count <= ClipboardLimit.bytes else { return }
        let extended = lock.withLock { () -> Bool in
            localText = text
            return extendedClipboard
        }
        if isApple {
            if let m = ApplePasteboard.message(text) { send { try $0.stream.write(m) } }
        } else if extended {
            send { s in
                let flags = s.lock.withLock { s.serverClipFlags }
                if flags & Clip.notify != 0 { try s.sendExtended(Clip.notify | Clip.text) } else { try s.provideText() }
            }
        } else {
            let latin = text.unicodeScalars.map { $0.value < 256 ? UInt8($0.value) : UInt8(ascii: "?") }
            if text.unicodeScalars.contains(where: { $0.value > 255 }) {
                handler?(.clipboardNotice("This server accepts only Western European text. Other characters were replaced by \"?\"."))
            }
            send { s in
                var m = RFBMessage(6)
                m.pad(3)
                m.u32(UInt32(latin.count))
                try s.stream.write(m.bytes + latin)
            }
        }
    }

    private func sendExtended(_ flags: UInt32, _ payload: [UInt8] = []) throws {
        var m = RFBMessage(6)
        m.pad(3)
        m.s32(-Int32(4 + payload.count))
        m.u32(flags)
        try stream.write(m.bytes + payload)
    }

    private func provideText() throws {
        guard let text = lock.withLock({ localText }) else { return }
        let body = Array(text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n").utf8) + [0]
        var plain = RFBMessage()
        plain.u32(UInt32(body.count))
        plain.bytes += body
        var packed = [UInt8](repeating: 0, count: plain.bytes.count + plain.bytes.count / 100 + 128)
        let n = xrd_deflate(plain.bytes, plain.bytes.count, &packed, packed.count, true)
        if n > 0 { try sendExtended(Clip.provide | Clip.text, Array(packed[..<n])) }
    }

    private func applePasteboard() throws {
        try stream.skip(7)
        let size = Int(try stream.u32()), packed = Int(try stream.u32())
        guard size > 0 else { return try stream.skip(packed) }
        // Pictures and formatted text travel along, so allow more than the text limit.
        guard size <= ClipboardLimit.bytes * 8, packed <= ClipboardLimit.bytes * 8 else {
            try stream.skip(packed)
            handler?(.clipboardNotice("The remote clipboard is too large and was not copied."))
            return
        }
        let data = try stream.bytes(packed)
        guard let archive = try? Inflater().run(data, capacity: size), let text = ApplePasteboard.text(in: archive), !text.isEmpty else { return }
        guard text.utf8.count <= ClipboardLimit.bytes else {
            handler?(.clipboardNotice("The remote clipboard is larger than 8 MB and was not copied."))
            return
        }
        // A Mac also reports the text that came from here.
        if lock.withLock({ localText }) != text { handler?(.clipboardText(text)) }
    }

    private func serverCutText() throws {
        try stream.skip(3)
        let length = Int(try stream.s32())
        if length >= 0 {
            guard length <= ClipboardLimit.bytes else {
                try stream.skip(length)
                handler?(.clipboardNotice("The remote clipboard is larger than 8 MB and was not copied."))
                return
            }
            let data = try stream.bytes(length)
            // The standard says Latin-1. Apple sends UTF-8, and Latin-1 text is almost never valid UTF-8 by accident.
            let text = String(validating: data, as: UTF8.self) ?? String(String.UnicodeScalarView(data.map { Unicode.Scalar($0) }))
            if !text.isEmpty { handler?(.clipboardText(text.replacingOccurrences(of: "\r\n", with: "\n"))) }
            return
        }
        let size = -length
        guard size >= 4, size <= ClipboardLimit.bytes + 1024 else { throw SessionError.protocolError("The server sent a damaged clipboard message") }
        let flags = try stream.u32()
        let payload = try stream.bytes(size - 4)
        if flags & Clip.caps != 0 {
            lock.withLock { extendedClipboard = true; serverClipFlags = flags }
            var m = RFBMessage()
            m.u32(0)   // 0: announce text first, never send it unasked
            try sendExtended(Clip.caps | Clip.request | Clip.peek | Clip.notify | Clip.provide | Clip.text, m.bytes)
            if lock.withLock({ localText != nil }) { try sendExtended(Clip.notify | Clip.text) }
        } else if flags & Clip.provide != 0, flags & Clip.text != 0 {
            // One byte above the limit still has to inflate, so the size check below can report it.
            guard let plain = try? Inflater().run(payload, capacity: ClipboardLimit.bytes * 2), plain.count >= 4 else {
                handler?(.clipboardNotice("The remote clipboard was too large or damaged and was not copied."))
                return
            }
            let n = Int(plain[0]) << 24 | Int(plain[1]) << 16 | Int(plain[2]) << 8 | Int(plain[3])
            guard n <= plain.count - 4, n <= ClipboardLimit.bytes else { return }
            let text = String(decoding: plain[4..<4 + n].prefix { $0 != 0 }, as: UTF8.self)
            if !text.isEmpty { handler?(.clipboardText(text.replacingOccurrences(of: "\r\n", with: "\n"))) }
        } else if flags & Clip.notify != 0 {
            if flags & Clip.text != 0 { try sendExtended(Clip.request | Clip.text) }
        } else if flags & Clip.request != 0 {
            if flags & Clip.text != 0 { try provideText() }
        } else if flags & Clip.peek != 0 {
            try sendExtended(Clip.notify | (lock.withLock { localText != nil } ? Clip.text : 0))
        }
    }

    // MARK: Server messages

    private func message() throws {
        switch try stream.u8() {
        case 0: try update()
        case 1:
            try stream.skip(3)
            try stream.skip(6 * (try stream.u16()))
        case 2: handler?(.bell)
        case 3: try serverCutText()
        case 20 where isApple:
            // Mac status: 2 means that its clipboard changed.
            try stream.skip(1)
            let body = try stream.bytes(Int(try stream.u16()))
            if body.count >= 4, body[2] == 0, body[3] == 2 { try stream.write(ApplePasteboard.fetch) }
        case 31 where isApple: try applePasteboard()
        case 150:
            // The first one announces support, a later one confirms that updates have stopped.
            let first = lock.withLock { defer { continuous = true }; return !continuous }
            if first, lock.withLock({ visible }) { try setContinuous(true) }
        case 248:
            try stream.skip(3)
            let flags = try stream.u32()
            let payload = try stream.bytes(Int(try stream.u8()))
            fenceSupported = true
            if flags & 0x8000_0000 != 0 {
                var m = RFBMessage(248)
                m.pad(3)
                m.u32(flags & 7)
                m.u8(UInt8(payload.count))
                try stream.write(m.bytes + payload)
            }
        case let type: throw SessionError.protocolError("The server sent an unknown message (\(type))")
        }
    }

    private func update() throws {
        lock.withLock { requestPending = false }
        try stream.skip(1)
        let count = try stream.u16()
        let bytesBefore = stream.bytesIn, waitedBefore = stream.waited
        var resized = false
        var i = 0
        while count == 0xFFFF || i < count {
            i += 1
            let r = PixelRect(x: try stream.u16(), y: try stream.u16(), width: try stream.u16(), height: try stream.u16())
            let encoding = try stream.s32()
            switch encoding {
            case RFBEncoding.lastRect: i = Int.max / 2
            case RFBEncoding.desktopSize:
                try resize(r.width, r.height)
                resized = true
            case RFBEncoding.extendedDesktopSize: resized = try extendedDesktopSize(r) || resized
            case RFBEncoding.cursor: try deliver(decoder.cursor(r))
            case RFBEncoding.cursorWithAlpha: try deliver(decoder.alphaCursor(r))
            case RFBEncoding.desktopName: try stream.skip(Int(min(try stream.u32(), 65536)))
            default:
                try decoder.decode(encoding, r)
                if let name = RFBEncoding.name(encoding) { lock.withLock { _stats.codec = name } }
            }
            if i > Int.max / 4 { break }
        }
        let bytes = stream.bytesIn - bytesBefore
        let (isContinuous, isVisible) = lock.withLock { () -> (Bool, Bool) in
            _stats.frames += 1
            let waited = stream.waited - waitedBefore
            busyTime += waited
            busyBytes += Double(bytes)
            if bytes > 24_000 { _receiveTime = max(_receiveTime, waited * 1000) }
            return (continuous, visible)
        }
        handler?(.frame)
        if isContinuous {
            if resized { try setContinuous(isVisible) }
            if resized { try requestUpdate(incremental: false) }
        } else if isVisible {
            try requestUpdate(incremental: !resized)
        }
        if lock.withLock({ canResize && wantedSize != nil }) { try applyWantedSize() }
    }

    private func deliver(_ c: RemoteCursor?) throws { handler?(c.map { .cursor($0) } ?? .cursorHidden) }

    private func resize(_ w: Int, _ h: Int) throws {
        guard framebuffer.resize(width: w, height: h) else { throw SessionError.protocolError("The server reports an impossible screen size") }
        handler?(.resized(width: w, height: h))
    }

    /// Returns true when the size changed.
    private func extendedDesktopSize(_ r: PixelRect) throws -> Bool {
        let n = Int(try stream.u8())
        try stream.skip(3)
        var list: [RemoteScreen] = []
        for _ in 0..<n {
            let id = try stream.u32()
            let rect = PixelRect(x: try stream.u16(), y: try stream.u16(), width: try stream.u16(), height: try stream.u16())
            list.append(RemoteScreen(id: id, rect: rect, flags: try stream.u32()))
        }
        if r.x == 1, r.y != 0 {   // the answer to our own request
            let why = r.y == 1 ? "The server does not allow viewers to change the resolution." : r.y == 2 ? "The server has no memory for this resolution." : "The server does not support this resolution."
            handler?(.resizeSupport(.unavailable(why)))
            return false
        }
        let first = lock.withLock { () -> Bool in
            defer { canResize = true }
            screens = list
            return !canResize
        }
        if first, !isApple { handler?(.resizeSupport(.available)) }
        handler?(.screens(list))
        let old = framebuffer.size
        guard old.width != r.width || old.height != r.height else { return false }
        try resize(r.width, r.height)
        return true
    }
}
