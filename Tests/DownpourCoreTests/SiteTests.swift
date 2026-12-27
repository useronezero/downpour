import Network
import XCTest
@testable import DownpourCore

/// A small website, given as a list of pages. Records what was asked for.
final class PageServer: @unchecked Sendable {
    struct Reply { var type = "text/html; charset=utf-8"; var body: Data; var headers: [String: String] = [:]; var status = 200 }
    private let listener: NWListener
    private let queue = DispatchQueue(label: "pages")
    private let replies: [String: Reply]
    private let lock = NSLock()
    private var log: [String] = []
    var requests: [String] { lock.withLock { log } }
    var base: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")! }

    init(_ replies: [String: Reply]) throws {
        self.replies = replies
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
            self.lock.withLock { self.log.append(path) }
            let r = self.replies[path] ?? Reply(body: Data("gone".utf8), status: 404)
            var body = r.body, extra = "", status = r.status
            if status == 200, let m = head.range(of: #"bytes=\d+-\d*"#, options: .regularExpression) {
                let p = head[m].dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
                let a = Int(p[0])!, b = min(r.body.count - 1, Int(p[1]) ?? .max)
                body = r.body.subdata(in: a..<b + 1); status = 206; extra = "Content-Range: bytes \(a)-\(b)/\(r.body.count)\r\n"
            }
            for (k, v) in r.headers { extra += "\(k): \(v)\r\n" }
            let header = "HTTP/1.1 \(status) X\r\nContent-Type: \(r.type)\r\nContent-Length: \(body.count)\r\n\(extra)\r\n"
            c.send(content: Data(header.utf8) + body, completion: .contentProcessed { _ in self.read(c, Data()) })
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

    func testHowFarItGoes() {
        var plan = GrabPlan(start: URL(string: "https://www.example.co.uk/photos/2026/index.html")!)
        func may(_ s: String) -> Bool { plan.mayRead(URL(string: s)!) }
        plan.reach = .folder
        XCTAssertTrue(may("https://www.example.co.uk/photos/2026/may/") && !may("https://www.example.co.uk/photos/") && !may("https://www.example.co.uk/photos/20267/"))
        plan.reach = .site
        XCTAssertTrue(may("https://example.co.uk/x") && !may("https://files.example.co.uk/x") && !may("https://other.co.uk/"))
        plan.reach = .domain
        XCTAssertTrue(may("https://files.example.co.uk/x") && !may("https://other.co.uk/") && !may("https://notexample.co.uk/"))
        for s in ["/logout", "/users/sign_out", "/post?action=delete&id=3", "/cart/checkout", "/item/3/remove"] { XCTAssertTrue(SiteGrabber.isRisky(URL(string: "https://x.com" + s)!), s) }
        for s in ["/downloads/undeleted-scenes", "/blog/signs-of-life", "/removed-items-faq", "/blocks/lego"] { XCTAssertFalse(SiteGrabber.isRisky(URL(string: "https://x.com" + s)!), s) }
    }

    private func grab(_ plan: GrabPlan) async throws -> (SiteGrabber.Progress, [SiteGrabber.Found]) {
        let g = SiteGrabber(plan: plan)
        g.start()
        var all: [Int: SiteGrabber.Found] = [:]
        for _ in 0..<500 {
            let (p, news) = g.news()
            news.forEach { all[$0.id] = $0 }
            if p.isDone { return (p, all.values.sorted { $0.id < $1.id }) }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("never finished")
        return (g.news().0, [])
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
            "/": html("<!doctype html><html><head><base href='/'><title>Home</title><link rel=stylesheet href=s/main.css integrity=\"sha384-x\" crossorigin=anonymous></head><body><a href=about?x=1&amp;y=2>About</a> <a href=https://elsewhere.example/>Out</a> <a href=/missing.html>Missing</a><img src=t.gif srcset='s.png 1x, b.png 2x'><script src=app.js crossorigin></script>"),
            "/about?x=1&y=2": html("<a href='/'>Home</a><img src='s/../b.png'>Größe"),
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
        XCTAssertFalse(site.requests.contains("/s.png") || site.requests.contains("/t.gif"), "fetched smaller versions too")
    }

    func testRelativePaths() {
        XCTAssertEqual(SiteCopy.relative("a/b.html", from: "a/c.html"), "b.html")
        XCTAssertEqual(SiteCopy.relative("a/x/b c.html", from: "a/y/c.html"), "../x/b%20c.html")
        XCTAssertEqual(SiteCopy.relative("cdn/i.png", from: "a/b/c.html"), "../../cdn/i.png")
        XCTAssertEqual(SiteCopy.relative("a/b/i.png", from: "index.html"), "a/b/i.png")
    }
}
