import Foundation

/// What to look for on a website, and how far to go.
public struct GrabPlan: Codable, Equatable, Sendable {
    /// Which pages may be read.
    public enum Reach: String, Codable, CaseIterable, Sendable {
        /// Only the folder that the first page is in, and folders below it.
        case folder
        /// The same website.
        case site
        /// Also its subdomains, such as "files." and "www.".
        case domain
    }

    public var start: URL
    /// Where the first page really is, if its address leads on to another one, such as the new home of a website that has moved. Nobody knows that before it has been read.
    var arrival: URL?
    /// How many links away from the first page to go. 0 reads only that page.
    public var depth = 1
    public var reach = Reach.site
    /// File name extensions. Empty means everything that isn't a web page.
    public var types: Set<String> = []
    /// Files often live on another server than the pages.
    public var filesFromElsewhere = true
    /// Bytes. Leaves out icons and thumbnails.
    public var minimum: Int64 = 0
    public var mostPages = 500

    public init(start: URL) { self.start = start }

    func mayRead(_ url: URL) -> Bool {
        if isWithin(url, start) { return true }
        // An address that only leads back to the front page of the same website doesn't open up all of it.
        guard let arrival, !isWithin(start, arrival) else { return false }
        return isWithin(url, arrival)
    }

    /// Whether it belongs to the website, or to a neighbour that has its pictures, such as "static.example.com".
    func isHome(_ url: URL) -> Bool { [start, arrival].contains { $0.map { Self.domain($0.host?.lowercased() ?? "") } == Self.domain(url.host?.lowercased() ?? "") } }

    private func isWithin(_ url: URL, _ first: URL) -> Bool {
        let host = url.host?.lowercased() ?? "", home = first.host?.lowercased() ?? ""
        switch reach {
        case .folder:
            let folder = first.hasDirectoryPath || first.path.isEmpty ? first.path : (first.path as NSString).deletingLastPathComponent
            func slashed(_ s: String) -> String { s.hasSuffix("/") ? s : s + "/" }
            // If the name of a page isn't written in UTF-8, as on many old sites, there seems to be no path.
            let path = url.path.isEmpty ? url.path(percentEncoded: true) : url.path
            return host == home && slashed(path).hasPrefix(slashed(folder))
        case .site: return Self.bare(host) == Self.bare(home)
        case .domain: return Self.domain(host) == Self.domain(home)
        }
    }

    func wants(_ name: String) -> Bool {
        var ext = (name as NSString).pathExtension.lowercased()
        // The parts of a large archive: "film.7z.001".
        if !ext.isEmpty, ext.allSatisfy(\.isNumber) { ext = ((name as NSString).deletingPathExtension as NSString).pathExtension.lowercased() }
        return types.isEmpty ? !ext.isEmpty && !Self.pages.contains(ext) && !Self.parts.contains(ext) : types.contains(ext)
    }

    private static func bare(_ host: String) -> String { host.hasPrefix("www.") ? String(host.dropFirst(4)) : host }

    /// "files.example.co.uk" → "example.co.uk". "anna.github.io" stays as it is.
    static func domain(_ host: String) -> String {
        let parts = host.split(separator: ".")
        guard parts.count > 2, !parts.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return host }
        let country = String(parts.last!), second = String(parts[parts.count - 2])
        var count = country.count == 2 && (["co", "com", "org", "net", "ac", "gov", "edu"].contains(second) || registries[country]?.contains(second) == true) ? 3 : 2
        // "blogspot.com" and "blogspot.co.uk"
        if parts.count > count, parts[parts.count - count] == "blogspot" || hosters.contains(parts.suffix(count).joined(separator: ".")) { count += 1 }
        return parts.suffix(count).joined(separator: ".")
    }
    /// Below these, everybody can have a name, as below "co.uk". Only the more common ones, and only where nobody else could be called that.
    private static let registries: [String: Set<String>] = ["jp": "ad ed go gr lg ne or", "uk": "ltd me nhs plc police sch", "fr": "asso gouv nom prd tm", "kr": "es go hs kg mil ms ne or pe re sc", "br": "adv art blog eco eng ind inf jus leg med mil mp nom pro tur tv wiki",
        "au": "asn id", "nz": "cri geek gen govt health iwi kiwi maori mil parliament school", "za": "law mil nom school web", "in": "firm gen ind mil nic res", "id": "biz desa go mil my or ponpes sch web", "il": "idf k12 muni", "tr": "av bbs bel biz dr gen info k12 kep mil name pol tel tsk tv web",
        "mx": "gob", "ar": "gob int mil musica tur", "cl": "gob mil", "pe": "gob mil nom", "ve": "gob info web", "ec": "gob mil", "gt": "gob", "bo": "gob", "uy": "gub mil", "py": "mil", "cr": "ed fi go or sa", "es": "gob nom", "pt": "int nome publ", "at": "gv or", "pl": "biz info waw",
        "tw": "idv mil", "hk": "idv", "sg": "per", "my": "mil name", "th": "go in mi or", "vn": "biz health info int name pro", "ph": "mil ngo", "ua": "in kiev lviv", "ru": "msk pp spb", "hu": "info priv sport tm", "ke": "go me ne or sc", "tz": "go me ne or sc", "ug": "go ne or sc", "ng": "mil name sch",
        "ir": "id sch", "sa": "med pub sch", "ae": "mil sch"].mapValues { Set($0.split(separator: " ").map(String.init)) }
    /// Everybody has a home there as well.
    private static let hosters: Set<String> = ["github.io", "gitlab.io", "bitbucket.io", "codeberg.page", "readthedocs.io", "pages.dev", "workers.dev", "vercel.app", "netlify.app", "herokuapp.com", "web.app", "firebaseapp.com", "glitch.me", "neocities.org", "wixsite.com", "webflow.io", "altervista.org"]

    /// Whether an address probably leads to another page rather than to a file. "24.04/" and "v1.2.3" only look as
    /// if they had an extension.
    static func isPage(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return url.hasDirectoryPath || pages.contains(ext) || ext.allSatisfy(\.isNumber)
    }

    enum Guess { case page, file, either, about }

    /// What a link leads to. "Node.js", "Mr._Robot" and "john.smith" have no extension, it only looks like one. Then again, there are files of kinds that
    /// nobody has heard of, so only the server can tell. "/wiki/File:Cat.jpg" and "/blob/main/cat.jpg" are mostly pages about a file, but "/blob/13/report.pdf" can
    /// just as well be one. "Haydn: The Creation.mp3" certainly is, because no wiki has a space there.
    static func guess(_ url: URL) -> Guess {
        let ext = url.pathExtension.lowercased()
        if pages.contains(ext) || url.hasDirectoryPath { return .page }
        if Links.isAboutFile(url), url.path.contains("/blob/") || url.lastPathComponent.range(of: #":[\s_+]"#, options: .regularExpression) == nil { return .about }
        return ext == "js" || !parts.contains(ext) && ContentFinder.kind(of: url) == nil ? .either : .file
    }

    /// Extensions that lead to another page rather than to a file.
    static let pages: Set<String> = ["", "html", "htm", "xhtml", "shtml", "php", "php3", "php5", "asp", "aspx", "jsp", "jspx", "cgi", "cfm", "do", "action"]
    /// What pages are made of. Nobody wants these in a list of downloads.
    private static let parts: Set<String> = ["css", "js", "mjs", "json", "map", "woff", "woff2", "ttf", "eot", "rss", "atom"]
}

/// What addresses like "Node.js", "File:Cat.jpg" and "/blob/13/report.pdf" have turned out to lead to at one website. Others of that kind lead to the same.
struct Lookalikes {
    private var pages: [String: Int] = [:]

    /// "js", "File:jpg" or "/blob/pdf".
    private static func kind(_ url: URL) -> String {
        let name = url.lastPathComponent, start = url.path.contains("/blob/") ? "/blob/" : name.contains(":") ? String(name.prefix { $0 != ":" }) + ":" : ""
        return start + url.pathExtension.lowercased() + (url.query == nil ? "" : "?")
    }

    mutating func note(_ url: URL, isPage: Bool) { pages[Self.kind(url), default: 0] += isPage ? 1 : -1_000_000 }
    /// One of them was a file.
    func isFile(_ url: URL) -> Bool { pages[Self.kind(url)] ?? 0 < 0 }
    /// Several were pages, and none was a file.
    func isPage(_ url: URL) -> Bool { pages[Self.kind(url)] ?? 0 > 2 }
}

/// Reads a website page by page and lists the files it links to.
public final class SiteGrabber: @unchecked Sendable {
    public struct Found: Identifiable, Equatable, Sendable {
        public var id: Int
        public var url: URL
        public var page: URL
        public var text: String?
        public var name: String
        /// Unknown until the server has been asked.
        public var size: Int64?
        /// There is only a web page at this address, whatever the name promises. Take it off the list, unless a link service can get the file behind it.
        public var isPage = false
    }

    public struct Progress: Equatable, Sendable {
        public var pagesRead = 0
        public var pagesKnown = 1
        public var isDone = false
        /// There was more, but this is as far as the plan goes.
        public var hitLimit = false
        public var title: String?
        /// Why nothing at all could be read.
        public var problem: String?
        public init() {}
    }

    private let plan: GrabPlan
    private let spec: RequestSpec
    private let session: URLSession
    private var task: Task<Void, Never>?
    private let lock = NSLock()

    // Guarded by `lock`.
    private var progress = Progress()
    private var found: [Found] = []
    private var changed = Set<Int>()

    /// - Parameter spec: who to be: the browser's cookies, for sites that need a login.
    public init(plan: GrabPlan, spec: RequestSpec? = nil, proxy: ProxySettings? = nil) {
        self.plan = plan
        self.spec = spec ?? RequestSpec(url: plan.start)
        let jar = URLSessionConfiguration.ephemeral.httpCookieStorage
        self.spec.fill(jar)
        // Enough to be quick, but few enough not to be a nuisance to a small server.
        session = URLSession(configuration: .download(jar: jar, proxy: proxy, perHost: 6), delegate: SessionGuard(self.spec), delegateQueue: nil)
    }

    deinit { task?.cancel(); session.invalidateAndCancel() }

    public func start() {
        guard task == nil else { return }
        task = Task { [weak self] in await self?.run() }
    }
    public func stop() {
        task?.cancel()
        lock.withLock { progress.isDone = true }
    }

    /// What is new since the last call. Files whose size has become known are reported again.
    public func news() -> (Progress, [Found]) {
        lock.withLock {
            defer { changed = [] }
            return (progress, changed.sorted().map { found[$0] })
        }
    }

    // MARK: - Reading

    private struct Stop: Sendable { var url: URL; var from: URL?; var depth: Int; var text: String?; var isUnsure = false }
    private struct Read: Sendable { var stop: Stop; var page: PageScan.Page?; var address: URL; var file: ResourceInfo?; var problem: DownloadError? }

    private func run() async {
        var plan = plan
        var waiting = [Stop(url: plan.start, from: nil, depth: 0, text: nil)], next = 0
        var known: Set<URL> = [plan.start], files = Set<URL>()
        /// What it turned out to be where the address doesn't say it.
        var seen = Lookalikes()
        var read = 0, skipped = 0

        func list(_ url: URL, on page: URL, text: String?) {
            let name = FileNaming.name(disposition: nil, url: url, mime: nil)
            if files.insert(url).inserted, plan.wants(name) { add(url, on: page, text: text, name: name, size: nil) }
        }

        await withTaskGroup(of: Read?.self) { group in
            var active = 0
            while !Task.isCancelled {
                while active < 6, next < waiting.count, read + active < plan.mostPages {
                    let stop = waiting[next]
                    next += 1
                    if stop.isUnsure, seen.isFile(stop.url) { skipped += 1; list(stop.url, on: stop.from ?? plan.start, text: stop.text); continue }
                    active += 1
                    group.addTask { [weak self, plan] in await self?.read(stop, plan) }
                }
                guard active > 0, let result = await group.next() else { break }
                active -= 1
                guard let r = result else { continue }
                read += 1
                // Only the first page decides where the website is. A later one can lead anywhere.
                if r.stop.from == nil { plan.arrival = r.address; known.insert(r.address) }

                // If it didn't look like a file, but that is what came back, nobody has to ask about others of that kind.
                if r.stop.isUnsure, r.page != nil || r.file != nil { seen.note(r.stop.url, isPage: r.page != nil) }
                if let file = r.file {
                    if files.insert(r.stop.url).inserted, plan.wants(file.suggestedName) { add(r.stop.url, on: r.stop.from ?? plan.start, text: r.stop.text, name: file.suggestedName, size: file.total) }
                } else if r.stop.isUnsure, let problem = r.problem, ![.http(404), .http(410)].contains(problem) { list(r.stop.url, on: r.stop.from ?? plan.start, text: r.stop.text) }
                for reference in r.page?.references ?? [] {
                    let url = reference.url, isLink = [.link, .frame].contains(reference.kind), ext = url.pathExtension.lowercased()
                    let depth = r.stop.depth + (reference.kind == .link ? 1 : 0), mayVisit = depth <= plan.depth && plan.mayRead(url)
                    // "film.7z.001" and "john.smith" can be either. Where there is no going there to find out, they are taken for files.
                    let guess = isLink ? GrabPlan.guess(url) : .file, isPage = guess == .page || isLink && mayVisit && GrabPlan.isPage(url)
                    let isUnsure = (guess == .about || guess == .either && !plan.types.contains(ext)) && !isPage && mayVisit && !seen.isFile(url) && !Self.isRisky(url, asPage: guess == .either)
                    if isPage || isUnsure {
                        guard mayVisit, !Self.isRisky(url), known.insert(url).inserted else { continue }
                        waiting.append(Stop(url: url, from: r.address, depth: depth, text: reference.text, isUnsure: isUnsure))
                    } else if !reference.isMinor, reference.instead == nil, ![.style, .script].contains(reference.kind), guess == .file || !seen.isPage(url), plan.filesFromElsewhere || plan.mayRead(url) { list(url, on: r.address, text: reference.text) }
                }
                lock.withLock {
                    progress.pagesRead = read
                    progress.pagesKnown = min(waiting.count - skipped, plan.mostPages)
                    progress.hitLimit = waiting.count - skipped > plan.mostPages
                    if r.stop.from == nil { progress.title = r.page?.title; progress.problem = r.problem?.message }
                }
            }
            group.cancelAll()
        }
        // There was no time to find out about these.
        for stop in waiting[next...] where stop.isUnsure && !seen.isPage(stop.url) { list(stop.url, on: stop.from ?? plan.start, text: stop.text) }
        if !Task.isCancelled { await measure() }
        lock.withLock { progress.isDone = true }
    }

    private func add(_ url: URL, on page: URL, text: String?, name: String, size: Int64?) {
        lock.withLock {
            changed.insert(found.count)
            found.append(Found(id: found.count, url: url, page: page, text: text, name: name, size: size))
        }
    }

    private func read(_ stop: Stop, _ plan: GrabPlan) async -> Read? {
        var request = spec.urlRequest(to: stop.url)
        request.timeoutInterval = 12
        request.setValue("text/html,application/xhtml+xml,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(stop.from.flatMap { RequestSpec.referrer(from: $0, to: stop.url) }, forHTTPHeaderField: "Referer")
        // Someone is waiting to hear whether the first page can be reached at all.
        let attempts = stop.from == nil ? 2 : 3
        for attempt in 0..<attempts {
            if attempt > 0 { try? await Task.sleep(for: .seconds(Double(attempt))) }
            if Task.isCancelled { return nil }
            do {
                let (body, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse else { return nil }
                let address = http.url ?? stop.url
                guard (200..<300).contains(http.statusCode) else {
                    body.task.cancel()
                    if http.statusCode >= 500 || http.statusCode == 429, attempt < attempts - 1 { continue }
                    return Read(stop: stop, address: address, problem: .http(http.statusCode))
                }
                let type = http.value(forHTTPHeaderField: "Content-Type")
                let info = ResourceInfo(http)
                guard info.dispositionName == nil, type?.lowercased().contains("html") ?? !stop.isUnsure else {
                    body.task.cancel()
                    var file = info
                    file.total = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
                    return Read(stop: stop, address: address, file: file)
                }
                // A link that stays on the site can still lead away from it.
                guard stop.from == nil || plan.mayRead(address) else { body.task.cancel(); return Read(stop: stop, address: address) }
                var data = Data()
                for try await byte in body { data.append(byte); if data.count >= 8 << 20 { break } }
                return Read(stop: stop, page: PageScan.html(PageScan.text(of: data, contentType: type), at: address), address: address)
            } catch {
                if Task.isCancelled { return nil }
                if attempt == attempts - 1 { return Read(stop: stop, address: stop.url, problem: DownloadError(error)) }
            }
        }
        return nil
    }

    /// With the user's cookies, following a link like these could do something they would regret. Only meant for
    /// links: what a page shows by itself, the browser has fetched already, whatever it is called.
    /// - Parameters:
    ///   - inDoubt: nothing speaks for asking either, so "/files/clear" is enough to leave it. Usually, it could also
    ///     be a page about that.
    ///   - asPage: nobody knows what it is, and it is to be read like a page. So "Logout.jspa" and "12.delete" aren't taken for files.
    static func isRisky(_ url: URL, inDoubt: Bool = false, asPage: Bool = false) -> Bool {
        let steps = url.path.split(separator: "/").map(String.init)
        for (i, step) in steps.enumerated() {
            let ext = (step as NSString).pathExtension.lowercased(), isProgram = !ext.isEmpty && (GrabPlan.pages.contains(ext) || programs.contains(ext)), isLast = i == steps.count - 1
            // "delete.pdf" is a file that is called that.
            let isFile = isLast && !ext.isEmpty && !isProgram && !ext.allSatisfy(\.isNumber)
            if isFile, !asPage { continue }
            let name = isProgram ? (step as NSString).deletingPathExtension : step, words = words(in: name)
            guard let first = words.first else { continue }
            // "how-to-delete-old-photos" is about it, while "delete-photo" does it.
            if isGrave(words.count <= 3 ? words : Array(words.prefix(2))) { return true }
            if isFile { continue }
            // The milder ones have to be all there is to it: "/video/12/vote", "/like/12", "markAllRead", but not "like-a-stone".
            func hasNumber(_ i: Int) -> Bool { steps.indices.contains(i) && steps[i].contains(where: \.isNumber) }
            guard isLast || i == steps.count - 2 && hasNumber(i + 1), words.count == 1 || !name.contains("-") && !name.contains(" ") else { continue }
            if isProgram && words.contains(where: ambiguous.contains) || mild.contains(first) && (inDoubt || isProgram || words.count > 1 || hasNumber(i - 1) || hasNumber(i + 1) || url.query != nil) { return true }
        }
        for item in URLComponents(url: url, resolvingAgainstBaseURL: true)?.queryItems?.prefix(100) ?? [] {
            let name = words(in: item.name), value = words(in: String((item.value ?? "").prefix(100)))
            if isGrave(name) || name.count == 1 && ["vote", "approve", "accept", "reject", "pay", "add", "qty", "quantity"].contains(name[0]) { return true }
            if let last = name.last, ["action", "act", "do", "op", "operation", "cmd", "command", "task", "method", "func", "function"].contains(last), isGrave(value) || value.contains(where: { mild.contains($0) || ambiguous.contains($0) }) { return true }
        }
        return false
    }

    /// "removeFromShare", "remove_from_share" → "remove", "from", "share"
    static func words(in name: String) -> [String] {
        var words: [String] = [], word = "", wasSmall = false
        for c in name.prefix(300) {
            if !c.isLetter && !c.isNumber || c.isUppercase && wasSmall { if !word.isEmpty { words.append(word.lowercased()) }; word = "" }
            if c.isLetter || c.isNumber { word.append(c) }
            wasSmall = c.isLowercase || c.isNumber
        }
        return word.isEmpty ? words : words + [word.lowercased()]
    }

    private static func isGrave(_ words: [String]) -> Bool {
        words.contains(where: grave.contains) || zip(words, words.dropFirst()).contains { ["log", "sign"].contains($0) && ["out", "off"].contains($1) || $0 == "add" && ["to", "cart", "basket"].contains($1) }
    }
    private static func list(_ s: String) -> Set<String> { Set(s.split(separator: " ").map(String.init)) }
    private static let programs = list("pl py rb cgi ashx axd fcgi dll")
    /// Takes something away, ends something or costs money.
    private static let grave = list("delete deleteall remove removeall destroy cancel unfollow unsubscribe unlike unfriend unlink unpublish logout logoff signout signoff deactivate block unblock uninstall buy buynow checkout addtocart")
    /// Changes something.
    private static let mild = list("trash erase wipe purge terminate revoke ban kick restart reboot shutdown purchase like dislike vote upvote downvote follow star unstar pin unpin favorite favourite unfavorite bookmark flag mark clear empty reset restore rename move update edit set confirm accept approve reject decline deny send resend submit publish pay subscribe join leave enable disable activate redeem claim invite merge lock unlock grant extend renew refresh toggle hide unhide mute unmute snooze dismiss finish heartbeat ping poll")
    /// As the name of a program, these do something. Otherwise they are as likely to be a place: "/share/12", "/order/12".
    private static let ambiguous = list("order share save post report comment reply rate register run start stop copy new create add insert book reserve")

    // MARK: - Sizes

    /// Asks for the sizes, a few at a time, once all pages have been read.
    private func measure() async {
        // One with "delete" in its address is listed, but not asked about.
        let list = lock.withLock { found.filter { $0.size == nil && !Self.isRisky($0.url, asPage: GrabPlan.guess($0.url) == .either) }.prefix(2000) }
        await withTaskGroup(of: Void.self) { group in
            for (n, f) in list.enumerated() {
                if n >= 8 { await group.next() }
                if Task.isCancelled { break }
                group.addTask { [weak self] in
                    guard let self else { return }
                    var request = spec.urlRequest(to: f.url, range: "bytes=0-0")
                    request.setValue(RequestSpec.referrer(from: f.page, to: f.url), forHTTPHeaderField: "Referer")
                    guard let info = try? await Probe.look(request, session, 15) else { return }
                    // Nothing that large is a page. Some servers only don't know what their files are.
                    let isPage = info.dispositionName == nil && info.mime?.lowercased().contains("html") == true && (info.total ?? 0) < 20 << 20
                    guard isPage || info.total != nil else { return }
                    lock.withLock {
                        if isPage { self.found[f.id].isPage = true } else { self.found[f.id].size = info.total }
                        _ = self.changed.insert(f.id)
                    }
                }
            }
        }
    }
}
