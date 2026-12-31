import SwiftUI
import XRDKit

/// The controls for SessionOptions, shared by the inspector and the profile editor.
/// `proto` nil shows both protocols, each under its own heading.
struct DisplayOptions: View {
    @Binding var options: SessionOptions
    let proto: RemoteProtocol?
    var body: some View {
        Section("Picture") {
            Picker("Quality", selection: $options.quality) { ForEach(Quality.allCases) { Text($0.title).tag($0) } }
            Picker("Scaling", selection: $options.scaling) { ForEach(ScalingMode.choices, id: \.self) { Text($0.title).tag($0) } }
            Picker("Color depth", selection: $options.colorDepth) {
                Text("Full (24-bit color)").tag(32)
                Text("16-bit").tag(16)
            }
        }
        Section {
            if proto != .vnc {
                Picker(proto == nil ? "RDP resolution" : "Remote resolution", selection: $options.rdp.resolution) {
                    ForEach([.matchWindow] + ResolutionMode.presets, id: \.self) { Text($0.title).tag($0) }
                }
            }
            if proto != .rdp {
                Picker(proto == nil ? "VNC resolution" : "Remote resolution", selection: $options.vnc.resolution) {
                    ForEach([.server, .matchWindow] + ResolutionMode.presets, id: \.self) { Text($0.title).tag($0) }
                }
            }
            Toggle("Use Retina resolution", isOn: $options.retina)
        } header: { Text("Resolution") } footer: {
            Text("Scaling changes only the picture on this Mac. Resolution changes the desktop of the remote computer\(proto == .rdp ? "." : ", if a VNC server allows it.")")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct InputOptions: View {
    @Binding var options: SessionOptions
    let proto: RemoteProtocol?
    var body: some View {
        Section {
            Picker("Clipboard", selection: $options.clipboard) { ForEach(ClipboardMode.allCases) { Text($0.title).tag($0) } }
        } footer: { Text("Text only, up to 8 MB. XRD never logs or keeps what you copy.").font(.caption).foregroundStyle(.secondary) }
        Section {
            Picker("⌘ key sends", selection: $options.commandKey) { ForEach(CommandKeyMode.allCases) { Text($0.title).tag($0) } }
            if proto != .vnc { Toggle(proto == nil ? "RDP: type with this Mac's keyboard layout" : "Type with this Mac's keyboard layout", isOn: $options.rdp.unicodeKeyboard) }
        } header: { Text("Keyboard") } footer: {
            Text("Macs always get ⌘ as ⌘. \(proto == .vnc ? "" : "Use the Mac's layout if the remote computer has another one and types wrong characters.")")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct PerformanceOptions: View {
    @Binding var options: SessionOptions
    let proto: RemoteProtocol?
    var body: some View {
        if proto != .rdp {
            Section {
                Toggle("Adaptive quality", isOn: $options.adaptive).disabled(!options.vnc.encoding.allowsQuality)
                Picker("Encoding", selection: $options.vnc.encoding) { ForEach(VNCEncoding.allCases) { Text($0.title).tag($0) } }
            } header: { Text(proto == nil ? "VNC" : "Network") } footer: {
                Text("Lowers the picture quality while the connection is slow and raises it again, up to the quality you chose. Works with the Automatic and Tight encodings.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if proto == .vnc { Section { LabeledContent("Audio") { Text("Not available with VNC").foregroundStyle(.secondary) } } }
        }
        if proto != .vnc {
            Section {
                Toggle("Hardware video decoding (H.264)", isOn: $options.rdp.hardwareVideo).disabled(options.colorDepth != 32)
                Toggle("Play remote audio on this Mac", isOn: $options.rdp.audio)
                LabeledContent("Adaptive quality") { Text("Done by the RDP server").foregroundStyle(.secondary) }
            } header: { Text(proto == nil ? "RDP" : "Network") } footer: {
                Text("H.264 is used only if the remote computer offers it, and needs full color. Without it XRD decodes on the processor.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
