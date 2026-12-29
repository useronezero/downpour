import Foundation

public enum Links {
    /// What Downpour can download from.
    public static let schemes: Set<String> = ["http", "https", "ftp", "ftps"]

    /// Finds web addresses in pasted text, one or many. Magnet links as well, which name a torrent.
    public static func find(in text: String) -> [URL] {
        var seen = Set<URL>()
        return text.split(whereSeparator: { $0.isWhitespace || $0 == "\"" || $0 == "<" || $0 == ">" })
            .flatMap { word in word.contains(":") ? expand(trimmed(word)) : [] } // Whatever has no scheme isn't an address, however many "[1-9000]" there are in a text.
            .filter { ($0.isMagnet || schemes.contains($0.scheme?.lowercased() ?? "") && $0.host != nil) && seen.insert($0).inserted }
    }

    /// Without the full stop or bracket of the sentence around it.
    private static func trimmed(_ word: Substring) -> String {
        var word = word
        while let last = word.last, ".,;:!?'".contains(last) || last == ")" && !word.contains("(") { word.removeLast() }
        while word.first == "(" || word.first == "'" { word.removeFirst() }
        return String(word)
    }

    /// "photo[01-20].jpg" → twenty addresses. Also understands "[a-f]". Anything else is returned as it is.
    /// - Parameter room: refuses to make more than this, so that a few brackets can't fill the memory.
    public static func expand(_ pattern: String, room: Int = 10_000, patterns: Int = 4) -> [URL] {
        // A torrent can be called "Rain [01-12]".
        guard !pattern.lowercased().hasPrefix("magnet:"), let match = pattern.range(of: #"\[(\d+-\d+|[a-z]-[a-z]|[A-Z]-[A-Z])\]"#, options: .regularExpression) else {
            return URL(string: pattern).map { [$0] } ?? []
        }
        guard patterns > 0 else { return [] }
        let bounds = pattern[match].dropFirst().dropLast().split(separator: "-").map(String.init)
        var values: [String] = []
        if let a = Int(bounds[0]), let b = Int(bounds[1]) {
            let width = bounds[0].hasPrefix("0") || bounds[0].count == bounds[1].count ? bounds[0].count : 0
            guard max(a, b) - min(a, b) < room else { return [] }
            values = stride(from: a, through: b, by: a <= b ? 1 : -1).map { let s = String($0); return String(repeating: "0", count: max(0, width - s.count)) + s }
        } else if let a = bounds[0].unicodeScalars.first?.value, let b = bounds[1].unicodeScalars.first?.value, a <= b {
            values = (a...b).compactMap { UnicodeScalar($0).map { String(Character($0)) } }
        }
        guard !values.isEmpty, values.count <= room else { return [] }
        // A second pattern in the same address is expanded too.
        return values.flatMap { expand(pattern.replacingCharacters(in: match, with: $0), room: room / values.count, patterns: patterns - 1) }
    }

    // MARK: The clipboard

    /// Something that was copied and could be downloaded.
    public struct Copied: Equatable, Sendable {
        public var url: URL
        /// What the link said, if it was on a page.
        public var text: String?
        public init(url: URL, text: String? = nil) { self.url = url; self.text = text }
        /// What to ask for. The page of a video isn't worth anything by itself.
        public var offer: DownloadCenter.Offer {
            guard MediaInspector.isVideoPage(url) else { return .init(request: RequestSpec(url: url)) }
            return .init(request: RequestSpec(url: url), name: (text.flatMap { $0.count > 2 ? $0.replacingOccurrences(of: "/", with: "-") : nil } ?? "Video") + ".mp4", source: .tool(page: url, format: "", quality: "best", ext: "mp4"), page: url, needsTitle: true)
        }
        /// What to call it before anybody has asked for it.
        public var name: String {
            if let name = url.magnetName { return name }
            if url.isMagnet { return "Torrent" }
            let last = url.lastPathComponent
            if !(last as NSString).pathExtension.isEmpty { return FileNaming.sanitize(last) }
            if let text, text.count > 2 { return text }
            return last.count > 1 ? "\(url.host ?? "")/…/\(last)" : url.host ?? ""
        }
    }

    /// What is worth downloading of something that was copied: links to files, to pages of videos, to file hosts that a link
    /// service knows, and to torrents. People copy addresses of ordinary pages all day long, and those are left alone.
    /// - Parameter html: the same piece of a web page as it was written, with all the addresses that nobody sees.
    public static func copied(text: String?, html: Data?, settings: Settings, desk: ServiceDesk) -> [Copied] {
        let files = Set(settings.categories.flatMap(\.extensions)).subtracting(settings.skipExtensions), pictures = Set(settings.category(id: "pictures").extensions)
        func isWorthIt(_ u: URL, isLoose: Bool) -> Bool {
            if u.isMagnet { return desk.isOpen }
            let ending = u.pathExtension.lowercased()
            // Next to a text there are always some pictures. Only a link that somebody has copied for itself is about one.
            return files.contains(ending) && (isLoose || !pictures.contains(ending)) || !desk.services(for: u).isEmpty || MediaInspector.isVideoPage(u)
        }
        var seen = Set<URL>(), found: [Copied] = []
        func add(_ u: URL, _ text: String?, isLoose: Bool) { if found.count < 2000, isWorthIt(u, isLoose: isLoose), seen.insert(u).inserted { found.append(Copied(url: u, text: text)) } }
        let plain = text.map(find) ?? []
        plain.forEach { add($0, nil, isLoose: true) }
        if let html, let base = URL(string: "https://nowhere.invalid/") {
            let page = Links.text(of: html)
            for r in PageScan.html(page, at: base).references where (r.kind == .link || r.kind == .media) && r.url.host != base.host {
                // Some file hosts keep the key to a file behind the "#".
                add(r.fragment.flatMap { URL(string: r.url.absoluteString + "#" + $0) } ?? r.url, r.text?.trimmingCharacters(in: .whitespacesAndNewlines), isLoose: false)
            }
            if page.contains("magnet:?") { find(in: page.replacingOccurrences(of: "&amp;", with: "&")).filter(\.isMagnet).forEach { add($0, nil, isLoose: false) } }
        }
        return found
    }

    // MARK: Lists

    /// Reads a list of downloads: plain text, a saved web page, or the .ef2 files that Internet Download
    /// Manager exports.
    public static func offers(in data: Data) -> [DownloadCenter.Offer] {
        let text = text(of: data)
        let blocks = exported(text)
        if !blocks.isEmpty { return blocks }
        guard text.range(of: #"<(a|img|html|body)[\s>]"#, options: [.regularExpression, .caseInsensitive]) != nil else { return find(in: text).map { .init(request: RequestSpec(url: $0)) } }
        // A saved web page. Addresses that only make sense on the original site can't be used.
        var seen = Set<URL>()
        return PageScan.html(text, at: URL(string: "https://nowhere.invalid/")!).references.map(\.url).filter { $0.host != "nowhere.invalid" && seen.insert($0).inserted }.map { .init(request: RequestSpec(url: $0)) }
    }

    /// Each download is an address between a line with "<" and one with ">", followed by what the browser
    /// sent: "referer: …", "cookie: …" and "User-Agent: …".
    private static func exported(_ text: String) -> [DownloadCenter.Offer] {
        var result: [DownloadCenter.Offer] = []
        var current: DownloadCenter.Offer?
        var isInside = false
        for line in text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line == "<" { isInside = true; current = nil; continue }
            if line == ">" { if let current { result.append(current) }; isInside = false; current = nil; continue }
            guard isInside else { continue }
            guard current != nil else {
                if let url = find(in: line).first { current = .init(request: RequestSpec(url: url)) }
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch line[..<colon].lowercased() {
            case "referer":
                current!.request.referrer = value
                // This can be opened from the list, so it has to be a web page and nothing else.
                current!.page = URL(string: value).flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
            case "user-agent": current!.request.userAgent = value
            case "cookie", "cookies":
                let host = current!.request.url.host ?? ""
                current!.request.cookies = value.split(separator: ";").compactMap {
                    let pair = $0.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                    return pair.count == 2 ? BrowserCookie(name: pair[0], value: pair[1], domain: host) : nil
                }
            default: break
            }
        }
        return result
    }

    private static func text(of data: Data) -> String {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let s = String(data: data, encoding: .utf16) { return s }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
    }

    /// One address per line, or IDM's format, which also keeps the page each one came from.
    public static func export(_ list: [Record], forIDM: Bool) -> Data {
        let text = list.map { r in
            guard forIDM else { return r.request.url.absoluteString + "\n" }
            let referrer = r.request.referrer ?? r.page?.absoluteString
            return "<\r\n\(r.request.url.absoluteString)\r\n" + (referrer.map { "referer: \($0)\r\n" } ?? "") + ">\r\n"
        }
        return Data(text.joined().utf8)
    }
}
