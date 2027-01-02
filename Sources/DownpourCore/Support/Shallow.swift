import Foundation

/// Apple's parsers call themselves for every level. A few thousand of them are enough to end the app, and every download with it, so what a website sends is looked at first.
extension Data {
    private static let deepest = 100

    /// JSON that isn't nested too deeply.
    var isShallowJSON: Bool {
        var level = 0, isText = false, isEscaped = false
        for byte in self {
            // Only texts that take two or four bytes for every character have these. There, half a character can look like a quote.
            if byte == 0 { return false }
            if isEscaped { isEscaped = false; continue }
            switch byte {
            case UInt8(ascii: "\\"): isEscaped = isText
            case UInt8(ascii: "\""): isText.toggle()
            case UInt8(ascii: "["), UInt8(ascii: "{"): if !isText { level += 1 }
            case UInt8(ascii: "]"), UInt8(ascii: "}"): if !isText { level -= 1 }
            default: break
            }
            if level > Self.deepest { return false }
        }
        return true
    }

    /// XML that isn't nested too deeply, and defines nothing of its own. Definitions can repeat each other until the memory is full.
    var isShallowXML: Bool {
        let b = [UInt8](self), all = Data(b), open = UInt8(ascii: "<"), close = UInt8(ascii: ">")
        // In other alphabets, a tag can look like harmless text.
        guard !b.contains(0), b.first(where: { $0 > 32 && ![0xEF, 0xBB, 0xBF].contains($0) }) == open else { return false }
        let top = String(decoding: b.prefix { $0 != close }, as: UTF8.self).lowercased(), known = #"^\s*=\s*["'](utf-?8|(us-)?ascii|iso-8859-\d+|windows-125\d)["']"#
        if top.contains("<?xml"), !top.components(separatedBy: "encoding").dropFirst().allSatisfy({ $0.range(of: known, options: .regularExpression) != nil }) { return false }
        func after(_ mark: String, _ from: Int) -> Int? { from > b.count ? nil : all.range(of: Data(mark.utf8), in: from..<b.count)?.upperBound }
        var i = 0, level = 0
        while let start = b[i...].firstIndex(of: open) {
            let rest = b[start...], end: Int?
            switch start + 1 < b.count ? b[start + 1] : 0 {
            case UInt8(ascii: "!"):
                if rest.starts(with: "<!--".utf8) { end = after("-->", start + 4) } else if rest.starts(with: "<![CDATA[".utf8) { end = after("]]>", start + 9) } else { return false }
            case UInt8(ascii: "?"): end = after("?>", start + 2)
            case UInt8(ascii: "/"): (level, end) = (level - 1, after(">", start + 2))
            default:
                // What is between quotes can look like the end of the tag.
                var at = start + 1, quote: UInt8?
                while at < b.count, quote != nil || b[at] != close {
                    if b[at] == quote { quote = nil } else if quote == nil, b[at] == UInt8(ascii: "\"") || b[at] == UInt8(ascii: "'") { quote = b[at] }
                    at += 1
                }
                if at < b.count, b[at - 1] != UInt8(ascii: "/") { level += 1 }
                end = at < b.count ? at + 1 : nil
            }
            guard let end, level <= Self.deepest else { return false }
            i = end
        }
        return true
    }
}
