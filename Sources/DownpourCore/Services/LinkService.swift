import Foundation

/// The services that Downpour can work with. The user has an account at one, and it fetches files for them: from file hosts
/// that make everybody else wait, and from torrents. Downpour gets a direct address from it.
public enum ServiceID: String, Codable, CaseIterable, Identifiable, Sendable {
    case realDebrid = "real-debrid", allDebrid = "alldebrid", debridLink = "debrid-link", torBox = "torbox", premiumize = "premiumize"

    public var id: String { rawValue }
    public var name: String {
        switch self { case .realDebrid: "Real-Debrid"; case .allDebrid: "AllDebrid"; case .debridLink: "Debrid-Link"; case .torBox: "TorBox"; case .premiumize: "Premiumize" }
    }
    /// Where the user finds their key.
    public var keyPage: URL {
        switch self {
        case .realDebrid: URL(string: "https://real-debrid.com/apitoken")!
        case .allDebrid: URL(string: "https://alldebrid.com/apikeys/")!
        case .debridLink: URL(string: "https://debrid-link.com/webapp/apikey")!
        case .torBox: URL(string: "https://torbox.app/settings")!
        case .premiumize: URL(string: "https://www.premiumize.me/account")!
        }
    }
    /// Where its interface is, up to the part that all calls have in common.
    var base: URL {
        switch self {
        case .realDebrid: URL(string: "https://api.real-debrid.com/rest/1.0")!
        case .allDebrid: URL(string: "https://api.alldebrid.com")!
        case .debridLink: URL(string: "https://debrid-link.com/api/v2")!
        case .torBox: URL(string: "https://api.torbox.app/v1/api")!
        case .premiumize: URL(string: "https://www.premiumize.me/api")!
        }
    }
}

extension ServiceID {
    /// What talks to a service in its own language.
    static func client(_ id: ServiceID, _ line: ServiceLine) -> any LinkService {
        switch id { case .realDebrid: RealDebrid(line); case .allDebrid: AllDebrid(line); case .debridLink: DebridLink(line); case .torBox: TorBox(line); case .premiumize: Premiumize(line) }
    }
}

/// Whose key it is, and for how long it is worth something.
public struct ServiceAccount: Codable, Equatable, Sendable {
    /// Nil if the service doesn't say.
    public var name: String?
    public var isPremium: Bool
    /// Nil if it doesn't say, or if there is no end to it.
    public var until: Date?
    public init(name: String?, isPremium: Bool, until: Date?) { self.name = name; self.isPremium = isPremium; self.until = until }
}

/// A file host that a service can fetch from.
public struct ServiceHost: Codable, Equatable, Sendable {
    public var name: String
    /// In small letters and without "www.", such as "1fichier.com". A link to one of their subdomains belongs to it as well.
    public var domains: [String]
    /// How the addresses of its files look, for `NSRegularExpression`, without regard to case. Empty if the domain has to do.
    public var patterns: [String]
    /// Whether it works right now. True if nobody says.
    public var isUp: Bool
    public init(name: String, domains: [String], patterns: [String] = [], isUp: Bool = true) { self.name = name; self.domains = domains; self.patterns = patterns; self.isUp = isUp }
}

/// Something that a service has, and that Downpour can fetch from there.
public struct RemoteFile: Codable, Equatable, Identifiable, Sendable {
    /// What the service calls it. Together with `ticket`, this is enough to ask for its address.
    public var id: String
    /// Its name, with the folders that it is in: "Season 1/Rain.mkv". If a torrent has several files, the first folder is called like
    /// the torrent, with every service.
    public var path: String
    public var size: Int64?
    /// What it belongs to: a torrent, or a link that the service had to fetch first. Empty if there is none. If the link needs a
    /// password, that is in here as well, because it is needed each time. So this isn't for show.
    public var ticket: String
    /// Set if the service has given the address right away. It doesn't last, so a later run has to ask again.
    public var address: DirectAddress?
    /// False if `path` is only made up, because the service says what it is called when it is fetched.
    public var isNamed: Bool?
    public init(id: String, path: String, size: Int64?, ticket: String = "", address: DirectAddress? = nil, isNamed: Bool? = nil) { self.id = id; self.path = path; self.size = size; self.ticket = ticket; self.address = address; self.isNamed = isNamed }
}

/// Where a file really is, for a while.
public struct DirectAddress: Codable, Equatable, Sendable {
    public var url: URL
    public var name: String?
    public var size: Int64?
    /// How many connections the service allows for it.
    public var connections: Int?
    /// True if the user's key is in it. Then it may not even be written down next to an unfinished download.
    public var isSecret: Bool?
    public init(url: URL, name: String? = nil, size: Int64? = nil, connections: Int? = nil, isSecret: Bool? = nil) { self.url = url; self.name = name; self.size = size; self.connections = connections; self.isSecret = isSecret }
}

/// What a service has to say about a link or a torrent.
enum ServiceAnswer: Equatable, Sendable {
    /// It is still busy with it. `ticket` is what to ask about, and `Work` how far it is.
    case working(ticket: String, Work)
    /// It wants to know which files to fetch.
    case choice(ticket: String, [RemoteFile])
    /// - Parameter all: what there should be, if it hasn't got all of that.
    case ready(ticket: String, [RemoteFile], of: [RemoteFile] = [])

    struct Work: Equatable, Sendable {
        enum Stage: Equatable, Sendable { case looking, queued, fetching, stalled, finishing }
        var stage: Stage
        /// From 0 to 1. Starts again when it goes from fetching to finishing.
        var share: Double?
        var bytesPerSecond: Double?
        /// What it is called, once the service knows.
        var name: String?
        var size: Int64?
        /// Seconds until it makes sense to ask again.
        var pause: Double = 5
    }
}

/// A torrent, as the user has it.
public enum TorrentSource: Codable, Equatable, Sendable {
    case magnet(URL)
    case file(Data, name: String)
}

/// Why a service didn't deliver.
struct ServiceProblem: Error, Equatable {
    enum Kind: String, Equatable, Codable {
        /// The key is wrong, was replaced, or isn't confirmed yet.
        case key
        /// The account isn't paid for, or not for this.
        case premium
        /// The service has nothing to do with this host, or can't make sense of the link.
        case unsupported
        /// The host, or the service's part for it, is out of order.
        case hostDown
        /// The file isn't there any more, or the torrent can't be had.
        case gone
        /// Enough for today, from this host or from any.
        case hostLimit, limit
        /// Too many requests in a short time.
        case tooFast
        /// Too many links or torrents under way at once.
        case tooMany
        /// Something else that may be over in a while.
        case later
        /// The file has a password.
        case password
        /// The service isn't allowed to fetch it.
        case blocked
        /// It doesn't like where the request comes from: a VPN or a server.
        case place
        /// It couldn't be reached.
        case network
    }
    var kind: Kind
    /// The service's own words, if they are fit for people.
    var words: String?
    /// Seconds to leave it alone, if it says so.
    var pause: Double?
    init(_ kind: Kind, _ words: String? = nil, pause: Double? = nil) { self.kind = kind; self.words = words; self.pause = pause }
}

/// One of them. An unknown state or an unknown code is never a reason to stop: it counts as "still busy" or as `later`.
protocol LinkService: Sendable {
    var id: ServiceID { get }
    func account() async throws -> ServiceAccount
    func hosts() async throws -> [ServiceHost]
    /// Asks for what is behind a link to a file host.
    func open(_ link: URL, password: String?) async throws -> ServiceAnswer
    /// Asks again about a link that it is busy with.
    func look(atLink ticket: String) async throws -> ServiceAnswer
    /// Whether it has the file behind a link itself, and not only an address. Then `look` has a new address for it, and `open` would have it fetched once more.
    func keeps(_ ticket: String) -> Bool
    /// Hands over a torrent. Returns the ticket for it.
    func add(_ torrent: TorrentSource) async throws -> String
    func look(atTorrent ticket: String) async throws -> ServiceAnswer
    /// Says which files of a torrent it should fetch, by their `id`. Does nothing where that isn't asked for.
    func choose(_ files: [String], of ticket: String) async throws
    /// Takes a torrent out of the user's list at the service. Leaves alone what was there before Downpour has added it.
    func remove(_ ticket: String) async throws
    /// Where a file is right now. Asked for when its download begins or goes on, and never kept.
    func address(of file: RemoteFile) async throws -> DirectAddress
}

/// Talks to a service: puts the key where it belongs, and nowhere else.
struct ServiceLine: Sendable {
    enum Body { case none, form([String: String]), json([String: Any]), parts([Part]), raw(Data, type: String) }
    struct Part { var name: String; var value: Data; var file: String?; var type: String? }

    let base: URL
    let key: String
    private let session: URLSession

    /// - Parameter base: the tests have a server of their own.
    init(_ id: ServiceID, key: String, base: URL? = nil, proxy: ProxySettings? = nil) {
        self.base = base ?? id.base
        // Whoever copies a key often takes an end of line with it.
        self.key = key.filter { !$0.isWhitespace }
        let c = URLSessionConfiguration.download(jar: nil, proxy: proxy, perHost: 4)
        c.httpCookieAcceptPolicy = .never
        c.httpShouldSetCookies = false
        c.timeoutIntervalForRequest = 45
        c.timeoutIntervalForResource = 120
        session = URLSession(configuration: c)
    }

    /// - Parameters:
    ///   - path: what comes after the base address, such as "/user".
    ///   - query: for what belongs into the address. Everything in there is encoded.
    ///   - signsIn: false for a call that takes the key in another way.
    /// - Returns: the answer whatever its status is, because some services put their reasons into any of them.
    func ask(_ method: String = "GET", _ path: String, query: [String: String] = [:], _ body: Body = .none, signsIn: Bool = true) async throws -> (status: Int, data: Data, headers: [String: String]) {
        var parts = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        parts.path += path
        if !query.isEmpty { parts.percentEncodedQuery = Self.encoded(query) }
        var r = URLRequest(url: parts.url!)
        r.httpMethod = method
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        r.setValue("Downpour", forHTTPHeaderField: "User-Agent")
        if signsIn { r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        switch body {
        case .none: break
        case .form(let values):
            r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            r.httpBody = Data(Self.encoded(values).utf8)
        case .json(let values):
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: values)
        case .parts(let list):
            let border = "downpour-\(UUID().uuidString)"
            r.setValue("multipart/form-data; boundary=\(border)", forHTTPHeaderField: "Content-Type")
            var data = Data()
            func add(_ s: String) { data.append(Data(s.utf8)) }
            for p in list {
                let plain = { (s: String) in s.replacingOccurrences(of: "\"", with: "%22").replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "") }
                add("--\(border)\r\nContent-Disposition: form-data; name=\"\(plain(p.name))\"" + (p.file.map { "; filename=\"\(plain($0))\"" } ?? "") + "\r\n")
                if let type = p.type { add("Content-Type: \(type)\r\n") }
                add("\r\n"); data.append(p.value); add("\r\n")
            }
            add("--\(border)--\r\n")
            r.httpBody = data
        case .raw(let data, let type):
            r.setValue(type, forHTTPHeaderField: "Content-Type")
            r.httpBody = data
        }
        do {
            let (data, response) = try await session.data(for: r, delegate: StaysHere())
            guard let http = response as? HTTPURLResponse else { throw ServiceProblem(.network) }
            return (http.statusCode, data, Dictionary(http.allHeaderFields.compactMap { k, v in (k as? String).map { ($0.lowercased(), "\(v)") } }) { a, _ in a })
        } catch let e as ServiceProblem { throw e } catch {
            try Task.checkCancellation()
            // Its own words could contain the address, and one service wants the key in there.
            throw ServiceProblem(.network)
        }
    }

    /// Everything but letters, numbers and "-._~" is encoded, also "+" and "&", which some would read as something else.
    static func encoded(_ values: [String: String]) -> String {
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return values.sorted { $0.key < $1.key }.map { "\($0.addingPercentEncoding(withAllowedCharacters: plain) ?? "")=\($1.addingPercentEncoding(withAllowedCharacters: plain) ?? "")" }.joined(separator: "&")
    }
}

/// Follows no redirect. It could lead the key, or what the user asks for, to somebody else, and it could lead to a file that is meant
/// for the disk and not for the memory. Whoever asked gets to see where it would have gone.
private final class StaysHere: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
