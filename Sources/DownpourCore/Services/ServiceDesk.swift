import Foundation

/// A service in the user's list. The order of the list is the order in which they are asked.
public struct ServiceChoice: Codable, Equatable, Identifiable, Sendable {
    public var id: ServiceID
    /// Whether it is to be used. That takes a key as well, which is in the keychain.
    public var isOn: Bool
    public init(_ id: ServiceID, isOn: Bool = false) { self.id = id; self.isOn = isOn }

    /// Every service once: those of the list in their order, and after them what it doesn't know of yet.
    static func complete(_ list: [ServiceChoice]) -> [ServiceChoice] {
        var seen = Set<ServiceID>()
        return (list + ServiceID.allCases.map { ServiceChoice($0) }).filter { seen.insert($0.id).inserted }
    }
}

/// What a service is to get.
public struct ServiceOrder: Codable, Equatable, Sendable {
    public enum What: Codable, Equatable, Sendable {
        /// A link to a file host.
        case link(URL)
        case magnet(URL)
        /// A .torrent file, which is in the download's own folder.
        case torrentFile
    }
    public var what: What
    public var password: String?
    /// Which of its files the user wants, by their paths. Nil for all of them.
    public var files: [String]?
    /// The user has still to say which. A service that needs to know waits for that.
    public var asksForFiles = false
    public init(_ what: What, password: String? = nil) { self.what = what; self.password = password }

    public var isTorrent: Bool { if case .link = what { false } else { true } }
}

/// Knows which services the user has, in which order, and what each can fetch. Everybody who has a link asks here.
public final class ServiceDesk: @unchecked Sendable {
    private struct Table: Codable { var hosts: [ServiceHost]; var read: Date }

    private let lock = NSLock()
    // Guarded by `lock`.
    private var order: [ServiceID] = []
    private var keys: [ServiceID: @Sendable () throws -> String?] = [:]
    private var clients: [ServiceID: any LinkService] = [:]
    private var proxy: ProxySettings?
    private var tables: [ServiceID: Table] = [:]
    private var patterns: [String: NSRegularExpression] = [:], vague: [String: Bool] = [:]
    /// Until when nobody asks a service, or a service about a host, because it wouldn't help, and why.
    private var resting: [String: (until: Date, why: ServiceProblem)] = [:]
    private var reading = Set<ServiceID>()
    /// How long to wait before the next try, where the first one has brought no list.
    private var pauses: [ServiceID: TimeInterval] = [:]
    var firstPause: TimeInterval = 30
    /// How long the pauses of a download are, compared with what they should be. The tests don't have that much time.
    var tempo = 1.0

    private let file: URL?
    private let writer = DispatchQueue(label: "downpour.hosts", qos: .utility)
    private let make: (ServiceID, String, ProxySettings?) -> any LinkService
    /// Called when there is something new to know, from any queue.
    public var onChange: (@Sendable () -> Void)?

    /// How long a list of hosts is good for, and what it says about which of them work. Services look at those every few minutes.
    private static let age: TimeInterval = 12 * 3600, news: TimeInterval = 15 * 60

    /// - Parameters:
    ///   - home: where to keep the lists of hosts, so that a link is known right after the app has been opened.
    ///   - base: where the interface of a service is, if not where it really is. The tests have a server of their own.
    public convenience init(home: URL? = nil, base: @escaping (ServiceID) -> URL? = { _ in nil }) {
        self.init(home: home) { id, key, proxy in ServiceID.client(id, ServiceLine(id, key: key, base: base(id), proxy: proxy)) }
    }

    init(home: URL?, make: @escaping (ServiceID, String, ProxySettings?) -> any LinkService) {
        file = home?.appendingPathComponent("file-hosts.json")
        self.make = make
        if let file, let data = try? Data(contentsOf: file), let known = try? JSONDecoder().decode([String: Table].self, from: data) {
            tables = Dictionary(known.compactMap { k, v in ServiceID(rawValue: k).map { ($0, v) } }) { a, _ in a }
        }
    }

    // MARK: - Who there is

    /// - Parameter services: those that are in use, in the user's order, each with a way to get its key. That is only used when
    ///   there is something to do for the service: after an update of the app, macOS asks the user about the keychain. It throws if they say no.
    public func use(_ services: [(id: ServiceID, key: @Sendable () throws -> String?)], proxy: ProxySettings?) {
        lock.withLock {
            order = services.map(\.id)
            keys = Dictionary(services.map { ($0.id, $0.key) }) { a, _ in a }
            clients = [:]
            resting = [:]
            self.proxy = proxy
        }
        // The first time, nobody knows yet which links it could be for.
        refresh(services.map(\.id).filter { id in lock.withLock { tables[id] == nil } })
        onChange?()
    }

    /// Those whose hosts are known, for the tests.
    var tablesKnown: Set<ServiceID> { lock.withLock { Set(tables.keys) } }
    /// Whether any is in use.
    public var isOpen: Bool { lock.withLock { !order.isEmpty } }
    public var inUse: [ServiceID] { lock.withLock { order } }
    /// Nil if the service isn't in use, or its key can't be had.
    func client(_ id: ServiceID) -> (any LinkService)? { try? client(for: id) }
    /// - Throws: why its key can't be had.
    func client(for id: ServiceID) throws -> any LinkService {
        let (known, key, proxy) = lock.withLock { (clients[id], keys[id], self.proxy) }
        if let known { return known }
        let text: String?
        do { text = try key?() } catch { throw ServiceProblem(.key, "macOS didn’t let Downpour read its key. Choose “Always Allow” when it asks.") }
        guard let text, !text.isEmpty else { throw ServiceProblem(.key, "There is no key for it in your keychain any more. Enter it again.") }
        let new = make(id, text, proxy)
        lock.withLock { if keys[id] != nil { clients[id] = new } }
        return new
    }

    /// Finds out whether a key works, before it is saved.
    public func check(_ id: ServiceID, key: String, proxy: ProxySettings?) async -> Result<ServiceAccount, ServiceRefusal> {
        do { return .success(try await make(id, key, proxy).account()) }
        catch { return .failure(ServiceRefusal(id, error)) }
    }
    /// How the account of a service in use is doing.
    public func check(_ id: ServiceID) async -> Result<ServiceAccount, ServiceRefusal> {
        do { return .success(try await client(for: id).account()) }
        catch { return .failure(ServiceRefusal(id, error)) }
    }

    /// Fetches the lists of hosts that are missing or old.
    func refresh(_ ids: [ServiceID]) {
        let due: [ServiceID] = lock.withLock {
            let list = ids.filter { id in !reading.contains(id) && (tables[id].map { Date().timeIntervalSince($0.read) > Self.age } ?? true) }
            reading.formUnion(list)
            return list
        }
        for id in due {
            Task(priority: .utility) { [weak self] in
                // Without a key, there is nobody to ask, and nobody should be asked for the key again and again.
                guard let client = self?.client(id) else { self?.lock.withLock { _ = self?.reading.remove(id) }; return }
                do { self?.learned(try await client.hosts(), from: id) } catch { self?.missed(id, (error as? ServiceProblem)?.kind) }
            }
        }
    }

    private func learned(_ hosts: [ServiceHost], from id: ServiceID) {
        // An empty list is more likely a mistake than the truth.
        guard !hosts.isEmpty else { return missed(id, nil) }
        lock.withLock {
            reading.remove(id)
            pauses[id] = nil
            tables[id] = Table(hosts: hosts, read: Date())
        }
        // Two can arrive at the same moment. One after the other, each writes down what is known by then.
        if let file { writer.async { [self] in
            let all = lock.withLock { Dictionary(tables.map { ($0.key.rawValue, $0.value) }) { a, _ in a } }
            if let data = try? JSONEncoder().encode(all) { try? data.write(to: file, options: .atomic) }
        } }
        onChange?()
        // Whoever was out of order gets another chance after a while, and the browser has to know.
        if hosts.contains(where: { !$0.isUp }) { DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.news + 1) { [weak self] in self?.onChange?() } }
    }

    /// As long as there is no list at all, no link is known to be for this service. So it is asked again, after longer and longer
    /// pauses, unless it wouldn't help.
    private func missed(_ id: ServiceID, _ why: ServiceProblem.Kind?) {
        let pause: TimeInterval? = lock.withLock {
            reading.remove(id)
            guard tables[id] == nil, order.contains(id), why != .key, why != .premium else { return nil }
            defer { pauses[id] = min(3600, 2 * (pauses[id] ?? firstPause)) }
            return pauses[id] ?? firstPause
        }
        if let pause { DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + pause) { [weak self] in
            guard let self, lock.withLock({ self.tables[id] == nil && self.order.contains(id) }) else { return }
            refresh([id])
        } }
    }

    // MARK: - Who can fetch what

    /// Their lists also have ordinary sites, from which everybody can download at full speed, and sites that Downpour's own
    /// video engine knows better.
    private static let ordinary: Set<String> = [
        "github.com", "githubusercontent.com", "gitlab.com", "sourceforge.net", "archive.org", "huggingface.co", "docker.com", "docker.io", "discord.com", "discordapp.com", "discordapp.net", "dropbox.com", "dropboxusercontent.com",
        "google.com", "googleusercontent.com", "googleapis.com", "icloud.com", "apple.com", "microsoft.com", "live.com", "1drv.ms", "sharepoint.com", "amazonaws.com", "cloudfront.net", "wikimedia.org", "wikipedia.org", "example.com", "localhost",
        "youtube.com", "youtu.be", "googlevideo.com", "vimeo.com", "x.com", "twitter.com", "instagram.com", "facebook.com", "fb.watch", "tiktok.com", "reddit.com", "redd.it", "dailymotion.com", "dai.ly", "bilibili.com", "soundcloud.com", "twitch.tv", "linkedin.com",
        "pinterest.com", "tumblr.com", "ok.ru", "vk.com", "vk.ru", "rutube.ru", "bandcamp.com", "mixcloud.com", "spotify.com", "ted.com", "imgur.com", "flickr.com", "giphy.com", "streamable.com",
        // What people read, watch and listen to, and where they get programs and models. TorBox and Premiumize know these as well, by nothing but the name of the site.
        "4chan.org", "4channel.org", "4cdn.org", "abcnews.com", "abcnews.go.com", "acast.com", "aparat.com", "audioboom.com", "audiomack.com", "bbc.co.uk", "bbc.com", "bsky.app", "camdemy.com", "castbox.fm", "cc.com", "chilloutzone.net", "civitai.com",
        "cwtv.com", "dailymail.co.uk", "dctp.tv", "ebaumsworld.com", "formula1.com", "foxnews.com", "gamestar.de", "haokan.baidu.com", "ibb.co", "idnes.cz", "imgbb.com", "izlesene.com", "jamendo.com", "kaggle.com", "khanacademy.org", "kick.com",
        "kickstarter.com", "lcp.fr", "loom.com", "modelscope.cn", "nbcsports.com", "nfl.com", "nicovideo.jp", "nytimes.com", "ollama.com", "panopto.com", "radiotunes.com", "rtve.es", "snapchat.com", "steamcommunity.com", "steampowered.com",
        "t.me", "telegram.org", "tlc.com", "veoh.com", "webtoons.com", "xiaohongshu.com",
    ]
    /// A service is of use there, but most who follow a link want to look at the page. So a click opens it, and only a link that somebody
    /// brings to Downpour goes to a service.
    private static let shown: Set<String> = ["scribd.com", "nexusmods.com", "deviantart.com", "mangadex.org"]
    static func isForReading(_ link: URL) -> Bool { names(of: link.host ?? "").contains(where: shown.contains) }

    /// "www.a.b.example.com" → itself, "a.b.example.com", "b.example.com", "example.com"
    private static func names(of host: String) -> [String] {
        let parts = host.lowercased().split(separator: ".").map(String.init)
        return parts.indices.dropLast().map { parts[$0...].joined(separator: ".") } + (parts.count == 1 ? parts : [])
    }

    /// The services that can fetch a link, in the user's order. Empty for one that is downloaded the ordinary way.
    public func services(for link: URL) -> [ServiceID] {
        guard ["http", "https"].contains(link.scheme?.lowercased() ?? ""), let host = link.host else { return [] }
        let names = Self.names(of: host)
        // Some have everything behind the "#": "https://mega.nz/#!0A1b2C!key".
        guard link.absoluteString.utf8.count < 4096, !names.contains(where: Self.ordinary.contains), link.path.count > 1 || link.query != nil || link.fragment != nil else { return [] }
        return lock.withLock { order.filter { entry(link, names, at: $0) != nil } }
    }

    /// Without those that have just been out of order. After a while that says nothing any more, and nobody would ask again. With the lock.
    private func hosts(of id: ServiceID) -> [ServiceHost] {
        guard let table = tables[id] else { return [] }
        return Date().timeIntervalSince(table.read) > Self.news ? table.hosts : table.hosts.filter(\.isUp)
    }
    /// The host that a link belongs to, as a service knows it. With the lock.
    private func entry(_ link: URL, _ names: [String], at id: ServiceID) -> ServiceHost? {
        let text = link.absoluteString
        return hosts(of: id).first { h in
            guard let site = names.first(where: h.domains.contains) else { return false }
            let fitting = h.patterns.filter { matches($0, text) }
            return fitting.contains { !isVague($0, at: site) } || (h.patterns.isEmpty || !fitting.isEmpty) && HostPage.leadsToFile(link, at: site)
        }
    }
    /// Whether a pattern takes any page of a site, also those that are about the host itself. TorBox only has such. With the lock.
    private func isVague(_ pattern: String, at site: String) -> Bool {
        let known = pattern + " " + site
        if vague[known] == nil { vague[known] = ["", "www."].contains { matches(pattern, "https://\($0)\(site)/premium.html") } }
        return vague[known]!
    }

    /// Those who are left alone for a while, and why. About a torrent if there is no link.
    func resting(for link: URL?) -> [ServiceID: ServiceProblem] {
        let names = link?.host.map(Self.names(of:)) ?? [], now = Date()
        return lock.withLock {
            var found: [ServiceID: ServiceProblem] = [:]
            for id in order {
                let name = link.flatMap { entry($0, names, at: id) }.map { Self.mark(id, $0) }
                guard let rest = [id.rawValue, Self.mark(id, link), name].compactMap({ $0.flatMap { resting[$0] } }).filter({ $0.until > now }).max(by: { $0.until < $1.until }) else { continue }
                found[id] = rest.why
                found[id]!.pause = rest.until.timeIntervalSince(now)
            }
            return found
        }
    }
    private static func mark(_ id: ServiceID, _ host: ServiceHost) -> String { id.rawValue + " " + host.name }
    /// Links and torrents are counted separately. When there are enough of one for today, the other still works.
    private static func mark(_ id: ServiceID, _ link: URL?) -> String { id.rawValue + (link == nil ? " (torrents)" : " (links)") }

    /// The names of all hosts that some service in use can fetch from. The browser extension looks for links to them.
    public var domains: [String] {
        lock.withLock { Set(order.flatMap { hosts(of: $0).flatMap(\.domains) }).filter { d in !Self.names(of: d).contains { Self.ordinary.contains($0) || Self.shown.contains($0) } }.sorted() }
    }

    /// With the lock.
    private func matches(_ pattern: String, _ text: String) -> Bool {
        if patterns[pattern] == nil { patterns[pattern] = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) }
        return patterns[pattern]?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// What to do with something the user has: a link to a file host, a magnet link. Nil if no service is needed for it, or
    /// none could do it.
    public func order(for link: URL) -> ServiceOrder? {
        if link.isMagnet { return isOpen ? ServiceOrder(.magnet(link)) : nil }
        return services(for: link).isEmpty ? nil : ServiceOrder(.link(link))
    }

    /// Something went wrong. If the next one would fare no better, the service is left alone for a while.
    func note(_ p: ServiceProblem, from id: ServiceID, about link: URL?) {
        let whole = id.rawValue, names = link?.host.map(Self.names(of:)) ?? []
        let part = link.flatMap { link in lock.withLock { entry(link, names, at: id) } }.map { Self.mark(id, $0) }
        let rest: (String, Double)? = switch p.kind {
        case .key, .premium: (whole, 600)
        case .limit: (Self.mark(id, link), p.pause ?? 3600)
        case .tooFast: (whole, p.pause ?? 60)
        case .hostLimit: part.map { ($0, p.pause ?? 3600) }
        case .hostDown: part.map { ($0, p.pause ?? 900) }
        default: nil
        }
        guard let rest else { return }
        lock.withLock { resting[rest.0] = (Date().addingTimeInterval(min(rest.1, 6 * 3600)), p) }
    }
}

/// Tells the pages of file hosts apart, for the services that only say which sites they know. An address that leads to a file has a number
/// in it, or something like one: "/file/0a1b2c", "/x7k2m9q4h1zz/Rain.rar.html", "/?0a1b2c3d4e", "/#!0A1b2C". All others have names:
/// "/premium.html", "/?op=login". The extension has the same rules, see files.js, and Tests/services/links.txt is for both.
enum HostPage {
    private static let named = #"(?i)^/(?:[a-z]{2}(?:[-_][a-z]{2})?/)?(?:(?:log-?(?:in|out)|sign-?(?:in|up|out)|regist(?:er|ration)|join|o?auth|account|profile|users?|premium|vip|free|payments?|pricing|prices|plans?|tarifs?|upgrade|buy|orders?|invoices?|faq|help|support|tickets?|contact|about|terms|tos|privacy|legal|dmca|abuse|report|copyright|affiliates?|partners?|resellers?|ref(?:erral)?|search|tags?|category|news|blog|articles?|forum|topic|api(?!/files?/)|password|unsubscribe)(?![a-z])|(?:confirm|activat|verif|reset|forgot|upload|my-?(?:account|files|page|profile))|r/)"#
    /// A file, whatever it is called: "/file/abc", "/d/abc". One host in two gives its files twelve letters, and now and then there is no number among them.
    private static let filed = #"^/(?:files?|folders?|dir|drive|get|view|archive|[adefilstuv]|dl)/[^/]|^/(?:embed-)?(?=[a-z]*[jqxz])[a-z]{12}(?:[./]|$)"#
    private static let numbered = #"(?i)(?<![a-z\d])(?:(?=[a-z\d]{5})(?=[a-z]*\d)(?=\d*[a-z])|\d{6})"#, mixed = #"(?<![A-Za-z\d])(?=[A-Za-z]{5})[A-Za-z]*?[a-z][A-Z]"#
    private static let ends = #"(?i)\.(?!html?$|php\d?$|aspx?$|jsp$|cgi$|pl$)[a-z][a-z\d]{1,7}$|\.(?:7z|3gp|3g2|3mf)$"#
    private static let asked: Set = ["id", "d", "f", "fid", "file", "code", "surl", "hash", "v"]

    /// - Parameter site: what the service knows the host by. There can be something in front of that.
    static func leadsToFile(_ link: URL, at site: String) -> Bool {
        func has(_ pattern: String, _ text: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
        let host = link.host?.lowercased() ?? "", front = host.hasSuffix("." + site) && host != "www." + site ? host.dropLast(site.count + 1) : "", path = link.path, isFile = has(ends, path)
        // "s12.hoster.com/d/0a1b2c/Rain.rar" is the file itself, which the host gives out after its own page, and "hoster.com/setup.exe" is the host's own.
        if !front.isEmpty && (isFile || front.contains(where: \.isNumber)) || isFile && !path.dropFirst().contains("/") || has(named, path) { return false }
        let hash = link.fragment ?? "", values = (link.query ?? "").split(separator: "&").compactMap { pair -> String? in
            let p = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            return p.count == 1 ? p[0] : asked.contains(p[0].lowercased()) ? p[1] : nil
        }
        return has(filed, path) || has("^(?:F?!|/file/).", hash) || values.contains { has("^[A-Za-z0-9]{10,}$", $0) } || ([path, hash] + values).contains { has(numbered, $0) || has(mixed, $0) }
    }
}

extension URL {
    /// "magnet:?xt=urn:btih:…"
    public var isMagnet: Bool { scheme?.lowercased() == "magnet" && absoluteString.lowercased().contains("xt=urn:bt") }

    /// What a magnet link says that it is called.
    var magnetName: String? {
        guard isMagnet, let list = URLComponents(string: absoluteString)?.queryItems, let name = list.first(where: { $0.name.lowercased() == "dn" })?.value else { return nil }
        let clean = name.replacingOccurrences(of: "+", with: " ").trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? nil : clean
    }
}

/// Why a key doesn't work, or why a service didn't deliver, in words for the user.
public struct ServiceRefusal: Error, Equatable, Sendable {
    public var message: String
    /// The user has to do something about the key or the account.
    public var isAboutAccount: Bool

    init(_ id: ServiceID, _ error: Error) {
        let p = error as? ServiceProblem ?? ServiceProblem(.network), name = id.name
        // Where Downpour knows more about it than the service says, it has a sentence of its own.
        let own = p.words.flatMap { $0.hasPrefix(name) ? $0 : nil }
        isAboutAccount = [.key, .premium].contains(p.kind)
        message = switch p.kind {
        case .key: p.words.map { "\(name): \($0)" } ?? "\(name) doesn’t accept this key."
        case .premium: "This \(name) account isn’t premium, or not any more."
        case .unsupported: own ?? "\(name) can’t fetch this."
        case .hostDown: "\(name) can’t reach this site right now."
        case .gone: own ?? "\(name) says that the file isn’t there any more."
        case .hostLimit: "\(name) has reached its limit for this site today."
        case .limit: "Your \(name) account has reached its limit for now."
        case .tooFast: "\(name) wants a break: there were too many requests."
        case .tooMany: "\(name) is already working on as much as your account allows."
        case .later: p.words.map { "\(name): \($0)" } ?? "\(name) couldn’t do it right now."
        case .password: "This file has a password."
        case .blocked: "\(name) isn’t allowed to fetch this."
        case .place: "\(name) doesn’t accept requests from this network. It may be because of a VPN."
        case .network: "\(name) can’t be reached."
        }
    }
}
