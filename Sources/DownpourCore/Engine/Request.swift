import Foundation

/// A cookie as the browser extension reports it.
public struct BrowserCookie: Codable, Equatable, Sendable {
    public var name: String
    public var value: String
    public var domain: String
    public var path: String
    public var secure: Bool
    public var hostOnly: Bool

    public init(name: String, value: String, domain: String, path: String = "/", secure: Bool = false, hostOnly: Bool = true) {
        self.name = name; self.value = value; self.domain = domain
        self.path = path; self.secure = secure; self.hostOnly = hostOnly
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        value = try c.decode(String.self, forKey: .value)
        domain = try c.decode(String.self, forKey: .domain)
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? "/"
        secure = try c.decodeIfPresent(Bool.self, forKey: .secure) ?? false
        hostOnly = try c.decodeIfPresent(Bool.self, forKey: .hostOnly) ?? true
    }

    var httpCookie: HTTPCookie? {
        let bare = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: value, .path: path, .domain: hostOnly ? bare : "." + bare,
        ]
        if secure { properties[.secure] = "TRUE" }
        return HTTPCookie(properties: properties)
    }
}

/// Everything needed to ask a server for a file the way the browser would have.
public struct RequestSpec: Codable, Equatable, Sendable {
    public var url: URL
    public var referrer: String?
    public var userAgent: String?
    public var headers: [String: String]
    public var cookies: [BrowserCookie]
    /// How the browser has asked for something that comes with it, such as the key of an encrypted stream. Only goes to that very address.
    public var others: [Other] = []
    public struct Other: Codable, Equatable, Sendable {
        public var url: URL
        public var headers: [String: String]
        public init(url: URL, headers: [String: String]) { self.url = url; self.headers = headers }
    }
    /// One for each server that wants to know who is asking. There can be several along a chain of redirects.
    public var logins: [Login] = []

    public init(url: URL, referrer: String? = nil, userAgent: String? = nil, headers: [String: String] = [:],
                cookies: [BrowserCookie] = [], username: String? = nil, password: String? = nil) {
        self.url = url; self.referrer = referrer; self.userAgent = userAgent
        self.headers = headers; self.cookies = cookies
        if let username, let site = Site(url) { logins = [Login(site: site, user: username, password: password)] }
    }

    /// Only the address has to be there, so that lists written by other versions of the app still open.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(url: try c.decode(URL.self, forKey: .url))
        c.read(.headers, &headers); c.read(.cookies, &cookies); c.read(.logins, &logins); c.read(.others, &others)
        referrer = try? c.decodeIfPresent(String.self, forKey: .referrer)
        userAgent = try? c.decodeIfPresent(String.self, forKey: .userAgent)
    }

    /// The login for the server that `url` is on.
    public var login: Login? { Site(url).flatMap { site in logins.first { $0.site == site } } }

    mutating func use(_ login: Login) {
        logins.removeAll { $0.site == login.site }
        logins.append(login)
    }

    /// Used when a download did not come from a browser. Some servers turn away unknown clients.
    public static let defaultUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    /// For servers that have something else for browsers.
    static let ownName = "Downpour/" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1")
    var hasOwnName: Bool { userAgent?.hasPrefix("Downpour/") == true }

    /// Headers that belong to one connection or that the engine sets itself.
    private static let managed: Set<String> = [
        "accept-encoding", "connection", "content-length", "cookie", "host", "if-match", "if-modified-since",
        "if-none-match", "if-range", "if-unmodified-since", "keep-alive", "proxy-authorization", "proxy-connection", "range",
        "referer", "te", "transfer-encoding", "upgrade", "upgrade-insecure-requests", "sec-fetch-dest", "sec-fetch-mode",
        "sec-fetch-site", "sec-fetch-user", "purpose", "priority",
    ]
    /// The only ones that may also go to another server. Any other could be a key to the first one.
    private static let harmless: Set<String> = ["accept", "accept-language", "dnt", "sec-gpc", "origin"]

    /// - Parameter target: where to send it, when that is not `url` (after a redirect, say).
    func urlRequest(to target: URL? = nil, range: String? = nil) -> URLRequest {
        let target = target ?? url, isHome = Site(target) == Site(url)
        var r = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 3600)
        r.setValue("*/*", forHTTPHeaderField: "Accept")
        for (name, value) in headers {
            let key = name.lowercased()
            if Self.managed.contains(key) || !isHome && !Self.harmless.contains(key) { continue }
            // Says no more than the shortened referrer, and follows the same rule.
            if key == "origin", !isHome, value.lowercased().hasPrefix("https:"), target.scheme?.lowercased() != "https" { continue }
            r.setValue(value, forHTTPHeaderField: name)
        }
        if let other = others.first(where: { $0.url == target }) { for (name, value) in other.headers where !Self.managed.contains(name.lowercased()) { r.setValue(value, forHTTPHeaderField: name) } }
        r.setValue(userAgent ?? Self.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        // What the browser said to this server is right as it is. Others get to know less.
        let referrer = referrer.flatMap { $0.isEmpty ? nil : $0 }
        r.setValue(isHome ? referrer : referrer.flatMap(URL.init(string:)).flatMap { Self.referrer(from: $0, to: target) }, forHTTPHeaderField: "Referer")
        // Compressed transfers cannot be split into byte ranges.
        r.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range { r.setValue(range, forHTTPHeaderField: "Range") }
        return r
    }

    /// Which page a request came from, as browsers tell it unless the page wants something else: the whole
    /// address within a site, only the name to other sites, and nothing at all from a secure page to an insecure
    /// server. Addresses can contain secrets.
    public static func referrer(from page: URL, to target: URL) -> String? {
        guard let from = Site(page), let to = Site(target) else { return nil }
        if from != to { return from.scheme == "https" && to.scheme != "https" ? nil : from.text + "/" }
        guard var parts = URLComponents(url: page.separated.url, resolvingAgainstBaseURL: true) else { return nil }
        parts.fragment = nil
        return parts.string
    }

    /// The request after a redirect. It keeps what was asked for, but not what was meant for the first server only.
    func redirected(_ next: URLRequest, of original: URLRequest?) -> URLRequest? {
        guard let target = next.url, ["http", "https"].contains(target.scheme?.lowercased() ?? "") else { return nil }
        var r = urlRequest(to: target, range: original?.value(forHTTPHeaderField: "Range"))
        for name in ["Accept", "Accept-Encoding"] { if let value = original?.value(forHTTPHeaderField: name) { r.setValue(value, forHTTPHeaderField: name) } }
        if let page = original?.value(forHTTPHeaderField: "Referer").flatMap(URL.init(string:)) { r.setValue(Self.referrer(from: page, to: target), forHTTPHeaderField: "Referer") }
        r.timeoutInterval = original?.timeoutInterval ?? r.timeoutInterval
        return r
    }

    /// The user's login for whoever is asking, if there is one.
    func answer(to challenge: URLAuthenticationChallenge) -> URLCredential? {
        let space = challenge.protectionSpace
        let kinds = [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM]
        guard kinds.contains(space.authenticationMethod), !space.isProxy(), challenge.previousFailureCount == 0,
              let login = logins.first(where: { $0.site == Site(space) }), let password = login.password else { return nil }
        return URLCredential(user: login.user, password: password, persistence: .forSession)
    }

    /// What to tell macOS when somebody wants to know who is asking.
    func reply(to challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if let login = answer(to: challenge) { return (.useCredential, login) }
        // Windows servers offer Kerberos first, and a name and a password after that. Unless it is turned down, macOS never gets that far. Whoever hasn't given a name may
        // well be known there by other means.
        let space = challenge.protectionSpace
        if space.authenticationMethod == NSURLAuthenticationMethodNegotiate, !space.isProxy(), logins.contains(where: { $0.site == Site(space) && $0.password != nil }) { return (.rejectProtectionSpace, nil) }
        return (.performDefaultHandling, nil)
    }

    /// The same visitor asking for something else. What was meant for one server is of no concern to another.
    /// Cookies and logins can stay, because each knows where it belongs.
    public func aimed(at other: URL, from page: URL? = nil) -> RequestSpec {
        var r = self
        r.url = other
        if Site(other) != Site(url) { r.headers = headers.filter { Self.harmless.contains($0.key.lowercased()) } }
        r.referrer = page.flatMap { Self.referrer(from: $0, to: other) }
        return r
    }

    /// Takes "name:password@" out of the address, where it would end up in lists and logs.
    mutating func separateLogin() {
        let (clean, user, secret) = url.separated
        guard clean != url else { return }
        url = clean
        if let user, let site = Site(clean) { use(Login(site: site, user: user, password: secret)) }
    }

    /// Cookies go in a jar rather than a header, so each is only ever sent to the site it belongs to.
    func fill(_ jar: HTTPCookieStorage?) {
        guard let jar else { return }
        jar.cookieAcceptPolicy = .always
        for cookie in cookies { if let c = cookie.httpCookie { jar.setCookie(c) } }
    }
}

public enum DownloadError: Error, Equatable, Codable, Sendable {
    case http(Int)
    case linkExpired(Int)
    /// With the server that wants to know, written like "https://example.com".
    case authRequired(String?)
    case fileChanged
    case cannotResume
    /// A link the user supplied leads somewhere else than the download it was meant to continue.
    case differentFile
    case sizeMismatch(expected: Int64, got: Int64)
    case diskFull(needed: Int64)
    case cannotWrite(String)
    case network(String)
    case insecure(String)
    case protected
    case damaged
    case unsupported(String)
    /// A link service couldn't do it, for a reason that the user may want to look into.
    case service(String)
    /// The file host wants a password for this very file.
    case passwordRequired
    /// The unfinished file isn't where it was. Somebody has renamed or moved its folder, or has thrown it away.
    case partGone(file: String, folder: String)
    /// The same, but there is nothing that could be put back, or the server doesn't let anybody go on with it.
    case partDeleted(file: String)
    /// Instead of the file: that somebody has to sign in first, or that it isn't there any more. Many servers send that as if all were well.
    case sentPage

    public var message: String {
        switch self {
        case .http(let code) where code == 404 || code == 410: return "The file isn’t on the server any more (\(code))."
        case .http(403): return "The server refused access to this file (403)."
        case .http(429): return "The server says there have been too many requests (429). Try again later."
        case .http(let code) where code >= 500: return "The server is having problems (\(code)). Try again later."
        case .http(let code): return "The server answered with an error (\(code))."
        case .linkExpired: return "This link has expired. Get a new one and the download goes on."
        case .authRequired: return "This site needs a user name and password."
        case .fileChanged: return "The file on the server has changed since this download started."
        case .cannotResume: return "The server no longer allows this download to be resumed."
        case .differentFile: return "That link leads to a different file. What you already have is safe, so try another link."
        case .sizeMismatch(let expected, let got):
            return "The file ended early: got \(got.formatted(.byteCount(style: .file))) of \(expected.formatted(.byteCount(style: .file)))."
        case .diskFull(let needed): return "There isn’t enough disk space." + (needed > 0 ? " \(needed.formatted(.byteCount(style: .file))) is needed." : "")
        case .cannotWrite(let why): // What macOS says is a whole sentence.
            return "Couldn’t write to the download folder: \(why)" + (why.hasSuffix(".") ? "" : ".")
        case .network(let why): return why
        case .insecure(let why): return "The connection isn’t secure: \(why)"
        case .damaged: return "The file keeps arriving damaged. Something between this Mac and the server is changing it."
        case .protected: return "This video is protected by DRM and can’t be downloaded."
        case .unsupported(let why), .service(let why): return why
        case .passwordRequired: return "This file has a password."
        case .partGone(let file, let folder): return "“\(file)” isn’t in “\(folder)” any more. Put it back and try again, or start over."
        case .partDeleted(let file): return "“\(file)” was deleted, so this download has to start over."
        case .sentPage: return "The server sent a web page instead of the file."
        }
    }

    /// For a video whose key everybody gets, but not this one.
    static let wrongKey = unsupported("The key that this site gives out doesn’t fit the video. Play it in the browser, and try again from there.")

    static func partGone(_ part: URL) -> DownloadError { .partGone(file: part.lastPathComponent, folder: FileManager.default.displayName(atPath: part.deletingLastPathComponent().path)) }

    /// The same link will never work, but a new link to the same file would.
    public var needsFreshLink: Bool { if case .linkExpired = self { return true } else { return self == .differentFile } }
    public var needsRestart: Bool { if case .partGone = self { return true } else { return [.fileChanged, .cannotResume, .damaged].contains(self) } }
}
