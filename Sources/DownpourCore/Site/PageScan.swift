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
        /// The name that the page wants a file to be saved under. Empty if it only says that this is a file.
        var name: String?
        /// What the page says it is, such as "video/mp4".
        var type: String?
        /// How large the page shows it, in pixels.
        var width: Int?
        var height: Int?
        /// How large the picture itself is, if the page says that.
        var full: Size?
        /// The same picture in another format or size, in a group from which browsers take one. A better one is there as well.
        var isAlternative = false
        /// A still from this video, or the small picture that stands for this link.
        var picture: URL?
        /// What the page says about a link besides its text. Often, all there is to see is the picture of a bin.
        var labels: [String] = []
        /// Whether the page wants to know first if somebody really means it.
        var asksFirst = false
    }

    struct Size: Equatable, Sendable { var width: Int; var height: Int }

    struct Page: Sendable {
        /// What the addresses on it are relative to.
        var base: URL?
        var title: String?
        var references: [Reference] = []
        /// What has to go when a copy is read from disk: "base" addresses, and checks that only work online.
        var obstacles: [Range<Int>] = []
        /// The title that the page has for other sites. It usually comes without the name of its own.
        var heading: String?
        /// Only of interest to a thorough search: players that load when they are needed, files that are fetched ahead of
        /// time, and the like. These have no place in the page.
        var extras: [Reference] = []
        /// News and podcasts.
        var feeds: [URL] = []
    }

    // MARK: Pages

    /// - Parameter most: of addresses. A copy of a page needs all of them, whatever happens. With a limit this is part of a
    ///   search, and ends early when nobody is waiting for it any more.
    static func html(_ text: String, at address: URL, most: Int = .max) -> Page { html(text, at: address, most, depth: 0) }

    private static func html(_ text: String, at address: URL, _ most: Int, depth: Int) -> Page {
        let b = Array(text.utf8)
        var page = Page(), base = address
        var i = 0
        /// The link whose text is being read, and that text. The page can be full of them, so those to other kinds of server
        /// are told apart by a number below zero.
        var openLink: Int?, words: [UInt8] = []
        /// Where a group of alternatives begins.
        var group: Int?
        /// The still of the player whose sources are being read.
        var still: URL?
        var tags = 0

        while i < b.count {
            guard b[i] == UInt8(ascii: "<") else {
                if openLink != nil, words.count < 400 { words.append(b[i]) }
                i += 1
                continue
            }
            if starts(b, i, "<!--") { i = find(b, "-->", from: i + 4).map { $0 + 3 } ?? b.count; continue }
            if i + 1 < b.count, b[i + 1] == UInt8(ascii: "/") {
                if starts(b, i, "</a"), i + 3 >= b.count || !isLetter(b[i + 3]), let open = openLink {
                    if open < 0 { page.extras[-1 - open].text = tidy(words) } else {
                        if let title = page.references[open].text { page.references[open].labels.append(title) }
                        page.references[open].text = tidy(words)
                    }
                    openLink = nil
                }
                if starts(b, i, "</picture"), let first = group { group = nil; choose(&page, from: first) }
                if starts(b, i, "</video") || starts(b, i, "</audio") { still = nil }
                i = (find(b, ">", from: i) ?? b.count - 1) + 1
                continue
            }
            guard i + 1 < b.count, isLetter(b[i + 1]) else { i += 1; continue }
            tags += 1
            if tags & 255 == 0, most < .max, Task.isCancelled { break }

            var end = i + 1
            while end < b.count, isLetter(b[end]) || isDigit(b[end]) || b[end] == UInt8(ascii: "-") { end += 1 }
            let tag = String(decoding: b[(i + 1)..<end], as: UTF8.self).lowercased()
            let (attributes, obstacles, after) = attributes(b, from: end)
            i = after
            page.obstacles += obstacles

            func value(_ name: String) -> String? { attributes[name].map { decode(b[$0]) } }
            /// For words and numbers, which can go on for megabytes. Nobody reads more than the beginning.
            func label(_ name: String) -> String? { attributes[name].map { decode(beginning(b, $0)) } }
            func pixels(_ name: String) -> Int? { label(name).flatMap { $0.contains("%") ? nil : Int($0.prefix { $0.isNumber }) } }
            @discardableResult func add(_ name: String, _ kind: Kind, isMinor: Bool = false) -> URL? {
                guard page.references.count < most, let place = attributes[name] else { return nil }
                let written = decode(b[place])
                guard let url = resolve(written, base) else { return nil }
                page.references.append(Reference(url: url, kind: kind, text: label("title") ?? label("alt") ?? label("aria-label"), place: place, isMinor: isMinor,
                                                 fragment: written.firstIndex(of: "#").map { String(written[written.index(after: $0)...]) }, name: kind == .link ? label("download") : nil,
                                                 type: label("type"), width: pixels("width"), height: pixels("height"), picture: kind == .media ? still : nil))
                return url
            }
            func extra(_ written: String?, _ kind: Kind, _ schemes: Set<String> = Border.web) {
                guard page.extras.count < most, let written, let url = resolve(written, base, schemes) else { return }
                page.extras.append(Reference(url: url, kind: kind, text: label("title"), place: 0..<0, type: label("type"), width: pixels("width"), height: pixels("height")))
            }
            func addStyle(_ area: Range<Int>) { page.references += css(b, in: area, base, most == .max ? most : most - page.references.count) }
            /// Returns the largest.
            func addSet(_ name: String) -> URL? {
                guard let place = attributes[name] else { return nil }
                var best: (url: URL, size: Double)?
                // Such a list has the widths. The height follows from the shape in which the page shows it.
                let text = label("alt"), shape = pixels("width").flatMap { w in pixels("height").flatMap { h in w > 0 && w < 100_000 && h < 100_000 ? Double(h) / Double(w) : nil } }
                for o in srcset(b, place) {
                    guard page.references.count < most, let url = resolve(decode(b[o.place]), base) else { continue }
                    let full = shape.flatMap { o.isWidth && o.size < 100_000 ? Size(width: Int(o.size), height: Int((o.size * $0).rounded())) : nil }
                    page.references.append(Reference(url: url, kind: .picture, text: text, place: o.place, full: full))
                    if o.size > best?.size ?? -1 { best = (url, o.size) }
                }
                return best?.url
            }
            let before = page.references.count
            func prefer(_ best: URL?) {
                guard let best else { return }
                for i in before..<page.references.count where page.references[i].url != best { page.references[i].instead = best }
            }

            if let open = openLink, open >= 0, tag != "a", page.references[open].labels.count < 5, let said = label("title") ?? label("aria-label") ?? label("alt") { page.references[open].labels.append(said) }
            switch tag {
            case "base":
                if let href = value("href"), let url = Links.url(href, relativeTo: address) { base = url }
                if let place = attributes["href"] { page.obstacles.append(place) }
            case "a", "area":
                let extras = page.extras.count
                if add("href", .link) == nil { extra(value("href"), .link, ["ftp", "ftps"]) }
                if tag == "a", page.references.count > before { openLink = before; words = [] } else if tag == "a", page.extras.count > extras { openLink = -1 - extras; words = [] }
                // With a "data-method", it isn't this address that does it, but the way in which it is asked.
                if page.references.count > before, label("onclick")?.contains("confirm") == true || attributes["data-confirm"] != nil, attributes["data-method"] == nil { page.references[before].asksFirst = true }
            case "picture": group = before
            case "img":
                // Where there are several sizes, the plain address is the smallest, or an empty stand-in.
                var best: URL?
                for name in ["srcset", "data-srcset"] { best = addSet(name) ?? best }
                for name in ["data-original", "data-lazy-src", "data-src"] { let url = add(name, .picture); best = best ?? url }
                let plain = add("src", .picture)
                // MediaWiki notes how large the original is.
                if plain != nil, let w = pixels("data-file-width"), let h = pixels("data-file-height") { page.references[page.references.count - 1].full = Size(width: w, height: h) }
                prefer(best)
                if let open = openLink, open >= 0, page.references[open].picture == nil { page.references[open].picture = best ?? plain }
            case "source": add("src", .media); prefer(addSet("srcset"))
            case "video": still = value("poster").flatMap { resolve($0, base) }; add("src", .media); add("poster", .picture)
            case "audio", "embed", "track": add("src", .media)
            case "object": add("data", .media)
            case "iframe", "frame":
                add("src", .frame)
                for name in ["data-src", "data-lazy-src", "data-litespeed-src"] { extra(value(name), .frame) }
                // A page inside an attribute. One such page inside another is as far as this goes.
                if let inner = value("srcdoc"), depth < 2 { let inside = html(inner, at: base, most, depth: depth + 1); page.extras += inside.references + inside.extras }
            case "include-fragment", "turbo-frame": extra(value("src"), .frame) // GitHub has its release files in these
            case "param": if ["movie", "src", "url", "file", "filename"].contains(value("name")?.lowercased() ?? "") { extra(value("value"), .media) }
            case "input": if value("type")?.lowercased() == "image" { add("src", .picture) }
            case "body", "table", "td": add("background", .picture)
            case "link":
                let rel = value("rel")?.lowercased() ?? ""
                if rel.contains("stylesheet") { add("href", .style) } else if rel.contains("icon") { add("href", .picture, isMinor: true) }
                else if ["next", "prev"].contains(rel) { add("href", .link) }
                else if rel.contains("alternate"), let type = value("type")?.lowercased(), type.contains("rss") || type.contains("atom") || type.contains("feed+json") { if let url = value("href").flatMap({ resolve($0, base) }) { page.feeds.append(url) } }
                else if rel.contains("enclosure") || ["video", "audio", "track"].contains(value("as")?.lowercased() ?? "") || value("itemprop")?.lowercased() == "contenturl" { extra(value("href"), .media) }
            case "meta":
                let name = (value("property") ?? value("name") ?? value("itemprop") ?? "").lowercased()
                if ["og:image", "og:image:url", "twitter:image"].contains(name) { add("content", .picture) }
                else if ["og:video", "og:video:url", "og:audio"].contains(name) { add("content", .media) }
                else if ["og:video:secure_url", "og:audio:url", "og:audio:secure_url", "twitter:player:stream", "contenturl"].contains(name) { extra(value("content"), .media) }
                else if ["twitter:player", "embedurl"].contains(name) { extra(value("content"), .frame) }
                else if name == "og:title", page.heading == nil { page.heading = value("content").flatMap { tidy(Array($0.utf8)) } }
                // "5; url=/next.html": the page goes there by itself after a while.
                else if label("http-equiv")?.lowercased() == "refresh", let content = value("content"), let r = content.range(of: "url=", options: .caseInsensitive) { extra(content[r.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " '\"")), .frame) }
            default: break
            }
            // Players that a script puts in place only know the number of their video.
            if let id = value("data-youtube-id") ?? value("data-yt-id") ?? value("data-ytid") ?? (tag.contains("youtube") ? value("videoid") ?? value("video-id") : nil), id.utf8.count == 11 { extra("https://www.youtube.com/embed/" + id, .frame) }
            if let id = value("data-vimeo-id") ?? (tag.contains("vimeo") ? value("videoid") ?? value("video-id") : nil), !id.isEmpty, id.allSatisfy(\.isNumber) { extra("https://player.vimeo.com/video/" + id, .frame) }
            page.base = base
            if let style = attributes["style"] { addStyle(style) }

            // The contents of these aren't markup.
            if ["script", "style", "title", "textarea"].contains(tag) {
                let stop = findTag(b, "</" + tag, from: i) ?? b.count
                if tag == "title", page.title == nil { page.title = tidy(Array(b[i..<stop])) }
                if tag == "style" { addStyle(i..<stop) }
                if tag == "script" {
                    add("src", .script)
                    if page.references.count < most { page.references += mentions(b, in: i..<stop) }
                    // What the page says about its videos for search engines.
                    if label("type")?.lowercased().contains("ld+json") == true, case let json = Data(b[i..<stop]), json.isShallowJSON, let notes = try? JSONSerialization.jsonObject(with: json) {
                        for (name, kind) in [("contentUrl", Kind.media), ("embedUrl", .frame)] { for address in values(of: name, in: notes) { extra(address, kind) } }
                    }
                }
                i = stop
            }
        }
        return page
    }

    /// Everything with this name, however deep it is.
    private static func values(of name: String, in notes: Any) -> [String] {
        if let list = notes as? [Any] { return list.flatMap { values(of: name, in: $0) } }
        guard let object = notes as? [String: Any] else { return [] }
        return (object[name] as? String).map { [$0] } ?? object.values.flatMap { values(of: name, in: $0) }
    }

    /// Of the pictures in a group, only the largest counts. If that says nothing, it is the last, which every browser can show.
    private static func choose(_ page: inout Page, from first: Int) {
        let group = page.references.indices.dropFirst(first).filter { page.references[$0].kind == .picture && page.references[$0].instead == nil }
        guard let best = group.max(by: { (page.references[$0].full?.width ?? 0, $0) < (page.references[$1].full?.width ?? 0, $1) }) else { return }
        for i in group where i != best { page.references[i].isAlternative = true }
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
            guard j < b.count, b[j] == UInt8(ascii: "=") else {
                if isObstacle { obstacles.append(nameStart..<i) }
                // Of those without a value, only this one says something.
                if name == "download" { result[name] = i..<i }
                continue
            }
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
    private static func srcset(_ b: [UInt8], _ place: Range<Int>) -> [(place: Range<Int>, size: Double, isWidth: Bool)] {
        var result: [(Range<Int>, Double, Bool)] = [], i = place.lowerBound
        while i < place.upperBound {
            while i < place.upperBound, isSpace(b[i]) || b[i] == UInt8(ascii: ",") { i += 1 }
            let start = i
            while i < place.upperBound, !isSpace(b[i]) { i += 1 }
            var end = i
            guard end > start else { break }
            if b[end - 1] == UInt8(ascii: ",") {
                while end > start, b[end - 1] == UInt8(ascii: ",") { end -= 1 }
                result.append((start..<end, 1, false))
                continue
            }
            let sizeStart = i
            while i < place.upperBound, b[i] != UInt8(ascii: ",") { i += 1 }
            let size = String(decoding: b[sizeStart..<i], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            result.append((start..<end, (Double(size.dropLast()) ?? 1).within(0...1e6), size.hasSuffix("w")))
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

    // MARK: Scripts and data

    /// Where the page goes by itself, and what its player is, according to its "meta" tags. Unlike a browser, the video engine also believes those that are only in a comment,
    /// in a script or in somebody's words.
    /// - Returns: nil if there is too much of that to tell.
    static func metas(in text: String, at address: URL) -> [URL]? {
        let b = Array(text.utf8)
        var found: [URL] = [], i = 0, room = b.count + (1 << 20)
        while let tag = find(b, "<meta", from: i) {
            i = tag + 5
            let (all, _, end) = attributes(b, from: i), values = all.values.map { decode(b[$0]) }
            room -= end - i
            guard room > 0, !Task.isCancelled else { return nil }
            guard values.contains(where: { v in !v.contains("//") && ["refresh", "player", "video", "audio", "embedurl", "contenturl"].contains { v.range(of: $0, options: .caseInsensitive) != nil } }) else { continue }
            for v in values where v.contains("//") {
                let to = v.range(of: "url=", options: .caseInsensitive).map { String(v[$0.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: " '\"")) }
                found += [to, v].compactMap { $0.flatMap { resolve($0, address) } }
            }
        }
        return found
    }

    struct Mention: Equatable, Sendable {
        var url: URL
        /// As it was written, without the disguise.
        var text: String
        /// Written in full. Any other has been completed with the address of the page, and may be wrong.
        var isWhole: Bool
    }

    /// Every address in a text of any kind, however well it is hidden: "https:\/\/a.com\/b", "\u002F", "%3A%2F%2F", "//a.com/b",
    /// Base64, and all of that inside each other. "/b.mp4" and "b.mp4" count as well if they are clearly files.
    static func addresses(in text: String, at base: URL, most: Int = 20_000) -> [Mention] {
        var result: [Mention] = [], known = Set<String>()
        /// Unpacking makes a text longer, so there has to be an end to it.
        var room = 4 << 20

        func add(_ written: String, isWhole: Bool) {
            guard result.count < most, written.utf8.count <= 2100 else { return }
            // A sentence or a list goes on after the address.
            var text = written.replacingOccurrences(of: "&amp;", with: "&")[...], open = 0
            for c in text { if c == "(" { open += 1 } else if c == ")" { open -= 1 } }
            while let last = text.last, ".,;:!?*]”’»…".contains(last) || last == ")" && open < 0 { if last == ")" { open += 1 }; text.removeLast() }
            guard text.utf8.count <= 2000, let url = resolve(String(text), base), known.insert(url.absoluteString).inserted else { return }
            result.append(Mention(url: url, text: String(text), isWhole: isWhole))
        }

        /// A stretch without spaces, quotes and the like.
        func word(_ b: [UInt8], _ r: Range<Int>, isQuoted: Bool, isCutShort: Bool, _ depth: Int) {
            let r = r.lowerBound..<min(r.upperBound, r.lowerBound + 8000)
            func string(_ r: Range<Int>) -> String { String(decoding: b[r], as: UTF8.self) }
            var i = r.lowerBound, found = 0
            while i < r.upperBound, found < 5 {
                let first = i
                i += 1
                if b[first] == UInt8(ascii: "a"), b[first...].starts(with: "aHR0c".utf8) { // "http"
                    var end = i
                    while end < r.upperBound, isBase64(b[end]) { end += 1 }
                    if depth < 3, let plain = base64(b, first..<end) { found += 1; look(plain, depth + 1); i = end }
                    continue
                }
                guard starts(b, first, "http") else { continue }
                i = first + (starts(b, first, "https") ? 5 : 4)
                if starts(b, i, "://") {
                    // Up to the next one, in a list without spaces.
                    var end = i + 3
                    while end < r.upperBound, b[end] != UInt8(ascii: ",") && b[end] != UInt8(ascii: ";") || !starts(b, end + 1, "http") { end += 1 }
                    var text = string(first..<end)
                    if end == r.upperBound {
                        found += 1
                        if isCutShort, !isClearlyFile(text, isRooted: true), let far = closingQuote(b, r) { let long = string(first..<far); if isClearlyFile(long, isRooted: true) { text = long } }
                    }
                    add(text, isWhole: true)
                } else if starts(b, i, "%3a%2f%2f") || starts(b, i, "%253a%252f%252f") {
                    found += 1
                    var end = i
                    while end < r.upperBound, b[end] != UInt8(ascii: "&") { end += 1 }
                    if depth < 3, let plain = string(first..<end).removingPercentEncoding { look(Array(plain.utf8), depth + 1) }
                    i = end
                }
            }
            guard found == 0, r.count < 1000 else { return }

            func path(_ r: Range<Int>, isQuoted: Bool) -> Bool {
                guard r.count > 3 else { return false }
                let isRooted = b[r.lowerBound] == UInt8(ascii: "/"), text = string(r)
                let namesServer = text.hasPrefix("//") && text.dropFirst(2).prefix { $0 != "/" }.contains(".")
                /// "/api/video/42/config" has the address of the video in it.
                func isAboutMedia() -> Bool { isRooted && isQuoted && r.count < 300 && resolve(text, base).map(ContentFinder.mayListMedia) == true }
                guard isRooted || isQuoted, isClearlyFile(text, isRooted: isRooted) || namesServer && isQuoted || isAboutMedia() else { return false }
                add(text, isWhole: namesServer)
                return true
            }
            // "file=a.mp4&image=/b.jpg" is a list, while "/show?name=a.mp4" is an address by itself.
            let first = b[r].prefix { $0 != UInt8(ascii: "=") }, isList = isQuoted && first.count < r.count && !first.contains { $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: "?") }
            if !isList, path(r, isQuoted: isQuoted) { return }
            var start: Int?
            for i in r.lowerBound...r.upperBound where i == r.upperBound || b[i] == UInt8(ascii: "=") || b[i] == UInt8(ascii: "&") {
                if let start { _ = path(start..<i, isQuoted: isList) }
                start = i < r.upperBound && b[i] == UInt8(ascii: "=") ? i + 1 : nil
            }
        }

        func look(_ raw: [UInt8], _ depth: Int) {
            let b = unescaped(raw)
            var start = 0, opening: UInt8 = 0, hasDot = false, hasColon = false, isPlain = true, stretches = 0
            for i in 0...b.count {
                let c = i < b.count ? b[i] : 0
                if !isBreak(c) {
                    if c == UInt8(ascii: ".") { hasDot = true; isPlain = false }
                    else if c == UInt8(ascii: ":") || c == UInt8(ascii: "%") { hasColon = true; isPlain = false }
                    else if isPlain, !isBase64(c) { isPlain = false }
                    continue
                }
                if hasDot || hasColon || isQuote(c) && c == opening && i > start && b[start] == UInt8(ascii: "/") {
                    if i - start > 3 { word(b, start..<i, isQuoted: isQuote(c) && c == opening, isCutShort: c == 32 && isQuote(opening), depth) }
                } else if isPlain, i - start >= 24, depth < 3, let unpacked = base64(b, start..<i), unpacked.count <= room {
                    room -= unpacked.count
                    look(unpacked, depth + 1)
                }
                // This can take a second, and nobody may be waiting for it any more.
                stretches += 1
                if stretches & 63 == 0, Task.isCancelled { return }
                if result.count >= most { return }
                start = i + 1; opening = c; hasDot = false; hasColon = false; isPlain = true
            }
        }
        look(Array(text.utf8), 0)
        return result
    }

    /// Undoes what scripts, data and attributes do to the characters of an address, however many times it has been done.
    private static func unescaped(_ b: [UInt8]) -> [UInt8] {
        guard b.contains(where: { $0 == UInt8(ascii: "\\") || $0 == UInt8(ascii: "&") }) else { return b }
        var out: [UInt8] = [], i = 0
        out.reserveCapacity(b.count)
        func character(_ first: Int, _ digits: Int) -> UnicodeScalar? {
            guard first + digits <= b.count, let code = UInt32(String(decoding: b[first..<first + digits], as: UTF8.self), radix: 16) else { return nil }
            return UnicodeScalar(code)
        }
        while i < b.count {
            let c = b[i]
            guard c == UInt8(ascii: "\\") || c == UInt8(ascii: "&") else { out.append(c); i += 1; continue }
            var j = i + 1
            if c == UInt8(ascii: "&") {
                while starts(b, j, "amp;") { j += 4 }
                var end = j
                while end < b.count, end - j < 8, isLetter(b[end]) || isDigit(b[end]) || b[end] == UInt8(ascii: "#") { end += 1 }
                if end > j, end < b.count, b[end] == UInt8(ascii: ";") {
                    let plain = decode(([c] + b[j...end])[...])
                    if plain.utf8.count < end - j { out += plain.utf8; i = end + 1; continue }
                }
                out.append(c); i = j
                continue
            }
            while j < b.count, b[j] == c { j += 1 }
            guard j < b.count else { break }
            switch b[j] {
            case UInt8(ascii: "/"), UInt8(ascii: "\""), UInt8(ascii: "'"), UInt8(ascii: "`"), UInt8(ascii: "&"): out.append(b[j]); i = j + 1
            case UInt8(ascii: "u"): if let s = character(j + 1, 4) { out += Array(String(Character(s)).utf8); i = j + 5 } else { out.append(c); i = j }
            case UInt8(ascii: "x"): if let s = character(j + 1, 2) { out += Array(String(Character(s)).utf8); i = j + 3 } else { out.append(c); i = j }
            case UInt8(ascii: "n"), UInt8(ascii: "r"), UInt8(ascii: "t"): out.append(10); i = j + 1
            default: out.append(c); i = j
            }
        }
        return out
    }

    /// Only if it turns out to be text. Most long words that could be Base64 are something else.
    private static func base64(_ b: [UInt8], _ r: Range<Int>) -> [UInt8]? {
        func decoded(_ r: Range<Int>) -> Data? {
            var text = b[r].map { $0 == UInt8(ascii: "-") ? UInt8(ascii: "+") : $0 == UInt8(ascii: "_") ? UInt8(ascii: "/") : $0 }
            while text.last == UInt8(ascii: "=") { text.removeLast() }
            if text.count % 4 == 1 { text.removeLast() }
            text += Array(repeating: UInt8(ascii: "="), count: (4 - text.count % 4) % 4)
            return Data(base64Encoded: Data(text))
        }
        guard r.count >= 16, r.upperBound <= b.count, let start = decoded(r.lowerBound..<r.lowerBound + 16), start.allSatisfy({ $0 >= 32 && $0 < 127 || $0 >= 9 && $0 <= 13 }) else { return nil }
        return decoded(r.lowerBound..<min(r.upperBound, r.lowerBound + 1 << 20)).map { Array($0) }
    }

    /// For addresses with a space in them, which only quotes hold together.
    private static func closingQuote(_ b: [UInt8], _ r: Range<Int>) -> Int? {
        guard r.lowerBound > 0 else { return nil }
        for i in r.upperBound..<min(b.count, r.upperBound + 300) {
            if b[i] == b[r.lowerBound - 1] { return i }
            if b[i] != 32, isBreak(b[i]) || b[i] == UInt8(ascii: ":") { return nil }
        }
        return nil
    }

    /// Names that a script can hardly mean as anything but a file. "user.key" and "menu.pages" are not among them.
    private static let plain = Set("mp4 m4v webm mov mkv flv avi wmv mp3 m4a m4b ogg wav flac aac opus pdf epub docx xlsx pptx zip rar 7z dmg exe apk m3u8 mpd json".split(separator: " ").map(String.init))

    /// Whether this is written like a file that somebody could want. The less there is in front of it, the more it takes.
    private static func isClearlyFile(_ text: String, isRooted: Bool) -> Bool {
        let path = text.prefix { $0 != "?" && $0 != "#" }
        guard let dot = path.lastIndex(of: "."), !path.contains("$"), !path.contains("*") else { return false }
        let ext = path[path.index(after: dot)...].lowercased(), name = path[..<dot].split(separator: "/").last ?? ""
        guard ext.utf8.count < 12, name.contains(where: { $0.isLetter || $0.isNumber }) else { return false }
        if plain.contains(ext) { return isRooted || !path.contains(where: { ",+()".contains($0) }) }
        guard let kind = ContentFinder.kinds[ext] else { return false }
        return isRooted || kind == .picture && path.contains("/")
    }

    private static func isQuote(_ c: UInt8) -> Bool { c == UInt8(ascii: "\"") || c == UInt8(ascii: "'") || c == UInt8(ascii: "`") }
    /// What can't be inside an address. Not brackets, which can.
    private static func isBreak(_ c: UInt8) -> Bool { c <= 32 || c == 127 || isQuote(c) || [UInt8(ascii: "<"), UInt8(ascii: ">"), UInt8(ascii: "\\"), UInt8(ascii: "{"), UInt8(ascii: "}"), UInt8(ascii: "|"), UInt8(ascii: "^")].contains(c) }
    private static func isBase64(_ c: UInt8) -> Bool { isLetter(c) || isDigit(c) || c == UInt8(ascii: "+") || c == UInt8(ascii: "/") || c == UInt8(ascii: "=") || c == UInt8(ascii: "-") || c == UInt8(ascii: "_") }

    // MARK: Feeds

    struct Episode: Equatable, Sendable {
        var url: URL
        var title: String?
        var type: String?
        var size: Int64?
        var seconds: Double?
        var picture: URL?
    }

    /// The files that a news feed or podcast comes with, the newest first.
    static func feed(_ text: String, at address: URL, most: Int = 500) -> [Episode] {
        let b = Array(text.utf8)
        var result: [Episode] = [], i = 0
        /// Where the files of the entry being read begin, and what is said about all of them.
        var first = 0, title: String?, seconds: Double?, picture: URL?

        /// What is written between a tag and the next one.
        func contents(_ start: Int) -> String? {
            var start = start
            while start < b.count, isSpace(b[start]) { start += 1 }
            let isRaw = starts(b, start, "<![cdata[")
            if isRaw { start += 9 }
            let limit = min(b.count, start + 1000)
            var end = start
            while end < limit, isRaw ? !starts(b, end, "]]>") : b[end] != UInt8(ascii: "<") { end += 1 }
            return tidy(Array(b[start..<end]))
        }

        func finish() {
            for k in first..<result.count { result[k].title = title ?? result[k].title; result[k].seconds = result[k].seconds ?? seconds; result[k].picture = picture }
            first = result.count
        }

        while i < b.count, result.count < most {
            guard b[i] == UInt8(ascii: "<") else { i += 1; continue }
            if starts(b, i, "<![cdata[") { i = find(b, "]]>", from: i + 9) ?? b.count; continue }
            if starts(b, i, "<!--") { i = find(b, "-->", from: i + 4) ?? b.count; continue }
            if starts(b, i, "</item") || starts(b, i, "</entry") { finish() }
            var end = i + 1
            while end < b.count, isLetter(b[end]) || isDigit(b[end]) || b[end] == UInt8(ascii: ":") || b[end] == UInt8(ascii: "-") { end += 1 }
            guard end > i + 1 else { i += 1; continue }
            let tag = String(decoding: b[(i + 1)..<min(end, i + 40)], as: UTF8.self).lowercased(), (attributes, _, after) = attributes(b, from: end)
            func value(_ name: String) -> String? { attributes[name].map { decode(b[$0]) } }
            switch tag {
            case "item", "entry": finish(); title = nil; seconds = nil; picture = nil
            case "title": title = title ?? contents(after)
            case "itunes:duration": seconds = contents(after).flatMap(Self.seconds)
            case "itunes:image": picture = value("href").flatMap { resolve($0, address) }
            case "enclosure", "media:content", "link":
                guard tag != "link" || value("rel")?.lowercased() == "enclosure", let url = value(tag == "link" ? "href" : "url").flatMap({ resolve($0, address) }) else { break }
                // Many entries name the same file twice.
                guard !result[first...].contains(where: { $0.url == url }) else { break }
                result.append(Episode(url: url, title: value("title"), type: value("type") ?? value("medium").map { $0 + "/*" }, size: (value("length") ?? value("filesize")).flatMap { Int64($0) }, seconds: value("duration").flatMap(Self.seconds)))
            default: break
            }
            i = after
        }
        finish()
        return result
    }

    /// The songs in a plain list, as old players and radio stations use it: an address in each line, and before that, how long
    /// it is and what it is called: "#EXTINF:123,Somebody - Something".
    static func songs(_ text: String, at address: URL, most: Int = 500) -> [Episode] {
        var result: [Episode] = [], title: String?, seconds: Double?
        for line in text.split(whereSeparator: \.isNewline) {
            if result.count >= most { break }
            let line = line.prefix(2000).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXTINF:") {
                let parts = line.dropFirst(8).split(separator: ",", maxSplits: 1)
                (seconds, title) = (parts.first.flatMap { Self.seconds(String($0)) }, parts.count > 1 ? tidy(Array(parts[1].utf8)) : nil)
            } else if !line.hasPrefix("#"), let url = resolve(line, address) {
                result.append(Episode(url: url, title: title, seconds: seconds))
                (title, seconds) = (nil, nil)
            }
        }
        return result
    }

    /// "1:02:03", "62:03" or "3723".
    static func seconds(_ text: String) -> Double? {
        let parts = text.split(separator: ":").map { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard (1...3).contains(parts.count), !parts.contains(nil) else { return nil }
        return parts.reduce(0) { ($0 * 60 + ($1 ?? 0)).within(0...1e8) }
    }

    // MARK: Style sheets

    static func css(_ text: String, at address: URL) -> [Reference] { let b = Array(text.utf8); return css(b, in: 0..<b.count, address) }

    private static func css(_ b: [UInt8], in area: Range<Int>, _ base: URL, _ most: Int = .max) -> [Reference] {
        var result: [Reference] = [], i = area.lowerBound, steps = 0
        func add(_ place: Range<Int>, _ kind: Kind) {
            let place = trim(b, place)
            let text = decode(b[place])
            if !text.hasPrefix("data:"), let url = resolve(text, base) { result.append(Reference(url: url, kind: kind, place: place)) }
        }
        while i < area.upperBound, result.count < most {
            steps += 1
            if steps & 4095 == 0, most < .max, Task.isCancelled { break }
            if starts(b, i, "/*") { i = find(b, "*/", from: i + 2, to: area.upperBound).map { $0 + 2 } ?? area.upperBound; continue }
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
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { name = "utf-8" } else if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { name = "utf-16" }
        if name == nil {
            let start = String(decoding: data.prefix(2048), as: UTF8.self)
            // A script on the page can be written in another one, and say so first.
            name = start.range(of: #"<meta[^>]*charset\s*=[^>]*"#, options: [.regularExpression, .caseInsensitive]).flatMap { charset(String(start[$0])) } ?? charset(start)
            // What could be read like this is no UTF-16, whatever it says.
            if let said = name, CFStringConvertIANACharSetNameToEncoding(said as CFString) & 0xFFFF == CFStringBuiltInEncodings.UTF16.rawValue { name = "utf-8" }
        }
        let set = name.map { CFStringConvertIANACharSetNameToEncoding($0 as CFString) } ?? kCFStringEncodingInvalidId
        guard set != kCFStringEncodingInvalidId, set != CFStringBuiltInEncodings.UTF8.rawValue else {
            return String(data: data, encoding: .utf8) ?? (name == nil ? String(data: data, encoding: .windowsCP1252) : nil) ?? String(decoding: data, as: UTF8.self)
        }
        func read(_ data: Data, _ set: CFStringEncoding) -> String? { String(data: data, encoding: .init(rawValue: CFStringConvertEncodingToNSStringEncoding(set))) }
        let strict = read(data, set)
        // Some pages say the wrong name, and are UTF-8.
        if strict == nil, let s = String(data: data, encoding: .utf8) { return s }
        guard let wide = wider(set) else { return strict ?? patched([UInt8](data), set) }
        let bytes = set == CFStringEncoding(CFStringEncodings.EUC_JP.rawValue) ? Data(shifted([UInt8](data))) : data
        return read(bytes, wide) ?? patched([UInt8](bytes), wide)
    }

    /// The character set that is meant by the name of an old one. Many pages give that name and write ㈱, € or 囧, which only came with Windows. macOS
    /// takes them at their word, and then can't read any of it. Browsers know better.
    private static func wider(_ set: CFStringEncoding) -> CFStringEncoding? {
        if set == CFStringBuiltInEncodings.isoLatin1.rawValue || set == CFStringBuiltInEncodings.ASCII.rawValue { return CFStringBuiltInEncodings.windowsLatin1.rawValue }
        let wide: CFStringEncodings? = switch CFStringEncodings(rawValue: CFIndex(set)) {
        case .shiftJIS, .EUC_JP: .dosJapanese
        case .EUC_CN, .GBK_95, .dosChineseSimplif: .GB_18030_2000
        case .big5, .dosChineseTrad: .big5_HKSCS_1999
        case .EUC_KR, .macKorean: .dosKorean
        case .isoLatin5: .windowsLatin5
        case .isoLatinThai: .dosThai
        default: nil
        }
        return wide.map { CFStringEncoding($0.rawValue) }
    }

    /// From one way of writing Japanese to the other, EUC-JP to Shift_JIS, because macOS knows the additions only in that one. Both have the same table,
    /// and count its rows differently.
    private static func shifted(_ b: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [], i = 0
        out.reserveCapacity(b.count)
        while i < b.count {
            let c = b[i], next = i + 1 < b.count ? b[i + 1] : 0, isPair = (0xA1...0xFE).contains(next)
            if c < 0x80 { out.append(c); i += 1 }
            else if c == 0x8E, isPair { out.append(next); i += 2 } // small kana
            else if (0xA1...0xFE).contains(c), isPair {
                let row = c - 0xA1, cell = next - 0xA1
                out.append(row / 2 + (row < 62 ? 0x81 : 0xC1))
                out.append(cell + (row % 2 == 1 ? 0x9F : cell < 63 ? 0x40 : 0x41))
                i += 2
            } else { out.append(0xFF); i += c == 0x8F && isPair ? 3 : 1 } // a rare one that isn't in that table, or half of one
        }
        return out
    }

    /// Text with something in it that is no character, such as half of one, because somebody has cut a title short. That becomes a �, and the rest is as it was.
    private static func patched(_ b: [UInt8], _ set: CFStringEncoding) -> String {
        let isPaired = CFStringGetMaximumSizeForEncoding(1, set) > 1
        func read(_ from: Int, _ count: Int) -> String? { b.withUnsafeBufferPointer { CFStringCreateWithBytes(nil, $0.baseAddress! + from, count, set, false) as String? } }
        var out = "", i = 0
        while i < b.count {
            // Nothing below 0x30 is ever the second half of a character, so the text can be divided there.
            var end = min(b.count, i + 200)
            while end < b.count, b[end] >= 0x30 { end += 1 }
            if let s = read(i, end - i) { out += s; i = end; continue }
            while i < end {
                var n = isPaired && b[i] >= 0x80 ? 2 : 1, s = i + n <= end ? read(i, n) : nil
                for other in [1, 4] where s == nil && isPaired && i + other <= end { s = read(i, other); n = other }
                if s == nil { n = isPaired && i + 1 < end && (0x81...0xFE).contains(b[i]) && b[i + 1] >= 0x80 ? 2 : 1 }
                out += s ?? "\u{FFFD}"
                i += n
            }
        }
        return out
    }

    private static func charset(_ text: String) -> String? {
        guard let r = text.range(of: #"charset\s*=\s*["']?[\w-]+"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return text[r].split(whereSeparator: { "=\"' ".contains($0) }).last.map(String.init)
    }

    static func resolve(_ text: String, _ base: URL, _ schemes: Set<String> = Border.web) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.hasPrefix("#"), let url = Links.url(text, relativeTo: base), schemes.contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
        guard url.fragment != nil, var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return url }
        parts.fragment = nil
        return parts.url
    }

    private static let entities = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "ndash": "–", "mdash": "—", "hellip": "…", "copy": "©", "rsquo": "’", "lsquo": "‘", "rdquo": "”", "ldquo": "“",
                                   "middot": "·", "bull": "•", "laquo": "«", "raquo": "»", "times": "×", "shy": "", "ensp": " ", "emsp": " ", "thinsp": " ", "euro": "€", "pound": "£", "reg": "®", "trade": "™", "deg": "°", "szlig": "ß",
                                   "auml": "ä", "ouml": "ö", "uuml": "ü", "Auml": "Ä", "Ouml": "Ö", "Uuml": "Ü", "eacute": "é", "egrave": "è", "ecirc": "ê", "agrave": "à", "aacute": "á", "acirc": "â", "iacute": "í", "oacute": "ó", "ocirc": "ô", "uacute": "ú", "ntilde": "ñ", "ccedil": "ç"]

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

    private static func find(_ b: [UInt8], _ word: StaticString, from start: Int, to end: Int? = nil) -> Int? {
        var i = max(0, start)
        let end = end ?? b.count
        while i + word.utf8CodeUnitCount <= end { if starts(b, i, word) { return i }; i += 1 }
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

    /// The first thousand bytes, without cutting a letter in two.
    private static func beginning(_ b: [UInt8], _ r: Range<Int>) -> ArraySlice<UInt8> {
        guard r.count > 1000 else { return b[r] }
        var end = r.lowerBound + 1000
        while end > r.lowerBound, b[end] & 0xC0 == 0x80 { end -= 1 }
        return b[r.lowerBound..<end]
    }

    private static func trim(_ b: [UInt8], _ r: Range<Int>) -> Range<Int> {
        var a = r.lowerBound, z = r.upperBound
        while a < z, isSpace(b[a]) { a += 1 }
        while z > a, isSpace(b[z - 1]) { z -= 1 }
        return a..<z
    }
}
