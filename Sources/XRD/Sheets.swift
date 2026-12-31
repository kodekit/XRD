import SwiftUI
import XRDKit

struct QuickConnectSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var device = Device(name: "", proto: .rdp, host: "")
    @State private var address = ""
    @State private var password = ""
    @State private var portEdited = false

    private var parsed: (proto: RemoteProtocol?, username: String?, host: String, port: Int?)? { HostParser.parse(address) }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Protocol", selection: Binding(get: { device.proto }, set: { new in if device.port == device.proto.defaultPort { device.port = new.defaultPort }; device.proto = new })) {
                        ForEach(RemoteProtocol.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented)
                    TextField("Host", text: $address, prompt: Text("192.168.1.10, studio.local or vnc://user@host"))
                    TextField("Port", value: $device.port, format: .number.grouping(.never))
                    TextField("Username", text: $device.username, prompt: Text(device.proto == .vnc ? "Only for Macs and some servers" : "Required"))
                    SecureField("Password", text: $password)
                    TextField("Display name", text: $device.name, prompt: Text("Optional, for saving"))
                } header: { Text("Quick Connect").font(.headline) }
            }.formStyle(.grouped).scrollDisabled(true).scrollContentBackground(.hidden)
            HStack {
                Button("Save…") { finish(); model.sheet = .edit(device, isNew: true) }.disabled(parsed == nil)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Connect") { finish(); dismiss(); model.connect(device, password: password, saved: false) }
                    .keyboardShortcut(.defaultAction).disabled(parsed == nil)
            }.padding([.horizontal, .bottom], 20)
        }
        .frame(width: 440).fixedSize(horizontal: false, vertical: true)
        .onAppear {
            device.proto = model.library.settings.defaultProtocol
            device.port = device.proto.defaultPort
            device.profileID = model.library.settings.defaultProfileID
        }
        .onChange(of: address) {
            guard let p = parsed else { return }
            if let proto = p.proto { if device.port == device.proto.defaultPort { device.port = proto.defaultPort }; device.proto = proto }
            if let port = p.port { device.port = port }
            if let u = p.username { device.username = u }
        }
    }
    private func finish() { if let p = parsed { device.host = p.host } }
}

struct DeviceSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var device: Device
    let isNew: Bool
    @State private var password = ""

    private var problem: String? {
        if !HostParser.isValidHost(device.host.trimmingCharacters(in: .whitespaces)) { return "Enter an address or a host name." }
        if !(1...65535).contains(device.port) { return "The port must be between 1 and 65535." }
        if !device.sshTunnel.isEmpty, !SSHTunnel.isValidDestination(device.sshTunnel) { return "The SSH tunnel must look like user@host." }
        if !device.macAddress.isEmpty, WakeOnLAN.packet(device.macAddress) == nil { return "The MAC address needs six pairs, for example 3C:22:FB:01:02:03." }
        return nil
    }
    var body: some View {
        VStack(spacing: 0) {
            Text(isNew ? "New Connection" : "Edit Connection").font(.headline).padding(.top, 16)
            Form { GeneralFields(device: $device, password: $password) }.formStyle(.grouped).scrollContentBackground(.hidden)
            HStack {
                Text(problem ?? "").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.disabled(problem != nil)
                Button("Save and Connect") { save(); model.connect(device, password: password.isEmpty ? nil : password) }.keyboardShortcut(.defaultAction).disabled(problem != nil)
            }.padding(16)
        }
        .frame(width: 520, height: 620)
    }
    private func save() {
        device.host = device.host.trimmingCharacters(in: .whitespaces)
        device.tags.removeAll(where: \.isEmpty)
        if device.savePassword, !password.isEmpty, !Keychain.set(password, for: device.id, label: device.displayName) { model.alert = "The password could not be saved in the Keychain." }
        model.upsert(device)
        if case .group = model.sidebar {} else { model.sidebar = .all }
        dismiss()
    }
}

struct CredentialsSheet: View {
    let controller: SessionController
    @State private var username = ""
    @State private var password = ""
    @State private var remember = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Sign in to \(controller.device.displayName)").font(.headline)
            if case .failed(let e) = controller.phase { Text(e.message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            Form {
                TextField("Username", text: $username, prompt: Text(controller.device.proto == .vnc ? "Leave empty for a VNC password" : ""))
                SecureField("Password", text: $password)
                Toggle("Save in Keychain", isOn: $remember)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { controller.askCredentials = false }.keyboardShortcut(.cancelAction)
                Button("Sign In") { controller.signIn(username: username, password: password, remember: remember) }
                    .keyboardShortcut(.defaultAction).disabled(password.isEmpty || (controller.device.proto == .rdp && username.isEmpty))
            }
        }
        .padding(20).frame(width: 380)
        .onAppear { username = controller.device.username; remember = controller.device.savePassword }
    }
}

struct TrustSheet: View {
    let controller: SessionController
    let trust: (request: TrustRequest, known: String?)
    @State private var remember = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(trust.known == nil ? "First connection to \(controller.device.host)" : "The identity of \(controller.device.host) has changed", systemImage: trust.known == nil ? "checkmark.shield" : "exclamationmark.triangle.fill")
                .font(.headline).foregroundStyle(trust.known == nil ? Color.primary : Color.red)
            Text(trust.known == nil
                 ? "Compare this fingerprint with the certificate on the remote computer if you can. XRD remembers it and warns you if it ever changes."
                 : "This is normal after a reinstallation or a renewed certificate. It can also mean that somebody is intercepting the connection. Your password has not been sent.")
                .fixedSize(horizontal: false, vertical: true)
            fingerprint("SHA-256", trust.request.fingerprint)
            if let k = trust.known { fingerprint("Trusted until now", k) }
            Toggle("Remember this identity", isOn: $remember)
            HStack {
                Spacer()
                if trust.known == nil {
                    Button("Cancel") { controller.answerTrust(false, remember: false) }.keyboardShortcut(.cancelAction)
                    Button("Trust and Connect") { controller.answerTrust(true, remember: remember) }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Connect Anyway") { controller.answerTrust(true, remember: remember) }
                    Button("Cancel") { controller.answerTrust(false, remember: false) }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20).frame(width: 460)
        .interactiveDismissDisabled()
    }
    private func fingerprint(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(.caption, design: .monospaced)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct ProfilesView: View {
    @Environment(AppModel.self) private var model
    @State private var selected: Profile.ID? = Profile.balanced.id

    var body: some View {
        HStack(spacing: 0) {
            List(selection: $selected) {
                Section("Built In") { ForEach(Profile.builtIns) { Text($0.name).tag($0.id) } }
                Section("Custom") {
                    ForEach(model.library.profiles) { p in
                        Text(p.name).tag(p.id).contextMenu { Button("Delete", role: .destructive) { model.library.removeProfile(p.id) } }
                    }
                    Button { add() } label: { Label("New from Selected", systemImage: "plus") }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }.frame(width: 200)
            Divider()
            if let id = selected {
                let builtIn = Profile.builtIns.contains { $0.id == id }
                let binding = Binding(get: { model.library.profile(id) }, set: { new in if let i = model.library.profiles.firstIndex(where: { $0.id == id }) { model.library.profiles[i] = new } })
                Form {
                    if builtIn { Text("Built-in profiles cannot change. Choose “New from Selected” to make your own.").foregroundStyle(.secondary) } else { TextField("Name", text: binding.name) }
                    Group {
                        DisplayOptions(options: binding.options, proto: nil)
                        InputOptions(options: binding.options, proto: nil)
                        PerformanceOptions(options: binding.options, proto: nil)
                    }.disabled(builtIn)
                }.formStyle(.grouped).frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Profiles")
    }
    private func add() {
        let p = Profile(name: "New Profile", options: model.library.profile(selected ?? Profile.balanced.id).options)
        model.library.profiles.append(p)
        selected = p.id
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var model = model
        TabView {
            Tab("General", systemImage: "gearshape") {
                Form {
                    Picker("Default protocol", selection: $model.library.settings.defaultProtocol) { ForEach(RemoteProtocol.allCases) { Text($0.title).tag($0) } }
                    Picker("Default profile", selection: $model.library.settings.defaultProfileID) { ForEach(model.library.allProfiles) { Text($0.name).tag($0.id) } }
                    Toggle("Check which computers are online", isOn: $model.library.settings.checkStatus)
                    Text("Clipboard, scaling, quality and video decoding are part of the profile.").font(.caption).foregroundStyle(.secondary)
                }.formStyle(.grouped)
            }
            Tab("Network", systemImage: "network") {
                Form {
                    Stepper("Connection timeout: \(model.library.settings.connectTimeout) s", value: $model.library.settings.connectTimeout, in: 5...60, step: 5)
                    Stepper("Reconnect attempts: \(model.library.settings.reconnectAttempts)", value: $model.library.settings.reconnectAttempts, in: 0...10)
                }.formStyle(.grouped)
            }
            Tab("Privacy", systemImage: "lock") {
                Form {
                    Section {
                        Toggle("Require Touch ID or password", isOn: Binding(get: { model.library.settings.requireAuthentication }, set: { on in
                            Task { if await Keychain.authenticate(on ? "turn on the XRD lock" : "turn off the XRD lock") { model.library.settings.requireAuthentication = on } }
                        }))
                        Toggle("Pause the clipboard for connections that are not saved", isOn: $model.library.settings.confirmClipboard)
                    } footer: { Text("The lock covers opening XRD and showing saved passwords.").font(.caption).foregroundStyle(.secondary) }
                    Section("Trusted Computers") {
                        if model.library.trusted.isEmpty { Text("None").foregroundStyle(.secondary) }
                        ForEach(model.library.trusted.keys.sorted(), id: \.self) { key in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(key)
                                    Text(model.library.trusted[key]?.fingerprint ?? "").font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                }
                                Spacer()
                                Button("Revoke") { model.library.trusted[key] = nil }
                            }
                        }
                    }
                }.formStyle(.grouped)
            }
        }
        .frame(width: 520, height: 400)
    }
}
