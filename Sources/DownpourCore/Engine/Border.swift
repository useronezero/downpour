import Foundation

/// Which servers a page may make Downpour talk to. One on the internet must not get it to ask anything in the user's own
/// network, such as a router, a printer, or a program on this Mac. A page that is there itself may.
final class Border: @unchecked Sendable {
    private let home: String?
    private let avoided: Set<String>
    private let isLocal: @Sendable (String) -> Bool
    private let leadsHome: @Sendable (String) async -> Bool
    private let lock = NSLock()
    private var isHomeInside: Bool?
    private var lookups: [String: Task<Bool, Never>] = [:]

    static let web: Set<String> = ["http", "https"]
    /// Google's store doesn't accept extensions that have to do with these.
    static let youTube: Set<String> = ["youtube.com", "youtu.be", "youtube-nocookie.com", "googlevideo.com"]

    /// - Parameters:
    ///   - page: nil if nobody knows. Then it could be anywhere.
    ///   - avoided: websites to leave alone altogether.
    ///   - isLocal: whether a name or number belongs to the user's own network. Tests see that differently.
    ///   - leadsHome: the same for what a name stands for.
    init(around page: URL?, avoiding avoided: Set<String> = [], isLocal: @escaping @Sendable (String) -> Bool = { ContentFinder.isLocal($0) }, leadsHome: @escaping @Sendable (String) async -> Bool = { await ContentFinder.leadsHome($0) }) {
        home = page?.host?.lowercased(); self.avoided = avoided; self.isLocal = isLocal; self.leadsHome = leadsHome
    }

    /// Behind a proxy, names are looked up there, and must not leak out here.
    convenience init(around page: URL?, proxy: ProxySettings?, avoiding avoided: Set<String> = []) {
        if proxy == nil { self.init(around: page, avoiding: avoided) } else { self.init(around: page, avoiding: avoided, leadsHome: { _ in false }) }
    }

    func prepare() async {
        guard lock.withLock({ isHomeInside == nil }) else { return }
        var inside = home.map(isLocal) ?? false
        if !inside, let home { inside = await lookUp(home) }
        lock.withLock { isHomeInside = inside }
    }

    /// There are websites to leave alone.
    var isPicky: Bool { !avoided.isEmpty }
    /// Whether something of theirs is built into a page. A link to them is no more than that.
    func isIn(_ text: String, at page: URL) -> Bool {
        guard isPicky else { return false }
        let links = Set(PageScan.html(text, at: page).references.lazy.filter { $0.kind == .link }.map(\.url.absoluteString))
        return PageScan.html(text, at: page).extras.contains { avoids($0.url) } || PageScan.addresses(in: text, at: page).contains { avoids($0.url) && !links.contains($0.url.absoluteString) }
    }

    /// Whether this is on one of the websites to leave alone.
    func avoids(_ url: URL) -> Bool {
        guard !avoided.isEmpty, let host = url.host?.lowercased() else { return false }
        return avoided.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Going by the address as it is written.
    func isOpen(_ url: URL, _ schemes: Set<String> = web) -> Bool {
        guard schemes.contains(url.scheme?.lowercased() ?? ""), let host = url.host, !host.isEmpty, !avoids(url) else { return false }
        return lock.withLock { isHomeInside == true } || !isLocal(host)
    }

    /// Also finds out where the name leads.
    func mayPass(_ url: URL) async -> Bool {
        await prepare()
        guard isOpen(url), let host = url.host?.lowercased() else { return false }
        if host == home || lock.withLock({ isHomeInside == true }) { return true }
        return await !lookUp(host)
    }

    private func lookUp(_ host: String) async -> Bool {
        let task = lock.withLock { () -> Task<Bool, Never> in
            if let known = lookups[host] { return known }
            let new = Task { [leadsHome] in await leadsHome(host) }
            lookups[host] = new
            return new
        }
        return await task.value
    }
}

/// Follows redirects the way a browser would, but not across the border.
final class Guide: SessionGuard, @unchecked Sendable {
    private let border: Border
    init(_ spec: RequestSpec, _ border: Border) { self.border = border; super.init(spec) }

    override func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                             newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let next = spec.redirected(request, of: task.originalRequest)
        Task { [border] in
            if let url = next?.url, await border.mayPass(url) { completionHandler(next) } else { completionHandler(nil) }
        }
    }
}
