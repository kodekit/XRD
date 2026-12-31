import SwiftUI
import XRDKit

@main
struct XRDApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = AppModel.shared

    var body: some Scene {
        Window("XRD", id: "main") {
            MainView().environment(model)
        }
        .defaultSize(width: 1180, height: 720)
        .windowToolbarStyle(.unified)
        .commands { XRDCommands(model: model) }

        Settings { SettingsView().environment(model) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) { AppModel.shared.launched() }
    func applicationWillTerminate(_ n: Notification) {
        AppModel.shared.disconnectAll()
        AppModel.shared.saveNow()
    }
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
}

struct XRDCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    private var active: SessionController? { model.sessions.first { $0.view.window?.isKeyWindow == true } }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Connection…") { openWindow(id: "main"); model.newDevice() }.keyboardShortcut("n")
            Button("Quick Connect…") { openWindow(id: "main"); model.sheet = .quickConnect }.keyboardShortcut("k")
            Divider()
            Button("Import…") { model.importLibrary() }
            Button("Export…") { model.exportLibrary() }
        }
        CommandMenu("Session") {
            // Control-Option-Command shortcuts work even while the remote computer gets every other key.
            Button("Full Screen") { active?.toggleFullScreen() }.keyboardShortcut("f", modifiers: [.control, .option, .command])
            Button("Fit to Window") { active?.scaling = .fit }.keyboardShortcut("0", modifiers: [.control, .option, .command])
            Button("Native Size") { active?.scaling = .native }.keyboardShortcut("1", modifiers: [.control, .option, .command])
            Divider()
            Button("Send Mac Shortcuts to Remote On/Off") { active?.captureKeys.toggle() }.keyboardShortcut("k", modifiers: [.control, .option, .command])
            Button("Pause or Resume Clipboard") { active?.clipboardPaused.toggle() }.keyboardShortcut("c", modifiers: [.control, .option, .command])
            Button("Send Ctrl-Alt-Delete") { active?.sendCtrlAltDelete() }.keyboardShortcut(.delete, modifiers: [.control, .option, .command])
            Divider()
            Button("Reconnect") { active?.reconnect() }.keyboardShortcut("r", modifiers: [.control, .option, .command])
            Button("Disconnect") { active?.close() }.keyboardShortcut("w", modifiers: [.control, .option, .command])
        }
    }
}
