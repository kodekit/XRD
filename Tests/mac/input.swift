// Posts real mouse and keyboard events for the screenshot test:
// input click X Y | dclick X Y | move X Y | type TEXT | key CODE [cmd,ctrl,alt,shift] | windows PROCESS
import AppKit
let a = CommandLine.arguments
func mouse(_ t: CGEventType, _ p: CGPoint, _ n: Int64 = 1) {
    let e = CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left)!
    e.setIntegerValueField(.mouseEventClickState, value: n)
    e.post(tap: .cghidEventTap)
    usleep(40_000)
}
func key(_ code: CGKeyCode, _ down: Bool, _ flags: CGEventFlags) {
    let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
    e.flags = flags
    e.post(tap: .cghidEventTap)
    usleep(20_000)
}
func point() -> CGPoint { CGPoint(x: Double(a[2])!, y: Double(a[3])!) }
switch a[1] {
case "move": mouse(.mouseMoved, point())
case "click": mouse(.mouseMoved, point()); mouse(.leftMouseDown, point()); mouse(.leftMouseUp, point())
case "dclick": mouse(.mouseMoved, point()); for n in [1, 2] as [Int64] { mouse(.leftMouseDown, point(), n); mouse(.leftMouseUp, point(), n) }
case "type":
    let codes: [Character: CGKeyCode] = ["a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "-": 27, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "/": 44, "n": 45, "m": 46, ".": 47, " ": 49, "\n": 36, ">": 47]
    for c in a[2] {
        let shift = c == ">"
        if shift { key(56, true, [.maskShift, CGEventFlags(rawValue: 2)]) }
        for down in [true, false] { key(codes[c]!, down, shift ? [.maskShift, CGEventFlags(rawValue: 2)] : []) }
        if shift { key(56, false, []) }
    }
case "key":
    let m = a.count > 3 ? a[3] : ""
    var f: CGEventFlags = []
    for (name, flag) in [("cmd", CGEventFlags.maskCommand), ("ctrl", .maskControl), ("alt", .maskAlternate), ("shift", .maskShift)] where m.contains(name) { f.insert(flag) }
    for down in [true, false] { key(CGKeyCode(a[2])!, down, f) }
case "windows":
    for w in CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]] where w["kCGWindowOwnerName"] as? String == a[2] && w["kCGWindowLayer"] as? Int == 0 {
        print(w["kCGWindowNumber"]!, w["kCGWindowName"] ?? "", w["kCGWindowBounds"]!)
    }
default: exit(2)
}
