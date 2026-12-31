import Observation
import SwiftUI
import XRDKit

/// One found computer with an Add button. Nothing here connects or signs in by itself.
struct FoundRow: View {
    @Environment(AppModel.self) private var model
    let name: String, host: String, detail: String
    var online: Bool?
    let proto: RemoteProtocol
    var port: Int?

    private var known: Bool { model.library.devices.contains { $0.host.lowercased() == host.lowercased() && $0.proto == proto && $0.port == (port ?? proto.defaultPort) } }
    var body: some View {
        HStack(spacing: 10) {
            if let online { StatusDot(state: online ? .online : .offline) }
            VStack(alignment: .leading, spacing: 1) {
                Text(name).fontWeight(.medium)
                Text(detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer()
            if known { Text("In library").font(.callout).foregroundStyle(.secondary) } else {
                Button("Add to Library…") { model.newDevice(host: host, name: name == host ? "" : name, proto: proto, port: port) }
            }
        }.padding(.vertical, 3)
    }
}

struct ScanView: View {
    @State private var range = Subnet.local().first?.range ?? ""
    @State private var timeout = 400
    @State private var hits: [ScanHit] = []
    @State private var done = 0
    @State private var task: Task<Void, Never>?

    private var subnet: Subnet? { Subnet(range) }
    var body: some View {
        VStack(spacing: 0) {
            Form {
                TextField("Address range", text: $range, prompt: Text("192.168.1.0/24 or 192.168.1.10-50"))
                Picker("Wait per port", selection: $timeout) { ForEach([200, 400, 1000, 2000], id: \.self) { Text("\($0) ms").tag($0) } }
                HStack {
                    Text(subnet.map { "\($0.count) addresses, ports 3389 (RDP) and 5900 (VNC)" } ?? "Enter a range of at most \(Subnet.limit) addresses.").foregroundStyle(.secondary)
                    Spacer()
                    if task != nil { Button("Stop") { task?.cancel() } } else { Button("Scan") { start() }.buttonStyle(.borderedProminent).disabled(subnet == nil) }
                }
            }.formStyle(.grouped).scrollDisabled(true).fixedSize(horizontal: false, vertical: true)
            if let subnet, task != nil { ProgressView(value: Double(done), total: Double(subnet.count)).padding(.horizontal, 20) }
            List(hits) { FoundRow(name: $0.host, host: $0.host, detail: "\($0.proto.title), port \($0.port)", proto: $0.proto, port: $0.port) }
                .overlay { if hits.isEmpty { ContentUnavailableView(task == nil ? "No Results" : "Scanning…", systemImage: "dot.radiowaves.left.and.right", description: Text("An open port does not show that a computer is safe. Check what you add.")) } }
        }
        .navigationTitle("Network Scan")
        .toolbar {
            Button("Copy Addresses") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(hits.map { "\($0.proto.rawValue)://\($0.host):\($0.port)" }.joined(separator: "\n"), forType: .string)
            }.disabled(hits.isEmpty)
        }
        .onDisappear { task?.cancel() }
    }
    private func start() {
        guard let subnet else { return }
        (hits, done) = ([], 0)
        let ms = timeout
        task = Task {
            await NetworkScanner.scan(subnet, timeoutMS: ms, onHit: { h in Task { @MainActor in hits.append(h); hits.sort { $0.host.localizedStandardCompare($1.host) == .orderedAscending } } },
                                      progress: { n in Task { @MainActor in done = n } })
            task = nil
        }
    }
}

@MainActor @Observable
final class BonjourBrowser: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    struct Found: Identifiable, Hashable { var id: String { name + proto.rawValue }; var name: String; var host: String; var port: Int; var proto: RemoteProtocol }
    var found: [Found] = []
    @ObservationIgnored private var browsers: [NetServiceBrowser] = []
    @ObservationIgnored private var services: [NetService] = []

    func start() {
        stop()
        for type in ["_rfb._tcp.", "_rdp._tcp."] {
            let b = NetServiceBrowser()
            b.delegate = self
            b.searchForServices(ofType: type, inDomain: "local.")
            browsers.append(b)
        }
    }
    func stop() {
        browsers.forEach { $0.stop() }
        services.forEach { $0.stop() }
        (browsers, services, found) = ([], [], [])
    }
    // NetService calls its delegate on the run loop that started it, which is the main one.
    nonisolated func netServiceBrowser(_ b: NetServiceBrowser, didFind s: NetService, moreComing: Bool) {
        nonisolated(unsafe) let s = s
        MainActor.assumeIsolated { services.append(s); s.delegate = self; s.resolve(withTimeout: 5) }
    }
    nonisolated func netServiceBrowser(_ b: NetServiceBrowser, didRemove s: NetService, moreComing: Bool) {
        let (name, type) = (s.name, s.type)
        MainActor.assumeIsolated { found.removeAll { $0.name == name && type.hasPrefix($0.proto == .vnc ? "_rfb" : "_rdp") } }
    }
    nonisolated func netServiceDidResolveAddress(_ s: NetService) {
        let (name, type, host, port) = (s.name, s.type, s.hostName, s.port)
        MainActor.assumeIsolated {
            guard var host else { return }
            if host.hasSuffix(".") { host.removeLast() }
            let f = Found(name: name, host: host, port: port, proto: type.hasPrefix("_rfb") ? .vnc : .rdp)
            if HostParser.isValidHost(host), !found.contains(f) { found.append(f) }
        }
    }
}

struct BonjourView: View {
    @State private var browser = BonjourBrowser()
    var body: some View {
        List(browser.found) { FoundRow(name: $0.name, host: $0.host, detail: "\($0.proto.title) · \($0.host):\(String($0.port))", proto: $0.proto, port: $0.port) }
            .overlay { if browser.found.isEmpty { ContentUnavailableView("Looking for Computers…", systemImage: "bonjour", description: Text("Macs with Screen Sharing appear here. Windows does not announce Remote Desktop, so use Network Scan for it.")) } }
            .navigationTitle("Bonjour")
            .toolbar { Button { browser.start() } label: { Label("Refresh", systemImage: "arrow.clockwise") } }
            .onAppear { browser.start() }
            .onDisappear { browser.stop() }
    }
}

struct TailscaleView: View {
    @State private var status: Tailscale.Status?
    @State private var problem: String?
    @State private var loading = false

    var body: some View {
        Group {
            if let status, status.running, !status.peers.isEmpty {
                List(status.peers) { FoundRow(name: $0.name, host: $0.host, detail: [$0.system, $0.address].filter { !$0.isEmpty }.joined(separator: " · "), online: $0.online, proto: $0.suggestedProtocol) }
            } else if loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label("Tailscale", systemImage: "point.3.connected.trianglepath.dotted")
                } description: { Text(problem ?? message) } actions: { Button("Try Again") { Task { await load() } } }
            }
        }
        .navigationTitle("Tailscale")
        .toolbar { Button { Task { await load() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }.disabled(loading) }
        .task { await load() }
    }
    private var message: String {
        guard let status else { return "" }
        return status.running ? "There are no other computers in your tailnet." : "Tailscale is not connected (\(status.state)). Open the Tailscale app and sign in."
    }
    private func load() async {
        loading = true
        defer { loading = false }
        problem = nil
        // The tests point this at their own tailnet.
        let env = ProcessInfo.processInfo.environment
        guard let path = Tailscale.executable else { problem = "The Tailscale app is not installed on this Mac."; return }
        let extra = env["XRD_TAILSCALE_SOCKET"].map { ["--socket=\($0)"] } ?? []
        let result = await Task.detached { Result { try Tailscale.status(executable: path, arguments: extra) } }.value
        switch result {
        case .success(let s): status = s
        case .failure(let e): status = nil; problem = e.localizedDescription
        }
    }
}

struct MeshnetView: View {
    @State private var text = ""
    @State private var peers: [NetworkPeer] = []
    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextEditor(text: $text).font(.system(.body, design: .monospaced)).frame(height: 90)
                    HStack {
                        Text(text.isEmpty || !peers.isEmpty ? "" : "No Meshnet address found.").foregroundStyle(.secondary)
                        Spacer()
                        Button("Paste") { text = NSPasteboard.general.string(forType: .string) ?? "" }
                    }
                } header: { Text("Nord names or addresses, one per line") } footer: {
                    Text("NordVPN offers no way for other Mac apps to list Meshnet devices. Copy a name such as “anna-atlas.nord” from the NordVPN app, or paste the output of “nordvpn meshnet peer list” from a Linux computer. Connections then run through Meshnet as long as NordVPN is on, and the other device must allow remote access.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.formStyle(.grouped).scrollDisabled(true).fixedSize(horizontal: false, vertical: true)
            List(peers) { FoundRow(name: $0.name, host: $0.host, detail: [$0.system, $0.address].filter { !$0.isEmpty }.joined(separator: " · "), online: $0.online, proto: $0.suggestedProtocol) }
        }
        .onChange(of: text) { peers = Meshnet.parsePeers(text) }
        .navigationTitle("Meshnet")
    }
}
