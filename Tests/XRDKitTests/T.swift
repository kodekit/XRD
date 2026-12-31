import Foundation
import Testing
@testable import XRDKit
import CXRD

@Suite struct ModelTests {
    @Test func hosts() {
        let a = HostParser.parse("vnc://anna@10.0.0.5:5901")!
        #expect(a.proto == .vnc && a.username == "anna" && a.host == "10.0.0.5" && a.port == 5901)
        #expect(HostParser.parse("[fe80::1%en0]:3389")?.host == "fe80::1%en0")
        #expect(HostParser.parse("fe80::1")?.port == nil)
        #expect(HostParser.parse(" mac.local ")?.host == "mac.local")
        for bad in ["", "-oProxyCommand=x", "http://x", "a b", "host:0", "host:70000", "host:x", "x;rm"] { #expect(HostParser.parse(bad) == nil, "\(bad)") }
    }
    @Test func searchMatchesAllWords() {
        var d = Device(name: "Mac Studio", proto: .rdp, host: "192.168.1.10")
        d.tags = ["render"]
        #expect(d.matches("studio rdp") && d.matches("1.10") && d.matches("render") && !d.matches("studio vnc"))
    }
    @Test func overridesLeaveTheProfileAlone() {
        var l = Library()
        var d = Device(name: "a", proto: .vnc, host: "h")
        #expect(l.options(for: d) == Profile.balanced.options)
        var o = l.options(for: d)
        o.quality = .low
        d.overrides = o
        #expect(l.options(for: d).quality == .low && l.profile(d.profileID).options.quality == .balanced)
        let p = Profile(name: "Mine", options: o)
        l.profiles = [p]
        d.profileID = p.id
        l.devices = [d]
        l.removeProfile(p.id)
        #expect(l.devices[0].profileID == Profile.balanced.id)
    }
    @Test func groupsRenameAndDelete() {
        var l = Library()
        var d = Device(name: "a", proto: .vnc, host: "h")
        d.groups = ["Home", "Office"]
        l.devices = [d]
        l.renameGroup("Home", to: "House")
        #expect(l.devices[0].groups == ["House", "Office"])
        l.renameGroup("House", to: "Office")   // taken
        #expect(l.groups.contains("House"))
        l.removeGroup("Office")
        #expect(l.devices[0].groups == ["House"])
    }
}

@Suite struct StoreTests {
    func folder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

    @Test func roundTripAndPermissions() throws {
        let store = LibraryStore(url: folder().appendingPathComponent("library.json"))
        var l = Library()
        l.devices = [Device(name: "a", proto: .vnc, host: "h")]
        l.trusted["h:1"] = TrustedServer(fingerprint: "aa", added: Date(timeIntervalSince1970: 1000))
        try store.save(l)
        #expect(store.load().library == l)
        let mode = try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }
    @Test func damagedFileIsKept() throws {
        let store = LibraryStore(url: folder().appendingPathComponent("library.json"))
        try store.save(Library())
        try Data("{broken".utf8).write(to: store.url)
        let r = store.load()
        #expect(r.library == Library() && r.problem != nil)
        let names = try FileManager.default.contentsOfDirectory(atPath: store.url.deletingLastPathComponent().path)
        #expect(names.contains { $0.hasPrefix("library-damaged-") })
    }
    @Test func importCleansForeignFiles() throws {
        var l = Library()
        var d = Device(name: "evil\u{1b}[31m", proto: .vnc, host: "10.0.0.1")
        d.sshTunnel = "x@y"
        d.sharedFolder = "/"
        l.devices = [d, Device(name: "bad", proto: .rdp, host: "-oProxyCommand=id")]
        let file = try LibraryExport.read(LibraryExport(l).data())
        #expect(file.devices.count == 1 && file.devices[0].name == "evil[31m" && file.devices[0].sshTunnel.isEmpty && file.devices[0].sharedFolder.isEmpty)
        var target = Library()
        #expect(file.merge(into: &target) == 1 && file.merge(into: &target) == 0)
        #expect(throws: (any Error).self) { try LibraryExport.read(Data("{}".utf8)) }
    }
}

@Suite struct NetworkTests {
    @Test func subnets() {
        #expect(Subnet("192.168.1.0/24")?.count == 254)
        #expect(Subnet("10.0.0.5-9")?.addresses == ["10.0.0.5", "10.0.0.6", "10.0.0.7", "10.0.0.8", "10.0.0.9"])
        #expect(Subnet("10.0.0.255-10.0.1.1")?.count == 3)
        #expect(Subnet("10.0.0.5/32")?.count == 1 && Subnet("10.0.0.4/31")?.count == 2)
        for bad in ["10.0.0.0/8", "10.0.0.9-5", "x", "1.2.3", "1.2.3.4/33", "0.0.0.0/0", "0.0.0.0-255.255.255.255"] { #expect(Subnet(bad) == nil, "\(bad)") }
    }
    @Test func magicPacket() {
        let p = WakeOnLAN.packet("3c:22:FB:01:02:03")!
        #expect(p.count == 102 && p[5] == 255 && Array(p[6..<12]) == [0x3C, 0x22, 0xFB, 1, 2, 3] && Array(p[96...]) == Array(p[6..<12]))
        #expect(WakeOnLAN.packet("3c:22:FB:01:02") == nil && WakeOnLAN.packet("zz3c22FB010203") == nil)
    }
    @Test func tailscaleStatus() throws {
        let json = #"""
        {"BackendState":"Running","CurrentTailnet":{"Name":"x","MagicDNSSuffix":"tail1.ts.net","MagicDNSEnabled":true},
         "Self":{"HostName":"me","TailscaleIPs":["100.64.0.9"]},
         "Peer":{"k1":{"HostName":"WIN","DNSName":"win.tail1.ts.net.","OS":"windows","TailscaleIPs":["100.101.1.2","fd7a::1"],"Online":false},
                 "k2":{"HostName":"studio","DNSName":"studio.tail1.ts.net.","OS":"macOS","TailscaleIPs":["100.101.1.3"],"Online":true},
                 "k3":{"HostName":"noip","OS":"linux"}}}
        """#
        let s = try Tailscale.parse(Data(json.utf8))
        #expect(s.running && s.peers.map(\.name) == ["studio", "win"])
        #expect(s.peers[0].host == "studio.tail1.ts.net" && s.peers[0].suggestedProtocol == .vnc && s.peers[1].suggestedProtocol == .rdp)
        #expect(try !Tailscale.parse(Data(#"{"BackendState":"NeedsLogin","Peer":null}"#.utf8)).running)
    }
    @Test func meshnetPeers() {
        let text = """
        This device:
        Hostname: me-alps.nord
        IP: 100.70.1.1

        Local Peers:
        Hostname: anna-atlas.nord
        Nickname: -
        Status: connected
        IP: 100.80.1.2
        OS: linux

        Hostname: bob-everest.nord
        Nickname: workshop
        Status: disconnected
        IP: 100.80.1.3
        OS: windows

        External Peers:
        [no peers]
        """
        let p = Meshnet.parsePeers(text)
        #expect(p.map(\.host) == ["anna-atlas.nord", "bob-everest.nord"] && p[0].online == true && p[1].name == "workshop" && p[1].address == "100.80.1.3")
        #expect(Meshnet.parsePeers("secret.raccoon-atlas.nord 100.94.97.211\n100.99.1.1\nexample.com").map(\.host) == ["secret.raccoon-atlas.nord", "100.99.1.1"])
        #expect(Meshnet.isSharedAddress("100.127.255.255") && !Meshnet.isSharedAddress("100.128.0.1") && !Meshnet.isSharedAddress("100.63.0.1"))
    }
    @Test func sshDestinations() {
        #expect(SSHTunnel.isValidDestination("me@host") && SSHTunnel.isValidDestination("host"))
        for bad in ["-oProxyCommand=x", "a@b@c", "@host", "-x@host", "me@", "a b@c", "me@-x"] { #expect(!SSHTunnel.isValidDestination(bad), "\(bad)") }
    }
}

@Suite struct InputTests {
    @Test func commandKeyFollowsTheTarget() {
        let cmd = KeyInput(code: 55, commandAsControl: true), win = KeyInput(code: 55)
        #expect(KeyMap.keysym(cmd, appleServer: false) == 0xFFE3 && KeyMap.keysym(win, appleServer: false) == 0xFFEB)
        #expect(KeyMap.keysym(cmd, appleServer: true) == 0xFFE9)
        #expect(KeyMap.scancode(cmd)! == (0x1D, false) && KeyMap.scancode(win)! == (0x5B, true))
    }
    @Test func characters() {
        #expect(KeyMap.keysym(KeyInput(code: 0, text: "a"), appleServer: false) == 0x61)
        #expect(KeyMap.keysym(KeyInput(code: 0, text: "ü"), appleServer: false) == 0xFC)
        #expect(KeyMap.keysym(KeyInput(code: 0, text: "€"), appleServer: false) == 0x010020AC)
        #expect(KeyMap.keysym(KeyInput(code: 0, text: "\u{3}"), appleServer: false) == 0)
        #expect(KeyMap.keysym(KeyInput(code: 126, text: "\u{F700}"), appleServer: false) == 0xFF52)
    }
    @Test func everyScancodeIsUnique() {
        let all = KeyMap.scancodes.values.map { "\($0.0)-\($0.1)" }
        #expect(Set(all).count == all.count)
    }
}

@Suite struct AdaptiveTests {
    @Test func fallsFastAndRisesSlowly() {
        var c = AdaptiveController(ceiling: .high)
        #expect(c.sample(latency: 20, receiveTime: 400) == nil)
        #expect(c.sample(latency: 20, receiveTime: 400) == .balanced)
        #expect(c.sample(latency: 20, receiveTime: 2000) == .low)
        #expect(c.sample(latency: 20, receiveTime: 2000) == nil)   // nothing below low
        for _ in 0..<7 { #expect(c.sample(latency: 20, receiveTime: 10) == nil) }
        #expect(c.sample(latency: 20, receiveTime: 10) == .balanced)
        for _ in 0..<20 { _ = c.sample(latency: nil, receiveTime: 0) }
        #expect(c.level == .high)   // never above the user's choice
    }
    @Test func aSpikeChangesNothing() {
        var c = AdaptiveController(ceiling: .best)
        for i in 0..<30 { #expect(c.sample(latency: 20, receiveTime: i % 3 == 0 ? 400 : 150) == nil) }
        // Many small updates that fill a slow network
        #expect(c.sample(latency: 5, receiveTime: 0, saturated: true) == nil && c.sample(latency: 5, receiveTime: 0, saturated: true) != nil)
    }
    @Test func loweringTheCeilingLowersTheLevel() {
        var c = AdaptiveController(ceiling: .best)
        c.ceiling = .low
        #expect(c.level == .low)
    }
}

@Suite struct CryptoTests {
    @Test func desMatchesTheStandardVector() {
        // FIPS 46 example: key 133457799BBCDFF1. VNC reverses the bits of every key byte, so feed it reversed.
        func reverse(_ b: UInt8) -> UInt8 { (0..<8).reduce(0) { $0 | (b >> $1 & 1) << (7 - $1) } }
        let key = [0x13, 0x34, 0x57, 0x79, 0x9B, 0xBC, 0xDF, 0xF1].map { reverse(UInt8($0)) }
        let block: [UInt8] = [0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF]
        var out = [UInt8](repeating: 0, count: 16)
        let password = key.map { CChar(bitPattern: $0) } + [0]
        #expect(xrd_vnc_des(password, block + block, &out))
        #expect(Array(out[0..<8]) == [0x85, 0xE8, 0x13, 0x54, 0x0F, 0x0A, 0xB4, 0x05] && Array(out[8...]) == Array(out[0..<8]))
    }
    @Test func appleKeyExchangeRejectsWeakKeys() {
        var prime = [UInt8](repeating: 0xFF, count: 128)
        prime[127] = 0x97
        var pub = [UInt8](repeating: 0, count: 128), sealed = pub
        for bad in [UInt8(0), 1] {
            var peer = [UInt8](repeating: 0, count: 128)
            peer[127] = bad
            #expect(!xrd_ard_auth(2, prime, peer, 128, "u", "p", &pub, &sealed))
        }
        var minusOne = prime
        minusOne[127] -= 1
        #expect(!xrd_ard_auth(2, prime, minusOne, 128, "u", "p", &pub, &sealed))
        var good = [UInt8](repeating: 0, count: 128)
        good[127] = 9
        #expect(xrd_ard_auth(2, prime, good, 128, "u", "p", &pub, &sealed))
    }
}
