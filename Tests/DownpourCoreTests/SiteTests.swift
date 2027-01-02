import Network
import XCTest
@testable import DownpourCore

/// A small website, given as a list of pages. Records what was asked for.
final class PageServer: @unchecked Sendable {
    /// `wait` is how many seconds it takes to answer.
    struct Reply { var type = "text/html; charset=utf-8"; var body: Data; var headers: [String: String] = [:]; var status = 200; var length: Int?; var wait = 0.0 }
    private let listener: NWListener
    private let queue = DispatchQueue(label: "pages")
    private let replies: [String: Reply]
    private let lock = NSLock()
    private let login: String?
    /// Cookies without which a page isn't shown.
    private let needs: [String: String]
    /// How many requests it takes before it has time for them, not counting the first page.
    private var busyFor: Int
    /// What to answer instead, going by the address and by how many have asked before.
    var instead: ((_ path: String, _ before: Int) -> Reply?)? { get { lock.withLock { other } } set { lock.withLock { other = newValue } } }
    private var other: ((String, Int) -> Reply?)?
    /// Whether nobody answers, going by how many have asked. Then the connection ends without a word.
    var isAway: ((_ asked: Int) -> Bool)? { get { lock.withLock { away } } set { lock.withLock { away = newValue } } }
    private var away: ((Int) -> Bool)?
    private var log: [String] = [], keys: [String] = [], pages: [String: String] = [:]
    var requests: [String] { lock.withLock { log } }
    /// The user names and passwords that were sent here.
    var logins: [String] { lock.withLock { keys } }
    /// What each request said about the page it came from.
    var referrers: [String: String] { lock.withLock { pages } }
    /// All that came with the requests for a page.
    var cookies: [String: [String]] { lock.withLock { jars } }
    private var jars: [String: [String]] = [:]
    var base: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")! }

    init(_ replies: [String: Reply], login: String? = nil, needs: [String: String] = [:], busyFor: Int = 0) throws {
        self.replies = replies
        self.needs = needs
        self.busyFor = busyFor
        self.login = login
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] c in c.start(queue: self!.queue); self?.read(c, Data()) }
        listener.start(queue: queue)
        ready.wait()
    }
    deinit { listener.cancel() }

    private func read(_ c: NWConnection, _ soFar: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, end, _ in
            guard let self, let data else { return c.cancel() }
            let all = soFar + data
            guard let stop = all.range(of: Data("\r\n\r\n".utf8)) else { return end ? c.cancel() : self.read(c, all) }
            let head = String(decoding: all[..<stop.lowerBound], as: UTF8.self), path = String(head.split(separator: " ")[1])
            func header(_ name: String) -> String? { head.split(separator: "\r\n").first { $0.lowercased().hasPrefix(name + ":") }.map { $0.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces) } }
            let key = header("authorization").flatMap { Data(base64Encoded: String($0.dropFirst(6))) }.map { String(decoding: $0, as: UTF8.self) }
            self.lock.withLock { self.log.append(path); if let key { self.keys.append(key) }; self.pages[path] = header("referer") ?? ""; self.jars[path, default: []].append(header("cookie") ?? "") }
            if self.isAway?(self.requests.count) == true { return c.cancel() }
            var r = self.replies[path] ?? Reply(body: Data("gone".utf8), status: 404)
            if let need = self.needs[path], header("cookie")?.contains(need) != true { r = Reply(body: Data("no".utf8), status: 403) }
            if let other = self.instead?(path, self.requests.count - 1) { r = other }
            if self.busyFor > 0, path != "/" { self.busyFor -= 1; r = Reply(body: Data(), headers: ["Retry-After": "1"], status: 429) }
            if let login = self.login, key != login { r = Reply(body: Data("who are you".utf8), headers: ["WWW-Authenticate": "Basic realm=\"x\""], status: 401) }
            var body = r.body, extra = "", status = r.status
            if status == 200, let m = head.range(of: #"bytes=\d+-\d*"#, options: .regularExpression) {
                let p = head[m].dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
                let a = Int(p[0])!, b = min(r.body.count - 1, Int(p[1]) ?? .max)
                body = r.body.subdata(in: a..<b + 1); status = 206; extra = "Content-Range: bytes \(a)-\(b)/\(r.body.count)\r\n"
            }
            for (k, v) in r.headers { extra += "\(k): \(v)\r\n" }
            let header = "HTTP/1.1 \(status) X\r\nContent-Type: \(r.type)\r\nContent-Length: \(r.length ?? body.count)\r\n\(extra)\r\n"
            let answer = Data(header.utf8) + body, send = { @Sendable in c.send(content: answer, completion: .contentProcessed { _ in self.read(c, Data()) }) }
            if r.wait > 0 { self.queue.asyncAfter(deadline: .now() + r.wait, execute: send) } else { send() }
        }
    }
}
private func html(_ s: String) -> PageServer.Reply { .init(body: Data(s.utf8)) }
private func file(_ size: Int, _ type: String = "application/octet-stream", _ headers: [String: String] = [:]) -> PageServer.Reply { .init(type: type, body: Data(repeating: 7, count: size), headers: headers) }

final class SiteTests: XCTestCase {
    private let here = URL(string: "https://example.com/gallery/index.html")!

    func testFindsAddressesInPages() {
        let page = PageScan.html("""
        <!doctype html><html><head><title> Holiday &amp; more
          photos </title><!-- <a href="/commented-out.zip"> -->
        <link rel=stylesheet href=main.css><style>body { background: url("bg (1).png") } /* url(no.png) */</style></head>
        <body><A HREF='/files/one.zip'><b>First</b> file</A><a href="two.pdf?a=1&amp;b=2#page=3">Two</a>
        <img src=tiny.jpg srcset="small.jpg 480w, big,comma.jpg 1200w" alt="A cat"><img src=blank.gif data-src="real one.jpg">
        <video poster=p.jpg><source src="//cdn.example.net/film.mp4"></video><div style="background-image:url('tile.png')"></div>
        <a href="javascript:void(0)">x</a><a href="mailto:a@b.c">m</a><a href="#top">t</a><iframe src="/frame.html"></iframe>
        <script>var v = {"url":"https:\\/\\/media.example.net\\/clips\\/a.mp4","x":"</a>"}; document.write('<a href="fake.zip">')</script>
        """, at: here)
        XCTAssertEqual(page.title, "Holiday & more photos")
        func urls(_ kind: PageScan.Kind) -> [String] { page.references.filter { $0.kind == kind }.map(\.url.absoluteString) }
        XCTAssertEqual(urls(.link), ["https://example.com/files/one.zip", "https://example.com/gallery/two.pdf?a=1&b=2"])
        XCTAssertEqual(page.references.first { $0.kind == .link }?.text, "First file")
        XCTAssertEqual(urls(.frame), ["https://example.com/frame.html"])
        XCTAssertEqual(urls(.media), ["https://cdn.example.net/film.mp4"])
        XCTAssertEqual(urls(.style), ["https://example.com/gallery/main.css"])
        XCTAssertEqual(urls(.other), ["https://media.example.net/clips/a.mp4"])
        let best = page.references.filter { $0.kind == .picture && $0.instead == nil }.map(\.url.lastPathComponent)
        XCTAssertEqual(best, ["bg (1).png", "big,comma.jpg", "real one.jpg", "p.jpg", "tile.png"])
        XCTAssertEqual(page.references.first { $0.url.lastPathComponent == "tiny.jpg" }?.instead?.lastPathComponent, "big,comma.jpg")
        XCTAssertFalse(page.references.contains { $0.url.absoluteString.contains("commented") || $0.url.absoluteString.contains("fake") || $0.url.absoluteString.contains("no.png") })
    }

    func testSurvivesBrokenPages() {
        for s in ["<", "<a", "<a href", "<a href=", "<a href='x", "<!--", "<script>", "</", "<img srcset=',,, ,'>", "<a href=\"&#x110000;&#;&bogus;\">", "<style>url(", "<style>@import", "<title>", "\u{0}<a href=b>"] { _ = PageScan.html(s, at: here) }
        let base = PageScan.html("<base href='https://other.example/x/'><a href=y.zip>y</a>", at: here)
        XCTAssertEqual(base.references.map(\.url.absoluteString), ["https://other.example/x/y.zip"])
        let latin = PageScan.text(of: Data([0x63, 0x61, 0x66, 0xE9]), contentType: "text/html; charset=ISO-8859-1")
        XCTAssertEqual(latin, "café")
    }

    /// Pages give the name of an old character set, and use what Windows has added to it. That is how browsers read them.
    func testOldCharacterSets() throws {
        func text(_ bytes: [UInt8], _ set: String) -> String { PageScan.text(of: Data(bytes), contentType: "text/html; charset=" + set) }
        for (name, set, words) in [("Shift_JIS", CFStringEncodings.dosJapanese, "会社案内 ㈱山田 ① Ⅱ ㎡ № 髙 /~name/ \\"), ("gb2312", .GB_18030_2000, "中文 囧喆堃镕體 € —"), ("Big5", .big5_HKSCS_1999, "中文 碁銹裏恒粧嫺 ①"), ("EUC-KR", .dosKorean, "한국 똠뷁펲 \\"), ("iso-8859-9", .windowsLatin5, "“ığş” €")] {
            let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(set.rawValue)))
            XCTAssertEqual(PageScan.text(of: try XCTUnwrap(words.data(using: encoding)), contentType: "text/html; charset=" + name), words)
            let page = "<html><head><script charset=\"utf-8\" src=a.js></script><meta http-equiv=Content-Type content=\"text/html; charset=\(name)\"><title>" + words
            XCTAssertEqual(PageScan.text(of: try XCTUnwrap(page.data(using: encoding)), contentType: "text/html"), page)
        }
        XCTAssertEqual(text([0xB2, 0xF1, 0xAD, 0xEA, 0x20, 0xAD, 0xA1, 0xA1, 0xC1, 0x8E, 0xB1, 0x7E, 0xFC, 0xE2], "EUC-JP"), "会㈱ ①～ｱ~髙")
        XCTAssertEqual(text([0x93, 0xE9, 0x94, 0x20, 0x80], "us-ascii"), "“é” €")

        // Half a character, where a title has been cut short, costs only itself, and so does one that nobody knows.
        XCTAssertEqual(text([0xD6, 0xD0, 0xD6, 0x3C, 0x2F, 0x61, 0x3E, 0xD6, 0xD0, 0xD6], "gb2312"), "中\u{FFFD}</a>中\u{FFFD}")
        XCTAssertEqual(text([0xD6, 0xD0, 0xFF, 0xD6, 0xD0], "gb2312"), "中\u{FFFD}中")
        XCTAssertEqual(text([0xB0, 0xA1, 0xA2, 0xE6, 0xB0, 0xA1, 0xB0, 0xA1, 0x20, 0x65, 0x6E, 0x64], "euc-kr"), "가\u{FFFD}가가 end")
        XCTAssertEqual(text([0xB2, 0xF1, 0x8F, 0xB0, 0xA1, 0xB2, 0xF1, 0xB2], "euc-jp"), "会\u{FFFD}会\u{FFFD}")
        XCTAssertEqual(text([0x93, 0x63, 0x81, 0xE9, 0x94, 0x80], "iso-8859-1"), "“c\u{FFFD}é”€")

        // What is really UTF-8 stays that, whatever the page says.
        for name in ["gb2312", "euc-jp", "big5", "euc-kr", "us-ascii", "utf8", "nonsense"] { XCTAssertEqual(text(Array("Grüße, 日本語のページ".utf8), name), "Grüße, 日本語のページ", name) }
        XCTAssertEqual(text(Array("Grüße \u{FFFD}".utf8.dropLast()) + Array(" 日本".utf8), "utf8"), "Grüße \u{FFFD} 日本")
        XCTAssertEqual(PageScan.text(of: try XCTUnwrap("<title>Größe</title>".data(using: .utf16)), contentType: "text/html"), "<title>Größe</title>")
        XCTAssertEqual(PageScan.text(of: Data("<meta charset=unicode><title>Größe</title>".utf8), contentType: "text/html"), "<meta charset=unicode><title>Größe</title>")
    }

    func testHowFarItGoes() {
        var plan = GrabPlan(start: URL(string: "https://www.example.co.uk/photos/2026/index.html")!)
        func may(_ s: String) -> Bool { plan.mayRead(URL(string: s)!) }
        plan.reach = .folder
        XCTAssertTrue(may("https://www.example.co.uk/photos/2026/may/") && !may("https://www.example.co.uk/photos/") && !may("https://www.example.co.uk/photos/20267/"))
        XCTAssertTrue(may("https://www.example.co.uk/photos/2026/%93%FA.html") && !may("https://www.example.co.uk/%93%FA.html"))
        plan.start = URL(string: "https://www.example.co.uk/photos/2026/")!
        XCTAssertTrue(may("https://www.example.co.uk/photos/2026/may.html") && !may("https://www.example.co.uk/photos/other.html"))
        func page(_ s: String) -> Bool { GrabPlan.isPage(URL(string: "https://x.com/" + s)!) }
        XCTAssertTrue(page("24.04/") && page("releases/v1.2.3") && page("a.html") && page("about") && page("x.7z/"))
        XCTAssertFalse(page("a.7z") || page("song.mp3") || page("disk.iso"))
        func guess(_ s: String) -> GrabPlan.Guess { GrabPlan.guess(URL(string: "https://x.com/" + s)!) }
        for s in ["about", "24.04/", "a.html", "show.php?x=1", "a.7z/"] { XCTAssertEqual(guess(s), .page, s) }
        for s in ["wiki/File:Cat.jpg", "wiki/Datei:Katze.jpg", "a/b/blob/main/film.mp4", "resource/blob/13/report.pdf"] { XCTAssertEqual(guess(s), .about, s) }
        for s in ["wiki/Node.js", "wiki/Mr._Robot", "users/john.smith", "site/example.com", "releases/v1.2.3", "table.sas7bdat"] { XCTAssertEqual(guess(s), .either, s) }
        for s in ["a.7z", "film.7z.001", "song.mp3", "main.css", "feed.rss", "12:30.jpg", "Haydn:%20The%20Creation.mp3"] { XCTAssertEqual(guess(s), .file, s) }
        plan.reach = .site
        XCTAssertTrue(may("https://example.co.uk/x") && !may("https://files.example.co.uk/x") && !may("https://other.co.uk/"))
        plan.reach = .domain
        XCTAssertTrue(may("https://files.example.co.uk/x") && !may("https://other.co.uk/") && !may("https://notexample.co.uk/"))
        for s in ["/logout", "/users/sign_out", "/post?action=delete&id=3", "/cart/checkout", "/item/3/remove"] { XCTAssertTrue(SiteGrabber.isRisky(URL(string: "https://x.com" + s)!), s) }
        for s in ["/downloads/undeleted-scenes", "/blog/signs-of-life", "/removed-items-faq", "/blocks/lego"] { XCTAssertFalse(SiteGrabber.isRisky(URL(string: "https://x.com" + s)!), s) }
        for s in ["/secure/Logout.jspa", "/posts/12.delete", "/DeleteIssue!default.jspa"] { XCTAssertTrue(SiteGrabber.isRisky(URL(string: "https://x.com" + s)!, asPage: true), s) }
        for s in ["/wiki/Node.js", "/users/mark.smith", "/wiki/How_to_delete_old_photos_in_Node.js"] { XCTAssertFalse(SiteGrabber.isRisky(URL(string: "https://x.com" + s)!, asPage: true), s) }
    }

    /// Notices for how long the Mac itself stands still, which is nobody's fault. It looks at the clock in a task, as the app does, and on a queue, as the server does.
    private final class Standstill: @unchecked Sendable {
        private let lock = NSLock(), timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "standstill"))
        private var seen = [monotonicNow(), monotonicNow()], most = 0.0, task: Task<Void, Never>?
        /// The longest time in which one of them didn't get to look, in seconds.
        var longest: Double { lock.withLock { seen.reduce(most) { max($0, monotonicNow() - $1) } } }

        init() {
            timer.schedule(deadline: .now(), repeating: .milliseconds(50))
            timer.setEventHandler { [weak self] in self?.look(0) }
            timer.resume()
            task = Task { [weak self] in while !Task.isCancelled { self?.look(1); try? await Task.sleep(for: .milliseconds(50)) } }
        }
        deinit { timer.cancel(); task?.cancel() }

        private func look(_ i: Int) { lock.withLock { let now = monotonicNow(); most = max(most, now - seen[i]); seen[i] = now } }
    }

    /// - Parameter patience: for how long the website may be away. Then it is only asked once, because it doesn't matter how long anything takes.
    private func grab(_ plan: GrabPlan, patience: Double? = nil) async throws -> (SiteGrabber.Progress, [SiteGrabber.Found]) {
        var tries = 0
        again: while true {
            let g = SiteGrabber(plan: plan, patience: patience ?? 60), still = Standstill()
            tries += 1
            g.start()
            var all: [Int: SiteGrabber.Found] = [:]
            for _ in 0..<3000 {
                let (p, news) = g.news()
                news.forEach { all[$0.id] = $0 }
                // Nobody waits longer than 12 seconds for a server here. If the Mac has used up much of that, this says nothing.
                if p.isDone { if patience == nil, tries < 3, still.longest > 4 { continue again }; return (p, all.values.sorted { $0.id < $1.id }) }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("never finished")
            return (g.news().0, [])
        }
    }

    func testGrabbingASite() async throws {
        let site = try PageServer([
            "/": html("<title>Home</title><a href=/a.html>A</a><a href=/logout>bye</a><a href=/get/7>Manual</a><img src=/logo.png><a href=/one.zip>One</a>"),
            "/a.html": html("<a href=/b.html>B</a><a href=/>home</a><a href=two.zip>Two</a><a href=/one.zip>again</a>"),
            "/b.html": html("<a href=/three.zip>Three</a><a href=/c.html>C</a>"), "/c.html": html("<a href=/four.zip>Four</a>"),
            "/get/7": file(900, "application/pdf", ["Content-Disposition": "attachment; filename=\"manual.pdf\""]),
            "/logo.png": file(50, "image/png"), "/one.zip": file(1000), "/two.zip": file(2000), "/three.zip": file(3000),
        ])
        var plan = GrabPlan(start: site.base.appendingPathComponent("/"))
        plan.depth = 1
        var (progress, found) = try await grab(plan)
        XCTAssertEqual(progress.title, "Home")
        XCTAssertEqual(Set(found.map(\.name)), ["logo.png", "one.zip", "manual.pdf", "two.zip"])
        XCTAssertEqual(found.first { $0.name == "two.zip" }?.size, 2000)
        XCTAssertEqual(found.first { $0.name == "manual.pdf" }?.text, "Manual")
        XCTAssertFalse(site.requests.contains("/logout"), "logged the user out")

        plan.depth = 3
        plan.types = ["zip"]
        (progress, found) = try await grab(plan)
        XCTAssertEqual(Set(found.map(\.name)), ["one.zip", "two.zip", "three.zip", "four.zip"])
        XCTAssertNil(found.first { $0.name == "four.zip" }?.size, "that file doesn't exist")

        plan.mostPages = 2
        (progress, found) = try await grab(plan)
        XCTAssertTrue(progress.hitLimit)
        let (none, _) = try await grab(GrabPlan(start: site.base.appendingPathComponent("nothing-here")))
        XCTAssertEqual(none.problem, DownloadError.http(404).message)
    }

    func testSavingASiteToReadOffline() async throws {
        let site = try PageServer([
            "/": html("<!doctype html><html><head><base href='/'><title>Home</title><link rel=stylesheet href=block-library/style.css><link rel=stylesheet href=s/main.css integrity=\"sha384-x\" crossorigin=anonymous></head><body><a href=about?x=1&amp;y=2>About</a> <a href=https://elsewhere.example/>Out</a> <a href=/missing.html>Missing</a><img src=t.gif srcset='s.png 1x, b.png 2x'><script src=app.js crossorigin></script>"),
            "/block-library/style.css": .init(type: "text/css", body: Data("i{}".utf8)), "/about?x=1&y=2": html("<a href='/'>Home</a><img src='s/../b.png'>Größe"),
            "/s/main.css": .init(type: "text/css", body: Data("@import 'more.css'; body{background:url(../bg.png)}".utf8)), "/s/more.css": .init(type: "text/css", body: Data("p{color:red}".utf8)),
            "/b.png": file(2000, "image/png"), "/bg.png": file(300, "image/png"), "/app.js": .init(type: "text/javascript", body: Data("1".utf8)),
        ])
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: work) }
        let start = site.base.appendingPathComponent("/")
        let job = SiteCopy(spec: RequestSpec(url: start), plan: GrabPlan(start: start), work: work, options: .init(), limiters: [])
        let done = expectation(description: "done")
        nonisolated(unsafe) var result: URL?
        job.onEvent = { if case .finished(let u) = $0 { result = u; done.fulfill() } else if case .failed(let e) = $0 { XCTFail("\(e)"); done.fulfill() } }
        job.start()
        await fulfillment(of: [done], timeout: 20)
        let root = try XCTUnwrap(result), host = root.appendingPathComponent("127.0.0.1")
        let home = try String(contentsOf: host.appendingPathComponent("index.html"), encoding: .utf8)
        let about = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: host.path).first { $0.hasPrefix("about-") && $0.hasSuffix(".html") })
        XCTAssertTrue(home.contains("href=\(about)>About"), home)
        XCTAssertTrue(home.contains("href=https://elsewhere.example/>"), home)
        XCTAssertTrue(home.contains("href=\(site.base.absoluteString)/missing.html>"), "links to what wasn't saved should lead to the web: " + home)
        XCTAssertTrue(home.contains("src=b.png srcset='b.png 1x, b.png 2x'"), home)
        XCTAssertFalse(home.contains("integrity") || home.contains("crossorigin") || home.contains("base href='/'"), home)
        let other = try String(contentsOf: host.appendingPathComponent(about), encoding: .utf8)
        XCTAssertTrue(other.contains("<a href='index.html'>") && other.contains("Größe"), other)
        XCTAssertEqual(try String(contentsOf: host.appendingPathComponent("s/main.css"), encoding: .utf8), "@import 'more.css'; body{background:url(../bg.png)}")
        XCTAssertTrue(try String(contentsOf: root.appendingPathComponent("index.html"), encoding: .utf8).contains("127.0.0.1/index.html"))
        XCTAssertTrue(site.requests.contains("/block-library/style.css"), "a harmless style sheet with an unlucky name")
        XCTAssertFalse(site.requests.contains("/s.png") || site.requests.contains("/t.gif"), "fetched smaller versions too")

        // Interrupted while the links were being changed, and started again: they must come out the same.
        let asked = site.requests.count, second = SiteCopy(spec: RequestSpec(url: start), plan: GrabPlan(start: start), work: work, options: .init(), limiters: [])
        let twice = expectation(description: "again")
        second.onEvent = { if case .finished = $0 { twice.fulfill() } }
        second.start()
        await fulfillment(of: [twice], timeout: 20)
        XCTAssertEqual(try String(contentsOf: host.appendingPathComponent("index.html"), encoding: .utf8), home)
        XCTAssertEqual(site.requests.count, asked, "nothing had to be fetched again")
    }

    private func workFolder() -> URL {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: work) }
        return work
    }

    /// Saves a site, and says how that ended.
    private func save(_ plan: GrabPlan, in work: URL, patience: Double = 30) async -> (site: URL?, error: DownloadError?, job: SiteCopy) {
        var options = EngineOptions()
        (options.patience, options.stallTimeout) = (patience, 60)
        let job = SiteCopy(spec: RequestSpec(url: plan.start), plan: plan, work: work, options: options, limiters: [])
        do { return (try await job.run(), nil, job) } catch { return (nil, DownloadError(error), job) }
    }

    /// What comes of a copy that is under way. It gets so much time that only something that never ends can use it up.
    private func result(of saving: Task<URL, Error>) async throws -> URL {
        let end = Task { try await Task.sleep(for: .seconds(180)); saving.cancel() }
        defer { end.cancel() }
        return try await saving.value
    }

    /// Where the pages of a copy lead to in the copy itself, although nothing is there.
    private func deadEnds(in site: URL) throws -> [String] {
        let home = URL(string: "https://copy.invalid/")!
        return try FileManager.default.subpathsOfDirectory(atPath: site.path).filter { $0.hasSuffix(".html") }.flatMap { page in
            PageScan.html(try String(contentsOf: site.appendingPathComponent(page), encoding: .utf8), at: home.appendingPathComponent(page)).references.map(\.url).filter { url in
                var isFolder: ObjCBool = false
                return url.host == home.host && !(FileManager.default.fileExists(atPath: site.path + url.path, isDirectory: &isFolder) && !isFolder.boolValue)
            }.map { page + " → " + $0.path }
        }
    }

    /// Writes down what an earlier version of the app has left behind: what it has noted about each address, and the pages as they came.
    private func leave(_ items: [(url: URL, from: URL, kind: String, saved: String?)], in work: URL, pages: [String: String], files: [String] = []) throws {
        func write(_ data: Data, _ path: String) throws {
            let file = work.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        for (path, text) in pages { try write(Data(text.utf8), "originals/" + path) }
        for path in files { try write(Data(repeating: 7, count: 500), "site/" + path) }
        let notes = items.map { i in "{\"url\":\"\(i.url)\",\"kind\":\"\(i.kind)\",\"depth\":0,\"from\":\"\(i.from)\",\"size\":9,\"isDone\":\(i.saved != nil)" + (i.saved.map { ",\"path\":\"\($0)\"" } ?? "") + "}" }
        try write(Data("[\(notes.joined(separator: ","))]".utf8), "site.json")
    }

    /// On some sites, "/docs/report.pdf" is a file and "/docs/report.pdf/view" the page about it. On a disk, only one of them can have the name.
    func testAFileWithPagesBelowIt() async throws {
        let home = "<a href=/docs/report.pdf/view>Report</a><img src=/photo.jpg/images/small.jpeg><a href=/photo.jpg>Photo</a><a href=/docs/report.pdf>PDF</a><a href=/docs/a/b>B</a>"
        let site = try PageServer([
            "/": html(home), "/docs/report.pdf/view": html("<a href=/docs/report.pdf>PDF</a><a href=/>Home</a><a href=/docs/report.pdf/more>More</a>"), "/docs/report.pdf/more": html("More"), "/docs/a/b": html("B"),
            "/docs/report.pdf": file(500, "application/pdf"), "/photo.jpg": file(900, "image/jpeg"), "/photo.jpg/images/small.jpeg": file(90, "image/jpeg"),
        ])
        var plan = GrabPlan(start: site.base.appendingPathComponent("/"))
        plan.depth = 2
        let (first, error, _) = await save(plan, in: workFolder())
        XCTAssertNil(error)
        let copy = try XCTUnwrap(first)
        XCTAssertEqual(try deadEnds(in: copy), [])
        let sizes = try FileManager.default.subpathsOfDirectory(atPath: copy.path).filter { !$0.hasSuffix(".html") }.compactMap { try copy.appendingPathComponent($0).resourceValues(forKeys: [.fileSizeKey]).fileSize }
        XCTAssertEqual(sizes.sorted(), [90, 500, 900], "one of them has taken the place of another")
        XCTAssertEqual(try String(contentsOf: copy.appendingPathComponent("127.0.0.1/index.html"), encoding: .utf8).components(separatedBy: "http://").count, 1, "nothing leads to the web")

        // Everything had been fetched, and then it failed for good. And a file that nobody knows of is where the folder "a" should be.
        let work = workFolder(), asked = site.requests.count
        try leave([("/", "page", "/index.html"), ("/docs/report.pdf/view", "page", "/docs/report.pdf/view.html"), ("/docs/report.pdf", "other", "/docs/report.pdf"), ("/docs/a/b", "page", "/docs/a/b.html")].map { path, kind, saved in
            let url = URL(string: site.base.absoluteString + path)!
            return (url, url, kind, "127.0.0.1" + saved)
        }, in: work, pages: ["127.0.0.1/index.html": home, "127.0.0.1/docs/report.pdf/view.html": "old", "127.0.0.1/docs/a/b.html": "B"], files: ["127.0.0.1/docs/report.pdf", "127.0.0.1/docs/a"])
        plan.depth = 0
        let (second, trouble, _) = await save(plan, in: work)
        XCTAssertNil(trouble)
        XCTAssertEqual(try deadEnds(in: XCTUnwrap(second)), [])
        XCTAssertEqual(Array(site.requests.dropFirst(asked)), ["/docs/report.pdf/view"], "only what was in the way is fetched again")
        XCTAssertTrue(try String(contentsOf: XCTUnwrap(second).appendingPathComponent("127.0.0.1/index.html"), encoding: .utf8).contains("href=\(site.base)/docs/a/b>"))
    }

    /// An old address that leads on to where the website is now. Later pages can lead away as well, but nobody follows them there.
    func testAnAddressThatLeadsToAnotherSite() async throws {
        let site = try PageServer([
            "/": html("<title>New home</title><a href=/a>A</a><a href=/one.zip>One</a><a href=/away>Away</a>"), "/a": html("<a href=/b>B</a><a href=/two.zip>Two</a><a href=/>Home</a>"), "/b": html("<a href=/three.zip>Three</a>"),
            "/far": html("<a href=/farther>Farther</a>"), "/farther": html("Too far"), "/one.zip": file(1000), "/two.zip": file(2000), "/three.zip": file(3000),
        ])
        let port = try XCTUnwrap(site.base.port)
        site.instead = { path, _ in ["/old": "localhost", "/away": "[::1]"][path].map { .init(body: Data(), headers: ["Location": "http://\($0):\(port)\(path == "/old" ? "/" : "/far")"], status: 302) } }
        var plan = GrabPlan(start: site.base.appendingPathComponent("old"))
        plan.depth = 50
        let (progress, found) = try await grab(plan)
        XCTAssertEqual(progress.title, "New home")
        XCTAssertEqual(Set(found.map(\.name)), ["one.zip", "two.zip", "three.zip"])
        XCTAssertEqual(progress.pagesRead, 4, "the first page is read once, whatever its address")

        let (copy, error, _) = await save(plan, in: workFolder())
        XCTAssertNil(error)
        let pages = try FileManager.default.contentsOfDirectory(atPath: XCTUnwrap(copy).appendingPathComponent("localhost").path)
        XCTAssertEqual(pages.sorted(), ["a.html", "b.html", "index.html"])
        XCTAssertTrue(try String(contentsOf: XCTUnwrap(copy).appendingPathComponent("localhost/a.html"), encoding: .utf8).contains("<a href=index.html>"))
        XCTAssertFalse(site.requests.contains("/farther"))

        // The app was ended when only the first page was there.
        let work = workFolder(), new = URL(string: "http://localhost:\(port)/")!
        try leave([(plan.start, new, "page", "localhost/index.html"), (new.appendingPathComponent("a"), new, "page", nil)], in: work, pages: ["localhost/index.html": "<a href=/a>A</a>"])
        let (rest, trouble, _) = await save(plan, in: work)
        XCTAssertNil(trouble)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: XCTUnwrap(rest).appendingPathComponent("localhost").path).sorted(), ["a.html", "b.html", "index.html"])

        // "In this folder" means the folder that it leads to as well, but not all of a website whose front page is all that is left of it.
        plan = GrabPlan(start: URL(string: "https://old.example/docs/guide.html")!)
        plan.reach = .folder
        func may(_ s: String) -> Bool { plan.mayRead(URL(string: s)!) }
        plan.arrival = URL(string: "https://new.example/manual/en/index.html")!
        XCTAssertTrue(may("https://new.example/manual/en/a.html") && may("https://old.example/docs/a.html") && !may("https://new.example/manual/") && !may("https://old.example/manual/en/a.html"))
        plan.arrival = URL(string: "https://old.example/")!
        XCTAssertTrue(may("https://old.example/docs/a.html") && !may("https://old.example/about"))
    }

    /// Nothing more comes, and nobody says so. That is noticed, but not when it is only the speed limit that holds something back.
    func testSilenceOnAPage() async throws {
        // What there is of the film comes at once, and then nothing. So as long as the limit holds it back, it looks just like silence.
        let site = try PageServer(["/": html("<img src=/stuck.png><video src=/film.mp4></video>"), "/stuck.png": file(500, "image/png"), "/film.mp4": .init(type: "video/mp4", body: Data(count: 500_000), length: 20_000_000)])
        func count(_ path: String) -> Int { site.requests.filter { $0 == path }.count }
        nonisolated(unsafe) var isStuck = true
        site.instead = { path, _ in if path == "/stuck.png", isStuck { isStuck = false; return .init(type: "image/png", body: Data(count: 100), length: 500) }; return nil }
        var options = EngineOptions()
        options.stallTimeout = 1
        let limiter = RateLimiter(bytesPerSecond: 400_000), plan = GrabPlan(start: site.base.appendingPathComponent("/")), still = Standstill()
        let job = SiteCopy(spec: RequestSpec(url: plan.start), plan: plan, work: workFolder(), options: options, limiters: [limiter]), saving = Task { try await job.run() }
        func wait(_ done: () -> Bool) async throws { for _ in 0..<6000 where !done() { try await Task.sleep(for: .milliseconds(10)) } }
        try await wait { job.snapshot().received > 60_000 }
        // Another download has just had a great deal, so this one has to wait for longer than anybody may be silent.
        _ = limiter.charge(2_000_000)
        try await wait { job.snapshot().received > 300_000 && count("/stuck.png") > 1 }
        XCTAssertGreaterThan(count("/stuck.png"), 1, "nobody has noticed the silence")
        // A Mac that stands still for so long can't tell either.
        if still.longest < 1 { XCTAssertEqual(count("/film.mp4"), 1, "took the limit for silence") }
        saving.cancel()
        _ = try? await saving.value
    }

    /// A large file on a page takes turns with everything else that arrives, instead of coming all at once and making the others wait until it has been paid for.
    func testASiteKeepsToTheSpeedLimit() async throws {
        let size = 600_000, site = try PageServer(["/": html("<video src=/film.mp4></video><video src=/radio></video>"), "/film.mp4": file(size, "video/mp4"), "/radio": .init(type: "video/mp4", body: Data(count: 100), length: 300 << 20)])
        let limiter = RateLimiter(bytesPerSecond: 100_000), plan = GrabPlan(start: site.base.appendingPathComponent("/")), work = workFolder(), still = Standstill()
        let job = SiteCopy(spec: RequestSpec(url: plan.start), plan: plan, work: work, options: .init(), limiters: [limiter]), saving = Task { try await job.run() }
        var longest = 0.0, received: Int64 = 0
        for _ in 0..<3000 where received < 100_000 { longest = max(longest, limiter.charge(0)); try await Task.sleep(for: .milliseconds(20)); received = job.snapshot().received }
        XCTAssertLessThan(longest, 3, "what others have to wait for")
        if still.longest < 1 { XCTAssertLessThan(received, Int64(size)) }

        // At one byte a second, the next piece would take nine hours.
        limiter.limit = 1
        job.limitChanged()
        for _ in 0..<3000 where limiter.charge(0) < 1000 && job.snapshot().received < size { try await Task.sleep(for: .milliseconds(20)) }
        limiter.limit = 0
        job.limitChanged()
        let copy = try await result(of: saving)
        XCTAssertEqual(try Data(contentsOf: copy.appendingPathComponent("127.0.0.1/film.mp4")).count, size)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.appendingPathComponent("127.0.0.1/radio").path), "far too large for a page")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path).sorted(), ["originals", "site", "site.json"], "nothing is left over")
    }

    /// A home page with links to others, and a picture on each of those.
    private func manyPages(_ count: Int, _ more: String = "") -> [String: PageServer.Reply] {
        var all = ["/": html((1...count).map { "<a href=/p\($0)>\($0)</a>" }.joined() + more)]
        for i in 1...count { all["/p\(i)"] = html("<a href=/>Home</a><img src=/i\(i).png>"); all["/i\(i).png"] = file(50, "image/png") }
        return all
    }
    private static let no = PageServer.Reply(body: Data("no".utf8), status: 403)

    /// A firewall has had enough after a few pages. What comes after that isn't missing, and can be fetched later.
    func testASiteThatHasHadEnough() async throws {
        let site = try PageServer(manyPages(20)), plan = GrabPlan(start: site.base.appendingPathComponent("/")), work = workFolder()
        site.instead = { _, before in before >= 8 ? Self.no : nil }
        let (none, error, _) = await save(plan, in: work, patience: 1)
        XCTAssertNil(none)
        XCTAssertLessThan(site.requests.count, 30, "went on asking")
        guard case .network(let why)? = error else { return XCTFail("\(String(describing: error))") }
        XCTAssertNotNil(why.range(of: #"^The website doesn’t give out any more for now\. \d+ of 21 pages are here\. Try again later"#, options: .regularExpression), why)
        XCTAssertFalse(DownloadError.network(why).isPermanent, "a queue tries it again by itself")

        site.instead = nil
        let asked = site.requests.count, (copy, trouble, job) = await save(plan, in: work)
        XCTAssertNil(trouble)
        XCTAssertNil(job.snapshot().note)
        XCTAssertFalse(site.requests.dropFirst(asked).contains("/"), "began again")
        XCTAssertEqual(try deadEnds(in: XCTUnwrap(copy)), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: XCTUnwrap(copy).appendingPathComponent("127.0.0.1").path).count, 41)
        XCTAssertFalse(try String(contentsOf: XCTUnwrap(copy).appendingPathComponent("127.0.0.1/index.html"), encoding: .utf8).contains("http://"), "a page is missing")
    }

    /// It only takes offence for a while. Then the copy waits, goes on more slowly, and is complete.
    func testASiteThatNeedsABreak() async throws {
        let site = try PageServer(manyPages(6)), plan = GrabPlan(start: site.base.appendingPathComponent("/"))
        site.instead = { _, before in (2..<8).contains(before) ? Self.no : nil }
        let (copy, error, job) = await save(plan, in: workFolder(), patience: 600)
        XCTAssertNil(error)
        XCTAssertNil(job.snapshot().note)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: XCTUnwrap(copy).appendingPathComponent("127.0.0.1").path).count, 13)
    }

    /// Pages for members only, dead links and a picture that is missing are no reason to stop. What can't be read offline is said, and what isn't there at all isn't.
    func testPagesThatNobodyGets() async throws {
        let closed = (1...30).map { "<a href=/members/\($0)>\($0)</a><a href=/dead/\($0)>x</a>" }.joined() + "<img src=/members/me.png>"
        let site = try PageServer(manyPages(5, closed)), plan = GrabPlan(start: site.base.appendingPathComponent("/"))
        site.instead = { path, _ in path.hasPrefix("/members/") ? Self.no : nil }
        let (copy, error, job) = await save(plan, in: workFolder(), patience: 1)
        XCTAssertNil(error)
        XCTAssertNotNil(copy)
        XCTAssertEqual(job.snapshot().note, "30 of 36 pages couldn’t be saved. Links to them lead to the web.")
        XCTAssertLessThan(site.requests.filter { $0 == "/" }.count, 12, "asked more than once for every five that were turned away")
        XCTAssertLessThan(site.requests.filter { $0.hasPrefix("/members/") }.count, 45, "asked for everything twice")

        // With a few of them, nobody has to find out anything.
        let small = try PageServer(manyPages(3, "<a href=/members/1>1</a><a href=/dead>x</a>"))
        small.instead = { path, before in path.hasPrefix("/members/") || before > 7 && path == "/" ? Self.no : nil }
        let (_, trouble, other) = await save(GrabPlan(start: small.base.appendingPathComponent("/")), in: workFolder(), patience: 1)
        XCTAssertNil(trouble)
        XCTAssertEqual(other.snapshot().note, "1 of 5 pages couldn’t be saved. Links to it lead to the web.")
    }

    /// In the list, such a copy can be tried again, or the user makes do with what there is.
    @MainActor func testMakingDoWithPartOfASite() async throws {
        let site = try PageServer(manyPages(20)), home = workFolder(), center = DownloadCenter(home: home.appendingPathComponent("support"))
        center.settings.folder = home.appendingPathComponent("Downloads").path
        center.settings.queues[0].retries = 0
        site.instead = { _, before in before >= 8 ? .init(body: Data(), headers: ["Retry-After": "900"], status: 429) : nil }
        let plan = GrabPlan(start: site.base.appendingPathComponent("/")), d = center.add(.init(request: RequestSpec(url: plan.start), name: "Site", source: .site(plan: plan)))
        func wait(_ done: () -> Bool) async throws { for _ in 0..<3000 where !done() { try await Task.sleep(for: .milliseconds(10)) } }
        // In a queue, nobody waits for a quarter of an hour.
        center.enqueue([d])
        center.startQueue()
        try await wait { d.status == .failed }
        XCTAssertEqual(d.status, .failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: d.record.part.appendingPathComponent("site.json").path))
        let asked = site.requests.count
        center.makeDo(d)
        try await wait { d.status == .finished && d.record.ready == nil }
        XCTAssertEqual(d.status, .finished)
        XCTAssertEqual(site.requests.count, asked)
        XCTAssertTrue(d.record.note?.hasSuffix(" of 21 pages couldn’t be saved. Links to them lead to the web.") == true, d.record.note ?? "-")
        XCTAssertTrue(FileManager.default.fileExists(atPath: d.record.file.appendingPathComponent("127.0.0.1/index.html").path))
    }

    func testNastyPagesDoNotTakeForEver() {
        let token = String(repeating: "aGVsbG8/d29ybGQ/", count: 400)
        let nasty = ["<script>x=\"https://cdn.example/\(token)\"</script>", "<style>" + String(repeating: "url(", count: 100_000), "<script>" + String(repeating: "http", count: 200_000) + "</script>",
                     "<div style=\"" + String(repeating: "url(&quot;", count: 60_000) + "\">", String(repeating: "<", count: 500_000), "<a " + String(repeating: "x=", count: 200_000)]
        for page in nasty {
            let began = clock() // work rather than time, which depends on what else the Mac is doing
            _ = PageScan.html(page, at: here)
            XCTAssertLessThan(Double(clock() - began) / Double(CLOCKS_PER_SEC), 20, String(page.prefix(30))) // a fraction of that when optimised, and much more if it ran away
        }
        let quoted = PageScan.html("<p style=\"background:url(&quot;a b.png&quot;)\"><a href='x.html#part'>", at: here)
        XCTAssertEqual(quoted.references.map(\.url.absoluteString), ["https://example.com/gallery/a%20b.png", "https://example.com/gallery/x.html"])
        XCTAssertEqual(quoted.references.last?.fragment, "part")
    }

    func testRiskyLinksAreLeftAlone() async throws {
        let site = try PageServer(["/": html("<a href=/delete/photo.jpg>Delete</a><a href=/photo.jpg>Photo</a><a href='http://localhost:1/away.zip'>Away</a><a href=film.7z.001>Part</a><a href=/v1.2.3>Version</a><img src=/buy-now.png>"), "/photo.jpg": file(900, "image/jpeg")])
        let (_, found) = try await grab(GrabPlan(start: URL(string: site.base.absoluteString + "/?token=secret")!))
        _ = found
        let (_, all) = try await grab(GrabPlan(start: site.base.appendingPathComponent("/")))
        XCTAssertEqual(all.map(\.name).sorted(), ["away.zip", "buy-now.png", "photo.jpg", "photo.jpg"].sorted(), "listed, but not touched")
        XCTAssertNil(all.first { $0.url.path == "/delete/photo.jpg" }?.size)
        var shallow = GrabPlan(start: site.base.appendingPathComponent("/"))
        shallow.depth = 0
        shallow.types = ["7z"]
        let (_, parts) = try await grab(shallow)
        XCTAssertEqual(parts.map(\.name), ["film.7z.001"])
        XCTAssertFalse(site.requests.contains("/delete/photo.jpg"))
        XCTAssertEqual(site.referrers["/photo.jpg"], site.base.absoluteString + "/")
    }

    /// Where articles and people have pages, names with a dot in them are no files. And "/wiki/File:Cat.jpg" is a page about a picture.
    func testPagesWithADotInTheirNames() async throws {
        let links = ["/wiki/Node.js", "/wiki/Mr._Robot", "/users/john.smith", "/wiki/File:Cat.jpg", "/data/table.sas7bdat", "/data/more.sas7bdat", "/app.js", "/secure/Logout.jspa", "/posts/12.delete", "/files/slides.pdf"]
        let site = try PageServer([
            "/": html(links.map { "<a href=\($0)>x</a>" }.joined() + "<img src=/thumbs/Cat.jpg>"), "/wiki/Node.js": html("<a href=/node.zip>Zip</a><a href=/>Home</a>"), "/wiki/Mr._Robot": html("<a href=/users/jane.doe>Jane</a>"),
            "/users/john.smith": html("John"), "/users/jane.doe": html("Jane"), "/wiki/File:Cat.jpg": html("<a href=/images/Cat.jpg>Original file</a>"), "/files/slides.pdf": html("Please sign in"), "/secure/Logout.jspa": html("Bye"), "/posts/12.delete": html("Gone"),
            "/data/table.sas7bdat": file(5_000_000), "/data/more.sas7bdat": file(70), "/app.js": .init(type: "text/javascript", body: Data("1".utf8)), "/node.zip": file(900), "/images/Cat.jpg": file(800, "image/jpeg"), "/thumbs/Cat.jpg": file(80, "image/jpeg"),
        ])
        var plan = GrabPlan(start: site.base.appendingPathComponent("/"))
        var (_, found) = try await grab(plan)
        XCTAssertEqual(found.filter { !$0.isPage }.map(\.url.path).sorted(), ["/data/more.sas7bdat", "/data/table.sas7bdat", "/images/Cat.jpg", "/node.zip", "/posts/12.delete", "/secure/Logout.jspa", "/thumbs/Cat.jpg"])
        XCTAssertEqual(Set(found.filter(\.isPage).map(\.url.path)), ["/users/jane.doe", "/files/slides.pdf"], "too far away to be read, and not what it is called")
        XCTAssertEqual(found.first { $0.name == "table.sas7bdat" }?.size, 5_000_000)
        plan.types = ["jpg"]
        (_, found) = try await grab(plan)
        XCTAssertEqual(found.map(\.url.path).sorted(), ["/images/Cat.jpg", "/thumbs/Cat.jpg"])
        plan.depth = 0
        (_, found) = try await grab(plan)
        XCTAssertEqual(found.filter { !$0.isPage }.map(\.url.path), ["/thumbs/Cat.jpg"])

        plan.depth = 1
        let (copy, error, job) = await save(plan, in: workFolder())
        XCTAssertNil(error)
        let root = try XCTUnwrap(copy).appendingPathComponent("127.0.0.1")
        func page(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
        XCTAssertEqual(try deadEnds(in: XCTUnwrap(copy)), [])
        for path in ["wiki/Node.js.html", "wiki/Mr._Robot.html", "users/john.smith.html"] { XCTAssertTrue(try page("index.html").contains("href=\(path)>"), path) }
        XCTAssertTrue(try page("wiki/File_Cat.jpg.html").contains("href=../images/Cat.jpg>"))
        XCTAssertTrue(try page("index.html").contains("href=\(site.base)/data/table.sas7bdat>"))
        XCTAssertLessThan(job.snapshot().received, 1_000_000, "fetched a large file only to find out that it is one")
        XCTAssertTrue(Set(site.requests).isDisjoint(with: ["/secure/Logout.jspa", "/posts/12.delete"]))
    }

    /// Wi-Fi drops for a few seconds, or somebody opens a VPN. What was due in the meantime is read after that.
    func testTheNetworkIsAwayForAWhile() async throws {
        var pages = ["/": html((1...20).map { "<a href=/p\($0)>\($0)</a>" }.joined() + "<a href=/dead>x</a>")]
        for i in 1...20 { pages["/p\(i)"] = html("<a href=/\(i).pdf>PDF</a>"); pages["/\(i).pdf"] = file(100 + i, "application/pdf") }
        let site = try PageServer(pages), plan = GrabPlan(start: site.base.appendingPathComponent("/"))
        nonisolated(unsafe) var since: Double?
        site.isAway = { asked in if asked > 4, since == nil { since = monotonicNow() }; return since.map { monotonicNow() - $0 < 4 } ?? false }
        let (progress, found) = try await grab(plan)
        XCTAssertEqual(Set(found.map(\.name)), Set((1...20).map { "\($0).pdf" }))
        XCTAssertEqual(progress.pagesRead, 22)
        XCTAssertEqual(progress.pagesMissing, 0, "a link that is dead is nothing to talk about")
        XCTAssertNil(progress.problem)
    }

    /// It doesn't come back. That is said, and nobody waits for it for ever.
    func testAWebsiteThatGoesAway() async throws {
        var pages = ["/": html((1...20).map { "<a href=/p\($0)>\($0)</a>" }.joined() + "<a href=/john.smith>John</a>")]
        for i in 1...20 { pages["/p\(i)"] = html("<a href=/\(i).pdf>PDF</a>") }
        let site = try PageServer(pages)
        site.isAway = { $0 > 4 }
        let (progress, found) = try await grab(GrabPlan(start: site.base.appendingPathComponent("/")), patience: 1)
        XCTAssertGreaterThan(progress.pagesMissing, 15)
        XCTAssertEqual(progress.pagesRead + progress.pagesMissing, 22)
        XCTAssertEqual(progress.pagesKnown, 22)
        XCTAssertNil(progress.problem, "there is something to see")
        XCTAssertTrue(found.contains { $0.name == "john.smith" }, "it could be a file, and there was no time to find out")
        XCTAssertLessThan(site.requests.count, 80, "went on asking")
    }

    /// Nobody wants to be signed out, or to lose a message, because a website has words of its own for that.
    func testRiskyLinksInOtherLanguages() async throws {
        func at(_ path: String) -> URL { URL(string: "https://x.com" + path.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "?=&").union(.urlPathAllowed))!)! }
        let risky = ["/abmelden", "/beitrag/loeschen?id=7", "/cerrar-sesion", "/deconnexion", "/esci", "/exit", "/foto/eliminar/7", "/konto/kuendigen", "/message/supprimer?id=7", "/odhlasit", "/sair", "/uitloggen", "/usun/7", "/wyloguj"]
        for s in risky + ["/Konto/Löschen", "/mein-konto-jetzt-löschen", "/kontoloeschen.php?nr=7", "/wiki/Spezial:Abmelden", "/kuendigung?vertrag=7", "/mensagem/excluir/7", "/messaggi/elimina/7", "/bericht/verwijderen/7", "/mesaj/sil/7", "/hesap/çıkış-yap", "/выйти", "/сообщение/удалить/7",
                          "/删除/7", "/user/退出登录", "/ログアウト", "/アカウントを削除", "/로그아웃", "/댓글-삭제/7", "/index.php?page=logout", "/index.php?aktion=loeschen&id=7", "/deletemessage.php?nr=7"] { XCTAssertTrue(SiteGrabber.isRisky(at(s)), s) }
        for s in ["/wissen", "/haus-kaufen", "/kuendigung", "/exit-strategy", "/baja-california", "/sortir", "/wie-kann-ich-mein-konto-loeschen", "/search?q=delete", "/suche?q=abmelden", "/supprimer.pdf", "/paint-remover", "/fire-suppression", "/deleted-scenes", "/eliminating-waste",
                  "/cancellation-policy", "/como-eliminar-fotos-antiguas-del-movil", "/如何在手机上删除旧照片和视频", "/index.php?page=news"] { XCTAssertFalse(SiteGrabber.isRisky(at(s)), s) }
        for s in ["Delete", "Log me out", "Abmelden", "Diese Nachricht wirklich löschen", "Se déconnecter", "Fermer la session", "Cerrar sesión", "Darse de baja", "Terminar sessão", "Disconnetti", "Uitloggen", "Wyloguj się", "Usuń", "Çıkış yap", "İptal et", "Выйти", "Удалить", "退出登录", "删除这条消息",
                  "メッセージを削除する", "ログアウト", "댓글 삭제", "Exit"] { XCTAssertTrue(SiteGrabber.soundsRisky(s), s) }
        for s in ["How to delete old photos", "Wie kann ich mein Konto löschen", "Cómo eliminar fotos", "delete.pdf", "Block C", "Haus kaufen", "Exit strategies", "Wissen", "News", "7", "×", "如何在手机上删除旧照片和视频"] { XCTAssertFalse(SiteGrabber.soundsRisky(s), s) }

        // What the page says counts as well, if its address doesn't. Most often, that is only the picture of a bin, or a question that comes first.
        let said = ["/m?x=1": "<a href='/m?x=1'>Löschen</a>", "/m?x=2": "<a href='/m?x=2' title='Nachricht löschen'><i class=bin></i></a>", "/m?x=3": "<a href='/m?x=3'><img src=/bin.png alt=Supprimer></a>", "/m?x=4": "<a href='/m?x=4' onclick='return confirm(\"?\")'>X</a>",
                    "/m?x=5": "<a href='/m?x=5'><i></i></a> <a href='/m?x=5'>退出登录</a>", "/m?x=6": "<a href='/m?x=6'>×</a> <a href='/m?x=6'>x</a> <a href='/m?x=6'>Löschen</a>"]
        let fine = ["/posts/1": "<a href=/posts/1>My holidays</a> <a href=/posts/1 data-method=delete data-confirm=Sure>Delete</a>", "/haus-kaufen": "<a href=/haus-kaufen>Haus kaufen</a>", "/tips": "<a href=/tips>How to delete old photos</a>"]
        let home = (risky.map { "<a href='\($0)'>x</a>" } + said.values + fine.values).joined(separator: "\n")
        let site = try PageServer(Dictionary(uniqueKeysWithValues: (["/"] + risky + said.keys + fine.keys).map { ($0, html($0 == "/" ? home : "Done")) })), plan = GrabPlan(start: site.base.appendingPathComponent("/"))
        let (progress, _) = try await grab(plan)
        XCTAssertEqual(progress.pagesRead, 1 + fine.count)
        let (copy, error, _) = await save(plan, in: workFolder())
        XCTAssertNil(error)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: XCTUnwrap(copy).path).filter { $0.hasSuffix(".html") && $0.contains("/") }.sorted(), ["haus-kaufen", "index", "posts/1", "tips"].map { "127.0.0.1/\($0).html" })
        XCTAssertEqual(Set(site.requests), Set(["/", "/bin.png"] + fine.keys))

        // An older version of the app already has one of them on its list.
        let work = workFolder(), asked = site.requests.count, pages = ["abmelden", "tips"].map { (site.base.appendingPathComponent($0), plan.start, "page", String?.none) }
        try leave([(plan.start, plan.start, "page", "127.0.0.1/index.html")] + pages, in: work, pages: ["127.0.0.1/index.html": "<a href=/abmelden>x</a><a href=/tips>Tips</a>"])
        let (rest, trouble, _) = await save(plan, in: work)
        XCTAssertNil(trouble)
        XCTAssertNotNil(rest)
        XCTAssertEqual(Array(site.requests.dropFirst(asked)), ["/tips"])
    }

    /// Two people at github.io have nothing to do with each other, and neither have two clubs below or.jp.
    func testWhatIsOneWebsite() {
        for (host, home) in ["www.rowing.or.jp": "rowing.or.jp", "files.club.me.uk": "club.me.uk", "anna.github.io": "anna.github.io", "cdn.example.gouv.fr": "example.gouv.fr", "x.school.sch.uk": "school.sch.uk", "a.b.example.co.uk": "example.co.uk", "files.example.de": "example.de",
                             "www.example.com": "example.com", "me.uk.example.com": "example.com", "www.ad.nl": "ad.nl", "go.example.it": "example.it", "anna.blogspot.com": "anna.blogspot.com", "www.anna.blogspot.co.uk": "anna.blogspot.co.uk", "github.io": "github.io", "www.gob.mx": "www.gob.mx", "127.0.0.1": "127.0.0.1", "localhost": "localhost"] {
            XCTAssertEqual(GrabPlan.domain(host), home)
        }
        var plan = GrabPlan(start: URL(string: "https://www.rowing.or.jp/")!)
        plan.reach = .domain
        XCTAssertTrue(plan.mayRead(URL(string: "https://files.rowing.or.jp/a")!) && !plan.mayRead(URL(string: "https://www.chess.or.jp/a")!))
    }

    /// "/blob/13/report.pdf" is a page about the file at one website, and the file itself at another. The same goes for a name with a colon in it.
    func testFilesAtAddressesOfPages() async throws {
        let site = try PageServer([
            "/": html("<a href=/resource/blob/13/report.pdf>Report</a><a href=/resource/blob/15/members.pdf>Members</a><a href='/music/Haydn:%20The%20Creation.mp3'>Haydn</a><a href=/a>A</a>"),
            "/a": html("<a href=/resource/blob/14/annual.pdf>Annual</a><a href=/music/Bach:Mass.mp3>Bach</a><a href=/wiki/File:Dog.jpg>Dog</a><a href=/one.zip>One</a>"),
            "/resource/blob/13/report.pdf": file(900, "application/pdf"), "/resource/blob/14/annual.pdf": file(800, "application/pdf"), "/resource/blob/15/members.pdf": Self.no, "/one.zip": file(700),
            "/music/Haydn:%20The%20Creation.mp3": file(5000, "audio/mpeg"), "/music/Bach:Mass.mp3": file(6000, "audio/mpeg"), "/wiki/File:Dog.jpg": html("<a href=/images/Dog.jpg>Original file</a>"),
        ])
        var plan = GrabPlan(start: site.base.appendingPathComponent("/"))
        func files() async throws -> [String] { try await grab(plan).1.filter { !$0.isPage }.map(\.url.lastPathComponent).sorted() }
        let all = try await files()
        XCTAssertEqual(all, ["Bach:Mass.mp3", "Haydn: The Creation.mp3", "annual.pdf", "members.pdf", "one.zip", "report.pdf"], "some are too far away to be read, and one is refused")
        plan.mostPages = 1
        let first = try await files()
        XCTAssertEqual(first, ["Haydn: The Creation.mp3", "members.pdf", "report.pdf"], "there is no time to ask about them")
        (plan.mostPages, plan.depth) = (500, 0)
        let near = try await files()
        XCTAssertEqual(near, first)

        // A copy has documents and pictures, but neither music nor pages about pictures that are as far away as that.
        let asked = site.requests.count
        for (depth, more) in [(0, []), (1, ["a.html", "resource/blob/14/annual.pdf"])] {
            plan.depth = depth
            let (copy, error, _) = await save(plan, in: workFolder()), root = try XCTUnwrap(copy).appendingPathComponent("127.0.0.1")
            XCTAssertNil(error)
            XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: root.path).filter { $0.contains(".") }.sorted(), (["index.html", "resource/blob/13/report.pdf"] + more).sorted(), "\(depth)")
            if depth == 1 { XCTAssertTrue(try String(contentsOf: root.appendingPathComponent("a.html"), encoding: .utf8).contains("href=\(site.base)/wiki/File:Dog.jpg>")) }
        }
        XCTAssertFalse(site.requests.dropFirst(asked).contains("/music/Haydn:%20The%20Creation.mp3"))

        // At a wiki, there are thousands. After a few of them, nobody has to ask any more.
        func at(_ path: String) -> URL { URL(string: "https://example.com" + path)! }
        var seen = Lookalikes()
        for name in ["Cat", "Dog", "Cow"] { XCTAssertFalse(seen.isPage(at("/wiki/File:Pig.jpg"))); seen.note(at("/wiki/File:\(name).jpg"), isPage: true) }
        XCTAssertTrue(seen.isPage(at("/wiki/File:Pig.jpg")) && !seen.isFile(at("/wiki/File:Pig.jpg")))
        for other in ["/wiki/File:Pig.pdf", "/blob/main/pig.jpg", "/wiki/Image:Pig.jpg", "/wiki/File:Pig.jpg?raw=true"] { XCTAssertFalse(seen.isPage(at(other)), other) }
        seen.note(at("/wiki/File:Pig.jpg"), isPage: false)
        XCTAssertTrue(seen.isFile(at("/wiki/File:Cat.jpg")) && !seen.isPage(at("/wiki/File:Cat.jpg")), "one of them is a file, so the others may be as well")
    }

    func testRelativePaths() {
        XCTAssertEqual(SiteCopy.relative("a/b.html", from: "a/c.html"), "b.html")
        XCTAssertEqual(SiteCopy.relative("a/x/b c.html", from: "a/y/c.html"), "../x/b%20c.html")
        XCTAssertEqual(SiteCopy.relative("cdn/i.png", from: "a/b/c.html"), "../../cdn/i.png")
        XCTAssertEqual(SiteCopy.relative("a/b/i.png", from: "index.html"), "a/b/i.png")
    }
}
