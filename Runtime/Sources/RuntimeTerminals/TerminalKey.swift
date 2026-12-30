import Foundation

/// The keys an agent can press by name.
enum TerminalKey {
    static let named = [
        "enter", "tab", "shift+tab", "escape", "space", "backspace", "delete", "up", "down", "left", "right",
        "home", "end", "pageup", "pagedown", "insert", "f1 to f12", "ctrl+<letter>", "alt+<character>",
    ]

    /// Full-screen programs can switch the arrow keys to application mode.
    static func bytes(_ name: String, application: Bool) -> [UInt8]? {
        let key = name.lowercased().replacingOccurrences(of: "-", with: "+")
        func cursor(_ final: String) -> [UInt8] { Array("\u{1b}\(application ? "O" : "[")\(final)".utf8) }
        switch key {
        case "enter", "return": return [13]
        case "tab": return [9]
        case "shift+tab", "backtab": return Array("\u{1b}[Z".utf8)
        case "escape", "esc": return [27]
        case "space": return [32]
        case "backspace": return [127]
        case "up": return cursor("A")
        case "down": return cursor("B")
        case "right": return cursor("C")
        case "left": return cursor("D")
        case "home": return cursor("H")
        case "end": return cursor("F")
        case "insert": return Array("\u{1b}[2~".utf8)
        case "delete": return Array("\u{1b}[3~".utf8)
        case "pageup", "page up": return Array("\u{1b}[5~".utf8)
        case "pagedown", "page down": return Array("\u{1b}[6~".utf8)
        case "ctrl+space": return [0]
        default: break
        }
        if let index = ["f1", "f2", "f3", "f4"].firstIndex(of: key) {
            return Array("\u{1b}O".utf8) + [UInt8(80 + index)]
        }
        if let code = ["f5": 15, "f6": 17, "f7": 18, "f8": 19, "f9": 20, "f10": 21, "f11": 23, "f12": 24][key] {
            return Array("\u{1b}[\(code)~".utf8)
        }
        if key.hasPrefix("ctrl+"), key.utf8.count == 6, let letter = key.utf8.last,
            (97...122).contains(letter) || (91...95).contains(letter)
        {
            return [letter & 0x1f]
        }
        if key.hasPrefix("alt+"), let character = name.last, name.count == 5 {
            return [27] + Array(String(character).utf8)
        }
        return nil
    }
}
