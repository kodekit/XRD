import CXRD
import Foundation

public struct RDPConfiguration: Sendable {
    public var target: ConnectionTarget
    public var width = 1920, height = 1080, scalePercent = 100
    public var quality = Quality.balanced
    public var colorDepth = 32
    public var h264 = true
    public var dynamicResolution = true
    public var clipboard = true
    public var audio = false
    public var unicodeKeyboard = false
    public var sharedFolder = ""
    public var timeout = 15
    public init(target: ConnectionTarget) { self.target = target }
}

public final class RDPSession: RemoteSession, @unchecked Sendable {
    public let framebuffer = Framebuffer()
    private let config: RDPConfiguration
    private var handle: OpaquePointer?
    private var handler: (@Sendable (SessionEvent) -> Void)?
    private let lock = NSLock()
    private var frames: UInt64 = 0
    private var pendingTrust: TrustRequest?
    private var stopping = false
    private var buttons: PointerButtons = []

    public static var backendVersion: String { String(cString: xrd_rdp_backend_version()) }

    public init(_ config: RDPConfiguration) { self.config = config }
    deinit { precondition(handle == nil, "stop() must run before a session goes away") }

    public var stats: SessionStats {
        lock.withLock {
            var s = SessionStats()
            guard let handle else { return s }
            var raw = xrd_rdp_stats()
            xrd_rdp_get_stats(handle, &raw)
            s.bytesIn = raw.bytes_in
            s.latency = raw.rtt_ms >= 0 ? raw.rtt_ms : nil
            s.frames = frames
            s.codec = raw.avc_frames > 0 ? "H.264" : raw.progressive_frames > 0 ? "RemoteFX Progressive" : raw.remotefx_frames > 0 ? "RemoteFX"
                : raw.gfx_version != 0 ? "RDP graphics pipeline" : "RDP bitmaps"
            s.security = "TLS with a trusted certificate"
            s.encrypted = true
            s.server = "FreeRDP \(Self.backendVersion)"
            return s
        }
    }

    private static func session(_ p: UnsafeMutableRawPointer?) -> RDPSession { Unmanaged<RDPSession>.fromOpaque(p!).takeUnretainedValue() }

    public func start(_ handler: @escaping @Sendable (SessionEvent) -> Void) {
        self.handler = handler
        var cb = xrd_rdp_callbacks()
        // The C side joins its thread in stop(), so this pointer never outlives self.
        cb.user = Unmanaged.passUnretained(self).toOpaque()
        cb.state = { user, state, error, message in
            let s = RDPSession.session(user), text = message.map { String(cString: $0) } ?? ""
            if state == XRD_RDP_CONNECTED { s.handler?(.connected); return }
            let e: SessionError
            switch error {
            case XRD_ERR_NETWORK: e = .network(text)
            case XRD_ERR_AUTH: e = .authentication("The computer did not accept the user name or password.")
            case XRD_ERR_ACCOUNT: e = .account(text)
            case XRD_ERR_CERTIFICATE: e = .untrustedServer
            case XRD_ERR_CANCELLED: e = .cancelled
            case XRD_ERR_TLS: e = .unsupported("A secure connection was not possible. The computer may allow only old RDP encryption, which XRD does not use. (\(text))")
            default: e = state == XRD_RDP_FAILED ? .protocolError(text) : .ended(text)
            }
            s.handler?(.ended(e))
        }
        cb.certificate = { user, fingerprint, subject in
            let s = RDPSession.session(user)
            let request = TrustRequest(fingerprint: String(cString: fingerprint!), subject: String(cString: subject!))
            if s.lock.withLock({ s.pendingTrust = request; return s.stopping }) { return false }
            s.handler?(.trust(request))
            let ok = request.wait()
            s.lock.withLock { s.pendingTrust = nil }
            return ok
        }
        cb.resize = { user, w, h in
            let s = RDPSession.session(user)
            s.framebuffer.resize(width: Int(w), height: Int(h))
            s.handler?(.resized(width: Int(w), height: Int(h)))
        }
        cb.frame = { user, pixels, stride, x, y, w, h in
            let s = RDPSession.session(user)
            let r = PixelRect(x: Int(x), y: Int(y), width: Int(w), height: Int(h))
            s.framebuffer.write(r) { base, outStride in
                for line in r.y..<r.y + r.height {
                    memcpy(base + line * outStride + r.x * 4, pixels! + line * Int(stride) + r.x * 4, r.width * 4)
                }
            }
            s.lock.withLock { s.frames += 1 }
            s.handler?(.frame)
        }
        cb.cursor = { user, pixels, w, h, hx, hy, hidden in
            let s = RDPSession.session(user)
            if let pixels {
                s.handler?(.cursor(RemoteCursor(width: Int(w), height: Int(h), hotX: Int(hx), hotY: Int(hy), pixels: Data(bytes: pixels, count: Int(w * h * 4)))))
            } else {
                s.handler?(hidden ? .cursorHidden : .cursor(nil))
            }
        }
        cb.clipboard_ready = { RDPSession.session($0).handler?(.clipboardAvailable) }
        cb.clipboard_text = { user, text, len in
            RDPSession.session(user).handler?(.clipboardText(String(decoding: UnsafeRawBufferPointer(start: text, count: len), as: UTF8.self)))
        }
        cb.display_control = { RDPSession.session($0).handler?(.resizeSupport(.available)) }

        let t = config.target
        let started: OpaquePointer? = withCStrings([t.host, t.username, t.password, t.domain, "Mac", config.sharedFolder]) { c in
            var k = xrd_rdp_config()
            k.host = c[0]
            k.port = UInt16(clamping: t.port)
            (k.username, k.password, k.domain) = (c[1], c[2], c[3])
            k.width = UInt32(min(max(config.width, 200), 8192))
            k.height = UInt32(min(max(config.height, 200), 8192))
            k.scale_percent = UInt32(min(max(config.scalePercent, 100), 500))
            k.color_depth = config.colorDepth <= 16 ? 16 : 32
            k.quality = Int32(config.quality.rawValue)
            k.graphics_pipeline = true
            k.h264 = config.h264
            k.dynamic_resolution = config.dynamicResolution
            k.clipboard = config.clipboard
            k.audio = config.audio
            if !config.sharedFolder.isEmpty { (k.drive_name, k.drive_path) = (c[4], c[5]) }
            k.connect_timeout_ms = UInt32(config.timeout * 1000)
            return lock.withLock {
                handle = xrd_rdp_start(&k, &cb)
                return handle
            }
        }
        if started == nil { handler(.ended(.protocolError("The RDP engine could not start"))) }
    }

    public func stop() {
        let (h, trust) = lock.withLock { () -> (OpaquePointer?, TrustRequest?) in
            stopping = true
            return (handle, pendingTrust)
        }
        trust?.reply(false)
        guard let h else { return }
        // Not under the lock: callbacks may need it before the thread can finish.
        lock.withLock { handle = nil }
        xrd_rdp_stop(h)
    }

    private func with(_ body: (OpaquePointer) -> Void) { lock.withLock { if let handle { body(handle) } } }

    private func clamp(_ x: Int, _ y: Int) -> (UInt16, UInt16) {
        let size = framebuffer.size
        return (UInt16(clamping: min(max(x, 0), max(size.width - 1, 0))), UInt16(clamping: min(max(y, 0), max(size.height - 1, 0))))
    }

    public func pointer(x: Int, y: Int, buttons new: PointerButtons) {
        let (px, py) = clamp(x, y)
        with { h in
            let changed = buttons.symmetricDifference(new)
            buttons = new
            if changed.isEmpty { xrd_rdp_mouse(h, 0x0800, px, py); return }
            for (button, flag) in [(PointerButtons.left, UInt16(0x1000)), (.right, 0x2000), (.middle, 0x4000)] where changed.contains(button) {
                xrd_rdp_mouse(h, flag | (new.contains(button) ? 0x8000 : 0), px, py)
            }
            for (button, flag) in [(PointerButtons.back, UInt16(1)), (.forward, 2)] where changed.contains(button) {
                xrd_rdp_mouse_extended(h, flag | (new.contains(button) ? 0x8000 : 0), px, py)
            }
        }
    }

    public func scroll(x: Int, y: Int, stepsX: Int, stepsY: Int) {
        let (px, py) = clamp(x, y)
        with { h in
            // The amount is a 9-bit two's complement number: 120 for each step.
            func turn(_ base: UInt16, _ steps: Int) {
                for _ in 0..<min(abs(steps), 20) { xrd_rdp_mouse(h, base | (steps > 0 ? 120 : 0x0100 | (0x0100 - 120)), px, py) }
            }
            turn(0x0200, stepsY)
            turn(0x0400, -stepsX)
        }
    }

    public func key(_ key: KeyInput, down: Bool) {
        with { h in
            if config.unicodeKeyboard, KeyMap.keysym(key, appleServer: false) != 0, !key.text.isEmpty, let first = key.text.unicodeScalars.first,
               first.value >= 0x20, first.value != 0x7F, !(0xF700...0xF8FF).contains(first.value) {
                for unit in key.text.utf16 { xrd_rdp_unicode(h, unit, down) }
            } else if let (code, extended) = KeyMap.scancode(key) {
                xrd_rdp_scancode(h, code, extended, down)
            }
        }
    }

    /// Num Lock is always on, because a Mac keypad types digits.
    public func syncLocks(caps: Bool) { with { xrd_rdp_sync_locks($0, caps, true) } }

    public func setClipboard(_ text: String) {
        guard text.utf8.count <= ClipboardLimit.bytes else { return }
        with { h in
            var t = text
            t.withUTF8 { b in b.withMemoryRebound(to: CChar.self) { xrd_rdp_set_clipboard(h, $0.baseAddress ?? UnsafePointer(bitPattern: 1)!, b.count) } }
        }
    }
    public func requestSize(width: Int, height: Int, scalePercent: Int) {
        guard config.dynamicResolution else { return }
        with { xrd_rdp_resize($0, UInt32(clamping: width), UInt32(clamping: height), UInt32(clamping: scalePercent)) }
    }
    /// RDP fixes its codecs when it connects. The server adapts on its own, so a change here needs a reconnect.
    public func setQuality(_ quality: Quality) {}
    public func setVisible(_ visible: Bool) { with { xrd_rdp_suppress_output($0, !visible) } }
}

private func withCStrings<R>(_ strings: [String], _ body: ([UnsafePointer<CChar>]) -> R) -> R {
    let copies = strings.map { strdup($0)! }
    defer {
        for c in copies {
            memset(c, 0, strlen(c))   // one of them is the password
            free(c)
        }
    }
    return body(copies.map { UnsafePointer($0) })
}
