import Foundation
import SystemConfiguration

/// What can be told about an address without asking anybody, and what the little that a server says about a file means.
/// The search in ContentFinder.swift goes by this.
extension ContentFinder {
    // MARK: Files

    static let kinds: [String: Kind] = {
        let list: [(Kind, String)] = [
            (.video, "mp4 m4v mov webm mkv avi wmv flv f4v mpg mpeg m2v mts m2ts 3gp 3g2 ogv vob rm rmvb asf divx mxf"),
            (.audio, "mp3 m4a m4b m4r aac flac wav ogg oga opus wma aif aiff aifc weba alac mid midi ape wv mka amr ac3 dts caf"),
            (.picture, "jpg jpeg jpe jfif png apng gif webp avif heic heif svg bmp tif tiff ico psd raw cr2 cr3 nef arw dng orf jxl jp2"),
            (.document, "pdf doc docx docm xls xlsx xlsm xlsb ppt pptx pptm pps ppsx rtf txt md csv tsv epub mobi azw azw3 fb2 djvu djv cbz cbr chm ps eps tex xps pages numbers key odt ods odp odg"),
            (.archive, "zip rar 7z tar gz tgz bz2 tbz tbz2 xz txz zst lz lzma cab arj lha sit sitx ace z"),
            (.program, "dmg pkg mpkg xip iso img exe msi msix appx apk xapk aab ipa deb rpm appimage snap flatpak jar bin run vsix crx xpi"),
            (.other, "torrent metalink srt vtt ass sub ttf otf ttc stl obj fbx blend glb gltf 3mf step stp dwg dxf ai indd sketch xd fig ova ovf vmdk vdi vhd vhdx qcow2 gguf safetensors onnx pt ckpt h5 parquet sqlite nes sfc smc gba nds rom unitypackage gpx kml kmz geojson ics vcf nupkg whl gem"),
        ]
        return Dictionary(list.flatMap { kind, words in words.split(separator: " ").map { (String($0), kind) } }) { first, _ in first }
    }()

    static func kind(of url: URL) -> Kind? { kind(named: FileNaming.last(of: url)) }

    /// Also knows the parts of a large archive: "film.7z.001", "film.r00", "film.z01".
    static func kind(named name: String) -> Kind? {
        let name = name as NSString, ext = name.pathExtension.lowercased()
        if let kind = kinds[ext] { return kind }
        let digits = ["r", "z"].contains(ext.prefix(1)) ? ext.dropFirst() : ext[...]
        guard (2...3).contains(digits.count), digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return digits.count < ext.count ? .archive : kinds[(name.deletingPathExtension as NSString).pathExtension.lowercased()].map { _ in .archive }
    }

    struct Verdict: Equatable {
        var kind: Kind
        var name: String
        /// The name comes from a title, so others can have the same.
        var hasTitle = false
    }

    /// What a file is and what to call it, going by its address and by what a page, a browser or a server says about it.
    /// Nil if nothing in all that sounds like a file.
    /// - Parameters:
    ///   - wanted: the name that the page asks for.
    ///   - title: used for files whose own name says nothing, like "720.mp4".
    ///   - isOffered: the page has a link to it. Then it is a file whatever is in it, unless the server shows a page.
    static func judge(_ url: URL, type: String? = nil, disposition: String? = nil, wanted: String? = nil, title: String? = nil, isOffered: Bool = false) -> Verdict? {
        let mime = bare(type)
        // "get.php?file=report.pdf"
        let given = [disposition, wanted, kind(of: url) == nil ? fileName(in: url.query) : nil].lazy.compactMap { $0 }.first { !$0.isEmpty }
        // "film.7z.001" is all there is to that name. A type would only add another "7z".
        let plain = FileNaming.name(disposition: given, url: url, mime: nil)
        if kind(named: plain) == .archive, kinds[(plain as NSString).pathExtension.lowercased()] == nil { return isPage(mime) || isMessage(mime) ? nil : Verdict(kind: .archive, name: plain) }
        var name = isVague(mime) ? plain : FileNaming.name(disposition: given, url: url, mime: mime)
        // The end of a site's name isn't a type: "https://something.ai/".
        let isNamed = given != nil || !isVague(mime) || !["", "/"].contains(FileNaming.last(of: url))
        let ext = isNamed ? (name as NSString).pathExtension.lowercased() : "", said = kinds[ext], told = kind(ofType: mime)

        /// "data.json" is one, while an answer in that format to "/download/7" says what went wrong.
        let isMeant = isOffered && (!ext.isEmpty && !GrabPlan.pages.contains(ext) && !ext.allSatisfy(\.isNumber) && url.pathExtension.lowercased() == ext || wanted.map { !($0 as NSString).pathExtension.isEmpty } == true)
        // A page or a message, unless the server or the page insists that this is a file.
        if isPage(mime) { return disposition != nil || isOffered && ["html", "htm"].contains(ext) && wanted != nil ? Verdict(kind: said ?? .document, name: name) : nil }
        if isMessage(mime), said.map({ $0 != .document && $0 != .other && ext != "svg" }) ?? true { return disposition != nil || said == nil && isMeant ? Verdict(kind: said ?? .document, name: name) : nil }
        let isUnknown = told == nil && said == nil
        guard !isUnknown || disposition != nil || isBinary(mime) || isMeant && !mime.isEmpty else { return nil }
        var kind = told ?? said ?? (mime.hasPrefix("text/") ? .document : .other)

        if let told, let right = FileNaming.preferredExtension(mime).map({ $0 == "jpeg" ? "jpg" : $0 }) {
            func rename() { name = (said == nil ? name : (name as NSString).deletingPathExtension) + "." + right }
            switch (told, said) {
            case (.video, .audio?): kind = .audio // an M4A is an MP4 without a picture, and many servers don't know the difference
            case (.audio, .video?): if ["mp4", "webm"].contains(ext) { rename() }
            case (.picture, .picture?): if family(ext) != family(right) { rename() }
            case (.video, .video?): if [ext, right].sorted() == ["mp4", "webm"] { rename() }
            // "application/zip" is also what servers say about a .docx or an .epub.
            case (.archive, .document?), (.archive, .program?), (.archive, .other?), (.program, _?), (.other, _?), (.document, .other?): kind = said ?? told
            case (_, let said?) where said == told: break
            default: if ext != right { rename() }
            }
        }
        if given == nil, let title, let rest = remains(of: (name as NSString).deletingPathExtension) {
            // The number in "720.mp4" is worth keeping. The one in "/download/8123" is only good for the site.
            let isMedia = kind == .video || kind == .audio
            if isMedia || isOffered { return Verdict(kind: kind, name: file(title + (rest.isEmpty || !isMedia ? "" : " " + rest), (name as NSString).pathExtension), hasTitle: true) }
        }
        return Verdict(kind: kind, name: name)
    }

    /// A title as the name of a file. Slashes in it are punctuation, not folders, and the full stop at its end isn't wanted twice.
    static func file(_ title: String, _ ext: String) -> String {
        var name = FileNaming.visible(title).replacingOccurrences(of: "/", with: "-")
        while let last = name.last, last == "." || last.isWhitespace { name.removeLast() }
        return FileNaming.sanitize((name.isEmpty ? "download" : name) + (ext.isEmpty ? "" : "." + ext))
    }

    static func bare(_ type: String?) -> String { type?.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? "" }

    /// "a file", as servers put it when they don't know which.
    static func isBinary(_ mime: String) -> Bool { ["application/octet-stream", "binary/octet-stream", "application/binary", "application/force-download", "application/download", "application/x-download"].contains(mime) }
    static func isVague(_ mime: String) -> Bool { isBinary(mime) || ["", "text/plain", "application/unknown", "application/x-unknown", "unknown/unknown", "*/*"].contains(mime) }
    static func isPage(_ mime: String) -> Bool { mime == "text/html" || mime == "application/xhtml+xml" }
    /// Written for programs. If this comes instead of a video or an archive, it says what went wrong.
    static func isMessage(_ mime: String) -> Bool { mime.hasSuffix("json") || mime.hasSuffix("javascript") || mime == "text/css" || ["application/xml", "text/xml", "application/x-protobuf"].contains(mime) }

    private static func kind(ofType mime: String) -> Kind? {
        for (start, kind) in [("video/", Kind.video), ("audio/", .audio), ("image/", .picture)] where mime.hasPrefix(start) { return kind }
        if mime == "application/ogg" { return .audio }
        if mime == "application/x-executable" { return .program }
        guard !isVague(mime), !isPage(mime), !isMessage(mime), let ext = FileNaming.preferredExtension(mime) else { return nil }
        return kinds[ext]
    }

    private static func family(_ ext: String) -> String { ["jpeg": "jpg", "jpe": "jpg", "jfif": "jpg", "tiff": "tif", "heif": "heic", "apng": "png"][ext] ?? ext }

    /// The name of a file among the parameters of an address.
    private static func fileName(in query: String?) -> String? {
        guard let query, query.utf8.count < 4000, query.contains(".") else { return nil }
        for part in query.split(separator: "&") {
            guard let value = part.split(separator: "=", maxSplits: 1).last, let text = String(value).removingPercentEncoding?.replacingOccurrences(of: "+", with: " ") else { continue }
            let name = (text.split(whereSeparator: { "/\\?;\"=".contains($0) }).last.map(String.init) ?? "").trimmingCharacters(in: .whitespaces)
            if kind(named: name) != nil, name.count > 4 { return name }
        }
        return nil
    }

    /// Nil if a name says something. Otherwise what is worth keeping of it: the number in "video_720p" or "3", but nothing
    /// of "a81bc81b-dead-4e5d-abff-90865d1e13b1", which only the site can make sense of.
    static func remains(of name: String) -> String? {
        let solid = name.filter { $0 != "-" && $0 != "_" }
        if solid.utf8.count >= 16, solid.allSatisfy(\.isHexDigit) { return "" }
        var rest: [Substring] = []
        for word in name.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            if word.allSatisfy(\.isNumber) || word.last == "p" && word.dropLast().allSatisfy(\.isNumber) { if word.count < 6 { rest.append(word) } }
            else if !dull.contains(String(word)), word.utf8.count < 8 || !word.allSatisfy(\.isHexDigit) { return nil }
        }
        // In the middle of a long number, a few digits mean nothing either.
        return name.count < 20 ? rest.joined(separator: " ") : ""
    }
    /// What a video could be called, going by its address: ".../angel-one-hls/master.m3u8" → "angel-one-hls".
    static func ownName(_ url: URL) -> String? {
        url.pathComponents.suffix(3).reversed().lazy.map { ($0 as NSString).deletingPathExtension }.first { $0.count > 3 && $0.count < 80 && remains(of: $0) == nil && $0.filter(\.isLetter).count > $0.count / 2 }
    }
    private static func words(_ s: String) -> Set<String> { Set(s.split(separator: " ").map(String.init)) }
    private static let dull = words("video videos movie clip audio sound track file files document attachment attachments export media stream master playlist index manifest main source src default original orig output out final download downloads downloader get getfile view play player content asset untitled unknown test hls dash mp4 mp3 m4a webm web mobile desktop high low medium hd sd hq lq fhd uhd 4k full h264 x264 hevc avc aac vp9 av1")

    /// What buttons say. It isn't the name of anything.
    static func isPhrase(_ text: String) -> Bool { text.lowercased().split(whereSeparator: { !$0.isLetter }).allSatisfy { phrases.contains(String($0)) || dull.contains(String($0)) } }
    private static let phrases = words("click here to this the a now link links free watch listen read more open show see pdf doc zip kb mb gb size of for in and or your our as save save as click tap version direct mirror herunterladen hier télécharger ici descargar aquí scarica baixar скачать download")

    /// "Photos (ZIP, 3 MB)" → "Photos"
    static func withoutRemarks(_ text: String) -> String {
        guard let last = text.last, last == ")" || last == "]", let open = text.lastIndex(of: last == ")" ? "(" : "["), open > text.startIndex, isPhrase(String(text[open...])) else { return text }
        return text[..<open].trimmingCharacters(in: .whitespaces)
    }

    /// "1080p60" → 1080
    static func height(_ label: String) -> Int? { label.hasPrefix("4K") ? 2160 : label.hasPrefix("8K") ? 4320 : label.contains("p") ? Int(label.prefix { $0.isNumber }) : nil }

    /// "(3) Some film - SiteName" → "Some film"
    static func clean(_ title: String, on page: URL) -> String {
        var text = FileNaming.visible(title).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if text.hasPrefix("("), let end = text.firstIndex(of: ")"), text[..<end].dropFirst().allSatisfy(\.isNumber) { text = text[text.index(after: end)...].trimmingCharacters(in: .whitespaces) }
        func plain(_ s: some StringProtocol) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }
        let site = plain(GrabPlan.domain(page.host?.lowercased() ?? "").split(separator: ".").first ?? "")
        let last = [" - ", " | ", " – ", " — ", " • ", " · ", " :: ", " on "].compactMap { text.range(of: $0, options: .backwards) }.max { $0.lowerBound < $1.lowerBound }
        if let last, site.count > 1, last.lowerBound > text.startIndex {
            let end = plain(text[last.upperBound...])
            if text[last] == " on " ? end == site : end.contains(site) { text = String(text[..<last.lowerBound]) }
        }
        return String(text.prefix(150))
    }

    // MARK: Contents

    static let playlist = "application/vnd.apple.mpegurl", manifest = "application/dash+xml"
    /// A stretch of a stream, which is of no use by itself. The other can be one too, but also a whole recording.
    static let piece = "piece", transport = "video/mp2t"

    /// What the beginning of a file says it is. "text/plain" is anything that can be read. Nil if there is no telling.
    static func contents(_ start: Data) -> String? {
        let b = [UInt8](start.prefix(4096))
        func has(_ word: String, at i: Int = 0) -> Bool { b.dropFirst(i).starts(with: word.utf8) }
        guard b.count >= 4 else { return b.isEmpty ? nil : "text/plain" }
        if has("ftyp", at: 4) {
            for (brand, type) in [("M4A", "audio/mp4"), ("M4B", "audio/mp4"), ("qt", "video/quicktime"), ("hei", "image/heic"), ("mif1", "image/heic"), ("avif", "image/avif")] where has(brand, at: 8) { return type }
            return "video/mp4"
        }
        if ["styp", "moof", "sidx"].contains(where: { has($0, at: 4) }) { return piece }
        if b.count > 376, b[0] == 0x47, b[188] == 0x47, b[376] == 0x47 { return transport }
        if ["moov", "mdat", "wide"].contains(where: { has($0, at: 4) }) { return "video/quicktime" }
        if b.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) { return String(decoding: b.prefix(64), as: UTF8.self).contains("webm") ? "video/webm" : "video/x-matroska" }
        if has("RIFF") { return has("WAVE", at: 8) ? "audio/wav" : has("AVI ", at: 8) ? "video/x-msvideo" : has("WEBP", at: 8) ? "image/webp" : nil }
        if b[0] == 0xFF, b[1] >= 0xE0, b[1] < 0xFE { return b[1] & 6 == 0 ? "audio/aac" : "audio/mpeg" }
        for (word, type) in [("ID3", "audio/mpeg"), ("fLaC", "audio/flac"), ("OggS", "audio/ogg"), ("MThd", "audio/midi"), ("FLV", "video/x-flv"), ("%PDF", "application/pdf"), ("PK\u{3}\u{4}", "application/zip"),
                             ("Rar!", "application/vnd.rar"), ("7z", "application/x-7z-compressed"), ("BZh", "application/x-bzip2"), ("GIF8", "image/gif"), ("xar!", "application/x-xar"), ("MZ", "application/x-msdownload"), ("{\\rtf", "application/rtf")] where has(word) { return type }
        for (word, type) in [([0x1F, 0x8B], "application/gzip"), ([0xFD, 0x37, 0x7A, 0x58], "application/x-xz"), ([0xFF, 0xD8, 0xFF], "image/jpeg"), ([0x89, 0x50, 0x4E, 0x47], "image/png"), ([0, 0, 1, 0xBA], "video/mpeg"),
                             ([0x30, 0x26, 0xB2, 0x75], "video/x-ms-asf"), ([0xD0, 0xCF, 0x11, 0xE0], "application/msword"), ([0x7F, 0x45, 0x4C, 0x46], "application/x-executable"), ([0xCF, 0xFA, 0xED, 0xFE], "application/x-executable"), ([0xCA, 0xFE, 0xBA, 0xBE], "application/x-executable")] as [([UInt8], String)] where b.starts(with: word) { return type }

        let text = String(decoding: b, as: UTF8.self).drop { $0.isWhitespace || $0 == "\u{FEFF}" }
        if text.hasPrefix("#EXTM3U") { return playlist }
        // The second is Vimeo's own.
        if text.prefix(2000).contains("<MPD") || text.hasPrefix("{") && text.contains("\"clip_id\"") { return manifest }
        let first = text.prefix(300).lowercased()
        if ["<!doctype html", "<html", "<head>", "<body"].contains(where: first.contains) { return "text/html" }
        return b.contains { $0 < 9 || $0 > 13 && $0 < 32 && $0 != 27 } ? nil : "text/plain"
    }

    // MARK: Addresses

    /// The same for all addresses of one file: with and without encryption, "www.", a place on the page, an advertiser's
    /// mark or a signature that runs out.
    static func key(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return url.absoluteString }
        var host = parts.host?.lowercased() ?? ""
        if host.hasPrefix("www.") { host.removeFirst(4) }
        if host.hasSuffix("wikimedia.org") || host.hasSuffix("wikipedia.org"), let name = wikiFile(url) { return "wikimedia/" + name }
        if let port = parts.port, port != 80, port != 443 { host += ":\(port)" }
        // Without a file's name, a signature may be all that tells two of them apart.
        let items = parts.queryItems ?? [], extra = kind(of: url) != nil || isPlaylist(url) ? signature(in: items) : []
        // Podcasts are fetched by way of those who count listeners, who all add something of their own.
        if kind(of: url) == .audio, parts.path.split(separator: "/").contains(where: { $0.utf8.count == 36 && UUID(uuidString: String($0)) != nil }) { return host + parts.path }
        parts.queryItems = parts.queryItems.map { _ in items.filter { !extra.contains($0.name) && !$0.name.lowercased().hasPrefix("utm_") && !marks.contains($0.name.lowercased()) }.sorted { ($0.name, $0.value ?? "") < ($1.name, $1.value ?? "") } }
        let query = parts.percentEncodedQuery ?? ""
        return host + (parts.path.isEmpty ? "/" : parts.path) + (query.isEmpty ? "" : "?" + query)
    }

    /// The parameters that only say who may fetch a file, and until when. They are new on every visit. "v=2" and "token=x" by
    /// themselves can also be what tells two files apart, so they only count as part of a whole signature.
    static func signature(in items: [URLQueryItem]) -> Set<String> {
        let names = Dictionary(items.map { ($0.name.lowercased(), $0) }) { first, _ in first }
        func has(_ list: String...) -> Bool { list.allSatisfy { names[$0] != nil } }
        var found: Set<String> = []
        func take(_ list: String) { for name in words(list) { if let item = names[name] { found.insert(item.name) } } }
        for start in ["x-amz-", "x-goog-"] where names[start + "signature"] != nil { found.formUnion(names.filter { $0.key.hasPrefix(start) }.map(\.value.name)) }
        if has("signature", "expires") || has("signature", "policy") { take("signature expires policy key-pair-id awsaccesskeyid googleaccessid ossaccesskeyid") }
        if has("sig", "se") { take("sig se sp sv sr st spr sip ske skoid sktid skt sks skv si") }
        take("hdnea hdnts hdntl __gda__")
        // A date and a secret.
        func value(_ name: String) -> String { names[name]?.value ?? "" }
        let end = ["expires", "expire", "expiry", "exp", "e", "ttl", "validto", "deadline", "wstime", "txtime", "t"].first { value($0).utf8.count >= 8 && value($0).utf8.count <= 13 && value($0).allSatisfy(\.isHexDigit) && value($0).contains(where: \.isNumber) }
        let secret = ["token", "hash", "hmac", "md5", "sig", "sign", "signature", "st", "h", "s", "auth", "key", "wssecret", "txsecret", "verify"].first { value($0).utf8.count >= 12 }
        if let end, let secret { take(end + " " + secret) }
        return found
    }

    /// Wikipedia and its sisters have the same file in many places: ".../commons/a/ab/Cat.jpg", ".../Special:Redirect/file/Cat.jpg".
    private static func wikiFile(_ url: URL) -> String? {
        let steps = url.path.split(separator: "/").map(String.init)
        guard let name = steps.last, kinds[(name as NSString).pathExtension.lowercased()] != nil else { return nil }
        return steps.count == 5 && steps[0] == "wikipedia" && steps[3].hasPrefix(steps[2]) || steps.dropLast().last == "file" ? name.replacingOccurrences(of: " ", with: "_") : nil
    }
    private static let marks = words("fbclid gclid dclid msclkid yclid igshid mc_cid mc_eid _ga _gl ref_src ref_url")

    /// The end of an address, from the number that only this video has. That stays the same on another server, or behind
    /// another signature: "/s=81f0/8f3a9c21/1.ts" → "8f3a9c21/1.ts". Without one, it takes all of it, and the website. Every
    /// video there can have a "stream_0" or a "1080p_5000k", so those say nothing.
    static func trail(_ url: URL) -> String {
        let steps = url.path.split(separator: "/").map(String.init)
        guard let i = steps.dropLast().lastIndex(where: { UUID(uuidString: $0) != nil || isRandom($0, 8) || $0.utf8.count > 8 && $0.allSatisfy { $0.isASCII && $0.isNumber } }) else { return GrabPlan.domain(url.host?.lowercased() ?? "") + url.path }
        return steps[i...].joined(separator: "/")
    }

    static func isPlaylist(_ url: URL) -> Bool { ["m3u8", "mpd"].contains(url.pathExtension.lowercased()) }

    /// A page that stands for a file, and the address of the file itself.
    static func file(behind url: URL) -> URL? {
        guard let host = url.host?.lowercased(), var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        let path = parts.percentEncodedPath, steps = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        func on(_ site: String) -> Bool { host == site || host.hasSuffix("." + site) }
        if on("github.com"), steps.count > 5, steps[3] == "blob" { parts.percentEncodedPath = (steps[0..<3] + ["raw"] + steps[4...]).joined(separator: "/"); return parts.url }
        if let r = path.range(of: "/-/blob/") { parts.percentEncodedPath = path.replacingCharacters(in: r, with: "/-/raw/"); return parts.url }
        if on("dropbox.com"), steps.count > 3, ["s", "scl"].contains(steps[1]), steps[2] != "fo" {
            parts.queryItems = (parts.queryItems ?? []).filter { $0.name != "dl" } + [URLQueryItem(name: "dl", value: "1")]
            return parts.url
        }
        if host == "drive.google.com" {
            func value(_ name: String) -> String? { parts.percentEncodedQueryItems?.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 } }
            // "/file/d/<its number>/view". With several accounts, the number of one is in there as well: "/file/u/1/d/…", "/u/1/uc?id=…".
            var way = steps
            if let u = way.firstIndex(of: "u"), way.count > u + 1 { way.removeSubrange(u...u + 1) }
            let id = way.count > 3 && way[1] == "file" && way[2] == "d" && !way[3].isEmpty ? way[3] : ["/open", "/uc"].contains(way.joined(separator: "/")) ? value("id") : nil
            // Files that were shared long ago only open with the key that is in the link.
            return id.flatMap { URL(string: "https://drive.usercontent.google.com/download?id=\($0)&export=download&confirm=t" + (value("resourcekey").map { "&resourcekey=" + $0 } ?? "")) }
        }
        // Wikipedia and its sisters: "/wiki/File:Cat.jpg", in any language.
        if ["wikimedia.org", "wikipedia.org"].contains(where: on), steps.count == 3, steps[1] == "wiki", let colon = steps[2].firstIndex(of: ":") {
            let name = String(steps[2][steps[2].index(after: colon)...])
            guard kinds[(name as NSString).pathExtension.lowercased()] != nil, !steps[2].hasPrefix("Special") else { return nil }
            parts.percentEncodedPath = "/wiki/Special:Redirect/file/" + name
            parts.query = nil
            return parts.url
        }
        return nil
    }

    /// For addresses that surely lead to a single video on a site that the video engine knows: the site and the number of
    /// the video, the way yt-dlp writes them.
    static func video(at url: URL) -> String? {
        guard var host = url.host?.lowercased() else { return nil }
        for start in ["www.", "m.", "music."] where host.hasPrefix(start) { host.removeFirst(start.count) }
        let steps = url.path.split(separator: "/").map(String.init), first = steps.first ?? "", second = steps.count > 1 ? steps[1] : ""
        func parameter(_ name: String) -> String? { URLComponents(url: url, resolvingAgainstBaseURL: true)?.queryItems?.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 } }
        func number(_ s: String?) -> String? { s.flatMap { !$0.isEmpty && $0.allSatisfy(\.isNumber) ? $0 : nil } }
        func named(_ site: String, _ id: String?) -> String? { id.flatMap { $0.isEmpty ? nil : site + ":" + $0 } }
        switch host {
        case "youtube.com", "youtube-nocookie.com":
            let id = first == "watch" ? parameter("v") : ["embed", "shorts", "live", "v"].contains(first) ? second : nil
            return id?.utf8.count == 11 && id != "videoseries" ? named("youtube", id) : nil
        case "youtu.be": return first.utf8.count == 11 ? named("youtube", first) : nil
        case "vimeo.com": return named("vimeo", steps.last(where: { number($0) != nil && $0.count > 5 }))
        case "player.vimeo.com": return first == "video" ? named("vimeo", number(second)) : nil
        case "dailymotion.com", "geo.dailymotion.com":
            // The engine passes on what follows the address in the page as well: "x8abcd\"><".
            let id = (first == "video" ? second : first == "embed" && steps.count > 2 ? steps[2] : parameter("video") ?? "").prefix { $0.isLetter || $0.isNumber }
            return named("dailymotion", String(id))
        case "dai.ly": return named("dailymotion", first)
        case "tiktok.com": return second == "video" && steps.count > 2 ? named("tiktok", number(steps[2])) : nil
        case "twitch.tv": return first == "videos" ? named("twitchvod", number(second).map { "v" + $0 }) : nil
        case "clips.twitch.tv", "streamable.com", "fb.watch": return first.count > 4 ? named(host, first) : nil
        case "facebook.com": return named("facebook", first == "watch" ? parameter("v") : steps.contains("videos") ? number(steps.last) : nil)
        case "instagram.com": return ["reel", "tv"].contains(first) ? named("instagram", second) : nil
        case "bilibili.com": return first == "video" && second.hasPrefix("BV") ? named("bilibili", second) : nil
        case "rumble.com": return first.hasPrefix("v") && first.hasSuffix(".html") ? named("rumble", first) : nil
        case "ted.com": return first == "talks" && !second.isEmpty ? named("ted", second) : nil
        default: return nil
        }
    }

    /// Whether a page inside the page could have a player on it.
    static func mayPlay(_ url: URL) -> Bool {
        if video(at: url) != nil || MediaInspector.isVideoPage(url) { return true }
        let text = (url.host ?? "").lowercased() + url.path.lowercased()
        return ["embed", "player", "video", "watch", "play", "media", "stream", "vod", "clip", "episode", "track", "podcast", "audio", "live", "film", "movie", "/e/", "/v/"].contains { text.contains($0) }
    }

    /// Advertisers, statistics and small helpers that half the web loads. There is never anything of the page's own there.
    static func isNoise(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return true }
        return isKnownNoise(host) || ["pixel", "analytics", "stats", "metrics", "telemetry", "ads", "adserver"].contains(host.split(separator: ".").first.map(String.init) ?? "")
    }
    /// Only those that are on the list. Anybody can call a server of their own "ads".
    static func isKnownNoise(_ host: String) -> Bool {
        let parts = host.lowercased().split(separator: ".")
        return (2...4).contains { noise.contains(parts.suffix($0).joined(separator: ".")) }
    }
    private static let noise = words("""
    googletagmanager.com google-analytics.com googlesyndication.com googleadservices.com doubleclick.net googletagservices.com adservice.google.com connect.facebook.net platform.twitter.com syndication.twitter.com platform.linkedin.com ads.linkedin.com \
    licdn.com ct.pinterest.com assets.pinterest.com analytics.tiktok.com hotjar.com bat.bing.com clarity.ms scorecardresearch.com quantserve.com chartbeat.com chartbeat.net newrelic.com nr-data.net segment.com segment.io mixpanel.com amplitude.com fullstory.com \
    intercom.io intercomcdn.com crisp.chat tawk.to zdassets.com onetrust.com cookielaw.org cookiebot.com trustarc.com consensu.org usercentrics.eu recaptcha.net hcaptcha.com challenges.cloudflare.com cloudflareinsights.com stripe.com paypal.com paypalobjects.com \
    disqus.com disquscdn.com taboola.com outbrain.com criteo.com criteo.net adnxs.com rubiconproject.com pubmatic.com openx.net casalemedia.com amazon-adsystem.com adsafeprotected.com moatads.com teads.tv optimizely.com sentry.io sentry-cdn.com bugsnag.com \
    datadoghq-browser-agent.com typekit.net fonts.googleapis.com fonts.gstatic.com fontawesome.com addthis.com sharethis.com addtoany.com stats.wp.com pixel.wp.com gravatar.com demdex.net omtrdc.net adobedtm.com everesttech.net tiqcdn.com mathtag.com rlcdn.com \
    mc.yandex.ru top-fwz1.mail.ru cdnjs.cloudflare.com code.jquery.com polyfill.io accounts.google.com apis.google.com translate.google.com
    """)

    /// What programs mention without having a use for it: their license, their manual, the source of other programs, and
    /// the buttons they draw.
    static func isRemark(_ url: URL) -> Bool {
        guard let kind = kind(of: url) else { return url.path.contains("/blob/") }
        return kind == .picture || kind == .other || ["txt", "md"].contains(url.pathExtension.lowercased())
    }

    /// The well-known parts that many pages are built from.
    static func isLibrary(_ script: URL) -> Bool {
        let name = script.lastPathComponent.lowercased()
        return ["jquery", "bootstrap", "polyfill", "react", "angular", "vue", "vendor", "lodash", "modernizr", "analytics", "gtag", "gtm", "recaptcha", "fontawesome", "webpack", "runtime", "framework", "sentry", "gsap", "swiper", "slick", "popper", "mathjax", "wp-emoji", "comment-reply", "cookie"].contains { name.hasPrefix($0) }
    }

    private static func spoken(_ text: String) -> Set<String> { Set(SiteGrabber.words(in: String(text.prefix(3000)))) }
    private static func steps(_ url: URL) -> [String] { url.path.split(separator: "/").map(String.init) }
    /// "8123", "8f3a9c": a number that the site has for something.
    private static func isNumber(_ step: String) -> Bool { step.contains(where: \.isNumber) && (step.allSatisfy(\.isNumber) || step.utf8.count >= 6 && !step.contains(".") && step.filter(\.isNumber).count * 4 > step.count) }

    /// The way to a file, possibly with a page in between.
    static func saysDownload(_ url: URL, _ text: String?) -> Bool {
        !spoken(url.path + " " + (url.query ?? "")).isDisjoint(with: ["download", "downloads", "dl"]) || text.map { t in ["download", "herunterladen", "télécharger", "descargar", "scarica", "baixar", "скачать", "下载", "下載", "ダウンロード", "다운로드", "indir", "pobierz"].contains { t.lowercased().contains($0) } } == true
    }

    /// Whether this ends like a file of a kind that nobody has heard of.
    static func isUnusual(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return !GrabPlan.isPage(url) && ext.utf8.count < 10 && !["js", "css", "map", "com", "org", "net"].contains(ext)
    }

    /// Whether a link's text says what is behind it: "PDF", "Download MP3", "Annual report (PDF, 2 MB)". In the middle of a long
    /// sentence, it is about something else.
    private static func namesType(_ text: String) -> Bool {
        let words = SiteGrabber.words(in: text).filter { types.contains($0) || !$0.contains(where: \.isNumber) && !["kb", "mb", "gb"].contains($0) }
        return (words.count > 6 ? [words[0], words[words.count - 1]] : words).contains(where: types.contains)
    }
    /// Those that hardly mean anything else.
    private static let types = words("pdf docx xlsx pptx epub mobi zip rar 7z mp3 m4a flac wav mp4 mkv avi webm dmg exe msi apk csv")

    /// Whether there could be a file behind a link that doesn't name one.
    static func mayBeFile(_ url: URL, _ text: String?) -> Bool {
        let words = spoken(url.path + " " + (url.query ?? ""))
        if saysDownload(url, text) || text.map(namesType) == true || !words.isDisjoint(with: ["downloader", "attachment", "attachments", "getfile", "export", "blob", "raw", "pdf", "mp3", "mp4", "zip", "epub"]) { return true }
        // "/files/12", but not "/files/settings".
        return !words.isDisjoint(with: ["file", "files"]) && (steps(url).last.map(isNumber) ?? false || url.query?.contains(where: \.isNumber) == true)
    }

    /// Whether data about a video or a list of videos could be behind an address that is only written in a script:
    /// "/api/video/42", "/player/config?id=42", "/media/42/playlist".
    static func mayListMedia(_ url: URL) -> Bool {
        let steps = steps(url), media: Set<String> = ["playlist", "playlists", "manifest", "player", "video", "videos", "media", "audio", "stream", "streams", "source", "sources", "track", "tracks", "episode", "episodes", "embed", "hls", "dash", "m3u8", "mpd", "vod"]
        guard let last = steps.last, !spoken(url.path + " " + (url.query ?? "")).isDisjoint(with: media) else { return false }
        return isNumber(last) || !spoken(last).isDisjoint(with: media.union(["config", "info", "data", "details", "meta", "metadata", "json", "options", "settings", "urls", "url", "list", "all"]))
    }

    /// Whether looking could already be too much: the link may only work once, or fetching from it may cost something.
    static func isPrecious(_ url: URL, _ text: String?) -> Bool {
        let host = url.host?.lowercased() ?? "", path = url.path.lowercased(), steps = steps(url), items = URLComponents(url: url, resolvingAgainstBaseURL: true)?.queryItems ?? []
        if let text, costsSomething(text) { return true }
        if host.hasSuffix("google.com") || host.hasSuffix("googleusercontent.com") || host.hasSuffix("dropbox.com") { return false }
        if items.contains(where: { ["confirm", "pay", "price", "credits"].contains($0.name.lowercased()) }) || steps.contains(where: { $0.lowercased() == "premium" }) { return true }
        // What is there for everybody, or for some time, can be asked about. So can every version of a program's source.
        if ["cdn", "static", "assets", "media", "images", "img", "storage", "uploads", "s3"].contains(where: { host.hasPrefix($0) }) || ["amazonaws.com", "cloudfront.net", "githubusercontent.com", "akamaized.net", "fastly.net", "website-files.com", "shopify.com"].contains(where: { host.hasSuffix($0) }) { return false }
        if ["/wp-content/", "/uploads/", "/assets/", "/static/", "/releases/download/", "/commit/", "/commits/", "/tree/", "/blob/", "/raw/"].contains(where: path.contains) { return false }
        let signature = signature(in: items), secrets = steps.dropLast(kind(of: url) == nil ? 0 : 1) + items.filter { !signature.contains($0.name) }.compactMap(\.value)
        let isDoor = !spoken(url.path + " " + items.map(\.name).joined(separator: " ")).isDisjoint(with: ["download", "downloads", "dl", "get", "token", "ticket", "order", "orders", "link", "access", "secure", "protected", "claim", "once", "temp", "tmp", "key", "code"])
            || (steps + items.map(\.name)).contains { ["d", "t"].contains($0.lowercased()) }
        return secrets.contains { isRandom($0, isDoor ? 6 : 16) }
    }

    /// "Download (5 credits)", "Herunterladen (kostet 3 Punkte)", "下载 (扣除 10 积分)" or "Скачать (5 ₽)".
    private static func costsSomething(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.generalCategory == .currencySymbol } || !spoken(SiteGrabber.plain(text)).isDisjoint(with: prices)
            || text.range(of: #"(?i)\d\s?(?:元|円|원|руб|zł|(?:kr|eur|usd|chf|tl)\b)"#, options: .regularExpression) != nil || ["积分", "積分", "金币", "金幣", "扣除", "付费", "付費", "购买", "購買", "ポイント", "コイン", "クレジット", "有料", "購入", "포인트", "코인", "크레딧", "유료", "구매"].contains(where: text.contains)
    }
    private static let prices = Set(("credit credits coin coins points premium costs buy purchase kredit kredite guthaben punkte punkten münzen muenzen kostet kosten kaufen kostenpflichtig jetons coûte acheter payant créditos puntos monedas cuesta comprar pontos moedas custa pago "
        + "crediti punti monete acquista compra pagamento punten kost kopen kredyty kredytów punkty punktów monety kosztuje kup płatne kredi puan jeton satın ücretli кредит кредита кредитов кредиты балл балла баллов баллы монет монеты очков стоит купить платно руб рублей")
        .split(separator: " ").map { SiteGrabber.plain(String($0)) })

    /// A long number that nobody could guess, such as "8f3a9c" or "dQw4w9WgXcQ". It goes back and forth between digits,
    /// capitals and small letters, which "BigBuckBunny_124" doesn't.
    private static func isRandom(_ text: String, _ least: Int) -> Bool {
        let solid = text.filter { $0 != "-" && $0 != "_" }
        guard solid.utf8.count >= least, solid.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }), solid.contains(where: \.isNumber), solid.contains(where: \.isLetter) else { return false }
        let kinds = solid.map { $0.isNumber ? 0 : $0.isUppercase ? 1 : 2 }, turns = zip(kinds, kinds.dropFirst()).filter { a, b in a != b && !(a == 1 && b == 2) }.count
        return turns >= 2 && turns * 3 > solid.count && (solid.allSatisfy(\.isHexDigit) || solid.count >= 10)
    }

    /// Whether a name is a number that nothing else in the world has.
    private static func isUnique(_ name: String) -> Bool { UUID(uuidString: name) != nil || name.utf8.count >= 24 && name.allSatisfy(\.isHexDigit) && name.contains(where: \.isLetter) }

    // MARK: Pictures

    /// Pages have the same picture in several sizes, and show the smallest that will do.
    struct Version: Equatable {
        /// The same for all sizes of a picture.
        var same: String
        /// The larger the better. Something between, if the address doesn't say.
        var rank = 10_000
        /// In pixels, if the address tells both.
        var width: Int?
        var height: Int?
        /// Where the full picture should be. Some sites keep it in a place that follows from the address of a small one.
        var original: URL?
    }

    static func version(of url: URL) -> Version {
        if let original = original(of: url) { return Version(same: key(original), rank: .max, original: original) }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return Version(same: url.absoluteString) }
        var result = Version(same: ""), width: Int?, factor = 1

        /// Takes the size out of a name or a folder, and notes it. "print-20x30" is a size as well, but of something else, and
        /// "s01" and "w12" are numbers. Whatever is left of the name must still be a name.
        func strip(_ text: String, isFolder: Bool) -> String {
            var text = text
            func take(_ pattern: String, _ body: (Substring) -> Bool) {
                guard let r = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { return }
                let rest = text.replacingCharacters(in: r, with: "")
                if isFolder || rest.contains(where: { $0.isLetter || $0.isNumber }), body(text[r]) { text = rest }
            }
            func number(_ s: Substring) -> Int? { Int(s.drop { !$0.isNumber }.prefix { $0.isNumber }) }
            // "\d" would also find the digits of other scripts, which `Int` can't read.
            take(#"(?<![0-9a-z])[1-9][0-9]{1,4}x[1-9][0-9]{1,4}(?![0-9a-z])"#) { found in
                let size = found.lowercased().split(separator: "x").compactMap { Int($0) }
                guard size.count == 2, size.min()! >= 100 || size[0] == size[1] else { return false }
                (result.width, result.height) = (size[0], size[1])
                width = size.max()
                return true
            }
            take(#"^[1-9][0-9]{1,4}px-|(?<=[-_])(w[1-9][0-9]{2,4}|[1-9][0-9]{2,4}w|s[1-9][0-9]{1,4}-c[0-9]+)$"# + (isFolder ? "|^[swh][1-9][0-9]{2,4}(-[a-z0-9-]+)?$|^s[1-9][0-9]-c$" : "")) { width = number($0) ?? width; return true }
            take(#"@[1-4]x$"#) { factor = number($0) ?? 1; return true }
            take(#"(?<=[-_])(thumbs?|thumbnails?|tn|small|sm|medium|med|md|previews?|large|lg|xl|big|full|scaled|orig|originals?)$"# + (isFolder ? "|^(thumbs?|thumbnails?|small|medium|previews?|large|big|full|originals?)$" : "")) { word in
                let word = word.lowercased()
                result.rank = word.hasPrefix("t") ? 100 : word.hasPrefix("s") && word != "scaled" ? 200 : word.hasPrefix("m") || word.hasPrefix("p") ? 500 : word.hasPrefix("o") || word == "full" ? 100_000 : 1000
                return true
            }
            return text.trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        }
        var steps = parts.path.split(separator: "/").map(String.init)
        guard let last = steps.popLast() else { return Version(same: key(url)) }
        // "c_fill,w_300,h_200" and "width=300,quality=75" are orders to a program that makes the sizes.
        steps = steps.filter { step in
            guard step.range(of: #"^([a-z]{1,3}_[\w.:-]+)(,[a-z]{1,3}_[\w.:-]+)+$|^(w|h|width|height)[=_:]\d+(,.*)?$"#, options: .regularExpression) != nil else {
                // "rs:fit:700:0"
                guard step.range(of: #"^(rs|resize|size|s|w|h|q|quality|g|gravity|fit|crop|dpr|f|format|max)(:[a-z0-9.]+)+$"#, options: .regularExpression) != nil else { return true }
                width = step.split(separator: ":").compactMap { Int($0) }.filter { $0 >= 100 }.max() ?? width
                return false
            }
            width = step.split(separator: ",").first { $0.hasPrefix("w") }.flatMap { Int($0.drop { !$0.isNumber }) }
            return false
        }.map { strip($0, isFolder: true) }
        // "cat.jpg.webp" is another version of "cat.jpg".
        var name = (last as NSString).deletingPathExtension
        if kinds[(name as NSString).pathExtension.lowercased()] == .picture { name = (name as NSString).deletingPathExtension }
        let stem = strip(name, isFolder: false)
        if isUnique(stem) {
            // Wherever it is, it is that picture: ".../480/<number>.jpg", ".../1536/<number>.jpg".
            let size = steps.compactMap { Int($0) }.filter { (100...5000).contains($0) }.max()
            return Version(same: GrabPlan.domain(parts.host?.lowercased() ?? "") + "/" + stem, rank: size ?? width ?? result.rank, width: result.width, height: result.height)
        }
        let isNamed = kind(of: url) == .picture
        parts.queryItems = parts.queryItems?.filter { item in
            let name = item.name.lowercased(), value = item.value?.lowercased() ?? ""
            // With a program instead of a picture, one letter can mean anything: "image.php?c=12".
            guard isOrder(name, value), isNamed || !["c", "s", "f", "q"].contains(name) else { return true }
            if ["w", "width", "imwidth", "wid", "maxwidth", "max-width", "mw", "rw", "sw", "s"].contains(name) { width = Int(value) ?? width }
            return false
        }
        if let width { result.rank = width.multipliedReportingOverflow(by: factor).partialValue } else if factor > 1, result.rank == 10_000 { result.rank += factor }
        if factor > 1 { result.width = result.width.map { $0 * factor }; result.height = result.height.map { $0 * factor } }
        parts.path = "/" + (steps.filter { !$0.isEmpty } + [stem]).joined(separator: "/")
        result.same = key(parts.url ?? url)
        return result
    }

    /// Whether a parameter only says how large or in which format a picture is wanted: "w=300", "fm=webp", but not "f=cat.jpg".
    private static func isOrder(_ name: String, _ value: String) -> Bool {
        let isSize = !value.isEmpty && value.utf8.count <= 5 && value.allSatisfy { $0.isASCII && $0.isNumber }
        switch name {
        case "w", "width", "imwidth", "wid", "maxwidth", "max-width", "mw", "rw", "sw", "s", "h", "height", "imheight", "hei", "maxheight", "mh", "rh", "sh", "quality", "q", "qlt", "blur": return isSize
        case "c": return isSize && value.utf8.count <= 3
        case "f", "fm", "fmt", "format": return ["webp", "avif", "jpg", "jpeg", "pjpg", "png", "auto", "jxl"].contains(value)
        case "size", "resize", "downsize", "rect", "crop", "fit", "scale", "dpr", "ar": return value.utf8.count <= 30 && !value.contains("/") && (kinds[(value as NSString).pathExtension] == nil)
        case "auto", "ixlib", "ixid", "cs", "strip", "sharp", "impolicy": return true
        default: return false
        }
    }

    private static func original(of url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true), let host = parts.host?.lowercased() else { return nil }
        let path = parts.percentEncodedPath, steps = path.split(separator: "/").map(String.init)
        func moved(_ path: String, query: String? = nil) -> URL? { parts.percentEncodedPath = path; parts.percentEncodedQuery = query; return parts.url }
        func replacing(_ pattern: String, _ new: String) -> URL? { path.range(of: pattern, options: .regularExpression).flatMap { moved(path.replacingCharacters(in: $0, with: new), query: parts.percentEncodedQuery) } }

        // Programs that make small versions are told where the original is: "/_next/image?url=%2Fa.jpg&w=640".
        if let inner = parts.queryItems?.first(where: { ["url", "src", "image"].contains($0.name.lowercased()) })?.value, let target = PageScan.resolve(inner, url), kind(of: target) == .picture, target != url { return target }
        if let r = path.range(of: "http(s)?(://|:/|%3A%2F%2F)", options: [.regularExpression, .caseInsensitive]), let target = URL(string: String(path[r.lowerBound...]).removingPercentEncoding ?? ""), target.host != nil, kind(of: target) == .picture { return target }
        // MediaWiki: "/thumb/a/ab/Cat.jpg/120px-Cat.jpg". The original can also be a video or a document.
        if let i = steps.firstIndex(of: "thumb"), steps.count == i + 5, steps[i + 1].count == 1, steps[i + 2].count == 2, kinds[(steps[i + 3] as NSString).pathExtension.lowercased()] != nil {
            if host == "thumb.wikimedia.org" { parts.host = "upload.wikimedia.org" }
            return moved("/" + (steps[..<i] + steps[(i + 1)...(i + 3)]).joined(separator: "/"))
        }
        if path.contains("/wp-content/uploads/") { return replacing(#"-\d{2,5}x\d{2,5}(?=\.[a-z]+$)"#, "") }
        if host.hasSuffix(".wp.com"), parts.query != nil { return moved(path) }
        if host == "pbs.twimg.com", steps.first == "media", parts.queryItems?.contains(where: { $0.name == "name" && $0.value != "orig" }) == true {
            parts.queryItems = parts.queryItems?.map { $0.name == "name" ? URLQueryItem(name: "name", value: "orig") : $0 }
            return parts.url
        }
        if host == "i.pinimg.com" { return replacing(#"^/\d+x\d*(_RS)?/"#, "/originals/") }
        if host == "preview.redd.it", let name = steps.last, !name.contains("-") { return URL(string: "https://i.redd.it/" + name) }
        if host.hasSuffix(".googleusercontent.com") || host.hasSuffix(".bp.blogspot.com") { return replacing(#"/[swh][1-9]\d*(-[a-z0-9-]+)?/(?=[^/]+$)"#, "/s0/") ?? replacing(#"=[swh][1-9]\d*(-[a-z0-9-]+)?$"#, "=s0") }
        if host == "static.wixstatic.com", let r = path.range(of: "/v1/") { return moved(String(path[..<r.lowerBound])) }
        if host == "cdn.shopify.com" || path.contains("/cdn/shop/") { return replacing(#"_(\d+x\d*|x\d+|pico|icon|thumb|small|compact|medium|large|grande)(_crop_[a-z]+)?(@\dx)?(?=\.[a-z]+$)"#, "") }
        return nil
    }

    /// Icons, spacers and pictures that only count visitors.
    static func isDecoration(_ url: URL, width: Int?, height: Int?) -> Bool {
        let sizes = [width, height].compactMap { $0 }
        if let least = sizes.min(), let most = sizes.max(), least <= 2 || most <= 80 { return true }
        if isNoise(url) { return true }
        let steps = url.path.lowercased().split(separator: "/"), names = (steps.last.map { String($0) } ?? "" as String)
        if steps.dropLast().contains(where: { ["icons", "icon", "sprites", "emoji", "emojis", "smilies", "smileys", "spacer"].contains($0) }) { return true }
        let all = (names as NSString).deletingPathExtension.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init), spoken = all.filter { $0.contains(where: \.isLetter) }
        let empty: Set<String> = ["blank", "pixel", "transparent", "loading", "loader", "clear", "empty", "placeholder", "arrow", "button", "bullet", "spacer", "1x1", "gif"]
        // Photographs of an icon of fashion are JPEGs. The other icons hardly ever are.
        let isDrawn = !["jpg", "jpeg"].contains(url.pathExtension.lowercased())
        return isDrawn && spoken.contains { ["icon", "icons", "favicon", "sprite", "sprites", "spacer", "spinner", "emoji"].contains($0) } || !spoken.isEmpty && spoken.allSatisfy(empty.contains)
    }

    // MARK: Local addresses

    /// Whether a host is this Mac or something in the user's own network, going by its name or number alone.
    static func isLocal(_ host: String) -> Bool {
        let host = plain(host)
        if let number = number(host) { return isLocal(number) }
        // Names on the internet have a dot in them.
        return !host.contains(".") || [".localhost", ".local", ".localdomain", ".internal", ".intranet", ".lan", ".home", ".corp", ".private", ".home.arpa"].contains { host.hasSuffix($0) }
    }

    /// The same for the 4 or 16 bytes of an address.
    static func isLocal(_ b: [UInt8]) -> Bool {
        if b.count == 16 {
            // IPv4 in disguise.
            if b[..<10].allSatisfy({ $0 == 0 }), b[10] == b[11], b[10] == 0 || b[10] == 0xFF { return isLocal(Array(b[12...])) }
            if b.starts(with: [0, 0x64, 0xFF, 0x9B]) { return isLocal(Array(b[12...])) }
            if b.starts(with: [0x20, 0x02]) { return isLocal(Array(b[2..<6])) }
            return b[0] & 0xFE == 0xFC || b[0] == 0xFE && b[1] & 0x80 == 0x80 || b[0] == 0xFF
        }
        switch (b[0], b[1]) {
        case (0, _), (10, _), (127, _), (169, 254), (172, 16...31), (192, 168), (100, 64...127), (224..., _): return true
        case (192, 0): return b[2] == 0
        default: return false
        }
    }

    /// Whether a name leads into the user's own network after all. Anybody can point a name on the internet there.
    static func leadsHome(_ host: String) async -> Bool {
        let all = await addresses(of: host)
        // Some VPN apps give every name a made-up number, from here and from fc00::/18, and sort it out themselves.
        let isMadeUp = all.contains { $0.count == 4 && $0[0] == 198 && $0[1] & 0xFE == 18 }
        return all.contains { isLocal($0) && !(isMadeUp && $0.count == 16 && $0[0] == 0xFC && $0[1] == 0 && $0[2] < 0x40) }
    }

    /// The same, and nowhere else. What is in there can also have a number that is good for the whole internet, with the same beginning as this Mac's own.
    static func livesHome(_ host: String) async -> Bool {
        let all = await addresses(of: host), near = SocketAddress.ofThisMac.filter { $0.address.family == AF_INET6 && $0.address.bytes[8] & 0xE0 == 0x20 }.map { $0.address.bytes[8..<16] }
        return !all.isEmpty && all.allSatisfy { isLocal($0) || $0.count == 16 && near.contains($0[..<8]) }
    }

    /// Whether a name leads to 0.0.0.0 and nowhere else. That is what ad blockers for a whole network say about the names on their lists.
    static func leadsNowhere(_ host: String) async -> Bool {
        let all = await addresses(of: host)
        return !all.isEmpty && all.allSatisfy { $0.allSatisfy { $0 == 0 } }
    }

    /// Whether a host is this very Mac, going by its name or number alone as well.
    static func isThisMac(_ host: String) -> Bool {
        let host = plain(host)
        if let number = number(host) { return isThisMac(number) }
        return host == "localhost" || host.hasSuffix(".localhost") || host == (SCDynamicStoreCopyLocalHostName(nil) as String?).map { $0.lowercased() + ".local" }
    }
    private static func isThisMac(_ b: [UInt8]) -> Bool {
        // IPv4 in disguise.
        if b.count == 16, b[..<10].allSatisfy({ $0 == 0 }), b[10] == 0xFF, b[11] == 0xFF { return isThisMac(Array(b[12...])) }
        if b.allSatisfy({ $0 == 0 }) || (b.count == 4 ? b[0] == 127 : b.dropLast().allSatisfy { $0 == 0 } && b[15] == 1) { return true }
        return SocketAddress.ofThisMac.contains { _, own in own.bytes.dropFirst(b.count == 4 ? 4 : 8).prefix(b.count) == b[...] && own.family == (b.count == 4 ? AF_INET : AF_INET6) }
    }
    /// The same for what a name stands for.
    static func leadsHere(_ name: String) async -> Bool {
        let host = name.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return if isThisMac(host) { true } else { await addresses(of: host).contains(where: isThisMac) }
    }

    private static func plain(_ host: String) -> String {
        var host = host.lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        return String(host.prefix { $0 != "%" })
    }
    /// The 4 or 16 bytes of an address. Also takes the odd spellings, such as "127.1" and "2130706433".
    private static func number(_ host: String) -> [UInt8]? {
        var four = in_addr(), six = in6_addr()
        if inet_pton(AF_INET6, host, &six) == 1 { return withUnsafeBytes(of: &six) { Array($0) } }
        return inet_aton(host, &four) == 1 ? withUnsafeBytes(of: &four) { Array($0) } : nil
    }

    private static func addresses(of host: String) async -> [[UInt8]] {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .utility).async {
                var list: UnsafeMutablePointer<addrinfo>?, hints = addrinfo()
                hints.ai_socktype = SOCK_STREAM
                guard getaddrinfo(host, nil, &hints, &list) == 0 else { return done.resume(returning: []) }
                defer { freeaddrinfo(list) }
                var all: [[UInt8]] = [], next = list
                while let entry = next?.pointee {
                    if entry.ai_family == AF_INET { entry.ai_addr?.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { p in all.append(withUnsafeBytes(of: p.pointee.sin_addr) { Array($0) }) } }
                    if entry.ai_family == AF_INET6 { entry.ai_addr?.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p in all.append(withUnsafeBytes(of: p.pointee.sin6_addr) { Array($0) }) } }
                    next = entry.ai_next
                }
                done.resume(returning: all)
            }
        }
    }
}
