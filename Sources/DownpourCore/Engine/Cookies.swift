import Foundation

/// The cookies of one visitor. Each only ever goes to the site that it belongs to.
///
/// Apple's jars crash when somebody as much as looks into one while URLSession is busy with it, and no lock of ours helps against that. So
/// once URLSession has got a jar, nobody else touches it. Everybody else goes to a second one, which is told the same.
final class Cookies: @unchecked Sendable {
    private let lock = NSLock(), own = URLSessionConfiguration.ephemeral.httpCookieStorage
    private var shared: HTTPCookieStorage?
    /// There is something that URLSession doesn't know yet.
    private var isOutdated = true

    init(_ visitor: RequestSpec) { visitor.fill(own) }

    /// For URLSession only. If it is another one than the last time, it takes a new URLSession to use it.
    var jar: HTTPCookieStorage? {
        lock.withLock {
            guard isOutdated else { return shared }
            isOutdated = false
            shared = URLSessionConfiguration.ephemeral.httpCookieStorage
            shared?.cookieAcceptPolicy = .always
            own?.cookies?.forEach { shared?.setCookie($0) }
            return shared
        }
    }

    var all: [HTTPCookie] { lock.withLock { own?.cookies ?? [] } }
    func all(for url: URL) -> [HTTPCookie] { lock.withLock { own?.cookies(for: url) ?? [] } }

    /// What the visitor has got in the meantime.
    func add(_ visitor: RequestSpec) {
        guard !visitor.cookies.isEmpty else { return }
        lock.withLock { visitor.fill(own); isOutdated = true }
    }

    /// What a server has handed out. The URLSession that has asked puts it into its jar by itself.
    func keep(from http: HTTPURLResponse, by session: URLSession) {
        guard let url = http.url, let fields = http.allHeaderFields as? [String: String] else { return }
        let new = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        guard !new.isEmpty else { return }
        lock.withLock {
            // That one can be from before the last change, and its jar is no longer in use.
            let isKnown = isOutdated || session.configuration.httpCookieStorage === shared
            func all() -> Set<[String]> { Set((own?.cookies ?? []).map { [$0.name, $0.value, $0.domain, $0.path] }) }
            let before = isKnown ? [] : all()
            own?.setCookies(new, for: url, mainDocumentURL: nil)
            if !isKnown, all() != before { isOutdated = true }
        }
    }
}
