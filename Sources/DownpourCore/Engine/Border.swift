import Foundation

/// Which servers a page may make Downpour talk to. One on the internet must not get it to ask anything in the user's own
/// network, such as a router, a printer, or a program on this Mac. A page that is there itself may.
final class Border: @unchecked Sendable {
    private let home: String?
    /// Google's store doesn't accept extensions that have to do with YouTube. What comes from that one must leave it alone.
    let leavesOutYouTube: Bool
    private let isLocal: @Sendable (String) -> Bool
    private let leadsHome: @Sendable (String) async -> Bool, livesHome: @Sendable (String) async -> Bool, leadsNowhere: @Sendable (String) async -> Bool
    private let lock = NSLock()
    private var isHomeInside: Bool?
    private var lookups: [String: Task<Bool, Never>] = [:]

    static let web: Set<String> = ["http", "https"]

    /// - Parameters:
    ///   - page: nil if nobody knows. Then it could be anywhere.
    ///   - isLocal: whether a name or number belongs to the user's own network. Tests see that differently.
    ///   - leadsHome: the same for what a name stands for.
    ///   - livesHome: whether it stands for nothing else.
    ///   - leadsNowhere: whether an ad blocker on the user's network has taken a name out.
    init(around page: URL?, leavesOutYouTube: Bool = false, isLocal: @escaping @Sendable (String) -> Bool = { ContentFinder.isLocal($0) }, leadsHome: @escaping @Sendable (String) async -> Bool = { await ContentFinder.leadsHome($0) },
         livesHome: @escaping @Sendable (String) async -> Bool = { await ContentFinder.livesHome($0) }, leadsNowhere: @escaping @Sendable (String) async -> Bool = { await ContentFinder.leadsNowhere($0) }) {
        home = page?.host?.lowercased(); self.leavesOutYouTube = leavesOutYouTube; self.isLocal = isLocal; self.leadsHome = leadsHome; self.livesHome = livesHome; self.leadsNowhere = leadsNowhere
    }

    /// Behind a proxy, names are looked up there, and must not leak out here.
    convenience init(around page: URL?, proxy: ProxySettings?, leavesOutYouTube: Bool = false) {
        if proxy == nil { self.init(around: page, leavesOutYouTube: leavesOutYouTube) } else { self.init(around: page, leavesOutYouTube: leavesOutYouTube, leadsHome: { _ in false }) }
    }

    func prepare() async {
        guard lock.withLock({ isHomeInside == nil }) else { return }
        var inside = home.map(isLocal) ?? false
        // Anybody can have a name that leads to their own server, and there as well.
        if !inside, let home, await lookUp(home) { inside = await livesHome(home) }
        lock.withLock { isHomeInside = inside }
    }

    // MARK: YouTube

    private func avoids(_ url: URL) -> Bool { leavesOutYouTube && Self.isYouTube(url) }

    static func isYouTube(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return ["youtube.com", "youtu.be", "youtube-nocookie.com", "googlevideo.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Whether a page has a video from there built into it. A link to one, or to somebody's channel, is no more than that.
    static func hasYouTube(_ text: String, at page: URL) -> Bool {
        let scan = PageScan.html(text, at: page), links = Set(scan.references.lazy.filter { $0.kind == .link }.map { ContentFinder.key($0.url) })
        func isVideo(_ url: URL) -> Bool { isYouTube(url) && (ContentFinder.video(at: url) != nil || url.path.contains("/embed") || url.host?.lowercased().hasSuffix("googlevideo.com") == true) }
        return scan.references.contains { $0.kind != .link && isYouTube($0.url) } || (scan.extras.map(\.url) + PageScan.addresses(in: text, at: page).map(\.url)).contains { isVideo($0) && !links.contains(ContentFinder.key($0)) }
    }

    /// What to tell the video engine, which follows whatever it finds on a page.
    /// - Parameter isRead: somebody has read the page, and there is nothing of theirs on it. Otherwise, the engine may only do
    ///   what it does for certain websites, and not go wherever a page or a post leads.
    func options(isRead: Bool) -> [String] { leavesOutYouTube ? ["--use-extractors", "default,-youtube.*" + (isRead ? "" : ",-generic")] : [] }

    // MARK: The video engine

    /// Whether the video engine may see a page. It goes wherever that leads, and knows nothing of all this. So every video, sound
    /// and page that is built into it has to be somewhere it may go.
    func isHarmless(_ text: String, at page: URL) async -> Bool {
        if leavesOutYouTube, Self.hasYouTube(text, at: page) { return false }
        let most = 30_000, scan = PageScan.html(text, at: page, most: most), named = PageScan.addresses(in: text, at: page, most: most).map(\.url)
        // With as many as that, there is no telling what else is there.
        guard !Task.isCancelled, max(scan.references.count, scan.extras.count, named.count) < most, let metas = PageScan.metas(in: text, at: page) else { return false }
        func servers(_ list: [URL]) -> [String: URL] { Dictionary(list.map { ($0.host?.lowercased() ?? "", $0) }) { first, _ in first }.filter { !ContentFinder.isKnownNoise($0.key) } }
        let built = scan.references + scan.extras, media = servers(built.filter { $0.kind == .media }.map(\.url) + metas + named.filter { ContentFinder.isPlaylist($0) || [.video, .audio].contains(ContentFinder.kind(of: $0)) })
        let frames = servers(built.filter { $0.kind == .frame }.map(\.url)).filter { media[$0.key] == nil }
        guard media.count + frames.count <= 50 else { return false }
        return await withTaskGroup(of: Bool.self) { group in
            for url in media.values { group.addTask { await self.mayPass(url) } }
            // Nobody gets to see a frame that a blocker has taken out, and the video is somewhere else.
            for (host, url) in frames { group.addTask { if await self.mayPass(url) { true } else if self.isOpen(url) { await self.leadsNowhere(host) } else { false } } }
            return await group.allSatisfy { $0 }
        }
    }

    // MARK: The user's own network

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

    /// Whether a quality that a playlist names may be offered. The download itself doesn't ask any more.
    func mayPass(_ source: MediaSource?) async -> Bool {
        guard case .hls(let playlist, let audio)? = source else { return true }
        for url in [playlist, audio].compactMap({ $0 }) {
            guard !Task.isCancelled, await mayPass(url) else { return false }
        }
        return true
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
    private let border: Border, cookies: Cookies?
    /// - Parameter cookies: where to put those that somebody hands out on the way.
    init(_ spec: RequestSpec, _ border: Border, _ cookies: Cookies? = nil) { self.border = border; self.cookies = cookies; super.init(spec) }

    override func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                             newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        cookies?.keep(from: response, by: session)
        let next = spec.redirected(request, of: task.originalRequest)
        Task { [border] in
            if let url = next?.url, await border.mayPass(url) { completionHandler(next) } else { completionHandler(nil) }
        }
    }
}
