import Foundation

public struct PixelRect: Equatable, Sendable {
    public var x, y, width, height: Int
    public init(x: Int, y: Int, width: Int, height: Int) {
        (self.x, self.y, self.width, self.height) = (x, y, width, height)
    }
    public var isEmpty: Bool { width <= 0 || height <= 0 }
    public func union(_ o: PixelRect) -> PixelRect {
        if isEmpty { return o }
        if o.isEmpty { return self }
        let left = min(x, o.x), top = min(y, o.y)
        return PixelRect(x: left, y: top, width: max(x + width, o.x + o.width) - left, height: max(y + height, o.y + o.height) - top)
    }
}

/// The remote screen as BGRX pixels. The session thread writes it, the view reads it.
public final class Framebuffer: @unchecked Sendable {
    public static let maximumSide = 16384

    private let lock = NSLock()
    private var pixels: UnsafeMutablePointer<UInt8>?
    private var dirty = PixelRect(x: 0, y: 0, width: 0, height: 0)
    private var _width = 0, _height = 0

    public init() {}
    deinit { pixels?.deallocate() }

    public var size: (width: Int, height: Int) { lock.withLock { (_width, _height) } }

    /// Returns false for a size no real screen has, so a hostile server cannot make us allocate gigabytes.
    @discardableResult
    public func resize(width: Int, height: Int) -> Bool {
        guard (1...Self.maximumSide).contains(width), (1...Self.maximumSide).contains(height),
              width * height <= 8192 * 8192 else { return false }
        lock.withLock {
            guard width != _width || height != _height else { return }
            pixels?.deallocate()
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: width * height * 4)
            p.initialize(repeating: 0, count: width * height * 4)
            pixels = p
            (_width, _height) = (width, height)
            dirty = PixelRect(x: 0, y: 0, width: width, height: height)
        }
        return true
    }

    /// Gives the writer the base address and the stride. `rect` must lie inside the buffer.
    func write(_ rect: PixelRect, _ body: (UnsafeMutablePointer<UInt8>, Int) throws -> Void) rethrows {
        try lock.withLock {
            guard let pixels, rect.x >= 0, rect.y >= 0, !rect.isEmpty,
                  rect.x + rect.width <= _width, rect.y + rect.height <= _height else { return }
            try body(pixels, _width * 4)
            dirty = dirty.union(rect)
        }
    }

    /// Calls the reader with the changes since the last call, if there are any.
    public func takeDirty(_ body: (_ base: UnsafePointer<UInt8>, _ stride: Int, _ width: Int, _ height: Int, _ rect: PixelRect) -> Void) {
        lock.withLock {
            guard let pixels, !dirty.isEmpty else { return }
            body(pixels, _width * 4, _width, _height, dirty)
            dirty = PixelRect(x: 0, y: 0, width: 0, height: 0)
        }
    }

    public func markAllDirty() {
        lock.withLock { dirty = PixelRect(x: 0, y: 0, width: _width, height: _height) }
    }

    /// A copy of the whole screen, BGRX.
    public func snapshot() -> (data: Data, width: Int, height: Int)? {
        lock.withLock {
            guard let pixels else { return nil }
            return (Data(bytes: pixels, count: _width * _height * 4), _width, _height)
        }
    }
}
