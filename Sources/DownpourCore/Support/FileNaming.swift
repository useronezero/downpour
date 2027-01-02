import Foundation
import UniformTypeIdentifiers

/// What a server says about a file, taken from its response headers.
public struct ResourceInfo: Equatable, Sendable {
    public var finalURL: URL
    public var total: Int64?
    public var mime: String?
    /// The name the server asked for, if it did.
    public var dispositionName: String?
    public var etag: String?
    public var lastModified: String?
    /// The server only gives the file to somebody of this name, and a page to browsers. Whoever asks again has to say the same.
    public var askedAs: String?

    public var suggestedName: String { FileNaming.name(disposition: dispositionName, url: finalURL, mime: mime) }
}

public enum FileNaming {
    // MARK: Content-Disposition

    /// Reads the file name out of a Content-Disposition header, following RFC 6266 plus the ways
    /// real servers get it wrong.
    public static func dispositionName(_ header: String?) -> String? {
        guard let header, !header.isEmpty else { return nil }
        // HTTP headers arrive decoded as Latin-1, but servers usually mean UTF-8. Older ones mean the character set of their country.
        let text = header.data(using: .isoLatin1).flatMap { String(data: $0, encoding: .utf8) }, parameters = parse(text ?? header)
        if let extended = parameters["filename*"] {
            let parts = extended.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
            if let name = parts.count == 3 ? Self.text(of: bytes(of: String(parts[2])), in: String(parts[0])) : extended.removingPercentEncoding, !name.isEmpty { return name }
        }
        guard var plain = parameters["filename"] else { return nil }
        if text == nil, let data = plain.data(using: .isoLatin1) { plain = Self.text(of: data) }
        // Quotes that were meant for a program, and not for the name: 'rain.zip', \"rain.zip\".
        for (open, close) in [("'", "'"), ("\"", "\""), ("\\\"", "\\\""), ("“", "”")] where plain.hasPrefix(open) && plain.hasSuffix(close) && plain.count > open.count + close.count { plain = String(plain.dropFirst(open.count).dropLast(close.count)) }
        if plain.isEmpty { return nil }
        if plain.hasPrefix("=?"), let decoded = mimeWords(plain) { return decoded }
        // "%20" in a plain filename is not standard, but it is common and browsers decode it.
        if plain.contains("%"), let decoded = plain.removingPercentEncoding { return decoded }
        return plain.range(of: "(?:%[0-9A-Fa-f]{2}){2}", options: .regularExpression) != nil ? Self.text(of: bytes(of: plain)) : plain
    }

    private static func parse(_ header: String) -> [String: String] {
        var result: [String: String] = [:]
        var i = header.startIndex
        // Skip the disposition type itself, unless the header starts straight with a parameter.
        if let semicolon = header.firstIndex(of: ";"), !header[..<semicolon].contains("=") { i = header.index(after: semicolon) }
        while i < header.endIndex {
            guard let equals = header[i...].firstIndex(of: "=") else { break }
            let key = header[i..<equals].trimmingCharacters(in: CharacterSet(charactersIn: "; \t")).lowercased()
            i = header.index(after: equals)
            while i < header.endIndex, header[i] == " " { i = header.index(after: i) }
            var value = ""
            if i < header.endIndex, header[i] == "\"" {
                i = header.index(after: i)
                while i < header.endIndex, header[i] != "\"" {
                    if header[i] == "\\", let next = header.index(i, offsetBy: 1, limitedBy: header.endIndex), next < header.endIndex,
                       header[next] == "\"" || header[next] == "\\" { i = next }
                    value.append(header[i])
                    i = header.index(after: i)
                }
                if i < header.endIndex { i = header.index(after: i) }
            } else {
                while i < header.endIndex, header[i] != ";" { value.append(header[i]); i = header.index(after: i) }
                value = value.trimmingCharacters(in: .whitespaces)
            }
            if !key.isEmpty, result[key] == nil { result[key] = value }
            while i < header.endIndex, header[i] == ";" || header[i] == " " { i = header.index(after: i) }
        }
        return result
    }

    /// What "%E9" and the like stand for.
    /// - Parameter mark: mails write "=E9".
    private static func bytes(of s: String, mark: Character = "%") -> Data {
        var bytes = Data(), rest = Array(s.utf8)[...]
        while let b = rest.popFirst() {
            let hex = rest.prefix(2).compactMap { Character(UnicodeScalar($0)).hexDigitValue }
            if b == mark.asciiValue, hex.count == 2 { bytes.append(UInt8(hex[0] * 16 + hex[1])); rest = rest.dropFirst(2) } else { bytes.append(b) }
        }
        return bytes
    }

    /// The letters that these bytes stand for.
    /// - Parameters:
    ///   - name: of the character set, if somebody says it. If not, and if it isn't UTF-8, macOS can mostly tell by the letters.
    ///   - language: which one it probably is.
    static func text(of data: Data, in name: String = "", language: String = language) -> String {
        // Whoever gives the name of an old one means what Windows has made of it, with a few more characters.
        let wide = ["iso-8859-1": "windows-1252", "gb2312": "gb18030", "gbk": "gb18030", "shift_jis": "cp932", "euc-kr": "cp949"][name.lowercased()] ?? name
        let code = CFStringConvertIANACharSetNameToEncoding(wide as CFString)
        if code != kCFStringEncodingInvalidId, let s = String(data: data, encoding: .init(rawValue: CFStringConvertEncodingToNSStringEncoding(code))) { return s }
        if let s = String(data: data, encoding: .utf8) { return s }
        var guess: NSString?
        _ = NSString.stringEncoding(for: data, encodingOptions: [.allowLossyKey: false, .likelyLanguageKey: language], convertedString: &guess, usedLossyConversion: nil)
        return guess as String? ?? data.map { String(UnicodeScalar($0)) }.joined()
    }

    /// Of the languages that the user reads, the first that used to have a character set of its own. Sites that still use one are mostly in that language, and then
    /// macOS can tell a few letters of it from a few in Greek.
    private static let language: String = {
        let old: Set = ["ar", "be", "bg", "cs", "el", "he", "hr", "hu", "ja", "ko", "pl", "ro", "ru", "sk", "sl", "th", "tr", "uk", "zh"]
        return Locale.preferredLanguages.map { String($0.prefix(2)) }.first(where: old.contains) ?? "en"
    }()

    /// `=?UTF-8?B?...?=`, as sent by some mail-derived servers. A long name comes in several of them.
    private static func mimeWords(_ s: String) -> String? {
        var all = Data(), rest = s[...], name: String?
        while let word = rest.range(of: #"=\?[^?]+\?[BbQq]\?[^?]*\?="#, options: .regularExpression) {
            let parts = rest[word].dropFirst(2).dropLast(2).split(separator: "?", omittingEmptySubsequences: false).map(String.init)
            guard let data = parts[1].uppercased() == "Q" ? bytes(of: parts[2].replacingOccurrences(of: "_", with: " "), mark: "=") : Data(base64Encoded: parts[2]) else { return nil }
            all += Data(rest[..<word.lowerBound].trimmingCharacters(in: .whitespaces).utf8) + data
            name = parts[0]; rest = rest[word.upperBound...]
        }
        return name.map { text(of: all + Data(rest.utf8), in: $0) }
    }

    // MARK: Choosing a name

    public static func name(disposition: String?, url: URL, mime: String?) -> String {
        // "Invoice 12/2025.pdf". Between two numbers, a slash is punctuation. Anywhere else, it is a folder on the server.
        if let disposition { return withExtension(sanitize(disposition.replacingOccurrences(of: #"(?<=\d)/(?=\d)"#, with: "-", options: .regularExpression)), mime: mime) }
        let last = last(of: url)
        if last == "/" || last.isEmpty {
            // Named after the site. ".com" is not a file type, so don't mistake it for one.
            let type = mime?.split(separator: ";").first.flatMap { preferredExtension($0.trimmingCharacters(in: .whitespaces).lowercased()) }
            return sanitize(url.host ?? "download") + (type.map { "." + $0 } ?? "")
        }
        return withExtension(sanitize(last), mime: mime)
    }

    /// The last part of an address, as people read it.
    static func last(of url: URL) -> String {
        var name = url.lastPathComponent
        // Older sites write theirs in the character set of their country, and `URL` then acts as if there were nothing.
        if name.isEmpty || name.contains("%"), let raw = url.path(percentEncoded: true).split(separator: "/").last, raw.removingPercentEncoding == nil { name = text(of: bytes(of: String(raw))) }
        // "rain.zip;jsessionid=0a1b2c", "photo.jpg;width=640"
        guard name.contains(";"), let end = name.range(of: #"(?:;[\w.-]+=[^;]*)+$"#, options: .regularExpression)?.lowerBound, looksReal(fileType(of: String(name[..<end]))) else { return name }
        return String(name[..<end])
    }

    /// Adds an extension when there isn't one, or when a script name like "download.php" hides the real type.
    static func withExtension(_ name: String, mime: String?) -> String {
        let ext = (name as NSString).pathExtension.lowercased(), isReal = looksReal(fileType(of: name))
        guard let mime = mime?.split(separator: ";").first.map({ $0.trimmingCharacters(in: .whitespaces).lowercased() }),
              let wanted = preferredExtension(mime) else { return name }
        // What can be played or looked at only opens with an ending that somebody knows, and "1080p" in "Rain.2026.1080p" is none.
        let isMedia = mime == "application/pdf" || ["video/", "audio/", "image/"].contains { mime.hasPrefix($0) }
        // And "rain-12.html" can be a script as well, if there is a file behind it.
        let isScript = scripts.contains(ext) || ["html", "htm"].contains(ext) && !mime.hasPrefix("text/") && ContentFinder.kinds[wanted] != nil
        if isReal && !isScript && (!isMedia || isKnown(fileType(of: name))) { return name }
        return (isScript ? (name as NSString).deletingPathExtension : name) + (name.hasSuffix(".") ? "" : ".") + wanted
    }
    private static func isKnown(_ ext: String) -> Bool { ContentFinder.kinds[ext] != nil || UTType(filenameExtension: ext)?.isDeclared == true }

    /// The ending that says what a file is, in small letters. That of a piece is in front of its number: "7z" in "film.7z.001". After any other word, a number says
    /// nothing: "Show.Title.101". Older archives have pieces called "film.r00" and "film.z01".
    static func fileType(of name: String) -> String {
        let name = name as NSString, ext = name.pathExtension.lowercased()
        guard ext.count == 3, ext.dropFirst().allSatisfy(\.isNumber) else { return ext }
        if let whole = ["r": "rar", "z": "zip"][ext.prefix(1)] { return whole }
        let inner = (name.deletingPathExtension as NSString).pathExtension.lowercased()
        return ext.first?.isNumber == true && isKnown(inner) ? inner : ext
    }

    private static let scripts: Set<String> = ["php", "php5", "phtml", "asp", "aspx", "ashx", "axd", "jsp", "jspx", "jsf", "cfm", "cgi", "do", "action"]
    /// Whether the end of a name can say what the file is. A year doesn't, and neither does the script that sends it.
    private static func looksReal(_ ext: String) -> Bool {
        !ext.isEmpty && ext.count <= 10 && ext.allSatisfy { $0.isLetter || $0.isNumber } && !ext.allSatisfy(\.isNumber) && !scripts.contains(ext.lowercased())
    }

    private static let known = [
        "application/x-7z-compressed": "7z", "application/x-rar-compressed": "rar", "application/vnd.rar": "rar", "application/x-rar": "rar",
        "application/x-tar": "tar", "application/x-gtar": "tar", "application/x-gtar-compressed": "tgz", "application/x-compressed-tar": "tgz", "application/zstd": "zst", "application/x-zstd": "zst",
        "application/x-apple-diskimage": "dmg", "application/zip": "zip", "application/x-zip-compressed": "zip",
        "application/gzip": "gz", "application/x-gzip": "gz", "application/x-xz": "xz", "application/x-bzip2": "bz2",
        "application/x-iso9660-image": "iso", "application/x-msdownload": "exe", "application/x-dosexec": "exe", "application/x-msi": "msi", "application/vnd.android.package-archive": "apk",
        "application/x-debian-package": "deb", "application/vnd.debian.binary-package": "deb", "application/rtf": "rtf", "application/x-mobipocket-ebook": "mobi",
        "video/mp4": "mp4", "video/webm": "webm", "video/x-matroska": "mkv", "video/matroska": "mkv", "video/quicktime": "mov", "video/mp2t": "ts",
        "audio/mpeg": "mp3", "audio/mp4": "m4a", "audio/m4a": "m4a", "audio/webm": "weba", "audio/ogg": "ogg", "application/ogg": "ogg", "audio/opus": "opus", "audio/flac": "flac", "audio/x-flac": "flac", "audio/wav": "wav",
    ]
    static func preferredExtension(_ mime: String) -> String? {
        if let ext = known[mime] { return ext }
        if mime == "application/octet-stream" || mime == "binary/octet-stream" || mime == "application/force-download" { return nil }
        return UTType(mimeType: mime)?.preferredFilenameExtension
    }

    // MARK: A name that somebody has typed

    /// What a name ends with, if that says what the file is: "zip", or "tar.gz" and "7z.001" where two belong together.
    private static func ending(of name: String) -> String? {
        let last = (name as NSString).pathExtension, before = ((name as NSString).deletingPathExtension as NSString).pathExtension
        // A large archive that comes in pieces.
        if !last.isEmpty, last.allSatisfy(\.isNumber), fileType(of: name) != last { return "\(before).\(last)" }
        return !looksReal(last) ? nil : before.lowercased() == "tar" ? "\(before).\(last)" : last
    }

    /// The part of a name that people want to change, which is all but its ending.
    public static func stem(of name: String) -> String { String(name.dropLast(ending(of: name).map { $0.count + 1 } ?? 0)) }

    /// What a file is called once somebody has typed another name for it. Nobody has to know that the ending says what it is, so "Lisbon with Eva"
    /// becomes "Lisbon with Eva.zip", and "Tax form 12.2025" becomes "Tax form 12.2025.pdf". Whoever types the ending of another type wants that.
    /// - Parameter types: what counts as one, apart from those that macOS knows.
    public static func renaming(_ name: String, to typed: String, types: [Category] = Category.defaults) -> String {
        let new = flat(typed).trimmingCharacters(in: .whitespacesAndNewlines), ending = ending(of: name)
        // They have taken everything away but the ending.
        if new.allSatisfy({ ". ".contains($0) }) || new == "." + (ending ?? "") { return name }
        guard let ending, !isWish(fileType(of: new), for: fileType(of: name), types), !new.lowercased().hasSuffix("." + ending.lowercased()) else { return new }
        return new + (new.hasSuffix(".") ? "" : ".") + ending
    }

    /// Whether somebody who ends a name like this wants another type. "Intro to Node.js" and "Our trip to the U.S" only look like it, and nobody turns a film into a program.
    private static func isWish(_ new: String, for old: String, _ types: [Category]) -> Bool {
        guard new.count > 1 || new.count == old.count, !new.isEmpty else { return false }
        func isMedia(_ ext: String) -> Bool { [.video, .audio, .picture].contains(ContentFinder.kinds[ext]) }
        if isMedia(old) { return isMedia(new) || types.contains { $0.extensions.contains(old) && $0.extensions.contains(new) } }
        if ContentFinder.kinds[new] != nil || types.contains(where: { $0.extensions.contains(new) }) { return true }
        guard let type = UTType(filenameExtension: new), type.isDeclared else { return false }
        return ContentFinder.kinds[old] == nil || type.conforms(to: .text) && UTType(filenameExtension: old)?.conforms(to: .text) == true
    }

    /// A title, or what somebody has typed. Slashes of both kinds are punctuation there. In what a server sends, they stand between folders.
    public static func flat(_ title: String) -> String { String(title.map { $0 == "/" || $0 == "\\" ? "-" : $0 }) }

    /// What the folder for a website is called. macOS takes "docs.example.app" for an app, and says that it is damaged.
    public static func folder(for host: String?) -> String {
        let name = sanitize(host ?? "Website"), type = UTType(filenameExtension: (name as NSString).pathExtension, conformingTo: .directory)
        return type?.isDeclared == true && type?.conforms(to: .package) == true ? name + " website" : name
    }

    /// Makes a name safe to use as a single path component.
    public static func sanitize(_ raw: String) -> String {
        var name = (raw as NSString).lastPathComponent
        if name.contains("\\") { name = name.split(separator: "\\").last.map(String.init) ?? name }
        name = String(visible(name).trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.map { $0.value < 32 || (127..<160).contains($0.value) || $0 == "/" || $0 == ":" ? "_" : Character($0) })
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty { return "download" }
        if name.utf8.count > limit {
            let ext = (name as NSString).pathExtension
            var stem = (name as NSString).deletingPathExtension
            let room = limit - (ext.isEmpty || ext.utf8.count > 20 ? 0 : ext.utf8.count + 1)
            while stem.utf8.count > room { stem.removeLast() }
            name = ext.isEmpty || ext.utf8.count > 20 ? stem : stem + "." + ext
        }
        return name
    }

    /// Without the characters that nobody sees. Some mark where a long word may be divided, and then nobody finds the file by
    /// its name. Others turn the direction of what follows, which can disguise "gpj.exe" as "exe.jpg". Those that join letters
    /// and emoji have to stay.
    static func visible(_ text: String) -> String {
        func isHidden(_ c: Unicode.Scalar) -> Bool {
            switch c.value {
            case 0xAD, 0x34F, 0x61C, 0x180E, 0x200B, 0x200E, 0x200F, 0x202A...0x202E, 0x2060...0x206F, 0x3164, 0xFEFF, 0xFFA0, 0xFFF9...0xFFFB: true
            default: false
            }
        }
        // None of them is ASCII, and that is the quickest way to tell.
        guard text.utf8.count > text.utf16.count, text.unicodeScalars.contains(where: isHidden) else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.filter { !isHidden($0) }))
    }

    /// File systems allow 255 bytes. This leaves room for " (12)" and the partial-file suffix.
    private static let limit = 220

    /// "movie.mp4" → "movie (2).mp4". If the name is as long as names can be, its end makes room for the number.
    static func numbered(_ name: String, _ n: Int) -> String {
        let ext = (name as NSString).pathExtension, hasType = !ext.isEmpty && ext.utf8.count <= 20
        var stem = hasType ? (name as NSString).deletingPathExtension : name
        let end = " (\(n))" + (hasType ? "." + ext : "")
        while !stem.isEmpty, stem.utf8.count + end.utf8.count > limit { stem.removeLast() }
        return stem + end
    }

    /// "movie.mp4" → "movie (1).mp4" if the first is taken. `isTaken` lets callers count unfinished downloads too.
    /// - Parameter isFolder: "example.com" is then a name without an extension.
    public static func unique(_ name: String, in directory: URL, isFolder: Bool = false, isTaken: (URL) -> Bool = { _ in false }) -> URL {
        var number = 0
        return unique(name, in: directory, isFolder: isFolder, from: &number, isTaken: isTaken)
    }

    /// - Parameter number: The first one to try, where 0 is the name as it is, and afterwards the one to go on with. Looking for thousands of places
    ///   for the same name would take minutes if each began at 0.
    static func unique(_ name: String, in directory: URL, isFolder: Bool = false, from number: inout Int, isTaken: (URL) -> Bool) -> URL {
        func free(_ url: URL) -> Bool { !FileManager.default.fileExists(atPath: url.path) && !isTaken(url) }
        let first = directory.appendingPathComponent(name)
        if number == 0 { number = 1; if free(first) { return first } }
        var stem = isFolder ? name : (name as NSString).deletingPathExtension
        var ext = isFolder ? "" : (name as NSString).pathExtension
        let inner = (stem as NSString).pathExtension
        // Two that belong together: "photos.tar.gz", "film.7z.001".
        if !isFolder, inner.lowercased() == "tar" || !inner.isEmpty && ext.allSatisfy(\.isNumber) && fileType(of: name) == inner.lowercased() { ext = inner + "." + ext; stem = (stem as NSString).deletingPathExtension }
        while true {
            let candidate = directory.appendingPathComponent(ext.isEmpty ? "\(stem) (\(number))" : "\(stem) (\(number)).\(ext)")
            number += 1
            if free(candidate) { return candidate }
        }
    }
}
