import Foundation

public enum RemoteProtocol: String, Codable, CaseIterable, Sendable, Identifiable {
    case rdp, vnc
    public var id: String { rawValue }
    public var title: String { rawValue.uppercased() }
    public var defaultPort: Int { self == .rdp ? 3389 : 5900 }
}

public enum Quality: Int, Codable, CaseIterable, Sendable, Identifiable, Comparable {
    case low, balanced, high, best
    public var id: Int { rawValue }
    public var title: String { ["Low", "Balanced", "High", "Best"][rawValue] }
    public static func < (a: Quality, b: Quality) -> Bool { a.rawValue < b.rawValue }
}

public enum ScalingMode: Codable, Hashable, Sendable {
    case fit, fill, native, zoom(Int)
    public var title: String {
        switch self {
        case .fit: "Fit to Window"
        case .fill: "Fill Window (crops)"
        case .native: "Native (100%)"
        case .zoom(let p): "\(p)%"
        }
    }
    public static let choices: [ScalingMode] = [.fit, .fill, .native, .zoom(50), .zoom(75), .zoom(125), .zoom(150), .zoom(200)]
}

public enum ResolutionMode: Codable, Hashable, Sendable {
    case matchWindow
    case fixed(Int, Int)
    /// Keep what the server shows. Only VNC has a desktop before we connect.
    case server
    public var title: String {
        switch self {
        case .matchWindow: "Match Window"
        case .fixed(let w, let h): "\(w) × \(h)"
        case .server: "Server Default"
        }
    }
    public static let presets: [ResolutionMode] = [.fixed(1280, 720), .fixed(1600, 900), .fixed(1920, 1080), .fixed(2560, 1440), .fixed(3840, 2160)]
}

public enum ClipboardMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case both, toRemote, fromRemote, off
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .both: "Both Directions"
        case .toRemote: "Mac → Remote"
        case .fromRemote: "Remote → Mac"
        case .off: "Off"
        }
    }
    public var sends: Bool { self == .both || self == .toRemote }
    public var receives: Bool { self == .both || self == .fromRemote }
}

public enum CommandKeyMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case control, meta
    public var id: String { rawValue }
    public var title: String { self == .control ? "Control (⌘C copies)" : "Windows / Super key" }
}

public enum VNCEncoding: String, Codable, CaseIterable, Sendable, Identifiable {
    case auto, tight, zrle, hextile, raw
    public var id: String { rawValue }
    public var title: String { self == .auto ? "Automatic" : self == .zrle ? "ZRLE" : rawValue.capitalized }
}

/// Everything a profile controls. RDP-only and VNC-only values live in their own structs.
public struct SessionOptions: Codable, Hashable, Sendable {
    public struct RDP: Codable, Hashable, Sendable {
        public var hardwareVideo = true          // H.264 through VideoToolbox
        public var audio = false
        public var unicodeKeyboard = false
        public var resolution = ResolutionMode.matchWindow
        public init() {}
    }
    public struct VNC: Codable, Hashable, Sendable {
        public var encoding = VNCEncoding.auto
        /// The server's desktop also belongs to the person in front of it, so it only changes on request.
        public var resolution = ResolutionMode.server
        public init() {}
    }
    public var quality = Quality.balanced
    public var adaptive = true
    public var colorDepth = 32                   // 16 or 32
    public var scaling = ScalingMode.fit
    public var retina = false                    // ask for physical pixels
    public var clipboard = ClipboardMode.both
    public var commandKey = CommandKeyMode.control
    public var rdp = RDP()
    public var vnc = VNC()
    public init() {}

    public subscript(resolution proto: RemoteProtocol) -> ResolutionMode {
        get { proto == .rdp ? rdp.resolution : vnc.resolution }
        set { if proto == .rdp { rdp.resolution = newValue } else { vnc.resolution = newValue } }
    }
}

public struct Profile: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var options: SessionOptions
    public var builtIn: Bool
    public init(id: UUID = UUID(), name: String, options: SessionOptions, builtIn: Bool = false) {
        (self.id, self.name, self.options, self.builtIn) = (id, name, options, builtIn)
    }

    public static let highQuality = Profile(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, name: "High Quality", options: {
        var o = SessionOptions(); o.quality = .best; o.adaptive = false; o.retina = true; return o
    }(), builtIn: true)
    public static let balanced = Profile(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, name: "Balanced", options: SessionOptions(), builtIn: true)
    public static let lowBandwidth = Profile(id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!, name: "Low Bandwidth", options: {
        var o = SessionOptions(); o.quality = .low; o.colorDepth = 16; return o
    }(), builtIn: true)
    public static let builtIns = [highQuality, balanced, lowBandwidth]
}

public struct Device: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID()
    public var name: String
    public var proto: RemoteProtocol
    public var host: String
    public var port: Int
    public var username = ""
    public var domain = ""
    public var groups: [String] = []
    public var tags: [String] = []
    public var favorite = false
    public var profileID = Profile.balanced.id
    /// Set when this device differs from its profile. The profile itself never changes from here.
    public var overrides: SessionOptions?
    public var savePassword = true
    public var macAddress = ""
    /// user@host for an SSH tunnel; empty = connect directly.
    public var sshTunnel = ""
    public var sharedFolder = ""
    public var lastConnected: Date?

    public init(name: String, proto: RemoteProtocol, host: String, port: Int? = nil, username: String = "") {
        self.name = name
        self.proto = proto
        self.host = host
        self.port = port ?? proto.defaultPort
        self.username = username
    }
    public var displayName: String { name.isEmpty ? host : name }

    public func matches(_ query: String) -> Bool {
        let words = query.lowercased().split(separator: " ")
        let text = ([name, host, proto.title, username] + tags + groups).joined(separator: " ").lowercased()
        return words.allSatisfy { text.contains($0) }
    }
}

public struct RecentConnection: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID()
    public var deviceID: UUID?
    public var name: String
    public var proto: RemoteProtocol
    public var host: String
    public var port: Int
    public var started: Date
    public var duration: TimeInterval = 0
    public init(deviceID: UUID?, name: String, proto: RemoteProtocol, host: String, port: Int, started: Date) {
        (self.deviceID, self.name, self.proto, self.host, self.port, self.started) = (deviceID, name, proto, host, port, started)
    }
}

public struct AppSettings: Codable, Hashable, Sendable {
    public var defaultProtocol = RemoteProtocol.rdp
    public var defaultProfileID = Profile.balanced.id
    public var confirmClipboard = false
    public var connectTimeout = 15
    public var reconnectAttempts = 3
    public var requireAuthentication = false
    public var checkStatus = true
    public init() {}
}

public enum HostParser {
    /// Splits "host", "host:port", "[v6]:port", "rdp://host" and "vnc://user@host:port".
    public static func parse(_ text: String) -> (proto: RemoteProtocol?, username: String?, host: String, port: Int?)? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var proto: RemoteProtocol?
        if let r = s.range(of: "://") {
            guard let p = RemoteProtocol(rawValue: s[..<r.lowerBound].lowercased()) else { return nil }
            proto = p
            s = String(s[r.upperBound...])
            if let slash = s.firstIndex(of: "/") { s = String(s[..<slash]) }
        }
        var user: String?
        if let at = s.lastIndex(of: "@") {
            user = String(s[..<at])
            s = String(s[s.index(after: at)...])
        }
        var port: Int?
        if s.hasPrefix("["), let end = s.firstIndex(of: "]") {
            let rest = s[s.index(after: end)...]
            if rest.hasPrefix(":") { guard let p = Int(rest.dropFirst()) else { return nil }; port = p }
            s = String(s[s.index(after: s.startIndex)..<end])
        } else if s.filter({ $0 == ":" }).count == 1, let colon = s.firstIndex(of: ":") {
            guard let p = Int(s[s.index(after: colon)...]) else { return nil }
            port = p
            s = String(s[..<colon])
        }
        if let port, !(1...65535).contains(port) { return nil }
        // A leading "-" would turn into an option when the host reaches ssh.
        guard isValidHost(s) else { return nil }
        return (proto, user, s, port)
    }

    public static func isValidHost(_ host: String) -> Bool {
        !host.isEmpty && host.count <= 253 && !host.hasPrefix("-")
            && host.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || ".-_:%".unicodeScalars.contains($0) }
    }
}
