import AppKit
import Observation
import SwiftUI
import XRDKit

/// One session window: connects, reconnects, keeps the clipboards in step and adapts the quality.
@MainActor @Observable
final class SessionController: NSObject, NSWindowDelegate {
    enum Phase: Equatable {
        case idle, connecting, connected
        case reconnecting(Int)
        case failed(SessionError)
    }
    enum ClipboardState: Equatable {
        case off, paused, waiting, active
        case needsPermission
        var text: String {
            switch self {
            case .off: "Clipboard sharing is off for this connection."
            case .paused: "Clipboard sharing is paused."
            case .waiting: "The remote computer has not opened its clipboard."
            case .active: "Clipboard sharing is active."
            case .needsPermission: "macOS does not let XRD read the clipboard without asking. Allow it in System Settings > Privacy & Security > Paste from Other Apps."
            }
        }
    }

    private(set) var device: Device
    private(set) var phase = Phase.idle
    private(set) var options: SessionOptions
    private(set) var session: RemoteSession?
    private(set) var stats = SessionStats()
    private(set) var remoteSize = CGSize.zero
    private(set) var resize = ResizeSupport.unknown
    private(set) var screens: [RemoteScreen] = []
    private(set) var throughput = 0.0          // bytes per second
    private(set) var frameRate = 0
    private(set) var level: Quality            // what adaptive quality uses now
    private(set) var notice: String?
    var trust: (request: TrustRequest, known: String?)?
    var askCredentials = false
    var clipboardPaused = false { didSet { if !clipboardPaused { lastChangeCount = -1 } } }
    var captureKeys = true
    var showInfo = false
    var selectedScreen: UInt32?
    var scaling: ScalingMode { didSet { view.needsRedraw() } }

    @ObservationIgnored let view = RemoteView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800))
    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var window: NSWindow?
    @ObservationIgnored private var password: String?
    @ObservationIgnored private let saved: Bool
    @ObservationIgnored private var tunnel: SSHTunnel?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private var adaptive: AdaptiveController
    @ObservationIgnored private var recent: RecentConnection?
    @ObservationIgnored private var clipboardReady = false
    @ObservationIgnored private var lastChangeCount = -1
    @ObservationIgnored private var lastText = ""
    @ObservationIgnored private var lastBytes: UInt64 = 0
    @ObservationIgnored private var lastFrames: UInt64 = 0
    @ObservationIgnored private var resizeTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    init(device: Device, password: String?, saved: Bool, model: AppModel) {
        self.device = device
        self.password = password
        self.saved = saved
        self.model = model
        let o = model.library.options(for: device)
        options = o
        scaling = o.scaling
        level = o.quality
        adaptive = AdaptiveController(ceiling: o.quality)
        super.init()
        view.controller = self
    }

    var isApple: Bool { stats.server == "macOS Screen Sharing" }
    var adaptiveIsActive: Bool { options.adaptive && device.proto == .vnc && options.vnc.encoding.allowsQuality }
    private var needsUserName: Bool { device.proto == .rdp }

    /// An SSH tunnel protects a server that has no encryption of its own.
    var isEncrypted: Bool { stats.encrypted || !device.sshTunnel.isEmpty }
    var securityText: String { device.sshTunnel.isEmpty ? stats.security : "SSH tunnel through \(device.sshTunnel). " + stats.security }

    // MARK: Window

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: SessionView(controller: self))
            host.sceneBridgingOptions = [.toolbars]
            host.sizingOptions = []
            let w = NSWindow(contentViewController: host)
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.title = device.displayName
            w.tabbingMode = .preferred
            w.tabbingIdentifier = "xrd.session"
            w.collectionBehavior = [.fullScreenPrimary]
            w.isReleasedWhenClosed = false
            w.delegate = self
            let area = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            w.setContentSize(NSSize(width: min(1280, area.width * 0.9), height: min(800, area.height * 0.85)))
            w.minSize = NSSize(width: 480, height: 320)
            w.center()
            w.setFrameAutosaveName("session-\(device.id.uuidString)")
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(view)
    }
    func close() { window?.close() }
    func toggleFullScreen() { window?.toggleFullScreen(nil) }

    func windowWillClose(_ n: Notification) {
        disconnect()
        ticker?.invalidate()
        window?.delegate = nil
        window = nil
        model?.sessionClosed(self)
    }
    func windowDidBecomeKey(_ n: Notification) {
        window?.makeFirstResponder(view)
        syncLocks()
        sendClipboard()
    }
    func windowDidResignKey(_ n: Notification) { view.releaseAll() }
    func windowDidChangeOcclusionState(_ n: Notification) {
        session?.setVisible(window?.occlusionState.contains(.visible) ?? true)
    }

    // MARK: Connection

    func connect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        if let password { proceed(password); return }
        // The Keychain may ask the user first, so read it away from the main thread.
        if case .reconnecting = phase {} else { phase = .connecting }
        generation += 1
        let mine = generation, id = device.id
        Task {
            let secret = await Task.detached { Keychain.password(for: id) }.value ?? ""
            if generation == mine { proceed(secret) }
        }
    }

    private func proceed(_ secret: String) {
        if needsUserName, device.username.isEmpty || secret.isEmpty {
            phase = .idle
            askCredentials = true
            return
        }
        start(password: secret)
    }

    func signIn(username: String, password: String, remember: Bool) {
        askCredentials = false
        device.username = username
        self.password = password
        if saved, let model, let i = model.library.devices.firstIndex(where: { $0.id == device.id }) {
            model.library.devices[i].username = username
            model.library.devices[i].savePassword = remember
            if remember { Keychain.set(password, for: device.id, label: device.displayName) }
        }
        connect()
    }

    private func start(password: String) {
        stopSession()
        if case .reconnecting = phase {} else { phase = .connecting }
        generation += 1
        let mine = generation
        clipboardReady = false
        resize = .unknown
        level = options.quality
        adaptive = AdaptiveController(ceiling: options.quality)
        let pixels = wantedPixels()
        let d = device, o = options, timeout = model?.library.settings.connectTimeout ?? 15
        let flag = view.pending
        let handler: @Sendable (SessionEvent) -> Void = { [weak self] e in
            if case .frame = e { flag.set(); return }
            DispatchQueue.main.async { MainActor.assumeIsolated { if let self, self.generation == mine { self.handle(e) } } }
        }
        if d.sshTunnel.isEmpty {
            launch(host: d.host, port: d.port, password: password, options: o, pixels: pixels, timeout: timeout, handler: handler)
        } else {
            let t = SSHTunnel()
            tunnel = t
            Task.detached {
                do {
                    try t.open(destination: d.sshTunnel, host: d.host, port: d.port)
                    await MainActor.run { if self.generation == mine { self.launch(host: "127.0.0.1", port: t.port, password: password, options: o, pixels: pixels, timeout: timeout, handler: handler) } }
                } catch {
                    let e = error as? SessionError ?? .network("\(error)")
                    await MainActor.run { if self.generation == mine { self.handle(.ended(e)) } }
                }
            }
        }
    }

    private func launch(host: String, port: Int, password: String, options o: SessionOptions, pixels: (Int, Int, Int), timeout: Int, handler: @escaping @Sendable (SessionEvent) -> Void) {
        let target = ConnectionTarget(host: host, port: port, username: device.username, password: password, domain: device.domain)
        let s: RemoteSession
        if device.proto == .rdp {
            var c = RDPConfiguration(target: target)
            (c.width, c.height, c.scalePercent) = pixels
            c.quality = o.quality
            c.colorDepth = o.colorDepth
            c.h264 = o.rdp.hardwareVideo
            c.dynamicResolution = o.rdp.resolution == .matchWindow
            c.clipboard = o.clipboard != .off
            c.audio = o.rdp.audio
            c.unicodeKeyboard = o.rdp.unicodeKeyboard
            c.sharedFolder = device.sharedFolder
            c.timeout = timeout
            s = RDPSession(c)
        } else {
            var c = VNCConfiguration(target: target)
            c.quality = o.quality
            c.colorDepth = o.colorDepth
            c.encoding = o.vnc.encoding
            c.timeout = timeout
            do { s = try VNCSession(c) } catch { phase = .failed(error as? SessionError ?? .network("\(error)")); return }
        }
        session = s
        view.framebuffer = s.framebuffer
        s.start(handler)
    }

    /// Ends the session thread away from the main thread, because it may be busy with the network.
    private func stopSession() {
        generation += 1
        let old = session, oldTunnel = tunnel
        session = nil
        tunnel = nil
        trust?.request.reply(false)
        trust = nil
        oldTunnel?.close()   // here and not in the background, so that ssh also ends when the app quits
        if let old { DispatchQueue.global().async { old.stop() } }
    }

    func disconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        view.releaseAll()
        captureThumbnail()
        finishRecent()
        stopSession()
        ticker?.invalidate()
        phase = .idle
    }
    func reconnect() {
        disconnect()
        connect()
    }

    private func handle(_ e: SessionEvent) {
        switch e {
        case .connected: connected()
        case .ended(let error): ended(error)
        case .trust(let r): decide(r)
        case .resized(let w, let h):
            remoteSize = CGSize(width: w, height: h)
            view.remoteSizeChanged()
        case .cursor(let c): view.setCursor(c)
        case .cursorHidden: view.hideCursor()
        case .clipboardAvailable:
            clipboardReady = true
            lastChangeCount = -1
            sendClipboard()
        case .clipboardText(let t): receiveClipboard(t)
        case .clipboardNotice(let n): show(notice: n)
        case .resizeSupport(let r):
            resize = r
            if case .available = r { applyResolution() }
        case .screens(let s):
            screens = s
            if let id = selectedScreen, !s.contains(where: { $0.id == id }) { selectedScreen = nil }
            view.needsRedraw()
        case .bell: NSSound.beep()
        case .frame: break
        }
    }

    private func connected() {
        phase = .connected
        lastBytes = 0
        lastFrames = 0
        syncLocks()
        if let model {
            let now = Date()
            if recent == nil { recent = RecentConnection(deviceID: saved ? device.id : nil, name: device.displayName, proto: device.proto, host: device.host, port: device.port, started: now) }
            if let i = model.library.devices.firstIndex(where: { $0.id == device.id }) { model.library.devices[i].lastConnected = now }
            if model.library.settings.confirmClipboard, options.clipboard != .off, model.library.devices.first(where: { $0.id == device.id }) == nil { clipboardPaused = true; show(notice: "Clipboard sharing is paused for this new connection. Use the clipboard button to start it.") }
        }
        session?.setVisible(window?.occlusionState.contains(.visible) ?? true)
        ticker?.invalidate()
        ticker = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        window?.makeFirstResponder(view)
    }

    private func ended(_ error: SessionError) {
        let wasConnected = phase == .connected
        ticker?.invalidate()
        view.releaseAll()
        stopSession()
        let attempt: Int
        if case .reconnecting(let n) = phase { attempt = n + 1 } else { attempt = 1 }
        let limit = model?.library.settings.reconnectAttempts ?? 3
        // A first connection that fails is shown at once. Only a session that was up tries again by itself.
        if error.isTransient, attempt <= limit, wasConnected || attempt > 1 {
            phase = .reconnecting(attempt)
            reconnectTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(min(Double(1 << attempt), 15)))
                if !Task.isCancelled { self?.connect() }
            }
            return
        }
        finishRecent()
        phase = .failed(error)
        if case .authentication = error {
            password = nil   // it was wrong, so do not try it again
            askCredentials = true
        }
    }

    private func finishRecent() {
        guard var r = recent else { return }
        r.duration = Date().timeIntervalSince(r.started)
        model?.library.add(recent: r)
        recent = nil
    }

    // MARK: Trust

    private func decide(_ r: TrustRequest) {
        let key = TrustedServer.key(host: device.host, port: device.port)
        let known = model?.library.trusted[key]?.fingerprint
        if known == r.fingerprint { r.reply(true) } else { trust = (r, known) }
    }
    func answerTrust(_ yes: Bool, remember: Bool) {
        guard let t = trust else { return }
        trust = nil
        if yes, remember { model?.library.trusted[TrustedServer.key(host: device.host, port: device.port)] = TrustedServer(fingerprint: t.request.fingerprint, added: Date()) }
        t.request.reply(yes)
        window?.makeFirstResponder(view)
    }

    // MARK: Every half second

    @ObservationIgnored private var halfSeconds = 0
    private func tick() {
        guard let session, phase == .connected else { return }
        sendClipboard()
        halfSeconds += 1
        guard halfSeconds % 2 == 0 else { return }
        let s = session.stats
        throughput = lastBytes == 0 ? 0 : Double(s.bytesIn - min(lastBytes, s.bytesIn))
        frameRate = lastFrames == 0 ? 0 : Int(s.frames - min(lastFrames, s.frames))
        (lastBytes, lastFrames) = (s.bytesIn, s.frames)
        if s != stats { stats = s }
        if halfSeconds % 20 == 4 { captureThumbnail() }
        if adaptiveIsActive, let vnc = session as? VNCSession, let new = adaptive.sample(latency: s.latency, receiveTime: vnc.takeReceiveTime()) {
            level = new
            session.setQuality(new)
        }
    }

    private func captureThumbnail() {
        guard saved, phase == .connected, let image = view.snapshot(maxWidth: 480) else { return }
        model?.thumbnails[device.id] = image
    }

    private func show(notice text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in try? await Task.sleep(for: .seconds(6)); if !Task.isCancelled { self?.notice = nil } }
    }

    // MARK: Clipboard

    var clipboardState: ClipboardState {
        if options.clipboard == .off { return .off }
        if clipboardPaused { return .paused }
        if !clipboardReady || phase != .connected { return .waiting }
        if options.clipboard.sends, NSPasteboard.general.accessBehavior == .alwaysDeny { return .needsPermission }
        return .active
    }

    /// Reads the Mac clipboard only while this window has the keyboard, and only after it changed.
    private func sendClipboard() {
        guard clipboardReady, !clipboardPaused, options.clipboard.sends, phase == .connected, window?.isKeyWindow == true, let session else { return }
        let board = NSPasteboard.general
        guard board.changeCount != lastChangeCount, board.accessBehavior != .alwaysDeny else { return }
        lastChangeCount = board.changeCount
        let types = board.types ?? []
        // Password managers mark secrets with this type. They stay on the Mac.
        guard !types.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")), types.contains(.string),
              let text = board.string(forType: .string), !text.isEmpty, text != lastText else { return }
        guard text.utf8.count <= ClipboardLimit.bytes else { show(notice: "The text on the clipboard is larger than 8 MB and was not sent."); return }
        lastText = text
        session.setClipboard(text)
    }
    private func receiveClipboard(_ text: String) {
        guard !clipboardPaused, options.clipboard.receives, text != lastText else { return }
        lastText = text
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(text, forType: .string)
        lastChangeCount = board.changeCount   // our own change must not travel back
    }
    func setClipboardMode(_ m: ClipboardMode) {
        let needsReconnect = device.proto == .rdp && options.clipboard == .off && m != .off
        options.clipboard = m
        lastChangeCount = -1
        if needsReconnect { reconnect() }
    }

    // MARK: Quality and size

    func setQuality(_ q: Quality) {
        guard q != options.quality else { return }
        options.quality = q
        adaptive.ceiling = q
        if device.proto == .rdp { reconnect(); return }
        adaptive = AdaptiveController(ceiling: q)
        level = q
        session?.setQuality(q)
    }
    func setAdaptive(_ on: Bool) {
        options.adaptive = on
        adaptive = AdaptiveController(ceiling: options.quality)
        level = options.quality
        session?.setQuality(level)
    }
    func setResolution(_ r: ResolutionMode) {
        options[resolution: device.proto] = r
        if device.proto == .rdp { reconnect() } else { applyResolution() }
    }

    /// Width and height in remote pixels, and the scale factor for a Retina picture.
    private func wantedPixels() -> (Int, Int, Int) {
        if case .fixed(let w, let h) = options[resolution: device.proto] { return (w, h, 100) }
        let backing = options.retina ? (window?.backingScaleFactor ?? 1) : 1
        let size = view.bounds.size
        guard size.width >= 200, size.height >= 150 else { return (1280, 800, 100) }
        return (Int(size.width * backing), Int(size.height * backing), Int(backing * 100))
    }
    private func applyResolution() {
        if options[resolution: device.proto] == .server { return }
        let p = wantedPixels()
        session?.requestSize(width: p.0, height: p.1, scalePercent: p.2)
    }
    func viewResized() {
        guard phase == .connected, options[resolution: device.proto] == .matchWindow, resize == .available else { return }
        resizeTask?.cancel()
        resizeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            if !Task.isCancelled { self?.applyResolution() }
        }
    }

    private func syncLocks() { (session as? RDPSession)?.syncLocks(caps: NSEvent.modifierFlags.contains(.capsLock)) }

    /// Points per remote pixel for a 1:1 picture.
    var nativeScale: CGFloat { options.retina ? 1 / (window?.backingScaleFactor ?? 1) : 1 }

    /// The part of the remote desktop to show: everything, or one of its screens.
    var visiblePart: CGRect {
        let all = CGRect(origin: .zero, size: remoteSize)
        guard let id = selectedScreen, let s = screens.first(where: { $0.id == id }) else { return all }
        return CGRect(x: s.rect.x, y: s.rect.y, width: s.rect.width, height: s.rect.height).intersection(all)
    }

    func sendCtrlAltDelete() {
        guard let session else { return }
        let keys = [KeyInput(code: 59), KeyInput(code: 58), KeyInput(code: 117)]
        keys.forEach { session.key($0, down: true) }
        keys.reversed().forEach { session.key($0, down: false) }
    }
}

extension VNCEncoding {
    /// JPEG quality exists only in Tight.
    var allowsQuality: Bool { self == .auto || self == .tight }
}
