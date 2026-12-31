import AppKit
import Metal
import QuartzCore
import XRDKit

/// Set by the session thread, cleared by the display link.
final class FrameFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = true
    func set() { lock.withLock { value = true } }
    func take() -> Bool { lock.withLock { defer { value = false }; return value } }
}

/// Draws the remote screen with Metal and turns Mac input into remote input.
final class RemoteView: NSView {
    weak var controller: SessionController?
    let pending = FrameFlag()
    var framebuffer: Framebuffer? { didSet { texture = nil; framebuffer?.markAllDirty(); needsRedraw() } }

    private let device = MTLCreateSystemDefaultDevice()
    private var queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var smooth: MTLSamplerState?, sharp: MTLSamplerState?
    private var texture: MTLTexture?
    private var link: CADisplayLink?
    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    private var remoteCursor: NSCursor?
    private var pan = CGPoint(x: 0.5, y: 0.5)
    private var buttons: PointerButtons = []
    private var pressed: [UInt16: KeyInput] = [:]
    private var modifiers: Set<UInt16> = []
    private var wheel = CGPoint.zero

    static let gpuName = MTLCreateSystemDefaultDevice()?.name ?? "none"

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        setUpMetal()
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Remote screen")
    }
    required init?(coder: NSCoder) { nil }

    // MARK: Drawing

    override func makeBackingLayer() -> CALayer {
        let l = CAMetalLayer()
        l.device = device
        l.pixelFormat = .bgra8Unorm
        l.framebufferOnly = true
        l.isOpaque = true
        l.backgroundColor = .black
        return l
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct V { float4 position [[position]]; float2 uv; };
    vertex V vert(uint i [[vertex_id]], constant float4 *r [[buffer(0)]]) {
        float2 c = float2(i & 1, i >> 1);
        V v;
        v.position = float4(mix(r[0].xy, r[0].zw, c), 0, 1);
        v.uv = mix(r[1].xy, r[1].zw, c);
        return v;
    }
    fragment float4 frag(V v [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {
        return float4(t.sample(s, v.uv).rgb, 1);
    }
    """

    private func setUpMetal() {
        guard let device else { return }
        queue = device.makeCommandQueue()
        guard let library = try? device.makeLibrary(source: Self.shader, options: nil) else { return }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "vert")
        d.fragmentFunction = library.makeFunction(name: "frag")
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try? device.makeRenderPipelineState(descriptor: d)
        let s = MTLSamplerDescriptor()
        sharp = device.makeSamplerState(descriptor: s)
        (s.minFilter, s.magFilter, s.mipFilter) = (.linear, .linear, .linear)
        s.maxAnisotropy = 4
        smooth = device.makeSamplerState(descriptor: s)
    }

    func needsRedraw() { pending.set() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        link?.invalidate()
        link = nil
        if window != nil {
            link = displayLink(target: self, selector: #selector(step))
            link?.add(to: .main, forMode: .common)
            updateLayerSize()
            window?.makeFirstResponder(self)
        }
    }
    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        updateLayerSize()
        controller?.viewResized()
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateLayerSize()
    }
    private func updateLayerSize() {
        let scale = window?.backingScaleFactor ?? 1
        metalLayer?.contentsScale = scale
        metalLayer?.drawableSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        needsRedraw()
    }

    @objc private func step() {
        guard pending.take() else { return }
        if !upload() || !draw() { pending.set() }   // no drawable yet: try again on the next refresh
    }

    private func upload() -> Bool {
        guard let device, let framebuffer else { return true }
        framebuffer.takeDirty { base, stride, width, height, rect in
            var r = rect
            if texture?.width != width || texture?.height != height {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: true)
                d.usage = [.shaderRead]
                #if arch(x86_64)
                d.storageMode = .managed
                #else
                d.storageMode = .shared
                #endif
                texture = device.makeTexture(descriptor: d)
                r = PixelRect(x: 0, y: 0, width: width, height: height)
            }
            texture?.replace(region: MTLRegionMake2D(r.x, r.y, r.width, r.height), mipmapLevel: 0, withBytes: base + r.y * stride + r.x * 4, bytesPerRow: stride)
        }
        return true
    }

    private func draw() -> Bool {
        guard let metalLayer, let queue, let pipeline, bounds.width > 0, let drawable = metalLayer.nextDrawable(), let buffer = queue.makeCommandBuffer() else { return false }
        let target = placement()
        if let texture, target.width < CGFloat(texture.width) * 0.75, let blit = buffer.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)   // keeps small text readable when the picture shrinks
            blit.endEncoding()
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.09, green: 0.09, blue: 0.10, alpha: 1)
        guard let e = buffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        if let texture, let part = controller?.visiblePart, !part.isEmpty, target.width > 0 {
            let w = bounds.width, h = bounds.height
            func x(_ v: CGFloat) -> Float { Float(v / w * 2 - 1) }
            func y(_ v: CGFloat) -> Float { Float(1 - v / h * 2) }
            let tw = CGFloat(texture.width), th = CGFloat(texture.height)
            var r: [SIMD4<Float>] = [
                SIMD4(x(target.minX), y(target.minY), x(target.maxX), y(target.maxY)),
                SIMD4(Float(part.minX / tw), Float(part.minY / th), Float(part.maxX / tw), Float(part.maxY / th)),
            ]
            let exact = abs(target.width * metalLayer.contentsScale - part.width) < 0.5
            e.setRenderPipelineState(pipeline)
            e.setVertexBytes(&r, length: MemoryLayout<SIMD4<Float>>.stride * 2, index: 0)
            e.setFragmentTexture(texture, index: 0)
            e.setFragmentSamplerState(exact ? sharp : smooth, index: 0)
            e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        e.endEncoding()
        buffer.present(drawable)
        buffer.commit()
        return true
    }

    func snapshot(maxWidth: CGFloat) -> NSImage? {
        guard let s = framebuffer?.snapshot(), let provider = CGDataProvider(data: s.data as CFData),
              let image = CGImage(width: s.width, height: s.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: s.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        let scale = min(1, maxWidth / CGFloat(s.width))
        let size = CGSize(width: CGFloat(s.width) * scale, height: CGFloat(s.height) * scale)
        guard let c = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) else { return nil }
        c.interpolationQuality = .high
        c.draw(image, in: CGRect(origin: .zero, size: size))
        return c.makeImage().map { NSImage(cgImage: $0, size: size) }
    }

    // MARK: Geometry (top-left origin, in points)

    override var isFlipped: Bool { true }

    /// Where the visible part of the remote desktop appears in this view.
    func placement() -> CGRect {
        guard let part = controller?.visiblePart, !part.isEmpty, let mode = controller?.scaling else { return .zero }
        let native = controller?.nativeScale ?? 1
        let fit = min(bounds.width / part.width, bounds.height / part.height)
        let scale: CGFloat = switch mode {
        case .fit: fit
        case .fill: max(bounds.width / part.width, bounds.height / part.height)
        case .native: native
        case .zoom(let p): native * CGFloat(p) / 100
        }
        let size = CGSize(width: part.width * scale, height: part.height * scale)
        // A picture larger than the window follows the pointer; a smaller one sits in the middle.
        func origin(_ content: CGFloat, _ room: CGFloat, _ at: CGFloat) -> CGFloat { content <= room ? (room - content) / 2 : (room - content) * at }
        return CGRect(x: origin(size.width, bounds.width, pan.x), y: origin(size.height, bounds.height, pan.y), width: size.width, height: size.height)
    }
    var zoomPercent: Int {
        guard let part = controller?.visiblePart, part.width > 0 else { return 100 }
        return Int((placement().width / part.width / (controller?.nativeScale ?? 1) * 100).rounded())
    }
    private func remotePoint(_ e: NSEvent) -> (Int, Int)? {
        let p = convert(e.locationInWindow, from: nil)
        let t = placement()
        guard let part = controller?.visiblePart, t.width > 0 else { return nil }
        if t.width > bounds.width || t.height > bounds.height {
            // The last 8% of each side already show the edge of the picture.
            func share(_ v: CGFloat, _ size: CGFloat) -> CGFloat { min(max((v / size - 0.08) / 0.84, 0), 1) }
            let new = CGPoint(x: share(p.x, bounds.width), y: share(p.y, bounds.height))
            if new != pan { pan = new; needsRedraw() }
        }
        let now = placement()
        return (Int(part.minX + (p.x - now.minX) / now.width * part.width), Int(part.minY + (p.y - now.minY) / now.height * part.height))
    }
    func remoteSizeChanged() {
        window?.invalidateCursorRects(for: self)
        needsRedraw()
    }

    // MARK: Pointer

    func setCursor(_ c: RemoteCursor?) {
        remoteCursor = c.flatMap(Self.makeCursor)
        window?.invalidateCursorRects(for: self)
    }
    func hideCursor() {
        // Some servers hide the pointer for good, so keep a dot that shows where it is.
        remoteCursor = Self.dot
        window?.invalidateCursorRects(for: self)
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: remoteCursor ?? .arrow) }

    private static let dot: NSCursor = {
        let image = NSImage(size: NSSize(width: 7, height: 7), flipped: false) { r in
            NSColor.white.setFill(); NSBezierPath(ovalIn: r).fill()
            NSColor.black.setFill(); NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 3.5, y: 3.5))
    }()
    private static func makeCursor(_ c: RemoteCursor) -> NSCursor? {
        // A pointer without one visible pixel means "hidden".
        guard stride(from: 3, to: c.pixels.count, by: 4).contains(where: { c.pixels[$0] > 8 }) else { return dot }
        guard let provider = CGDataProvider(data: c.pixels as CFData),
              let image = CGImage(width: c.width, height: c.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: c.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        let size = NSSize(width: c.width, height: c.height)
        return NSCursor(image: NSImage(cgImage: image, size: size), hotSpot: NSPoint(x: min(c.hotX, c.width - 1), y: min(c.hotY, c.height - 1)))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }

    private func pointer(_ e: NSEvent, press: PointerButtons? = nil, release: PointerButtons? = nil) {
        guard let (x, y) = remotePoint(e) else { return }
        if let press { buttons.insert(press) }
        if let release { buttons.remove(release) }
        controller?.session?.pointer(x: x, y: y, buttons: buttons)
    }
    private static func side(_ e: NSEvent) -> PointerButtons { e.buttonNumber == 3 ? .back : e.buttonNumber == 4 ? .forward : .middle }
    override func mouseMoved(with e: NSEvent) { pointer(e) }
    override func mouseDragged(with e: NSEvent) { pointer(e) }
    override func rightMouseDragged(with e: NSEvent) { pointer(e) }
    override func otherMouseDragged(with e: NSEvent) { pointer(e) }
    override func mouseDown(with e: NSEvent) { window?.makeFirstResponder(self); pointer(e, press: .left) }
    override func mouseUp(with e: NSEvent) { pointer(e, release: .left) }
    override func rightMouseDown(with e: NSEvent) { pointer(e, press: .right) }
    override func rightMouseUp(with e: NSEvent) { pointer(e, release: .right) }
    override func otherMouseDown(with e: NSEvent) { pointer(e, press: Self.side(e)) }
    override func otherMouseUp(with e: NSEvent) { pointer(e, release: Self.side(e)) }

    override func scrollWheel(with e: NSEvent) {
        guard let (x, y) = remotePoint(e) else { return }
        let unit: CGFloat = e.hasPreciseScrollingDeltas ? 24 : 1   // a trackpad reports points, a wheel reports lines
        wheel.x += e.scrollingDeltaX / unit
        wheel.y += e.scrollingDeltaY / unit
        let sx = Int(wheel.x), sy = Int(wheel.y)
        wheel.x -= CGFloat(sx)
        wheel.y -= CGFloat(sy)
        if sx != 0 || sy != 0 { controller?.session?.scroll(x: x, y: y, stepsX: sx, stepsY: sy) }
        if e.phase == .ended || e.momentumPhase == .ended { wheel = .zero }
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }

    private func input(_ e: NSEvent) -> KeyInput {
        // Control and Command would turn the letter into something else, so leave them out.
        let flags = e.modifierFlags.intersection([.shift, .option, .capsLock])
        var text = e.characters(byApplyingModifiers: flags) ?? ""
        if text.isEmpty { text = e.characters(byApplyingModifiers: flags.subtracting(.option)) ?? "" }   // dead keys
        return KeyInput(code: e.keyCode, text: text, commandAsControl: commandAsControl)
    }
    private var commandAsControl: Bool { controller?.options.commandKey == .control && controller?.isApple != true }

    private func down(_ e: NSEvent) {
        guard let session = controller?.session else { return }
        let key = input(e)
        // On a Mac, Option types characters such as "@". A VNC server on Linux or Windows would also see Alt held down.
        let plain = e.characters(byApplyingModifiers: e.modifierFlags.intersection([.shift, .capsLock])) ?? ""
        if session is VNCSession, controller?.isApple == false, !e.modifierFlags.isDisjoint(with: .option), !key.text.isEmpty, key.text != plain,
           !e.modifierFlags.contains(.control), !e.modifierFlags.contains(.command) {
            let held = modifiers.filter { $0 == 58 || $0 == 61 }.map { KeyInput(code: $0) }
            held.forEach { session.key($0, down: false) }
            session.key(key, down: true)
            session.key(key, down: false)
            held.forEach { session.key($0, down: true) }
            return
        }
        pressed[e.keyCode] = key
        session.key(key, down: true)
    }

    override func keyDown(with e: NSEvent) { down(e) }
    override func keyUp(with e: NSEvent) {
        guard let key = pressed.removeValue(forKey: e.keyCode) else { return }
        controller?.session?.key(key, down: false)
    }

    /// Command shortcuts arrive here before the menu sees them.
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard let controller, window?.firstResponder === self, e.type == .keyDown, controller.phase == .connected else { return false }
        let flags = e.modifierFlags.intersection([.command, .control, .option, .shift])
        if flags.isSuperset(of: [.command, .control, .option]) { return false }   // Control-Option-Command always belongs to XRD
        guard controller.captureKeys, flags.contains(.command) else { return false }
        down(e)
        // macOS never reports the release of a key while Command is held.
        if let key = pressed.removeValue(forKey: e.keyCode) { controller.session?.key(key, down: false) }
        return true
    }

    override func flagsChanged(with e: NSEvent) {
        let code = e.keyCode
        if code == 57 {
            // VNC sends finished characters, so a second Caps Lock on the server would undo them.
            guard let rdp = controller?.session as? RDPSession else { return }
            rdp.syncLocks(caps: e.modifierFlags.contains(.capsLock))
            return
        }
        // Device-dependent bits tell the left key from the right one.
        let bits: [UInt16: UInt] = [59: 0x1, 56: 0x2, 60: 0x4, 55: 0x8, 54: 0x10, 58: 0x20, 61: 0x40, 62: 0x2000]
        guard let bit = bits[code] else { return }
        let isDown = e.modifierFlags.rawValue & bit != 0
        if (code == 54 || code == 55), controller?.captureKeys == false { return }
        guard isDown != modifiers.contains(code) else { return }
        if isDown { modifiers.insert(code) } else { modifiers.remove(code) }
        controller?.session?.key(KeyInput(code: code, commandAsControl: commandAsControl), down: isDown)
    }

    /// Lifts everything that is held, so that no key sticks on the remote side.
    func releaseAll() {
        let session = controller?.session
        for key in pressed.values { session?.key(key, down: false) }
        for code in modifiers { session?.key(KeyInput(code: code, commandAsControl: commandAsControl), down: false) }
        pressed = [:]
        modifiers = []
        if !buttons.isEmpty, let window {
            buttons = []
            let p = convert(window.mouseLocationOutsideOfEventStream, from: nil), t = placement()
            if let part = controller?.visiblePart, t.width > 0 {
                session?.pointer(x: Int(part.minX + (p.x - t.minX) / t.width * part.width), y: Int(part.minY + (p.y - t.minY) / t.height * part.height), buttons: [])
            }
        }
    }
    override func resignFirstResponder() -> Bool {
        releaseAll()
        return super.resignFirstResponder()
    }
}
