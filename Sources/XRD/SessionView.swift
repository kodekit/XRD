import SwiftUI
import XRDKit

private struct RemoteViewHost: NSViewRepresentable {
    let view: RemoteView
    func makeNSView(context: Context) -> RemoteView { view }
    func updateNSView(_ v: RemoteView, context: Context) {}
}

struct SessionView: View {
    @Bindable var controller: SessionController

    var body: some View {
        RemoteViewHost(view: controller.view)
            .background(.black)
            .overlay { overlay }
            .overlay(alignment: .bottom) {
                if let n = controller.notice {
                    Text(n).padding(.horizontal, 14).padding(.vertical, 8).background(.regularMaterial, in: .rect(cornerRadius: 10)).padding(16)
                }
            }
            .toolbar { toolbar }
            .sheet(isPresented: $controller.askCredentials) { CredentialsSheet(controller: controller) }
            .sheet(isPresented: Binding(get: { controller.trust != nil }, set: { if !$0 { controller.answerTrust(false, remember: false) } })) {
                if let t = controller.trust { TrustSheet(controller: controller, trust: t) }
            }
    }

    @ViewBuilder private var overlay: some View {
        switch controller.phase {
        case .connected: EmptyView()
        case .connecting: panel { ProgressView(); Text("Connecting to \(controller.device.displayName)…"); Button("Cancel") { controller.disconnect() } }
        case .reconnecting(let n):
            panel {
                ProgressView()
                Text("The connection was lost. Trying again (\(n) of \(AppModel.shared.library.settings.reconnectAttempts))…")
                Button("Stop") { controller.disconnect() }
            }
        case .idle:
            panel { Text("Not connected"); Button("Connect") { controller.connect() }.buttonStyle(.borderedProminent) }
        case .failed(let e):
            panel {
                Image(systemName: "exclamationmark.triangle").font(.title)
                Text(e.message).multilineTextAlignment(.center).textSelection(.enabled)
                HStack {
                    Button("Close") { controller.close() }
                    Button("Try Again") { controller.connect() }.buttonStyle(.borderedProminent)
                }
            }
        }
    }
    private func panel<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(spacing: 12, content: content).padding(24).frame(maxWidth: 420).background(.regularMaterial, in: .rect(cornerRadius: 16))
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                Picker("Scaling", selection: $controller.scaling) { ForEach(ScalingMode.choices, id: \.self) { Text($0.title).tag($0) } }.pickerStyle(.inline)
                Divider()
                Menu("Remote Resolution") {
                    if case .unavailable(let why) = controller.resize { Text(why) } else {
                        Picker("Resolution", selection: Binding(get: { controller.options[resolution: controller.device.proto] }, set: { controller.setResolution($0) })) {
                            ForEach((controller.device.proto == .vnc ? [.server] : []) + [.matchWindow] + ResolutionMode.presets, id: \.self) { Text($0.title).tag($0) }
                        }.pickerStyle(.inline)
                    }
                }
                Menu("Screen") {
                    if controller.screens.count > 1 {
                        Picker("Screen", selection: Binding(get: { controller.selectedScreen }, set: { controller.selectedScreen = $0; controller.view.remoteSizeChanged() })) {
                            Text("All Screens").tag(UInt32?.none)
                            ForEach(Array(controller.screens.enumerated()), id: \.element.id) { i, s in Text("Screen \(i + 1) (\(s.rect.width) × \(s.rect.height))").tag(Optional(s.id)) }
                        }.pickerStyle(.inline)
                    } else {
                        Text(controller.device.proto == .rdp ? "XRD opens RDP sessions with one screen." : "The server reports one screen.")
                    }
                }
            } label: { Label("Display", systemImage: "rectangle.arrowtriangle.2.inward") }
                .help("Scaling and resolution").accessibilityLabel("Display")

            Menu {
                Picker("Quality", selection: Binding(get: { controller.options.quality }, set: { controller.setQuality($0) })) { ForEach(Quality.allCases) { Text($0.title).tag($0) } }.pickerStyle(.inline)
                Divider()
                if controller.device.proto == .vnc {
                    Toggle("Adaptive", isOn: Binding(get: { controller.options.adaptive }, set: { controller.setAdaptive($0) })).disabled(!controller.options.vnc.encoding.allowsQuality)
                    if controller.adaptiveIsActive { Text("Now using \(controller.level.title)") }
                } else {
                    Text("Changing the quality reconnects. The RDP server adapts to the network by itself.")
                }
            } label: { Label("Quality: \(controller.level.title)", systemImage: "dial.medium") }
                .help("Picture quality").accessibilityLabel("Quality: \(controller.level.title)")

            Menu {
                Toggle("Pause", isOn: $controller.clipboardPaused).disabled(controller.options.clipboard == .off)
                Picker("Direction", selection: Binding(get: { controller.options.clipboard }, set: { controller.setClipboardMode($0) })) { ForEach(ClipboardMode.allCases) { Text($0.title).tag($0) } }.pickerStyle(.inline)
                Divider()
                Text(controller.clipboardState.text)
                if controller.clipboardState == .needsPermission {
                    Button("Open System Settings") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension")!) }
                }
            } label: { Label("Clipboard", systemImage: controller.clipboardState == .active ? "doc.on.clipboard.fill" : "doc.on.clipboard") }
                .help(controller.clipboardState.text).accessibilityLabel("Clipboard")

            Menu {
                Toggle("Send Mac Shortcuts to Remote", isOn: $controller.captureKeys)
                Button("Send Ctrl-Alt-Delete") { controller.sendCtrlAltDelete() }
                Divider()
                Text("⌃⌥⌘K switches this from the keyboard. macOS keeps ⌘Tab and ⌘Space for itself.")
            } label: { Label("Keyboard", systemImage: controller.captureKeys ? "keyboard.fill" : "keyboard") }
                .help("Keyboard").accessibilityLabel("Keyboard")

            Button { controller.toggleFullScreen() } label: { Label("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") }.help("Full screen (⌃⌥⌘F)").accessibilityLabel("Full Screen")
            Button { controller.reconnect() } label: { Label("Reconnect", systemImage: "arrow.clockwise") }.help("Reconnect").accessibilityLabel("Reconnect")
            Button { controller.showInfo.toggle() } label: { Label("Session Information", systemImage: "info.circle") }
                .help("Session information").accessibilityLabel("Session Information")
                .popover(isPresented: $controller.showInfo) { SessionInfo(controller: controller) }
        }
        ToolbarItem(placement: .status) { StatusText(controller: controller) }
    }
}

private struct StatusText: View {
    let controller: SessionController
    var body: some View {
        if controller.phase == .connected {
            let latency = controller.stats.latency.map { "\(Int($0.rounded())) ms" }
            HStack(spacing: 8) {
                Image(systemName: controller.isEncrypted ? "lock.fill" : "lock.open").foregroundStyle(controller.isEncrypted ? Color.secondary : Color.orange)
                    .accessibilityLabel(controller.isEncrypted ? "Encrypted" : "Not encrypted").help(controller.securityText)
                Text([controller.device.proto.title, "\(Int(controller.remoteSize.width)) × \(Int(controller.remoteSize.height))", latency].compactMap { $0 }.joined(separator: " · ")).monospacedDigit().help(controller.device.host)
            }.font(.callout).foregroundStyle(.secondary).padding(.horizontal, 8)
        }
    }
}

struct SessionInfo: View {
    let controller: SessionController
    var body: some View {
        let s = controller.stats
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 6) {
            row("Computer", "\(controller.device.proto.title) · \(controller.device.host):\(controller.device.port)")
            row("Server", controller.device.proto == .rdp ? "RDP" : s.server)
            row("Security", s.security.isEmpty ? "–" : s.security)
            row("Remote size", "\(Int(controller.remoteSize.width)) × \(Int(controller.remoteSize.height)), shown at \(controller.view.zoomPercent)%")
            row("Quality", controller.level.title + (controller.adaptiveIsActive ? " (adaptive, up to \(controller.options.quality.title))" : ""))
            row("Codec", s.codec.isEmpty ? "–" : s.codec)
            row("Video decoding", s.codec == "H.264" ? "VideoToolbox" : "Processor")
            row("Drawing", "Metal, \(RemoteView.gpuName)")
            row("Latency", s.latency.map { String(format: "%.0f ms", $0) } ?? "Not measured")
            row("Receiving", "\(ByteCountFormatter.string(fromByteCount: Int64(controller.throughput), countStyle: .file))/s, \(controller.frameRate) updates/s")
            row("Clipboard", controller.clipboardState.text)
            if controller.device.proto == .rdp { row("Engine", "FreeRDP \(RDPSession.backendVersion)") }
        }
        .padding(16).frame(width: 420)
    }
    private func row(_ a: String, _ b: String) -> some View {
        GridRow {
            Text(a).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(b).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}
