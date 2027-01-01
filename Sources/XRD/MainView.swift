import SwiftUI
import XRDKit

struct MainView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            Sidebar().navigationSplitViewColumnWidth(min: 190, ideal: 215, max: 300)
        } detail: {
            content
        }
        .inspector(isPresented: Binding(get: { model.showInspector && model.showsDevices }, set: { if model.showsDevices { model.showInspector = $0 } })) {
            Group {
                if let d = model.selected, let binding = model.binding(d.id) {
                    Inspector(device: binding).id(d.id)
                } else {
                    ContentUnavailableView("No Selection", systemImage: "display", description: Text("Select a computer to see its settings."))
                }
            }
            .inspectorColumnWidth(min: 290, ideal: 320, max: 420)
        }
        .toolbar { toolbar }
        // Check again soon after a computer was added or its address changed, and not only at the next minute
        .task(id: model.library.devices.map { "\($0.proto) \($0.host) \($0.port)" }) {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled, model.library.settings.checkStatus { await model.refreshStatus() }
        }
        .searchable(text: $model.search, prompt: "Name, address or tag")
        .sheet(item: $model.sheet) { s in
            switch s {
            case .quickConnect: QuickConnectSheet()
            case .edit(let d, let isNew): DeviceSheet(device: d, isNew: isNew)
            }
        }
        .alert("XRD", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("OK") {}
        } message: { Text(model.alert ?? "") }
        .overlay { if model.locked { LockView() } }
        .frame(minWidth: 860, minHeight: 480)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        @Bindable var model = model
        ToolbarItem(placement: .navigation) {
            Picker("View", selection: $model.grid) {
                Label("List", systemImage: "list.bullet").tag(false)
                Label("Grid", systemImage: "square.grid.2x2").tag(true)
            }
            .pickerStyle(.segmented).disabled(!model.showsDevices)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { model.newDevice() } label: { Label("New Connection", systemImage: "plus") }.help("Add a computer to the library")
            Button { model.sheet = .quickConnect } label: { Label("Quick Connect", systemImage: "bolt") }.help("Connect without saving")
            Button { model.showInspector.toggle() } label: { Label("Inspector", systemImage: "sidebar.trailing") }.help("Show or hide the inspector").disabled(!model.showsDevices)
        }
    }

    @ViewBuilder private var content: some View {
        switch model.sidebar {
        case .profiles: ProfilesView()
        case .scan: ScanView()
        case .bonjour: BonjourView()
        case .tailscale: TailscaleView()
        case .meshnet: MeshnetView()
        case .recents: RecentsView()
        case .wake: WakeView()
        case .command: SendCommandView()
        case .transfer: TransferView()
        default: DevicesView()
        }
    }
}

struct LockView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.fill").font(.system(size: 34)).foregroundStyle(.secondary)
            Text("XRD is locked").font(.title2)
            Button("Unlock…") { Task { await model.unlock() } }.keyboardShortcut(.defaultAction)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.windowBackground)
        .task { await model.unlock() }
    }
}

struct Sidebar: View {
    @Environment(AppModel.self) private var model
    @State private var renaming: String?
    @State private var newName = ""
    @State private var adding = false

    var body: some View {
        @Bindable var model = model
        List(selection: $model.sidebar) {
            row(.all, "All Devices", "display", model.library.devices.count)
            row(.favorites, "Favorites", "star", model.library.devices.count(where: \.favorite))
            Section("Groups") {
                ForEach(model.library.groups, id: \.self) { g in
                    row(.group(g), g, "folder", model.library.devices.count { $0.groups.contains(g) })
                        .contextMenu {
                            Button("Rename…") { newName = g; renaming = g }
                            Button("Delete Group", role: .destructive) { model.library.removeGroup(g); if model.sidebar == .group(g) { model.sidebar = .all } }
                        }
                        .dropDestination(for: String.self) { ids, _ in
                            for id in ids.compactMap(UUID.init(uuidString:)) {
                                if let i = model.library.devices.firstIndex(where: { $0.id == id }), !model.library.devices[i].groups.contains(g) { model.library.devices[i].groups.append(g) }
                            }
                        }
                }
                Button { newName = ""; adding = true } label: { Label("Add Group", systemImage: "plus") }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
            Section("Library") {
                row(.profiles, "Profiles", "slider.horizontal.3", model.library.allProfiles.count)
                row(.recents, "Recent Connections", "clock", model.library.recents.count)
            }
            Section("Discover") {
                row(.scan, "Network Scan", "dot.radiowaves.left.and.right", nil)
                row(.bonjour, "Bonjour", "bonjour", nil)
                row(.tailscale, "Tailscale", "point.3.connected.trianglepath.dotted", nil)
                row(.meshnet, "Meshnet", "network", nil)
            }
            Section("Tools") {
                row(.wake, "Wake on LAN", "power", nil)
                row(.command, "Send Command", "terminal", nil)
                row(.transfer, "File Transfer", "arrow.up.arrow.down", nil)
            }
        }
        .safeAreaInset(edge: .bottom) {
            SettingsLink { Label("Settings", systemImage: "gearshape").frame(maxWidth: .infinity, alignment: .leading) }
                .buttonStyle(.plain).padding(.horizontal, 18).padding(.vertical, 10)
        }
        .alert("Rename Group", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") { if let r = renaming { model.library.renameGroup(r, to: newName); if model.sidebar == .group(r) { model.sidebar = .all } } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("New Group", isPresented: $adding) {
            TextField("Name", text: $newName)
            Button("Add") { let n = newName.trimmingCharacters(in: .whitespaces); if !n.isEmpty, !model.library.groups.contains(n) { model.library.groups.append(n) } }
            Button("Cancel", role: .cancel) {}
        }
    }
    private func row(_ item: SidebarItem, _ title: String, _ icon: String, _ count: Int?) -> some View {
        Label(title, systemImage: icon).badge(count ?? 0).tag(item)
    }
}

struct StatusDot: View {
    let state: PortCheck.Reachability
    var label = false
    private var color: Color { state == .online ? .green : state == .offline ? .secondary : .secondary.opacity(0.35) }
    private var text: String { state == .online ? "Online" : state == .offline ? "Offline" : "Unknown" }
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            if label { Text(text).foregroundStyle(.secondary) }
        }
        .accessibilityElement().accessibilityLabel(text)
        .help(state == .unknown ? "XRD does not open VNC ports in the background, because many VNC servers lock out addresses that do." : text)
    }
}

struct DevicesView: View {
    @Environment(AppModel.self) private var model
    @State private var order = [KeyPathComparator(\Device.displayName, comparator: .localizedStandard)]
    @State private var protocolFilter: RemoteProtocol?
    @State private var onlineOnly = false
    @State private var deleting: Set<Device.ID> = []

    private var devices: [Device] {
        model.visibleDevices
            .filter { protocolFilter == nil || $0.proto == protocolFilter }
            .filter { !onlineOnly || model.reachability($0) == .online }
            .sorted(using: order)
    }
    private var title: String {
        switch model.sidebar {
        case .favorites: "Favorites"
        case .group(let g): g
        default: "All Devices"
        }
    }

    var body: some View {
        let list = devices
        VStack(spacing: 0) {
            if list.isEmpty { empty } else if model.grid { grid(list) } else { table(list) }
            Divider()
            HStack(spacing: 12) {
                Text("\(list.count) computers · \(list.count { model.reachability($0) == .online }) online").foregroundStyle(.secondary)
                Spacer()
                Picker("Protocol", selection: $protocolFilter) {
                    Text("All protocols").tag(RemoteProtocol?.none)
                    ForEach(RemoteProtocol.allCases) { Text($0.title).tag(Optional($0)) }
                }.labelsHidden().fixedSize()
                Toggle("Online only", isOn: $onlineOnly).toggleStyle(.checkbox)
                Button { Task { await model.refreshStatus() } } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.borderless).help("Check which computers are online")
            }
            .font(.callout).controlSize(.small).padding(.horizontal, 12).padding(.vertical, 6)
        }
        .navigationTitle(title)
        .confirmationDialog("Delete \(deleting.count == 1 ? "this computer" : "\(deleting.count) computers")?", isPresented: Binding(get: { !deleting.isEmpty }, set: { if !$0 { deleting = [] } })) {
            Button("Delete", role: .destructive) { model.delete(deleting); deleting = [] }
        } message: { Text("The saved password is deleted too. This cannot be undone.") }
        .onDeleteCommand { deleting = model.selection }
    }

    @ViewBuilder private var empty: some View {
        if model.library.devices.isEmpty {
            ContentUnavailableView {
                Label("No Computers Yet", systemImage: "display")
            } description: { Text("Add a computer by its address, or find one on your network, on Tailscale or on Meshnet.") } actions: {
                Button("New Connection…") { model.newDevice() }.buttonStyle(.borderedProminent)
                Button("Quick Connect…") { model.sheet = .quickConnect }
            }.frame(maxHeight: .infinity)
        } else {
            ContentUnavailableView("No Matching Computers", systemImage: "magnifyingglass").frame(maxHeight: .infinity)
        }
    }

    private func table(_ list: [Device]) -> some View {
        @Bindable var model = model
        return Table(of: Device.self, selection: $model.selection, sortOrder: $order) {
            TableColumn("Name", value: \.displayName, comparator: .localizedStandard) { d in
                HStack(spacing: 8) {
                    StatusDot(state: model.reachability(d))
                    Text(d.displayName).fontWeight(.medium).lineLimit(1)
                    if d.favorite { Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow).accessibilityLabel("Favorite") }
                }
            }.width(min: 140, ideal: 190)
            TableColumn("Protocol", value: \.proto.rawValue) { Text($0.proto.title) }.width(62)
            TableColumn("Address", value: \.host, comparator: .localizedStandard) { d in
                Text(d.port == d.proto.defaultPort ? d.host : "\(d.host):\(String(d.port))").monospacedDigit().lineLimit(1).truncationMode(.middle)
            }.width(min: 110, ideal: 150)
            TableColumn("Tags") { Text($0.tags.joined(separator: ", ")).foregroundStyle(.secondary).lineLimit(1) }.width(min: 60, ideal: 100)
            TableColumn("Last Connected", value: \.lastConnectedOrPast) { d in
                Text(d.lastConnected.map { $0.formatted(.relative(presentation: .named)) } ?? "Never").foregroundStyle(.secondary)
            }.width(min: 90, ideal: 110)
        } rows: {
            ForEach(list) { d in TableRow(d).draggable(d.id.uuidString) }
        }
        .contextMenu(forSelectionType: Device.ID.self) { menu($0) } primaryAction: { ids in
            for d in list where ids.contains(d.id) { model.connect(d) }
        }
    }

    private func grid(_ list: [Device]) -> some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 190, maximum: 280), spacing: 14)], spacing: 14) {
                ForEach(list) { d in
                    DeviceCard(device: d, selected: model.selection.contains(d.id))
                        .onTapGesture(count: 2) { model.connect(d) }
                        .simultaneousGesture(TapGesture().onEnded { model.selection = [d.id] })
                        .contextMenu { menu([d.id]) }
                        .draggable(d.id.uuidString)
                        .accessibilityAction(named: "Connect") { model.connect(d) }
                }
            }.padding(16)
        }
    }

    @ViewBuilder private func menu(_ ids: Set<Device.ID>) -> some View {
        let chosen = model.library.devices.filter { ids.contains($0.id) }
        if let first = chosen.first {
            Button("Connect") { chosen.forEach { model.connect($0) } }
            if let s = model.session(for: first.id), chosen.count == 1 { Button("Disconnect") { s.close() } }
            Divider()
            if chosen.count == 1 {
                Button("Edit…") { model.sheet = .edit(first, isNew: false) }
                Button("Duplicate") { model.duplicate(first) }
                Button("Copy Address") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(first.host, forType: .string) }
            }
            Button(first.favorite ? "Remove from Favorites" : "Add to Favorites") { for i in model.library.devices.indices where ids.contains(model.library.devices[i].id) { model.library.devices[i].favorite = !first.favorite } }
            Menu("Groups") {
                ForEach(model.library.groups, id: \.self) { g in
                    Toggle(g, isOn: Binding(get: { chosen.allSatisfy { $0.groups.contains(g) } }, set: { on in
                        for i in model.library.devices.indices where ids.contains(model.library.devices[i].id) {
                            model.library.devices[i].groups.removeAll { $0 == g }
                            if on { model.library.devices[i].groups.append(g) }
                        }
                    }))
                }
            }
            if !first.macAddress.isEmpty { Button("Wake") { do { try WakeOnLAN.send(mac: first.macAddress) } catch { model.alert = error.localizedDescription } } }
            Divider()
            Button("Delete…", role: .destructive) { deleting = ids }
        }
    }
}

extension Device { var lastConnectedOrPast: Date { lastConnected ?? .distantPast } }

struct DeviceCard: View {
    @Environment(AppModel.self) private var model
    let device: Device
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                if let image = model.thumbnails[device.id] {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Rectangle().fill(.quaternary)
                    Image(systemName: device.proto == .vnc ? "display" : "pc").font(.system(size: 30, weight: .light)).foregroundStyle(.secondary)
                }
            }
            .frame(height: 112).frame(maxWidth: .infinity).clipShape(.rect(cornerRadius: 6))
            HStack(spacing: 6) {
                StatusDot(state: model.reachability(device))
                VStack(alignment: .leading, spacing: 1) {
                    Text(device.displayName).fontWeight(.medium).lineLimit(1)
                    Text("\(device.proto.title) · \(device.host)").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if device.favorite { Image(systemName: "star.fill").font(.caption).foregroundStyle(.yellow) }
            }
        }
        .padding(8)
        .background(selected ? AnyShapeStyle(Color.accentColor.opacity(0.14)) : AnyShapeStyle(.background.secondary), in: .rect(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: selected ? 2 : 1) }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

struct RecentsView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Group {
            if model.library.recents.isEmpty {
                ContentUnavailableView("No Recent Connections", systemImage: "clock")
            } else {
                Table(model.library.recents) {
                    TableColumn("Name") { Text($0.name).fontWeight(.medium) }
                    TableColumn("Protocol") { Text($0.proto.title) }.width(62)
                    TableColumn("Address") { Text("\($0.host):\(String($0.port))").monospacedDigit() }
                    TableColumn("Started") { Text($0.started.formatted(date: .abbreviated, time: .shortened)) }
                    TableColumn("Duration") { Text(Duration.seconds($0.duration).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))) }.width(90)
                    TableColumn("") { r in
                        Button("Connect") {
                            if let d = model.library.devices.first(where: { $0.id == r.deviceID }) { model.connect(d) } else { model.newDevice(host: r.host, proto: r.proto, port: r.port) }
                        }.controlSize(.small)
                    }.width(80)
                }
            }
        }
        .navigationTitle("Recent Connections")
        .toolbar { Button("Clear") { model.library.recents = [] }.disabled(model.library.recents.isEmpty) }
    }
}
