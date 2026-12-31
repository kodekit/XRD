// Runs inside the remote Mac session and writes down what arrives there, for screensharing.sh.
// Keys go to /tmp/witness-keys, the clipboard to /tmp/witness-clip. Text in /tmp/witness-put is copied to the clipboard.
import AppKit

func write(_ text: String, _ path: String) { try? text.write(toFile: path, atomically: false, encoding: .utf8); chmod(path, 0o644) }
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let window = NSWindow(contentRect: NSRect(x: 300, y: 300, width: 900, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
let label = NSTextField(wrappingLabelWithString: "Waiting")
label.font = .monospacedSystemFont(ofSize: 20, weight: .regular)
window.title = "Witness"
window.contentView = label
window.level = .floating
var keys = "", count = -1
NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .leftMouseDown]) { e in
    if e.type == .leftMouseDown {
        keys += "<click>"
    } else if e.type == .flagsChanged {
        if e.modifierFlags.contains(.option) { keys += "<option down>" }
    } else {
        let names: [(NSEvent.ModifierFlags, String)] = [(.command, "command-"), (.option, "option-"), (.control, "control-")]
        let held = names.filter { e.modifierFlags.contains($0.0) }.map(\.1).joined()
        keys += held.isEmpty ? (e.characters ?? "") : "<\(held)\(e.specialKey == .leftArrow ? "left" : e.charactersIgnoringModifiers ?? "")>"
    }
    write(keys, "/tmp/witness-keys")
    return nil
}
Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { _ in
    let board = NSPasteboard.general
    if let text = try? String(contentsOfFile: "/tmp/witness-put", encoding: .utf8), text != board.string(forType: .string), !text.isEmpty, count != -2 {
        board.clearContents(); board.setString(text, forType: .string); count = -2
    } else if count != -2, board.changeCount != count { count = board.changeCount; write(board.string(forType: .string) ?? "", "/tmp/witness-clip") }
    label.stringValue = "keys: \(keys)\nclipboard: \(board.string(forType: .string) ?? "")"
    if !app.isActive { app.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil) }
}
write("", "/tmp/witness-keys")
app.run()
