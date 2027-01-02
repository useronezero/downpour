import Foundation

/// A server as browsers tell them apart: how it is spoken to, its name, and the port. A login belongs to exactly
/// one of these.
public struct Site: Hashable, Codable, Sendable {
    public var scheme: String
    public var host: String
    public var port: Int

    private static let ports = ["http": 80, "https": 443, "ftp": 21, "ftps": 990]

    public init?(_ url: URL?) {
        guard let url, let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty, let usual = Self.ports[scheme] else { return nil }
        self.scheme = scheme
        self.host = host
        port = url.port ?? usual
    }

    init(_ space: URLProtectionSpace) {
        scheme = space.protocol?.lowercased() ?? "http"
        host = space.host.lowercased()
        port = space.port > 0 ? space.port : Self.ports[scheme] ?? 80
    }

    private var bracketed: String { host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host }
    /// "https://example.com:8443", the way browsers write it.
    public var text: String { "\(scheme)://\(name)" }
    /// For people: "example.com", with the port only if it is an unusual one.
    public var name: String { port == Self.ports[scheme] ? bracketed : "\(bracketed):\(port)" }
}

/// A name and password for one server.
public struct Login: Codable, Equatable, Sendable {
    public var site: Site
    public var user: String
    /// Never written to a file. After a restart it comes from the keychain, or the user is asked again.
    public var password: String?
    private enum CodingKeys: String, CodingKey { case site, user }

    public init(site: Site, user: String, password: String?) { self.site = site; self.user = user; self.password = password }
}

extension URL {
    /// "https://x.com/a?token=b" → "https://x.com/a"
    var withoutQuery: URL {
        var parts = URLComponents(url: self, resolvingAgainstBaseURL: true)
        parts?.query = nil
        return parts?.url ?? URL(string: "about:blank")!
    }

    /// Whoever wants this wants the page, and not a file that it leads to. The front page has no questions: shops give out files as "/?download_file=12".
    var isPageItself: Bool { path(percentEncoded: true).count < 2 && query?.isEmpty != false || ["htm", "html", "xhtml", "shtml"].contains(FileNaming.fileType(of: FileNaming.last(of: self))) }

    /// The same address without "name:password@", and what was there.
    public var separated: (url: URL, user: String?, password: String?) {
        guard user != nil || password != nil, var parts = URLComponents(url: self, resolvingAgainstBaseURL: true) else { return (self, nil, nil) }
        let login = (parts.user, parts.password)
        parts.user = nil
        parts.password = nil
        return (parts.url ?? self, login.0, login.1)
    }
}

/// Watches over requests that go through URLSession: follows redirects the way a browser would, and gives the
/// user's login to nobody but the server it is for.
class SessionGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let spec: RequestSpec
    init(_ spec: RequestSpec) { self.spec = spec }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(spec.redirected(request, of: task.originalRequest))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let answer = spec.answer(to: challenge) { completionHandler(.useCredential, answer) } else { completionHandler(.performDefaultHandling, nil) }
    }
}
