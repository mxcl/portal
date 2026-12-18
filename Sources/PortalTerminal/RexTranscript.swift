#if os(macOS)
import Foundation

/// Rex returns a rendered screen, so OSC 133 is already gone. Use session-specific
/// printable records on the Rex side and restore OSC before Portal parses the text.
struct RexTranscript {
    private let prefix: String
    private let records: NSRegularExpression
    private var previous = ""
    private var alternate = false
    private var initialized = false

    init(id: String) {
        prefix = "~RP" + id.replacingOccurrences(of: "-", with: "") + ":"
        records = try! NSRegularExpression(pattern: "(?:^|\\r?\\n)(?:\\x1b\\[[0-9;:]*m)*" +
            NSRegularExpression.escapedPattern(for: prefix) + "([RCPID];[A-Za-z0-9+/=\\-]*)~(?:\\x1b\\[[0-9;:]*m)*")
    }

    func envelope(_ script: String) -> String {
        var text = script
        for format in ["R;", "R;%s", "C;%s", "P;%s", "I;%s", "D;%s"] {
            text = text.replacingOccurrences(of: "printf '\\033]133;\(format)\\a'",
                                             with: "printf '\\033[0m\\n\(prefix)\(format)~\\n'")
        }
        return text
    }

    mutating func update(_ screen: String, isAlternate: Bool) -> String {
        if isAlternate {
            let enter = alternate ? "" : "\u{1b}[?1049h"
            alternate = true
            return enter + "\u{1b}[2J\u{1b}[H" + screen
        }
        var delta = alternate ? "\u{1b}[?1049l" : ""
        alternate = false
        let range = NSRange(screen.startIndex..., in: screen)
        var text = records.stringByReplacingMatches(in: screen, range: range, withTemplate: "\u{1b}]133;$1\u{7}")
        if let start = text.range(of: "\u{1b}]133;R;") ?? text.range(of: "\u{1b}]133;C;") {
            text = String(text[start.lowerBound...])
        } else if !initialized { return delta }
        initialized = true
        text = text.replacingOccurrences(of: "\u{7}\r\n", with: "\u{7}")
        if text.utf8.starts(with: previous.utf8) {
            delta += String(decoding: text.utf8.dropFirst(previous.utf8.count), as: UTF8.self)
        } else {
            // Rex can replace a progress line in place, or trim the oldest scrollback.
            let old = previous as NSString
            let common = old.commonPrefix(with: text, options: .literal)
            let line = common.lastIndex(of: "\n").map { common.index(after: $0) } ?? common.startIndex
            let boundary = common.range(of: "\u{7}", options: .backwards)?.upperBound ?? common.startIndex
            let offset = common[..<max(line, boundary)].utf8.count
            delta += "\r\u{1b}[2K" + String(decoding: text.utf8.dropFirst(offset), as: UTF8.self)
        }
        previous = text
        return delta
    }
}
#endif
