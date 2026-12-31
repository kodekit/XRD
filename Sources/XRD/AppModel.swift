import AppKit
import Observation
import SwiftUI
import XRDKit

enum SidebarItem: Hashable {
    case all, favorites, group(String), profiles, scan, bonjour, tailscale, meshnet, recents, wake, command, transfer
}

enum AppSheet: Identifiable {
    case quickConnect
    case edit(Device, isNew: Bool)
    var id: String {
        switch self {
        case .quickConnect: "quick"
        case .edit(let d, _): d.id.uuidString
        }
    }
}

@MainActor @Observable
final class AppModel {
    static let shared = AppModel()

    var library: Library { didSet { if library != oldValue { scheduleSave() } } }
    var sidebar: SidebarItem? = .all
    var selection: Set<Device.ID> = []
    var search = ""
    var grid = UserDefaults.standard.bool(forKey: "grid") { didSet { UserDefaults.standard.set(grid, forKey: "grid") } }
    var showInspector = true
    var sheet: AppSheet?
    var alert: String?
    var status: [Device.ID: PortCheck.Reachability] = [:]
    var thumbnails: [Device.ID: NSImage] = [:]   // in memory only
    var sessions: [SessionController] = []
    var locked = false

    private let store: LibraryStore
    private var saveTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?

    private init() {
        let args = CommandLine.arguments
        let url: URL
        if let i = args.firstIndex(of: "--library"), i + 1 < args.count {
            url = URL(fileURLWithPath: args[i + 1])
        } else {
            url = URL.applicationSupportDirectory.appending(path: "XRD/library.json")
        }
        store = LibraryStore(url: url)
        let (loaded, problem) = store.load()
        library = loaded
        alert = problem
        locked = loaded.settings.requireAuthentication
    }

    func launched() {
        startStatusChecks()
        let args = CommandLine.arguments
        if !locked, let i = args.firstIndex(of: "--connect"), i + 1 < args.count, let d = library.devices.first(where: { $0.name == args[i + 1] }) { connect(d) }
    }

    // MARK: Saving

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { try? await Task.sleep(for: .milliseconds(400)); if !Task.isCancelled { saveNow() } }
    }
    func saveNow() {
        saveTask?.cancel()
        do { try store.save(library) } catch { alert = "The library could not be saved: \(error.localizedDescription)" }
    }

    // MARK: Devices

    var visibleDevices: [Device] {
        library.devices.filter { d in
            switch sidebar {
            case .favorites: d.favorite
            case .group(let g): d.groups.contains(g)
            default: true
            }
        }.filter { search.isEmpty || $0.matches(search) }
    }
    /// The other pages use the whole width and have no inspector.
    var showsDevices: Bool {
        switch sidebar {
        case .all, .favorites, .group, nil: true
        default: false
        }
    }
    var selected: Device? { selection.count == 1 ? library.devices.first { $0.id == selection.first } : nil }

    func binding(_ id: Device.ID) -> Binding<Device>? {
        guard let first = library.devices.first(where: { $0.id == id }) else { return nil }
        return Binding(
            get: { self.library.devices.first { $0.id == id } ?? first },
            set: { new in if let i = self.library.devices.firstIndex(where: { $0.id == id }) { self.library.devices[i] = new } })
    }
    func upsert(_ d: Device) {
        if let i = library.devices.firstIndex(where: { $0.id == d.id }) { library.devices[i] = d } else { library.devices.append(d) }
        selection = [d.id]
    }
    func duplicate(_ d: Device) {
        var c = d
        c.id = UUID()
        c.name = d.displayName + " Copy"
        c.lastConnected = nil
        library.devices.append(c)
        if d.savePassword, let p = Keychain.password(for: d.id) { Keychain.set(p, for: c.id, label: c.displayName) }
        selection = [c.id]
    }
    func delete(_ ids: Set<Device.ID>) {
        for id in ids {
            session(for: id)?.close()
            Keychain.delete(id)
        }
        library.devices.removeAll { ids.contains($0.id) }
        selection.subtract(ids)
    }
    func newDevice(host: String = "", name: String = "", proto: RemoteProtocol? = nil, port: Int? = nil) {
        var d = Device(name: name, proto: proto ?? library.settings.defaultProtocol, host: host, port: port)
        d.profileID = library.settings.defaultProfileID
        if case .group(let g) = sidebar { d.groups = [g] }
        sheet = .edit(d, isNew: true)
    }

    // MARK: Sessions

    func session(for id: Device.ID) -> SessionController? { sessions.first { $0.device.id == id } }

    /// `password`: typed just now and not saved.
    func connect(_ device: Device, password: String? = nil, saved: Bool = true) {
        if let s = session(for: device.id) { s.show(); return }
        let s = SessionController(device: device, password: password, saved: saved, model: self)
        sessions.append(s)
        s.show()
        s.connect()
    }
    func sessionClosed(_ s: SessionController) { sessions.removeAll { $0 === s } }

    func disconnectAll() { sessions.forEach { $0.close() } }

    // MARK: Status

    func startStatusChecks() {
        statusTask?.cancel()
        statusTask = Task { [weak self] in
            while !Task.isCancelled {
                if let self, self.library.settings.checkStatus, NSApp.isActive || self.status.isEmpty { await self.refreshStatus() }
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }
    func refreshStatus() async {
        let devices = library.devices
        await withTaskGroup(of: (Device.ID, PortCheck.Reachability).self) { group in
            for d in devices {
                group.addTask {
                    await withCheckedContinuation { c in DispatchQueue.global(qos: .utility).async { c.resume(returning: (d.id, PortCheck.check(d))) } }
                }
            }
            for await (id, r) in group { status[id] = r }
        }
    }
    func reachability(_ d: Device) -> PortCheck.Reachability {
        if session(for: d.id)?.phase == .connected { return .online }
        return status[d.id] ?? .unknown
    }

    // MARK: Import and export

    func exportLibrary() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "XRD Library.json"
        panel.allowedContentTypes = [.json]
        panel.message = "Passwords, history and trust decisions are not included."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try LibraryExport(library).data().write(to: url, options: .atomic) } catch { alert = error.localizedDescription }
    }
    func importLibrary() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let file = try LibraryExport.read(Data(contentsOf: url))
            let confirm = NSAlert()
            confirm.messageText = "Import \(file.devices.count) computers?"
            confirm.informativeText = "Nothing connects until you choose Connect. Check the addresses first if this file came from somebody else."
            confirm.addButton(withTitle: "Import")
            confirm.addButton(withTitle: "Cancel")
            guard confirm.runModal() == .alertFirstButtonReturn else { return }
            let n = file.merge(into: &library)
            alert = n == file.devices.count ? "\(n) computers were added." : "\(n) computers were added. The others were already in your library."
        } catch { alert = error.localizedDescription }
    }

    func unlock() async {
        if await Keychain.authenticate("unlock XRD") { locked = false }
    }
}
