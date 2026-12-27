import Foundation

/// Finds the addresses in web pages and style sheets, and remembers where each one is written, so that a
/// saved copy can point to its neighbours instead.
enum PageScan {
    enum Kind: Equatable, Sendable { case link, frame, picture, media, style, script, other }

    struct Reference: Equatable, Sendable {
        var url: URL
        var kind: Kind
        var text: String?
        /// The address as written, in bytes of the page's UTF-8 text.
        var place: Range<Int>
        /// Part of the page's own looks, like its icon. Not something to list as a find.
        var isMinor = false
        /// The best version of this picture, when the page offers it in several sizes.
        var instead: URL?
        /// The part of the page that a link leads to.
        var fragment: String?
    }

    struct Page: Sendable {
        var title: String?
        var references: [Reference] = []
        /// What has to go when a copy is read from disk: "base" addresses, and checks that only work online.
        var obstacles: [Range<Int>] = []
    }

    // MARK: Pages

    static func html(_ text: String, at address: URL) -> Page {
        let b = Array(text.utf8)
        var page = Page(), base = address
        var i = 0
        /// The link whose text is being read, and that text.
        var openLink: Int?, words: [UInt8] = []

        while i < b.count {
            guard b[i] == UInt8(ascii: "<") else {
                if openLink != nil, words.count < 400 { words.append(b[i]) }
                i += 1
                continue
            }
            if starts(b, i, "<!--") { i = find(b, "-->", from: i + 4).map { $0 + 3 } ?? b.count; continue }
            if i + 1 < b.count, b[i + 1] == UInt8(ascii: "/") {
                if starts(b, i, "</a"), i + 3 >= b.count || !isLetter(b[i + 3]), let open = openLink { page.references[open].text = tidy(words); openLink = nil }
                i = (find(b, ">", from: i) ?? b.count - 1) + 1
                continue
            }
            guard i + 1 < b.count, isLetter(b[i + 1]) else { i += 1; continue }

            var end = i + 1
            while end < b.count, isLetter(b[end]) || isDigit(b[end]) || b[end] == UInt8(ascii: "-") { end += 1 }
            let tag = String(decoding: b[(i + 1)..<end], as: UTF8.self).lowercased()
            let (attributes, obstacles, after) = attributes(b, from: end)
            i = after
            page.obstacles += obstacles

            func value(_ name: String) -> String? { attributes[name].map { decode(b[$0]) } }
            @discardableResult func add(_ name: String, _ kind: Kind, isMinor: Bool = false) -> URL? {
                guard let place = attributes[name] else { return nil }
                let written = decode(b[place])
                guard let url = resolve(written, base) else { return nil }
                page.references.append(Reference(url: url, kind: kind, text: value("title") ?? value("alt") ?? value("aria-label"), place: place, isMinor: isMinor,
                                                 fragment: written.firstIndex(of: "#").map { String(written[written.index(after: $0)...]) }))
                return url
            }
            /// Returns the largest.
            func addSet(_ name: String) -> URL? {
                guard let place = attributes[name] else { return nil }
                var best: (url: URL, size: Double)?
                for o in srcset(b, place) {
                    guard let url = resolve(decode(b[o.place]), base) else { continue }
                    page.references.append(Reference(url: url, kind: .picture, text: value("alt"), place: o.place))
                    if o.size > best?.size ?? -1 { best = (url, o.size) }
                }
                return best?.url
            }
            let before = page.references.count
            func prefer(_ best: URL?) {
                guard let best else { return }
                for i in before..<page.references.count where page.references[i].url != best { page.references[i].instead = best }
            }

            switch tag {
            case "base":
                if let href = value("href"), let url = URL(string: href, relativeTo: address)?.absoluteURL { base = url }
                if let place = attributes["href"] { page.obstacles.append(place) }
            case "a", "area":
                add("href", .link)
                if tag == "a", page.references.count > before { openLink = before; words = [] }
            case "img":
                // Where there are several sizes, the plain address is the smallest, or an empty stand-in.
                var best: URL?
                for name in ["srcset", "data-srcset"] { best = addSet(name) ?? best }
                for name in ["data-original", "data-lazy-src", "data-src"] { let url = add(name, .picture); best = best ?? url }
                add("src", .picture)
                prefer(best)
            case "source": add("src", .media); prefer(addSet("srcset"))
            case "video": add("src", .media); add("poster", .picture)
            case "audio", "embed", "track": add("src", .media)
            case "object": add("data", .media)
            case "iframe", "frame": add("src", .frame)
            case "input": if value("type")?.lowercased() == "image" { add("src", .picture) }
            case "body", "table", "td": add("background", .picture)
            case "link":
                let rel = value("rel")?.lowercased() ?? ""
                if rel.contains("stylesheet") { add("href", .style) } else if rel.contains("icon") { add("href", .picture, isMinor: true) }
                else if ["next", "prev"].contains(rel) { add("href", .link) }
            case "meta":
                let name = (value("property") ?? value("name") ?? "").lowercased()
                if ["og:image", "og:image:url", "twitter:image"].contains(name) { add("content", .picture) }
                else if ["og:video", "og:video:url", "og:audio"].contains(name) { add("content", .media) }
            default: break
            }
            if let style = attributes["style"] { page.references += css(b, in: style, base) }

            // The contents of these aren't markup.
            if ["script", "style", "title", "textarea"].contains(tag) {
                let stop = findTag(b, "</" + tag, from: i) ?? b.count
                if tag == "title", page.title == nil { page.title = tidy(Array(b[i..<stop])) }
                if tag == "style" { page.references += css(b, in: i..<stop, base) }
                if tag == "script" {
                    add("src", .script)
                    page.references += mentions(b, in: i..<stop)
                }
                i = stop
            }
        }
        return page
    }

    private static func attributes(_ b: [UInt8], from start: Int) -> ([String: Range<Int>], [Range<Int>], Int) {
        var result: [String: Range<Int>] = [:], obstacles: [Range<Int>] = [], i = start
        while i < b.count, b[i] != UInt8(ascii: ">") {
            if isSpace(b[i]) || b[i] == UInt8(ascii: "/") { i += 1; continue }
            let nameStart = i
            while i < b.count, !isSpace(b[i]), b[i] != UInt8(ascii: "="), b[i] != UInt8(ascii: ">"), b[i] != UInt8(ascii: "/") { i += 1 }
            if i == nameStart { i += 1; continue } // a stray "="
            let name = String(decoding: b[nameStart..<i], as: UTF8.self).lowercased()
            var j = i
            while j < b.count, isSpace(b[j]) { j += 1 }
            let isObstacle = name == "integrity" || name == "crossorigin"
            guard j < b.count, b[j] == UInt8(ascii: "=") else { if isObstacle { obstacles.append(nameStart..<i) }; continue }
            i = j + 1
            while i < b.count, isSpace(b[i]) { i += 1 }
            guard i < b.count else { break }
            var place = i..<i
            if b[i] == UInt8(ascii: "\"") || b[i] == UInt8(ascii: "'") {
                let quote = b[i], first = i + 1
                i = first
                while i < b.count, b[i] != quote { i += 1 }
                place = first..<i
                i = min(b.count, i + 1)
            } else {
                while i < b.count, !isSpace(b[i]), b[i] != UInt8(ascii: ">") { i += 1 }
                place = place.lowerBound..<i
            }
            // Browsers use the first when an attribute is repeated.
            if result[name] == nil { result[name] = trim(b, place) }
            if isObstacle { obstacles.append(nameStart..<i) }
        }
        return (result, obstacles, min(b.count, i + 1))
    }

    /// "small.jpg 480w, large.jpg 1200w". Addresses can contain commas, but not at the end.
    private static func srcset(_ b: [UInt8], _ place: Range<Int>) -> [(place: Range<Int>, size: Double)] {
        var result: [(Range<Int>, Double)] = [], i = place.lowerBound
        while i < place.upperBound {
            while i < place.upperBound, isSpace(b[i]) || b[i] == UInt8(ascii: ",") { i += 1 }
            let start = i
            while i < place.upperBound, !isSpace(b[i]) { i += 1 }
            var end = i
            guard end > start else { break }
            if b[end - 1] == UInt8(ascii: ",") {
                while end > start, b[end - 1] == UInt8(ascii: ",") { end -= 1 }
                result.append((start..<end, 1))
                continue
            }
            let sizeStart = i
            while i < place.upperBound, b[i] != UInt8(ascii: ",") { i += 1 }
            let size = String(decoding: b[sizeStart..<i], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            result.append((start..<end, Double(size.dropLast()) ?? 1))
        }
        return result
    }

    /// Addresses of files that a script only mentions, as many galleries and players do. Read by hand and once
    /// through: a regular expression for this takes for ever on some addresses.
    private static func mentions(_ b: [UInt8], in place: Range<Int>) -> [Reference] {
        var result: [Reference] = [], i = place.lowerBound
        while i < place.upperBound, result.count < 500 {
            guard starts(b, i, "http") else { i += 1; continue }
            var text: [UInt8] = [], j = i
            scan: while j < place.upperBound, text.count < 2000 {
                switch b[j] {
                case UInt8(ascii: "\""), UInt8(ascii: "'"), UInt8(ascii: "`"), UInt8(ascii: "<"), UInt8(ascii: ">"): break scan
                case UInt8(ascii: "\\"): // "https:\/\/example.com\/a.mp4?x=1\u0026y=2"
                    if j + 1 < place.upperBound, b[j + 1] == UInt8(ascii: "/") { text.append(b[j + 1]); j += 2 }
                    else if starts(b, j + 1, "u0026") { text.append(UInt8(ascii: "&")); j += 6 }
                    else { break scan }
                case let c where isSpace(c): break scan
                case let c: text.append(c); j += 1
                }
            }
            i = max(j, i + 4)
            guard let url = resolve(String(decoding: text, as: UTF8.self), URL(string: "https://example.com")!), String(decoding: text.prefix(8), as: UTF8.self).contains("://") else { continue }
            let ext = url.pathExtension.lowercased()
            guard (2...5).contains(ext.count), ext.allSatisfy({ $0.isLetter || $0.isNumber }), !["js", "css", "json", "html", "htm", "php"].contains(ext) else { continue }
            result.append(Reference(url: url, kind: .other, place: place.lowerBound..<place.lowerBound))
        }
        return result
    }

    // MARK: Style sheets

    static func css(_ text: String, at address: URL) -> [Reference] { let b = Array(text.utf8); return css(b, in: 0..<b.count, address) }

    private static func css(_ b: [UInt8], in area: Range<Int>, _ base: URL) -> [Reference] {
        var result: [Reference] = [], i = area.lowerBound
        func add(_ place: Range<Int>, _ kind: Kind) {
            let place = trim(b, place)
            let text = decode(b[place])
            if !text.hasPrefix("data:"), let url = resolve(text, base) { result.append(Reference(url: url, kind: kind, place: place)) }
        }
        while i < area.upperBound {
            if starts(b, i, "/*") { i = find(b, "*/", from: i + 2).map { $0 + 2 } ?? area.upperBound; continue }
            if starts(b, i, "@import") {
                var j = i + 7
                while j < area.upperBound, isSpace(b[j]) { j += 1 }
                if j < area.upperBound, b[j] == UInt8(ascii: "\"") || b[j] == UInt8(ascii: "'") {
                    let quote = b[j]; var end = j + 1
                    while end < area.upperBound, b[end] != quote { end += 1 }
                    add(j + 1..<end, .style)
                    i = end + 1
                    continue
                }
                if let place = argument(b, j, area.upperBound) { add(place, .style); i = place.upperBound + 1; continue }
            }
            if starts(b, i, "url(") {
                if let place = argument(b, i, area.upperBound) { add(place, .picture); i = place.upperBound + 1 } else { i += 4 }
                continue
            }
            i += 1
        }
        return result
    }

    /// What is between the brackets of "url(…)", without quotes. Pictures written out in full are longer than any
    /// address, and are skipped.
    private static func argument(_ b: [UInt8], _ i: Int, _ end: Int) -> Range<Int>? {
        guard starts(b, i, "url(") else { return nil }
        let limit = min(end, i + 4096)
        var start = i + 4
        while start < limit, isSpace(b[start]) { start += 1 }
        guard start < limit else { return nil }
        // In a "style" attribute, the quotes themselves can be written as "&quot;".
        for quote in ["&quot;", "&#34;", "&#39;", "&apos;"] as [StaticString] where starts(b, start, quote) {
            start += quote.utf8CodeUnitCount
            var close = start
            while close < limit, !starts(b, close, quote), b[close] != UInt8(ascii: ")") { close += 1 }
            return close < limit ? start..<close : nil
        }
        let quote = b[start], isQuoted = quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'")
        if isQuoted { start += 1 }
        var close = start
        while close < limit, b[close] != (isQuoted ? quote : UInt8(ascii: ")")) { close += 1 }
        return close < limit ? start..<close : nil
    }

    // MARK: Text

    /// Turns the bytes of a page into text, whatever character set it was written in.
    static func text(of data: Data, contentType: String?) -> String {
        var name = contentType.flatMap(charset)
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { name = "utf-8" }
        if name == nil { name = charset(String(decoding: data.prefix(2048), as: UTF8.self)) }
        if let name, name.lowercased() != "utf-8" {
            let code = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if code != kCFStringEncodingInvalidId, let s = String(data: data, encoding: .init(rawValue: CFStringConvertEncodingToNSStringEncoding(code))) { return s }
        }
        return String(data: data, encoding: .utf8) ?? (name == nil ? String(data: data, encoding: .windowsCP1252) : nil) ?? String(decoding: data, as: UTF8.self)
    }

    private static func charset(_ text: String) -> String? {
        guard let r = text.range(of: #"charset\s*=\s*["']?[\w-]+"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return text[r].split(whereSeparator: { "=\"' ".contains($0) }).last.map(String.init)
    }

    static func resolve(_ text: String, _ base: URL) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.hasPrefix("#"), let url = URL(string: text, relativeTo: base)?.absoluteURL, ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
        guard url.fragment != nil, var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return url }
        parts.fragment = nil
        return parts.url
    }

    private static let entities = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "ndash": "–", "mdash": "—", "hellip": "…", "copy": "©", "rsquo": "’", "lsquo": "‘", "rdquo": "”", "ldquo": "“"]

    static func decode(_ bytes: ArraySlice<UInt8>) -> String {
        let raw = String(decoding: bytes, as: UTF8.self)
        guard raw.contains("&") else { return raw }
        var out = "", rest = raw[...]
        while let amp = rest.firstIndex(of: "&") {
            out += rest[..<amp]
            rest = rest[amp...]
            guard let semi = rest.prefix(12).firstIndex(of: ";") else { out.append("&"); rest = rest.dropFirst(); continue }
            let name = rest[rest.index(after: amp)..<semi]
            var decoded = entities[String(name)]
            if name.hasPrefix("#") {
                let digits = name.dropFirst()
                let code = digits.lowercased().hasPrefix("x") ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
                decoded = code.flatMap(UnicodeScalar.init).map { String(Character($0)) }
            }
            if let decoded { out += decoded; rest = rest[rest.index(after: semi)...] } else { out.append("&"); rest = rest.dropFirst() }
        }
        return out + rest
    }

    private static func tidy(_ bytes: [UInt8]) -> String? {
        let s = decode(bytes[...]).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return s.isEmpty ? nil : String(s.prefix(200))
    }

    // MARK: Bytes

    private static func isLetter(_ c: UInt8) -> Bool { (c | 32) >= 97 && (c | 32) <= 122 }
    private static func isDigit(_ c: UInt8) -> Bool { c >= 48 && c <= 57 }
    private static func isSpace(_ c: UInt8) -> Bool { c == 32 || (c >= 9 && c <= 13) }

    /// Ignores the difference between capitals and small letters. `word` has to be lowercase.
    private static func starts(_ b: [UInt8], _ i: Int, _ word: StaticString) -> Bool {
        guard i + word.utf8CodeUnitCount <= b.count else { return false }
        for k in 0..<word.utf8CodeUnitCount {
            let c = b[i + k], w = word.utf8Start[k]
            if c != w && !(isLetter(c) && c | 32 == w) { return false }
        }
        return true
    }

    private static func find(_ b: [UInt8], _ word: StaticString, from start: Int) -> Int? {
        var i = max(0, start)
        while i + word.utf8CodeUnitCount <= b.count { if starts(b, i, word) { return i }; i += 1 }
        return nil
    }

    private static func findTag(_ b: [UInt8], _ tag: String, from start: Int) -> Int? {
        let word = Array(tag.utf8)
        var i = start
        while i + word.count <= b.count {
            if b[i] == word[0], (1..<word.count).allSatisfy({ b[i + $0] == word[$0] || (isLetter(b[i + $0]) && b[i + $0] | 32 == word[$0]) }) { return i }
            i += 1
        }
        return nil
    }

    private static func trim(_ b: [UInt8], _ r: Range<Int>) -> Range<Int> {
        var a = r.lowerBound, z = r.upperBound
        while a < z, isSpace(b[a]) { a += 1 }
        while z > a, isSpace(b[z - 1]) { z -= 1 }
        return a..<z
    }
}
