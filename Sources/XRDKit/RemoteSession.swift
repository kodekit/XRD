import Foundation

public enum SessionError: Error, Equatable, Sendable {
    case network(String)
    case authentication(String)
    case account(String)
    case untrustedServer
    case unsupported(String)
    case protocolError(String)
    case ended(String)
    case cancelled

    public var message: String {
        switch self {
        case .network(let m), .authentication(let m), .account(let m), .unsupported(let m), .protocolError(let m), .ended(let m): m
        case .untrustedServer: "You did not trust the identity of this computer."
        case .cancelled: "Cancelled"
        }
    }
    /// Trying again without a change by the user can help.
    public var isTransient: Bool { if case .network = self { true } else { false } }
}

/// Blocks the session thread until the user decides about a certificate.
public final class TrustRequest: @unchecked Sendable {
    public let fingerprint: String
    public let subject: String
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var answer: Bool?

    init(fingerprint: String, subject: String) {
        self.fingerprint = fingerprint
        self.subject = subject
    }
    public func reply(_ trusted: Bool) {
        lock.lock()
        let first = answer == nil
        if first { answer = trusted }
        lock.unlock()
        if first { semaphore.signal() }
    }
    func wait() -> Bool {
        semaphore.wait()
        return lock.withLock { answer ?? false }
    }
}

public struct RemoteCursor: Sendable {
    public var width, height, hotX, hotY: Int
    public var pixels: Data  // premultiplied BGRA
}

public struct RemoteScreen: Equatable, Sendable, Identifiable {
    public var id: UInt32
    public var rect: PixelRect
    public var flags: UInt32 = 0
}

public enum ResizeSupport: Equatable, Sendable { case unknown, available, unavailable(String) }

public struct SessionStats: Equatable, Sendable {
    public var bytesIn: UInt64 = 0
    public var latency: Double?       // milliseconds
    public var frames: UInt64 = 0
    public var codec = ""
    public var security = ""
    public var encrypted = false
    public var server = ""
    public init() {}
}

public enum SessionEvent: Sendable {
    case connected
    case ended(SessionError)
    case trust(TrustRequest)
    case resized(width: Int, height: Int)
    case frame
    case cursor(RemoteCursor?)   // nil = the normal arrow
    case cursorHidden
    case clipboardAvailable
    case clipboardText(String)
    case clipboardNotice(String)
    case resizeSupport(ResizeSupport)
    case screens([RemoteScreen])
    case bell
}

public struct PointerButtons: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let left = PointerButtons(rawValue: 1), middle = PointerButtons(rawValue: 2), right = PointerButtons(rawValue: 4)
    public static let back = PointerButtons(rawValue: 8), forward = PointerButtons(rawValue: 16)
}

/// One connection. Events arrive on a background thread. All methods are safe from any thread.
public protocol RemoteSession: AnyObject, Sendable {
    var framebuffer: Framebuffer { get }
    var stats: SessionStats { get }
    func start(_ handler: @escaping @Sendable (SessionEvent) -> Void)
    /// Ends the session and waits until its thread is gone. No event arrives after it returns.
    func stop()
    func pointer(x: Int, y: Int, buttons: PointerButtons)
    /// Whole wheel steps; positive y scrolls up, positive x scrolls left.
    func scroll(x: Int, y: Int, stepsX: Int, stepsY: Int)
    func key(_ key: KeyInput, down: Bool)
    func setClipboard(_ text: String)
    func requestSize(width: Int, height: Int, scalePercent: Int)
    func setQuality(_ quality: Quality)
    func setVisible(_ visible: Bool)
}

public struct ConnectionTarget: Sendable {
    public var host: String
    public var port: Int
    public var username: String
    public var password: String
    public var domain: String
    public init(host: String, port: Int, username: String = "", password: String = "", domain: String = "") {
        (self.host, self.port, self.username, self.password, self.domain) = (host, port, username, password, domain)
    }
}

public enum ClipboardLimit {
    public static let bytes = 8 * 1024 * 1024
}
