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
    public var username: String?
    public var password: String?

    public init(url: URL, referrer: String? = nil, userAgent: String? = nil, headers: [String: String] = [:],
                cookies: [BrowserCookie] = [], username: String? = nil, password: String? = nil) {
        self.url = url; self.referrer = referrer; self.userAgent = userAgent
        self.headers = headers; self.cookies = cookies
        self.username = username; self.password = password
    }

    /// Used when a download did not come from a browser. Some servers turn away unknown clients.
    public static let defaultUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    /// Headers that belong to one connection or that the engine sets itself.
    private static let managed: Set<String> = [
        "accept-encoding", "connection", "content-length", "cookie", "host", "if-match", "if-modified-since",
        "if-none-match", "if-range", "if-unmodified-since", "keep-alive", "proxy-connection", "range", "te",
        "transfer-encoding", "upgrade", "upgrade-insecure-requests", "sec-fetch-dest", "sec-fetch-mode",
        "sec-fetch-site", "sec-fetch-user", "purpose", "priority",
    ]
    /// Headers that must not follow a redirect to a different host.
    private static let secrets: Set<String> = ["authorization", "proxy-authorization", "x-csrf-token", "x-xsrf-token"]

    /// - Parameter target: where to send it, when that is not `url` (after a redirect).
    func urlRequest(to target: URL? = nil, range: String? = nil) -> URLRequest {
        let target = target ?? url
        var r = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 3600)
        let sameHost = target.host?.lowercased() == url.host?.lowercased()
        r.setValue("*/*", forHTTPHeaderField: "Accept")
        for (name, value) in headers {
            let key = name.lowercased()
            if Self.managed.contains(key) || (!sameHost && Self.secrets.contains(key)) { continue }
            r.setValue(value, forHTTPHeaderField: name)
        }
        r.setValue(userAgent ?? Self.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        if let referrer, !referrer.isEmpty { r.setValue(referrer, forHTTPHeaderField: "Referer") }
        // Compressed transfers cannot be split into byte ranges.
        r.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range { r.setValue(range, forHTTPHeaderField: "Range") }
        return r
    }

    /// The same visitor asking for something else. A login for one server is of no concern to another.
    /// Cookies can stay, because each knows where it belongs.
    public func aimed(at other: URL, from page: URL? = nil) -> RequestSpec {
        var r = self
        r.url = other
        if other.host?.lowercased() != url.host?.lowercased() { r.headers = [:]; r.username = nil; r.password = nil }
        if let page { r.referrer = page.absoluteString }
        return r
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

    public var message: String {
        switch self {
        case .http(let code) where code == 404 || code == 410: return "The file isn't on the server any more (\(code))."
        case .http(403): return "The server refused access to this file (403)."
        case .http(429): return "The server says there have been too many requests (429). Try again later."
        case .http(let code) where code >= 500: return "The server is having problems (\(code)). Try again later."
        case .http(let code): return "The server answered with an error (\(code))."
        case .linkExpired(let code): return "This link has expired (\(code)). Update it to carry on where it stopped."
        case .authRequired: return "This site needs a user name and password."
        case .fileChanged: return "The file on the server has changed since this download started."
        case .cannotResume: return "The server no longer allows this download to be resumed."
        case .differentFile: return "That link leads to a different file. What you already have is safe, so try another link."
        case .sizeMismatch(let expected, let got):
            return "The file ended early: got \(got.formatted(.byteCount(style: .file))) of \(expected.formatted(.byteCount(style: .file)))."
        case .diskFull(let needed): return "There isn't enough disk space. \(needed.formatted(.byteCount(style: .file))) is needed."
        case .cannotWrite(let why): return "Couldn't write to the download folder: \(why)."
        case .network(let why): return why
        case .insecure(let why): return "The connection isn't secure: \(why)"
        case .damaged: return "The file keeps arriving damaged. Something between this Mac and the server is changing it."
        case .protected: return "This video is protected by DRM and can't be downloaded."
        case .unsupported(let why): return why
        }
    }

    /// The same link will never work, but a new link to the same file would.
    public var needsFreshLink: Bool { if case .linkExpired = self { return true } else { return self == .differentFile } }
    public var needsRestart: Bool { [.fileChanged, .cannotResume, .damaged].contains(self) }
}
