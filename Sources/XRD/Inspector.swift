import SwiftUI
import XRDKit

struct Inspector: View {
    enum Tab: String, CaseIterable { case general = "General", display = "Display", input = "Input", performance = "Performance" }
    @Environment(AppModel.self) private var model
    @Binding var device: Device
    @State private var tab = Tab.general

    /// Reads the profile, writes an override for this device only.
    private var options: Binding<SessionOptions> {
        Binding(get: { model.library.options(for: device) }, set: { new in
            device.overrides = new == model.library.profile(device.profileID).options ? nil : new
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: device.proto == .vnc ? "display" : "pc").font(.system(size: 26, weight: .light)).frame(width: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.displayName).font(.title3.weight(.semibold)).lineLimit(1)
                        StatusDot(state: model.reachability(device), label: true).font(.callout)
                    }
                    Spacer()
                    Button { device.favorite.toggle() } label: { Image(systemName: device.favorite ? "star.fill" : "star") }
                        .buttonStyle(.borderless).foregroundStyle(device.favorite ? .yellow : .secondary).help("Favorite")
                }
                if let s = model.session(for: device.id) {
                    HStack {
                        Button { s.show() } label: { Text("Show Session").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
                        Button("Disconnect") { s.close() }
                    }.controlSize(.large)
                } else {
                    Button { model.connect(device) } label: { Label("Connect", systemImage: "play.fill").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                }
                Picker("Section", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.segmented).labelsHidden()
            }.padding(14)
            Form {
                switch tab {
                case .general: GeneralFields(device: $device); quick
                case .display: DisplayOptions(options: options, proto: device.proto)
                case .input: InputOptions(options: options, proto: device.proto)
                case .performance: PerformanceOptions(options: options, proto: device.proto)
                }
                if device.overrides != nil {
                    Section {
                        Button("Reset to Profile") { device.overrides = nil }
                    } footer: { Text("This computer has its own settings. The profile “\(model.library.profile(device.profileID).name)” is unchanged.").font(.caption).foregroundStyle(.secondary) }
                }
            }
            .formStyle(.grouped)
        }
    }

    private var quick: some View {
        Section("Quick Settings") {
            Picker("Quality", selection: options.quality) { ForEach(Quality.allCases) { Text($0.title).tag($0) } }
            Toggle("Fit to window", isOn: Binding(get: { options.wrappedValue.scaling == .fit }, set: { options.wrappedValue.scaling = $0 ? .fit : .native }))
            Toggle("Share clipboard", isOn: Binding(get: { options.wrappedValue.clipboard != .off }, set: { options.wrappedValue.clipboard = $0 ? .both : .off }))
        }
    }
}

/// Address, sign-in and organisation. Used by the inspector and the New Connection sheet.
struct GeneralFields: View {
    @Environment(AppModel.self) private var model
    @Binding var device: Device
    /// The sheet collects the password itself; the inspector works on the Keychain.
    var password: Binding<String>?

    var body: some View {
        Section {
            TextField("Name", text: $device.name, prompt: Text("Optional"))
            Picker("Protocol", selection: Binding(get: { device.proto }, set: { new in
                if device.port == device.proto.defaultPort { device.port = new.defaultPort }
                device.proto = new
            })) { ForEach(RemoteProtocol.allCases) { Text($0.title).tag($0) } }
            TextField("Host", text: $device.host, prompt: Text("Address or name"))
            TextField("Port", value: $device.port, format: .number.grouping(.never))
        }
        Section {
            TextField("Username", text: $device.username, prompt: Text(device.proto == .vnc ? "Only for Macs and some servers" : "Required"))
            if device.proto == .rdp { TextField("Domain", text: $device.domain, prompt: Text("Optional")) }
            if let password { SecureField("Password", text: password) } else { SavedPassword(device: $device) }
            Toggle("Save password in Keychain", isOn: Binding(get: { device.savePassword }, set: { on in
                device.savePassword = on
                if !on, password == nil { Keychain.delete(device.id) }
            }))
        }
        Section {
            Picker("Profile", selection: $device.profileID) { ForEach(model.library.allProfiles) { Text($0.name).tag($0.id) } }
            TextField("Tags", text: Binding(get: { device.tags.joined(separator: ", ") }, set: { t in
                device.tags = t.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            }), prompt: Text("Separated by commas"))
            LabeledContent("Groups") {
                Menu(device.groups.isEmpty ? "None" : device.groups.joined(separator: ", ")) {
                    ForEach(model.library.groups, id: \.self) { g in
                        Toggle(g, isOn: Binding(get: { device.groups.contains(g) }, set: { on in device.groups.removeAll { $0 == g }; if on { device.groups.append(g) } }))
                    }
                }.fixedSize()
            }
        }
        Section {
            TextField("SSH tunnel", text: $device.sshTunnel, prompt: Text("user@host, uses your SSH keys"))
            TextField("MAC address", text: $device.macAddress, prompt: Text("For Wake on LAN"))
            if device.proto == .rdp {
                LabeledContent("Shared folder") {
                    HStack {
                        Text(device.sharedFolder.isEmpty ? "None" : URL(fileURLWithPath: device.sharedFolder).lastPathComponent).foregroundStyle(.secondary).lineLimit(1)
                        Button("Choose…") { FolderPicker.choose { device.sharedFolder = $0 } }
                        if !device.sharedFolder.isEmpty { Button { device.sharedFolder = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.borderless) }
                    }
                }
            }
        }
    }
}

@MainActor enum FolderPicker {
    static func choose(_ done: (String) -> Void) {
        let p = NSOpenPanel()
        (p.canChooseDirectories, p.canChooseFiles) = (true, false)
        p.message = "The remote computer can read and change everything in this folder while it is connected."
        if p.runModal() == .OK, let url = p.url { done(url.path) }
    }
}

struct SavedPassword: View {
    @Environment(AppModel.self) private var model
    @Binding var device: Device
    @State private var text = ""
    @State private var shown = false
    @State private var stored = false

    var body: some View {
        HStack {
            Group {
                if shown { TextField("Password", text: $text) } else { SecureField("Password", text: $text, prompt: Text(stored ? "Saved in Keychain" : "None")) }
            }.onSubmit(save)
            Button { reveal() } label: { Image(systemName: shown ? "eye.slash" : "eye") }.buttonStyle(.borderless).help(shown ? "Hide" : "Show")
        }
        .onAppear { stored = Keychain.hasPassword(for: device.id) }
        .onDisappear { if !text.isEmpty, !shown { save() } }
    }
    private func save() {
        guard device.savePassword, !text.isEmpty || shown else { return }
        if !Keychain.set(text, for: device.id, label: device.displayName) { model.alert = "The password could not be saved in the Keychain." }
        stored = !text.isEmpty
        if !shown { text = "" }
    }
    private func reveal() {
        if shown { save(); shown = false; text = ""; return }
        Task {
            if stored, model.library.settings.requireAuthentication, await !Keychain.authenticate("show a saved password") { return }
            if text.isEmpty { text = Keychain.password(for: device.id) ?? "" }
            shown = true
        }
    }
}
