import Foundation

/// The cookies of one visitor. Each only ever goes to the site that it belongs to.
///
/// Apple's jars crash when somebody as much as looks into one while URLSession is busy with it, and no lock of ours helps against that. So
/// once URLSession has got a jar, nobody else touches it. Everybody else, such as a `Wire`, goes to a second one, which is told the same.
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

    /// The way it is written in a request. Nil if there are none for this address.
    func line(for url: URL) -> String? {
        // For this Mac itself, a jar also hands out those that are only meant for https. URLSession doesn't send them.
        let some = all(for: url).filter { url.scheme?.lowercased() == "https" || !$0.isSecure }
        return some.isEmpty ? nil : HTTPCookie.requestHeaderFields(with: some)["Cookie"]
    }

    /// What the visitor has got in the meantime.
    func add(_ visitor: RequestSpec) {
        guard !visitor.cookies.isEmpty else { return }
        lock.withLock { visitor.fill(own); isOutdated = true }
    }

    /// What a server has handed out.
    /// - Parameter session: the URLSession that has asked, which puts it into its jar by itself. Nil if it was a wire.
    func keep(from http: HTTPURLResponse, by session: URLSession?) {
        guard let url = http.url, let fields = http.allHeaderFields as? [String: String] else { return }
        keep(HTTPCookie.cookies(withResponseHeaderFields: fields, for: url), from: url, by: session)
    }
    func keep(_ new: [HTTPCookie], from url: URL, by session: URLSession? = nil) {
        guard !new.isEmpty else { return }
        lock.withLock {
            // One of URLSession's can be from before the last change, and its jar is no longer in use.
            let isKnown = isOutdated || session != nil && session?.configuration.httpCookieStorage === shared
            func all() -> Set<[String]> { Set((own?.cookies ?? []).map { [$0.name, $0.value, $0.domain, $0.path] }) }
            let before = isKnown ? [] : all()
            own?.setCookies(new, for: url, mainDocumentURL: nil)
            if !isKnown, all() != before { isOutdated = true }
        }
    }
}
