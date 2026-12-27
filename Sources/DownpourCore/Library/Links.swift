import Foundation

public enum Links {
    /// What Downpour can download from.
    public static let schemes: Set<String> = ["http", "https", "ftp", "ftps"]

    /// Finds web addresses in pasted text, one or many.
    public static func find(in text: String) -> [URL] {
        var seen = Set<URL>()
        return text.split(whereSeparator: { $0.isWhitespace || $0 == "\"" || $0 == "<" || $0 == ">" })
            .flatMap { expand(trimmed($0)) }
            .filter { schemes.contains($0.scheme?.lowercased() ?? "") && $0.host != nil && seen.insert($0).inserted }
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
        guard patterns > 0 else { return [] }
        guard let match = pattern.range(of: #"\[(\d+-\d+|[a-z]-[a-z]|[A-Z]-[A-Z])\]"#, options: .regularExpression) else {
            return URL(string: pattern).map { [$0] } ?? []
        }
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
