import Foundation

public enum Links {
    /// What Downpour can download from.
    public static let schemes: Set<String> = ["http", "https", "ftp", "ftps"]

    /// An address as it is written in browsers, pages and letters. Those leave "[" and "|" as they are, also next to "%20", and many write the letters of their
    /// language. `URL` would then encode all of that part once more, and the server would look for "My%2520File".
    public static func url(_ text: String, relativeTo base: URL? = nil) -> URL? {
        guard text.utf8.contains(where: { $0 == UInt8(ascii: "%") || $0 == UInt8(ascii: "\\") || $0 < 32 }), URL(string: text, encodingInvalidCharacters: false) == nil else { return URL(string: text, relativeTo: base)?.absoluteURL }
        let b = Array(text.utf8), isHex = { (i: Int) in i < b.count && Character(UnicodeScalar(b[i])).isHexDigit }
        // What comes before the path has rules of its own: "http://[::1]:80", "https://müller.de".
        let path = text.range(of: #"^(?:[A-Za-z][A-Za-z\d+.-]*:)?(?://[^/\\?#]*)?"#, options: .regularExpression).map { text[..<$0.upperBound].utf8.count } ?? 0
        var out = Array(b[..<path]), isPath = true, hasFragment = false
        for (i, c) in b.enumerated().dropFirst(path) {
            if c == UInt8(ascii: "?") || c == UInt8(ascii: "#") { isPath = false }
            // Like browsers, which leave out ends of lines and take a backslash for a slash.
            if c == 9 || c == 10 || c == 13 { continue }
            if c == UInt8(ascii: "\\"), isPath { out.append(UInt8(ascii: "/")) }
            else if plain.contains(c) || c == UInt8(ascii: "%") && isHex(i + 1) && isHex(i + 2) || c == UInt8(ascii: "#") && !hasFragment { out.append(c) }
            else { out += String(format: "%%%02X", c).utf8 }
            if c == UInt8(ascii: "#") { hasFragment = true }
        }
        return URL(string: String(decoding: out, as: UTF8.self), relativeTo: base)?.absoluteURL
    }
    /// What can stand in a path and behind it as it is.
    private static let plain = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?@!$&'()*+,;=".utf8)

    /// Finds web addresses in pasted text, one or many. Magnet links as well, which name a torrent.
    public static func find(in text: String) -> [URL] {
        var seen = Set<URL>()
        return read(text).flatMap { $0.urls }.filter { seen.insert($0).inserted }
    }

    /// The words of a text, and the addresses in each. All the patterns in it share the room that there is for one, or a text full of them would keep the Mac busy.
    /// - Parameter isTyped: nobody types "https://", so it does without.
    private static func read(_ text: String, isTyped: Bool = false) -> [(word: String, urls: [URL])] {
        var room = 10_000
        let words = words(of: text)
        return words.map { word in
            let found = addresses(in: word, &room)
            return (word, found.isEmpty && isTyped && isBare(word, isAlone: words.count == 1) ? addresses(in: "https://" + word, &room) : found)
        }
    }

    /// What stands between two spaces, without the brackets and the punctuation around it. In some languages there is no space between an address and the
    /// sentence that it is in, and elsewhere there can be a label in front of it. So where one begins, there begins another word.
    private static func words(of text: String) -> [String] {
        var text = FileNaming.visible(text)
        // In programs and in the source of a page, some signs are written in another way.
        if text.rangeOfCharacter(from: CharacterSet(charactersIn: "\\&")) != nil { for (sign, plain) in [("\\/", "/"), ("&amp;", "&"), ("&quot;", "\""), ("&#39;", "'"), ("&lt;", "<"), ("&gt;", ">")] { text = text.replacingOccurrences(of: sign, with: plain) } }
        // What comes out of that, and from the clipboard, can be kept in a way that takes long to read.
        text.makeContiguousUTF8()
        return text.split { $0.isWhitespace || $0 == "\"" || $0 == "<" || $0 == ">" || $0 == "`" || !$0.isASCII && quotes.contains($0) }.flatMap { part -> [String] in
            let word = trimmed(part)
            // Most are nothing but an address. And the colons in data, programs and logs seldom belong to one.
            if !part.contains(":") || !part.utf8.contains(where: { $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: "?") }) || word.range(of: #"^https?://[A-Za-z0-9._~/%?=&-]+$"#, options: .regularExpression) != nil { return [String(word)] }
            // A whole file can be written into an address, and then the others in it belong to the file.
            guard word.range(of: #"^data:[\w/+.;=-]*,"#, options: [.regularExpression, .caseInsensitive]) == nil else { return [String(word)] }
            let part = String(part), all = beginning.matches(in: part, range: NSRange(part.startIndex..., in: part)).compactMap { Range($0.range, in: part)?.lowerBound }
            // One that is written inside of another address belongs to that.
            let isBare = all.first.map { $0 > part.startIndex } == true && isBare(String(word), isAlone: false), starts = all.enumerated().filter { n, i in n == 0 && !isBare || !isInside(part[..<i]) }.map(\.element)
            guard let first = starts.first else { return [String(all.isEmpty ? other.firstMatch(in: part, range: NSRange(part.startIndex..., in: part)).flatMap { Range($0.range, in: part) }.map { trimmed(part[$0.lowerBound...]) } ?? word : word)] }
            var words = [trimmed(part[..<first])]
            for (i, end) in zip(starts, starts.dropFirst() + [part.endIndex]) {
                let address = trimmed(address(in: part[i..<end], after: part[..<i].last))
                words += [address, trimmed(part[address.endIndex..<end])]
            }
            return words.filter { !$0.isEmpty }.map(String.init)
        }
    }

    /// Not in "sftp://", nor in "blob:https://…" and "git+https://…", which are something else.
    private static let beginning = try! NSRegularExpression(pattern: #"(?i)(?<![a-z\d+.-])(?:ftps?://|magnet:\?)|(?<!\+|blob:)https?://"#)
    /// Of a kind that Downpour can't use, and says so. Both are kept ready: to make one takes a hundred times as long as to use it, and some texts are full of such words.
    private static let other = try! NSRegularExpression(pattern: #"(?i)(?<![a-z\d+.-])(?:(?:blob|data|file):|[a-z][a-z\d+.-]*+://)"#)
    /// Whether an address that begins after this is a part of another one: "/web/https://…", "?url=https://…", "%20https://…".
    private static func isInside(_ before: Substring) -> Bool {
        guard let c = before.last else { return false }
        return c == "/" ? !before.hasSuffix("://") : "=?&#:+".contains(c) || before.suffix(3).first == "%" && before.suffix(2).allSatisfy(\.isHexDigit)
    }

    private static let quotes = Set("“”„«»"), marks = Set("，。、；：！？،؛؟।"), ends = marks.union(".,;:!?'’‘*|\\…—")
    private static let pairs: [Character: Character] = ["(": ")", "[": "]", "{": "}", "（": "）", "［": "］", "【": "】", "「": "」", "『": "』", "《": "》", "〈": "〉"], openings = Dictionary(uniqueKeysWithValues: pairs.map { ($1, $0) })

    /// The address that a text begins with, if there is no space behind it.
    /// - Parameter sign: what stands in front of it.
    private static func address(in text: Substring, after sign: Character?) -> Substring {
        // A torrent can be called anything, and what it is known by can come after that.
        let isMagnet = text.prefix(7).lowercased() == "magnet:", end = sign.flatMap { pairs[$0] }
        var open: [Character: Int] = [:], isPlain = !isMagnet
        for i in text.indices {
            let c = text[i], before = text[..<i], rest = text[i...]
            if c.isASCII, c.isLetter || c.isNumber { continue }
            // "rain.zip，谢谢", "rain.zipをダウンロード", "rain.zip|12 MB", "rain.zip(12MB)". But not "rain.svg(1).png" and "rain.z[01-12]".
            if !isMagnet, !c.isASCII || "|\\'([".contains(c), isFile(before), c != "(" && c != "[" || !goesOn(rest) && rest.range(of: #"^\[\w+-\w+\]"#, options: .regularExpression) == nil { return before }
            if isPlain, !c.isASCII {
                // In an address that has such letters itself, the punctuation can be a part of it as well.
                if marks.contains(c) || pairs[c] != nil && before.last != "/" && before.last != "=" && !goesOn(rest) { return before }
                // "https://youtu.be/abcを見て。" That is a sentence, and "…/wiki/T細胞" is none.
                if before.last?.isLetter == true || before.last?.isNumber == true, rest.prefix(60).contains(where: marks.contains), !goesOn(rest) { return before }
                isPlain = false
            }
            if let other = pairs[c] {
                if rest.hasPrefix("[/") { return before } // "[url]https://…[/url]"
                open[other, default: 0] += 1
            } else if openings[c] != nil {
                // A round one can be alone in the name of a file, unless there is one in front of the address.
                if open[c, default: 0] > 0 { open[c]! -= 1 } else if c == end || c != ")" && !isMagnet { return before }
            }
        }
        return text
    }
    private static func isFile(_ text: Substring) -> Bool { text.suffix(12).split(separator: ".", omittingEmptySubsequences: false).dropFirst().last.map { ContentFinder.kinds[$0.lowercased()] != nil } ?? false }
    private static func goesOn(_ text: Substring) -> Bool { text.prefix(60).range(of: #"/|\.[A-Za-z]"#, options: .regularExpression) != nil }

    /// Whatever has no scheme isn't an address, however many "[1-9000]" there are in a text.
    private static func addresses(in word: String, _ room: inout Int) -> [URL] {
        let scheme = word.contains(":") ? word.prefix { $0 != ":" }.lowercased() : ""
        return schemes.contains(scheme) || scheme == "magnet" ? expand(word, &room).filter(isOurs) : []
    }
    private static func isOurs(_ url: URL) -> Bool { url.isMagnet || schemes.contains(url.scheme?.lowercased() ?? "") && url.host?.isEmpty == false }

    /// Without the full stop or bracket of the sentence around it. A bracket can only stay if its other half is there.
    private static func trimmed(_ word: Substring) -> Substring {
        func isPlain(_ c: UInt8?) -> Bool { c.map { $0 | 32 >= 97 && $0 | 32 <= 122 || $0 >= 48 && $0 <= 57 } == true }
        var word = isPlain(word.utf8.first) ? word : word.drop { pairs[$0] != nil || "'‘*|".contains($0) }, alone: [Character: Int] = [:]
        while !isPlain(word.utf8.last), let last = word.last {
            if let opening = openings[last] {
                let count = alone[last] ?? word.reduce(0) { $1 == last ? $0 + 1 : $1 == opening ? $0 - 1 : $0 }
                if count <= 0 { break }
                alone[last] = count - 1
            } else if let closing = pairs[last] { alone[closing] = alone[closing].map { $0 + 1 } } else if !ends.contains(last) { break }
            word.removeLast()
        }
        return word
    }

    /// "photo[01-20].jpg" → twenty addresses. Also understands "[a-f]", and several of them. Anything else is returned as it is.
    /// - Parameter room: refuses to make more than this, so that a few brackets can't fill the memory.
    public static func expand(_ pattern: String, room: Int = 10_000) -> [URL] { var room = room; return expand(pattern, &room) }

    private static func expand(_ pattern: String, _ room: inout Int) -> [URL] {
        var parts: [(before: Substring, values: [String])] = [], rest = pattern[...], all = 1 + pattern.utf8.count / 4096 // a long one takes the room of several
        // A torrent can be called "Rain [01-12]".
        let mayHaveOne = pattern.contains("[") && !pattern.lowercased().hasPrefix("magnet:")
        while mayHaveOne, let match = rest.range(of: #"\[([0-9]+-[0-9]+|[a-z]-[a-z]|[A-Z]-[A-Z])\]"#, options: .regularExpression) {
            let ends = rest[match].dropFirst().dropLast().split(separator: "-"), isLetter = ends[0].first?.isLetter == true
            let width = ends[0].hasPrefix("0") || ends[0].count == ends[1].count ? ends[0].count : 0
            guard parts.count < 4, let a = isLetter ? ends[0].utf8.first.map(Int.init) : Int(ends[0]), let b = isLetter ? ends[1].utf8.first.map(Int.init) : Int(ends[1]), abs(a - b) < room / all else { return [] }
            all *= abs(a - b) + 1
            parts.append((rest[..<match.lowerBound], stride(from: a, through: b, by: a <= b ? 1 : -1).map { isLetter ? String(UnicodeScalar(UInt8($0))) : String(repeating: "0", count: max(0, width - String($0).count)) + String($0) }))
            rest = rest[match.upperBound...]
        }
        if !parts.isEmpty { room -= all }
        return parts.reduce([""]) { made, part in made.flatMap { start in part.values.map { start + part.before + $0 } } }.compactMap { url($0 + rest) }
    }

    // MARK: What the user enters

    /// The addresses in what somebody has typed or pasted where links go. Nobody types "https://", so it does without.
    public static func entered(_ text: String) -> [URL] {
        var seen = Set<URL>()
        return read(text, isTyped: true).flatMap { $0.urls }.filter { seen.insert($0).inserted }
    }

    /// The address in "downpour://add?url=…", which is how scripts hand one over. Many write it there as it is, and then all that follows is a part of it.
    public static func handedOver(_ link: URL) -> URL? {
        let text = link.absoluteString
        guard let start = text.range(of: #"[?&]url=(?=[A-Za-z][A-Za-z\d+.-]*://)"#, options: .regularExpression)?.upperBound else { return URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "url" }?.value.flatMap { url($0) } }
        // Some encode nothing but the signs that would be misread, and leave "://" alone. Then none of those is left, or every "%" was one before.
        let address = String(text[start...]), isEncoded = address.range(of: "%(?!25)", options: .regularExpression) == nil || !address.contains { "=&#".contains($0) } && address.range(of: "%(?:25|26|3D|23)", options: [.regularExpression, .caseInsensitive]) != nil
        return url(isEncoded ? address.removingPercentEncoding ?? address : address)
    }

    /// "example.com/rain.zip". In a text, it takes more than a dot in a word.
    private static func isBare(_ word: String, isAlone: Bool) -> Bool {
        guard let host = word.range(of: #"^(?:[\p{L}\d](?:[\p{L}\d-]*[\p{L}\d])?\.)+\p{L}{2,}(?=[:/?#]|$)|^localhost(?=[:/])|^\d{1,3}(?:\.\d{1,3}){3}(?=[:/])"#, options: .regularExpression) else { return false }
        return isAlone || word[host.upperBound...].hasPrefix("/")
    }

    /// Why nothing can be downloaded from something that has been entered.
    public enum Obstacle: Equatable, Sendable {
        /// There is no address in it.
        case noLink
        /// Downpour doesn't know this kind: "sftp".
        case scheme(String)
        /// Only the page that has made it can do something with it.
        case insideBrowser
        case onThisMac
        /// It is a torrent, and there is no link service.
        case needsService
        /// More addresses in one go than there is room for.
        case tooMany
    }

    /// What there is in it that can't be used, one for each. Words that nobody would take for an address only count if there is nothing else.
    public static func obstacles(in text: String, desk: ServiceDesk) -> [Obstacle] {
        let words = read(text, isTyped: true)
        let found = words.compactMap { word, urls -> Obstacle? in
            let start = word.contains(":") ? word.prefix { $0 != ":" }.lowercased() : ""
            switch start {
            case "magnet": return desk.isOpen ? nil : .needsService
            case "blob", "data": return .insideBrowser
            case "file": return .onThisMac
            default:
                guard word.contains("://") || isBare(word, isAlone: words.count == 1) else { return nil }
                if word.lowercased().hasPrefix(start + "://"), !schemes.contains(start) { return .scheme(start) }
                return urls.isEmpty && word.range(of: #"\[\d+-\d+\]"#, options: .regularExpression) != nil ? .tooMany : nil
            }
        }
        return found.isEmpty && !words.isEmpty && words.allSatisfy { $0.urls.isEmpty } ? [.noLink] : found
    }

    // MARK: The clipboard

    /// Something that was copied and could be downloaded.
    public struct Copied: Equatable, Sendable {
        public var url: URL
        /// What the link said, if it was on a page.
        public var text: String?
        public init(url: URL, text: String? = nil) { self.url = url; self.text = text }
        /// It leads to a page with a video on it, and the video engine gets that.
        public var isVideo: Bool { MediaInspector.isVideoPage(url) || ContentFinder.video(at: url) != nil }
        /// What to ask for. The page of a video isn't worth anything by itself, and neither is one that only shows a file.
        public var offer: DownloadCenter.Offer {
            guard isVideo else {
                let file = ContentFinder.file(behind: url)
                return .init(request: RequestSpec(url: file ?? url), page: file == nil ? nil : url)
            }
            return .init(request: RequestSpec(url: url), name: (text.flatMap { $0.count > 2 ? FileNaming.flat($0) : nil } ?? "Video") + ".mp4", source: .tool(page: url, format: "", quality: "best", ext: "mp4"), page: url, needsTitle: true)
        }
        /// What to call it before anybody has asked for it.
        public var name: String {
            if let name = url.magnetName { return name }
            if url.isMagnet { return "Torrent" }
            let last = Links.fileName(at: url), text = text.flatMap { $0.count > 2 ? $0 : nil }
            if isVideo { return text ?? "Video" }
            if !(last as NSString).pathExtension.isEmpty { return FileNaming.sanitize(last) }
            if let text { return text }
            return last.count > 1 ? "\(url.host ?? "")/…/\(last)" : url.host ?? ""
        }
    }

    /// What is worth downloading of something that was copied: links to files, to videos, to file hosts that a link service knows, and
    /// to torrents. People copy addresses of ordinary pages all day long, and those are left alone. This goes by the address alone.
    /// Some links work only once, so nobody asks a server about them.
    /// - Parameters:
    ///   - html: the same piece of a web page as it was written, with all the addresses that nobody sees.
    ///   - isAsked: the user has opened a window for links, so it isn't about everything that they ever copy. Then an address without its
    ///     "https://" counts as well, a page that shows a file, and a post that may have a video in it.
    public static func copied(text: String?, html: Data?, settings: Settings, desk: ServiceDesk, isAsked: Bool = false) -> [Copied] {
        let files = Set(settings.categories.flatMap(\.extensions)).subtracting(settings.skipExtensions)
        // Next to a text there are always some pictures. And the address of one that a browser shows is mostly copied to be passed on, as that of a text is.
        let shown = Set(settings.category(id: "pictures").extensions + (isAsked ? [] : ["txt", "md"]))
        func isWorthIt(_ u: URL, isLoose: Bool) -> Bool {
            if u.isMagnet { return desk.isOpen }
            if !desk.services(for: u).isEmpty { return isAsked || !ServiceDesk.isForReading(u) }
            if ContentFinder.video(at: u) != nil || isAsked && (isPost(u) || ContentFinder.file(behind: u) != nil) { return true }
            let ending = FileNaming.fileType(of: fileName(at: u))
            return files.contains(ending) && (isLoose || !shown.contains(ending)) && !isAboutFile(u)
        }
        var seen = Set<URL>(), found: [Copied] = [], prose = 0
        // A card for more than that helps nobody. But whoever has opened a window for them wants them all.
        func add(_ u: URL, _ text: String?, isLoose: Bool) { if isAsked || found.count < 2000, isWorthIt(u, isLoose: isLoose), seen.insert(u).inserted { found.append(Copied(url: u, text: text)) } }
        if let text {
            let words = read(text), plain = words.flatMap { $0.urls }
            prose = words.reduce(0) { $1.urls.isEmpty ? $0 + $1.word.utf16.count + 1 : $0 }
            // Several addresses and nothing else are a list of things to get.
            plain.forEach { add($0, nil, isLoose: isAsked || prose == 0 && plain.count > 1) }
            // "old.files/rain.zip" can also be a file in a folder. macOS knows what websites can be called.
            if isAsked, plain.isEmpty, text.utf8.count < 20_000 { entered(text).filter { isWebsite($0.host ?? "") }.forEach { add($0, nil, isLoose: true) } }
        }
        if let html, let base = URL(string: "https://nowhere.invalid/") {
            let page = Links.text(of: html), scan = PageScan.html(page, at: base)
            for r in scan.references.filter({ $0.kind == .link || $0.kind == .media }) + scan.extras.filter({ $0.kind == .link }) where r.url.host != base.host {
                // Some file hosts keep the key to a file behind the "#".
                add(r.fragment.flatMap { url(r.url.absoluteString + "#" + $0) } ?? r.url, r.text?.trimmingCharacters(in: .whitespacesAndNewlines), isLoose: false)
            }
            if page.contains("magnet:?") { find(in: page.replacingOccurrences(of: "&amp;", with: "&")).filter(\.isMagnet).forEach { add($0, nil, isLoose: false) } }
        }
        // Whoever copies a long text isn't after a link that is somewhere in it.
        return isAsked || prose < 500 * (found.count + 1) ? found : []
    }

    /// Whether an address says by itself that there is something to download. Many don't, and could just as well lead to a page.
    public static func isDownload(_ url: URL, settings: Settings, desk: ServiceDesk) -> Bool { !copied(text: url.absoluteString, html: nil, settings: settings, desk: desk, isAsked: true).isEmpty }

    /// "rain.zip", also if the address goes on with "/download", as it does at SourceForge.
    fileprivate static func fileName(at url: URL) -> String {
        let last = FileNaming.last(of: url), before = url.deletingLastPathComponent().lastPathComponent
        return last.lowercased() == "download" && !(before as NSString).pathExtension.isEmpty ? before : last
    }

    /// "/wiki/File:Rain.ogg" and "/blob/main/rain.zip" are pages about a file, and "/rain.zip/" is a folder. The extension has the same rule, see files.js.
    static func isAboutFile(_ url: URL) -> Bool { url.hasDirectoryPath || url.path.range(of: #"/[^/\d:.]{2,30}:[^/]+$|/blob/"#, options: .regularExpression) != nil }

    /// A single post on a site where those often have a video in them. The address doesn't say whether this one has.
    private static func isPost(_ url: URL) -> Bool { MediaInspector.isVideoPage(url) && ((url.host ?? "") + url.path).range(of: posts, options: .regularExpression) != nil }
    private static let posts = #"(?i)^(?:(?:www|m|mobile|old|new)\.)?(?:(?:x|twitter)\.com/\w+/status/\d|reddit\.com/(?:r|u|user)/[^/]+/(?:comments|s)/\w|instagram\.com/(?:[^/]+/)?(?:p|reels?)/\w|facebook\.com/(?:(?:reel|share|watch)/|.+/(?:posts|videos)/)\w|linkedin\.com/(?:posts|feed/update)/\w|pinterest\.com/pin/\d|(?:[\w-]+\.)?tumblr\.com/(?:[\w-]+/)?(?:post/)?\d{6}|tiktok\.com/t/\w|v[mt]\.tiktok\.com/\w|twitch\.tv/[^/]+/clip/\w|youtube\.com/clip/\w|(?:vk\.com|ok\.ru)/(?:video|clip)[-/]?\d|soundcloud\.com/(?!(?:you|discover|search|charts|settings)/)[^/]+/(?!sets/|likes|tracks|albums|reposts|comments|follow)\w)"#

    private static func isWebsite(_ host: String) -> Bool {
        // Nobody writes one with capitals. "Rain.app/Contents/icon.png" is a file on this Mac.
        guard host == host.lowercased(), let match = sites?.firstMatch(in: host, range: NSRange(host.startIndex..., in: host)) else { return false }
        return match.range.length == host.utf16.count
    }
    private static let sites = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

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
        let page = PageScan.html(text, at: URL(string: "https://nowhere.invalid/")!)
        return (page.references + page.extras.filter { $0.kind == .link }).map(\.url).filter { $0.host != "nowhere.invalid" && seen.insert($0).inserted }.map { .init(request: RequestSpec(url: $0)) }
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
                // Exactly this one, so "[01-12]" belongs to its name.
                if let url = url(line), isOurs(url) { current = .init(request: RequestSpec(url: url)) }
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch line[..<colon].lowercased() {
            case "referer":
                current!.request.referrer = value
                // This can be opened from the list, so it has to be a web page and nothing else.
                current!.page = url(value).flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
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
