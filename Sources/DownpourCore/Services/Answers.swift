import CryptoKit
import Foundation

/// What a service has answered. Nothing in it can be relied on: numbers arrive as text, a single thing where a list should be, and
/// anything may be missing. What can't be used is simply not there, and nothing else suffers from that.
struct Loose: @unchecked Sendable {
    private let it: Any?

    init(_ it: Any?) { self.it = it is NSNull ? nil : it }
    /// Nothing at all if it isn't JSON.
    init(json: Data) {
        func read(_ data: Data) -> Any? { try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) }
        // Whoever cuts a long name can leave half a letter, or half an emoji. A single one of those makes all the rest unreadable.
        let half = #"\\u[dD][89abAB][0-9a-fA-F]{2}(?!\\u[dD][c-fC-F])|(?<!\\u[dD][89abAB][0-9a-fA-F]{2})\\u[dD][c-fC-F][0-9a-fA-F]{2}"#
        self.init(read(json) ?? read(Data(String(decoding: json, as: UTF8.self).replacingOccurrences(of: half, with: "?", options: .regularExpression).utf8)))
    }

    var isThere: Bool { it != nil }
    subscript(_ name: String) -> Loose { Loose((it as? NSDictionary)?[name]) }
    /// What is in an object, by name.
    var fields: [String: Loose] { (it as? [String: Any] ?? [:]).mapValues { Loose($0) } }
    /// What is in a list. A single thing is a list of one.
    var list: [Loose] { (it as? [Any])?.map { Loose($0) } ?? (it == nil ? [] : [self]) }
    /// What is in a list, or in an object where the names don't matter. Those come in no particular order, so they are put in one.
    var entries: [Loose] { fields.isEmpty ? list : fields.sorted { $0.key < $1.key }.map(\.value) }

    /// True and false look like the numbers 1 and 0, but nobody means a size or a name by them.
    private var figure: NSNumber? { (it as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0 } }

    /// Nil if there is nothing in it.
    var text: String? {
        guard let s = (it as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? figure?.stringValue, !s.isEmpty else { return nil }
        return s
    }
    var number: Double? { (figure?.doubleValue ?? text.flatMap(Double.init)).flatMap { $0.isFinite ? $0 : nil } }
    var whole: Int64? { figure as? Int64 ?? text.flatMap(Int64.init) ?? number.flatMap(Int64.init(checked:)) }
    var flag: Bool? {
        if let n = it as? NSNumber { return n.doubleValue != 0 }
        switch text?.lowercased() { case "true", "yes", "1": return true; case "false", "no", "0": return false; default: return nil }
    }

    /// What something is called, fit for a file or a folder.
    var name: String? { text.map(FileNaming.sanitize) }
    /// What a torrent is called. As long as nobody knows, some give its checksum instead.
    var title: String? { name.flatMap { $0.count == 40 && $0.allSatisfy(\.isHexDigit) ? nil : $0 } }
    /// In bytes. Services say 0 when they don't know.
    var size: Int64? { whole.flatMap { (1...1 << 60).contains($0) ? $0 : nil } }
    var speed: Double? { number.flatMap { $0 >= 0 ? min($0, 1e12) : nil } }
    /// How much of it is done, from 0 to 1.
    /// - Parameter all: the number that stands for all of it.
    func share(of all: Double) -> Double? { all > 0 ? number.map { ($0 / all).within(0...1) } : nil }
    /// Seconds since 1970, or a date such as "2026-01-01T00:00:00.000Z". Some leave out the "T" or the zone. All mean UTC.
    var date: Date? {
        if let seconds = number { return (1...253_402_300_799).contains(seconds) ? Date(timeIntervalSince1970: seconds) : nil }
        guard var t = text?.replacingOccurrences(of: #"[.,]\d+"#, with: "", options: .regularExpression).replacingOccurrences(of: " ", with: "T") else { return nil }
        if t.count == 10 { t += "T00:00:00" }
        if t.range(of: #"(Z|[+-]\d\d:?\d\d)$"#, options: .regularExpression) == nil { t += "Z" }
        return ISO8601DateFormatter().date(from: t)
    }
}

/// What there is to remember about something that a service is busy with, or that has come out of it: "name=Rain&torrent=12".
/// Whoever keeps it for us only sees text.
struct ServiceTicket {
    private var parts: [String: String] = [:]

    init(_ parts: [String: String?]) { self.parts = parts.compactMapValues { $0 } }
    init(_ text: String) {
        for pair in text.split(separator: "&") {
            let p = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { String($0).removingPercentEncoding ?? "" }
            if p.count == 2 { parts[p[0]] = p[1] }
        }
    }
    /// For a torrent that is about to be added.
    static var new: ServiceTicket { ServiceTicket(["added": "\(Int(Date().timeIntervalSince1970))"]) }

    subscript(_ name: String) -> String? { get { parts[name] } set { parts[name] = newValue } }
    /// A number that may become part of an address, or be all that says what to remove. So nothing else may be in there.
    func number(_ name: String) -> String? { parts[name].flatMap { !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } ? $0 : nil } }
    var text: String { ServiceLine.encoded(parts) }
    /// The same, for something that has turned up again after it was `missing`.
    var found: ServiceTicket { var t = self; t["missed"] = nil; return t }
}

extension ServiceLine {
    typealias Reply = (status: Int, data: Data, headers: [String: String])

    /// What a service says, if it is fit for people. Some only send a code, some put tags into it, and none may quote the key.
    func words(_ raw: String?) -> String? {
        guard let plain = raw?.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression).split(whereSeparator: \.isWhitespace).joined(separator: " "),
              plain.contains(" "), key.isEmpty || !plain.contains(key) else { return nil }
        return String(FileNaming.visible(plain).prefix(300))
    }

    /// A direct address. It has to lead to the web, and one with the key in it isn't one that may be kept or shown.
    func address(_ raw: String?) -> URL? {
        guard let raw, let url = Self.url(raw), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false, key.isEmpty || !raw.contains(key) else { return nil }
        return url
    }
    /// If there is a single space or umlaut left in an address, `URL` encodes all of it, also what is encoded already.
    private static func url(_ raw: String) -> URL? {
        let fine = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?#@!$&'()*+,;=%")
        return URL(string: raw, encodingInvalidCharacters: false) ?? raw.addingPercentEncoding(withAllowedCharacters: fine).flatMap { URL(string: $0, encodingInvalidCharacters: false) } ?? URL(string: raw)
    }

    /// - Parameters:
    ///   - kind: what the service's own code stands for. Without one, or with one that nobody knows, the status has to do.
    ///   - patience: seconds to wait after too many requests, if the answer doesn't say.
    func problem(_ kind: ServiceProblem.Kind?, _ said: String?, _ reply: Reply, patience: Double) -> ServiceProblem {
        // Whatever sends pages instead of answers isn't the service, but something on the way there.
        let kind = kind ?? [401: .key, 429: .tooFast, 451: .blocked][reply.status] ?? (reply.status < 400 && !Loose(json: reply.data).isThere ? .network : .later)
        // TorBox sends this with every answer. It only means something when it has had enough.
        let wait = [429, 503].contains(reply.status) ? reply.headers["retry-after"].flatMap(Double.init) : nil
        return ServiceProblem(kind, words(said), pause: wait?.within(2...86_400) ?? (kind == .tooFast ? patience : nil))
    }
}

extension ServiceProblem.Kind {
    static func table(_ codes: [Self: [String]]) -> [String: Self] {
        Dictionary(codes.flatMap { kind, codes in codes.map { ($0, kind) } }) { a, _ in a }
    }
}

extension LinkService {
    /// Most only have addresses, and those don't last.
    func keeps(_ ticket: String) -> Bool { false }

    /// Keeps asking until it is there. A file that was ready once may have to be fetched again before the service can say where it is,
    /// and whoever goes on with a download has to wait for that.
    func wait(for first: ServiceAnswer, atMost seconds: Double = 300, _ again: (String) async throws -> ServiceAnswer) async throws -> [RemoteFile] {
        var answer = first, left = seconds
        while case .working(let ticket, let work) = answer {
            guard left > 0 else { throw ServiceProblem(.later) }
            left -= work.pause
            try await Task.sleep(for: .seconds(work.pause))
            answer = try await again(ticket)
        }
        guard case .ready(_, let files, _) = answer else { throw ServiceProblem(.later) }
        return files
    }

    /// Nil if the service says that there is no such thing.
    func unlessGone<T>(_ question: () async throws -> T) async throws -> T? {
        do { return try await question() } catch let problem as ServiceProblem where problem.kind == .gone { return nil }
    }

    /// Whether it was Downpour that has put a torrent there. If the user had the same one already, adding it again only leads to that
    /// one, and it isn't ours to remove.
    /// - Parameter date: since when the service has it.
    func isOurs(_ ticket: ServiceTicket, since date: Date?) -> Bool {
        guard let date, let added = ticket["added"].flatMap(Double.init) else { return false }
        return date.timeIntervalSince1970 > added - 60 // Clocks don't agree exactly.
    }

    /// A torrent is finished, but not all of its files can be fetched. That may take another moment, or some of them never can.
    /// - Parameter count: how many can be by now. Each that is added is a sign that there are more to come.
    /// - Returns: the ticket to ask with again, or nil after a minute, because what there is has to do then. Without any it is worth waiting longer.
    func patience(_ ticket: String, has count: Int) -> String? {
        var t = ServiceTicket(ticket)
        let now = Int(Date().timeIntervalSince1970)
        if let since = t["short"].flatMap(Int.init), count <= t["had"].flatMap(Int.init) ?? count { return (-60..<(count == 0 ? 300 : 60)).contains(now - since) ? ticket : nil }
        (t["short"], t["had"]) = ("\(now)", "\(count)")
        return t.text
    }
    /// It is finished, and even after that there is nothing to fetch. By then, a ticket is so old that the next try begins anew.
    var noFiles: ServiceProblem { ServiceProblem(.gone, "\(id.name) says that it is done, but has no files for you. Trying again adds it once more.") }

    /// Something isn't in any list. It may just be on its way from one to another, so that only counts the second time.
    func missing(_ ticket: ServiceTicket, _ work: ServiceAnswer.Work) throws -> ServiceAnswer {
        guard ticket["missed"] == nil else { throw ServiceProblem(.gone) }
        var ticket = ticket
        ticket["missed"] = "1"
        return .working(ticket: ticket.text, work)
    }
}

extension RemoteFile {
    /// What a service calls a file, as a path that can't lead out of the folder it is meant for.
    static func path(_ raw: String?) -> String? {
        let parts = (raw ?? "").split { $0 == "/" || $0 == "\\" }.filter { !$0.allSatisfy { $0 == "." || $0.isWhitespace } }.map { FileNaming.sanitize(String($0)) }
        return parts.isEmpty ? nil : parts.joined(separator: "/")
    }

    /// The files of a torrent lie in a folder that is called like the torrent. Some services leave that out, but here a file is known by
    /// its path, so that has to be the same with each of them. One that is alone needs no folder.
    /// - Parameters:
    ///   - all: also those that nobody wants, because without them it could look different.
    ///   - isTold: whether this service does say it, so that a folder with another name is that one as well.
    static func inFolder(_ name: String?, _ all: [RemoteFile], isTold: Bool = false) -> [RemoteFile] {
        let tops = Set(all.map { String($0.path.split(separator: "/").dropLast().first ?? "") })
        if tops.count == 1, let top = tops.first, !top.isEmpty, all.count > 1, isTold || top == name { return all }
        return all.map { file in
            var file = file
            if all.count == 1 { file.path = (file.path as NSString).lastPathComponent } else if let name { file.path = name + "/" + file.path }
            return file
        }
    }
}

extension TorrentSource {
    /// What a torrent is known by everywhere: 40 hexadecimal digits, in small letters. Nil if it can't be found out.
    var hash: String? {
        switch self {
        case .magnet(let url):
            guard let r = url.absoluteString.range(of: "urn:btih:[0-9a-f]{40}(?![0-9a-z])", options: [.regularExpression, .caseInsensitive]) else { return nil }
            return url.absoluteString[r].suffix(40).lowercased()
        case .file(let data, _):
            return Self.description(in: [UInt8](data)).map { Insecure.SHA1.hash(data: data.dropFirst($0.lowerBound).prefix($0.count)).map { String(format: "%02x", $0) }.joined() }
        }
    }

    /// For questions about a torrent that don't need all of it.
    var magnet: URL? {
        switch self {
        case .magnet(let url): url
        case .file(_, let name): hash.flatMap { URL(string: "magnet:?" + "xt=urn:btih:\($0)&" + ServiceLine.encoded(["dn": (name as NSString).deletingPathExtension])) }
        }
    }

    /// Where a .torrent file describes what is in it. The checksum of that part is the torrent's name.
    private static func description(in b: [UInt8]) -> Range<Int>? {
        /// "4:info", and where the word itself is.
        func word(_ start: Int) -> Range<Int>? {
            var i = start, length = 0
            while i < b.count, (48...57).contains(b[i]), length < 1 << 40 { length = length * 10 + Int(b[i] - 48); i += 1 }
            guard i > start, i < b.count, b[i] == UInt8(ascii: ":"), length < b.count - i else { return nil }
            return i + 1..<i + 1 + length
        }
        /// The place behind whatever begins here: a word, a number, or a list with anything in it.
        func end(_ start: Int) -> Int? {
            var i = start, depth = 0
            repeat {
                guard i < b.count else { return nil }
                switch b[i] {
                case UInt8(ascii: "d"), UInt8(ascii: "l"): depth += 1; i += 1
                case UInt8(ascii: "e"): depth -= 1; i += 1
                case UInt8(ascii: "i"): guard let stop = b[i...].firstIndex(of: UInt8(ascii: "e")) else { return nil }; i = stop + 1
                default: guard let w = word(i) else { return nil }; i = w.upperBound
                }
            } while depth > 0
            return i
        }
        guard b.first == UInt8(ascii: "d") else { return nil }
        var i = 1
        while let name = word(i), let stop = end(name.upperBound) {
            if b[name].elementsEqual("info".utf8) { return name.upperBound..<stop }
            i = stop
        }
        return nil
    }
}

/// Keeps things apart that a service doesn't want too soon after each other. The first one doesn't have to wait.
actor Turns {
    private var free: [String: ContinuousClock.Instant] = [:], line: [String: [UUID]] = [:]
    /// Everybody in the order in which they have come. Whoever gives up waiting leaves the line, and takes no turn.
    func take(_ name: String, every seconds: Double) async throws {
        let me = UUID()
        line[name, default: []].append(me)
        defer { line[name]?.removeAll { $0 == me } }
        try Task.checkCancellation()
        while let at = free[name], at > .now || line[name]?.first != me { try await Task.sleep(until: max(at, .now + .milliseconds(50)), clock: .continuous) }
        free[name] = .now + .seconds(seconds)
    }
}

/// For the lists of hosts.
enum HostPatterns {
    /// Each only once, in small letters, and without "www.".
    static func domains(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.compactMap { name in
            var d = name.lowercased()[...]
            if let scheme = d.range(of: "://") { d = d[scheme.upperBound...] }
            d = d.prefix { $0 != "/" && $0 != ":" }
            if d.hasPrefix("www.") { d = d.dropFirst(4) }
            return d.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && !$0.contains(where: \.isWhitespace) } && d.contains(".") && seen.insert(String(d)).inserted ? String(d) : nil
        }
    }

    /// Only those that macOS can make sense of.
    static func patterns(_ raw: [String]) -> [String] { raw.filter { (try? NSRegularExpression(pattern: $0, options: .caseInsensitive)) != nil } }

    /// Finds out which pattern is about which domain, for services that list them without saying so. A pattern that would take any
    /// domain says nothing about a host, and is left out.
    static func join(_ patterns: [String], to domains: [String]) -> [String: [String]] {
        // One in each line, because looking through all of them at once is quick. Some hosts have a server's name in front.
        let nobody = "nobody-is-called-this.invalid", front = "www1."
        let lines = (domains + [nobody]).flatMap { [$0, front + $0] }.joined(separator: "\n"), all = NSRange(lines.startIndex..., in: lines)
        var result: [String: [String]] = [:]
        for text in self.patterns(patterns) {
            let found = head(of: text)?.matches(in: lines, range: all).compactMap { Range($0.range, in: lines).map { String(lines[$0]) } } ?? []
            var names = Set(found.map { $0.hasPrefix(front) ? String($0.dropFirst(front.count)) : $0 })
            guard !names.contains(nobody) else { continue }
            // Some are too clever to be cut in two. Then the name in them has to do.
            if names.isEmpty { names = Set(domains.filter { text.contains(NSRegularExpression.escapedPattern(for: $0)) }) }
            for name in names { result[name, default: []].append(text) }
        }
        return result
    }

    /// What a pattern has to say about the host: everything between "://" and the next slash. Many begin right with the host.
    private static func head(of pattern: String) -> NSRegularExpression? {
        var rest = pattern[...], head = "", depth = 0, isSet = false, isEscaped = false
        if let scheme = rest.range(of: #"^[^/]*?\\?/\\?/\)?\??"#, options: .regularExpression) { rest = rest[scheme.upperBound...] }
        for c in rest {
            if c == "/", !isSet { if isEscaped { head.removeLast() }; break }
            if isEscaped { isEscaped = false } else if c == "\\" { isEscaped = true } else if isSet { isSet = c != "]" } else if c == "[" { isSet = true } else if c == "(" { depth += 1 } else if c == ")" { depth -= 1 }
            head.append(c)
        }
        return try? NSRegularExpression(pattern: "^(?:" + head + String(repeating: ")", count: max(0, depth)) + ")$", options: [.caseInsensitive, .anchorsMatchLines])
    }
}
