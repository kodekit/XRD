import CXRD
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct NetworkPeer: Identifiable, Hashable, Sendable {
    public var id: String { host + name }
    public var name: String
    public var host: String        // the name when it resolves, else the address
    public var address: String
    public var system: String
    public var online: Bool?
    public init(name: String, host: String, address: String, system: String = "", online: Bool? = nil) {
        (self.name, self.host, self.address, self.system, self.online) = (name, host, address, system, online)
    }
    /// Windows and Linux desktops usually speak RDP, Macs only VNC.
    public var suggestedProtocol: RemoteProtocol { ["macos", "darwin"].contains(system.lowercased()) ? .vnc : .rdp }
}

public enum Tailscale {
    public static let locations = ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
    public static var executable: String? { locations.first { FileManager.default.isExecutableFile(atPath: $0) } }

    public struct Status: Sendable, Equatable {
        public var state: String       // "Running", "Stopped", "NeedsLogin", ...
        public var peers: [NetworkPeer]
        public var running: Bool { state == "Running" }
    }

    public static func parse(_ json: Data) throws -> Status {
        struct Node: Decodable {
            var HostName: String?
            var DNSName: String?
            var OS: String?
            var TailscaleIPs: [String]?
            var Online: Bool?
            var ShareeNode: Bool?
        }
        struct Tailnet: Decodable { var MagicDNSEnabled: Bool? }
        struct Root: Decodable {
            var BackendState: String?
            var Peer: [String: Node]?
            var CurrentTailnet: Tailnet?
        }
        let root = try JSONDecoder().decode(Root.self, from: json)
        let magic = root.CurrentTailnet?.MagicDNSEnabled ?? false
        let peers = (root.Peer ?? [:]).values.compactMap { n -> NetworkPeer? in
            guard n.ShareeNode != true, let ip = n.TailscaleIPs?.first(where: { !$0.contains(":") }) ?? n.TailscaleIPs?.first else { return nil }
            var dns = n.DNSName ?? ""
            if dns.hasSuffix(".") { dns.removeLast() }
            let short = dns.split(separator: ".").first.map(String.init) ?? n.HostName ?? ip
            let host = magic && HostParser.isValidHost(dns) ? dns : ip
            return NetworkPeer(name: short, host: host, address: ip, system: n.OS ?? "", online: n.Online)
        }
        return Status(state: root.BackendState ?? "Unknown", peers: peers.sorted { ($0.online == true ? 0 : 1, $0.name) < ($1.online == true ? 0 : 1, $1.name) })
    }

    public static func status(executable path: String, arguments: [String] = []) throws -> Status {
        // Without TAILSCALE_BE_CLI the Mac app would open a window instead of answering.
        let r = try Tool.run(path, arguments + ["status", "--json"], environment: ["TAILSCALE_BE_CLI": "1"], timeout: 10)
        if let s = try? parse(r.output) { return s }
        throw ToolError(message: r.errorText.isEmpty ? "Tailscale did not answer. Is the app running?" : r.errorText)
    }
}

/// NordVPN has a command line only on Linux, so XRD cannot list peers on a Mac. It recognises Meshnet
/// addresses, uses the system's routes and names, and imports the list that the Linux tool prints.
public enum Meshnet {
    public static func isMeshnetHost(_ host: String) -> Bool { host.lowercased().hasSuffix(".nord") }

    /// Tailscale and Meshnet both hand out addresses from 100.64.0.0/10.
    public static func isSharedAddress(_ host: String) -> Bool {
        guard let v = Subnet.parseAddress(host) else { return false }
        return v >> 22 == 0x6440_0000 >> 22
    }

    /// Reads `nordvpn meshnet peer list`, or one "name" or "name address" per line.
    public static func parsePeers(_ text: String) -> [NetworkPeer] {
        var peers: [NetworkPeer] = []
        var current: NetworkPeer?
        func finish() {
            if let c = current, HostParser.isValidHost(c.host) { peers.append(c) }
            current = nil
        }
        let ownSection = text.range(of: "This device:")
        let peerSection = text.range(of: "Local Peers:") ?? text.range(of: "External Peers:")
        let body = ownSection != nil && peerSection != nil ? String(text[peerSection!.lowerBound...]) : text
        for raw in body.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].lowercased(), value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                switch key {
                case "hostname":
                    finish()
                    if !value.isEmpty { current = NetworkPeer(name: value.replacingOccurrences(of: ".nord", with: ""), host: value, address: "") }
                case "nickname": if !value.isEmpty, value != "-" { current?.name = value }
                case "ip": current?.address = value
                case "os": current?.system = value
                case "status": current?.online = value.lowercased() == "connected"
                default: break
                }
            } else {
                let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "," }).map(String.init)
                guard let first = words.first, isMeshnetHost(first) || isSharedAddress(first) else { continue }
                finish()
                peers.append(NetworkPeer(name: first.replacingOccurrences(of: ".nord", with: ""), host: first, address: words.dropFirst().first ?? (isSharedAddress(first) ? first : "")))
            }
        }
        finish()
        var seen = Set<String>()
        return peers.filter { seen.insert($0.host).inserted }
    }
}

public struct ToolError: LocalizedError { public var message: String; public var errorDescription: String? { message } }

public enum Tool {
    public struct Result: Sendable {
        public var status: Int32
        public var output: Data
        public var errorText: String
    }
    /// Runs a program without a shell, so no argument can turn into a command.
    public static func run(_ path: String, _ arguments: [String], environment: [String: String] = [:], timeout: TimeInterval) throws -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = arguments
        p.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        let out = Pipe(), err = Pipe()
        (p.standardOutput, p.standardError, p.standardInput) = (out, err, FileHandle.nullDevice)
        try p.run()
        // Both pipes drain at once, or a chatty tool would block on the one nobody reads.
        let group = DispatchGroup()
        final class Box: @unchecked Sendable { var out = Data(), err = Data() }
        let box = Box()
        DispatchQueue.global().async(group: group) { box.out = out.fileHandleForReading.readDataToEndOfFile() }
        DispatchQueue.global().async(group: group) { box.err = err.fileHandleForReading.readDataToEndOfFile() }
        if group.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            if group.wait(timeout: .now() + 2) == .timedOut { kill(p.processIdentifier, SIGKILL) }
            throw ToolError(message: "\(URL(fileURLWithPath: path).lastPathComponent) did not finish in \(Int(timeout)) seconds.")
        }
        p.waitUntilExit()
        return Result(status: p.terminationStatus, output: box.out, errorText: String(decoding: box.err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

public struct Subnet: Equatable, Sendable {
    public var first: UInt32, last: UInt32
    public static let limit = 4096

    public static func parseAddress(_ s: String) -> UInt32? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var v: UInt32 = 0
        for p in parts {
            guard let b = UInt8(p) else { return nil }
            v = v << 8 | UInt32(b)
        }
        return v
    }
    public static func text(_ v: UInt32) -> String { "\(v >> 24).\((v >> 16) & 255).\((v >> 8) & 255).\(v & 255)" }

    /// "192.168.1.0/24", "192.168.1.10-50", "192.168.1.10-192.168.2.5" or one address.
    public init?(_ text: String) {
        let s = text.replacingOccurrences(of: " ", with: "")
        if let slash = s.firstIndex(of: "/") {
            guard let a = Self.parseAddress(String(s[..<slash])), let bits = Int(s[s.index(after: slash)...]), (0...32).contains(bits) else { return nil }
            let mask: UInt32 = bits == 0 ? 0 : ~0 << UInt32(32 - bits)
            (first, last) = (a & mask, a | ~mask)
            if bits < 31 { (first, last) = (first + 1, last - 1) }   // no network and broadcast address
        } else if let dash = s.firstIndex(of: "-") {
            guard let a = Self.parseAddress(String(s[..<dash])) else { return nil }
            let end = String(s[s.index(after: dash)...])
            guard let b = Self.parseAddress(end) ?? UInt8(end).map({ a & 0xFFFF_FF00 | UInt32($0) }), b >= a else { return nil }
            (first, last) = (a, b)
        } else {
            guard let a = Self.parseAddress(s) else { return nil }
            (first, last) = (a, a)
        }
        guard last - first < UInt32(Self.limit) else { return nil }
    }
    public var count: Int { Int(last - first) + 1 }
    public var addresses: [String] { (first...last).map(Self.text) }

    /// The networks this computer is on, without VPNs and loopback.
    public static func local() -> [(name: String, range: String)] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var result: [(String, String)] = []
        var next = list
        while let i = next?.pointee {
            next = i.ifa_next
            guard let a = i.ifa_addr, let m = i.ifa_netmask, a.pointee.sa_family == sa_family_t(AF_INET),
                  i.ifa_flags & UInt32(IFF_UP) != 0, i.ifa_flags & UInt32(IFF_LOOPBACK) == 0, i.ifa_flags & UInt32(IFF_POINTOPOINT) == 0 else { continue }
            func read(_ p: UnsafeMutablePointer<sockaddr>) -> UInt32 {
                p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            }
            let address = read(a), bits = max(read(m).nonzeroBitCount, 24)   // at most 256 addresses unless the user asks for more
            let mask: UInt32 = ~0 << UInt32(32 - bits)
            result.append((String(cString: i.ifa_name), "\(text(address & mask))/\(bits)"))
        }
        return result
    }
}

public enum PortCheck {
    /// Opens and closes one TCP connection.
    public static func isOpen(host: String, port: Int, timeout: Int) -> Bool {
        guard let p = UInt16(exactly: port), let s = xrd_stream_new() else { return false }
        defer { xrd_stream_free(s) }
        var err = [CChar](repeating: 0, count: 200)
        return xrd_stream_connect(s, host, p, Int32(timeout), &err, err.count) == 0
    }

    /// One ICMP echo. nil when the host cannot be reached this way, which does not prove that it is off.
    public static func ping(host: String, timeout: Double) -> Bool? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let info = list else { return nil }
        defer { freeaddrinfo(list) }
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        #else
        let fd = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_ICMP))
        #endif
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var packet = [UInt8](repeating: 0, count: 16)
        packet[0] = 8
        packet[7] = 1
        packet[8] = UInt8.random(in: 0...255)
        var sum = 0
        for i in stride(from: 0, to: packet.count, by: 2) { sum += Int(packet[i]) << 8 | Int(packet[i + 1]) }
        sum = (sum >> 16) + (sum & 0xFFFF)
        sum = ~(sum + (sum >> 16)) & 0xFFFF
        (packet[2], packet[3]) = (UInt8(sum >> 8), UInt8(sum & 255))
        guard sendto(fd, packet, packet.count, 0, info.pointee.ai_addr, info.pointee.ai_addrlen) == packet.count else { return nil }
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&p, 1, Int32(timeout * 1000)) > 0 ? true : nil
    }

    public enum Reachability: Sendable { case online, offline, unknown }
    /// VNC servers such as TigerVNC count every connection without a sign-in as an attack and lock the
    /// address out after five. So a VNC port is never probed in the background, only pinged.
    public static func check(_ d: Device) -> Reachability {
        if !d.sshTunnel.isEmpty { return .unknown }
        if d.proto == .vnc { return ping(host: d.host, timeout: 1.5) == true ? .online : .unknown }
        return isOpen(host: d.host, port: d.port, timeout: 2500) ? .online : .offline
    }
}

public struct ScanHit: Hashable, Identifiable, Sendable {
    public var id: String { "\(host):\(port)" }
    public var host: String
    public var proto: RemoteProtocol
    public var port: Int
    public init(host: String, proto: RemoteProtocol, port: Int) { (self.host, self.proto, self.port) = (host, proto, port) }
}

public enum NetworkScanner {
    /// Runs only when the user starts it. Opens each port once and never signs in.
    public static func scan(_ subnet: Subnet, timeoutMS: Int, onHit: @escaping @Sendable (ScanHit) -> Void, progress: @escaping @Sendable (Int) -> Void) async {
        let jobs = subnet.addresses
        let queue = DispatchQueue(label: "xrd.scan", attributes: .concurrent)
        await withTaskGroup(of: Void.self) { group in
            var next = 0, done = 0
            func add() {
                guard next < jobs.count, !Task.isCancelled else { return }
                let host = jobs[next]
                next += 1
                group.addTask {
                    await withCheckedContinuation { c in
                        queue.async {
                            for proto in RemoteProtocol.allCases where PortCheck.isOpen(host: host, port: proto.defaultPort, timeout: timeoutMS) {
                                onHit(ScanHit(host: host, proto: proto, port: proto.defaultPort))
                            }
                            c.resume()
                        }
                    }
                }
            }
            for _ in 0..<48 { add() }
            for await _ in group {
                done += 1
                progress(done)
                add()
            }
        }
    }
}

public enum WakeOnLAN {
    public static func packet(_ mac: String) -> [UInt8]? {
        let hex = mac.filter { $0.isHexDigit }
        guard hex.count == 12, mac.allSatisfy({ $0.isHexDigit || ":-. ".contains($0) }) else { return nil }
        var bytes: [UInt8] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            bytes.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        return [UInt8](repeating: 0xFF, count: 6) + (0..<16).flatMap { _ in bytes }
    }
    public static func send(mac: String, broadcast: String = "255.255.255.255") throws {
        guard let packet = packet(mac) else { throw ToolError(message: "Enter the MAC address as six pairs, for example 3C:22:FB:01:02:03.") }
        guard let target = Subnet.parseAddress(broadcast) else { throw ToolError(message: "The broadcast address is not valid.") }
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
        #endif
        guard fd >= 0 else { throw ToolError(message: "The network is not available.") }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = UInt16(9).bigEndian
        a.sin_addr.s_addr = target.bigEndian
        let n = withUnsafePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, packet, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard n == packet.count else { throw ToolError(message: "The packet could not be sent: \(String(cString: strerror(errno)))") }
    }
}

/// An SSH port forward through the system's ssh, with the user's own keys and known hosts.
public final class SSHTunnel: @unchecked Sendable {
    public private(set) var port = 0
    private let process = Process()
    private let errors = Pipe(), life = Pipe()
    /// Ends ssh when the pipe to XRD closes, so that no tunnel stays open after a crash or a forced quit.
    private static let guardian = #"exec 3<&0; "$@" 3<&- </dev/null & p=$!; (cat <&3; kill $p) >/dev/null 2>&1 & w=$!; exec 3<&-; wait $p; r=$?; kill $w; exit $r"#

    public static func isValidDestination(_ s: String) -> Bool {
        let parts = s.split(separator: "@", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), HostParser.isValidHost(String(parts.last!)) else { return false }
        return parts.count == 1 || (!parts[0].isEmpty && !parts[0].hasPrefix("-") && parts[0].allSatisfy { $0.isLetter || $0.isNumber || "._-".contains($0) })
    }
    /// BatchMode: ssh must never wait for an answer that nobody can give.
    public static let options = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=15"]

    public init() {}
    deinit { close() }

    public func open(destination: String, host: String, port remote: Int, extra: [String] = []) throws {
        guard Self.isValidDestination(destination) else { throw SessionError.network("The SSH address must look like user@host.") }
        port = try Self.freePort()
        let target = host.contains(":") ? "[\(host)]" : host
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", Self.guardian, "sh", "/usr/bin/ssh", "-N", "-o", "ExitOnForwardFailure=yes"] + Self.options + extra + ["-L", "127.0.0.1:\(port):\(target):\(remote)", "--", destination]
        (process.standardError, process.standardOutput, process.standardInput) = (errors, FileHandle.nullDevice, life)
        do { try process.run() } catch { throw SessionError.network("ssh could not start") }
        let end = Date().addingTimeInterval(15)
        while Date() < end {
            if !process.isRunning {
                let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw SessionError.network("The SSH tunnel failed. \(text.suffix(300))")
            }
            if Self.isListening(port) { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        close()
        throw SessionError.network("The SSH tunnel did not open in time.")
    }
    public func close() { try? life.fileHandleForWriting.close() }

    // Connecting to test the port would reach the server behind the tunnel, so try to bind it instead.
    private static func isListening(_ port: Int) -> Bool { bindLocal(port) == nil }
    private static func freePort() throws -> Int {
        guard let p = bindLocal(0) else { throw SessionError.network("No free local port") }
        return p
    }
    private static func bindLocal(_ port: Int) -> Int? {
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { return nil }
        defer { _ = Self.closeSocket(fd) }
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = UInt16(port).bigEndian
        a.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0 }
        }
        return ok ? Int(UInt16(bigEndian: a.sin_port)) : nil
    }
    private static func closeSocket(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.close(fd)
        #else
        Glibc.close(fd)
        #endif
    }
}
