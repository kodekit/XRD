import Foundation

/// The saved library. Passwords never enter this file; they live in the Keychain.
public struct Library: Codable, Equatable, Sendable {
    public var version = 1
    public var devices: [Device] = []
    public var groups: [String] = ["Office", "Home", "Servers"]
    public var profiles: [Profile] = []   // the user's own; the built-in ones come from the code
    public var recents: [RecentConnection] = []
    public var trusted: [String: TrustedServer] = [:]
    public var settings = AppSettings()
    public init() {}

    public var allProfiles: [Profile] { Profile.builtIns + profiles }
    public func profile(_ id: UUID) -> Profile { allProfiles.first { $0.id == id } ?? .balanced }
    public func options(for device: Device) -> SessionOptions { device.overrides ?? profile(device.profileID).options }

    public static let recentLimit = 50
    public mutating func add(recent: RecentConnection) {
        recents.insert(recent, at: 0)
        if recents.count > Self.recentLimit { recents.removeLast(recents.count - Self.recentLimit) }
    }
    public mutating func removeProfile(_ id: UUID) {
        profiles.removeAll { $0.id == id }
        for i in devices.indices where devices[i].profileID == id { devices[i].profileID = Profile.balanced.id }
        if settings.defaultProfileID == id { settings.defaultProfileID = Profile.balanced.id }
    }
    public mutating func renameGroup(_ old: String, to new: String) {
        let new = new.trimmingCharacters(in: .whitespaces)
        guard !new.isEmpty, !groups.contains(new), let i = groups.firstIndex(of: old) else { return }
        groups[i] = new
        for d in devices.indices { devices[d].groups = devices[d].groups.map { $0 == old ? new : $0 } }
    }
    public mutating func removeGroup(_ name: String) {
        groups.removeAll { $0 == name }
        for d in devices.indices { devices[d].groups.removeAll { $0 == name } }
    }
}

public struct TrustedServer: Codable, Equatable, Sendable {
    public var fingerprint: String
    public var added: Date
    public init(fingerprint: String, added: Date) { (self.fingerprint, self.added) = (fingerprint, added) }
    public static func key(host: String, port: Int) -> String { "\(host.lowercased()):\(port)" }
}

public final class LibraryStore: Sendable {
    public let url: URL
    public init(url: URL) { self.url = url }

    /// A file that cannot be read is moved aside, never overwritten. `problem` tells the user where it went.
    public func load() -> (library: Library, problem: String?) {
        guard FileManager.default.fileExists(atPath: url.path) else { return (Library(), nil) }
        do {
            return (try Self.decoder.decode(Library.self, from: Data(contentsOf: url)), nil)
        } catch {
            let name = "library-damaged-\(Int(Date().timeIntervalSince1970)).json"
            let aside = url.deletingLastPathComponent().appendingPathComponent(name)
            do { try FileManager.default.moveItem(at: url, to: aside) } catch { return (Library(), "The library could not be read: \(error.localizedDescription)") }
            return (Library(), "The library could not be read. It was kept as \(name) and XRD started with an empty one.")
        }
    }
    public func save(_ library: Library) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Self.encoder.encode(library).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

/// What Export writes: no passwords, no history, no trust decisions.
public struct LibraryExport: Codable, Sendable {
    public var format = "xrd-library"
    public var version = 1
    public var devices: [Device]
    public var groups: [String]
    public var profiles: [Profile]

    public init(_ l: Library) { (devices, groups, profiles) = (l.devices, l.groups, l.profiles) }
    public func data() throws -> Data { try LibraryStore.encoder.encode(self) }

    public enum ImportError: LocalizedError {
        case notXRD
        public var errorDescription: String? { "This is not an XRD library file." }
    }
    /// Reads and cleans a file from somebody else. Nothing connects by itself, and imported devices
    /// cannot bring along an SSH tunnel or a shared folder.
    public static func read(_ data: Data) throws -> LibraryExport {
        guard data.count <= 8 << 20, var file = try? LibraryStore.decoder.decode(LibraryExport.self, from: data), file.format == "xrd-library" else { throw ImportError.notXRD }
        file.devices = file.devices.filter { HostParser.isValidHost($0.host) && (1...65535).contains($0.port) }.map {
            var d = $0
            d.id = UUID()
            d.name = clean(d.name)
            d.username = clean(d.username)
            d.domain = clean(d.domain)
            d.groups = d.groups.map(clean)
            d.tags = d.tags.map(clean)
            d.sshTunnel = ""
            d.sharedFolder = ""
            d.lastConnected = nil
            return d
        }
        file.groups = file.groups.map(clean).filter { !$0.isEmpty }
        file.profiles = file.profiles.map { var p = $0; p.name = clean(p.name); p.builtIn = false; return p }
        return file
    }
    private static func clean(_ s: String) -> String {
        String(String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }).prefix(200))
    }

    public func merge(into library: inout Library) -> Int {
        var ids: [UUID: UUID] = [:]
        for p in profiles where !Profile.builtIns.contains(where: { $0.id == p.id }) {
            var copy = p
            if library.profiles.contains(where: { $0.id == p.id }) { copy.id = UUID() }
            ids[p.id] = copy.id
            library.profiles.append(copy)
        }
        for g in groups where !library.groups.contains(g) { library.groups.append(g) }
        var added = 0
        for var d in devices where !library.devices.contains(where: { $0.host == d.host && $0.port == d.port && $0.proto == d.proto && $0.username == d.username }) {
            if let id = ids[d.profileID] { d.profileID = id }
            for g in d.groups where !library.groups.contains(g) { library.groups.append(g) }
            library.devices.append(d)
            added += 1
        }
        return added
    }
}
