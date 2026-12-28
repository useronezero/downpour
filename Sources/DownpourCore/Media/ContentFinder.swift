import Foundation

/// Looks for everything on a page that can be downloaded, by every means there is.
public final class ContentFinder: @unchecked Sendable {
    /// Something the browser has come across on the page. Without a browser there are none, and the page is read here.
    public struct Lead: Sendable, Equatable {
        public enum Way: String, Sendable {
            /// Something to click.
            case link
            /// What a player or picture on the page shows.
            case media, picture
            /// The browser has fetched it, and says it is a playlist or a media file.
            case stream, file
            /// Any other request the page has made. It could be a playlist under another name.
            case request
            /// Written somewhere in the page: in a script, in data, or in disguise.
            case mention
            /// Another page inside this one, such as an embedded player.
            case frame
        }
        public var url: URL
        public var way: Way
        public var text: String?
        /// What the browser said when it asked for this itself.
        public var headers: [String: String]
        /// The page it is on, when that is one inside the main page.
        public var page: URL?
        /// A small picture of it.
        public var picture: URL?

        public init(url: URL, way: Way, text: String? = nil, headers: [String: String] = [:], page: URL? = nil, picture: URL? = nil) {
            self.url = url; self.way = way; self.text = text; self.headers = headers; self.page = page; self.picture = picture
        }
    }

    public enum Kind: String, CaseIterable, Sendable { case video, audio, picture, document, archive, program, other }

    public struct Found: Identifiable, Equatable, Sendable {
        /// Its place in the order in which things were found. Never changes.
        public var id: Int
        public var kind: Kind
        /// Of the file, with an extension.
        public var name: String
        /// What the page calls it.
        public var title: String?
        /// The file, or the page that a video is on.
        public var url: URL
        /// Where it was found.
        public var page: URL
        /// Unknown until the server has been asked.
        public var size: Int64?
        /// The running time, or "1200 × 800".
        public var detail: String?
        public var picture: URL?
        /// Qualities, best first. Empty for a plain file.
        public var choices: [MediaChoice] = []
        /// How to ask for it.
        public var request: RequestSpec
        /// It turned out not to be there, or to be the same as something else. Take it off the list.
        public var isGone = false
    }

    public struct Progress: Equatable, Sendable {
        /// For the user, such as "Reading 3 of 8 scripts".
        public var doing = ""
        public var isDone = false
        /// Why nothing could be looked at.
        public var problem: String?
        /// Something worth knowing, such as that a video here is protected.
        public var note: String?
        public init() {}
    }

    public let page: URL
    public let title: String?
    private let search: Search

    /// - Parameters:
    ///   - visitor: who to be: the browser's cookies, for pages that need a login.
    ///   - renew: gets a newer video engine, and says whether there was one.
    public convenience init(page: URL, title: String? = nil, leads: [Lead] = [], visitor: RequestSpec? = nil, proxy: ProxySettings? = nil, renew: (@Sendable () async -> Bool)? = nil) {
        // Behind a proxy, names are looked up there, and must not leak out here.
        let border = proxy == nil ? Border(around: page) : Border(around: page, leadsHome: { _ in false })
        self.init(page: page, title: title, leads: leads, visitor: visitor, proxy: proxy, renew: renew, border: border) { try await EngineRoom.shared.read($0, as: $1, $2) }
    }

    /// Asks the video engine about a page, as somebody, with these options.
    typealias Reader = @Sendable (URL, RequestSpec?, [String]) async throws -> [String: Any]

    /// - Parameters:
    ///   - border: what counts as the user's own network. Tests see that differently.
    ///   - reader: the video engine, or what stands in for it in a test.
    init(page: URL, title: String? = nil, leads: [Lead] = [], visitor: RequestSpec? = nil, proxy: ProxySettings? = nil, renew: (@Sendable () async -> Bool)? = nil, border: Border, reader: @escaping Reader) {
        self.page = page; self.title = title
        search = Search(page: page, title: title, leads: leads, visitor: visitor, proxy: proxy, renew: renew, border: border, reader: reader)
    }

    deinit { search.stop() }

    public func start() { search.start() }
    /// Starting again goes on where this stopped.
    public func stop() { search.stop() }
    /// More from the browser, while this is already looking.
    public func add(_ leads: [Lead]) { search.add(leads) }
    /// What is new or has changed since the last call.
    public func news() -> (Progress, [Found]) { search.news() }
}

/// Keeps a page on the internet from making Downpour talk to anything in the user's own network, such as a router, a
/// printer, or a program on this Mac. A page that is there itself may.
final class Border: @unchecked Sendable {
    private let home: String
    private let isLocal: @Sendable (String) -> Bool
    private let leadsHome: @Sendable (String) async -> Bool
    private let lock = NSLock()
    private var isHomeInside: Bool?
    private var lookups: [String: Task<Bool, Never>] = [:]

    /// - Parameters:
    ///   - isLocal: whether a name or number belongs to the user's own network.
    ///   - leadsHome: the same for what a name stands for.
    init(around page: URL, isLocal: @escaping @Sendable (String) -> Bool = { ContentFinder.isLocal($0) }, leadsHome: @escaping @Sendable (String) async -> Bool = { await ContentFinder.leadsHome($0) }) {
        home = page.host?.lowercased() ?? ""; self.isLocal = isLocal; self.leadsHome = leadsHome
    }

    func prepare() async {
        guard lock.withLock({ isHomeInside == nil }) else { return }
        var inside = isLocal(home)
        if !inside { inside = await lookUp(home) }
        lock.withLock { isHomeInside = inside }
    }

    /// Going by the address as it is written.
    func isOpen(_ url: URL) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host, !host.isEmpty else { return false }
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
private final class Guide: SessionGuard, @unchecked Sendable {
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

/// Does the looking for a `ContentFinder`. It is a separate object because its tasks keep it alive. The finder can then
/// be let go of at any time, and tells this one to stop when that happens.
private final class Search: @unchecked Sendable {
    typealias Found = ContentFinder.Found
    typealias Verdict = ContentFinder.Verdict

    /// An address that has turned up, with everything that is known about it.
    private struct Tip: Sendable {
        var url: URL
        var way: ContentFinder.Lead.Way
        var text: String?
        var headers: [String: String] = [:]
        /// The page it is on, which can be one inside the main page.
        var page: URL
        /// What addresses on that page are relative to, if that isn't the page itself.
        var base: URL?
        var picture: URL?
        /// What the page wants it to be called, and says about it.
        var name: String?
        var type: String?
        var size: Int64?
        var seconds: Double?
        var width: Int?
        var height: Int?
        var full: PageScan.Size?
        /// Comes from a script or from data, where it may be an example or long gone. It is only listed once the server
        /// has confirmed it.
        var isDoubtful = false
        /// How many files there are between the page and this: none for what the page itself says, one for what a script says.
        var distance = 0
        /// The same for pages inside pages.
        var depth = 0
        /// Another address to try if this one leads nowhere.
        var spare: URL?
    }

    /// What nobody but the search needs to know about a find.
    private struct Note {
        enum Origin { case file, stream, engine }
        var tip: Tip
        var origin = Origin.file
        /// Other addresses that lead to this: the playlists of a stream, or the files behind the qualities of a video.
        var parts: Set<String> = []
        /// The one with the best quality.
        var best: String?
        /// The engine has found no other video on that page.
        var isOnly = false
        var version: ContentFinder.Version?
        var isAsked = false
    }

    /// What there is to read. `landing` is the page behind a download button, which often comes before the file.
    private enum Paper: Sendable { case page, frame, script, data, feed, landing, unknown }
    private struct Question: Sendable {
        var address: URL
        var page: URL
        var isMain = false
        /// Not the playlist around it.
        var isOnlyVideo = false
        /// In the list already, without its exact qualities.
        var find: Int?
    }
    private enum Chore: Sendable { case sort([Tip]), read(Tip, Paper), inspect(Tip), look(Int), tryOut(Tip), ask(Question), offer([Tip]) }
    private enum Lane: Int, CaseIterable {
        case sorting, reading, playlists, looking, asking
        /// How many at the same time.
        var width: Int { [1, 8, 4, 8, 3][rawValue] }
    }
    /// Work that waits for its turn, the most urgent first.
    private struct Line {
        private var rows = [[Chore]](repeating: [], count: 6), heads = [Int](repeating: 0, count: 6)
        var isEmpty: Bool { zip(rows, heads).allSatisfy { $0.count == $1 } }
        mutating func add(_ chore: Chore, _ urgency: Int) { rows[urgency].append(chore) }
        mutating func next() -> Chore? {
            for u in rows.indices where heads[u] < rows[u].count { heads[u] += 1; return rows[u][heads[u] - 1] }
            return nil
        }
    }
    /// A page can name as much as it likes. This is as far as it gets.
    private enum Most { static let finds = 5000, addresses = 30_000, reads = 200, scripts = 40, frames = 20, landings = 10, playlists = 60, questions = 12, videos = 500, looks = 2000, trials = 200 }

    private let page: URL
    private let visitor: RequestSpec
    private let proxy: ProxySettings?
    private let renew: (@Sendable () async -> Bool)?
    private let border: Border
    private let reader: ContentFinder.Reader
    private let jar = URLSessionConfiguration.ephemeral.httpCookieStorage
    private let session: URLSession

    private let lock = NSLock()
    // Guarded by `lock`.
    private var isOn = false
    private var hasBegun = false
    private var firstLeads: [ContentFinder.Lead]
    private var lines = Lane.allCases.map { _ in Line() }
    private var running: [Int: (lane: Lane, chore: Chore, task: Task<Void, Never>)] = [:]
    private var lastNumber = 0
    private var progress = ContentFinder.Progress()
    private var title: String?
    private var found: [Found] = []
    private var notes: [Note] = []
    private var changed = Set<Int>()
    /// Every address that has turned up.
    private var seen = Set<String>()
    /// Which find has an address, and which find it is a part of.
    private var places: [String: Int] = [:]
    private var owners: [String: Int] = [:]
    /// The finds that aren't plain files.
    private var clips: [Int] = []
    /// The same for pictures, whatever their size.
    private var pictures: [String: Int] = [:]
    /// Playlists that an overview has named.
    private var inner = Set<String>()
    /// Playlists of a single quality. They wait here until it is clear that there is no overview with them in it.
    private var singles: [(Found, Note)] = []
    /// Videos that the engine knows or has been asked about, such as "youtube:dQw4w9WgXcQ".
    private var videos = Set<String>()
    /// Links to other videos, which wait until the page's own is in the list. Nil once it is.
    private var others: [Tip]? = []
    /// How often something was done, and how often it will have been in the end.
    private var done: [String: Int] = [:]
    private var known: [String: Int] = [:]
    /// Why the page itself couldn't be read.
    private var problem: String?

    init(page: URL, title: String?, leads: [ContentFinder.Lead], visitor: RequestSpec?, proxy: ProxySettings?, renew: (@Sendable () async -> Bool)?, border: Border, reader: @escaping ContentFinder.Reader) {
        self.page = page
        self.title = title.flatMap { $0.isEmpty ? nil : ContentFinder.clean($0, on: page) }
        self.visitor = (visitor ?? RequestSpec(url: page)).aimed(at: page)
        self.proxy = proxy; self.renew = renew; self.border = border; self.reader = reader
        firstLeads = leads
        self.visitor.fill(jar)
        // As many connections as there can be requests, so that none of them runs out of time while it waits for one.
        session = URLSession(configuration: .download(jar: jar, proxy: proxy, perHost: 16), delegate: Guide(self.visitor, border), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    // MARK: - Dividing the work

    func start() {
        lock.withLock {
            guard !isOn else { return }
            isOn = true
            guard !hasBegun else { return }
            hasBegun = true
            guard ["http", "https"].contains(page.scheme?.lowercased() ?? ""), page.host != nil else { progress.problem = "Only web pages can be searched."; return }
            // The browser is there already. Loading an address like "/order/cancel" once more could do harm.
            let isSafe = firstLeads.isEmpty || !SiteGrabber.isRisky(page)
            put(.sort(firstLeads.prefix(Most.addresses).map(tip)), .sorting)
            seen.insert(ContentFinder.key(page))
            if isSafe {
                put(.read(Tip(url: page, way: .link, page: page), .page), .reading)
                put(.ask(Question(address: page, page: page, isMain: true)), .asking)
            } else { others = nil }
            firstLeads = []
        }
        pump()
    }

    func stop() {
        let tasks = lock.withLock { () -> [Task<Void, Never>] in
            guard isOn else { return [] }
            isOn = false
            progress.isDone = true
            // What is interrupted now has to be done again if this goes on.
            for (lane, chore, _) in running.values { lines[lane.rawValue].add(chore, 0) }
            defer { running = [:] }
            return running.values.map(\.task)
        }
        tasks.forEach { $0.cancel() }
    }

    func add(_ leads: [ContentFinder.Lead]) {
        guard !leads.isEmpty else { return }
        lock.withLock {
            if hasBegun { put(.sort(leads.prefix(Most.addresses).map(tip)), .sorting) } else { firstLeads += leads }
        }
        pump()
    }

    func news() -> (ContentFinder.Progress, [Found]) {
        lock.withLock {
            defer { changed = [] }
            progress.doing = progress.isDone ? "" : doing
            return (progress, changed.sorted().map { found[$0] })
        }
    }

    private func tip(_ lead: ContentFinder.Lead) -> Tip {
        Tip(url: lead.url, way: lead.way, text: lead.text.flatMap { $0.isEmpty ? nil : String($0.prefix(300)) }, headers: lead.headers, page: lead.page ?? page, picture: lead.picture)
    }

    // From here on, "with the lock" means that whoever calls has it.

    /// With the lock.
    private func put(_ chore: Chore, _ lane: Lane, _ urgency: Int = 0) { lines[lane.rawValue].add(chore, urgency) }

    /// Whether there may be one more of these. With the lock.
    private func spend(_ what: String, _ most: Int) -> Bool {
        guard done[what, default: 0] < most else { return false }
        done[what, default: 0] += 1
        return true
    }

    /// Starts as much of what is waiting as may go on at the same time.
    private func pump() {
        lock.withLock {
            guard isOn else { return }
            if lines[Lane.playlists.rawValue].isEmpty, !running.values.contains(where: { $0.lane == .playlists }) {
                for (find, note) in singles where note.parts.isDisjoint(with: inner) { list(find, note) }
                singles = []
            }
            for lane in Lane.allCases {
                var free = lane.width - running.values.lazy.filter { $0.lane == lane }.count
                while free > 0, let chore = lines[lane.rawValue].next() {
                    free -= 1
                    lastNumber += 1
                    let number = lastNumber
                    running[number] = (lane, chore, Task(priority: .medium) { [self] in
                        await border.prepare()
                        if !Task.isCancelled { await carryOut(chore) }
                        lock.withLock { _ = running.removeValue(forKey: number) }
                        pump()
                    })
                }
            }
            progress.isDone = running.isEmpty
            if running.isEmpty, found.allSatisfy(\.isGone), progress.problem == nil { progress.problem = problem }
            else if !found.allSatisfy(\.isGone) { progress.problem = nil }
        }
    }

    private func carryOut(_ chore: Chore) async {
        switch chore {
        case .sort(let tips): for tip in tips { if Task.isCancelled { return }; consider(tip) }
        case .read(let tip, let paper): await read(tip, paper)
        case .inspect(let tip): await inspect(tip)
        case .look(let id): await look(id)
        case .tryOut(let tip): await tryOut(tip)
        case .ask(let question): await ask(question)
        case .offer(let tips): tips.forEach(offer)
        }
    }

    /// With the lock.
    private var doing: String {
        let lanes = Set(running.values.map(\.lane)), papers = running.values.compactMap { r -> Paper? in if case .read(_, let paper) = r.chore { paper } else { nil } }
        func count(_ what: String, _ most: Int) -> String { "\(min(done[what, default: 0], known[what, default: 0])) of \(min(most, known[what, default: 0]))" }
        if papers.contains(.page) || lanes.contains(.sorting) { return "Reading the page" }
        if papers.contains(.script) { return "Reading \(count("scripts", Most.scripts)) scripts" }
        if lanes.contains(.playlists) { return "Reading playlists" }
        if papers.contains(.frame) { return "Reading the pages inside this page" }
        if !papers.isEmpty { return "Reading what the page has loaded" }
        if lanes.contains(.looking) { return "Checking \(count("looks", Most.looks)) files" }
        return "Looking for videos"
    }

    // MARK: - Asking servers

    /// How to ask for something: as the browser would, or exactly as it has done.
    private func spec(for tip: Tip, led to: URL? = nil) -> RequestSpec {
        var r = visitor.aimed(at: tip.url, from: tip.page)
        if !tip.headers.isEmpty {
            func said(_ name: String) -> String? { tip.headers.first { $0.key.lowercased() == name }?.value }
            r.headers = tip.headers.filter { !["referer", "user-agent", "cookie"].contains($0.key.lowercased()) }
            r.referrer = said("referer") ?? r.referrer
            r.userAgent = said("user-agent") ?? r.userAgent
        }
        // Those that the page has just handed out, too. Without them, the download could fail.
        r.cookies = cookies(for: [tip.url] + (to.map { [$0] } ?? []))
        return r
    }

    private func cookies(for addresses: [URL]) -> [BrowserCookie] {
        var result: [BrowserCookie] = []
        for c in addresses.flatMap({ jar?.cookies(for: $0) ?? [] }) {
            let cookie = BrowserCookie(name: c.name, value: c.value, domain: c.domain, path: c.path, secure: c.isSecure, hostOnly: !c.domain.hasPrefix("."))
            if !result.contains(cookie) { result.append(cookie) }
        }
        return result
    }

    private struct Answer: Sendable {
        var info: ResourceInfo
        var data: Data
        /// Going by what it contains, and only then by what the server says.
        var type: String
        var isAll: Bool
    }

    /// Reads something that may turn out to be anything. Files are cut off after their first few KB, text is read up to
    /// `most`. When the time is up, what has arrived has to do.
    private func open(_ request: URLRequest, most: Int, seconds: Double) async throws -> Answer {
        var request = request
        request.timeoutInterval = seconds
        return try await within(seconds) { [session, request] in
            let (body, response) = try await session.bytes(for: request)
            defer { body.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw DownloadError.network("Unexpected answer.") }
            guard (200..<300).contains(http.statusCode) else { throw http.statusCode == 401 ? DownloadError.authRequired(nil) : .http(http.statusCode) }
            var info = ResourceInfo(http), data = [UInt8](), type = "", isAll = true
            info.total = http.statusCode == 206 ? ContentRange(http.value(forHTTPHeaderField: "Content-Range"))?.total : http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
            func judge() {
                let said = ContentFinder.bare(info.mime), seen = ContentFinder.contents(Data(data.prefix(4096)))
                type = seen == nil || seen == "text/plain" ? ContentFinder.isVague(said) ? seen ?? said : said : seen!
            }
            data.reserveCapacity(4096)
            do {
                for try await byte in body {
                    data.append(byte)
                    if data.count == 4096 { judge(); if !Self.isReadable(type) { isAll = false; break } }
                    if data.count >= most { isAll = false; break }
                }
            } catch { if data.isEmpty { throw error }; isAll = false }
            if data.count < 4096 { judge() }
            if http.statusCode == 206, let total = info.total, total > data.count { isAll = false }
            return Answer(info: info, data: Data(data), type: type, isAll: isAll)
        }
    }

    private static func isReadable(_ type: String) -> Bool {
        type == ContentFinder.playlist || type == ContentFinder.manifest || type.hasPrefix("text/") && type != "text/css" && type != "text/vtt" || type.hasSuffix("json") || type.hasSuffix("xml") && type != "image/svg+xml" || type.hasSuffix("javascript") || type == "application/x-mpegurl"
    }

    /// Tells `work` to finish when the time is up.
    private func within<T: Sendable>(_ seconds: Double, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await work() }
            group.addTask { try await Task.sleep(for: .seconds(seconds)); return nil }
            while let result = try await group.next() {
                group.cancelAll()
                if let result { return result }
            }
            throw DownloadError.network("The server didn’t answer in time.")
        }
    }

    // MARK: - Reading

    private func read(_ tip: Tip, _ paper: Paper) async {
        guard lock.withLock({ (paper != .script || spend("scripts", Most.scripts)) && (paper != .frame || spend("frames", Most.frames)) && (paper != .landing || spend("landings", Most.landings)) && spend("reads", Most.reads) }) else { return }
        guard await border.mayPass(tip.url), !Task.isCancelled else { return }
        let isPage = paper == .page || paper == .frame, spec = spec(for: tip)
        var request = spec.urlRequest(), answer: Answer?
        request.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")
        if isPage { request.setValue("text/html,application/xhtml+xml,*/*;q=0.8", forHTTPHeaderField: "Accept") }
        do {
            // The beginning is enough to see what something unknown is.
            if paper == .unknown { answer = try await open(spec.urlRequest(range: "bytes=0-4095"), most: 3 << 20, seconds: 12) }
            if answer.map({ !$0.isAll && Self.isReadable($0.type) }) ?? true { answer = try await open(request, most: isPage || paper == .feed ? 8 << 20 : 3 << 20, seconds: paper == .page ? 20 : 12) }
        } catch {
            if Task.isCancelled { return }
            if let spare = tip.spare { var other = tip; other.url = spare; other.spare = nil; return await read(other, paper) }
            if paper == .page {
                let e = DownloadError(error)
                // Everything else depends on this one, so it gets another chance.
                if !e.isPermanent, let second = try? await open(request, most: 8 << 20, seconds: 20) { answer = second } else { lock.withLock { problem = e.message } }
            }
        }
        guard let answer, !Task.isCancelled else { return }
        var tip = tip
        tip.isDoubtful = false
        switch answer.type {
        case ContentFinder.playlist, ContentFinder.manifest, "application/x-mpegurl": lock.withLock { put(.inspect(tip), .playlists) }
        case let type where Self.isReadable(type) && (answer.info.dispositionName == nil || !isPage): scan(answer, tip, paper)
        default: settle(tip, answer.info, answer.type)
        }
    }

    private func scan(_ answer: Answer, _ from: Tip, _ paper: Paper) {
        let text = PageScan.text(of: answer.data, contentType: answer.info.mime), address = answer.info.finalURL, start = text.prefix(1000).lowercased()
        let isFeed = start.contains("<rss") || start.contains("<feed") || start.contains("<rdf:rdf")
        var tips: [Tip] = []
        if isFeed {
            for e in PageScan.feed(text, at: address) {
                let ext = ContentFinder.kind(of: e.url) != nil ? e.url.pathExtension.lowercased() : FileNaming.preferredExtension(ContentFinder.bare(e.type)) ?? ""
                tips.append(Tip(url: e.url, way: .link, text: e.title, page: from.page, picture: e.picture, name: e.title.map { ContentFinder.file($0, ext) }, type: e.type, size: e.size.flatMap { $0 > 10_000 ? $0 : nil }, seconds: e.seconds))
            }
            // News come with a picture for every entry, and those are on other pages.
            tips.removeAll { ContentFinder.judge($0.url, type: $0.type)?.kind == .picture }
        } else if ContentFinder.isPage(answer.type) || paper == .page || paper == .frame {
            let page = PageScan.html(text, at: address), isOther = paper == .unknown
            if paper == .landing {
                // Only files. The rest of that page is of no interest, unless it is a list of what is in a folder.
                let folder = address.absoluteString.hasSuffix("/") ? address.path : address.path + "/"
                for r in page.references + page.extras where r.kind == .link || r.kind == .frame {
                    guard let kind = ContentFinder.kind(of: r.url), kind != .picture || r.url.path.hasPrefix(folder) else { continue }
                    tips.append(Tip(url: r.url, way: .link, text: r.text, page: address, name: r.name, type: r.type, distance: 2))
                }
                tips += mentions(in: text, at: address, from, isDoubtful: true).filter { ContentFinder.kind(of: $0.url).map { $0 != .picture } ?? false }
                for tip in tips { if Task.isCancelled { return }; consider(tip) }
                return
            }
            // Instead of a file, this is how a site says that there is no such thing. But what the browser has fetched is part of the page.
            guard paper == .page || paper == .frame || from.way == .request && isAtHome(address) else { return }
            if paper == .page { lock.withLock { if title == nil { title = (page.heading ?? page.title).map { ContentFinder.clean($0, on: self.page) } } } }
            for r in page.references + page.extras where !r.isMinor && r.instead == nil && r.kind != .style {
                let way: ContentFinder.Lead.Way = switch r.kind { case .link: .link; case .frame: .frame; case .picture: .picture; case .media: .media; default: .mention }
                tips.append(Tip(url: r.url, way: way, text: r.text, page: isOther ? from.page : address, base: page.base, picture: r.picture, name: r.name, type: r.type, width: r.width, height: r.height, full: r.full, depth: from.depth))
            }
            tips += page.feeds.map { Tip(url: $0, way: .mention, page: address, type: "application/rss+xml") }
            tips += mentions(in: text, at: page.base ?? address, from, isDoubtful: false, on: isOther ? from.page : address)
        } else {
            tips = mentions(in: text, at: from.base ?? from.page, from, isDoubtful: true, also: address)
            // Programs mention their license, their manual and the buttons they draw.
            if paper == .script { tips.removeAll { t in ContentFinder.kind(of: t.url).map { $0 == .picture || $0 == .other || ["txt", "md"].contains(t.url.pathExtension.lowercased()) } ?? false } }
        }
        for tip in tips { if Task.isCancelled { return }; consider(tip) }
    }

    /// - Parameter other: "video/1.mp4" in a file of data can mean next to the page, or next to that file.
    private func mentions(in text: String, at base: URL, _ from: Tip, isDoubtful: Bool, on page: URL? = nil, also other: URL? = nil) -> [Tip] {
        PageScan.addresses(in: text, at: base).map { m in
            Tip(url: m.url, way: .mention, page: page ?? from.page, base: isDoubtful ? from.base : base, isDoubtful: isDoubtful || !m.isWhole, distance: from.distance + (isDoubtful ? 1 : 0), depth: from.depth,
                spare: m.isWhole ? nil : other.flatMap { PageScan.resolve(m.text, $0) }.flatMap { $0 == m.url ? nil : $0 })
        }
    }

    // MARK: - Deciding

    /// Decides what to do about an address that has turned up.
    private func consider(_ tip: Tip) {
        var tip = tip
        tip.url = tip.url.separated.url
        if let file = ContentFinder.file(behind: tip.url) { tip.url = file; tip.isDoubtful = true; if tip.way != .link { tip.way = .link } }
        guard border.isOpen(tip.url), tip.url.absoluteString.utf8.count < 4096 else { return }
        let key = ContentFinder.key(tip.url), isNew = lock.withLock { () -> Bool in
            if let id = places[key] { learn(tip, about: id); return false }
            // What a link offers is a download of its own, even if it is also one of the qualities of a video.
            if let id = owners[key], tip.way != .link { learn(tip, about: id); return false }
            return seen.count < Most.addresses && !inner.contains(key) && seen.insert(key).inserted
        }
        guard isNew else { return }

        let ext = tip.url.pathExtension.lowercased(), way = tip.way
        if way == .frame { return enter(tip) }
        if way == .stream || ContentFinder.isPlaylist(tip.url) { return lock.withLock { put(.inspect(tip), .playlists, tip.isDoubtful ? 1 : 0) } }
        // Stretches of a stream are useless by themselves, and fonts are what pages are made of.
        if way != .link, ["ts", "m4s", "m4f", "cmfv", "cmfa", "cmft", "ttf", "otf", "ttc", "ico"].contains(ext) { return }
        if way == .mention, tip.type?.contains("rss") == true { return want(tip, .feed, 2) }

        if let verdict = ContentFinder.judge(tip.url, type: tip.type, wanted: tip.name, title: name(for: tip)) {
            if verdict.kind == .picture { return way == .mention && isAtVideoSite ? () : picture(tip, verdict) }
            // "viewer.html?file=manual.pdf" isn't a document, but it could be one.
            if way == .link, ContentFinder.kind(of: tip.url) == nil, tip.type == nil { tip.isDoubtful = true }
            if tip.isDoubtful, way == .link || way == .mention { return doubt(tip, verdict.kind == .video ? 0 : verdict.kind == .audio ? 1 : 2) }
            return list(tip, verdict)
        }

        let isData = ["json", "xml", "rss", "atom", "xspf", "pls", "asx", "smil", "m3u"].contains(ext)
        switch way {
        case .media, .file: ContentFinder.video(at: tip.url) != nil || way == .media && ContentFinder.mayPlay(tip.url) && ext.isEmpty && tip.url.path.contains("/embed") ? enter(tip) : doubt(tip, 0)
        case .picture: if !ContentFinder.isDecoration(tip.url, width: tip.width, height: tip.height) { doubt(tip, 4) }
        case .request: if !ContentFinder.isNoise(tip.url) { want(tip, ["js", "mjs"].contains(ext) ? .script : .unknown, ContentFinder.soundsLike(tip.url, ContentFinder.lists) || isData ? 1 : 2) }
        case .link:
            if ContentFinder.video(at: tip.url) != nil { return lock.withLock { if others == nil { put(.offer([tip]), .sorting) } else { others?.append(tip) } } }
            if isData { want(tip, .data, 2) }
            let isUnusual = !GrabPlan.isPage(tip.url) && ext.count < 10 && !["js", "css", "map", "com", "org", "net"].contains(ext)
            if tip.name != nil || isUnusual || ContentFinder.soundsLike(tip.url, ContentFinder.downloads) || ContentFinder.saysDownload(tip.url, tip.text) { doubt(tip, 3) }
        case .mention where isAtVideoSite: if ContentFinder.video(at: tip.url) != nil { enter(tip) }
        case .mention:
            if isData { want(tip, .data, 2) }
            else if ["js", "mjs"].contains(ext) { if tip.distance == 0 { want(tip, .script, isAtHome(tip.url) ? 3 : 4) } }
            else if ContentFinder.video(at: tip.url) != nil { enter(tip) }
            else if isAtHome(tip.url), GrabPlan.isPage(tip.url), ContentFinder.soundsLike(tip.url, ContentFinder.lists) { want(tip, .unknown, 5) }
        case .frame, .stream: break
        }
    }

    /// The engine knows these through and through. Their scripts and data are large, and only have what it finds anyway.
    private var isAtVideoSite: Bool { MediaInspector.isVideoPage(page) }

    /// On the page's own website.
    private func isAtHome(_ url: URL) -> Bool { GrabPlan.domain(url.host?.lowercased() ?? "") == GrabPlan.domain(page.host?.lowercased() ?? "") }

    /// Reads something later, if it is worth it and isn't too far away from the page.
    private func want(_ tip: Tip, _ paper: Paper, _ urgency: Int) {
        guard tip.distance < 2, !ContentFinder.isNoise(tip.url), !SiteGrabber.isRisky(tip.url), paper != .script || !ContentFinder.isLibrary(tip.url) && !isAtVideoSite else { return }
        lock.withLock {
            if paper == .script { known["scripts", default: 0] += 1 }
            put(.read(tip, paper), .reading, urgency)
        }
    }

    /// A page inside the page.
    private func enter(_ tip: Tip) {
        guard !ContentFinder.isNoise(tip.url), !SiteGrabber.isRisky(tip.url), tip.depth < 2 else { return }
        if let verdict = ContentFinder.judge(tip.url, title: name(for: tip)) { return list(tip, verdict) } // a document, for instance
        let isKnown = ContentFinder.video(at: tip.url) != nil || MediaInspector.isVideoPage(tip.url)
        if isKnown || ContentFinder.mayPlay(tip.url) { lock.withLock { put(.ask(Question(address: tip.url, page: tip.page)), .asking, isKnown ? 1 : 2) } }
        guard !isKnown, tip.way == .frame else { return }
        var tip = tip
        tip.depth += 1
        want(tip, .frame, 1)
    }

    /// Something that may or may not be a file. Nothing is said about it before the server has answered.
    private func doubt(_ tip: Tip, _ urgency: Int) {
        guard !SiteGrabber.isRisky(tip.url) || [.media, .picture, .file].contains(tip.way), !ContentFinder.isNoise(tip.url) else { return }
        lock.withLock { put(.tryOut(tip), .looking, urgency) }
    }

    private func picture(_ tip: Tip, _ verdict: Verdict) {
        var tip = tip, verdict = verdict
        guard tip.way == .link || !ContentFinder.isDecoration(tip.url, width: tip.width, height: tip.height) else { return }
        let version = ContentFinder.version(of: tip.url)
        guard tip.way == .link || version.rank > 80 else { return }
        if let original = version.original, border.isOpen(original) {
            tip.picture = tip.picture ?? tip.url
            tip.spare = tip.url
            tip.url = original
            verdict = ContentFinder.judge(original, wanted: tip.name) ?? verdict
        }
        if tip.isDoubtful { return doubt(tip, 4) }
        list(tip, verdict, version)
    }

    // MARK: - The list

    /// What to call something that has no good name of its own.
    private func name(for tip: Tip) -> String? {
        let text = tip.text.flatMap { t -> String? in t.count < 3 || ContentFinder.remains(of: t) != nil || ContentFinder.isPhrase(t) || ContentFinder.kinds[(t as NSString).pathExtension.lowercased()] != nil ? nil : ContentFinder.clean(t, on: tip.page) }
        return text ?? (tip.way == .link ? nil : lock.withLock { title })
    }

    private func list(_ tip: Tip, _ verdict: Verdict, _ version: ContentFinder.Version? = nil, _ info: ResourceInfo? = nil) {
        let spec = spec(for: tip, led: info?.finalURL), size = info?.total ?? tip.size
        let full = tip.full ?? (tip.spare == nil ? version.flatMap { v in v.width.flatMap { w in v.height.map { PageScan.Size(width: w, height: $0) } } } : nil)
        let find = Found(id: 0, kind: verdict.kind, name: verdict.name, title: tip.text, url: tip.url, page: tip.page, size: size, detail: full.map { "\($0.width) × \($0.height)" } ?? tip.seconds.flatMap(MediaInspector.clock),
                         picture: tip.picture.flatMap { border.isOpen($0) ? $0 : nil }, request: spec)
        lock.withLock {
            // The small picture that stands for a link to a large one is the same picture.
            if tip.way == .link, verdict.kind == .picture, let small = tip.picture { hide(ContentFinder.key(small)); pictures[ContentFinder.version(of: small).same] = found.count }
            if let version, let id = pictures[version.same], id < found.count {
                if version.rank > notes[id].version?.rank ?? 0, !found[id].isGone { replace(id, find, tip, version) }
                return
            }
            var note = Note(tip: tip, version: version)
            note.isAsked = info != nil || tip.size != nil && tip.type != nil || SiteGrabber.isRisky(tip.url) && [.link, .mention, .request].contains(tip.way)
            guard let id = list(find, note) else { return }
            if let version { pictures[version.same] = id }
            if let owner = owners[ContentFinder.key(tip.url)] { merge(owner, id) }
            if !note.isAsked { check(id) }
        }
    }

    /// With the lock. Returns nil if there is something like it already, or no more room.
    @discardableResult
    private func list(_ find: Found, _ note: Note) -> Int? {
        let key = ContentFinder.key(find.url)
        guard places[key] == nil, found.count < Most.finds else { return nil }
        var find = find
        find.id = found.count
        // Several videos on a page would otherwise all be called the same.
        if find.kind == .video || find.kind == .audio { find.name = free(find.name, or: note.origin == .engine ? nil : ContentFinder.ownName(find.url)) }
        found.append(find)
        notes.append(note)
        changed.insert(find.id)
        places[key] = find.id
        seen.insert(key)
        if note.origin != .file { unite(find.id) }
        return find.id
    }

    /// If there is a "Film.mp4" already, this returns the other name, or "Film (2).mp4". With the lock.
    private func free(_ name: String, or other: String? = nil) -> String {
        guard found.contains(where: { $0.name == name && !$0.isGone }) else { return name }
        let taken = Set(found.lazy.filter { !$0.isGone }.map(\.name)), ext = (name as NSString).pathExtension
        if let other = other.map({ ContentFinder.file($0, ext) }), !taken.contains(other) { return other }
        return (2...).lazy.map { ContentFinder.file((name as NSString).deletingPathExtension + " (\($0))", ext) }.first { !taken.contains($0) } ?? name
    }

    /// With the lock.
    private func check(_ id: Int) {
        notes[id].isAsked = true
        known["looks", default: 0] += 1
        let urgency: Int = switch found[id].kind { case .video: 0; case .audio: 1; case .picture: 4; default: 2 }
        put(.look(id), .looking, urgency)
    }

    /// A larger version of a picture takes the place of a smaller one. With the lock.
    private func replace(_ id: Int, _ find: Found, _ tip: Tip, _ version: ContentFinder.Version) {
        let old = found[id]
        found[id].url = find.url; found[id].name = find.name; found[id].request = find.request; found[id].detail = find.detail
        found[id].size = nil
        found[id].picture = old.picture ?? old.url
        found[id].title = old.title ?? find.title
        notes[id].tip = tip
        notes[id].version = version
        places[ContentFinder.key(find.url)] = id
        changed.insert(id)
        check(id)
    }

    /// The same file once more, perhaps with something new about it. With the lock.
    private func learn(_ tip: Tip, about id: Int) {
        if found[id].title.map(ContentFinder.isPhrase) ?? true, let text = tip.text, !ContentFinder.isPhrase(text) || found[id].title == nil { found[id].title = text; changed.insert(id) }
        let stem = (found[id].name as NSString).deletingPathExtension
        if notes[id].origin == .file, let name = tip.name, !name.isEmpty, ContentFinder.remains(of: stem) != nil || ContentFinder.isPhrase(stem) { found[id].name = free(name); notes[id].tip.name = name; changed.insert(id) }
        if found[id].picture == nil, let picture = tip.picture, border.isOpen(picture), picture != found[id].url { found[id].picture = picture; changed.insert(id) }
        if found[id].detail == nil, let length = tip.seconds.flatMap(MediaInspector.clock) { found[id].detail = length; changed.insert(id) }
        // If the browser got it, then the server wants to be asked the way the browser does it.
        if found[id].isGone, !tip.headers.isEmpty, notes[id].tip.headers.isEmpty, notes[id].origin == .file {
            notes[id].tip = tip
            found[id].isGone = false
            found[id].request = spec(for: tip)
            changed.insert(id)
            check(id)
        }
    }

    /// Takes something off the list, or keeps it from getting there. With the lock.
    private func hide(_ key: String) {
        seen.insert(key)
        if let id = places[key], !found[id].isGone { found[id].isGone = true; changed.insert(id) }
    }

    // MARK: - Checking files

    private enum Outcome { case file(Verdict, ResourceInfo), playlist, page, gone, unclear }

    /// Asks the server for a single byte of a file, or for a few KB if nothing is known about it.
    private func probe(_ tip: Tip) async -> Outcome {
        guard await border.mayPass(tip.url) else { return .gone }
        let spec = spec(for: tip), isKnown = ContentFinder.kind(of: tip.url) != nil
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
            if Task.isCancelled { return .unclear }
            do {
                if isKnown {
                    let info = try await Probe.look(spec.urlRequest(range: "bytes=0-0"), session, 12)
                    return verdict(tip, info, ContentFinder.bare(info.mime))
                }
                let answer = try await open(spec.urlRequest(range: "bytes=0-4095"), most: 4096, seconds: 12)
                return [ContentFinder.playlist, ContentFinder.manifest].contains(answer.type) ? .playlist : verdict(tip, answer.info, answer.type)
            } catch {
                let code = (error as NSError).domain == NSURLErrorDomain ? (error as NSError).code : 0
                if [NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorUnsupportedURL, NSURLErrorBadURL].contains(code) { return .gone }
                switch DownloadError(error) {
                case .http(let code) where [407, 408, 425, 429].contains(code): return .unclear
                case .http(let code) where code < 500: return .gone
                case .http: if attempt > 0 { return .gone }
                case .authRequired: return .unclear
                default: if attempt > 0 { return .unclear }
                }
            }
        }
        return .unclear
    }

    private func verdict(_ tip: Tip, _ info: ResourceInfo, _ type: String) -> Outcome {
        guard type != ContentFinder.piece else { return .gone }
        // Where the server led may have the better name: "/latest" → "/app-1.2.dmg".
        let named = ContentFinder.kind(of: tip.url) == nil && ContentFinder.kind(of: info.finalURL) != nil ? info.finalURL : tip.url
        guard var verdict = ContentFinder.judge(named, type: type, disposition: info.dispositionName, wanted: tip.name, title: name(for: tip)) else { return ContentFinder.isPage(type) ? .page : .gone }
        if verdict.kind == .other, ContentFinder.isBinary(type), ContentFinder.kind(of: named) == nil, info.dispositionName == nil, tip.way != .link { return .gone }
        // The browser says that this is a picture, or a video. If the server can't tell, that will do.
        if verdict.kind == .other, tip.way == .media || tip.way == .file, (verdict.name as NSString).pathExtension.isEmpty { verdict.kind = .video; verdict.name += ".mp4" }
        // Too small to be what it says it is: an empty stand-in, or a message.
        let least: Int64 = switch verdict.kind { case .video: 20_000; case .audio: 4000; case .picture: tip.way == .link || tip.spare != nil ? 1 : tip.way == .mention ? 8000 : 1500; default: 1 }
        if let size = info.total, size < least { return .gone }
        return .file(verdict, info)
    }

    /// Finds out about something that is in the list already.
    private func look(_ id: Int) async {
        let tip = lock.withLock { spend("looks", Most.looks) && !found[id].isGone ? notes[id].tip : nil }
        guard let tip else { return }
        let outcome = await probe(tip)
        guard !Task.isCancelled else { return }
        let request = if case .file(_, let info) = outcome { spec(for: tip, led: info.finalURL) } else { spec(for: tip) }
        lock.withLock {
            // A larger version may have taken its place in the meantime.
            guard notes[id].tip.url == tip.url, !found[id].isGone else { return }
            switch outcome {
            case .file(let verdict, let info):
                let key = ContentFinder.key(info.finalURL)
                if let other = places[key], other != id, !found[other].isGone { found[id].isGone = true; break }
                places[key] = id
                found[id].kind = verdict.kind
                // Keeps the "(2)" that tells it apart from another one.
                if ContentFinder.judge(tip.url, type: tip.type, wanted: tip.name, title: nil)?.name != ContentFinder.judge(tip.url, type: info.mime, disposition: info.dispositionName, wanted: tip.name, title: nil)?.name { found[id].name = verdict.name }
                found[id].size = info.total ?? found[id].size
                found[id].request = request
            case .playlist: found[id].isGone = true; put(.inspect(tip), .playlists)
            case .gone, .page:
                if let spare = tip.spare {
                    // The original isn't where it should be, so the version on the page has to do.
                    notes[id].tip.url = spare
                    notes[id].tip.spare = nil
                    places[ContentFinder.key(spare)] = id
                    found[id].url = spare
                    found[id].request = self.spec(for: notes[id].tip)
                    found[id].name = ContentFinder.judge(spare, wanted: tip.name)?.name ?? found[id].name
                    check(id)
                } else { found[id].isGone = true }
            case .unclear: return
            }
            changed.insert(id)
        }
    }

    /// Finds out whether something is a file at all, and lists it if it is.
    private func tryOut(_ tip: Tip) async {
        var tip = tip
        for address in [tip.url, tip.spare].compactMap({ $0 }) {
            guard lock.withLock({ spend(ContentFinder.kind(of: address) == nil ? "trials" : "looks", ContentFinder.kind(of: address) == nil ? Most.trials : Most.looks) }) else { return }
            tip.url = address
            let outcome = await probe(tip)
            guard !Task.isCancelled else { return }
            switch outcome {
            case .file(let verdict, let info): tip.spare = nil; return settle(tip, info, info.mime, verdict)
            case .playlist: return lock.withLock { put(.inspect(tip), .playlists) }
            case .page: if tip.way == .link, tip.distance == 0, ContentFinder.saysDownload(tip.url, tip.text) { want(tip, .landing, 3) }
            case .gone, .unclear: break
            }
        }
    }

    /// Lists something about which the server has said everything already.
    private func settle(_ tip: Tip, _ info: ResourceInfo, _ type: String?, _ verdict: Verdict? = nil) {
        var verdict = verdict
        if verdict == nil, case .file(let v, _) = self.verdict(tip, info, type ?? "") { verdict = v }
        guard let verdict else { return }
        let key = ContentFinder.key(info.finalURL)
        guard lock.withLock({ if let id = places[key] { learn(tip, about: id); return false } else { return true } }) else { return }
        list(tip, verdict, verdict.kind == .picture ? ContentFinder.version(of: tip.url) : nil, info)
        lock.withLock { if places[key] == nil, let id = places[ContentFinder.key(tip.url)] { places[key] = id } }
    }

    // MARK: - Streams

    private func inspect(_ tip: Tip) async {
        guard lock.withLock({ !inner.contains(ContentFinder.key(tip.url)) && spend("playlists", Most.playlists) }), await border.mayPass(tip.url), !Task.isCancelled else { return }
        let spec = spec(for: tip)
        var request = spec.urlRequest()
        request.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")
        guard let answer = try? await open(request, most: 8 << 20, seconds: 15), !Task.isCancelled else {
            if let spare = tip.spare, !Task.isCancelled { var other = tip; other.url = spare; other.spare = nil; await inspect(other) }
            return
        }
        let address = answer.info.finalURL
        var parts: Set<String> = [ContentFinder.key(tip.url), ContentFinder.key(address)], isSingle = false, isSound = false
        switch answer.type {
        case ContentFinder.manifest: break
        case ContentFinder.playlist, "application/x-mpegurl":
            let text = String(decoding: answer.data, as: UTF8.self)
            // Old players and radio stations use the same format for a plain list of files.
            guard text.contains("#EXT-X-") else { for t in mentions(in: text, at: address, tip, isDoubtful: true) { consider(t) }; return }
            guard let list = try? HLSPlaylist(text, base: address) else { return }
            guard list.isMaster else {
                isSingle = true
                isSound = ["aac", "mp3", "m4a", "ac3", "ec3"].contains(list.segments.first?.url.pathExtension.lowercased() ?? "")
                break
            }
            let more = text.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("#EXT-X-MEDIA:") || $0.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:") }.compactMap { HLSPlaylist.attributes(String($0.drop { $0 != ":" }.dropFirst()))["URI"].flatMap { PageScan.resolve($0, address) } }
            let all = list.variants.map(\.url) + more, keys = Set(all.map(ContentFinder.key))
            for host in Set(all.compactMap { $0.host }) { guard let one = all.first(where: { $0.host == host }), await border.mayPass(one) else { return } }
            parts.formUnion(keys)
            lock.withLock { inner.formUnion(keys); keys.forEach(hide) }
        default: return settle(tip, answer.info, answer.type)
        }

        let offer = await MediaInspector.inspect(spec, proxy: proxy)
        guard !Task.isCancelled else { return }
        guard var best = offer.choices.first else { return lock.withLock { remark(offer.problem) } }
        var choices = offer.choices
        if isSound { best.label = "Audio only"; best.ext = "m4a"; choices = [best] }
        let find = Found(id: 0, kind: choices.allSatisfy { ["m4a", "mp3"].contains($0.ext) } ? .audio : .video, name: ContentFinder.file(name(for: tip) ?? ContentFinder.judge(address, wanted: nil)?.name ?? address.host ?? "Video", best.ext), title: tip.text, url: tip.url, page: tip.page,
                         size: best.size, detail: best.detail, picture: tip.picture.flatMap { border.isOpen($0) ? $0 : nil }, choices: choices, request: self.spec(for: tip, led: address))
        let note = Note(tip: tip, origin: .stream, parts: parts)
        lock.withLock { if isSingle { singles.append((find, note)) } else { list(find, note) } }
    }

    /// Notes why there is a video that isn't in the list. With the lock.
    private func remark(_ problem: String?) {
        if problem == DownloadError.protected.message { progress.note = "A video on this page is protected by DRM and can’t be downloaded." }
        else if progress.note == nil, problem?.contains("live stream") == true { progress.note = "There is a live stream on this page. Only finished videos can be downloaded." }
    }

    /// The same video can turn up in several ways. Keeps the one with more to offer. With the lock.
    private func unite(_ new: Int) {
        let parts = notes[new].parts, others = Set(parts.compactMap { places[$0] } + parts.compactMap { owners[$0] }).union(clips.filter { isSameVideo(new, $0) })
        clips.append(new)
        for part in parts where owners[part] == nil { owners[part] = new }
        for other in others.sorted() where other != new { merge(new, other) }
    }

    /// With the lock.
    private func merge(_ a: Int, _ b: Int) {
        for (one, other) in [(a, b), (b, a)] {
            found[one].picture = found[one].picture ?? found[other].picture
            found[one].detail = found[one].detail ?? found[other].detail
        }
        changed.formUnion([a, b])
        guard !found[a].isGone, !found[b].isGone else { return }
        let (worse, better) = isWorse(a, than: b) ? (a, b) : (b, a)
        // The page offers this file itself, so it stays in any case.
        let isOffered = notes[worse].origin == .file && notes[worse].tip.way == .link
        // The engine knows what a video is really called.
        if notes[worse].origin == .engine, notes[better].origin == .stream, let title = found[worse].title { found[better].title = title; found[better].name = ContentFinder.file(title, (found[better].name as NSString).pathExtension) }
        found[worse].isGone = !isOffered
        notes[better].parts.formUnion(notes[worse].parts)
    }

    /// Going by how long they are, and by what their addresses have in common. With the lock.
    private func isSameVideo(_ a: Int, _ b: Int) -> Bool {
        guard let x = found[a].detail.flatMap(PageScan.seconds), let y = found[b].detail.flatMap(PageScan.seconds), abs(x - y) <= 1, x > 10 else { return false }
        if notes[a].origin != notes[b].origin { return notes[a].isOnly || notes[b].isOnly }
        func marks(_ id: Int) -> Set<String> { Set(found[id].url.path.split(separator: "/").dropLast().map(String.init).filter { $0.count >= 8 && $0.contains(where: \.isNumber) }) }
        let folder = found[a].url.deletingLastPathComponent().path
        return notes[a].origin == .stream && (!marks(a).isDisjoint(with: marks(b)) || folder.count > 1 && folder == found[b].url.deletingLastPathComponent().path)
    }

    /// Going by the best quality. Downpour gets files and streams itself, which is quicker than leaving it to the engine.
    /// With the lock.
    private func isWorse(_ a: Int, than b: Int) -> Bool {
        func height(_ id: Int, _ other: Int) -> Int {
            if notes[id].origin == .file { return notes[other].best == ContentFinder.key(found[id].url) || found[other].choices.count < 3 ? .max : 0 }
            return found[id].choices.compactMap { ContentFinder.height($0.label) }.max() ?? 1
        }
        // If there is nothing to choose between them, the one that came first stays.
        return (height(a, b), notes[a].origin == .engine ? 0 : 1, b) < (height(b, a), notes[b].origin == .engine ? 0 : 1, a)
    }

    // MARK: - The video engine

    private struct Reply: @unchecked Sendable { var info: [String: Any] }

    private func ask(_ q: Question) async {
        defer {
            if q.isMain, !Task.isCancelled {
                lock.withLock {
                    if let others, !others.isEmpty { put(.offer(others), .sorting) }
                    others = nil
                }
            }
        }
        let id = ContentFinder.video(at: q.address), isWanted = lock.withLock { () -> Bool in
            if q.isMain { return true }
            if q.find == nil, let id, !videos.insert(id).inserted { return false }
            return spend("questions", Most.questions)
        }
        guard isWanted, await border.mayPass(q.address), !Task.isCancelled else { return }
        // The endless list that YouTube makes up around a video isn't on the page.
        let isMix = q.address.query?.contains("list=RD") == true
        let options = ["--flat-playlist", "--playlist-end", "\(Most.videos)"] + (q.isOnlyVideo || isMix ? ["--no-playlist"] : [])
        for attempt in 0..<2 {
            do {
                let reply = try await within(q.isMain ? 120 : 60) { [reader, visitor] in Reply(info: try await reader(q.address, visitor.aimed(at: q.address), options)) }
                if !Task.isCancelled { take(reply.info, q) }
                return
            } catch let problem as EngineRoom.Problem {
                guard !Task.isCancelled else { return }
                if attempt == 0, q.isMain, !problem.isUnknownPage, let renew, await renew() { continue }
                return lock.withLock {
                    if let find = q.find, !problem.isUnknownPage { found[find].isGone = true; changed.insert(find) }
                    if q.isMain, !problem.isUnknownPage { if isAtVideoSite { progress.note = progress.note ?? problem.text } else { remark(problem.text) } }
                }
            } catch { return }
        }
    }

    /// Lists what the engine has found on a page.
    private func take(_ info: [String: Any], _ q: Question) {
        var entries = Self.entries(info)
        let isList = info["entries"] != nil, watched = ContentFinder.video(at: q.address)
        if let watched, let i = entries.firstIndex(where: { $0.id == watched }), isList {
            entries.insert(entries.remove(at: i), at: 0)
            // Its exact qualities are worth a second question.
            lock.withLock { _ = videos.remove(watched) }
        }
        for e in entries {
            if Task.isCancelled || lock.withLock({ done["videos", default: 0] >= Most.videos }) { return }
            if let find = q.find { return improve(find, e, q) }
            let isOwn = e.address != nil && e.address != q.address && e.address.map(ContentFinder.key) != (info["webpage_url"] as? String).flatMap(URL.init(string:)).map(ContentFinder.key)
            if e.hasFormats, e.isGuess || isList && !isOwn { suggest(e, q); continue }
            guard let address = isList ? e.address : q.address, border.isOpen(address), lock.withLock({ e.id.map { videos.insert($0).inserted } ?? true || !isList && !q.isMain }) else { continue }
            if e.hasFormats {
                let offer = MediaInspector.offer(e.info, page: address)
                if offer.choices.isEmpty { lock.withLock { remark(offer.problem) } } else { list(e, offer.choices, address, q, isOnly: !isList) }
            } else if e.isList { lock.withLock { put(.ask(Question(address: address, page: q.page)), .asking, 1) } }
            else if e.isGuess { consider(Tip(url: Self.plain(address), way: .media, text: e.title, page: q.page, picture: e.picture)) }
            else {
                let id = list(e, Self.usual(e, address), address, q)
                // A few can be asked about one by one. For the rest of a long list, that would take minutes.
                if let id, entries.count <= 6 || e.id != nil && e.id == watched || e.title == nil { lock.withLock { put(.ask(Question(address: address, page: q.page, isOnlyVideo: true, find: id)), .asking, 1) } }
            }
        }
    }

    /// A link to a video on a site that the engine knows. It says what it is, so there is no need to ask about it.
    private func offer(_ tip: Tip) {
        guard let id = ContentFinder.video(at: tip.url), lock.withLock({ videos.insert(id).inserted }) else { return }
        let e = Entry(info: ["title": name(for: tip) as Any, "thumbnail": tip.picture?.absoluteString as Any]), q = Question(address: tip.url, page: tip.page)
        // Without a title it needs one, and before anybody asks about players that may have nothing to play.
        if let find = list(e, Self.usual(e, tip.url), tip.url, q, named: id.replacingOccurrences(of: ":", with: " ")), e.title == nil { lock.withLock { put(.ask(Question(address: tip.url, page: tip.page, isOnlyVideo: true, find: find)), .asking, 1) } }
    }

    /// A video as yt-dlp describes it, briefly in a list or with everything about it.
    private struct Entry {
        var info: [String: Any]
        private func text(_ key: String) -> String? { (info[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        private var site: String { text("ie_key") ?? text("extractor_key") ?? "" }
        var hasFormats: Bool { (info["formats"] as? [Any])?.isEmpty == false }
        /// "youtube:dQw4w9WgXcQ"
        var id: String? { isGuess || site.isEmpty ? nil : text("id").map { site.lowercased() + ":" + $0 } }
        /// Not from a site that it knows, but from looking around on the page, as this file does too.
        var isGuess: Bool { ["", "Generic", "HTML5MediaEmbed"].contains(site) }
        /// Leads to more than one video.
        var isList: Bool { ["Tab", "Playlist", "Album", "Channel", "User", "Show", "Series", "Set", "Season", "Artist", "Collection"].contains { site.hasSuffix($0) } }
        var isMusic: Bool { ["Soundcloud", "Bandcamp", "Mixcloud", "Audio", "Podcast", "Music", "Radio", "Audiomack", "Spreaker", "Simplecast", "Libsyn"].contains { site.contains($0) } }
        var address: URL? { (hasFormats ? text("webpage_url") : text("url") ?? text("webpage_url")).flatMap { URL(string: $0) } }
        var title: String? { text("title") }
        var seconds: Double? { (info["duration"] as? NSNumber)?.doubleValue }
        /// Large enough to look good in a list, and no larger.
        var picture: URL? {
            let all = (info["thumbnails"] as? [[String: Any]] ?? []).map { (url: $0["url"] as? String, width: ($0["width"] as? NSNumber)?.doubleValue ?? 0) }
            return ((all.filter { $0.width >= 300 }.min { $0.width < $1.width })?.url ?? text("thumbnail") ?? all.last?.url).flatMap { URL(string: $0) }
        }
        var formats: [[String: Any]] { info["formats"] as? [[String: Any]] ?? [] }
    }

    /// Channels come as lists of lists. Videos that are no longer there come as nothing.
    private static func entries(_ info: [String: Any], _ depth: Int = 0) -> [Entry] {
        guard let entries = info["entries"] as? [Any] else { return [Entry(info: info)] }
        return depth > 3 ? [] : entries.compactMap { $0 as? [String: Any] }.flatMap { Self.entries($0, depth + 1) }
    }

    /// Without what yt-dlp has attached to it for itself.
    private static func plain(_ address: URL) -> URL { address.absoluteString.range(of: "#__youtubedl_smuggle").flatMap { URL(string: String(address.absoluteString[..<$0.lowerBound])) } ?? address }

    /// The usual qualities, for videos that nobody has asked about yet. Those that a video doesn't have become the next best.
    private static func usual(_ e: Entry, _ address: URL) -> [MediaChoice] {
        func offer(_ formats: [[String: Any]]) -> [MediaChoice] { MediaInspector.offer(["formats": formats, "duration": e.seconds as Any], page: address).choices }
        let sound: [String: Any] = ["vcodec": "none", "acodec": "mp4a", "ext": "m4a"], any: [String: Any] = ["vcodec": "avc1", "acodec": "mp4a", "ext": "mp4"]
        if e.isMusic { return offer([sound]) }
        let best = offer([any, sound])
        return best.prefix(1) + offer([1080, 720, 480].map { any.merging(["height": $0]) { $1 } }).filter { $0.ext == "mp4" } + best.dropFirst()
    }

    @discardableResult
    private func list(_ e: Entry, _ choices: [MediaChoice], _ address: URL, _ q: Question, isOnly: Bool = false, named: String? = nil) -> Int? {
        let own = e.hasFormats ? e.address.map(Self.plain) ?? address : Self.plain(address)
        let parts = e.formats.flatMap { [$0["manifest_url"], $0["url"]] }.compactMap { ($0 as? String).flatMap(URL.init(string:)).map(ContentFinder.key) }
        // The page's title belongs to the page's own video, not to one that it has a link to.
        let title = e.title ?? (named == nil ? lock.withLock { self.title } : nil), ext = choices.first?.ext ?? "mp4"
        let find = Found(id: 0, kind: choices.allSatisfy { $0.ext == "m4a" || $0.ext == "mp3" } ? .audio : .video, name: ContentFinder.file(title ?? named ?? own.host ?? "Video", ext), title: title, url: own, page: q.page,
                         size: choices.first?.size, detail: e.seconds.flatMap(MediaInspector.clock), picture: e.picture.flatMap { border.isOpen($0) ? $0 : nil }, choices: choices, request: visitor.aimed(at: own, from: q.page))
        return lock.withLock { spend("videos", Most.videos) ? list(find, Note(tip: Tip(url: own, way: .media, page: q.page), origin: .engine, parts: Set(parts), best: parts.last, isOnly: isOnly, isAsked: true)) : nil }
    }

    /// Exact qualities for something that is in the list with the usual ones.
    private func improve(_ id: Int, _ e: Entry, _ q: Question) {
        let offer = MediaInspector.offer(e.info, page: q.address)
        lock.withLock {
            guard !found[id].isGone else { return }
            changed.insert(id)
            guard !offer.choices.isEmpty else { found[id].isGone = true; return remark(offer.problem) }
            found[id].choices = offer.choices
            found[id].size = offer.choices[0].size
            found[id].detail = e.seconds.flatMap(MediaInspector.clock) ?? found[id].detail
            found[id].picture = found[id].picture ?? e.picture.flatMap { border.isOpen($0) ? $0 : nil }
            if let title = e.title { found[id].title = title; found[id].name = ContentFinder.file(title, offer.choices[0].ext) }
        }
    }

    /// Plain files and streams that the engine has come across. Downpour gets those by itself, which is quicker.
    private func suggest(_ e: Entry, _ q: Question) {
        func address(_ value: Any?) -> URL? { (value as? String).flatMap { URL(string: $0) } }
        let streams = Set(e.formats.compactMap { f -> URL? in
            let how = f["protocol"] as? String ?? ""
            return how.contains("m3u8") || how.contains("dash") ? address(f["manifest_url"]) ?? (how.contains("m3u8") ? address(f["url"]) : nil) : nil
        })
        for url in streams { consider(Tip(url: url, way: .stream, text: e.title, page: q.page, picture: e.picture, seconds: e.seconds)) }
        // The last is the best.
        if streams.isEmpty, let url = e.formats.last.flatMap({ address($0["url"]) }) { consider(Tip(url: url, way: .media, text: e.title, page: q.page, picture: e.picture, seconds: e.seconds)) }
    }
}
