import Foundation

/// Does the looking for a `ContentFinder`. It is a separate object because its tasks keep it alive. The finder can then
/// be let go of at any time, and tells this one to stop when that happens.
final class ContentSearch: @unchecked Sendable {
    typealias Found = ContentFinder.Found
    typealias Verdict = ContentFinder.Verdict

    /// What there is to read.
    enum Paper: Sendable { case page, frame, script, data, feed, unknown }
    struct Question: Sendable {
        var address: URL
        var page: URL
        var isMain = false
        /// Not the playlist around it.
        var isOnlyVideo = false
        /// In the list already, without its exact qualities.
        var find: Int?
        /// Somebody has read it, and there is nothing in it that is to be left alone.
        var isRead = false
        /// See `Tip`.
        var isForeign = false
    }
    enum Chore: Sendable { case sort([Tip]), read(Tip, Paper), inspect(Tip, Answer?), look(Int), tryOut(Tip), ask(Question), offer([Tip]), renew([BrowserCookie]) }
    enum Lane: Int, CaseIterable {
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
            for u in rows.indices where heads[u] < rows[u].count {
                let chore = rows[u][heads[u]]
                rows[u][heads[u]] = .sort([]) // a page or playlist that comes with it can be large
                heads[u] += 1
                return chore
            }
            return nil
        }
    }
    /// A page can name as much as it likes. This is as far as it gets.
    enum Most { static let finds = 5000, addresses = 30_000, reads = 200, scripts = 40, frames = 20, landings = 10, playlists = 60, questions = 12, names = 40, videos = 500, episodes = 500, looks = 2000, trials = 400, behindALink = 100 }

    let page: URL
    /// The same, perhaps with a name and password in it. That is how the engine gets to know them.
    private let typedPage: URL
    let border: Border
    let proxy: ProxySettings?
    let renew: (@Sendable () async -> Bool)?
    let reader: ContentFinder.Reader
    /// Cookies, and the connections that send them. Every redirect gets those that belong there.
    private final class Desk: @unchecked Sendable {
        let cookies: Cookies
        private let guide: Guide, proxy: ProxySettings?, lock = NSLock()
        private var jar: HTTPCookieStorage?
        /// The last one is in use. Somebody may be about to ask something with one of the others, so all of them stay until the end.
        private var sessions: [URLSession] = []

        init(_ visitor: RequestSpec, _ proxy: ProxySettings?, _ border: Border) {
            cookies = Cookies(EngineRoom.strangerToYouTube(visitor))
            guide = Guide(visitor, border, cookies)
            self.proxy = proxy
        }
        deinit { sessions.forEach { $0.invalidateAndCancel() } }

        func add(_ visitor: RequestSpec) { cookies.add(EngineRoom.strangerToYouTube(visitor)) }
        var session: URLSession {
            lock.withLock {
                let now = cookies.jar
                if let last = sessions.last, now === jar { return last }
                jar = now
                // As many connections as there can be requests, so that none of them runs out of time while it waits for one.
                let new = URLSession(configuration: .download(jar: now, proxy: proxy, perHost: 16), delegate: guide, delegateQueue: nil)
                sessions.append(new)
                return new
            }
        }
    }
    /// For what the page itself names, and for what others do. The second one has nothing that belongs to the page's website.
    private let inside: Desk, outside: Desk

    /// Whether the browser has the page open. Otherwise, nobody has been there yet, and the user wants to.
    private let isInBrowser: Bool
    /// Who to be. The browser can add to that at any time. It has a lock of its own, because it is needed with the other one.
    func visitor(isForeign: Bool) -> RequestSpec { visitorLock.withLock { isForeign ? stranger : me } }
    private var me: RequestSpec, stranger: RequestSpec
    private let visitorLock = NSLock()
    /// Whether the pages on a server belong to the searched website.
    private var insiders: [String: Bool] = [:]

    let lock = NSLock()
    // Guarded by `lock`.
    var finds = Finds(most: Most.finds)
    var progress = ContentFinder.Progress()
    var title: String?
    private var isOn = false
    private var hasBegun = false
    /// The engine will be asked about the page once that has been read. Until then, one place is kept for this.
    private var isPageDue = false
    private var firstLeads: [ContentFinder.Lead]
    private var lines = Lane.allCases.map { _ in Line() }
    private var running: [Int: (lane: Lane, chore: Chore, task: Task<Void, Never>)] = [:]
    private var lastNumber = 0
    /// Every address that has turned up, and those on the page's website that only others have named so far. Each with the weight
    /// of the most telling way in which it has come.
    private var seen: [String: Int] = [:]
    private var hearsay: [String: Int] = [:]
    /// How many have been let through, which is the turn of the last one. See `Tip`.
    private var turns = 0
    /// Playlists of a single quality. They wait here for a moment, because there may be an overview with them in it.
    private var singles: [(Found, Finds.Note)] = []
    /// How often something was done, and how often it will have been in the end.
    private var done: [String: Int] = [:]
    private var known: [String: Int] = [:]
    /// Servers that have asked for a break, or that don't answer.
    private var breaks: [String: Break] = [:]
    /// What has become of links that are written alike.
    private var habits: [String: Habit] = [:]
    /// Files that the server wouldn't hand out. With other cookies, it may.
    private var refused: [Tip] = []
    /// Why the page itself couldn't be read.
    private var problem: String?
    /// Videos that are in the list, or that the engine is being asked about, such as "youtube:dQw4w9WgXcQ". Also the addresses
    /// of players with a video that nobody can have.
    var videos = Set<String>()
    /// Links to videos, which wait until the page's own is in the list. Nil once it is.
    var others: [Tip]? = []
    /// Links to videos that the engine is being asked about anyway. They count if it doesn't get anywhere.
    var spares: [String: Tip] = [:]
    /// Players that the engine is being asked about right now, and what to do if that gets nowhere. What it says about the page
    /// names the same ones.
    var players: [String: () -> Void] = [:]
    /// The engine has been turned away for the moment. It isn't sent again just for a name.
    var isEngineBusy = false

    init(page: URL, title: String?, leads: [ContentFinder.Lead]?, visitor: RequestSpec?, proxy: ProxySettings?, renew: (@Sendable () async -> Bool)?, border: Border, reader: @escaping ContentFinder.Reader) {
        self.title = title.flatMap { $0.isEmpty ? nil : ContentFinder.clean($0, on: page) }
        isInBrowser = leads != nil
        var me = (visitor ?? RequestSpec(url: page)).aimed(at: page)
        me.separateLogin()
        (self.me, self.page, typedPage) = (me, me.url, page)
        self.proxy = proxy; self.renew = renew; self.border = border; self.reader = reader
        firstLeads = leads ?? []
        stranger = Self.stranger(me, at: page)
        inside = Desk(me, proxy, border)
        outside = Desk(stranger, proxy, border)
    }

    // MARK: - Dividing the work

    func start() {
        lock.withLock {
            guard !isOn else { return }
            isOn = true
            guard !hasBegun else { return }
            hasBegun = true
            guard Border.web.contains(page.scheme?.lowercased() ?? ""), page.host != nil else { progress.problem = "Only web pages can be searched."; return }
            guard !border.leavesOutYouTube || !Border.isYouTube(page) else { progress.problem = "The store that this extension comes from doesn’t allow it to look for videos on this site."; return }
            // Loading an address like "/order/cancel" once more could do harm, and the browser says what is on it.
            let isSafe = !isInBrowser || !SiteGrabber.isRisky(page)
            put(.sort(firstLeads.prefix(Most.addresses).map(tip)), .sorting)
            seen[ContentFinder.key(page)] = .max
            if isSafe {
                put(.read(Tip(url: page, way: .link, page: page), .page), .reading)
                if isAtVideoSite { askAboutPage(isRead: false) } else { isPageDue = true }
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
            listSingles()
            // What is interrupted now has to be done again if this goes on.
            for (lane, chore, _) in running.values { lines[lane.rawValue].add(chore, 0) }
            defer { running = [:] }
            return running.values.map(\.task)
        }
        tasks.forEach { $0.cancel() }
    }

    func add(_ leads: [ContentFinder.Lead], _ cookies: [BrowserCookie]) {
        let new = visitorLock.withLock { () -> [BrowserCookie] in
            let new = cookies.filter { !me.cookies.contains($0) }
            me.cookies.removeAll { old in new.contains { $0.name == old.name && $0.domain == old.domain && $0.path == old.path } }
            me.cookies += new
            stranger = Self.stranger(me, at: self.page)
            insiders = [:]
            return new
        }
        let fresh = RequestSpec(url: page, cookies: new)
        inside.add(fresh)
        outside.add(Self.stranger(fresh, at: page))
        lock.withLock {
            if !new.isEmpty, hasBegun { put(.renew(new), .sorting) }
            guard !leads.isEmpty else { return }
            if hasBegun { put(.sort(leads.prefix(Most.addresses).map(tip)), .sorting) } else { firstLeads += leads }
        }
        pump()
    }

    func news() -> (ContentFinder.Progress, [Found]) {
        lock.withLock {
            progress.doing = progress.isDone ? "" : doing
            return (progress, finds.news())
        }
    }

    private func tip(_ lead: ContentFinder.Lead) -> Tip {
        let text = lead.text.flatMap { $0.isEmpty ? nil : String($0.prefix(300)) }
        return Tip(url: lead.url, way: lead.way, text: text, headers: lead.headers, listener: Site(lead.url), page: lead.page ?? page, picture: lead.picture)
    }

    // From here on, "with the lock" means that whoever calls has it.

    /// With the lock.
    func put(_ chore: Chore, _ lane: Lane, _ urgency: Int = 0) { lines[lane.rawValue].add(chore, urgency) }

    /// With the lock.
    private func askAboutPage(isRead: Bool) { put(.ask(Question(address: typedPage, page: page, isMain: true, isRead: isRead)), .asking) }

    /// Whether there may be one more of these. With the lock.
    func spend(_ what: String, _ most: Int) -> Bool {
        guard done[what, default: 0] < most else { return false }
        done[what, default: 0] += 1
        return true
    }

    /// Starts as much of what is waiting as may go on at the same time.
    private func pump() {
        lock.withLock {
            guard isOn else { return }
            if lines[Lane.playlists.rawValue].isEmpty, !running.values.contains(where: { $0.lane == .playlists }) { listSingles() }
            finds.settle()
            finds.takeBack().forEach(check)
            for lane in Lane.allCases {
                var free = lane.width - running.values.lazy.filter { $0.lane == lane }.count - (lane == .asking && isPageDue ? 1 : 0)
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
            if !finds.isEmpty { progress.problem = nil } else if running.isEmpty, progress.problem == nil { progress.problem = problem }
        }
    }

    private func carryOut(_ chore: Chore) async {
        switch chore {
        case .sort(let tips): for tip in tips { if Task.isCancelled { return }; consider(tip) }
        case .read(let tip, let paper): await read(tip, paper)
        case .inspect(let tip, let answer): await inspect(tip, answer)
        case .look(let id): await look(id)
        case .tryOut(let tip): await tryOut(tip)
        case .ask(let question): await ask(question)
        case .offer(let tips): tips.forEach(offer)
        case .renew(let cookies): renew(cookies)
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
        if lanes.contains(.looking), known["looks"] != nil { return "Checking \(count("looks", Most.looks)) files" }
        return lanes.contains(.looking) ? "Trying the links" : "Looking for videos"
    }

    // MARK: - Whose word it is

    private static func isUnder(_ host: String, _ parent: String) -> Bool { host == parent || parent.contains(".") && host.hasSuffix("." + parent) }
    private static func bare(_ host: String) -> String { host.hasPrefix("www.") ? String(host.dropFirst(4)) : host }
    private static func areRelated(_ a: String, _ b: String) -> Bool { isUnder(a, bare(b)) || isUnder(b, bare(a)) }

    /// The visitor without anything that belongs to a page's website. If in doubt, it does.
    private static func stranger(_ visitor: RequestSpec, at page: URL) -> RequestSpec {
        let home = page.host?.lowercased() ?? ""
        var r = visitor
        r.cookies.removeAll { c in
            let domain = c.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return areRelated(domain, home) || GrabPlan.domain(domain) == GrabPlan.domain(home)
        }
        r.logins = []
        return r
    }

    /// Whether a page certainly belongs to the searched website. "a.github.io" and "b.github.io" look as if they were one, but
    /// they are different people's. Browsers don't accept a cookie for all of "github.io", so one that is for both is proof.
    func isInside(_ other: URL) -> Bool {
        guard let host = other.host?.lowercased(), let home = page.host?.lowercased() else { return false }
        return host == home || visitorLock.withLock {
            if let known = insiders[host] { return known }
            let isIn = Self.areRelated(host, home) || me.cookies.contains { c in
                let domain = c.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                return !c.hostOnly && Self.isUnder(host, domain) && Self.isUnder(home, domain)
            }
            insiders[host] = isIn
            return isIn
        }
    }

    // MARK: - Asking servers

    /// How to ask for something: as the browser would, or exactly as it has done.
    /// - Parameter all: what comes with it is on other servers, such as the key to a video on the page's own. Everybody who
    ///   could be meant keeps their cookies. Each of them only ever goes where it belongs.
    func spec(for tip: Tip, led to: URL? = nil, all: [URL]? = nil) -> RequestSpec {
        let known = (tip.isForeign ? outside : inside).cookies
        var r = visitor(isForeign: tip.isForeign).aimed(at: tip.url, from: tip.page)
        if !tip.headers.isEmpty, tip.listener == Site(tip.url) {
            func said(_ name: String) -> String? { tip.headers.first { $0.key.lowercased() == name }?.value }
            r.headers = tip.headers.filter { !["referer", "user-agent", "cookie"].contains($0.key.lowercased()) }
            r.referrer = said("referer") ?? r.referrer
            r.userAgent = said("user-agent") ?? r.userAgent
        }
        if let login = tip.login { r.use(login) }
        // Those that the page has just handed out, too. Without them, the download could fail.
        let addresses = [tip.url] + (to.map { [$0] } ?? [])
        var cookies = addresses.flatMap(known.all(for:))
        if let all {
            let sites = Set((addresses + all + [tip.page, page]).compactMap { $0.host.map { GrabPlan.domain($0.lowercased()) } })
            cookies = known.all.filter { sites.contains(GrabPlan.domain($0.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")))) }
        }
        r.cookies = cookies.reduce(into: []) { list, c in
            let cookie = BrowserCookie(name: c.name, value: c.value, domain: c.domain, path: c.path, secure: c.isSecure, hostOnly: !c.domain.hasPrefix("."))
            if !list.contains(cookie) { list.append(cookie) }
        }
        return r
    }

    /// How often a server has had enough or hasn't answered, and when it may be asked again. `wish` is how long it wants to
    /// be left alone, in seconds.
    private struct Break { var count = 0; var until = Date.distantPast; var why = Declined.busy; var isForGood = false; var wish: Double? }
    /// Why a server isn't asked: it has had enough for now, or it doesn't answer. Neither says anything about what it has.
    private enum Declined: Error { case busy, silent }

    /// The same for an answer, or what came instead of one. Nil if it does say something.
    private static func trouble(_ error: Error) -> Declined? {
        if let error = error as? Declined { return error }
        if [.http(429), .http(502), .http(503), .http(504)].contains(DownloadError(error)) { return .busy }
        return (error as? DownloadError) == late || [.timedOut, .cannotConnectToHost, .networkConnectionLost].contains((error as? URLError)?.code) ? .silent : nil
    }

    /// Asks a server something, but not while it wants a break. After a few of those, it is left alone for good.
    private func asking<T>(_ url: URL, _ body: () async throws -> T) async throws -> T {
        let host = url.host?.lowercased() ?? ""
        while let pause = lock.withLock({ breaks[host] }) {
            if pause.isForGood { throw pause.why }
            guard pause.until > Date() else { break }
            try await Task.sleep(for: .seconds(pause.until.timeIntervalSinceNow))
        }
        let begun = Date()
        do {
            let result = try await body()
            lock.withLock { if let pause = breaks[host], begun > pause.until { breaks[host] = nil } }
            return result
        } catch {
            guard !Task.isCancelled, let why = Self.trouble(error) else { throw error }
            let isLate = (error as? URLError)?.code == .timedOut || (error as? DownloadError) == Self.late
            lock.withLock {
                var pause = breaks[host] ?? Break()
                // The others that were on their way at the same time say nothing new.
                guard begun > pause.until else { return }
                let wish = pause.wish ?? 0
                pause.count += 1
                pause.until = Date().addingTimeInterval(isLate ? 0.1 : max(2 * Double(pause.count), wish))
                pause.why = why
                pause.isForGood = pause.count > (why == .silent ? 1 : 2) || wish > 10
                pause.wish = nil
                breaks[host] = pause
                if pause.isForGood, progress.note == nil { progress.note = why == .silent ? "One of the servers doesn’t answer, so some sizes are missing." : Self.tooOften }
            }
            throw error
        }
    }

    private func send(_ request: URLRequest, for tip: Tip) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        let desk = tip.isForeign ? outside : inside, session = desk.session
        let (body, response) = if tip.login == nil { try await session.bytes(for: request) } else { try await session.bytes(for: request, delegate: Guide(spec(for: tip), border, desk.cookies)) }
        guard let http = response as? HTTPURLResponse else { throw DownloadError.network("Unexpected answer.") }
        desk.cookies.keep(from: http, by: session)
        if [429, 503].contains(http.statusCode), let wish = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init), let host = request.url?.host?.lowercased() { lock.withLock { breaks[host, default: Break()].wish = wish } }
        return (body, http)
    }

    struct Answer: Sendable {
        var info: ResourceInfo
        var data: Data
        /// Going by what it contains, and only then by what the server says.
        var type: String
    }

    /// Reads something that may turn out to be anything. After the first few KB, `most` says how much of that type is
    /// wanted. When the time is up, what has arrived has to do.
    private func open(_ request: URLRequest, for tip: Tip, seconds: Double, most: @escaping @Sendable (String) -> Int) async throws -> Answer {
        var request = request
        request.timeoutInterval = seconds
        guard let url = request.url else { throw DownloadError.http(400) }
        return try await asking(url) { [request] in try await within(seconds) { [self] in
            let (body, http) = try await send(request, for: tip)
            defer { body.task.cancel() }
            guard (200..<300).contains(http.statusCode) else { throw http.statusCode == 401 ? DownloadError.authRequired(nil) : .http(http.statusCode) }
            var info = ResourceInfo(http), data = [UInt8](), type = "", limit = Int.max
            info.total = http.statusCode == 206 ? ContentRange(http.value(forHTTPHeaderField: "Content-Range"))?.total : http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
            func judge() {
                let said = ContentFinder.bare(info.mime), seen = ContentFinder.contents(Data(data.prefix(4096)))
                type = seen.flatMap { $0 == "text/plain" && !ContentFinder.isVague(said) ? said : $0 } ?? said
                limit = most(type)
            }
            data.reserveCapacity(4096)
            do {
                for try await byte in body {
                    data.append(byte)
                    if data.count == 4096 { judge() }
                    if data.count >= limit { break }
                }
            } catch { if data.isEmpty { throw error } }
            if limit == .max { judge() }
            return Answer(info: info, data: Data(data), type: type)
        } }
    }

    private static func isReadable(_ type: String) -> Bool {
        isPlaylist(type) || type.hasPrefix("text/") && type != "text/css" && type != "text/vtt" || type.hasSuffix("json") || type.hasSuffix("xml") && type != "image/svg+xml" || type.hasSuffix("javascript")
    }
    private static func isPlaylist(_ type: String) -> Bool { [ContentFinder.playlist, ContentFinder.manifest, "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl"].contains(type) }

    private static let late = DownloadError.network("The server didn’t answer in time.")

    /// Tells `work` to finish when the time is up.
    func within<T: Sendable>(_ seconds: Double, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await work() }
            group.addTask { try await Task.sleep(for: .seconds(seconds)); return nil }
            var isLate = false
            while let result = await group.nextResult() {
                group.cancelAll()
                switch result {
                case .success(let value?): return value
                case .success(nil): isLate = true
                case .failure(let error): throw isLate && !Task.isCancelled ? Self.late : error
                }
            }
            throw Self.late
        }
    }

    // MARK: - Reading

    private func read(_ tip: Tip, _ paper: Paper) async {
        guard lock.withLock({ (paper != .script || spend("scripts", Most.scripts)) && (paper != .frame || spend("frames", Most.frames)) && spend("reads", Most.reads) }) else {
            // The page has a link to it, so it is a file of its own as well.
            return tip.way == .link && paper == .data ? doubt(tip, 3) : ()
        }
        guard await border.mayPass(tip.url), !Task.isCancelled else { return }
        let isPage = paper == .page || paper == .frame
        var request = spec(for: tip).urlRequest(), answer: Answer?, isLedAstray = false
        request.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")
        if isPage { request.setValue("text/html,application/xhtml+xml,*/*;q=0.8", forHTTPHeaderField: "Accept") }
        // Everything else depends on the page itself, so that one gets another chance.
        for attempt in 0..<(paper == .page ? 2 : 1) where answer == nil {
            do { answer = try await open(request, for: tip, seconds: paper == .page ? 20 : 12) { !Self.isReadable($0) ? 0 : isPage || paper == .feed ? 8 << 20 : 3 << 20 } } catch {
                if Task.isCancelled { return }
                if let spare = tip.spare { var other = tip; other.url = spare; other.spare = nil; return await read(other, paper) }
                let e = DownloadError(error)
                // A redirect that wasn't followed leads somewhere it mustn't.
                if case .http(300..<400) = e { isLedAstray = true }
                if attempt == 1 || e.isPermanent { if paper == .page { lock.withLock { problem = e.message } }; break }
                if paper == .data, tip.way == .link { return list(tip, Self.guess(tip), isAsked: true) }
            }
        }
        if let answer, !Task.isCancelled {
            var tip = tip
            tip.isDoubtful = false
            if Self.isPlaylist(answer.type) { lock.withLock { put(.inspect(tip, answer), .playlists) } }
            else if Self.isReadable(answer.type), answer.info.dispositionName == nil || !isPage { scan(answer, tip, paper) } else { settle(tip, answer.info, answer.type) }
        }
        if isPage, !Task.isCancelled { await decideAboutEngine(answer, tip, paper, isLedAstray: isLedAstray) }
    }

    /// The engine only gets to see harmless pages. One that can't be read may be that as well, unless it has led somewhere it
    /// mustn't. For the extension from Google's store, somebody has to have read it.
    private func decideAboutEngine(_ answer: Answer?, _ tip: Tip, _ paper: Paper, isLedAstray: Bool) async {
        let isFine = if let answer { await border.isHarmless(PageScan.text(of: answer.data, contentType: answer.info.mime), at: answer.info.finalURL) } else { !isLedAstray && !border.leavesOutYouTube }
        guard !Task.isCancelled else { return }
        lock.withLock {
            if paper == .frame { return isFine && ContentFinder.mayPlay(tip.url) ? put(.ask(Question(address: tip.url, page: tip.page, isRead: answer != nil, isForeign: tip.isForeign)), .asking, 2) : () }
            guard !isAtVideoSite else { return }
            isPageDue = false
            if isFine { return askAboutPage(isRead: answer != nil) }
            if let others, !others.isEmpty { put(.offer(others), .sorting) }
            others = nil
        }
    }

    private func scan(_ answer: Answer, _ from: Tip, _ paper: Paper) {
        let text = PageScan.text(of: answer.data, contentType: answer.info.mime), address = answer.info.finalURL, start = text.prefix(1000).lowercased()
        // What the page's own scripts say and fetch is its own word, wherever it comes from.
        let isForeign = from.isForeign || from.way == .link && !isInside(address)
        var tips: [Tip] = []
        if start.contains("<rss") || start.contains("<feed") || start.contains("<rdf:rdf") {
            let episodes = PageScan.feed(text, at: address, most: Most.episodes + 1)
            for e in episodes.prefix(Most.episodes) {
                let ext = ContentFinder.kind(of: e.url) != nil ? (FileNaming.last(of: e.url) as NSString).pathExtension.lowercased() : FileNaming.preferredExtension(ContentFinder.bare(e.type)) ?? ""
                tips.append(Tip(url: e.url, way: .link, text: e.title, page: from.page, picture: e.picture, name: e.title.map { ContentFinder.file($0, ext) }, type: e.type, size: e.size.flatMap { $0 > 10_000 ? $0 : nil }, seconds: e.seconds, isForeign: isForeign || !isInside(address)))
            }
            // News come with a picture for every entry, and those are on other pages.
            tips.removeAll { ContentFinder.judge($0.url, type: $0.type)?.kind == .picture }
            if episodes.count > Most.episodes, !tips.isEmpty { lock.withLock { sayThereIsMore() } }
        } else if ContentFinder.isPage(answer.type) || paper == .page || paper == .frame {
            // Instead of a file, this is how a site says that there is no such thing. But what the browser has fetched is part of the page.
            guard paper == .page || paper == .frame || from.way == .request && isAtHome(address) else { return }
            let page = PageScan.html(text, at: address, most: Most.addresses), place = paper == .unknown ? from.page : address
            if Task.isCancelled { return }
            if paper == .page { lock.withLock { if title == nil { title = (page.heading ?? page.title).map { ContentFinder.clean($0, on: self.page) } } } }
            // The lesser sizes of a picture. The text scan would bring them back.
            var better = Set<String>(), lesser = Set<String>()
            for r in page.references where r.kind == .picture { if r.instead != nil || r.isAlternative { lesser.insert(ContentFinder.key(r.url)) } else { better.insert(ContentFinder.key(r.url)) } }
            lock.withLock { for key in lesser.subtracting(better) { seen[key] = .max } }
            for r in page.references + page.extras where !r.isMinor && r.instead == nil && !r.isAlternative && r.kind != .style {
                let way: ContentFinder.Lead.Way = switch r.kind { case .link: .link; case .frame: .frame; case .picture: .picture; case .media: .media; default: .mention }
                tips.append(Tip(url: r.url, way: way, text: r.text, page: place, base: page.base, picture: r.picture, name: r.name, type: r.type, width: r.width, height: r.height, full: r.full, depth: from.depth, isForeign: isForeign))
            }
            tips += page.feeds.map { Tip(url: $0, way: .mention, page: address, type: "application/rss+xml", isForeign: isForeign) }
            tips += mentions(in: text, at: page.base ?? address, from, isDoubtful: false, on: place, isForeign: isForeign)
        } else {
            tips = mentions(in: text, at: from.base ?? from.page, from, isDoubtful: true, also: address, isForeign: isForeign)
            if paper == .script { tips.removeAll { ContentFinder.isRemark($0.url) } }
            // The page has a link to this, so it is a file of its own as well. Lists of a site's pages are for search engines.
            else if from.way == .link, !start.contains("<urlset"), !start.contains("<sitemapindex") { settle(from, answer.info, answer.type) }
            if paper == .data, from.way == .link, Self.isArchive(tips) { tips = [] }
        }
        for tip in tips { if Task.isCancelled { return }; consider(tip) }
    }

    /// The page behind a download button. Only its files count, and its pictures only if it is a list of what is in a folder.
    private func scanLanding(_ answer: Answer, _ from: Tip) {
        let text = PageScan.text(of: answer.data, contentType: answer.info.mime), address = answer.info.finalURL, page = PageScan.html(text, at: address, most: Most.addresses)
        let folder = address.absoluteString.hasSuffix("/") ? address.path : address.path + "/"
        var tips = (page.references + page.extras).compactMap { r -> Tip? in
            guard r.kind == .link || r.kind == .frame, let kind = ContentFinder.kind(of: r.url), kind != .picture || r.url.path.hasPrefix(folder) else { return nil }
            return Tip(url: r.url, way: .link, text: r.text, page: address, name: r.name, type: r.type, distance: 2, isForeign: from.isForeign)
        }
        tips += mentions(in: text, at: page.base ?? address, from, isDoubtful: true, isForeign: from.isForeign || !isInside(address)).filter { ContentFinder.kind(of: $0.url).map { $0 != .picture } ?? false }
        guard !Self.isArchive(tips) else { return }
        for tip in tips { if Task.isCancelled { return }; consider(tip) }
    }

    /// With this many files behind a single link, such as "Downloads" in a menu, it isn't about this page any more. It is all
    /// that somebody has ever published.
    private static func isArchive(_ tips: [Tip]) -> Bool {
        var files = Set<String>()
        for tip in tips where ContentFinder.kind(of: tip.url) != nil { files.insert(ContentFinder.key(tip.url)); if files.count > Most.behindALink { return true } }
        return false
    }

    /// - Parameter other: "video/1.mp4" in a file of data can mean next to the page, or next to that file.
    private func mentions(in text: String, at base: URL, _ from: Tip, isDoubtful: Bool, on page: URL? = nil, also other: URL? = nil, isForeign: Bool) -> [Tip] {
        PageScan.addresses(in: text, at: base).map { m in
            Tip(url: m.url, way: .mention, page: page ?? from.page, base: isDoubtful ? from.base : base, isDoubtful: isDoubtful || !m.isWhole, distance: from.distance + (isDoubtful ? 1 : 0), depth: from.depth,
                spare: m.isWhole ? nil : other.flatMap { PageScan.resolve(m.text, $0) }.flatMap { $0 == m.url ? nil : $0 }, isForeign: isForeign)
        }
    }

    // MARK: - Deciding

    /// How much it says about an address that it has come this way. What a script names can be anything, and what the browser has
    /// played as a stream is one.
    private static func weight(_ way: ContentFinder.Lead.Way) -> Int {
        switch way { case .mention: 0; case .request: 1; case .link: 2; case .picture: 3; case .media, .frame: 4; case .file: 5; case .stream: 6 }
    }

    /// Decides what to do about an address that has turned up.
    func consider(_ tip: Tip) {
        var tip = tip, address = RequestSpec(url: tip.url)
        // "https://name:password@example.com/a.zip". Both are for that server only, and nobody needs to see them.
        address.separateLogin()
        (tip.url, tip.login) = (address.url, address.login)
        tip.text = tip.text.map(FileNaming.visible)
        if let file = ContentFinder.file(behind: tip.url) { tip.url = file; tip.isDoubtful = true; tip.way = .link }
        guard border.isOpen(tip.url, tip.way == .link ? Links.schemes : Border.web), tip.url.absoluteString.utf8.count < 4096 else { return }
        tip.isForeign = tip.isForeign || !isInside(tip.page)
        let key = ContentFinder.key(tip.url), isHearsay = tip.isForeign && isAtHome(tip.url), weight = Self.weight(tip.way), isNew = lock.withLock { () -> Bool in
            if let id = finds.place(of: key) { learn(tip, about: id); return false }
            // What hasn't come to anything gets another chance when it comes in a more telling way.
            guard seen.count + hearsay.count < Most.addresses, !finds.isInner(key), weight > seen[key] ?? -1 else { return false }
            turns += 1
            tip.turn = turns
            // Without the user's login, it may not have been there. So if the page names it as well, that counts once more.
            guard isHearsay else { seen[key] = weight; return true }
            guard weight > hearsay[key] ?? -1 else { return false }
            hearsay[key] = weight
            return true
        }
        guard isNew else { return }

        let ext = tip.url.pathExtension.lowercased(), way = tip.way, isLink = way == .link, kind = ContentFinder.kind(of: tip.url)
        // Not for the web, so nobody can be asked about it here.
        guard Border.web.contains(tip.url.scheme?.lowercased() ?? "") else {
            if kind != nil || !tip.url.hasDirectoryPath && !ext.isEmpty { list(tip, Verdict(kind: kind ?? .other, name: FileNaming.name(disposition: nil, url: tip.url, mime: nil)), isAsked: true) }
            return
        }
        if way == .frame { return enter(tip) }
        if way == .stream || ContentFinder.isPlaylist(tip.url) { return lock.withLock { put(.inspect(tip, nil), .playlists, tip.isDoubtful ? 1 : 0) } }
        // Stretches of a stream are useless by themselves, and fonts are what pages are made of.
        if !isLink, ["ts", "m4s", "m4f", "cmfv", "cmfa", "cmft", "ttf", "otf", "ttc", "ico"].contains(ext) { return }
        if way == .mention, tip.type?.contains("rss") == true { return want(tip, .feed, 2) }

        // What the page only names or links to, nobody has asked for yet. It is better left alone if that could do something.
        let isRisky = [.link, .mention, .request].contains(way) && SiteGrabber.isRisky(tip.url, inDoubt: kind == nil && tip.name == nil) || isLink && SiteGrabber.soundsRisky(tip.text), isTouchy = isRisky || isLink && ContentFinder.isPrecious(tip.url, tip.text)
        if let verdict = ContentFinder.judge(tip.url, type: tip.type, wanted: tip.name, title: name(for: tip), isOffered: isLink) {
            // "viewer.html?file=manual.pdf" isn't a document, but it could be one.
            if isLink, kind == nil, tip.type == nil { tip.isDoubtful = true }
            if verdict.kind == .picture { return way == .mention && isAtVideoSite ? () : picture(tip, verdict, isAsked: isTouchy) }
            guard tip.isDoubtful, isLink || way == .mention else { return list(tip, verdict, isAsked: isTouchy) }
            // Fetching "/files/remove?name=a.pdf" isn't getting a.pdf, so it isn't on offer either.
            if isTouchy { if isLink, !isRisky || tip.name != nil { list(tip, verdict, isAsked: true) }; return }
            return doubt(tip, verdict.kind == .video ? 0 : verdict.kind == .audio ? 1 : 2)
        }

        let isData = ["json", "xml", "rss", "atom", "xspf", "pls", "asx", "smil", "m3u"].contains(ext)
        switch way {
        case .media, .file: ContentFinder.video(at: tip.url) != nil || way == .media && ext.isEmpty && tip.url.path.contains("/embed") ? enter(tip) : doubt(tip, 0)
        case .picture: if !ContentFinder.isDecoration(tip.url, width: tip.width, height: tip.height) { doubt(tip, 4) }
        case .request: if !isTouchy { want(tip, ["js", "mjs"].contains(ext) ? .script : .unknown, ContentFinder.mayListMedia(tip.url) || isData ? 1 : 2) }
        case .link:
            if ContentFinder.video(at: tip.url) != nil { return lock.withLock { if others == nil { put(.offer([tip]), .sorting) } else { others?.append(tip) } } }
            if isData, tip.name == nil, !isTouchy { return want(tip, .data, 2) }
            guard tip.name != nil || ContentFinder.isUnusual(tip.url) || ContentFinder.mayBeFile(tip.url, tip.text) else { return }
            if !isTouchy { return doubt(tip, 3) }
            // It looks like a file. What it is will turn out if the user wants it.
            if tip.name != nil || !isRisky { list(tip, Self.guess(tip), isAsked: true) }
        case .mention where isAtVideoSite: if ContentFinder.video(at: tip.url) != nil { enter(tip) }
        case .mention:
            if isData { want(tip, .data, 2) }
            else if ["js", "mjs"].contains(ext) { if tip.distance == 0 { want(tip, .script, isAtHome(tip.url) ? 3 : 4) } }
            else if ContentFinder.video(at: tip.url) != nil { enter(tip) }
            else if !isTouchy, isAtHome(tip.url), GrabPlan.isPage(tip.url), ContentFinder.mayListMedia(tip.url) { want(tip, .unknown, 5) }
        case .frame, .stream: break
        }
    }

    /// A file of which nothing is known. With this name, the download takes the one that the server gives it.
    private static func guess(_ tip: Tip) -> Verdict { Verdict(kind: .other, name: FileNaming.name(disposition: tip.name.flatMap { $0.isEmpty ? nil : $0 }, url: tip.url, mime: nil)) }

    /// The engine knows these through and through. Their scripts and data are large, and only have what it finds anyway.
    var isAtVideoSite: Bool { MediaInspector.isVideoPage(page) }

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
        if ContentFinder.video(at: tip.url) != nil || MediaInspector.isVideoPage(tip.url) { return lock.withLock { put(.ask(Question(address: tip.url, page: tip.page, isForeign: tip.isForeign)), .asking, 1) } }
        guard tip.way == .frame || ContentFinder.mayPlay(tip.url) else { return }
        var tip = tip
        tip.depth += 1
        want(tip, .frame, 1)
    }

    /// Something that may or may not be a file. Nothing is said about it before the server has answered.
    private func doubt(_ tip: Tip, _ urgency: Int) {
        guard !ContentFinder.isNoise(tip.url) else { return }
        lock.withLock { put(.tryOut(tip), .looking, urgency) }
    }

    private func picture(_ tip: Tip, _ verdict: Verdict, isAsked: Bool) {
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
        if tip.isDoubtful { return isAsked ? () : doubt(tip, 4) }
        list(tip, verdict, version, isAsked: isAsked)
    }

    // MARK: - The list

    /// What to call something that has no good name of its own.
    func name(for tip: Tip) -> String? {
        let text = tip.text.map(ContentFinder.withoutRemarks).flatMap { t -> String? in t.count < 3 || ContentFinder.remains(of: t) != nil || ContentFinder.isPhrase(t) || ContentFinder.kind(named: t) != nil ? nil : ContentFinder.clean(t, on: tip.page) }
        return text ?? (tip.way == .link ? nil : lock.withLock { title })
    }

    /// For one of several that would all be called after the page.
    private func ownName(_ f: Found) -> String? { ContentFinder.ownName(f.url).map { ContentFinder.file($0, (f.name as NSString).pathExtension) } }

    /// - Parameters:
    ///   - info: what the server has said about it, if it has been asked.
    ///   - isAsked: don't.
    private func list(_ tip: Tip, _ verdict: Verdict, _ version: ContentFinder.Version? = nil, info: ResourceInfo? = nil, isAsked: Bool = false) {
        let full = tip.full ?? (tip.spare == nil ? version.flatMap { v in v.width.flatMap { w in v.height.map { PageScan.Size(width: w, height: $0) } } } : nil)
        let find = Found(id: 0, kind: verdict.kind, name: verdict.name, title: tip.text, url: tip.url, page: tip.page, size: info?.total ?? tip.size, detail: full.map { "\($0.width) × \($0.height)" } ?? tip.seconds.flatMap(MediaInspector.clock),
                         picture: tip.picture.flatMap { border.isOpen($0) ? $0 : nil }, request: spec(for: tip, led: info?.finalURL))
        var note = Finds.Note(tip: tip, version: version ?? (verdict.kind == .picture ? ContentFinder.version(of: tip.url) : nil))
        if info == nil { note.tip.turn = 0 } // in the list before anybody has answered
        // A podcast says how long its episodes are, so there is no need to ask about hundreds of them.
        note.isAsked = isAsked || info != nil || tip.size != nil && tip.type != nil
        note.hasTitle = verdict.hasTitle
        lock.withLock {
            // Of several sizes that the page shows, the largest is enough. Links are there to be chosen from.
            if tip.way != .link, verdict.kind == .picture, finds.place(of: ContentFinder.key(tip.url)) == nil, let version = note.version, let id = finds.picture(like: version) {
                guard version.rank > finds.notes[id].version?.rank ?? 0 else { return finds.keep(tip.spare ?? tip.url, rank: version.rank, behind: id) }
                finds.replace(id, with: find, note)
                if !finds.list[id].isGone { check(id) }
                return
            }
            if let id = add(find, note, or: verdict.kind == .video || verdict.kind == .audio ? ownName(find) : nil), !finds.notes[id].isAsked, !finds.list[id].isGone { check(id) }
        }
    }

    /// With the lock.
    @discardableResult
    private func add(_ find: Found, _ note: Finds.Note, or other: String?) -> Int? {
        if let id = finds.place(of: ContentFinder.key(find.url)) { learn(note.tip, about: id); return nil }
        if finds.isFull { sayThereIsMore() }
        return finds.add(find, note, or: other)
    }

    /// A list can go on for thousands, or without an end, and only its beginning is shown. With the lock.
    func sayThereIsMore() { progress.note = progress.note ?? "There is more on this page than fits into this list." }

    /// With the lock.
    private func check(_ id: Int) {
        finds.note(id) { $0.isAsked = true }
        known["looks", default: 0] += 1
        let urgency: Int = switch finds.list[id].kind { case .video: 0; case .audio: 1; case .picture: 4; default: 2 }
        put(.look(id), .looking, urgency)
    }

    /// The same file once more, perhaps with something new about it. With the lock.
    private func learn(_ tip: Tip, about id: Int) {
        let find = finds.list[id], note = finds.notes[id]
        if find.title.map(ContentFinder.isPhrase) ?? true, let text = tip.text, !ContentFinder.isPhrase(text) || find.title == nil { finds.change(id) { $0.title = text } }
        let stem = (note.name as NSString).deletingPathExtension
        if note.origin == .file, let name = tip.name, !name.isEmpty, ContentFinder.remains(of: stem) != nil || ContentFinder.isPhrase(stem) {
            finds.note(id) { $0.tip.name = name; $0.hasTitle = true }
            finds.rename(id, name)
        }
        if find.picture == nil, let picture = tip.picture, border.isOpen(picture), picture != find.url { finds.change(id) { $0.picture = picture } }
        if find.detail == nil, let length = tip.seconds.flatMap(MediaInspector.clock) { finds.change(id) { $0.detail = length } }
        if tip.way == .link, note.origin == .file { finds.offer(id, tip.picture) }
        // If the browser got it, then the server wants to be asked the way the browser does it. And what the page names itself is
        // asked for with the user's login.
        let isOwn = note.tip.isForeign && !tip.isForeign, isExact = note.isMissing && !tip.headers.isEmpty && note.tip.headers.isEmpty && note.origin == .file, hasLogin = tip.login != nil && note.tip.login == nil
        guard isOwn || isExact || hasLogin else { return }
        finds.note(id) {
            $0.tip.page = tip.page
            $0.tip.isForeign = $0.tip.isForeign && tip.isForeign
            $0.tip.login = $0.tip.login ?? tip.login
            // Its address is the right one as well. The other can have had a signature that has run out.
            if isExact { ($0.tip.url, $0.tip.headers, $0.tip.listener) = (tip.url, tip.headers, tip.listener) }
        }
        let request = request(for: finds.notes[id])
        finds.change(id) { $0.url = request.url; $0.request = request }
        if note.isMissing { finds.note(id) { $0.isAsked = false }; finds.regain(id) }
    }

    /// How to ask for something that is in the list.
    private func request(for note: Finds.Note) -> RequestSpec {
        switch note.origin {
        case .file: spec(for: note.tip)
        case .stream: spec(for: note.tip, all: note.sources)
        case .engine: visitor(isForeign: note.tip.isForeign).aimed(at: note.tip.url, from: note.tip.page)
        }
    }

    /// The browser has sent more cookies. What is in the list needs them for its download, and what was refused without them
    /// gets another chance.
    private func renew(_ cookies: [BrowserCookie]) {
        let domains = Set(cookies.map { $0.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) })
        func fits(_ url: URL) -> Bool {
            let parts = (url.host?.lowercased() ?? "").split(separator: ".")
            return parts.indices.contains { domains.contains(parts[$0...].joined(separator: ".")) }
        }
        for (id, note) in lock.withLock({ Array(finds.notes.enumerated()) }) {
            if Task.isCancelled { return }
            guard ([note.tip.url, note.tip.page] + note.sources).contains(where: fits) else { continue }
            let request = request(for: note)
            lock.withLock {
                guard finds.notes[id].tip.url == note.tip.url else { return }
                if finds.list[id].request.cookies != request.cookies { finds.change(id) { $0.request.cookies = request.cookies } }
                if note.isMissing, note.isRefused { finds.note(id) { $0.isAsked = false }; finds.regain(id) }
            }
        }
        lock.withLock {
            let again = refused.filter { fits($0.url) }
            refused.removeAll { fits($0.url) }
            for tip in again { if tip.way == .stream || ContentFinder.isPlaylist(tip.url) { put(.inspect(tip, nil), .playlists) } else { put(.tryOut(tip), .looking) } }
        }
    }

    // MARK: - Checking files

    private enum Outcome { case file(Verdict, ResourceInfo), playlist(Answer), page(Answer?), gone, refused, unclear }

    /// Asks the server for a single byte of a file. If nothing is known about it, it takes a few KB to see what it is, and if
    /// that is a page behind a download button, all of it. Nothing is asked for twice.
    private func probe(_ tip: Tip) async -> Outcome {
        guard await border.mayPass(tip.url) else { return .gone }
        let spec = spec(for: tip), isKnown = ContentFinder.kind(of: tip.url) != nil, isDoor = isDoor(tip)
        for attempt in 0..<(isKnown ? 2 : 1) {
            if Task.isCancelled { return .unclear }
            do {
                if isKnown {
                    var request = spec.urlRequest(range: "bytes=0-0")
                    request.timeoutInterval = 12
                    let info = try await asking(tip.url) { [request] in let (body, http) = try await send(request, for: tip); return try await Probe.read(body, http) }
                    return verdict(tip, info, ContentFinder.bare(info.mime))
                }
                let answer = try await open(spec.urlRequest(), for: tip, seconds: 12) { type in isDoor && ContentFinder.isPage(type) || Self.isPlaylist(type) ? 8 << 20 : 0 }
                if Self.isPlaylist(answer.type) { return .playlist(answer) }
                if case .page = verdict(tip, answer.info, answer.type) { return .page(answer) }
                return verdict(tip, answer.info, answer.type)
            } catch {
                let code = (error as NSError).domain == NSURLErrorDomain ? (error as NSError).code : 0
                if [NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorUnsupportedURL, NSURLErrorBadURL].contains(code) { return .gone }
                if error is Declined || Task.isCancelled { return .unclear }
                switch DownloadError(error) {
                case .authRequired, .http(407), .http(408), .http(425): return .unclear
                case .http(403): return .refused
                case .http(let code) where code < 429 || (430..<500).contains(code): return .gone
                case .http(let code) where code >= 500 && ![502, 503, 504].contains(code): if attempt > 0 || !isKnown { return .gone }; try? await Task.sleep(for: .seconds(1))
                default: break // a busy server gets a break before the second attempt
                }
            }
        }
        return .unclear
    }

    /// Whether there could be a page with the file on it behind this link.
    private func isDoor(_ tip: Tip) -> Bool { tip.way == .link && tip.distance == 0 && ContentFinder.saysDownload(tip.url, tip.text) }

    private func verdict(_ tip: Tip, _ info: ResourceInfo, _ type: String) -> Outcome {
        let isLink = tip.way == .link
        if type == ContentFinder.piece || type == ContentFinder.transport && !isLink { return .gone }
        // Where the server led may have the better name: "/latest" → "/app-1.2.dmg".
        let named = ContentFinder.kind(of: tip.url) == nil && ContentFinder.kind(of: info.finalURL) != nil ? info.finalURL : tip.url
        guard var verdict = ContentFinder.judge(named, type: type, disposition: info.dispositionName, wanted: tip.name, title: name(for: tip), isOffered: isLink) else { return ContentFinder.isPage(type) ? .page(nil) : .gone }
        if verdict.kind == .other, ContentFinder.isBinary(type), ContentFinder.kind(of: named) == nil, info.dispositionName == nil, !isLink {
            // The browser says that this is a video. If the server can't tell, that will do.
            guard tip.way == .media || tip.way == .file, (verdict.name as NSString).pathExtension.isEmpty else { return .gone }
            verdict = Verdict(kind: .video, name: verdict.name + ".mp4")
        }
        // Too small to be what it says it is: an empty stand-in, or a message. What the page has a link to is what it is.
        let least: Int64 = switch verdict.kind { case _ where isLink: 1; case .video: 20_000; case .audio: 4000; case .picture: tip.spare != nil ? 1 : tip.way == .mention ? 8000 : 1500; default: 1 }
        if let size = info.total, size < least { return .gone }
        return .file(verdict, info)
    }

    /// Finds out about something that is in the list already.
    private func look(_ id: Int) async {
        let tip = lock.withLock { () -> Tip? in
            // Something else may stand for it by now. If it comes back, it is asked about then.
            guard !finds.list[id].isGone else { finds.note(id) { $0.isAsked = false }; return nil }
            return spend("looks", Most.looks) ? finds.notes[id].tip : nil
        }
        guard let tip else { return }
        let outcome = await probe(tip)
        guard !Task.isCancelled else { return }
        let request = if case .file(_, let info) = outcome { spec(for: tip, led: info.finalURL) } else { spec(for: tip) }
        let before = ContentFinder.judge(tip.url, type: tip.type, wanted: tip.name, title: name(for: tip), isOffered: tip.way == .link)
        lock.withLock {
            // A larger version may have taken its place in the meantime. Or the page itself has named it as well, and what a
            // stranger was told doesn't count any more.
            guard finds.notes[id].tip.url == tip.url else { return }
            if tip.isForeign, !finds.notes[id].tip.isForeign { return check(id) }
            switch outcome {
            case .file(let verdict, let info):
                if verdict.name != before?.name, finds.notes[id].tip.name == tip.name { finds.note(id) { $0.hasTitle = verdict.hasTitle }; finds.rename(id, verdict.name) }
                finds.change(id) { $0.kind = verdict.kind; $0.size = info.total ?? $0.size; $0.request = request }
                finds.arrive(id, at: ContentFinder.key(info.finalURL))
            case .playlist(let answer): finds.giveUp(id); put(.inspect(tip, answer), .playlists)
            case .gone, .page, .refused:
                guard let spare = finds.fallBack(id) else { if case .refused = outcome { finds.lose(id, isRefused: true) } else { finds.lose(id) }; return }
                // The original isn't where it should be, so the version on the page has to do.
                finds.alias(ContentFinder.key(spare), of: id)
                let request = spec(for: finds.notes[id].tip)
                finds.change(id) { $0.url = spare; $0.request = request }
                if let name = ContentFinder.judge(spare, wanted: tip.name)?.name { finds.rename(id, name) }
                check(id)
            case .unclear: break
            }
        }
    }

    /// Links that only differ in a number, such as "/download.php?id=7", usually lead to the same kind of thing.
    private struct Habit { var types: Set<String> = [], files = 0, pages = 0 }
    private static func pattern(_ url: URL) -> String {
        let path = url.path.split(separator: "/", omittingEmptySubsequences: false).map { $0.contains(where: \.isNumber) ? "#" : String($0) }.joined(separator: "/")
        return (url.host ?? "") + path + "?" + (URLComponents(url: url, resolvingAgainstBaseURL: true)?.queryItems?.map(\.name).joined(separator: "&") ?? "")
    }

    private static let more = "This page has more links than Downpour can try, so there may be more files."
    private static let tooOften = "One of the servers doesn’t want to be asked this often, so some sizes are missing."
    /// Something is left out that may well be there. The sizes aren't the only thing that is missing then.
    private func mayBeMore() { lock.withLock { if progress.note == Self.tooOften { progress.note = "One of the servers doesn’t want to be asked this often, so there may be more files. Look again later." } } }

    /// Finds out whether something is a file at all, and lists it if it is.
    private func tryOut(_ tip: Tip) async {
        // While it was waiting, it can have come into the list another way.
        guard lock.withLock({ if let id = finds.place(of: ContentFinder.key(tip.url)), !finds.list[id].isGone { learn(tip, about: id); return false } else { return true } }) else { return }
        var tip = tip
        let pattern = Self.pattern(tip.url), isUnknown = ContentFinder.kind(of: tip.url) == nil
        for address in [tip.url, tip.spare].compactMap({ $0 }) {
            let habit = lock.withLock { habits[pattern] ?? Habit() }
            // A dozen of the same are enough to know what the rest will be.
            if isUnknown, habit.pages >= 12, habit.files == 0 { return }
            guard lock.withLock({ spend(isUnknown ? "trials" : "looks", isUnknown ? Most.trials : Most.looks) }) else {
                guard tip.way == .link else { return }
                if habit.files >= 5, habit.pages == 0, habit.types.count == 1, let type = habit.types.first, let verdict = ContentFinder.judge(tip.url, type: type, wanted: tip.name, title: name(for: tip), isOffered: true) { list(tip, verdict, isAsked: true) }
                else { lock.withLock { progress.note = progress.note ?? Self.more } }
                return
            }
            tip.url = address
            let outcome = await probe(tip)
            guard !Task.isCancelled else { return }
            switch outcome {
            case .file(let verdict, let info):
                if isUnknown { lock.withLock { habits[pattern, default: Habit()].files += 1; habits[pattern]?.types.insert(ContentFinder.bare(info.mime)) } }
                tip.spare = nil
                return settle(tip, info, info.mime, verdict)
            case .playlist(let answer): return lock.withLock { put(.inspect(tip, answer), .playlists) }
            case .page(let answer):
                lock.withLock { habits[pattern, default: Habit()].pages += 1 }
                if let answer, isDoor(tip), lock.withLock({ spend("landings", Most.landings) }) { return scanLanding(answer, tip) }
            case .refused: lock.withLock { if refused.count < 500 { refused.append(tip) } }
            // Nobody could be asked, but the page says that this is a file, or the browser has played it.
            case .unclear:
                if tip.way == .link, tip.name != nil || ContentFinder.isUnusual(tip.url) || ContentFinder.saysDownload(tip.url, tip.text) { return list(tip, Self.guess(tip), isAsked: true) }
                if tip.way == .file, let verdict = ContentFinder.judge(tip.url, type: "video/mp4", title: name(for: tip)) { return list(tip, verdict, isAsked: true) }
                mayBeMore()
            case .gone: break
            }
        }
    }

    /// Lists something about which the server has said everything already.
    private func settle(_ tip: Tip, _ info: ResourceInfo, _ type: String?, _ verdict: Verdict? = nil) {
        var verdict = verdict
        if verdict == nil, case .file(let v, _) = self.verdict(tip, info, type ?? "") { verdict = v }
        guard let verdict else { return }
        let key = ContentFinder.key(info.finalURL), own = ContentFinder.key(tip.url)
        let isKnown = lock.withLock { () -> Bool in
            guard let id = finds.place(of: key).map({ finds.standing(for: $0) }) else { return false }
            let its = ContentFinder.key(finds.list[id].url), old = finds.notes[id].tip
            // Another address leads there as well. If that comes later on the page and was only answered sooner, or if somebody else has named it, this one takes its place.
            if finds.notes[id].origin == .file, verdict.kind != .picture, its != key, its != own, tip.isForeign == old.isForeign ? tip.turn < old.turn : old.isForeign {
                let request = spec(for: tip, led: info.finalURL)
                finds.note(id) { $0.tip = tip; $0.hasTitle = verdict.hasTitle; if old.way == .link { $0.tip.way = .link } }
                finds.rename(id, verdict.name)
                finds.change(id) {
                    ($0.kind, $0.url, $0.page, $0.request) = (verdict.kind, tip.url, tip.page, request)
                    if let text = tip.text, !ContentFinder.isPhrase(text) || $0.title.map(ContentFinder.isPhrase) ?? true { $0.title = text }
                }
                finds.alias(own, of: id)
            }
            learn(tip, about: id)
            return true
        }
        if isKnown { return }
        list(tip, verdict, info: info)
        lock.withLock { if let id = finds.place(of: own) { finds.arrive(id, at: key) } }
    }

    // MARK: - Streams

    private func inspect(_ tip: Tip, _ known: Answer?) async {
        guard lock.withLock({ !finds.isInner(ContentFinder.key(tip.url)) }) else { return }
        guard lock.withLock({ spend("playlists", Most.playlists) }) else {
            // There are too many to read them all.
            return tip.isDoubtful ? lock.withLock { progress.note = progress.note ?? Self.more } : listUnread(tip)
        }
        guard await border.mayPass(tip.url), !Task.isCancelled else { return }
        var answer = known
        if answer == nil {
            var request = spec(for: tip).urlRequest()
            request.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")
            for attempt in 0..<3 where answer == nil {
                do { answer = try await open(request, for: tip, seconds: 15) { Self.isPlaylist($0) ? 8 << 20 : 0 } } catch {
                    guard !Task.isCancelled else { return }
                    let e = DownloadError(error)
                    guard attempt == 2 || e.isPermanent || error is Declined else { continue }
                    if let spare = tip.spare { var other = tip; other.url = spare; other.spare = nil; return await inspect(other, nil) }
                    if e == .http(403) { lock.withLock { if refused.count < 500 { refused.append(tip) } } }
                    // Nobody could be asked. It is there all the same if the browser has got it, or if the page shows it and the server has only had enough for now.
                    guard let why = Self.trouble(error), why == .busy || tip.way == .stream else { return }
                    return tip.isDoubtful ? mayBeMore() : listUnread(tip)
                }
            }
        }
        guard let answer, !Task.isCancelled else { return }
        guard Self.isPlaylist(answer.type) else { return settle(tip, answer.info, answer.type) }
        let address = answer.info.finalURL
        // Old players and radio stations use the same format for a plain list of files.
        if answer.type != ContentFinder.manifest, !answer.data.contains(Data("#EXT-X-".utf8)) {
            let songs = PageScan.songs(PageScan.text(of: answer.data, contentType: answer.info.mime), at: address, most: Most.episodes + 1)
            if songs.count > Most.episodes { lock.withLock { sayThereIsMore() } }
            for song in songs.prefix(Most.episodes) {
                if Task.isCancelled { return }
                consider(Tip(url: song.url, way: .mention, text: song.title, page: tip.page, seconds: song.seconds, isDoubtful: true, distance: tip.distance + 1, isForeign: tip.isForeign || !isInside(address)))
            }
            return
        }
        // The first is the page's own, for a key that is kept there. The others come with the pieces.
        let stream: MediaInspector.Stream
        do { stream = try await MediaInspector.stream(spec(for: tip, led: address, all: []), proxy: proxy, border: border, known: (answer.data, address)) } catch {
            guard !Task.isCancelled else { return }
            // The overview is there. It is only that the server has no time for what is in it.
            if Self.trouble(error) == .busy { return listUnread(tip) }
            return lock.withLock { remark(DownloadError(error).message) }
        }
        var choices = await MediaInspector.open(stream.offer.choices, border)
        guard !Task.isCancelled, var best = choices.first else { return }
        if stream.isSoundOnly { best.label = "Audio only"; best.ext = "m4a"; choices = [best] }

        let sources = stream.pieces + stream.inner.prefix(50), find = self.stream(tip, at: address, choices, spec(for: tip, led: address, all: sources))
        var note = Finds.Note(tip: tip, origin: .stream, inner: Set(stream.inner.prefix(500).map(ContentFinder.key)), marks: Set(stream.pieces.map(ContentFinder.trail)), doors: Set(stream.inner.prefix(200).map(ContentFinder.trail)), sources: sources)
        note.isAsked = true
        guard stream.inner.isEmpty else { return lock.withLock { if let id = add(find, note, or: ownName(find)) { finds.alias(ContentFinder.key(address), of: id) } } }
        lock.withLock { singles.append((find, note)) }
        // Another playlist may be on a server that doesn't answer, and it takes half a minute to find that out.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.lock.withLock { self?.listSingles(find.url) }
        }
    }

    /// - Parameter only: just this one, if it is still waiting. With the lock.
    private func listSingles(_ only: URL? = nil) {
        let all = singles
        singles = only == nil ? [] : all.filter { $0.0.url != only }
        for (find, note) in all where only == nil || find.url == only { add(find, note, or: ownName(find)) }
    }

    /// Lists a stream that nobody has read. Once the user wants it, the engine finds out what is in it.
    private func listUnread(_ tip: Tip) {
        let choices = MediaInspector.standardChoices(for: tip.url, seconds: nil, soundOnly: false), find = stream(tip, at: tip.url, choices, spec(for: tip))
        lock.withLock { _ = add(find, Finds.Note(tip: tip, origin: .stream, isAsked: true), or: ownName(find)) }
    }

    /// - Parameter address: where its playlist is, which can be somewhere else than the page says.
    private func stream(_ tip: Tip, at address: URL, _ choices: [MediaChoice], _ request: RequestSpec) -> Found {
        Found(id: 0, kind: choices.allSatisfy { ["m4a", "mp3"].contains($0.ext) } ? .audio : .video, name: ContentFinder.file(name(for: tip) ?? ContentFinder.ownName(address) ?? address.host ?? "Video", choices.first?.ext ?? "mp4"), title: tip.text, url: tip.url, page: tip.page,
              size: choices.first?.size, detail: choices.first?.detail, picture: tip.picture.flatMap { border.isOpen($0) ? $0 : nil }, choices: choices, request: request)
    }

    /// Notes why there is a video that isn't in the list. With the lock.
    func remark(_ problem: String?) {
        if problem == DownloadError.protected.message { progress.note = "A video on this page is protected by DRM and can’t be downloaded." }
        else if progress.note == nil, problem?.contains("live stream") == true { progress.note = "There is a live stream on this page. Only finished videos can be downloaded." }
    }
}
