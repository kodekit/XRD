import SwiftUI
import XRDKit

struct DevicePicker: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: Device.ID?
    var body: some View {
        Picker("Computer", selection: $selection) {
            Text("Choose…").tag(Device.ID?.none)
            ForEach(model.library.devices) { Text($0.displayName).tag(Optional($0.id)) }
        }
        .onAppear { selection = selection ?? model.selected?.id }
    }
}

struct WakeView: View {
    @Environment(AppModel.self) private var model
    @State private var id: Device.ID?
    @State private var mac = ""
    @State private var broadcast = "255.255.255.255"
    @State private var result: String?
    var body: some View {
        Form {
            Section {
                DevicePicker(selection: $id).onChange(of: id) { mac = model.library.devices.first { $0.id == id }?.macAddress ?? "" }
                TextField("MAC address", text: $mac, prompt: Text("3C:22:FB:01:02:03"))
                TextField("Broadcast address", text: $broadcast)
                HStack {
                    Text(result ?? "").foregroundStyle(.secondary)
                    Spacer()
                    Button("Wake") {
                        do {
                            try WakeOnLAN.send(mac: mac, broadcast: broadcast)
                            result = "The packet was sent. Computers do not confirm it."
                            if let id, let d = model.binding(id) { d.wrappedValue.macAddress = mac }
                        } catch { result = error.localizedDescription }
                    }.buttonStyle(.borderedProminent).disabled(WakeOnLAN.packet(mac) == nil)
                }
            } footer: { Text("Works on the same local network, for computers with a wired connection and Wake on LAN switched on. Tailscale and Meshnet do not carry these packets.").font(.caption).foregroundStyle(.secondary) }
        }.formStyle(.grouped).navigationTitle("Wake on LAN")
    }
}

/// Runs ssh or scp with the user's keys and shows what they print.
@MainActor @Observable
final class SSHJob {
    var output = ""
    var running = false
    func run(_ tool: String, _ arguments: [String], timeout: TimeInterval) {
        running = true
        output = ""
        Task {
            let r = await Task.detached { Result { try Tool.run(tool, SSHTunnel.options + arguments, timeout: timeout) } }.value
            switch r {
            case .success(let r):
                output = [String(decoding: r.output, as: UTF8.self), r.errorText, r.status == 0 ? "Finished." : "Failed (exit code \(r.status))."].filter { !$0.isEmpty }.joined(separator: "\n")
            case .failure(let e): output = e.localizedDescription
            }
            running = false
        }
    }
}

private let sshNote = "Uses SSH with your own keys, separate from the RDP or VNC connection. The remote computer must have SSH (on a Mac: Remote Login) switched on and must already be in your known hosts."

struct SendCommandView: View {
    @Environment(AppModel.self) private var model
    @State private var id: Device.ID?
    @State private var address = ""
    @State private var command = ""
    @State private var job = SSHJob()
    var body: some View {
        Form {
            Section {
                DevicePicker(selection: $id).onChange(of: id) { if let d = model.library.devices.first(where: { $0.id == id }) { address = d.username.isEmpty ? d.host : "\(d.username)@\(d.host)" } }
                TextField("SSH address", text: $address, prompt: Text("user@host"))
                TextField("Command", text: $command, prompt: Text("uptime")).font(.system(.body, design: .monospaced))
                HStack {
                    if job.running { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Run") { job.run("/usr/bin/ssh", ["--", address, command], timeout: 60) }
                        .buttonStyle(.borderedProminent).disabled(job.running || command.isEmpty || !SSHTunnel.isValidDestination(address))
                }
            } footer: { Text(sshNote).font(.caption).foregroundStyle(.secondary) }
            if !job.output.isEmpty { Section("Result") { Text(job.output).font(.system(.callout, design: .monospaced)).textSelection(.enabled) } }
        }.formStyle(.grouped).navigationTitle("Send Command")
    }
}

struct TransferView: View {
    @Environment(AppModel.self) private var model
    @State private var id: Device.ID?
    @State private var address = ""
    @State private var files: [URL] = []
    @State private var folder = "Downloads"
    @State private var job = SSHJob()

    private var device: Device? { model.library.devices.first { $0.id == id } }
    var body: some View {
        Form {
            Section {
                DevicePicker(selection: $id).onChange(of: id) { if let d = device { address = d.username.isEmpty ? d.host : "\(d.username)@\(d.host)" } }
                if let d = device {
                    LabeledContent("Over the connection") {
                        Text(d.proto == .vnc ? "Not available with VNC. Use SSH below." : d.sharedFolder.isEmpty ? "Choose a shared folder in the inspector, then reconnect." : "The folder “\(URL(fileURLWithPath: d.sharedFolder).lastPathComponent)” appears as a drive named “Mac”.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                TextField("SSH address", text: $address, prompt: Text("user@host"))
                LabeledContent("Files") {
                    HStack {
                        Text(files.isEmpty ? "None" : files.map(\.lastPathComponent).joined(separator: ", ")).foregroundStyle(.secondary).lineLimit(2)
                        Button("Choose…") {
                            let p = NSOpenPanel()
                            (p.allowsMultipleSelection, p.canChooseDirectories) = (true, true)
                            if p.runModal() == .OK { files = p.urls }
                        }
                    }
                }
                TextField("Remote folder", text: $folder, prompt: Text("Home folder"))
                HStack {
                    if job.running { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Send") { job.run("/usr/bin/scp", ["-r", "--"] + files.map(\.path) + ["\(address):\(folder)"], timeout: 3600) }
                        .buttonStyle(.borderedProminent).disabled(job.running || files.isEmpty || !SSHTunnel.isValidDestination(address))
                }
            } header: { Text("Send with SSH") } footer: { Text(sshNote).font(.caption).foregroundStyle(.secondary) }
            if !job.output.isEmpty { Section("Result") { Text(job.output).font(.system(.callout, design: .monospaced)).textSelection(.enabled) } }
        }
        .formStyle(.grouped).navigationTitle("File Transfer")
        .dropDestination(for: URL.self) { urls, _ in files = urls.filter(\.isFileURL); return !files.isEmpty }
    }
}
