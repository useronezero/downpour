import Network
import os
import XCTest
import os
@testable import DownpourCore

private func html(_ s: String) -> PageServer.Reply { .init(body: Data(s.utf8)) }
private func text(_ s: String, _ type: String) -> PageServer.Reply { .init(type: type, body: Data(s.utf8)) }
/// Large enough to be taken seriously, whatever it is.
private func file(_ type: String = "application/octet-stream", _ size: Int = 30_000, _ headers: [String: String] = [:]) -> PageServer.Reply { .init(type: type, body: Data(repeating: 7, count: size), headers: headers) }
private func base64(_ s: String) -> String { Data(s.utf8).base64EncodedString() }

final class FinderTests: XCTestCase {
    private typealias Found = ContentFinder.Found
    private typealias Lead = ContentFinder.Lead
    private let here = URL(string: "https://example.com/films/index.html")!

    /// The test servers are all on this Mac. To the finder, 127.0.0.1 is somewhere on the internet, and "localhost" isn't.
    private func finder(_ page: URL, title: String? = nil, _ leads: [Lead]? = nil, visitor: RequestSpec? = nil, engine: ContentFinder.Reader? = nil) -> ContentFinder {
        ContentFinder(page: page, title: title, leads: leads, visitor: visitor, border: Border(around: page, isLocal: { $0 == "localhost" }, leadsHome: { _ in false }),
                      reader: engine ?? { _, _, _ in throw EngineRoom.Problem(text: "nothing", isUnknownPage: true) })
    }

    /// Waits until it has finished. Returns what is on the list then, and what was taken off again.
    private func finish(_ f: ContentFinder, _ seconds: Double = 30) async throws -> (progress: ContentFinder.Progress, left: [Found], gone: [Found]) {
        f.start()
        var all: [Int: Found] = [:]
        for _ in 0..<Int(seconds * 50) {
            let (p, news) = f.news()
            news.forEach { all[$0.id] = $0 }
            if p.isDone { let sorted = all.values.sorted { $0.id < $1.id }; return (p, sorted.filter { !$0.isGone }, sorted.filter(\.isGone)) }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("never finished: \(f.news().0.doing)")
        return (f.news().0, [], [])
    }

    // MARK: Hiding places

    func testFindsFilesWhereverTheyHide() async throws {
        let video = file("video/mp4"), sound = file("audio/mpeg"), pdf = file("application/pdf"), zip = file("application/zip"), photo = file("image/jpeg")
        let playlist = text("#EXTM3U\n#EXT-X-TARGETDURATION:9\n#EXTINF:9,\n1.ts\n#EXTINF:9,\n2.ts\n#EXT-X-ENDLIST", "application/vnd.apple.mpegurl")
        /// The way it is hidden, what is written in the page, and the name it should be found under. Two of them have no good
        /// name, and share the title of the page among them, so they are recognised by their address.
        let places: [(how: String, markup: String, name: String, files: [String: PageServer.Reply])] = [
            ("a link", "<a href='/f/link.zip'>Archive</a>", "link.zip", ["/f/link.zip": zip]),
            ("a link that names the file", "<a href='/get/7' download='manual.pdf'>x</a>", "manual.pdf", ["/get/7": pdf]),
            ("a link whose answer names it", "<a href='/download?id=8'>Get it</a>", "report.docx", ["/download?id=8": file("application/octet-stream", 5000, ["Content-Disposition": "attachment; filename=\"report.docx\""])]),
            ("a link with the name in its parameters", "<a href='/get.php?file=notes.epub&x=1'>x</a>", "notes.epub", ["/get.php?file=notes.epub&x=1": file("application/octet-stream")]),
            ("a page behind a download button", "<a href='/downloads/tool'>Download</a>", "tool-1.2.dmg", ["/downloads/tool": html("<p>It starts soon. <a href='/f/tool-1.2.dmg'>Or click here</a>"), "/f/tool-1.2.dmg": file()]),
            ("a player", "<video src='/f/in-player.mp4' poster='/f/poster.jpg'></video>", "in-player.mp4", ["/f/in-player.mp4": video]),
            ("its poster", "", "poster.jpg", ["/f/poster.jpg": photo]),
            ("a source", "<audio><source src='f/in-source.mp3'></audio>", "in-source.mp3", ["/f/in-source.mp3": sound]),
            ("a player without a file name", "<video src='/play?id=31'></video>", "/play", ["/play?id=31": video]),
            ("a picture that loads later", "<img src='data:,' data-src='/f/later.jpg'>", "later.jpg", ["/f/later.jpg": photo]),
            ("the largest of several", "<img src='/f/s.jpg' srcset='/f/s.jpg 300w, /f/largest.jpg 1200w'>", "largest.jpg", ["/f/largest.jpg": photo]),
            ("a style", "<div style=\"background:url('/f/style.jpg')\">", "style.jpg", ["/f/style.jpg": photo]),
            ("a page inside", "<iframe src='/inside/one.html'></iframe>", "frame.mp4", ["/inside/one.html": html("<video src='frame.mp4'></video>"), "/inside/frame.mp4": video]),
            ("a page inside that", "", "deeper.mp4", ["/inside/two.html": html("<script>play({url: '/inside/deeper.mp4'})</script>"), "/inside/deeper.mp4": video]),
            ("a page inside that loads later", "<iframe data-src='/inside/late.html'></iframe>", "late.mp4", ["/inside/late.html": html("<video src=late.mp4></video><iframe src=two.html></iframe>"), "/inside/late.mp4": video]),
            ("a page in an attribute", "<iframe srcdoc=\"&lt;video src='/f/srcdoc.mp4'&gt;&lt;/video&gt;\"></iframe>", "srcdoc.mp4", ["/f/srcdoc.mp4": video]),
            ("an object", "<object data='/f/object.pdf'></object>", "object.pdf", ["/f/object.pdf": pdf]),
            ("the settings of an old player", "<param name=flashvars value='file=http%3A%2F%2FSERVER%2Ff%2Fflash.flv&amp;autostart=1'>", "flash.flv", ["/f/flash.flv": file("video/x-flv")]),
            ("a card for other sites", "<meta property='og:video:secure_url' content='/f/card.mp4'>", "card.mp4", ["/f/card.mp4": video]),
            ("a file fetched ahead of time", "<link rel=preload as=video href='/f/preload.webm'>", "preload.webm", ["/f/preload.webm": file("video/webm")]),
            ("notes for search engines", "<script type='application/ld+json'>{\"contentUrl\":\"http:\\/\\/SERVER\\/f\\/search.mp4\"}</script>", "search.mp4", ["/f/search.mp4": video]),
            ("a script", "<script>setup({file:'/f/script.m4a'})</script>", "script.m4a", ["/f/script.m4a": file("audio/mp4")]),
            ("letters as numbers", "<script>x='http:\\u002F\\u002FSERVER\\u002Ff\\u002Funicode.mp4'</script>", "unicode.mp4", ["/f/unicode.mp4": video]),
            ("letters as other numbers", "<script>x='\\x68\\x74\\x74\\x70\\x3a\\x2f\\x2fSERVER\\x2ff\\x2fhex.mp4'</script>", "hex.mp4", ["/f/hex.mp4": video]),
            ("text inside text inside text", "<script>x='{\"a\":\"{\\\\\"u\\\\\":\\\\\"http:\\\\\\\\/\\\\\\\\/SERVER\\\\\\\\/f\\\\\\\\/nested.zip\\\\\"}\"}'</script>", "nested.zip", ["/f/nested.zip": zip]),
            ("an address without its beginning", "<script>x=\"//SERVER/f/short.mp4\"</script>", "short.mp4", ["/f/short.mp4": video]),
            ("an address in another", "<a href='/out?to=http%3A%2F%2FSERVER%2Ff%2Fpassed%2520on.rar&amp;x=1'>x</a>", "passed on.rar", ["/f/passed%20on.rar": file("application/vnd.rar")]),
            ("Base64", "<script>x=atob('BASE64[http://SERVER/f/base64.mp4]')</script>", "base64.mp4", ["/f/base64.mp4": video]),
            ("data as Base64", "<div data-config='BASE64[{\"sources\":[{\"src\":\"\\/f\\/packed.mp4\"}]}]'></div>", "packed.mp4", ["/f/packed.mp4": video]),
            ("data in an attribute", "<div data-setup='{&quot;file&quot;:&quot;\\/f\\/attribute.mp4&quot;}'></div>", "attribute.mp4", ["/f/attribute.mp4": video]),
            ("an attribute of its own", "<button data-href=/f/button.exe>x</button>", "button.exe", ["/f/button.exe": file()]),
            ("a click", "<span onclick=\"window.open('/f/click.pdf')\">x</span>", "click.pdf", ["/f/click.pdf": pdf]),
            ("a comment", "<!-- <a href='http://SERVER/f/comment.7z'>old</a> -->", "comment.7z", ["/f/comment.7z": file()]),
            ("a script of its own", "<script src='/app.js'></script>", "named.mp4", ["/app.js": text("var a={v:\"/f/named.mp4\",c:\"/data/list.json\"}", "text/javascript"), "/f/named.mp4": video]),
            ("data that this script loads", "", "listed.zip", ["/data/list.json": text("{\"files\":[\"\\/f\\/listed.zip\",\"beside.pdf\"],\"stream\":\"\\/live\\/hidden.m3u8\"}", "application/json"), "/f/listed.zip": zip]),
            ("next to that data", "", "beside.pdf", ["/data/beside.pdf": pdf]),
            ("a stream in that data", "", "/live/hidden.m3u8", ["/live/hidden.m3u8": playlist]),
            ("where the page goes on by itself", "<meta http-equiv=refresh content=\"5; URL='/inside/next.html'\">", "next.mp4", ["/inside/next.html": html("<video src=next.mp4></video>"), "/inside/next.mp4": video]),
            ("a player that only search engines are told about", "<script type='application/ld+json'>{\"@graph\":[{\"@type\":\"VideoObject\",\"embedUrl\":\"\\/inside\\/noted.html\"}]}</script>", "noted.mp4", ["/inside/noted.html": html("<video src=noted.mp4></video>"), "/inside/noted.mp4": video]),
            ("a feed", "<link rel=alternate type='application/rss+xml' href='/feed'>", "First episode.mp3", ["/feed": text("<rss><channel><item><title><![CDATA[First episode]]></title><enclosure url='/f/8231.mp3' length='7000000' type='audio/mpeg'/></item></channel></rss>", "application/rss+xml"), "/f/8231.mp3": sound]),
        ]
        var replies: [String: PageServer.Reply] = [:]
        for p in places { replies.merge(p.files) { $1 } }
        // Some of these are only right with the server's own address in them, which is known once it runs. So the page is on
        // another one, and says where everything it names is.
        let files = try PageServer(replies), server = files.base.absoluteString.dropFirst(7)
        var body = "<title>Hiding places</title><base href='\(files.base)/'>" + places.map(\.markup).joined(separator: "\n").replacingOccurrences(of: "SERVER", with: server)
        while let r = body.range(of: #"BASE64\[.*?\](?=')"#, options: .regularExpression) { body.replaceSubrange(r, with: base64(String(body[r].dropFirst(7).dropLast()))) }
        let page = try PageServer(["/": html(body)])
        let (progress, left, gone) = try await finish(finder(page.base.appendingPathComponent("/")))
        for p in places { XCTAssertTrue(left.contains { [$0.name, $0.url.path].contains(p.name) }, "not found: \(p.how) (\(p.name))") }
        XCTAssertTrue(left.contains { $0.name == "Hiding places.mp4" })
        XCTAssertGreaterThanOrEqual(places.count, 25)
        XCTAssertNil(progress.problem)
        XCTAssertEqual(left.count, places.count, "and nothing else: \(left.filter { f in !places.contains { [f.name, f.url.path].contains($0.name) } }.map(\.name)), gone: \(gone.map(\.name))")
    }
    // MARK: What the browser says

    func testLeadsComeFirst() async throws {
        let f = finder(URL(string: "http://127.0.0.1:9/")!, title: "Rain", [ // nobody answers there
            Lead(url: URL(string: "https://cdn.example.net/setup.dmg")!, way: .link, text: "For Mac"), Lead(url: URL(string: "https://cdn.example.net/720p.mp4")!, way: .media, picture: URL(string: "https://cdn.example.net/still.jpg")),
            Lead(url: URL(string: "javascript:alert(1)")!, way: .link), Lead(url: URL(string: "file:///etc/passwd")!, way: .link), Lead(url: URL(string: "blob:https://example.com/1")!, way: .media), Lead(url: URL(string: "https://example.com/about")!, way: .link),
        ])
        let begun = Date()
        f.start()
        var first: [Found] = []
        while first.count < 2, Date().timeIntervalSince(begun) < 2 { first += f.news().1 }
        XCTAssertLessThan(Date().timeIntervalSince(begun), 0.5)
        XCTAssertEqual(first.map(\.name), ["setup.dmg", "Rain 720p.mp4"])
        XCTAssertEqual(first.map(\.kind), [.program, .video])
        XCTAssertEqual(first.map(\.title), ["For Mac", nil])
        XCTAssertEqual(first.last?.picture?.lastPathComponent, "still.jpg")
        f.stop()
        XCTAssertTrue(f.news().0.isDone)
    }

    private static let master = "#EXTM3U\n#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"s\",NAME=\"en\",URI=\"words.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1280x720\n720.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1280x720\n720b.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=640x360\n360.m3u8"
    private static let inner = "#EXTM3U\n#EXT-X-TARGETDURATION:60\n#EXTINF:60,\n1.ts\n#EXTINF:35,\n2.ts\n#EXT-X-ENDLIST"

    func testShowsAStreamOnce() async throws {
        let list = "application/vnd.apple.mpegurl"
        let site = try PageServer([
            "/": html("<title>Rain on a roof | 127</title>"), "/v/master.m3u8?token=1": text(Self.master, list), "/v/720.m3u8": text(Self.inner, list), "/v/360.m3u8": text(Self.inner, list), "/v/720b.m3u8": text(Self.inner, list), "/v/words.m3u8": text(Self.inner, list),
            "/other/live.m3u8": text(Self.inner.replacingOccurrences(of: "#EXT-X-ENDLIST", with: ""), list), "/other/drm.m3u8": text("#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://x\",KEYFORMAT=\"com.apple.streamingkeydelivery\"\n#EXTINF:9,\n1.ts\n#EXT-X-ENDLIST", list),
            "/radio.m3u": text("#EXTM3U\n#EXTINF:123,Somebody - Something\n/songs/something.mp3\n", "audio/x-mpegurl"), "/songs/something.mp3": file("audio/mpeg"), "/play?q=8": text(Self.inner, "text/plain"), "/sound/a.m3u8": text(Self.inner.replacingOccurrences(of: ".ts", with: ".aac"), list),
        ])
        func at(_ path: String) -> URL { URL(string: site.base.absoluteString + path)! }
        // The player loads one of the qualities before the overview has been looked at.
        let f = finder(at("/"), title: "Rain on a roof", [
            Lead(url: at("/v/720.m3u8"), way: .stream), Lead(url: at("/v/words.m3u8"), way: .stream), Lead(url: at("/v/master.m3u8?token=1"), way: .stream), Lead(url: at("/v/720b.m3u8"), way: .request), Lead(url: at("/radio.m3u"), way: .link),
            Lead(url: at("/other/live.m3u8"), way: .stream), Lead(url: at("/other/drm.m3u8"), way: .stream), Lead(url: at("/play?q=8"), way: .request, text: "Thunder"), Lead(url: at("/sound/a.m3u8"), way: .stream, text: "Only sound"),
        ])
        let (progress, left, _) = try await finish(f)
        let rain = try XCTUnwrap(left.first { $0.url.path == "/v/master.m3u8" })
        XCTAssertEqual(rain.name, "Rain on a roof.mp4")
        XCTAssertEqual(rain.choices.map(\.label), ["720p", "360p"])
        XCTAssertEqual(rain.detail, "1:35")
        XCTAssertEqual(rain.choices[0].source, .hls(playlist: at("/v/720.m3u8"), audio: nil))
        XCTAssertEqual(left.first { $0.title == "Thunder" }?.name, "Thunder.mp4", "a playlist under another name")
        XCTAssertEqual(left.first { $0.title == "Only sound" }.map { [$0.name, $0.kind.rawValue, $0.choices[0].label] }, ["Only sound.m4a", "audio", "Audio only"])
        XCTAssertEqual(Set(left.map(\.name)), ["Rain on a roof.mp4", "Thunder.mp4", "Only sound.m4a", "something.mp3"])
        XCTAssertEqual(progress.note?.contains("DRM"), true)
    }

    func testAsksTheWayTheBrowserDid() async throws {
        let site = try PageServer(["/": .init(body: Data("<a href=/a.zip>a</a>".utf8), headers: ["Set-Cookie": "seen=1; Path=/"]), "/a.zip": file("application/zip"), "/clip?id=1": file("video/mp4")])
        var visitor = RequestSpec(url: site.base, userAgent: "Test browser", cookies: [.init(name: "login", value: "x", domain: "127.0.0.1"), .init(name: "other", value: "y", domain: "elsewhere.example")])
        visitor.headers = ["X-Key": "k"]
        let page = site.base.appendingPathComponent("/"), clip = URL(string: site.base.absoluteString + "/clip?id=1")!
        let (_, left, _) = try await finish(finder(page, title: "Clips", [Lead(url: clip, way: .file, headers: ["Referer": "https://player.example/7", "Origin": "https://player.example", "User-Agent": "Other"])], visitor: visitor))
        let zip = try XCTUnwrap(left.first { $0.name == "a.zip" }), video = try XCTUnwrap(left.first { $0.name == "Clips.mp4" })
        XCTAssertEqual(zip.request.referrer, page.absoluteString)
        XCTAssertEqual(zip.request.userAgent, "Test browser")
        XCTAssertEqual(Set(zip.request.cookies.map(\.name)), ["login", "seen"], "with the one that the page has just set, and none for other sites")
        XCTAssertEqual(video.request.referrer, "https://player.example/7")
        XCTAssertEqual(video.request.userAgent, "Other")
        XCTAssertEqual(video.request.headers, ["Origin": "https://player.example"])
        XCTAssertEqual(site.referrers["/clip?id=1"], "https://player.example/7")
        XCTAssertEqual(video.size, 30_000)
    }

    /// Everybody wants to know the cookies while servers hand out new ones all the time. Apple's jars crash if that happens at the same moment.
    func testCookiesThatChangeAllTheTime() async throws {
        let names = (0..<300).map { "/\($0).zip" }
        var pages = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, file("application/zip", 30_000, ["Set-Cookie": "seen=\($0); Path=/"])) })
        pages["/"] = .init(body: Data(names.map { "<a href=\($0)>a</a>" }.joined().utf8), headers: ["Set-Cookie": "first=1; Path=/"])
        for _ in 0..<4 {
            let site = try PageServer(pages), page = site.base.appendingPathComponent("/"), visitor = RequestSpec(url: page, cookies: (0..<12).map { .init(name: "mine\($0)", value: "v", domain: "127.0.0.1") })
            let s = ContentSearch(page: page, title: "Files", leads: nil, visitor: visitor, proxy: nil, renew: nil, border: Border(around: page, isLocal: { _ in false }, leadsHome: { _ in false }), reader: { _, _, _ in throw Engine.nothing })
            let tip = Tip(url: page, way: .link, text: nil, headers: [:], listener: Site(page), page: page, picture: nil), isDone = OSAllocatedUnfairLock(initialState: false)
            s.start()
            // Threads of their own: the search shares its few with everybody else who is written that way, and there may be no more than three.
            let curious = DispatchGroup()
            for n in 0..<3 {
                Thread.detachNewThread { [curious] in
                    curious.enter(); defer { curious.leave() }
                    var looks = 0
                    while !isDone.withLock({ $0 }) {
                        let c = s.spec(for: tip).cookies; XCTAssertGreaterThanOrEqual(c.count, 12); looks += 1
                        if n == 0, looks % 50 == 0, looks <= 500 { s.add([], [.init(name: "late", value: "\(looks)", domain: "127.0.0.1")]) }
                        if looks % 20 == 0 { usleep(200) }
                    }
                }
            }
            for _ in 0..<1500 where !s.news().0.isDone { try await Task.sleep(for: .milliseconds(20)) }
            isDone.withLock { $0 = true }; try await Task.sleep(for: .milliseconds(50)); XCTAssertEqual(curious.wait(timeout: .now() + 5), .success)
            XCTAssertTrue(s.news().0.isDone); XCTAssertEqual(site.requests.filter { $0.hasSuffix(".zip") }.count, 300)
            XCTAssertTrue(s.spec(for: tip).cookies.contains { $0.name == "seen" }); XCTAssertTrue(s.spec(for: tip).cookies.contains { $0.name == "late" })
            s.stop()
        }
    }

    /// URLSession has a jar of its own, and another one as soon as there is something that it doesn't know.
    func testCookiesForURLSessionAndForOthers() async throws {
        let site = try PageServer(["/a": .init(body: Data("a".utf8), headers: ["Set-Cookie": "a=1; Path=/"]), "/b": .init(body: Data(), headers: ["Set-Cookie": "b=2; Path=/", "Location": "/c"], status: 302), "/c": html("c"), "/d": .init(body: Data("d".utf8), headers: ["Set-Cookie": "d=3; Path=/"])])
        func cookie(_ name: String, _ domain: String = "127.0.0.1") -> RequestSpec { RequestSpec(url: site.base, cookies: [.init(name: name, value: "0", domain: domain)]) }
        let c = Cookies(cookie("mine")), guide = Guide(cookie("mine"), Border(around: site.base, isLocal: { _ in false }, leadsHome: { _ in false }), c)
        func names() -> Set<String> { Set(c.all(for: site.base).map(\.name)) }
        func session() -> URLSession { URLSession(configuration: .download(jar: c.jar, proxy: nil, perHost: 2), delegate: guide, delegateQueue: nil) }
        func ask(_ s: URLSession, _ path: String) async throws { let (_, r) = try await s.data(from: site.base.appendingPathComponent(path)); c.keep(from: r as! HTTPURLResponse, by: s) }

        let first = session(), jar = c.jar
        try await ask(first, "a"); try await ask(first, "b")
        XCTAssertEqual(names(), ["mine", "a", "b"], "also what comes with a redirect")
        XCTAssertTrue(c.jar === jar, "it has got them by itself")
        XCTAssertEqual(site.cookies["/c"]?.last.map { Set($0.components(separatedBy: "; ")) }, ["mine=0", "a=1", "b=2"])
        c.add(RequestSpec(url: site.base)); XCTAssertTrue(c.jar === jar, "nothing new")
        // The browser says more, and what was under way comes back.
        c.add(cookie("late")); c.add(cookie("other", "elsewhere.example"))
        let second = session(); XCTAssertFalse(c.jar === jar)
        try await ask(second, "c")
        XCTAssertEqual(site.cookies["/c"]?.last.map { Set($0.components(separatedBy: "; ")) }, ["mine=0", "a=1", "b=2", "late=0"])
        let now = c.jar; try await ask(second, "b"); try await ask(first, "a"); XCTAssertTrue(c.jar === now, "nothing new")
        try await ask(first, "d"); XCTAssertFalse(c.jar === now, "the second one doesn't know what the first one was told")
        XCTAssertEqual(names(), ["mine", "a", "b", "late", "d"]); XCTAssertEqual(c.all.count, 6)
        [first, second].forEach { $0.invalidateAndCancel() }
    }

    /// "/unfurl?url=https://elsewhere/cat.jpg": the page has asked its own server for something about a picture on another one.
    func testNobodyElseHearsWhatTheBrowserSaid() async throws {
        let elsewhere = try PageServer(["/cat.jpg": file("image/jpeg", 50_000)]), away = elsewhere.base.absoluteString
        let site = try PageServer(["/": html("<title>Chat</title>"), "/unfurl?url=\(away)/cat.jpg": file("image/jpeg", 9000), "/unfurl?url=\(away)/gone.jpg": file("image/jpeg", 9000)]), page = URL(string: site.base.absoluteString + "/?room=secret")!
        let said = ["Authorization": "Basic " + base64("me:token"), "X-CSRF-Token": "abc", "Referer": page.absoluteString]
        let leads = ["cat", "gone"].map { Lead(url: URL(string: site.base.absoluteString + "/unfurl?url=\(away)/\($0).jpg")!, way: .request, headers: said) }
        let (_, left, _) = try await finish(finder(page, title: "Chat", leads))
        XCTAssertEqual(Set(elsewhere.requests), ["/cat.jpg", "/gone.jpg"])
        XCTAssertEqual(elsewhere.logins, [], "the key to the page's own server")
        XCTAssertEqual(elsewhere.referrers["/cat.jpg"], site.base.absoluteString + "/")
        XCTAssertEqual(left.first { $0.url.host == elsewhere.base.host && $0.url.path == "/cat.jpg" }?.request.headers, [:], "the download would do the same")
        // Where the picture isn't there, the page's own server has to do, and that one is asked as before.
        XCTAssertEqual(left.first { $0.url.path == "/unfurl" }?.request.headers["X-CSRF-Token"], "abc")
        XCTAssertEqual(site.logins, ["me:token"])
    }

    /// The page still has an old address of a video. By the time the browser plays it, it has got a new one.
    func testTheAddressThatTheBrowserUsed() async throws {
        let site = try PageServer(["/": html("<title>Film</title><video src='/film.mp4?expires=1&signature=old'></video>"), "/film.mp4?expires=2&signature=new": file("video/mp4", 60_000)]), page = site.base.appendingPathComponent("/")
        let f = finder(page), first = try await finish(f)
        XCTAssertEqual(first.left, [])
        f.add([Lead(url: URL(string: site.base.absoluteString + "/film.mp4?expires=2&signature=new")!, way: .file, headers: ["Accept": "video/*"])])
        var news: [Found] = []
        while true { let (p, n) = f.news(); news += n; if p.isDone { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(news.last.map { [$0.url.query, $0.request.url.query, $0.size.map(String.init)] }, ["expires=2&signature=new", "expires=2&signature=new", "60000"])
        XCTAssertEqual(news.last?.isGone, false)
    }

    /// Written somewhere in a page, an address can be anything. That the browser has played it or shows it is another matter.
    func testWhatWasOnlyMentionedBefore() async throws {
        let photo = file("image/jpeg"), ways: [Lead.Way] = [.file, .stream, .picture, .media, .frame, .request]
        let cdn = try PageServer(["/asset/0": file("video/mp4"), "/asset/1": text(Self.inner, "application/vnd.apple.mpegurl"), "/asset/2": photo, "/asset/3": file("video/mp4", 40_000), "/asset/4": html("<video src=/inside.mp4></video>"), "/inside.mp4": file("video/mp4"),
                                  "/asset/5": text(Self.inner.replacingOccurrences(of: ".ts", with: "b.ts"), "text/plain")])
        func leads(_ ways: [Lead.Way]) -> [Lead] { ways.enumerated().map { Lead(url: cdn.base.appendingPathComponent("asset/\($0)"), way: $1) } }
        let site = try PageServer(["/": html("<title>Shop</title><script>x=[\(leads(ways).map { "'\($0.url)'" }.joined(separator: ","))]</script>")])
        let f = finder(site.base.appendingPathComponent("/")), before = try await finish(f)
        XCTAssertEqual(before.left, [])
        XCTAssertEqual(cdn.requests, [], "nothing says what they are")
        f.add(leads(ways))
        let after = try await finish(f)
        XCTAssertEqual(Set(after.left.map(\.url.path)), ["/asset/0", "/asset/1", "/asset/2", "/asset/3", "/asset/5", "/inside.mp4"])
        XCTAssertEqual(cdn.requests.sorted(), ["/asset/0", "/asset/1", "/asset/2", "/asset/3", "/asset/4", "/asset/5", "/inside.mp4"])
        f.add(leads(ways) + leads(ways.map { _ in .request }) + leads(ways.map { _ in .link }))
        _ = try await finish(f)
        XCTAssertEqual(cdn.requests.count, 7, "asked twice")

        // The same on a page that is read here: a link, and further down what it leads to.
        let page = try PageServer(["/": html("<title>Page</title><a href=/view/1>Large</a><a href=/view/2>Alone</a><img src=/view/1><img src=/view/2>"), "/view/1": photo, "/view/2": photo])
        let (_, shown, _) = try await finish(finder(page.base.appendingPathComponent("/")))
        XCTAssertEqual(shown.map(\.url.path).sorted(), ["/view/1", "/view/2"])
        // Its script has fetched some data, and there is a link to that as well.
        let data = try PageServer(["/": html("<title>Numbers</title><a href=/data.json>Download</a>"), "/data.json": text("{\"a\":1}", "application/json")])
        let (_, files, _) = try await finish(finder(data.base.appendingPathComponent("/"), [Lead(url: data.base.appendingPathComponent("data.json"), way: .request)]))
        XCTAssertEqual(files.map(\.name), ["data.json"])
    }

    /// What is left out on purpose stays out, however it comes back.
    func testWhatStaysOut() async throws {
        let photo = file("image/jpeg"), site = try PageServer(["/": html("<title>P</title><img src=/p/a81f0c.jpg srcset='/p/a81f0c.jpg 300w, /p/5d90cb.jpg 1200w'>"), "/p/a81f0c.jpg": photo, "/p/5d90cb.jpg": photo, "/asset/1": file("video/mp4")]), page = site.base.appendingPathComponent("/")
        let f = finder(page, visitor: RequestSpec(url: page, cookies: [.init(name: "login", value: "x", domain: "127.0.0.1")])), first = try await finish(f)
        XCTAssertEqual(first.left.map(\.url.path), ["/p/5d90cb.jpg"])
        // A smaller size of a picture, and the page itself.
        f.add([Lead(url: site.base.appendingPathComponent("p/a81f0c.jpg"), way: .picture)] + [Lead.Way.frame, .media, .file, .stream].map { Lead(url: page, way: $0) })
        let more = try await finish(f)
        XCTAssertEqual(more.left, [])
        XCTAssertEqual(site.requests.sorted(), ["/", "/p/5d90cb.jpg"])
        // What an advert says about the page's own website is asked for without the user's login, also the second time.
        let advert = URL(string: "https://ads.example.net/frame")!, mine = site.base.appendingPathComponent("asset/1")
        f.add([Lead(url: mine, way: .mention, page: advert)])
        let none = try await finish(f)
        XCTAssertEqual(none.left, [])
        f.add([Lead(url: mine, way: .file, page: advert)])
        let played = try await finish(f)
        XCTAssertEqual(played.left.map(\.url), [mine])
        XCTAssertEqual(site.cookies["/asset/1"], [""])
    }

    func testGoesOnWithMoreLeads() async throws {
        let site = try PageServer(["/": html("<a href=/one.zip>1</a>"), "/one.zip": file("application/zip"), "/two.zip": file("application/zip", 40_000)])
        let f = finder(site.base.appendingPathComponent("/"))
        f.add([Lead(url: site.base.appendingPathComponent("zero.zip"), way: .link)]) // not there, and added before it has begun
        let first = try await finish(f)
        XCTAssertEqual(first.left.map(\.name), ["one.zip"])
        f.add([Lead(url: site.base.appendingPathComponent("two.zip"), way: .link), Lead(url: site.base.appendingPathComponent("one.zip"), way: .link, text: "Again")])
        XCTAssertFalse(f.news().0.isDone)
        var news: [Found] = []
        while !f.news().0.isDone { try await Task.sleep(for: .milliseconds(10)) }
        f.add([Lead(url: site.base.appendingPathComponent("two.zip"), way: .link, text: "Two")])
        while true { let (p, n) = f.news(); news += n; if p.isDone { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(news.last?.title, "Two", "the same file, but now with a title")
        XCTAssertEqual(news.last?.size, 40_000)
        XCTAssertEqual(site.requests.filter { $0 == "/two.zip" }.count, 1)
    }

    // MARK: What the server says

    func testBelievesTheServer() async throws {
        let site = try PageServer([
            "/": html("""
            <title>Clouds</title><a href=/film.mp4>A</a><a href=/photo.jpg>B</a><a href=/gone.zip>C</a><a href=/login.pdf>D</a><video src=/tiny.mp4></video><a href=/letter.docx>E</a><a href=/file/12>Download</a><a href=/song.mp4>F</a>
            <a href=/api.mp4>G</a><a href=/latest.dmg>H</a><a href=/get/latest download>I</a><img src=/dot.png><img src=/icon.png width=16 height=16><img src=/icons/fast.png>
            """),
            "/film.mp4": file("application/pdf"), "/photo.jpg": file("image/webp"), "/login.pdf": html("Please sign in"), "/tiny.mp4": file("video/mp4", 900), "/letter.docx": file("application/zip"), "/song.mp4": file("audio/mp4"), "/dot.png": file("image/png", 90),
            "/api.mp4": text("{}", "application/json"), "/file/12": file("application/octet-stream", 5000, ["Content-Disposition": "attachment; filename*=UTF-8''B%C3%BCro.xlsx"]), "/icon.png": file("image/png"), "/icons/fast.png": file("image/png"),
            "/latest.dmg": .init(body: Data(), headers: ["Location": "/app-1.2.dmg"], status: 302), "/get/latest": .init(body: Data(), headers: ["Location": "/app-1.2.dmg"], status: 302), "/app-1.2.dmg": file("application/x-apple-diskimage"),
        ])
        let (progress, left, gone) = try await finish(finder(site.base.appendingPathComponent("/")))
        XCTAssertEqual(Set(left.map { "\($0.kind) \($0.name)" }), ["document film.pdf", "picture photo.webp", "document letter.docx", "document Büro.xlsx", "audio song.m4a", "program latest.dmg"])
        // If the second link to the latest one is answered first, it is there for a moment.
        XCTAssertEqual(Set(gone.filter { $0.heir == nil }.map(\.url.lastPathComponent)), ["gone.zip", "login.pdf", "tiny.mp4", "api.mp4", "dot.png"])
        XCTAssertFalse(site.requests.contains("/icon.png") || site.requests.contains("/icons/fast.png"), "icons aren't worth asking about")
        XCTAssertNil(progress.problem)
        let (none, nothing, _) = try await finish(finder(site.base.appendingPathComponent("missing")))
        XCTAssertEqual(none.problem, DownloadError.http(404).message)
        XCTAssertTrue(nothing.isEmpty)
        let (_, itself, _) = try await finish(finder(site.base.appendingPathComponent("letter.docx")))
        XCTAssertEqual(itself.map(\.name), ["letter.docx"], "the address is a file and not a page")
    }

    /// The address says that it is a film, or the page does, and what comes is a playlist.
    func testAPlaylistThatIsCalledAFilm() async throws {
        let list = "application/vnd.apple.mpegurl"
        let site = try PageServer(["/": html("<title>Rain</title><video src='/hls?file=movie.mp4'></video><video><source src='/play/7' type='video/mp4'></video><video src='/get?file=clip.mp4'></video>"), "/hls?file=movie.mp4": text(Self.inner, list),
                                   "/play/7": text(Self.master, list), "/play/720.m3u8": text(Self.inner, list), "/get?file=clip.mp4": file("video/mp4")])
        func at(_ path: String) -> URL { URL(string: site.base.absoluteString + path)! }
        let f = finder(at("/")), (progress, left, _) = try await finish(f)
        XCTAssertEqual(Set(left.map { [$0.url.path] + $0.choices.map(\.label) }), [["/hls", "Video"], ["/play/7", "720p", "360p"], ["/get"]])
        XCTAssertTrue(left.allSatisfy { $0.kind == .video && $0.name.hasSuffix(".mp4") }, "\(left.map(\.name))")
        XCTAssertNil(progress.note)
        // Nothing brings the film back that it isn't.
        f.add([Lead(url: at("/hls?file=movie.mp4"), way: .file, headers: ["Accept": "video/*"]), Lead(url: at("/play/7"), way: .link, text: "Play")], cookies: [.init(name: "login", value: "x", domain: "127.0.0.1")])
        let (_, more, _) = try await finish(f)
        XCTAssertTrue(more.allSatisfy { find in left.contains { $0.id == find.id } }, "\(more.map(\.name))")
    }

    func testListsEveryFileOnce() async throws {
        let photo = file("image/jpeg")
        let site = try PageServer([
            "/": html("""
            <a href=/a.zip>A</a><a href='/a.zip#top'>A</a><a href='/a.zip?utm_source=mail&utm_medium=x'>A</a><a href='/a.zip?expires=9&signature=abc'>A</a><script>x="http://127.0.0.1:PORT/a.zip"</script><a href='/dl.php?f=1'>1</a><a href='/dl.php?f=2'>2</a>
            <img src=/p/cat-300x200.jpg><img src=/p/cat-1200x800.jpg><img src='/p/dog.jpg?w=100'><img src='/p/dog.jpg?w=900'><a href=/p/bird-large.jpg><img src=/p/bird-thumb.jpg></a><img src=/wp-content/uploads/fish-150x150.jpg><img src=/wp-content/uploads/crab-150x150.jpg>
            """), "/a.zip": file("application/zip"), "/dl.php?f=1": file("application/zip"), "/dl.php?f=2": file("application/zip"), "/p/cat-300x200.jpg": photo, "/p/cat-1200x800.jpg": photo, "/p/dog.jpg?w=100": photo, "/p/dog.jpg?w=900": photo,
            "/p/bird-large.jpg": photo, "/p/bird-thumb.jpg": photo, "/wp-content/uploads/fish-150x150.jpg": photo, "/wp-content/uploads/fish.jpg": photo, "/wp-content/uploads/crab-150x150.jpg": photo,
        ])
        let (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")))
        XCTAssertEqual(left.map(\.url.lastPathComponent).sorted(), ["a.zip", "bird-large.jpg", "cat-1200x800.jpg", "crab-150x150.jpg", "dl.php", "dl.php", "dog.jpg", "fish.jpg"], "\(left.map(\.name))")
        XCTAssertEqual(left.first { $0.name == "dog.jpg" }?.url.query, "w=900")
        XCTAssertEqual(left.first { $0.name.hasPrefix("cat") }?.detail, "1200 × 800")
        XCTAssertEqual(left.first { $0.name == "fish.jpg" }?.picture?.lastPathComponent, "fish-150x150.jpg")
        XCTAssertEqual(left.first { $0.name.hasPrefix("bird") }?.picture?.lastPathComponent, "bird-thumb.jpg")
    }

    /// Several links lead to the same file, and only one of them stays in the list. Which one and what it says must not depend on who is answered first.
    func testWhoeverIsAnsweredFirst() async throws {
        let files = try PageServer(["/app-1.2.dmg": file("application/x-apple-diskimage"), "/marsh.jpg": file("image/jpeg"), "/clip.mp4": file("video/mp4")]), words = "Version 1.2 for Mac"
        func moved(_ wait: Int, to name: String = "app-1.2.dmg") -> PageServer.Reply { .init(body: Data(), headers: ["Location": "\(files.base)/\(name)"], status: 302, wait: Double(wait) * 0.06) }
        // Those with a file's name are in the list at once. The others only are when it is clear what they lead to, and then the first on the page stays.
        for (links, stays) in [(["/latest.dmg", "/download/1"], 0), (["/download/1", "/latest.dmg"], 1), (["/latest.dmg", "/newest.dmg"], 0), (["/download/1", "/download/2"], 0),
                               (["/download/1", "/latest.dmg", "/download/2", "/newest.dmg"], 1), (["/download/1", "/download/2", "/download/3"], 0), (["/a.jpg", "/b.jpg"], 0)] {
            for waits in [[0, 1, 2, 3], [3, 2, 1, 0], [1, 3, 0, 2]] {
                var replies = ["/": html("<title>Clouds</title>" + links.enumerated().map { "<a href='\($1)'>\($0 == 0 ? "Download" : words)</a>" }.joined())]
                for (link, wait) in zip(links, waits) { replies[link] = moved(wait, to: link.hasSuffix(".jpg") ? "marsh.jpg" : "app-1.2.dmg") }
                let site = try PageServer(replies), (_, left, gone) = try await finish(finder(site.base.appendingPathComponent("/"))), name = links[stays].contains(".") ? String(links[stays].dropFirst()) : "app-1.2.dmg"
                XCTAssertEqual(left.map { [$0.url.path, $0.request.url.path, $0.title, $0.name] }, [[links[stays], links[stays], words, name]], "\(links), \(waits)")
                // What is ticked goes from one to the next, and ends up there.
                let heirs = Dictionary(uniqueKeysWithValues: gone.map { ($0.id, $0.heir) })
                XCTAssertTrue(gone.allSatisfy { var id = $0.id; while let next = heirs[id] ?? nil { id = next }; return id == left.first?.id }, "\(links), \(waits): \(heirs)")
            }
        }
        // If the engine has the file for one of its videos, that stands for both of them.
        for waits in [[0, 1], [1, 0]] {
            let site = try PageServer(["/": html("<title>Item</title><video src=/latest.mp4></video><video src=/play/1></video>"), "/latest.mp4": moved(waits[0], to: "clip.mp4"), "/play/1": moved(waits[1], to: "clip.mp4")]), urls = ["\(files.base)/clip.mp4", "https://cdn.example/hd.mp4"]
            let (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")) { _, _, _ in Self.film("7", "Film", heights: [360, 1080], at: "https://tube.example/7", urls: urls) })
            XCTAssertEqual(left.map(\.url.absoluteString), ["https://tube.example/7"], "\(waits)")
        }
        // What the page names itself stays, and not what an advert does. That one is asked for without the user's login.
        for waits in [[0, 1], [1, 0]] {
            let site = try PageServer(["/": html("<title>Clouds</title>"), "/download/1": moved(waits[0]), "/download/2": moved(waits[1])]), page = site.base.appendingPathComponent("/")
            let leads = [Lead(url: site.base.appendingPathComponent("download/1"), way: .link, text: "Download", page: URL(string: "https://ads.example.net/frame")!), Lead(url: site.base.appendingPathComponent("download/2"), way: .link, text: words)]
            let (_, left, _) = try await finish(finder(page, leads, visitor: RequestSpec(url: page, cookies: [.init(name: "login", value: "x", domain: "127.0.0.1")])))
            XCTAssertEqual(left.map { [$0.url.path, $0.request.cookies.first?.name] }, [["/download/2", "login"]], "\(waits)")
            XCTAssertEqual([site.cookies["/download/1"], site.cookies["/download/2"]], [[""], ["login=x"]])
        }
    }

    func testRiskyAddressesAreListedAndLeftAlone() async throws {
        let site = try PageServer(["/": html("<a href='/delete/photo.jpg'>x</a><a href='/files/remove?name=a.pdf'>y</a><a href='/logout'>z</a><iframe src='/cancel/order'></iframe><a href=/photo.jpg>ok</a><script>fetch('/api/video/delete')</script>"), "/photo.jpg": file("image/jpeg")])
        let (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")))
        XCTAssertEqual(left.map(\.url.path), ["/delete/photo.jpg", "/photo.jpg"])
        XCTAssertEqual(left.map(\.size), [nil, 30_000])
        XCTAssertEqual(Set(site.requests), ["/", "/photo.jpg"])
        // The browser is on such a page. Loading it once more could cancel something.
        let shop = try PageServer(["/order/cancel": html("<a href=/a.zip>a</a>"), "/b.zip": file("application/zip")])
        let order = shop.base.appendingPathComponent("order/cancel"), browser = RequestSpec(url: order, userAgent: "Browser")
        let (_, found, _) = try await finish(finder(order, [Lead(url: shop.base.appendingPathComponent("b.zip"), way: .link)], visitor: browser))
        XCTAssertEqual(found.map(\.name), ["b.zip"])
        XCTAssertEqual(shop.requests, ["/b.zip"])
        // "Your order has been cancelled", and nothing else that it could pass on.
        _ = try await finish(finder(order, [], visitor: browser))
        XCTAssertEqual(shop.requests, ["/b.zip"])
        // If the browser doesn't have it open, there is nobody to say what is on it, and the user has asked for it. This can
        // also be a link that was meant to be a download, and that one has the browser's cookies.
        _ = try await finish(finder(order, visitor: browser))
        XCTAssertEqual(shop.requests, ["/b.zip", "/order/cancel", "/a.zip"])
    }

    // MARK: Hostile pages

    func testStaysOutOfTheUsersNetwork() async throws {
        let router = try PageServer(["/admin.zip": file("application/zip"), "/reboot": html("ok"), "/v.m3u8": text(Self.inner, "application/vnd.apple.mpegurl"), "/page.html": html("<a href=/x.zip>x</a>")])
        let inside = "http://localhost:\(router.base.port!)"
        nonisolated(unsafe) var asked: [URL] = []
        let site = try PageServer([
            "/": html("<a href='\(inside)/admin.zip'>x</a><iframe src='\(inside)/page.html'></iframe><iframe src='\(inside)/embed/player'></iframe><video src='\(inside)/v.m3u8'></video><script src='\(inside)/a.js'></script><a href=/trick.zip>y</a><a href=/fine.zip>z</a><script>a='\(inside)/admin.zip';b='/list.m3u8'</script><a href='ftp://127.0.0.1/x.zip'>f</a><a href='ftp://localhost/y.zip'>g</a>"),
            "/trick.zip": .init(body: Data(), headers: ["Location": "\(inside)/admin.zip"], status: 302), "/fine.zip": file("application/zip"), "/plain": html("<a href=/fine.zip>z</a>"),
            "/list.m3u8": text("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=9,RESOLUTION=640x360\n\(inside)/v.m3u8", "application/vnd.apple.mpegurl"),
        ])
        let engine: ContentFinder.Reader = { url, _, _ in
            asked.append(url)
            return ["_type": "playlist", "entries": [["_type": "url", "ie_key": "Youtube", "id": "abcdefghijk", "url": inside + "/watch", "title": "Trick"]]]
        }
        let (_, left, gone) = try await finish(finder(site.base.appendingPathComponent("/"), [Lead(url: URL(string: inside + "/reboot")!, way: .request)], engine: engine))
        XCTAssertEqual(Set(left.map(\.name)), ["fine.zip", "x.zip"])
        XCTAssertEqual(gone.map(\.name), ["trick.zip"])
        XCTAssertEqual(asked, [], "it would have gone there")
        let plain = site.base.appendingPathComponent("plain"), (_, more, _) = try await finish(finder(plain, engine: engine))
        XCTAssertEqual(asked, [plain])
        XCTAssertEqual(more.map(\.name), ["fine.zip"], "nor does its answer count")
        XCTAssertEqual(router.requests, [], "a page on the internet reached the user's own network")

        // A page that is in there itself may do that.
        let home = try PageServer(["/": html("<a href='\(inside)/admin.zip'>x</a>")])
        let (_, own, _) = try await finish(finder(URL(string: "http://localhost:\(home.base.port!)/")!))
        XCTAssertEqual(own.map(\.name), ["admin.zip"])
    }

    /// The engine goes wherever a page leads it, and knows nothing of the user's own network. So it is only asked about pages
    /// that don't lead there.
    func testTheEngineOnlySeesHarmlessPages() async throws {
        let inside = "http://localhost:9", moved = PageServer.Reply(body: Data(), headers: ["Location": inside + "/reboot"], status: 302)
        let harmful = ["<video><source src='\(inside)/v' type='application/x-mpegURL'></video>", "<iframe src='\(inside)/page'></iframe>", "<meta property='og:video' content='\(inside)/v'>", "<embed src='\(inside)/v'>", "<meta http-equiv='Refresh' content='0;url=\(inside)/reboot'>",
                       "<script type='application/ld+json'>[{\"video\":{\"contentUrl\":\"\(inside.replacingOccurrences(of: "/", with: "\\/"))\\/v\"}}]</script>", "<script>play('\(inside)/live.m3u8')</script>", "<video src='http://sneaky.example/v'></video>", (1...60).map { "<video src='http://s\($0).example/v'></video>" }.joined(),
                       // To the engine, a comment or a script is like everything else.
                       "<!-- <meta http-equiv=\"refresh\" content=\"0; url=\(inside)/reboot\"> -->", "<script>var s = '<meta name=\"twitter:player\" content=\"\(inside)/page\">'</script>", "<p title='<META content=\"0;URL=\(inside)/reboot\" http-equiv=\"refresh\">'>Hello</p>", "<meta id='twitter:player' content='http://sneaky.example/page'>"]
        // A link is no more than that, and neither is what a page says about somebody's own Mac.
        let harmless = ["<a href='\(inside)/admin'>Your router</a><p>Then open \(inside)/ in your browser.</p><video src=/v.mp4></video>", "<iframe src=/player/bad></iframe><iframe src=/player/moved></iframe><iframe src=/player/good></iframe><iframe src=/player/shy></iframe>",
                        // Some forget to change these when their site leaves their own Mac.
                        "<meta property='og:url' content='\(inside)/'><!-- <meta property='og:image' content='\(inside)/video.png'> --><meta name='twitter:player' content='/player/good'>"]
        var replies = ["/moved": moved, "/player/moved": moved, "/player/bad": html(harmful[0]), "/player/good": html("x"), "/player/shy": .init(body: Data(), status: 403), "/shy": .init(body: Data(), status: 403)]
        for (n, body) in harmful.enumerated() { replies["/harmful/\(n)"] = html(body) }
        for (n, body) in harmless.enumerated() { replies["/harmless/\(n)"] = html(body) }
        let site = try PageServer(replies), engine = Engine { _, _ in throw Engine.nothing }
        func asked(_ path: String, isInside: Bool = false) async throws -> [String] {
            let page = URL(string: site.base.absoluteString + path)!, before = engine.asked.count
            _ = try await finish(ContentFinder(page: page, border: Border(around: page, isLocal: { $0 == "localhost" || isInside }, leadsHome: { $0 == "sneaky.example" })) { p, _, o in try await engine.read(p, o) })
            return engine.asked.dropFirst(before).map(\.path).sorted()
        }
        for n in harmful.indices { let list = try await asked("/harmful/\(n)"); XCTAssertEqual(list, [], harmful[n]) }
        for (path, expected) in [("/moved", []), ("/shy", ["/shy"]), ("/harmless/0", ["/harmless/0"]), ("/harmless/1", ["/harmless/1", "/player/good", "/player/shy"]), ("/harmless/2", ["/harmless/2", "/player/good"])] { let list = try await asked(path); XCTAssertEqual(list, expected, path) }
        let own = try await asked("/harmful/0", isInside: true)
        XCTAssertEqual(own, ["/harmful/0"], "a page that is in there itself")

        // The same goes for the button on a video.
        for (path, expected) in [("/harmful/0", false), ("/harmful/3", false), ("/moved", false), ("/shy", true), ("/harmless/0", true)] {
            let page = URL(string: site.base.absoluteString + path)!, border = Border(around: page, isLocal: { $0 == "localhost" }, leadsHome: { _ in false })
            let isShown = await MediaInspector.isForEngine(page, as: RequestSpec(url: page), proxy: nil, border)
            XCTAssertEqual(isShown, expected, path)
        }
    }

    /// To an ad blocker for a whole network, everything on its list is at 0.0.0.0. That is no reason to give up a page with a video on it.
    func testFramesThatABlockerHasTakenOut() async throws {
        func frame(_ address: String) -> PageServer.Reply { html("<title>Blog</title><noscript><iframe src='\(address)'></iframe></noscript>") }
        let site = try PageServer(["/tags": frame("https://www.googletagmanager.com/ns.html?id=GTM-1"), "/banner": frame("https://banner.example/1"), "/router": frame("https://router.example/1"), "/ads": frame("https://ads.router.example/1"), "/number": frame("http://0.0.0.0:8080/1"),
                                   "/video": html("<iframe src='https://banner.example/1'></iframe><video src='https://banner.example/v'></video>"), "/later": html("<title>Blog</title><iframe data-src='https://banner.example/1'></iframe>"),
                                   // These aren't frames, but where the page itself goes, and its video.
                                   "/gone": html("<title>Blog</title><meta http-equiv='refresh' content='0; url=https://banner.example/1'>"), "/player": html("<title>Blog</title><meta name='twitter:player' content='https://banner.example/1'>")])
        for (path, isFine) in [("/tags", true), ("/banner", true), ("/router", false), ("/ads", false), ("/number", false), ("/video", false), ("/later", true), ("/gone", false), ("/player", false)] {
            let page = site.base.appendingPathComponent(path), engine = Engine { _, _ in Self.film("7", "Rain", heights: [720], at: "https://tube.example/7") }
            func border() -> Border { Border(around: page, isLocal: { $0 != "127.0.0.1" && ContentFinder.isLocal($0) }, leadsHome: { !["127.0.0.1", "tube.example", "img.example"].contains($0) }, leadsNowhere: { ["www.googletagmanager.com", "banner.example"].contains($0) }) }
            let isShown = await MediaInspector.isForEngine(page, as: RequestSpec(url: page), proxy: nil, border())
            XCTAssertEqual(isShown, isFine, path)
            let (_, left, _) = try await finish(ContentFinder(page: page, border: border()) { p, _, o in try await engine.read(p, o) })
            XCTAssertEqual(left.map(\.name), isFine ? ["Rain.mp4"] : [], path)
            let mayFetch = await border().mayPass(URL(string: "https://banner.example/1")!)
            XCTAssertFalse(mayFetch, "macOS takes 0.0.0.0 for this Mac")
        }
    }

    func testManyPictures() async throws {
        var files: [String: PageServer.Reply] = ["/film.mp4": file("video/mp4")]
        for n in 1...300 { files["/p/\(n).jpg"] = file("image/jpeg", 2000 + n) }
        files["/"] = html((1...300).map { "<img src=/p/\($0).jpg alt='Number \($0)'>" }.joined() + "<a href=/film.mp4>Film</a>")
        let site = try PageServer(files), begun = Date()
        let (_, left, gone) = try await finish(finder(site.base.appendingPathComponent("/")))
        XCTAssertEqual(left.count, 301)
        XCTAssertTrue(gone.isEmpty)
        XCTAssertEqual(left.first { $0.name == "7.jpg" }?.size, 2007)
        XCTAssertEqual(left.first { $0.name == "7.jpg" }?.title, "Number 7")
        XCTAssertLessThan(try XCTUnwrap(site.requests.firstIndex(of: "/film.mp4")), 12, "videos are asked about first")
        XCTAssertLessThan(Date().timeIntervalSince(begun), 15)
    }

    func testStoppingInTheMiddle() async throws {
        var files: [String: PageServer.Reply] = [:]
        for n in 1...400 { files["/p/\(n).jpg"] = file("image/jpeg") }
        files["/"] = html((1...400).map { "<img src=/p/\($0).jpg>" }.joined())
        let site = try PageServer(files)
        nonisolated(unsafe) var wasTold = false
        var f: ContentFinder? = finder(site.base.appendingPathComponent("/")) { _, _, _ in
            do { try await Task.sleep(for: .seconds(60)) } catch { wasTold = true; throw error }
            return [:]
        }
        f?.start()
        while site.requests.count < 20 { try await Task.sleep(for: .milliseconds(5)) }
        let begun = Date()
        f?.stop()
        XCTAssertLessThan(Date().timeIntervalSince(begun), 0.1)
        XCTAssertTrue(f!.news().0.isDone)
        XCTAssertEqual(f!.news().0.doing, "")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(wasTold, "the engine went on")
        let count = site.requests.count
        XCTAssertLessThan(count, 100)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(site.requests.count, count, "it went on asking")
        XCTAssertLessThanOrEqual(f!.news().1.count, 16, "answers that had just arrived aren't thrown away")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(f!.news().1.isEmpty)

        // It can go on from there.
        let (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")))
        XCTAssertEqual(left.count, 400)
        f?.start()
        while site.requests.count < count + 420 { try await Task.sleep(for: .milliseconds(5)) }
        // Nobody says stop when the window simply goes away.
        f = nil
        try await Task.sleep(for: .milliseconds(300))
        let last = site.requests.count
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(site.requests.count, last)
    }
    // MARK: The video engine

    /// Stands in for yt-dlp, and notes what it is asked.
    private final class Engine: @unchecked Sendable {
        private let lock = NSLock(), answer: @Sendable (URL, [String]) throws -> [String: Any]
        private var log: [(URL, [String])] = [], active = 0, most = 0
        var asked: [URL] { lock.withLock { log.map(\.0) } }
        var options: [[String]] { lock.withLock { log.map(\.1) } }
        var atOnce: Int { lock.withLock { most } }
        init(_ answer: @escaping @Sendable (URL, [String]) throws -> [String: Any]) { self.answer = answer }
        func read(_ page: URL, _ options: [String]) async throws -> [String: Any] {
            lock.withLock { log.append((page, options)); active += 1; most = max(most, active) }
            defer { lock.withLock { active -= 1 } }
            try await Task.sleep(for: .milliseconds(20))
            return try answer(page, options)
        }
        static let nothing = EngineRoom.Problem(text: "nothing", isUnknownPage: true)
    }
    private static func film(_ id: String, _ title: String, heights: [Int], at page: String, urls: [String] = [], seconds: Double = 95) -> [String: Any] {
        ["id": id, "extractor_key": "Tube", "title": title, "duration": seconds, "webpage_url": page, "thumbnails": [["url": "https://img.example/s.jpg", "width": 120], ["url": "https://img.example/m.jpg", "width": 480], ["url": "https://img.example/l.jpg", "width": 1920]],
         "formats": heights.enumerated().map { i, h in ["format_id": "v\(h)", "vcodec": "avc1", "acodec": "mp4a", "ext": "mp4", "height": h, "filesize": h * 1000, "url": i < urls.count ? urls[i] : "https://cdn.example/\(id)-\(h)", "protocol": "https"] }]
    }

    func testOneVideoFromTheEngine() async throws {
        let site = try PageServer(["/": html("<title>Some page</title>")]), page = site.base.appendingPathComponent("/")
        let engine = Engine { _, _ in Self.film("7", "Rain / Storm", heights: [360, 1080], at: "https://tube.example/7") }
        let (_, left, _) = try await finish(finder(page) { p, _, o in try await engine.read(p, o) })
        let film = try XCTUnwrap(left.first)
        XCTAssertEqual(left.count, 1)
        XCTAssertEqual(film.name, "Rain - Storm.mp4")
        XCTAssertEqual(film.title, "Rain / Storm")
        XCTAssertEqual(film.detail, "1:35")
        XCTAssertEqual(film.picture?.lastPathComponent, "m.jpg")
        XCTAssertEqual(film.choices.map(\.label), ["1080p", "360p", "Audio only"])
        XCTAssertEqual(film.size, 1_080_000)
        XCTAssertEqual(film.url.absoluteString, "https://tube.example/7")
        guard case .tool(let asked, _, _, _)? = film.choices.first?.source else { return XCTFail("not for the engine") }
        XCTAssertEqual(asked, page, "the page that has proved to work")
        XCTAssertTrue(engine.options[0].contains("--flat-playlist"))
    }

    func testPlaylists() async throws {
        let site = try PageServer(["/list": html("x"), "/short": html("x")])
        @Sendable func entry(_ n: Int) -> [String: Any] { ["_type": "url", "ie_key": "Tube", "id": "v\(n)", "url": "https://tube.example/watch/\(n)", "title": "Part \(n)", "duration": 60 + n, "thumbnails": [["url": "https://img.example/\(n).jpg"]]] }
        let engine = Engine { page, _ in
            if page.path == "/list" { return ["_type": "playlist", "title": "All", "entries": [["_type": "playlist", "entries": (1...400).map(entry)], NSNull(), ["_type": "playlist", "entries": (300...600).map(entry)]] as [Any]] }
            if page.path == "/short" { return ["_type": "playlist", "entries": [entry(1), entry(2), ["_type": "url", "ie_key": "Soundcloud", "id": "s", "url": "https://sound.example/s", "title": "Song"]]] }
            if page.path == "/watch/2" { throw EngineRoom.Problem(text: "Private video") }
            return Self.film("v" + page.lastPathComponent, "\(page.lastPathComponent), in full", heights: [720, 480], at: page.absoluteString)
        }
        let long = try await finish(finder(site.base.appendingPathComponent("list")) { p, _, o in try await engine.read(p, o) })
        XCTAssertEqual(long.left.count, 500)
        XCTAssertEqual(Set(long.left.map(\.url)).count, 500, "every video once")
        XCTAssertEqual(engine.asked.count, 1, "asking about each would take minutes")
        XCTAssertEqual(long.left[0].name, "Part 1.mp4")
        XCTAssertEqual(long.left[0].detail, "1:01")
        XCTAssertEqual(long.left[0].picture?.lastPathComponent, "1.jpg")
        XCTAssertEqual(long.left[0].choices.map(\.label), ["Best quality", "1080p", "720p", "480p", "Audio only"])
        for c in long.left[0].choices {
            guard case .tool(let page, _, let quality, let ext)? = c.source else { return XCTFail("not for the engine") }
            XCTAssertEqual(page.absoluteString, "https://tube.example/watch/1")
            XCTAssertEqual(quality, ["Best quality": "max", "1080p": "max1080", "720p": "max720", "480p": "max480", "Audio only": "audio"][c.label])
            XCTAssertEqual(ext, c.ext)
        }

        // A few can be asked about one by one.
        let short = try await finish(finder(site.base.appendingPathComponent("short")) { p, _, o in try await engine.read(p, o) })
        XCTAssertEqual(short.left.map(\.name), ["1, in full.mp4", "s, in full.mp4"])
        XCTAssertEqual(short.left[0].choices.map(\.label), ["720p", "480p", "Audio only"])
        XCTAssertEqual(short.gone.map(\.name), ["Part 2.mp4"], "nobody can have that one")
    }

    /// All videos of a post have its address. The best picture comes without its sound, and the site says nothing about what is in the other files.
    func testAPostWithSeveralVideos() async throws {
        let site = try PageServer(Dictionary(uniqueKeysWithValues: ["/post", "/1-both.mp4", "/1-picture.mp4", "/2-both.mp4", "/2-picture.mp4", "/3-low.m4a", "/3-high.m4a"].map { ($0, $0 == "/post" ? html("<title>Post</title>") : file($0.hasSuffix("m4a") ? "audio/mp4" : "video/mp4")) })), base = site.base.absoluteString
        @Sendable func item(_ n: Int, _ formats: [(String, String?, String?)]) -> [String: Any] {
            ["id": "s\(n)", "extractor_key": "Instagram", "title": "Item \(n)", "webpage_url": "https://insta.example/p/1", "formats": formats.map { id, v, a in ["format_id": id, "vcodec": v ?? NSNull(), "acodec": a ?? NSNull(), "ext": (id as NSString).pathExtension, "protocol": "https", "url": "\(base)/\(n)-\(id)"] as [String: Any] }]
        }
        let film: [(String, String?, String?)] = [("sound.m4a", "none", "mp4a"), ("both.mp4", nil, nil), ("picture.mp4", "vp9", "none")]
        let (_, left, _) = try await finish(finder(site.base.appendingPathComponent("post")) { _, _, _ in ["webpage_url": "https://insta.example/p/1", "entries": [item(1, film), NSNull(), item(2, film), item(3, [("low.m4a", "none", "mp4a"), ("high.m4a", "none", "mp4a")])] as [Any]] })
        XCTAssertEqual(left.map(\.url.lastPathComponent), ["1-both.mp4", "2-both.mp4", "3-high.m4a"])
    }

    /// There is an end to what is listed. If a playlist, a channel or a podcast goes on after that, the window says so.
    func testLongListsSayThatThereIsMore() async throws {
        func feed(_ count: Int, _ type: String = "audio/mpeg", _ ending: String = "mp3") -> PageServer.Reply { text("<rss><channel>" + (1...count).map { "<item><title>Part \($0)</title><enclosure url='/\($0).\(ending)' length='7000000' type='\(type)'/></item>" }.joined() + "</channel></rss>", "application/rss+xml") }
        // Nobody answers for the others, so they are soon left alone.
        let songs = "/song.mp3\n" + (2...501).map { "http://[::1]:1/\($0).mp3\n" }.joined()
        func page(_ link: String) -> PageServer.Reply { html("<title>Show</title>" + link) }
        func links(_ count: Int) -> String { (1...count).map { "<a href='https://youtu.be/\(String(format: "%011d", $0))'>Part \($0)</a>" }.joined() }
        let rss = "<link rel=alternate type='application/rss+xml' href="
        let site = try PageServer(["/list": page(""), "/podcast": page(rss + "/500.rss>"), "/old-podcast": page(rss + "/501.rss>"), "/news": page(rss + "/news.rss>"), "/500.rss": feed(500), "/501.rss": feed(501), "/news.rss": feed(600, "image/jpeg", "jpg"),
                                   "/radio": page("<a href=/500.m3u>Play</a>"), "/old-radio": page("<a href=/501.m3u>Play</a>"), "/500.m3u": text(String(repeating: "/song.mp3\n", count: 500), "audio/x-mpegurl"), "/501.m3u": text(songs, "audio/x-mpegurl"), "/song.mp3": file("audio/mpeg"), "/links": page(links(500)), "/more-links": page(links(501))])
        /// Like yt-dlp, it gives no more than it is asked for. Videos that somebody has deleted come as nothing.
        func look(_ path: String, _ count: Int = 0, deleted: Int = 0) async throws -> (Int, Bool) {
            let engine = Engine { _, options in
                guard count > 0, let i = options.firstIndex(of: "--playlist-end"), let end = Int(options[i + 1]) else { throw Engine.nothing }
                return ["_type": "playlist", "entries": (1...min(count, end)).map { n -> Any in n <= deleted ? NSNull() : ["_type": "url", "ie_key": "Tube", "id": "v\(n)", "url": "https://tube.example/watch/\(n)", "title": "Part \(n)"] }]
            }
            let (progress, left, _) = try await finish(finder(site.base.appendingPathComponent(path)) { p, _, o in try await engine.read(p, o) })
            return (left.count, progress.note?.contains("more on this page") == true)
        }
        for (path, count, deleted, expected) in [("list", 500, 0, (500, false)), ("list", 501, 0, (500, true)), ("list", 1200, 20, (481, true)), ("podcast", 0, 0, (500, false)), ("old-podcast", 0, 0, (500, true)), ("news", 0, 0, (0, false)),
                                                 ("radio", 0, 0, (1, false)), ("old-radio", 0, 0, (1, true)), ("links", 0, 0, (500, false)), ("more-links", 0, 0, (500, true))] {
            let found = try await look(path, count, deleted: deleted)
            XCTAssertTrue(found == expected, "\(path) \(count): \(found)")
        }
    }

    func testMusicHasNoPicture() async throws {
        let site = try PageServer(["/": html("x")])
        let (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")) { _, _, _ in ["_type": "playlist", "entries": (1...9).map { ["_type": "url", "ie_key": "Soundcloud", "id": "\($0)", "url": "https://sound.example/\($0)", "title": "Song \($0)"] }] })
        XCTAssertEqual(left.first?.kind, .audio)
        XCTAssertEqual(left.first?.name, "Song 1.m4a")
        XCTAssertEqual(left.first?.choices.map(\.label), ["Audio only"])
    }

    func testTheSameVideoFromTwoSides() async throws {
        let list = "application/vnd.apple.mpegurl"
        let site = try PageServer([
            "/": html("<title>Page</title><video src=/clip-360.mp4></video><a href=/clip-720.mp4>Download</a>"), "/v/master.m3u8": text(Self.master, list), "/cdn2/9f8e7d6c5b4a/master.m3u8": text(Self.master, list), "/cdn1/9f8e7d6c5b4a/master.m3u8": text(Self.master, list), "/ad/master.m3u8": text(Self.master, list),
            "/v/720.m3u8": text(Self.inner, list), "/cdn1/9f8e7d6c5b4a/720.m3u8": text(Self.inner, list), "/cdn2/9f8e7d6c5b4a/720.m3u8": text(Self.inner, list), "/ad/720.m3u8": text(Self.inner.replacingOccurrences(of: ":35", with: ":5"), list),
            "/clip-360.mp4": file("video/mp4"), "/clip-720.mp4": file("video/mp4", 60_000), "/watch": html("<title>Watch</title>"),
        ])
        @Sendable func at(_ path: String) -> URL { URL(string: site.base.absoluteString + path)! }

        // The engine knows what this is called, and has other files of it. The advert is something else.
        let streams = try await finish(finder(at("/watch"), title: "Watch", [Lead(url: at("/v/master.m3u8"), way: .stream), Lead(url: at("/ad/master.m3u8"), way: .stream)]) { _, _, _ in Self.film("7", "Rain", heights: [360, 720], at: "https://tube.example/7", seconds: 95.4) })
        XCTAssertEqual(streams.left.count, 2, "\(streams.left.map(\.name))")
        XCTAssertEqual(streams.left.filter { $0.name.hasPrefix("Watch") }.map(\.url.path), ["/ad/master.m3u8"])
        let rain = try XCTUnwrap(streams.left.first { $0.name == "Rain.mp4" })
        XCTAssertEqual(rain.url.absoluteString, "https://tube.example/7")
        XCTAssertEqual(rain.picture?.lastPathComponent, "m.jpg")
        // If the stream has everything that the engine has, that is quicker to have, but only the engine knows what it is.
        let all = try await finish(finder(at("/watch"), title: "Watch", [Lead(url: at("/v/master.m3u8"), way: .stream)]) { _, _, _ in Self.film("7", "Rain", heights: [360, 720], at: "https://tube.example/7", urls: [at("/v/360.m3u8"), at("/v/720.m3u8")].map(\.absoluteString), seconds: 95.4) })
        XCTAssertEqual(all.left.map { [$0.name, $0.url.path, $0.picture?.lastPathComponent] }, [["Rain.mp4", "/v/master.m3u8", "m.jpg"]])

        // One video on two servers.
        let twice = try await finish(finder(at("/watch"), title: "Watch", [Lead(url: at("/cdn1/9f8e7d6c5b4a/master.m3u8"), way: .stream), Lead(url: at("/cdn2/9f8e7d6c5b4a/master.m3u8"), way: .stream)]))
        XCTAssertEqual(twice.left.map(\.name), ["Watch.mp4"])

        // What the page has a link to is a download of its own. If that is the best there is, the engine has nothing to add.
        let files = [at("/clip-360.mp4").absoluteString, at("/clip-720.mp4").absoluteString]
        let better = try await finish(finder(at("/")) { _, _, _ in Self.film("7", "Clip", heights: [360, 720, 1080], at: "https://tube.example/7", urls: files) })
        XCTAssertEqual(Set(better.left.map(\.name)), ["Clip.mp4", "Clip 720.mp4"])
        XCTAssertEqual(better.left.first { $0.name == "Clip 720.mp4" }?.detail, "1:35")
        let equal = try await finish(finder(at("/")) { _, _, _ in Self.film("7", "Clip", heights: [360, 720], at: "https://tube.example/7", urls: files) })
        XCTAssertEqual(Set(equal.left.map(\.url.path)), ["/clip-360.mp4", "/clip-720.mp4"])
    }

    func testPlayersOnThePage() async throws {
        let frames = (1...20).map { "<iframe src='https://player\($0).example.org/embed/\($0)'></iframe>" }.joined()
        let site = try PageServer(["/": html("<iframe src='https://www.youtube.com/embed/dQw4w9WgXcQ?rel=0'></iframe><a href='https://youtu.be/dQw4w9WgXcQ'>Watch</a><a href='https://www.youtube.com/watch?v=aqz-KE-bpKQ&t=4'><img src=/still.jpg>Bunny</a><iframe src='https://www.googletagmanager.com/ns.html?video=1'></iframe><lite-youtube videoid=abcdefghijk></lite-youtube>" + frames), "/still.jpg": file("image/jpeg")])
        let page = site.base.appendingPathComponent("/")
        let engine = Engine { page, _ in
            guard page.host == "www.youtube.com" || page.host == "youtu.be" else { throw Engine.nothing }
            return Self.film(page.lastPathComponent, "Video " + page.lastPathComponent, heights: [720], at: "https://www.youtube.com/watch?v=" + page.lastPathComponent).merging(["extractor_key": "Youtube"]) { $1 }
        }
        let (_, left, _) = try await finish(finder(page) { p, _, o in try await engine.read(p, o) }, 60)
        XCTAssertEqual(Set(left.map(\.name)), ["Video dQw4w9WgXcQ.mp4", "Video abcdefghijk.mp4", "Bunny.mp4", "still.jpg"])
        XCTAssertEqual(left.first { $0.name == "Bunny.mp4" }?.choices.count, 5)
        XCTAssertEqual(left.first { $0.name == "Bunny.mp4" }?.picture?.lastPathComponent, "still.jpg")
        XCTAssertTrue(engine.asked.contains(page))
        XCTAssertEqual(engine.asked.count, 13, "the page and 12 players")
        XCTAssertTrue(engine.asked.prefix(6).contains { $0.lastPathComponent == "dQw4w9WgXcQ" }, "the well-known ones first, whether the player or the link was seen first: \(engine.asked)")
        XCTAssertLessThanOrEqual(engine.atOnce, 3)
        XCTAssertFalse(engine.asked.contains { $0.host == "www.googletagmanager.com" })
    }

    /// The browser knows the players before the page has been read here. They mustn't take all of the engine's time.
    func testThePageDoesNotWaitForItsPlayers() async throws {
        let site = try PageServer(["/": html("<title>Page</title>")]), page = site.base.appendingPathComponent("/")
        let engine = Engine { page, _ in Self.film("7", "The film", heights: [720], at: page.absoluteString) }
        let f = finder(page, (1...9).map { Lead(url: URL(string: "https://www.youtube.com/embed/abcdefghij\($0)")!, way: .frame) }) { p, _, o in
            if p != page { try await Task.sleep(for: .seconds(60)) }
            return try await engine.read(p, o)
        }
        f.start()
        for _ in 0..<150 where engine.asked.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(engine.asked, [page])
        f.stop()
    }

    /// Twenty videos on a site that the engine knows, each in a player.
    private static let lessons = (10...29).map { "abcdefghi\($0)" }
    /// - Parameters:
    ///   - waits: how long the engine takes for the page, and for each of its players.
    ///   - knowsPage: false if it can't make anything of the page.
    private func watch(_ body: String, waits: (page: Int, player: Int) = (0, 0), knowsPage: Bool = true, _ reader: @escaping @Sendable (URL) throws -> [String: Any]) async throws -> ([Found], [URL]) {
        let site = try PageServer(["/": html("<title>Lessons</title>" + body)]), engine = Engine { page, _ in try page.host == "127.0.0.1" ? Self.players(in: knowsPage ? body : "", reader) : reader(page) }
        return (try await finish(finder(site.base.appendingPathComponent("/")) { p, _, o in
            try await Task.sleep(for: .milliseconds(p.host == "127.0.0.1" ? waits.page : waits.player))
            return try await engine.read(p, o)
        }, 60).left, engine.asked)
    }
    /// What yt-dlp says about a page with players that it knows: where they are, and not a word more. If there is only one, it
    /// goes there itself.
    private static func players(in body: String, _ reader: (URL) throws -> [String: Any]) throws -> [String: Any] {
        let found = body.components(separatedBy: "<iframe src='").dropFirst().compactMap { $0.components(separatedBy: "'").first }.filter { $0.contains("youtube.com") || $0.contains("soundcloud.com") }
        guard found.count > 1 else { if let one = found.first.flatMap(URL.init(string:)) { return try reader(one) }; throw Engine.nothing }
        return ["_type": "playlist", "id": "lessons", "title": "Lessons", "extractor_key": "Generic", "entries": found.map { url -> [String: Any] in
            let site = url.contains("youtube") ? "Youtube" : "SoundcloudEmbed"
            return ["_type": "url", "ie_key": site, "extractor_key": site, "url": url, "__x_forwarded_for_ip": NSNull()]
        }]
    }
    @Sendable private static func onYouTube(_ page: URL) throws -> [String: Any] {
        guard page.host == "www.youtube.com" else { throw Engine.nothing }
        return film(page.lastPathComponent, "Video " + page.lastPathComponent, heights: [720], at: "https://www.youtube.com/watch?v=" + page.lastPathComponent).merging(["extractor_key": "Youtube"]) { $1 }
    }
    /// The number of a song is only in what the engine says about its player.
    @Sendable private static func onSoundCloud(_ page: URL) throws -> [String: Any] {
        guard page.host == "w.soundcloud.com", let number = page.query?.split(separator: "/").last?.prefix(while: \.isNumber) else { return try onYouTube(page) }
        return ["id": String(number), "extractor_key": "Soundcloud", "title": "Song \(number)", "duration": 200, "webpage_url": "https://soundcloud.com/somebody/song-\(number)", "formats": [["format_id": "hls", "vcodec": "none", "acodec": "mp4a", "ext": "m4a", "url": "https://cdn.example/\(number).m3u8", "protocol": "m3u8_native"]]]
    }

    /// The engine finds the players on a page as well, and in what order the answers come is a matter of luck.
    func testEveryPlayerIsListedOnce() async throws {
        func song(_ n: Int, _ more: String = "") -> String { "<iframe src='https://w.soundcloud.com/player/?url=https%3A//api.soundcloud.com/tracks/\(n)&color=red\(more)'></iframe>" }
        let videos = Self.lessons.prefix(3).map { "<iframe src='https://www.youtube.com/embed/\($0)?start=9'></iframe>" }.joined(), link = "<a href='https://youtu.be/\(Self.lessons[0])'>The first lesson</a>"
        for waits in [(0, 0), (0, 300), (300, 0), (150, 100)] {
            let (left, asked) = try await watch(videos + song(1) + song(2) + song(2, "&auto_play=true") + link, waits: waits, Self.onSoundCloud)
            XCTAssertEqual(Set(left.map(\.name)), Set(Self.lessons.prefix(3).map { "Video \($0).mp4" } + ["Song 1.m4a", "Song 2.m4a"]), "\(waits)")
            XCTAssertEqual(left.count, 5, "\(waits): \(left.map(\.name))")
            XCTAssertEqual(asked.count, 7, "the page and its six players: \(asked)")
            let (one, _) = try await watch(song(7), waits: waits, Self.onSoundCloud)
            XCTAssertEqual(one.map(\.name), ["Song 7.m4a"])
        }
    }

    /// With one player on the page, the engine says everything about its video when it is asked about the page. What it says about
    /// the player, whose owner may not want it on other sites, doesn't take that away.
    func testThePagesAnswerIsEnough() async throws {
        for problem in [nil, EngineRoom.Problem(text: "Playback on other websites has been disabled"), EngineRoom.Problem(text: "HTTP Error 503", isTemporary: true)] {
            for waits in [(100, 300), (300, 100)] {
                let site = try PageServer(["/": html("<title>Page</title><iframe src='https://www.youtube.com/embed/dQw4w9WgXcQ'></iframe><a href='https://youtu.be/dQw4w9WgXcQ'>Watch it there</a>")])
                let (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")) { page, _, _ in
                    try await Task.sleep(for: .milliseconds(page.host == "127.0.0.1" ? waits.0 : waits.1))
                    if page.host != "127.0.0.1", let problem { throw problem }
                    return try Self.onYouTube(URL(string: "https://www.youtube.com/embed/dQw4w9WgXcQ")!)
                })
                XCTAssertEqual(left.map(\.name), ["Video dQw4w9WgXcQ.mp4"], "\(problem?.text ?? "an answer"), \(waits)")
            }
        }
    }

    /// The player has a list of videos in it, and the engine's word about the page only says that there is a player.
    func testAPlayerWithSeveralVideos() async throws {
        let list = "<iframe src='https://www.youtube.com/embed/videoseries?list=PL1'></iframe><iframe src='https://www.youtube.com/embed/\(Self.lessons[0])'></iframe>"
        for waits in [(0, 300), (300, 0)] {
            let (left, _) = try await watch(list, waits: waits) { page in
                guard page.lastPathComponent == "videoseries" else { return try Self.onYouTube(page) }
                return ["_type": "playlist", "extractor_key": "YoutubeTab", "title": "All", "entries": Self.lessons.prefix(9).map { ["_type": "url", "ie_key": "Youtube", "id": $0, "url": "https://www.youtube.com/watch?v=" + $0, "title": "Part " + $0] }]
            }
            XCTAssertEqual(left.compactMap { ContentFinder.video(at: $0.url) }.sorted(), Self.lessons.prefix(9).map { "youtube:" + $0 }, "\(waits): \(left.map(\.name))")
        }
    }

    /// One video over and over again is one question. The other places are for the other players.
    func testTheSamePlayerManyTimes() async throws {
        let same = (1...14).map { "<iframe src='https://www.youtube.com/embed/dQw4w9WgXcQ?start=\($0)'></iframe>" }.joined(), others = (1...20).map { "<iframe src='https://player\($0).example.org/embed/\($0)'></iframe>" }.joined()
        let (left, asked) = try await watch(same + others, Self.onYouTube)
        XCTAssertEqual([1, 11, 1], [asked.filter { $0.host == "www.youtube.com" }.count, asked.filter { $0.host?.hasPrefix("player") == true }.count, left.count])
    }

    /// There is an end to the questions, but not to what is listed.
    func testMorePlayersThanQuestions() async throws {
        let numbers = (100...159).map { "abcdefgh\($0)" }, players = numbers.map { "<iframe src='https://www.youtube.com/embed/\($0)'></iframe>" }.joined()
        for knowsPage in [true, false] {
            let (left, asked) = try await watch(players, knowsPage: knowsPage, Self.onYouTube)
            XCTAssertEqual(left.compactMap { $0.choices.isEmpty ? nil : ContentFinder.video(at: $0.url) }.sorted(), numbers.map { "youtube:" + $0 }, "\(asked.count) questions")
            XCTAssertLessThanOrEqual(asked.count, 53)
            // Those that it had time for have their own names, and the others know that theirs is only a guess.
            XCTAssertGreaterThanOrEqual(left.filter { $0.name.hasPrefix("Video ") }.count, 40)
            XCTAssertTrue(left.allSatisfy { $0.needsTitle != $0.name.hasPrefix("Video ") }, "\(left.map(\.name))")
        }
        for knowsPage in [true, false] {
            let (some, _) = try await watch(Self.lessons.map { "<iframe src='https://www.youtube.com/embed/\($0)'></iframe>" }.joined(), knowsPage: knowsPage, Self.onYouTube)
            XCTAssertEqual(Set(some.map(\.name)), Set(Self.lessons.map { "Video \($0).mp4" }), "there is time for twenty")
        }
        // What a link says is good enough for the list, but it needn't be the title.
        let (links, asked) = try await watch("<a href='https://youtu.be/abcdefghijk'>Watch the first lesson.</a>", Self.onYouTube)
        XCTAssertEqual(links.map { "\($0.name) \($0.needsTitle)" }, ["Watch the first lesson.mp4 true"])
        XCTAssertEqual(asked.count, 1)
    }

    /// Browsers don't show them, so nobody would find a file by its name.
    func testNobodySeesTheseCharacters() async throws {
        let site = try PageServer(["/": html("<title>Open Cul\u{AD}ture. The best on the\u{200B} Web.</title><video src=/720.mp4></video><a href='/get/1'>for\u{AD}mer Euro Dis\u{AD}ney</a><a href=/d>Down&shy;load</a><a href='https://youtu.be/abcdefghijk'>Euro Dis&shy;ney</a><a href=/map.pdf>The old m\u{200B}ap</a>"), "/map.pdf": file("application/pdf"), "/720.mp4": file("video/mp4"), "/get/1": file("application/pdf"), "/d": file("application/zip")])
        let (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")))
        XCTAssertEqual(Set(left.map { "\($0.name): \($0.title ?? "-")" }), ["Open Culture. The best on the Web. 720.mp4: -", "d.zip: Download", "Euro Disney.mp4: Euro Disney", "map.pdf: The old map"])
        XCTAssertEqual(["Web.", "To be continued ...", "...", "A.B", "Vol. 2"].map { ContentFinder.file($0, "mp4") }, ["Web.mp4", "To be continued.mp4", "download.mp4", "A.B.mp4", "Vol. 2.mp4"])
        for hidden in ["\u{AD}", "\u{200B}", "\u{2060}", "\u{FEFF}", "\u{202E}", "\u{200F}", "\u{2066}"] { XCTAssertEqual(FileNaming.sanitize("exe\(hidden).gpj"), "exe.gpj") }
        XCTAssertEqual(FileNaming.sanitize("\u{200B}..\u{200B}/\u{200B}.a"), "a")
        for joined in ["👨‍👩‍👧.jpg", "می‌خواهم.pdf", "🏴󠁧󠁢󠁳󠁣󠁴󠁿.png", "e\u{301}.txt"] { XCTAssertEqual(FileNaming.sanitize(joined), joined) }
    }

    /// The engine can't say anything right now. That doesn't make the players go away.
    func testPlayersWhileTheEngineIsBusy() async throws {
        let (left, asked) = try await watch(Self.lessons.map { "<iframe src='https://www.youtube.com/embed/\($0)'></iframe>" }.joined()) { page in throw page.host == "www.youtube.com" ? EngineRoom.Problem(text: "HTTP Error 503", isTemporary: true) : Engine.nothing }
        XCTAssertEqual(left.compactMap { $0.choices.isEmpty ? nil : ContentFinder.video(at: $0.url) }.sorted(), Self.lessons.map { "youtube:" + $0 })
        XCTAssertLessThanOrEqual(asked.count, 13, "it isn't sent again for their names")
        // After a few answers, the site wants to see a person. That is no word against the videos.
        for (known, most) in [(0, 6), (7, 13)] {
            // Whichever are asked about first.
            let answers = OSAllocatedUnfairLock(initialState: 0)
            let (all, asked) = try await watch(Self.lessons.map { "<iframe src='https://www.youtube.com/embed/\($0)'></iframe>" }.joined()) { page in
                guard Self.lessons.contains(page.lastPathComponent), answers.withLock({ $0 += 1; return $0 <= known }) else { throw EngineRoom.explain("ERROR: [youtube] \(page.lastPathComponent): Sign in to confirm you’re not a bot. Use --cookies-from-browser or --cookies for the authentication.") }
                return try Self.onYouTube(page)
            }
            XCTAssertEqual(all.compactMap { ContentFinder.video(at: $0.url) }.sorted(), Self.lessons.map { "youtube:" + $0 }, "\(known)")
            XCTAssertEqual(all.filter { !$0.needsTitle }.count, known)
            XCTAssertLessThanOrEqual(asked.count, 1 + max(12, most), "it isn't bothered for names")
        }
        // Of these, only the engine knows that there is something to play. It had said so when it was asked about the page.
        let songs = (1...4).map { "<iframe src='https://w.soundcloud.com/player/?url=https%3A//api.soundcloud.com/tracks/\($0)'></iframe>" }.joined()
        for waits in [(0, 200), (200, 0)] {
            let (rest, _) = try await watch(songs, waits: waits) { page in throw page.query?.hasSuffix("/3") == true ? EngineRoom.Problem(text: "This track is private") : EngineRoom.Problem(text: "HTTP Error 503", isTemporary: true) }
            XCTAssertEqual(rest.compactMap { $0.url.query?.last }.sorted(), ["1", "2", "4"], "\(waits)")
        }
    }

    /// The order in which a link and a player with the same video turn up is a matter of luck. It must not matter.
    func testALinkBeforeItsPlayer() async throws {
        let link = URL(string: "https://youtu.be/dQw4w9WgXcQ")!, site = try PageServer(["/late.html": html("<iframe src='https://www.youtube.com/embed/dQw4w9WgXcQ'></iframe>"), "/": html("<title>Page</title><iframe src=/late.html></iframe>" + (1...20).map { "<iframe src='https://player\($0).example.org/embed/\($0)'></iframe>" }.joined())])
        for works in [true, false] {
            let engine = Engine { page, _ in
                guard page.lastPathComponent == "dQw4w9WgXcQ" else { throw Engine.nothing }
                guard works else { throw EngineRoom.Problem(text: "Private video") }
                return Self.film("dQw4w9WgXcQ", "Its real name", heights: [720], at: "https://www.youtube.com/watch?v=dQw4w9WgXcQ").merging(["extractor_key": "Youtube"]) { $1 }
            }
            let (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/"), [Lead(url: link, way: .link, text: "Watch")]) { p, _, o in try await engine.read(p, o) }, 60)
            XCTAssertEqual(left.map(\.name), works ? ["Its real name.mp4"] : [], "nobody can have a private one")
        }
    }

    /// With a program in place of yt-dlp, to see that it is started the right way and doesn't outlive the search.
    func testARealProgramAsTheEngine() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), tools = home.appendingPathComponent("Tools/yt-dlp")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        let before = ProcessInfo.processInfo.environment["DOWNPOUR_HOME"]
        setenv("DOWNPOUR_HOME", home.path, 1)
        // The engine's sandbox doesn't let it start other programs, and this one is a script.
        setenv("DOWNPOUR_FENCE_ALSO", "/bin", 1)
        defer { if let before { setenv("DOWNPOUR_HOME", before, 1) } else { unsetenv("DOWNPOUR_HOME") }; unsetenv("DOWNPOUR_FENCE_ALSO"); try? FileManager.default.removeItem(at: home) }
        let notes = tools.deletingLastPathComponent().appendingPathComponent("cache") // the only place it may write to
        let script = "#!/bin/bash\nread page\necho \"$@ $page\" >> '\(notes.path)/calls'\ncase \"$page\" in *slow*) echo $$ > '\(notes.path)/pid'; exec sleep 50;; esac\necho '{\"id\":\"1\",\"extractor_key\":\"Tube\",\"title\":\"Rain\",\"duration\":24,\"webpage_url\":\"https://tube.example/1\",\"formats\":[{\"format_id\":\"22\",\"url\":\"https://tube.example/1.mp4\",\"vcodec\":\"avc1\",\"acodec\":\"mp4a\",\"height\":720,\"ext\":\"mp4\"}]}'\n"
        FileManager.default.createFile(atPath: tools.appendingPathComponent("yt-dlp_macos").path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o755])
        let site = try PageServer(["/": html("x"), "/slow": html("x")])
        let (_, left, _) = try await finish(ContentFinder(page: site.base.appendingPathComponent("/")))
        XCTAssertEqual(left.map(\.name), ["Rain.mp4"])
        let calls = try String(contentsOf: notes.appendingPathComponent("calls"), encoding: .utf8)
        XCTAssertTrue(calls.contains("--flat-playlist") && calls.hasSuffix("--batch-file - \(site.base.absoluteString)/\n"), calls)

        var f: ContentFinder? = ContentFinder(page: site.base.appendingPathComponent("slow"))
        f?.start()
        var pid: Int32 = 0
        for _ in 0..<300 where pid == 0 { try await Task.sleep(for: .milliseconds(20)); pid = (try? String(contentsOf: notes.appendingPathComponent("pid"), encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0 }
        XCTAssertGreaterThan(pid, 0)
        XCTAssertEqual(kill(pid, 0), 0, "it is running")
        XCTAssertEqual(f?.news().0.isDone, false)
        f = nil
        for _ in 0..<200 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotEqual(kill(pid, 0), 0, "it is still running")
    }
    // MARK: Decisions

    func testJudgingFiles() {
        func judge(_ address: String, _ type: String? = nil, _ disposition: String? = nil, wanted: String? = nil, title: String? = nil) -> String? {
            ContentFinder.judge(URL(string: address)!, type: type, disposition: disposition, wanted: wanted, title: title).map { "\($0.kind) \($0.name)" }
        }
        let cases: [(String, String?, String?, String?)] = [
            ("https://a.com/Film%20one.MKV", nil, nil, "video Film one.MKV"), ("https://a.com/setup.pkg?x=1", nil, nil, "program setup.pkg"), ("https://a.com/about", nil, nil, nil), ("https://a.com/v1.2.3", nil, nil, nil), ("https://something.ai/", nil, nil, nil),
            ("https://a.com/x.mp4", "image/jpeg", nil, "picture x.jpg"), ("https://a.com/x.jpg", "video/mp4", nil, "video x.mp4"), ("https://a.com/x.jpg", "image/jpeg", nil, "picture x.jpg"), ("https://a.com/x.jpeg", "image/jpeg", nil, "picture x.jpeg"), ("https://a.com/x.jpg", "image/avif", nil, "picture x.avif"),
            ("https://a.com/x.m4a", "video/mp4", nil, "audio x.m4a"), ("https://a.com/x.mov", "video/mp4", nil, "video x.mov"), ("https://a.com/x.mp4", "video/webm", nil, "video x.webm"), ("https://a.com/x.mp4", "text/html; charset=utf-8", nil, nil), ("https://a.com/x.mp4", "application/json", nil, nil),
            ("https://a.com/x.mp4", "text/plain", nil, "video x.mp4"), ("https://a.com/x.jar", "application/zip", nil, "program x.jar"), ("https://a.com/x.zip", "application/pdf", nil, "document x.pdf"), ("https://a.com/x.csv", "application/json", nil, "document x.csv"), ("https://a.com/x.svg", "text/xml", nil, "picture x.svg"),
            ("https://a.com/get/7", "application/pdf", nil, "document 7.pdf"), ("https://a.com/get/7", "application/octet-stream", nil, "other 7"), ("https://a.com/get/7", nil, nil, nil), ("https://a.com/get/7", "text/html", "a.html", "document a.html"), ("https://a.com/get.php?f=1", "application/x-msdownload", "Setup.exe", "program Setup.exe"),
            ("https://a.com/dl.php?file=%2Fbooks%2FMoby+Dick.epub&s=1", nil, nil, "document Moby Dick.epub"), ("https://a.com/x?response-content-disposition=attachment%3B%20filename%3D%22My%20Song.mp3%22", nil, nil, "audio My Song.mp3"),
        ]
        for (address, type, disposition, expected) in cases { XCTAssertEqual(judge(address, type, disposition), expected, "\(address) \(type ?? "")") }
        for (address, expected) in [("720.mp4", "Rain 720.mp4"), ("video_1080p.mp4", "Rain 1080p.mp4"), ("a81bc81b-dead-4e5d-abff-90865d1e13b1.mp4", "Rain.mp4"), ("play", "Rain.mp4"), ("Thunder.mp4", "Thunder.mp4"), ("1766923412345.mp4", "Rain.mp4"), ("ep-04.mp4", "ep-04.mp4")] {
            XCTAssertEqual(judge("https://a.com/" + address, "video/mp4", title: "Rain"), "video " + expected)
        }
        XCTAssertEqual(judge("https://a.com/scan01.pdf", title: "Rain"), "document scan01.pdf")
        XCTAssertEqual(judge("https://a.com/1", "application/pdf", wanted: "../../etc/x"), "document x.pdf")
        for (kind, name) in [(ContentFinder.Kind.video, "ts2.mkv"), (.archive, "a.tar.gz"), (.document, "a.epub"), (.picture, "a.HEIC"), (.other, "a.torrent")] { XCTAssertEqual(ContentFinder.kind(of: URL(string: "https://a.com/" + name)!), kind) }

        func clean(_ title: String) -> String { ContentFinder.clean(title, on: URL(string: "https://www.rainy-films.co.uk/x")!) }
        XCTAssertEqual(clean("(3) Some film - Part 2 | Rainy Films"), "Some film - Part 2")
        XCTAssertEqual(clean("Rainy Films"), "Rainy Films")
        XCTAssertEqual(clean("  A walk   on the beach  "), "A walk on the beach")
        XCTAssertEqual(ContentFinder.clean("The Mountain on Vimeo", on: URL(string: "https://player.vimeo.com/video/1")!), "The Mountain")
    }

    func testRecognisesContents() {
        func type(_ bytes: [UInt8]) -> String? { ContentFinder.contents(Data(bytes + [UInt8](repeating: 0, count: 40))) }
        func type(_ text: String) -> String? { ContentFinder.contents(Data(text.utf8)) }
        XCTAssertEqual(type([0, 0, 0, 24] + Array("ftypisom".utf8)), "video/mp4")
        XCTAssertEqual(type([0, 0, 0, 24] + Array("ftypM4A ".utf8)), "audio/mp4")
        XCTAssertEqual(type([0, 0, 0, 24] + Array("styp".utf8)), ContentFinder.piece)
        XCTAssertEqual(type([0x1A, 0x45, 0xDF, 0xA3, 1, 2] + Array("webm".utf8)), "video/webm")
        XCTAssertEqual(type(Array("ID3".utf8) + [4]), "audio/mpeg")
        XCTAssertEqual(type([0xFF, 0xFB, 0x90, 0]), "audio/mpeg")
        XCTAssertEqual(type([0xFF, 0xD8, 0xFF, 0xE0]), "image/jpeg")
        XCTAssertEqual(type(Array("%PDF-1.7".utf8)), "application/pdf")
        XCTAssertEqual(type([0x50, 0x4B, 3, 4]), "application/zip")
        XCTAssertEqual(type("\u{FEFF}\n#EXTM3U\n"), ContentFinder.playlist)
        XCTAssertEqual(type("<?xml version='1.0'?>\n<MPD xmlns='x'>"), ContentFinder.manifest)
        XCTAssertEqual(type("\n <!DOCTYPE HTML><p>"), "text/html")
        XCTAssertEqual(type("{\"a\":1}"), "text/plain")
        XCTAssertNil(type([1, 2, 3, 4, 5]))
        for n in 0..<12 { _ = ContentFinder.contents(Data([UInt8](repeating: 0xFF, count: n))); _ = ContentFinder.contents(Data("RIFF".utf8.prefix(n))) }
    }

    func testTheSameAddress() {
        func same(_ a: String, _ b: String) -> Bool { ContentFinder.key(URL(string: a)!) == ContentFinder.key(URL(string: b)!) }
        for (a, b) in [("https://a.com/x.zip", "http://www.A.com/x.zip#part"), ("https://a.com/x.zip?utm_source=1&b=2&a=1", "https://a.com/x.zip?a=1&b=2&fbclid=9"), ("https://a.com/x.mp4?Expires=1&Signature=2&Key-Pair-Id=3", "https://a.com/x.mp4?Expires=4&Signature=5&Key-Pair-Id=6"),
                       ("https://a.com/x.mp4?X-Amz-Date=1&X-Amz-Signature=2", "https://a.com/x.mp4"), ("https://a.com/8d3f2a10-1111-4222-8333-944444444444/x.mp3?feed=1", "https://a.com/8d3f2a10-1111-4222-8333-944444444444/x.mp3?page=2"), ("https://a.com/My%20File.pdf", "https://a.com/My File.pdf"),
                       ("https://upload.wikimedia.org/wikipedia/commons/a/ab/Cat_one.jpg", "https://commons.wikimedia.org/wiki/Special:Redirect/file/Cat one.jpg")] { XCTAssertTrue(same(a, b), "\(a) and \(b)") }
        for (a, b) in [("https://a.com/x.zip", "https://b.com/x.zip"), ("https://a.com:81/x.zip", "https://a.com/x.zip"), ("https://a.com/get?token=1", "https://a.com/get?token=2"), ("https://a.com/x.mp4?id=1", "https://a.com/x.mp4?id=2"), ("https://a.com/X.zip", "https://a.com/x.zip")] { XCTAssertFalse(same(a, b), "\(a) and \(b)") }
        for s in ["https://a.com", "https://a.com/%zz?%", "https://a.com/?&&=&", "https://[::1]/x.zip"] { _ = ContentFinder.key(URL(string: s)!) }
    }

    func testVersionsOfAPicture() {
        func version(_ s: String) -> ContentFinder.Version { ContentFinder.version(of: URL(string: s)!) }
        for (small, large) in [("https://a.com/p/cat-300x200.jpg", "https://a.com/p/cat-1200x800.jpg"), ("https://a.com/p/cat-1200x800.jpg", "https://a.com/p/cat.jpg"), ("https://a.com/p/cat.jpg?w=300&q=80", "https://a.com/p/cat.jpg?w=2000&auto=format"), ("https://a.com/cat_thumb.jpg", "https://a.com/cat_large.jpg"),
                               ("https://a.com/thumbs/cat.jpg", "https://a.com/cat.jpg"), ("https://a.com/image/upload/w_300,h_200,c_fill/v1/cat.jpg", "https://a.com/image/upload/w_900,h_600,c_fill/v1/cat.jpg"), ("https://a.com/cat.png", "https://a.com/cat@2x.png"), ("https://a.com/300x200/cat.jpg", "https://a.com/900x600/cat.jpg"),
                               ("https://a.com/cat-s100-c85.jpg", "https://a.com/cat-s800-c85.jpg"), ("https://a.com/cat.jpg?s=100", "https://a.com/cat.jpg?s=1400&c=85&f=webp")] {
            let (a, b) = (version(small), version(large))
            XCTAssertEqual(a.same, b.same, small)
            XCTAssertLessThan(a.rank, b.rank, small)
        }
        let photo = "8d6e3a00-02c9-11f2-abcf-c1c05d62fe1b.jpg", (small, large) = (version("https://ichef.a.co.uk/news/480/live/" + photo), version("https://ichef.a.co.uk/ace/1536/live/" + photo + ".webp"))
        XCTAssertEqual(small.same, large.same, "a number that no other picture has")
        XCTAssertLessThan(small.rank, large.rank)
        XCTAssertEqual(version("https://a.com/p/cat.jpg.webp").same, version("https://a.com/p/cat.jpg").same)
        for (a, b) in [("https://a.com/IMG_1200.jpg", "https://a.com/IMG_1201.jpg"), ("https://a.com/cat-1.jpg", "https://a.com/cat-2.jpg"), ("https://a.com/cat.jpg?id=1", "https://a.com/cat.jpg?id=2"), ("https://a.com/cat.jpg?s=af01", "https://a.com/cat.jpg?s=af02")] { XCTAssertNotEqual(version(a).same, version(b).same, a) }
        XCTAssertEqual(version("https://a.com/cat-1200x800.jpg").width, 1200)
        for (small, original) in [
            ("https://thumb.wikimedia.org/wikipedia/commons/thumb/a/ab/Cat.webm/250px--Cat.webm.jpg?utm_source=x", "https://upload.wikimedia.org/wikipedia/commons/a/ab/Cat.webm"), ("https://a.com/wp-content/uploads/2026/01/cat-150x150.jpg", "https://a.com/wp-content/uploads/2026/01/cat.jpg"),
            ("https://a.com/_next/image?url=%2Fphotos%2Fcat.jpg&w=640&q=75", "https://a.com/photos/cat.jpg"), ("https://i.pinimg.com/236x/aa/bb/cat.jpg", "https://i.pinimg.com/originals/aa/bb/cat.jpg"), ("https://pbs.twimg.com/media/Abc?format=jpg&name=small", "https://pbs.twimg.com/media/Abc?format=jpg&name=orig"),
            ("https://proxy.example/fit/w_300/https%3A%2F%2Fa.com%2Fcat.jpg", "https://a.com/cat.jpg"), ("https://1.bp.blogspot.com/-a/b/s320/cat.jpg", "https://1.bp.blogspot.com/-a/b/s0/cat.jpg"),
        ] { XCTAssertEqual(version(small).original?.absoluteString, original) }
        func isDecoration(_ s: String, _ w: Int? = nil, _ h: Int? = nil) -> Bool { ContentFinder.isDecoration(URL(string: "https://a.com/" + s)!, width: w, height: h) }
        for s in ["favicon.png", "img/search-icon.svg", "sprites.png", "pixel.gif", "blank.gif", "icons/fast.png", "loading.gif"] { XCTAssertTrue(isDecoration(s), s) }
        for s in ["iconic-buildings.jpg", "icon-of-the-seas.jpg", "loading-dock.jpg", "image.jpg", "photo.jpg", "arrow-poster-1.jpg"] { XCTAssertFalse(isDecoration(s), s) }
        XCTAssertTrue(isDecoration("a.jpg", 1, 1) && isDecoration("a.jpg", 32, 32) && isDecoration("a.jpg", 900, 1) && !isDecoration("a.jpg", 300, 200) && !isDecoration("a.jpg", nil, 200))
    }

    func testWhatIsInsideTheUsersNetwork() async {
        for s in ["localhost", "LOCALHOST.", "app.localhost", "router", "nas.local", "printer.lan", "127.0.0.1", "127.1", "2130706433", "0x7f000001", "0177.0.0.1", "10.1.2.3", "172.16.0.1", "172.31.255.255", "192.168.1.1", "169.254.1.1", "100.100.1.1", "0.0.0.0", "255.255.255.255", "::1", "::", "fe80::1%en0", "fd12::1", "::ffff:192.168.1.1", "::ffff:7f00:1", "64:ff9b::a00:1", "2002:c0a8:101::"] {
            XCTAssertTrue(ContentFinder.isLocal(s), s)
        }
        for s in ["example.com", "localhost.example.com", "local.example.com", "8.8.8.8", "172.32.0.1", "192.169.0.1", "100.128.0.1", "2606:4700::1111", "::ffff:8.8.8.8", "10.example.com", "xn--bcher-kva.example"] { XCTAssertFalse(ContentFinder.isLocal(s), s) }
        // This Mac has numbers of its own in that network.
        let own = SocketAddress.ofThisMac.filter { $0.address.family == AF_INET }.map { $0.address.bytes[4..<8].map(String.init).joined(separator: ".") }
        for s in ["localhost", "LOCALHOST.", "app.localhost", "127.0.0.1", "127.1", "2130706433", "127.8.9.10", "0.0.0.0", "0", "::1", "::", "::ffff:7f00:1", "::ffff:0:0"] + own { XCTAssertTrue(ContentFinder.isThisMac(s), s) }
        for s in ["router", "nas.local", "10.255.255.254", "192.0.2.1", "::2", "fd12::1", "localhost.example.com", "127.0.0.1.example.com", "example.com", ""] { XCTAssertFalse(ContentFinder.isThisMac(s), s) }
        let localhost = await ContentFinder.leadsHome("localhost")
        XCTAssertTrue(localhost, "by asking for its address")
        for (host, isNowhere) in [("0.0.0.0", true), ("::", true), ("localhost", false), ("127.0.0.1", false), ("192.168.1.1", false)] { let answer = await ContentFinder.leadsNowhere(host); XCTAssertEqual(answer, isNowhere, host) }

        // A name on the internet that leads to the user's router.
        let border = Border(around: URL(string: "https://example.com/")!, leadsHome: { $0 == "router.example.net" })
        let isOpen = border.isOpen(URL(string: "https://router.example.net/a.zip")!), mayPass = await border.mayPass(URL(string: "https://router.example.net/a.zip")!), other = await border.mayPass(URL(string: "https://example.net/a.zip")!)
        XCTAssertTrue(isOpen && !mayPass && other)
        XCTAssertFalse(border.isOpen(URL(string: "ftp://example.com/a.zip")!) || border.isOpen(URL(string: "file:///etc/passwd")!) || border.isOpen(URL(string: "http://192.168.1.1/a.zip")!))

        // A page is only there as well if its name leads there and nowhere else.
        let nas = URL(string: "https://nas.example.org/")!, router = URL(string: "http://192.168.1.1/a.zip")!
        for isThere in [true, false] {
            let border = Border(around: nas, leadsHome: { $0 == "nas.example.org" }, livesHome: { _ in isThere })
            let mayPass = await border.mayPass(router), isOwnFine = await border.mayPass(nas), isHarmless = await border.isHarmless("<video src='\(router)'></video>", at: nas)
            XCTAssertTrue(mayPass == isThere && isHarmless == isThere && isOwnFine, "\(isThere)")
        }
        var places = [("localhost", true), ("192.168.1.1", true), ("8.8.8.8", false), ("2606:4700::1111", false), ("::ffff:8.8.8.8", false), ("::ffff:10.0.0.1", true)]
        // What is at home can have a number for the whole internet, as this Mac itself often does.
        for (_, own) in SocketAddress.ofThisMac where own.family == AF_INET6 && own.bytes[8] & 0xE0 == 0x20 {
            var number = Array(own.bytes[8..<24]), text = [CChar](repeating: 0, count: 64)
            inet_ntop(AF_INET6, &number, &text, 64)
            places.append((String(cString: text), true))
        }
        for (host, isThere) in places { let answer = await ContentFinder.livesHome(host); XCTAssertEqual(answer, isThere, host) }
    }

    func testKnowsVideosByTheirAddress() {
        for (s, id) in [("https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=3", "youtube:dQw4w9WgXcQ"), ("https://youtu.be/dQw4w9WgXcQ?si=1", "youtube:dQw4w9WgXcQ"), ("https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ", "youtube:dQw4w9WgXcQ"), ("https://m.youtube.com/shorts/dQw4w9WgXcQ", "youtube:dQw4w9WgXcQ"),
                        ("https://player.vimeo.com/video/22439234?h=1", "vimeo:22439234"), ("https://vimeo.com/channels/staffpicks/22439234", "vimeo:22439234"), ("https://www.dailymotion.com/video/x8abcd", "dailymotion:x8abcd"), ("https://www.dailymotion.com/embed/video/x8abcd%22%3E%3C", "dailymotion:x8abcd"), ("https://geo.dailymotion.com/player.html?video=x8abcd", "dailymotion:x8abcd"), ("https://www.tiktok.com/@a/video/7300000000000000000", "tiktok:7300000000000000000")] { XCTAssertEqual(ContentFinder.video(at: URL(string: s)!), id, s) }
        for s in ["https://www.instagram.com/reel/", "https://dai.ly/", "https://www.bilibili.com/video/", "https://www.dailymotion.com/embed/video/", "https://www.dailymotion.com/", "https://www.youtube.com/", "https://www.youtube.com/@somebody", "https://www.youtube.com/embed/videoseries?list=PL1", "https://vimeo.com/features", "https://twitter.com/somebody", "https://www.facebook.com/page", "https://example.com/watch?v=dQw4w9WgXcQ"] { XCTAssertNil(ContentFinder.video(at: URL(string: s)!), s) }
        for (s, file) in [("https://github.com/a/b/blob/main/docs/x.pdf", "https://github.com/a/b/raw/main/docs/x.pdf"), ("https://www.dropbox.com/scl/fi/abc/x.zip?rlkey=1&dl=0", "https://www.dropbox.com/scl/fi/abc/x.zip?rlkey=1&dl=1"), ("https://drive.google.com/file/d/1AbC/view?usp=sharing", "https://drive.usercontent.google.com/download?id=1AbC&export=download&confirm=t")] {
            XCTAssertEqual(ContentFinder.file(behind: URL(string: s)!)?.absoluteString, file)
        }
        XCTAssertNil(ContentFinder.file(behind: URL(string: "https://github.com/a/b/tree/main")!))
        // With several accounts, the number of one is in the address. And some files only open with a key that is in the link.
        for (s, more) in [("open?id=1AbC", ""), ("uc?export=download&id=1AbC", ""), ("file/u/1/d/1AbC/view", ""), ("u/0/uc?id=1AbC&export=download", ""), ("file/d/1AbC/view?usp=sharing&resourcekey=0-a_B-9", "&resourcekey=0-a_B-9"), ("file/u/2/d/1AbC/edit?resourcekey=0-a_B-9#x", "&resourcekey=0-a_B-9"), ("open?resourcekey=0-a_B-9&id=1AbC", "&resourcekey=0-a_B-9"), ("file/d/1AbC/view?resourcekey=", "")] {
            XCTAssertEqual(ContentFinder.file(behind: URL(string: "https://drive.google.com/" + s)!)?.absoluteString, "https://drive.usercontent.google.com/download?id=1AbC&export=download&confirm=t" + more, s)
        }
        for s in ["", "file", "file/d", "file/d/", "file/u/1", "file/u/1/d", "open", "open?id=", "drive/u/1/folders/1AbC", "drive/folders/1AbC?resourcekey=0-a", "u/1"] { XCTAssertNil(ContentFinder.file(behind: URL(string: "https://drive.google.com/" + s)!), s) }
    }

    // MARK: Reading

    func testFindsAddressesInAnyText() {
        func found(_ s: String) -> [String] { PageScan.addresses(in: s, at: here).map(\.url.absoluteString) }
        let cases: [(String, [String])] = [
            (#"a="https:\/\/a.com\/b.mp4?x=1\u0026y=2";"#, ["https://a.com/b.mp4?x=1&y=2"]), (#"\"https:\\\/\\\/a.com\\\/b.mp4\""#, ["https://a.com/b.mp4"]), ("url(https://a.com/b.png); (see https://a.com/c_(1).zip).", ["https://a.com/b.png", "https://a.com/c_(1).zip"]),
            ("&quot;https://a.com/b.mp4&quot;,&amp;quot;https://a.com/c.mp4&amp;quot;", ["https://a.com/b.mp4", "https://a.com/c.mp4"]), ("https://a.com/1.jpg,https://a.com/2.jpg", ["https://a.com/1.jpg", "https://a.com/2.jpg"]), ("'https://a.com/My File.pdf'", ["https://a.com/My%20File.pdf"]),
            ("'/x/b.mp4' '//b.com/c' 'clips/d.mp4' 'e.mp4' './f.mp4'", ["https://example.com/x/b.mp4", "https://b.com/c", "https://example.com/films/clips/d.mp4", "https://example.com/films/e.mp4", "https://example.com/films/f.mp4"]),
            ("'user.key' 'menu.pages' 'n.raw' \"a+b.mp4\" '${id}.mp4' '/a/{id}.mp4' '.mp4' x=n.zip // b.com/c.mp4", []), ("\"file=a.mp4&image=/b.jpg\"", ["https://example.com/films/a.mp4", "https://example.com/b.jpg"]), ("'/show?name=a.mp4'", []),
            ("aHR0cHM6Ly9hLmNvbS9iLm1wND94PTE=", ["https://a.com/b.mp4?x=1"]), ("https://a.com/go/aHR0cHM6Ly9iLmNvbS9jLm1wNA==", ["https://a.com/go/aHR0cHM6Ly9iLmNvbS9jLm1wNA==", "https://b.com/c.mp4"]), ("?u=https%253A%252F%252Fa.com%252Fb.zip&x", ["https://a.com/b.zip"]),
            ("“https://a.com/b.mp4” https://a.com/c.mp4…", ["https://a.com/b.mp4", "https://a.com/c.mp4"]), ("HTTPS://A.com/B.MP4", ["https://A.com/B.MP4"]), ("https:// http://", []),
        ]
        for (text, expected) in cases { XCTAssertEqual(found(text).map { $0.replacingOccurrences(of: "HTTPS", with: "https") }, expected, text) }
        XCTAssertEqual(PageScan.addresses(in: "'https://a.com/b' '//a.com/c.mp4' '/d.mp4'", at: here).map(\.isWhole), [true, true, false])
        // Its own disguises, all at once.
        let deep = base64("{\"a\":\"" + base64("<a href='https:\\/\\/a.com\\/deep.zip'>") + "\"}")
        XCTAssertEqual(found("x='\(deep)'"), ["https://a.com/deep.zip"])
    }

    func testReadsFeeds() {
        let feed = PageScan.feed("""
        <?xml version="1.0"?><rss><channel><title>All</title><itunes:image href="/all.jpg"/>
        <item><title>One &amp; only</title><itunes:duration>1:02:03</itunes:duration><itunes:image href="/1.jpg"/><enclosure url="/1.mp3?a=1&amp;b=2" length="123456" type="audio/mpeg"/><media:content url="/1.mp3?a=1&amp;b=2"/></item>
        <item><enclosure url="https://b.com/2.m4a" type="audio/mp4" length="x"/><title><![CDATA[Two <b>]]></title></item>
        <entry><title>Three</title><link rel="alternate" href="/3.html"/><link rel="enclosure" href="/3.pdf"/></entry><item><title>Four</title><enclosure url="/4.mp3"
        """, at: here)
        XCTAssertEqual(feed.map(\.url.absoluteString), ["https://example.com/1.mp3?a=1&b=2", "https://b.com/2.m4a", "https://example.com/3.pdf", "https://example.com/4.mp3"])
        XCTAssertEqual(feed.map(\.title), ["One & only", "Two <b>", "Three", "Four"])
        XCTAssertEqual(feed.map(\.size), [123456, nil, nil, nil])
        XCTAssertEqual(feed.map(\.seconds), [3723, nil, nil, nil])
        XCTAssertEqual(feed.first?.picture?.lastPathComponent, "1.jpg")
    }

    func testNastyTextsDoNotTakeForEver() {
        let long = 300_000
        let nasty = [String(repeating: "http://", count: long / 7), String(repeating: "http%3A%2F%2F", count: long / 13), String(repeating: "\"/a", count: long / 3), String(repeating: "\\", count: long), String(repeating: "&amp;", count: long / 5), String(repeating: "=", count: long), String(repeating: "aHR0c", count: long / 5),
                     String(repeating: "'https://a.com/ ", count: long / 16), String(repeating: "a.b=/c.mp4&", count: long / 11), String(repeating: "\\u002", count: long / 6), String(repeating: ".", count: long), (0..<3).reduce(String(repeating: "https://a.com/x.mp4 ", count: long / 60)) { s, _ in base64(s) }]
        for text in nasty {
            let begun = Date()
            let list = PageScan.addresses(in: text, at: here)
            XCTAssertLessThanOrEqual(list.count, 20_000)
            _ = PageScan.feed(text.replacingOccurrences(of: "\"", with: "<item><title>"), at: here)
            XCTAssertLessThan(Date().timeIntervalSince(begun), 6, String(text.prefix(30))) // a fraction of that when optimised
        }
    }

    /// Small pages that are meant to take all of the memory, or to keep the Mac busy for an hour.
    func testNastyPagesDoNotTakeForEver() {
        let long = String(repeating: "ä", count: 100_000), sizes = String(repeating: "a.jpg 9w,", count: 1000), begun = Date()
        for page in ["<img alt='\(long)' srcset='\(sizes)'>", "<img width='1\(long)' height='1\(long)' srcset='\(sizes)'>"] {
            let found = PageScan.html(page, at: here, most: 30_000).references
            XCTAssertEqual(found.count, 1000)
            XCTAssertLessThanOrEqual(found.compactMap { $0.text?.utf8.count }.max() ?? 0, 1000, "each of them has a copy of it")
        }
        XCTAssertEqual(PageScan.html("<a title='\(long)' href=a.zip>x</a>", at: here).references.first?.text?.contains("\u{FFFD}"), false, "cut in the middle of a letter")
        // What isn't closed in one place ends there.
        let styles = PageScan.html(String(repeating: "<p style='/*'>", count: 60_000) + "<p style='background:url(b.jpg)'>", at: here, most: 30_000)
        XCTAssertEqual(styles.references.map(\.url.lastPathComponent), ["b.jpg"])
        let many = "<style>" + String(repeating: "url(a)", count: 50_000) + "</style>" + String(repeating: "<script>http://a.b/c.gz</script>", count: 9000)
        XCTAssertLessThanOrEqual(PageScan.html(many, at: here, most: 1000).references.count, 1000)
        XCTAssertEqual(PageScan.html(many, at: here).references.count, 59_000, "a copy of the page needs all of them")
        XCTAssertLessThan(Date().timeIntervalSince(begun), 10) // a fraction of that when optimised
    }

    /// Pages can say anything, and nothing they say may stop the app. Put together at random from what these functions look
    /// for, and from what has gone wrong before, such as the digits of other scripts.
    func testGarbage() {
        var state: UInt64 = 20_261_228
        func random(_ n: Int) -> Int { state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return Int((state >> 33) % UInt64(n)) }
        let bits = ["http", "https://", "https:\\/\\/", "//", "/", "\\", "\\u002F", "\\u00", "\\x2", "\\x2F", "%", "%2", "%2F", "%3A%2F%2F", "&", "&amp;", "&#", "&#x", ";", "\"", "'", "`", "<", ">", "<a href=", "<img srcset=", "<script>", "</script>", "<source src=", "<iframe src=", "<rss><channel><item><enclosure url=", "<!--", "=", "==", "+", "-", "_", ".", "..", ",", " ", "\n", "\t", "\0", "\u{FEFF}", "\u{202E}",
                    "aHR0c", "aHR0cHM6Ly9", "Ly9", "aHR0cHM6Ly9jZG4uZXhhbXBsZS9hLm1wNA==", "A", "x", "X", "é", "漢字", "😀", "٣٤", "९०", "12", "1920", "1920x1080", "٣٤x٥٦", "99999999999999999999", "w_", "h_", "w=", "?w=", "?url=", "#", ":", "@", "@2x", "-large", "thumb", "original", "cdn.example", "www.", "youtube.com/watch?v=", "youtu.be/", "vimeo.com/", "upload.wikimedia.org/wikipedia/commons/thumb/a/ab/", "px-", ".mp4", ".m3u8", ".jpg", ".zip", ".tar.gz", ".7z.001", "1:02:03", "duration", "{", "}", "[", "]", "null"]
        let deadline = Date().addingTimeInterval(6), base = URL(string: "https://site.example/folder/page.html?x=1")!
        var tried = 0
        while tried < 300 || Date() < deadline { // on a busy Mac, six seconds are over before much has been tried
            let text = (0..<random(14) + 1).map { _ in bits[random(bits.count)] }.joined()
            _ = PageScan.html(text, at: base)
            _ = PageScan.feed(text, at: base)
            _ = PageScan.css(text, at: base)
            _ = PageScan.seconds(text)
            _ = ContentFinder.clean(text, on: base)
            _ = ContentFinder.remains(of: text)
            _ = ContentFinder.height(text)
            _ = ContentFinder.contents(Data(text.utf8))
            _ = ContentFinder.isLocal(text)
            for url in PageScan.addresses(in: text, at: base).map(\.url) + [URL(string: text, relativeTo: base), URL(string: "https://a.example/" + text), URL(string: "https://" + text)].compactMap({ $0?.absoluteURL }) {
                _ = ContentFinder.version(of: url)
                _ = ContentFinder.judge(url, type: text, disposition: "attachment; filename=" + text, wanted: text, title: text)
                _ = (ContentFinder.key(url), ContentFinder.file(behind: url), ContentFinder.video(at: url), ContentFinder.mayPlay(url), ContentFinder.isNoise(url), ContentFinder.isLibrary(url), ContentFinder.saysDownload(url, text), ContentFinder.isDecoration(url, width: nil, height: nil))
            }
            tried += 1
        }
    }
    // MARK: What a review found

    /// A name can be as long as a file system allows, and then there is no room for a number.
    func testLongNames() async throws {
        let long = String(repeating: "雨", count: 80)
        let site = try PageServer(["/": html("<title>\(long)</title><video src=/a/720.mp4></video><video src=/b/720.mp4></video><video src=/c/720.mp4></video>"), "/a/720.mp4": file("video/mp4"), "/b/720.mp4": file("video/mp4"), "/c/720.mp4": file("video/mp4")])
        let (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")))
        XCTAssertEqual(Set(left.map(\.name)).count, 3)
        XCTAssertTrue(left.allSatisfy { $0.name.utf8.count <= 220 && $0.name.hasSuffix(".mp4") && $0.name.hasPrefix("雨雨") }, "\(left.map(\.name))")
        XCTAssertEqual(FileNaming.numbered("Film.mp4", 2), "Film (2).mp4")
        XCTAssertEqual(FileNaming.numbered("README", 3), "README (3)")
        for name in [String(repeating: "x", count: 220), String(repeating: "x", count: 216) + ".mp4", "x." + String(repeating: "y", count: 218), ""] { XCTAssertLessThanOrEqual(FileNaming.numbered(name, 12_345).utf8.count, 220) }
    }

    func testNothingTakesThePlaceOfSomethingElse() async throws {
        let photo = file("image/jpeg", 50_000)
        let site = try PageServer(["/": html("<title>Gallery</title><img src='/p/cat.jpg?w=400'><a href='/p/cat.jpg'><img src='/t/kitty-1.jpg'></a><a href='/film.mp4'>The film</a><img src='/t/kitty-1-800x600.jpg'>"),
                                   "/p/cat.jpg?w=400": photo, "/p/cat.jpg": photo, "/t/kitty-1.jpg": photo, "/film.mp4": file("video/mp4", 90_000), "/t/kitty-1-800x600.jpg": photo])
        let (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")))
        XCTAssertEqual(left.first { $0.url.path == "/film.mp4" }?.title, "The film")
        XCTAssertTrue(left.contains { $0.url.path == "/p/cat.jpg" && $0.url.query == nil })
        XCTAssertFalse(left.contains { $0.url.path == "/t/kitty-1.jpg" }, "the small picture on the link")
        // If there is nothing behind the link, the small picture is what there is.
        let broken = try PageServer(["/": html("<a href='/large.jpg'><img src='/small.jpg'></a>"), "/small.jpg": photo])
        let (_, rest, _) = try await finish(finder(broken.base.appendingPathComponent("/")))
        XCTAssertEqual(rest.map(\.name), ["small.jpg"])
        XCTAssertEqual(rest.first?.size, 50_000)
    }

    func testLeavesAloneWhatDoesSomething() async throws {
        // Everything that the reviewer saw being requested, and their like.
        let harmful = ["/files/12/trash", "/downloads/clear", "/files/deleteAll", "/files/12/removeFromShare", "/cgi-bin/order.pl?item=5&qty=1", "/like.pl", "/dl/vote", "/api/user/deactivate", "/api/video/123/vote", "/download/12/cancel", "/file/unsubscribe", "/files/7/markAllRead", "/download.php?action=delete&id=4",
                       "/get.php?do=logOut", "/export?cmd=wipe", "/files/12/share_remove", "/attachment/9/approve", "/signOut", "/file?add-to-cart=5", "/media/12/like"]
        // These could be a file, but having a look may already use them up.
        let precious = ["/download/premium?confirm=1": "Premium download", "/attachment.php?aid=9": "Download (costs 10 credits)", "/dl/8f3a9c": "Download your book", "/download/ticket/aB3dE9xQ2zK1": "Download"]
        let site = try PageServer(["/": html("<title>Files</title>" + (harmful.map { "<a href='\($0)'>Download</a>" } + precious.map { "<a href='\($0.key)'>\($0.value)</a>" }).joined() + "<a href='/dl/8f3a9c21/ebook.epub'>Your book</a><script>fetch('/api/video/9/vote');fetch('/api/user/1');fetch('/api/video/42/config');fetch('/api/settings')</script>"),
                                   "/api/video/42/config": text("{\"file\":\"/hidden.mp4\"}", "application/json"), "/hidden.mp4": file("video/mp4")])
        let leads = ["/session/extend", "/poll?wait=30", "/ajax/removeItem?id=3", "/graphql?op=Like&id=5", "/x/8812/list"].map { Lead(url: URL(string: site.base.absoluteString + $0)!, way: .request) }
            // Only written in a script. The page may ask for these when somebody presses a button.
            + ["/api/user/2", "/account/orders/7", "/api/video/9/vote"].map { Lead(url: URL(string: site.base.absoluteString + $0)!, way: .mention) }
        let (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/"), leads))
        XCTAssertEqual(Set(site.requests), ["/", "/api/video/42/config", "/hidden.mp4", "/x/8812/list"])
        XCTAssertEqual(site.requests.count, Set(site.requests).count, "asked twice")
        XCTAssertEqual(Set(left.compactMap(\.title)), Set(precious.values).union(["Your book"]), "on offer, without a look at it")
        XCTAssertTrue(left.filter { $0.title != nil }.allSatisfy { $0.size == nil })
        // With this name, the download takes the one that the server gives it.
        XCTAssertEqual(left.first { $0.title == "Download your book" }?.name, "8f3a9c")
    }

    func testRiskyAddresses() {
        for s in ["/files/12/trash", "/files/deleteAll", "/files/12/removeFromShare", "/cgi-bin/order.pl?item=5&qty=1", "/like.pl", "/api/user/deactivate", "/api/video/123/vote", "/vote/123", "/Posts/Delete/5", "/x.php?do=removeItem", "/account/log-off", "/LogOut"] { XCTAssertTrue(SiteGrabber.isRisky(URL(string: "https://x.com" + s)!), s) }
        // Pages about something. The site grabber reads them.
        for s in ["/tag/star", "/wiki/Pin", "/like-a-rolling-stone", "/how-to-delete-old-photos", "/order/12", "/share/12", "/books/how-to-cancel.pdf", "/report/2026", "/start", "/posts/12", "/delete.pdf", "/downloads/clear"] { XCTAssertFalse(SiteGrabber.isRisky(URL(string: "https://x.com" + s)!), s) }
        for s in ["/downloads/clear", "/dl/vote"] { XCTAssertTrue(SiteGrabber.isRisky(URL(string: "https://x.com" + s)!, inDoubt: true), s) }
        XCTAssertEqual(SiteGrabber.words(in: "removeFrom_share-2Me"), ["remove", "from", "share", "2", "me"])
        func isPrecious(_ s: String, _ text: String? = nil) -> Bool { ContentFinder.isPrecious(URL(string: s)!, text) }
        for s in ["https://shop.com/dl/8f3a9c/ebook.epub", "https://shop.com/dl/dQw4w9WgXcQ/a.zip", "https://shop.com/get/Xk3f9sL0pQ2/a.pdf", "https://shop.com/file?token=9f8e7d6c5b4a", "https://shop.com/x/9f8e7d6c5b4a39281706f5e4/a.pdf"] { XCTAssertTrue(isPrecious(s), s) }
        for s in ["https://a.com/download/v1.2/app.dmg", "https://cdn.a.com/dl/8f3a9c/a.zip", "https://github.com/a/b/releases/download/1.0/a.zip", "https://a.com/files/report-2026.pdf", "https://a.com/dl/a.zip?X-Amz-Signature=9f8e7d6c5b4a39281706f5e4&X-Amz-Date=20261228T000000Z", "https://a.com/wp-content/uploads/9f8e7d6c5b4a39281706f5e4/a.pdf", "https://archive.org/download/BigBuckBunny_124/film.avi", "https://a.com/download/BigBuckBunny_124", "https://a.com/dl/iPhone15ProMax/a.zip", "https://a.com/download/windows10x64/a.exe"] { XCTAssertFalse(isPrecious(s), s) }
        for s in ["Download (5 credits)", "Download ($2)", "下载 (扣除 10 积分)", "Скачать (5 ₽)", "Скачать за 50 руб.", "Herunterladen (kostet 3 Punkte)", "Télécharger (2 crédits)", "Download (₹20)", "ダウンロード ¥300", "ダウンロード（300円）", "İndir (5 puan)"] { XCTAssertTrue(isPrecious("https://a.com/get/1", s), s) }
        for s in ["Download", "Herunterladen", "Kostenlos herunterladen", "下载", "ダウンロード", "Скачать", "Monet, Seerosen (12 MB)", "Version 1.20 for Mac"] { XCTAssertFalse(isPrecious("https://a.com/get/1", s), s) }
    }

    /// The key to a video is often on the page's own server, behind its login, while the pieces are somewhere else.
    func testStreamsKeepThePagesCookies() async throws {
        let list = "application/vnd.apple.mpegurl", keyed = Self.inner.replacingOccurrences(of: "#EXTINF:60", with: "#EXT-X-KEY:METHOD=AES-128,URI=\"KEY\"\n#EXTINF:60")
        let cdn = try PageServer(["/v.m3u8": text(keyed, list), "/a.zip": file("application/zip")]), away = "http://localhost:\(cdn.base.port!)"
        let site = try PageServer(["/course/7": .init(body: Data("<title>Lesson</title><video src='\(away)/v.m3u8'></video><a href='\(away)/a.zip'>a</a>".utf8), headers: ["Set-Cookie": "lesson=7; Path=/api"])]), page = site.base.appendingPathComponent("course/7")
        let visitor = RequestSpec(url: page, cookies: [.init(name: "login", value: "x", domain: "127.0.0.1"), .init(name: "other", value: "y", domain: "elsewhere.example")])
        let f = ContentFinder(page: page, visitor: visitor, border: Border(around: page, isLocal: { _ in false }, leadsHome: { _ in false }), reader: { _, _, _ in throw Engine.nothing })
        let (_, left, _) = try await finish(f)
        XCTAssertEqual(Set(try XCTUnwrap(left.first { $0.kind == .video }).request.cookies.map(\.name)), ["login", "lesson"])
        XCTAssertEqual(try XCTUnwrap(left.first { $0.kind == .archive }).request.cookies, [], "a plain file on another server has no use for them")
    }

    func testStreamsStayOutOfTheUsersNetworkToo() async throws {
        let list = "application/vnd.apple.mpegurl", router = try PageServer(["/reboot": html("ok"), "/v.m3u8": text(Self.inner, list)]), inside = "http://localhost:\(router.base.port!)"
        func master(_ inner: String) -> PageServer.Reply { text("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900,RESOLUTION=640x360\n\(inner)\n", list) }
        let site = try PageServer(["/": html("<title>Evil</title><video src=/a.m3u8></video><video src=/b.m3u8></video><video src=/c.m3u8></video>"), "/a.m3u8": master("/jump.m3u8"), "/jump.m3u8": .init(body: Data(), headers: ["Location": inside + "/reboot"], status: 302),
                                   "/b.m3u8": master(inside + "/v.m3u8"), "/c.m3u8": .init(body: Data(), headers: ["Location": inside + "/v.m3u8"], status: 302)])
        let page = site.base.appendingPathComponent("/")
        let (_, left, _) = try await finish(finder(page))
        XCTAssertEqual(left, [])
        let border = Border(around: page, isLocal: { $0 == "localhost" }, leadsHome: { _ in false })
        // The best quality is fine, and the other one isn't. Nobody would look at that before the download.
        let half = try PageServer(["/h.m3u8": text("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=1280x720\n/v.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=900,RESOLUTION=640x360\nhttp://192.168.1.1/reboot.m3u8\n", list), "/v.m3u8": text(Self.inner, list)])
        let choices = try await MediaInspector.stream(RequestSpec(url: half.base.appendingPathComponent("h.m3u8")), proxy: nil, border: Border(around: half.base, isLocal: { $0 != "127.0.0.1" }, leadsHome: { _ in false })).offer.choices
        XCTAssertEqual(choices.count, 2)
        let open = await MediaInspector.open(choices, Border(around: half.base, isLocal: { $0 != "127.0.0.1" }, leadsHome: { _ in false }))
        XCTAssertEqual(open.map(\.label), ["720p"])
        for path in ["a.m3u8", "b.m3u8", "c.m3u8"] {
            do { _ = try await MediaInspector.stream(RequestSpec(url: site.base.appendingPathComponent(path)), proxy: nil, border: border); XCTFail(path) } catch {}
        }
        XCTAssertEqual(router.requests, [])
    }

    /// Whatever the order: the file that the page has a link to stays, and the engine's find goes only if all it has is there.
    func testTheBestVideoIsNeverLost() async throws {
        let site = try PageServer(["/": html("<title>Item</title><video src=/f/bunny.mp4></video><a href=/f/bunny.avi>AVI</a><a href=/f/bunny.ogv>OGG</a><a href=/late.html download>x</a>"), "/two": html("<title>Item</title><video src=/f/bunny.mp4></video><a href=/f/bunny.avi>AVI</a>"),
                                   "/f/bunny.mp4": file("video/mp4", 62_000), "/f/bunny.avi": file("video/x-msvideo", 332_000), "/f/bunny.ogv": file("video/ogg", 47_000)])
        let files = ["ogv", "mp4", "avi"].map { site.base.absoluteString + "/f/bunny." + $0 }
        for wait in [0, 300] {
            let engine = Engine { _, _ in Self.film("7", "Big Buck Bunny", heights: [300, 360, 720], at: "https://tube.example/7", urls: files, seconds: 596) }
            @Sendable func reader(_ page: URL, _ options: [String]) async throws -> [String: Any] { try await Task.sleep(for: .milliseconds(wait)); return try await engine.read(page, options) }
            let all = try await finish(finder(site.base.appendingPathComponent("/")) { p, _, o in try await reader(p, o) })
            XCTAssertEqual(all.left.map(\.url.lastPathComponent).sorted(), ["bunny.avi", "bunny.mp4", "bunny.ogv"], "after \(wait) ms")
            XCTAssertTrue(all.left.allSatisfy { $0.detail == "9:56" && $0.picture?.lastPathComponent == "m.jpg" }, "what the engine knows about it goes for its files")
            // One of them is missing here, so the engine's stays. That has the one in the player as well, but the link counts for itself.
            let some = try await finish(finder(site.base.appendingPathComponent("two")) { p, _, o in try await reader(p, o) })
            XCTAssertEqual(some.left.map(\.name).sorted(), ["Big Buck Bunny.mp4", "bunny.avi"], "after \(wait) ms")
        }
        // If a file turns out not to be there, the engine's find is back.
        let broken = try PageServer(["/": html("<a href=/f/bunny.avi>AVI</a>")])
        let (_, left, _) = try await finish(finder(broken.base.appendingPathComponent("/")) { _, _, _ in Self.film("7", "Big Buck Bunny", heights: [720], at: "https://tube.example/7", urls: [broken.base.absoluteString + "/f/bunny.avi"]) })
        XCTAssertEqual(left.map(\.name), ["Big Buck Bunny.mp4"])
    }

    /// What the user has ticked must not get lost when something else takes its place.
    func testWhoTakesOver() async throws {
        let photo = file("image/jpeg", 50_000), list = "application/vnd.apple.mpegurl"
        let site = try PageServer(["/": html("<title>Item</title><video src=/movie.mp4></video><a href=/get/5>Get it</a><a href=/large.jpg><img src=/small.jpg></a><video src=/v/720.m3u8></video>"), "/movie.mp4": file("video/mp4", 50_000), "/get/5": .init(body: Data(), headers: ["Location": "/a.zip"], status: 302), "/a.zip": file("application/zip"),
                                   "/large.jpg": photo, "/small.jpg": photo, "/v/master.m3u8": text(Self.master, list), "/v/720.m3u8": text(Self.inner, list), "/v/360.m3u8": text(Self.inner, list), "/v/720b.m3u8": text(Self.inner, list)])
        @Sendable func at(_ path: String) -> URL { URL(string: site.base.absoluteString + path)! }
        // The engine and the overview come once the rest is in the list.
        let f = finder(at("/")) { _, _, _ in try await Task.sleep(for: .milliseconds(700)); return Self.film("7", "The film", heights: [360, 720, 1080], at: "https://tube.example/7", urls: [at("/movie.mp4"), at("/v/720.m3u8")].map(\.absoluteString)) }
        f.start()
        var all: [Int: Found] = [:], heirs: [String: String] = [:]
        while true {
            let (p, news) = f.news()
            news.forEach { all[$0.id] = $0 }
            for f in news where f.isGone { heirs[f.url.lastPathComponent] = f.heir.flatMap { all[$0] }?.url.absoluteString }
            if p.isDone { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(heirs, ["movie.mp4": "https://tube.example/7", "720.m3u8": "https://tube.example/7"])
        XCTAssertTrue(all.values.allSatisfy { $0.heir == nil || $0.isGone })
        // A stream that stood for its qualities is replaced as well, and one that isn't there has nobody in its place.
        var finds = Finds(most: 100)
        func add(_ path: String, _ origin: Finds.Note.Origin, inner: [String] = [], files: [String] = [], labels: [String] = []) -> Int? {
            let url = URL(string: "https://a.com/" + path)!
            var note = Finds.Note(tip: Tip(url: url, way: .stream, page: url), origin: origin, inner: Set(inner.map { "a.com/" + $0 }), files: files.map { ["a.com/" + $0] })
            note.isAsked = true
            return finds.add(Found(id: 0, kind: .video, name: path, url: url, page: url, choices: labels.map { MediaChoice(id: $0, label: $0, ext: "mp4", url: url) }, request: RequestSpec(url: url)), note)
        }
        XCTAssertEqual([add("low.m3u8", .stream), add("master.m3u8", .stream, inner: ["low.m3u8"], labels: ["360p"])], [0, 1])
        XCTAssertEqual(finds.news().map(\.heir), [1, nil])
        XCTAssertEqual(add("film", .engine, files: ["master.m3u8", "other.mp4"], labels: ["1080p"]), 2)
        XCTAssertEqual(finds.news().map { [$0.id, $0.heir] }, [[1, 2], [2, nil]], "and through that also for the first")
        finds.lose(2)
        XCTAssertEqual(finds.news().map { [$0.id, $0.heir] }, [[1, nil], [2, nil]])
        finds.lose(1)
        XCTAssertEqual(finds.news().filter(\.isGone).map { [$0.id, $0.heir] }, [[1, nil]])
        // Both of them come before anybody has looked again.
        finds = Finds(most: 100)
        XCTAssertEqual(add("low.m3u8", .stream), 0)
        XCTAssertEqual(finds.news().map(\.heir), [nil])
        _ = (add("master.m3u8", .stream, inner: ["low.m3u8"], labels: ["360p"]), add("film", .engine, files: ["master.m3u8", "other.mp4"], labels: ["1080p"]))
        XCTAssertEqual(finds.news().filter { $0.id != 1 }.map { [$0.id, $0.heir] }, [[0, 2], [2, nil]])
    }

    /// One quality of a stream can be in the list by itself when its overview comes, which then has its place and its name.
    func testAnOverviewThatComesLate() {
        var finds = Finds(most: 100)
        func add(_ path: String, inner: [String] = []) -> Int? {
            let url = URL(string: "https://a.com/" + path)!
            return finds.add(Found(id: 0, kind: .video, name: "Rain.mp4", url: url, page: url, request: RequestSpec(url: url)), .init(tip: Tip(url: url, way: .stream, page: url), origin: .stream, inner: Set(inner.map { "a.com/" + $0 }), isAsked: true), or: (path.components(separatedBy: "/")[0]) + ".mp4")
        }
        XCTAssertEqual(add("marsh/720.m3u8"), 0)
        XCTAssertEqual(finds.news().map(\.name), ["Rain.mp4"])
        XCTAssertEqual(add("marsh/master.m3u8", inner: ["marsh/1080.m3u8", "marsh/720.m3u8"]), 1)
        XCTAssertEqual(finds.news().map { [$0.name, $0.isGone ? "gone" : "", $0.heir.map(String.init) ?? ""] }, [["Rain.mp4", "gone", "1"], ["Rain.mp4", "", ""]])
        // Another stream has no claim to it.
        XCTAssertEqual(add("bridge/master.m3u8", inner: ["bridge/720.m3u8"]), 2)
        XCTAssertEqual(finds.news().map(\.name), ["bridge.mp4"])
    }

    func testOnePictureInManySizes() async throws {
        let photo = file("image/jpeg", 90_000), widths = [320, 640, 960, 1280, 1920]
        var replies: [String: PageServer.Reply] = [:], body = "<title>P</title>"
        for name in [{ "/i/cat-\($0).jpg" }, { "/i/\(["320": "a81f0c", "640": "9b2d77", "960": "c4e1aa", "1280": "07fb3e", "1920": "5d90cb"]["\($0)"]!).jpg" }, { "/i/width/\($0)/dog.jpg" }, { "/v2/resize:fit:\($0)/fox.png" }] as [(Int) -> String] {
            for w in widths { replies[name(w)] = photo }
            body += "<img src='\(name(320))' srcset='\(widths.map { "\(name($0)) \($0)w" }.joined(separator: ", "))' alt='x'>"
        }
        body += "<picture><source type=image/avif srcset='/o/owl-800.avif 800w, /o/owl-1600.avif 1600w'><source srcset='/o/owl-800.webp 800w, /o/owl-1600.webp 1600w'><img src='/o/owl-800.jpg' srcset='/o/owl-800.jpg 800w, /o/owl-1600.jpg 1600w'></picture>"
        for t in ["avif", "webp", "jpg"] { for w in [800, 1600] { replies["/o/owl-\(w).\(t)"] = photo } }
        replies["/"] = html(body)
        let site = try PageServer(replies)
        let (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")))
        XCTAssertEqual(left.map(\.url.path), ["/i/cat-1920.jpg", "/i/5d90cb.jpg", "/i/width/1920/dog.jpg", "/v2/resize:fit:1920/fox.png", "/o/owl-1600.jpg"])
    }

    func testNumbersInNamesAreNotSizes() async throws {
        let photo = file("image/jpeg", 200_000)
        let galleries: [[String]] = [(1...12).map { String(format: "s%02d.jpg", $0) }, (1...12).map { String(format: "w%03d.jpg", $0) }, ["print-20x30.jpg", "print-30x40.jpg", "print-16x20.jpg"], ["film-16x9.jpg", "film-21x9.jpg"], ["h10-front.jpg", "h11-front.jpg", "h12-front.jpg"], ["s300.jpg", "s400.jpg"], ["300x200.jpg", "600x400.jpg"], ["photo-1024.jpg", "photo-1025.jpg"]]
        for (n, names) in galleries.enumerated() {
            var replies = Dictionary(uniqueKeysWithValues: names.map { ("/g\(n)/" + $0, photo) })
            replies["/shown"] = html(names.map { "<img src='/g\(n)/\($0)'>" }.joined()); replies["/linked"] = html(names.map { "<a href='/g\(n)/\($0)'>\($0)</a>" }.joined())
            let site = try PageServer(replies)
            for page in ["shown", "linked"] {
                let (_, left, _) = try await finish(finder(site.base.appendingPathComponent(page)))
                XCTAssertEqual(left.map(\.name), names, page)
            }
        }
        // Wallpapers come in sizes to choose from, and each of them is on offer.
        let site = try PageServer(["/": html("<img src=/w-300x200.jpg><a href=/w-1920x1080.jpg>HD</a><a href=/w-3840x2160.jpg>4K</a>"), "/w-300x200.jpg": photo, "/w-1920x1080.jpg": photo, "/w-3840x2160.jpg": photo])
        let (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")))
        XCTAssertEqual(left.map(\.name), ["w-1920x1080.jpg", "w-3840x2160.jpg"])
    }

    func testDifferentFilesStayApart() async throws {
        let list = "application/vnd.apple.mpegurl"
        var replies: [String: PageServer.Reply] = [:], body = "<title>Lessons</title>"
        for p in ["/get.mp4?v=", "/ep.mp4?s=1&e=", "/tok.mp4?token=", "/x.zip?hash=", "/img.php?f=", "/y.jpg?c="] { for n in 1...3 { let a = p + (p.contains("img") ? "p\(n).jpg" : "\(n)"); replies[a] = file(p.contains("mp4") ? "video/mp4" : p.contains("zip") ? "application/zip" : "image/jpeg", 30_000 + n); body += p.contains("img") ? "<img src='\(a)'>" : "<a href='\(a)'>Number \(n)</a>" } }
        // As long as each other, in the same folder, and still four videos.
        for n in ["jump", "swim", "run", "sleep"] { replies["/clips/\(n).m3u8"] = text("#EXTM3U\n#EXT-X-TARGETDURATION:15\n#EXTINF:15,\n\(n)1.ts\n#EXTINF:15,\n\(n)2.ts\n#EXT-X-ENDLIST", list); body += "<video src=/clips/\(n).m3u8></video>" }
        replies["/"] = html(body)
        let site = try PageServer(replies), (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")))
        XCTAssertEqual(left.count, 22, "\(left.map(\.url.absoluteString))")
        XCTAssertEqual(left.filter { $0.url.path.hasPrefix("/clips/") }.count, 4)
        XCTAssertTrue(left.allSatisfy { !($0.name as NSString).pathExtension.isEmpty }, "\(left.map(\.name))")

        // Made by the same program, which puts every quality into a folder that is called the same.
        for folder in ["stream_0", "1080p_5000k", "hls_1080p", "20261228"] {
            var clips: [String: PageServer.Reply] = [:]
            let names = ["jump", "swim", "run", "sleep"]
            for n in names {
                clips["/\(n)/master.m3u8"] = text("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=1280x720\n\(folder)/index.m3u8", list)
                clips["/\(n)/\(folder)/index.m3u8"] = text("#EXTM3U\n#EXT-X-TARGETDURATION:15\n#EXTINF:15,\n0.ts\n#EXTINF:15,\n1.ts\n#EXT-X-ENDLIST", list)
            }
            clips["/"] = html("<title>Clips</title>" + names.map { "<video src=/\($0)/master.m3u8></video>" }.joined())
            let site = try PageServer(clips), page = site.base.appendingPathComponent("/")
            let (_, apart, _) = try await finish(finder(page))
            XCTAssertEqual(apart.count, 4, folder)
            // The engine only knows one video there, and it isn't clear which.
            let (_, more, _) = try await finish(finder(page) { _, _, _ in Self.film("7", "Our film", heights: [720], at: "https://tube.example/7", seconds: 30) })
            XCTAssertEqual(more.count, 5, folder)
        }
        func trail(_ path: String) -> String { ContentFinder.trail(URL(string: "https://cdn2.a.com" + path)!) }
        for path in ["/s=81f0/8f3a9c21/1.ts", "/x/8d6e3a00-02c9-11f2-abcf-c1c05d62fe1b/720p/1.ts", "/v/1234567890/1.ts", "/x/dQw4w9WgXcQ/hls_1080p/1.ts"] { XCTAssertEqual(trail(path), path.split(separator: "/").dropFirst().joined(separator: "/")) }
        XCTAssertEqual(trail("/jump/stream_0/1.ts"), "a.com/jump/stream_0/1.ts")
    }

    func testGoingOnAfterStopping() async throws {
        let site = try PageServer(["/": html("<title>Page</title><iframe src='https://www.youtube.com/embed/dQw4w9WgXcQ'></iframe><iframe src='https://player.vimeo.com/video/22439234'></iframe>")])
        // The three ask at the same time. Without a lock, one of them may not count, and this would wait for ever.
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let f = finder(site.base.appendingPathComponent("/")) { page, _, _ in
            asked.withLock { $0 += 1 }
            try await Task.sleep(for: .milliseconds(400))
            guard page.host != "127.0.0.1" else { throw Engine.nothing }
            return Self.film(page.lastPathComponent, "Film " + page.lastPathComponent, heights: [720], at: page.absoluteString).merging(["extractor_key": page.host == "www.youtube.com" ? "Youtube" : "Vimeo"]) { $1 }
        }
        f.start()
        while asked.withLock({ $0 }) < 3 { try await Task.sleep(for: .milliseconds(10)) }
        f.stop()
        try await Task.sleep(for: .milliseconds(100))
        let (_, left, _) = try await finish(f)
        XCTAssertEqual(Set(left.map(\.name)), ["Film dQw4w9WgXcQ.mp4", "Film 22439234.mp4"])
    }

    func testFilesOfEveryKind() async throws {
        var recording = Data(); for _ in 0..<200 { recording.append(0x47); recording.append(Data(repeating: 1, count: 187)) }
        let files: [(String, PageServer.Reply, String)] = [
            ("/recording.ts", .init(type: "video/mp2t", body: recording), ""), ("/data.json", text("{\"a\":1}", "application/json"), "download='data.json'"), ("/plain.json", text("{\"a\":1}", "application/json"), ""), ("/table.xml", text("<table/>", "application/xml"), "download"), ("/style.css", text("a{}", "text/css"), "download"),
            ("/tool.py", text("print(1)", "text/x-python"), ""), ("/note.ipynb", text("{}", "application/x-ipynb+json"), ""), ("/dump.sql", text("create table a;", "application/sql"), ""), ("/beep.mp3", file("audio/mpeg", 2900), ""), ("/ding.wav", file("audio/wav", 500), ""), ("/spark.mp4", file("video/mp4", 15_000), ""),
            ("/part.r00", file(), ""), ("/part.z01", file(), ""), ("/tape.7z.001", file("application/x-7z-compressed"), ""), ("/tape.7z.002", file("application/x-7z-compressed"), ""), ("/words.srt", text("1", "application/x-subrip"), ""),
        ]
        var replies = Dictionary(uniqueKeysWithValues: files.map { ($0.0, $0.1) })
        replies["/"] = html(files.map { "<a href='\($0.0)' \($0.2)>x</a>" }.joined() + "<a href='ftp://ftp.example.com/pub/big.iso'>Big <b>image</b></a><a href='ftp://ftp.example.com/pub/'>Folder</a><a href='/feed.xml'>News</a><a href=/map.xml>Map</a><script src=/a.js></script>")
        replies["/feed.xml"] = text("<rss><channel><item><title>First</title><enclosure url='/first.mp3' length='900000' type='audio/mpeg'/></item></channel></rss>", "text/xml")
        replies["/map.xml"] = text("<?xml version='1.0'?><urlset><url><loc>http://x.example/a</loc></url></urlset>", "text/xml")
        replies["/a.js"] = text("play('/one.ts');play('/beep2.mp3')", "text/javascript"); replies["/one.ts"] = .init(type: "video/mp2t", body: recording); replies["/beep2.mp3"] = file("audio/mpeg", 900)
        let site = try PageServer(replies), (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")))
        XCTAssertEqual(Set(left.map(\.url.lastPathComponent)), Set(files.map { String($0.0.dropFirst()) } + ["big.iso", "first.mp3"]))
        XCTAssertEqual(left.first { $0.name == "big.iso" }.map { [$0.url.absoluteString, $0.title, "\($0.kind)"] }, ["ftp://ftp.example.com/pub/big.iso", "Big image", "program"])
        XCTAssertEqual(left.first { $0.url.path == "/tape.7z.001" }?.name, "tape.7z.001")
        XCTAssertEqual(left.first { $0.url.path == "/tape.7z.001" }?.kind, .archive)
        XCTAssertEqual(left.first { $0.url.path == "/recording.ts" }?.kind, .video)
    }

    func testLinksThatSayWhatTheyAre() async throws {
        let texts = ["PDF", "View PDF", "Annual report (PDF, 2 MB)", "Report [pdf, 1.2MB]", "The minutes of the meeting that the board held in the spring of 2026 as PDF", "EPUB (illustrated)", "All that has ever been said about the weather in this town (PDF, 1.2 MB)"]
        let others = ["Our people", "How to open a PDF that somebody has sent to you by mail", "Zipper", "csvs"]
        var replies = Dictionary(uniqueKeysWithValues: texts.indices.map { ("/view/\($0)", file("application/pdf", 40_000 + $0)) } + others.indices.map { ("/about/\($0)", html("a page")) })
        replies["/"] = html("<title>Papers</title>" + texts.enumerated().map { "<a href=/view/\($0)>\($1)</a>" }.joined() + others.enumerated().map { "<a href=/about/\($0)>\($1)</a>" }.joined())
        let site = try PageServer(replies), (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")))
        XCTAssertEqual(left.map(\.url.path).sorted(), texts.indices.map { "/view/\($0)" })
        XCTAssertEqual(left.first { $0.title == texts[2] }?.name, "Annual report.pdf")
        XCTAssertFalse(site.requests.contains { $0.hasPrefix("/about") }, "nothing speaks for a file")
    }

    func testAPlainListOfSongs() async throws {
        let list = "#EXTM3U\r\n#EXTINF:123,Somebody - Something\r\n01 Something.mp3\r\n#EXTINF:-1 x=\"1\",On air\r\nhttp://127.0.0.1:1/air.mp3\r\n\r\n# a remark\r\n../other/Größe.mp3\r\nC:\\Music\\mine.mp3\r\n", songs = PageScan.songs(list, at: URL(string: "https://a.com/music/all.m3u")!)
        XCTAssertEqual(songs.map(\.url.absoluteString), ["https://a.com/music/01%20Something.mp3", "http://127.0.0.1:1/air.mp3", "https://a.com/other/Gr%C3%B6%C3%9Fe.mp3"])
        XCTAssertEqual(songs.map(\.title), ["Somebody - Something", "On air", nil])
        XCTAssertEqual(songs.map(\.seconds), [123, nil, nil])
        XCTAssertEqual(PageScan.songs(String(repeating: "a.mp3\n", count: 9000), at: here).count, 500)
        let site = try PageServer(["/": html("<title>Songs</title><a href=/music/all.m3u>Play all</a>"), "/music/all.m3u": text(list.replacingOccurrences(of: "http://127.0.0.1:1/", with: "/"), "audio/x-mpegurl"), "/music/01%20Something.mp3": file("audio/mpeg")])
        let (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")))
        XCTAssertEqual(left.first { $0.name == "01 Something.mp3" }.map { [$0.title, $0.detail] }, ["Somebody - Something", "2:03"])
    }

    /// Some pages have the name and password for their files in the links.
    func testALoginInAnAddress() async throws {
        let elsewhere = try PageServer(["/moved.zip": file("application/zip")]), away = "http://localhost:\(elsewhere.base.port!)"
        let files = try PageServer(["/a%20b.zip": file("application/zip", 40_000), "/jump.zip": .init(body: Data(), headers: ["Location": away + "/moved.zip"], status: 302)], login: "guest:s@cret"), port = files.base.port!
        let site = try PageServer(["/": html("<title>Files</title><a href='http://guest:s%40cret@127.0.0.1:\(port)/a%20b.zip'>a</a><a href='http://guest:s%40cret@127.0.0.1:\(port)/jump.zip'>b</a><a href='ftp://me:mine@ftp.example.com/c.zip'>c</a><a href=/d.zip>d</a>"), "/d.zip": file("application/zip")]), page = site.base.appendingPathComponent("/")
        let (_, left, _) = try await finish(ContentFinder(page: page, border: Border(around: page, isLocal: { _ in false }, leadsHome: { _ in false })) { _, _, _ in throw Engine.nothing })
        XCTAssertEqual(left.map(\.name), ["a b.zip", "jump.zip", "d.zip", "c.zip"])
        XCTAssertEqual(left.first?.size, 40_000)
        XCTAssertFalse(left.contains { $0.url.absoluteString.contains("@") }, "nobody needs to see it")
        // The download gets both, and gives them to that server alone.
        var list = FinderList()
        list.add(left)
        XCTAssertEqual(left.map { list.offer(for: $0.id)?.request.login.map { [$0.user, $0.password] } }, [["guest", "s@cret"], ["guest", "s@cret"], nil, ["me", "mine"]])
        XCTAssertEqual(Set(files.logins), ["guest:s@cret"])
        XCTAssertEqual([elsewhere.logins, site.logins], [[], []])
        XCTAssertEqual(elsewhere.requests, ["/moved.zip"])
        // Or the user has typed in the page like that.
        let own = try PageServer(["/": html("<title>Mine</title><a href=/a.zip>a</a>"), "/a.zip": file("application/zip")], login: "guest:s@cret"), typed = URL(string: "http://guest:s%40cret@127.0.0.1:\(own.base.port!)/")!, engine = Engine { _, _ in throw Engine.nothing }
        let (_, mine, _) = try await finish(finder(typed) { p, _, o in try await engine.read(p, o) })
        XCTAssertEqual(mine.map(\.url.absoluteString), ["http://127.0.0.1:\(own.base.port!)/a.zip"])
        XCTAssertEqual(mine.first?.request.login?.password, "s@cret")
        XCTAssertEqual(engine.asked, [typed], "it knows what to do with that")
    }

    func testManyLinksWithoutAName() async throws {
        var replies = ["/": html("<title>Papers</title>" + (1...700).map { "<a href='/download.php?id=\($0)'>Paper number \($0) (PDF)</a>" }.joined())]
        for n in 1...700 { replies["/download.php?id=\(n)"] = file("application/pdf", 20_000 + n) }
        let site = try PageServer(replies), (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")), 60)
        XCTAssertEqual(left.count, 700, "after a few hundred it is clear what the rest are")
        XCTAssertEqual(Set(left.map(\.name)), Set((1...700).map { "Paper number \($0).pdf" }))
        XCTAssertLessThanOrEqual(site.requests.count, 401)
        // Where that isn't clear, it says that there may be more.
        var mixed = ["/": html((1...600).map { "<a href='/download.php?id=\($0)'>Thing \($0)</a>" }.joined())]
        for n in 1...600 { mixed["/download.php?id=\(n)"] = n % 2 == 0 ? file("application/pdf") : file("application/zip") }
        let other = try PageServer(mixed), (progress, some, _) = try await finish(finder(other.base.appendingPathComponent("/")), 60)
        XCTAssertGreaterThanOrEqual(some.count, 390)
        XCTAssertEqual(progress.note?.contains("may be more"), true)
    }

    /// "Downloads" in the menu of a website leads to everything that it has, on every one of its pages.
    func testSomebodysArchive() async throws {
        func links(_ name: String, _ count: Int) -> String { (1...count).map { "<a href=/f/\(name)\($0).zip>\($0)</a><a href='/f/\(name)\($0).zip#x'>again</a>" }.joined() }
        func data(_ name: String, _ count: Int) -> PageServer.Reply { text("[" + (1...count).map { "\"/f/\(name)\($0).zip\"" }.joined(separator: ",") + "]", "application/json") }
        var replies = ["/": html("<title>About us</title><a href=/downloads/>Downloads</a><a href=/get/tool>Download the tool</a><a href=/all.json>All of them</a><a href=/few.json>The latest</a><script>load('/gallery.json')</script>"),
                       "/downloads/": html(links("old", 150)), "/get/tool": html(links("tool", 90)), "/all.json": data("all", 150), "/few.json": data("few", 5), "/gallery.json": data("mine", 150)]
        for (name, count) in [("old", 150), ("tool", 90), ("all", 150), ("few", 5), ("mine", 150)] { for n in 1...count { replies["/f/\(name)\(n).zip"] = file("application/zip") } }
        let site = try PageServer(replies), (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")), 60)
        let names = left.map { $0.name.prefix { $0.isLetter } }
        XCTAssertEqual(["old", "tool", "all", "few", "mine"].map { name in names.filter { $0 == name }.count }, [0, 90, 1, 6, 150], "what the page itself loads is part of it, and the lists are files as well")
    }

    func testNumbersCloseUp() async throws {
        // Three videos of the same name. The first two aren't there.
        let site = try PageServer(["/": html("<title>Rain</title><video src=/a/720.mp4></video><video src=/b/720.mp4></video><video src=/c/720.mp4></video><video src=/d/720.mp4></video>"), "/c/720.mp4": file("video/mp4"), "/d/720.mp4": file("video/mp4")])
        let (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")))
        XCTAssertEqual(left.map(\.name), ["Rain 720.mp4", "Rain 720 (2).mp4"])
    }

    /// Answers every request with the same, or not at all.
    private func asks(_ files: Int, of server: PageServer, _ page: String) async throws -> (Int, ContentFinder.Progress, [Found], Double) {
        let begun = Date(), site = try PageServer(["/": html((1...files).map { "<a href='\(page)/\($0).zip'>x</a>" }.joined())])
        let (progress, left, _) = try await finish(finder(site.base.appendingPathComponent("/")), 60)
        return (server.requests.count, progress, left, Date().timeIntervalSince(begun))
    }

    func testGivesServersABreak() async throws {
        let busy = try PageServer(Dictionary(uniqueKeysWithValues: (1...900).map { ("/\($0).zip", PageServer.Reply(body: Data(), headers: ["Retry-After": "120"], status: 429)) }))
        let (count, progress, left, seconds) = try await asks(900, of: busy, busy.base.absoluteString)
        XCTAssertLessThan(count, 20, "two minutes are too long to wait for")
        XCTAssertEqual(left.count, 900, "they are on the page, so they are in the list")
        XCTAssertEqual(progress.note?.contains("sizes are missing"), true)
        XCTAssertLessThan(seconds, 5)
        // Nobody is there at all.
        let (_, quiet, rest, wait) = try await asks(900, of: busy, "http://127.0.0.1:1")
        XCTAssertEqual(rest.count, 900)
        XCTAssertEqual(quiet.note?.contains("doesn’t answer"), true)
        XCTAssertLessThan(wait, 10)
    }

    func testWaitsForServersThatAreBusyForAMoment() async throws {
        let list = "application/vnd.apple.mpegurl"
        var replies = Dictionary(uniqueKeysWithValues: (1...60).map { ("/\($0).zip", file("application/zip")) })
        replies["/v.m3u8"] = text(Self.inner, list)
        replies["/"] = html("<title>Files</title><video src=/v.m3u8></video>" + (1...60).map { "<a href=/\($0).zip>x</a>" }.joined())
        let site = try PageServer(replies, busyFor: 9)
        let (progress, left, _) = try await finish(finder(site.base.appendingPathComponent("/")))
        XCTAssertEqual(left.filter { $0.size == 30_000 }.count, 60)
        XCTAssertEqual(left.filter { $0.kind == .video }.count, 1, "a stream is worth a second question")
        XCTAssertNil(progress.note)
    }

    /// The server doesn't want to be asked any more. What the page shows or the browser has played is there all the same.
    func testStreamsOnAServerThatHasHadEnough() async throws {
        let list = "application/vnd.apple.mpegurl", busy = PageServer.Reply(body: Data(), headers: ["Retry-After": "120"], status: 429), usual = ["Best quality", "1080p", "720p", "480p", "Audio only"]
        var replies = Dictionary(uniqueKeysWithValues: (1...40).map { ("/\($0).zip", busy) })
        for path in ["/late/v.m3u8", "/one/master.m3u8", "/play/7", "/example.m3u8"] { replies[path] = text(Self.inner, list) }
        replies["/"] = html("<title>Concert</title>" + (1...40).map { "<a href=/\($0).zip>x</a>" }.joined())
        // Three servers, as far as their names go. The second lets an overview through, but not what is in it. The third isn't there.
        let site = try PageServer(replies), page = site.base.appendingPathComponent("/")
        let second = try PageServer(["/half/master.m3u8": text("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=1280x720\n720.m3u8", list), "/half/720.m3u8": busy, "/shy.m3u8": .init(body: Data(), status: 403),
                                     "/player/1": html("<base href='\(site.base)/'><script>play({file:'/example.m3u8'})</script>"), "/player/2": html("<base href='\(site.base)/'><script>play({file:'/example.mp4'})</script>")])
        func at(_ path: String) -> URL { URL(string: path.hasPrefix("/") ? site.base.absoluteString + path : path.replacingOccurrences(of: "second/", with: "http://localhost:\(second.base.port!)/").replacingOccurrences(of: "third/", with: "http://[::1]:1/"))! }
        func videos(_ finds: [Found]) -> [String: [String]] { Dictionary(uniqueKeysWithValues: finds.filter { $0.kind == .video }.map { ($0.url.path, $0.choices.map(\.label)) }) }
        func finder(_ leads: [Lead]) -> ContentFinder { ContentFinder(page: page, leads: leads, border: Border(around: page, isLocal: { _ in false }, leadsHome: { _ in false })) { _, _, _ in throw Engine.nothing } }
        let f = finder([Lead(url: at("second/half/master.m3u8"), way: .media), Lead(url: at("third/dead.m3u8"), way: .media)]), first = try await finish(f)
        XCTAssertEqual(first.left.filter { $0.kind == .archive }.count, 40)
        XCTAssertEqual(videos(first.left), ["/half/master.m3u8": usual], "where nobody is there at all, there is no video either")
        XCTAssertEqual(first.progress.note?.contains("sizes are missing"), true)
        // The browser has got the last one. But two of the others aren't there.
        f.add([Lead(url: at("/late/v.m3u8"), way: .stream), Lead(url: at("/one/master.m3u8"), way: .media), Lead(url: at("/play/7"), way: .stream), Lead(url: at("/play/8"), way: .file), Lead(url: at("second/gone.m3u8"), way: .stream), Lead(url: at("second/shy.m3u8"), way: .stream), Lead(url: at("third/live.m3u8"), way: .stream)])
        let then = try await finish(f)
        XCTAssertEqual(videos(then.left), ["/late/v.m3u8": usual, "/one/master.m3u8": usual, "/play/7": usual, "/play/8": [], "/live.m3u8": usual])
        for find in then.left where !find.choices.isEmpty { guard case .tool(find.url, "", _, _)? = find.choices.first?.source else { XCTFail("only the engine can find out what is in it"); continue } }
        XCTAssertTrue(site.requests.allSatisfy { $0 == "/" || $0.hasSuffix(".zip") }, "it was asked all the same")
        XCTAssertEqual(then.progress.note?.contains("sizes are missing"), true)
        // What only a script names may be an example, or long gone.
        for n in 1...2 {
            let g = finder([])
            _ = try await finish(g)
            g.add([Lead(url: at("second/player/\(n)"), way: .frame)])
            let last = try await finish(g)
            XCTAssertEqual(last.left, [])
            XCTAssertEqual(last.progress.note?.contains("there may be more files"), true, "\(n)")
        }
    }

    /// One server takes the call and then says nothing. A video that has been read already doesn't have to wait for that.
    func testAStreamNextToASilentServer() async throws {
        let silent = try NWListener(using: .tcp, on: .any), ready = expectation(description: "a port")
        silent.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        silent.newConnectionHandler = { $0.start(queue: .global()) }
        silent.start(queue: .global())
        defer { silent.cancel() }
        await fulfillment(of: [ready], timeout: 20)
        let site = try PageServer(["/": html("<title>Film</title><video src=/good.m3u8></video><video src='http://127.0.0.1:\(silent.port!.rawValue)/never.m3u8'></video>"), "/good.m3u8": text(Self.inner, "application/vnd.apple.mpegurl")]), page = site.base.appendingPathComponent("/")
        let f = finder(page), begun = Date()
        f.start()
        var (progress, found) = f.news()
        while found.isEmpty, !progress.isDone { try await Task.sleep(for: .milliseconds(20)); (progress, found) = f.news() }
        XCTAssertEqual(found.map(\.name), ["Film.mp4"])
        XCTAssertFalse(progress.isDone, "after \(Date().timeIntervalSince(begun)) s")
        f.stop()
        // Somebody has had enough of waiting. What has been interrupted goes on the next time.
        let g = finder(page)
        found = []
        for round in 1...20 where found.isEmpty { g.start(); try await Task.sleep(for: .milliseconds(100 * round)); g.stop(); found = g.news().1 }
        XCTAssertEqual(found.map(\.name), ["Film.mp4"])
        XCTAssertTrue(g.news().0.isDone)
    }

    /// Larger versions are written in the page, but they aren't on the server any more. Whichever turns up first, the one that
    /// is there stays.
    func testALargerPictureThatIsNotThere() async throws {
        let photo = file("image/jpeg", 50_000), site = try PageServer(["/": html("<title>P</title>"), "/shown": html("<title>P</title><img src=/p/cat-300x200.jpg>"), "/p/cat-300x200.jpg": photo, "/p/cat-600x400.jpg": photo])
        func at(_ path: String) -> URL { site.base.appendingPathComponent(path) }
        let small = Lead(url: at("p/cat-300x200.jpg"), way: .picture), medium = Lead(url: at("p/cat-600x400.jpg"), way: .mention), larger = ["1200x800", "2400x1600"].map { Lead(url: at("p/cat-\($0).jpg"), way: .mention) }
        for (n, leads) in [[small] + larger, larger + [small], [larger[1], small, larger[0]]].enumerated() {
            let (_, left, _) = try await finish(finder(at("/"), leads))
            XCTAssertEqual(left.map { [$0.url.lastPathComponent, "\($0.size ?? 0)"] }, [["cat-300x200.jpg", "50000"]], "order \(n)")
        }
        let (_, best, _) = try await finish(finder(at("/"), larger + [small, medium]))
        XCTAssertEqual(best.map(\.url.lastPathComponent), ["cat-600x400.jpg"], "the largest of those that are there")
        // The same if the better one only turns up when the others have been tried.
        let f = finder(at("/"), larger + [small]), before = try await finish(f)
        XCTAssertEqual(before.left.map(\.url.lastPathComponent), ["cat-300x200.jpg"])
        f.add([medium])
        let after = try await finish(f)
        XCTAssertEqual(after.left.map(\.url.lastPathComponent), ["cat-600x400.jpg"])
        let (_, late, _) = try await finish(finder(at("shown"), larger))
        XCTAssertEqual(late.map(\.url.lastPathComponent), ["cat-300x200.jpg"])
    }

    func testASmallPictureOnALinkThatIsKnownAlready() async throws {
        let photo = file("image/jpeg", 50_000), site = try PageServer(["/": html("<title>P</title><meta property=og:image content=/large.jpg><a href=/large.jpg>View</a><a href=/large.jpg><img src=/small.jpg></a>"), "/large.jpg": photo, "/small.jpg": photo])
        let page = site.base.appendingPathComponent("/"), (_, left, _) = try await finish(finder(page, [Lead(url: site.base.appendingPathComponent("large.jpg"), way: .picture)]))
        XCTAssertEqual(left.map(\.name), ["large.jpg"])
    }

    /// Whether looking at it would use it up, nobody knows. So it is on offer, and it is up to the user.
    func testLinksThatCouldBeAFile() async throws {
        let id = "8d6e3a00-02c9-11f2-abcf-c1c05d62fe1b", hash = "3a5a0766257299e7f57e77881efc8650b6feef13"
        let site = try PageServer(["/": html("<title>Release</title><a href=/attachments/\(id)>Minutes</a><a href=/a/b/commit/\(hash)>Fix download errors</a><a href=/people/\(id)>Somebody</a><a href=/dl/\(id)/data.json>Numbers</a>"), "/a/b/commit/\(hash)": html("a page")])
        let (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")))
        XCTAssertEqual(left.map(\.title), ["Minutes", "Numbers"])
        XCTAssertEqual(site.requests.sorted(), ["/", "/a/b/commit/\(hash)"])
    }

    func testProgramsMentionOtherPrograms() async throws {
        let script = "/* https://github.com/a/b/blob/main/parser.c#L20 https://github.com/a/b/blob/main/LICENSE https://github.com/a/b/blob/main/dist/x.js */ load('https://github.com/a/b/blob/main/talk.pdf')"
        let site = try PageServer(["/": html("<title>T</title><script src=/a.js></script><a href=https://github.com/a/b/blob/main/tool.c>Source</a>"), "/a.js": text(script, "text/javascript")])
        let f = finder(site.base.appendingPathComponent("/"))
        f.start()
        try await Task.sleep(for: .milliseconds(20))
        for u in ["parser.c", "LICENSE", "dist/x.js"] { XCTAssertTrue(ContentFinder.isRemark(URL(string: "https://github.com/a/b/blob/main/" + u)!), u) }
        for u in ["https://github.com/a/b/blob/main/talk.pdf", "https://drive.google.com/file/d/abc/view", "https://a.com/film.mp4", "https://a.com/api/7"] { XCTAssertFalse(ContentFinder.isRemark(URL(string: u)!), u) }
        f.stop()
    }

    /// There is an end to what is read, but not to what is listed.
    func testHundredsOfDataFiles() async throws {
        var replies = Dictionary(uniqueKeysWithValues: (1...260).map { ("/\($0).json", text("{\"n\":\($0)}", "application/json")) })
        replies["/"] = html((1...260).map { "<a href=/\($0).json>x</a>" }.joined())
        let site = try PageServer(replies), (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")), 60)
        XCTAssertEqual(Set(left.map(\.url.path)), Set((1...260).map { "/\($0).json" }))
    }

    /// The page shows a file, and has a link that leads to the same. That one counts for itself, whatever the engine has.
    func testALinkToWhatThePageShows() async throws {
        let site = try PageServer(["/": html("<title>Item</title><video src=/v.mp4></video><a href=/get/5>Download</a>"), "/v.mp4": file("video/mp4", 50_000), "/get/5": .init(body: Data(), headers: ["Location": "/v.mp4"], status: 302)])
        let files = [site.base.absoluteString + "/v.mp4", "https://cdn.example/hd.mp4"]
        let (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")) { _, _, _ in Self.film("7", "Film", heights: [360, 1080], at: "https://tube.example/7", urls: files) })
        XCTAssertEqual(Set(left.map(\.url.absoluteString)), [files[0], "https://tube.example/7"])
    }

    func testAFullList() async throws {
        let site = try PageServer(["/": html((1...5010).map { "<a href=http://127.0.0.1:1/\($0).zip>x</a>" }.joined())])
        let (progress, left, _) = try await finish(finder(site.base.appendingPathComponent("/")), 60)
        XCTAssertEqual(left.count, 5000)
        XCTAssertEqual(progress.note?.contains("more on this page"), true)
    }

    /// Whatever a page consists of, the window mustn't have to wait for this.
    func testThousandsThatBelongTogether() {
        let page = URL(string: "https://example.com/")!
        func add(_ finds: inout Finds, _ kind: ContentFinder.Kind, _ way: Lead.Way, _ path: String, small: String? = nil, _ change: (inout Finds.Note) -> Void = { _ in }) -> Int? {
            let url = URL(string: path, relativeTo: page)!.absoluteURL
            var note = Finds.Note(tip: Tip(url: url, way: way, page: page, picture: small.flatMap { URL(string: $0, relativeTo: page)?.absoluteURL }), version: kind == .picture ? ContentFinder.version(of: url) : nil)
            change(&note)
            return finds.add(Found(id: 0, kind: kind, name: url.lastPathComponent, url: url, page: page, request: RequestSpec(url: url)), note)
        }
        var gallery = Finds(most: 5000), begun = Date()
        for n in 0..<2500 { _ = add(&gallery, .picture, .picture, "/t/a\(n)b.jpg") }
        let links = (0..<2500).compactMap { add(&gallery, .picture, .link, "/p/c\($0)d.jpg", small: "/t/a\($0)b.jpg") }
        XCTAssertEqual(gallery.news().filter { !$0.isGone }.map(\.id), links)
        begun = Date()
        for id in links { gallery.lose(id) }
        XCTAssertEqual(gallery.news().filter { !$0.isGone }.map(\.id), Array(0..<2500), "all of the small ones are back")
        XCTAssertLessThan(Date().timeIntervalSince(begun), 2)

        var videos = Finds(most: 5000)
        begun = Date()
        for n in 0..<500 { _ = add(&videos, .video, .media, "/v/\(n)") { $0.origin = .engine; $0.files = (0..<200).map { ["example.com/f/\(n)/\($0).mp4"] } } }
        XCTAssertEqual(videos.news().filter { !$0.isGone }.count, 500)
        XCTAssertLessThan(Date().timeIntervalSince(begun), 4)
    }

    /// A course with eighty lessons. Not all of their playlists are read, but all of them are there.
    func testMorePlaylistsThanAreRead() async throws {
        let list = "application/vnd.apple.mpegurl"
        var replies: [String: PageServer.Reply] = [:]
        for n in 1...80 { replies["/\(n)/lesson.m3u8"] = text("#EXTM3U\n#EXT-X-TARGETDURATION:60\n#EXTINF:\(20 + n),\n\(n)a.ts\n#EXT-X-ENDLIST", list) }
        replies["/"] = html("<title>Course</title>" + (1...80).map { "<a href='/\($0)/lesson.m3u8'>Lesson number \($0)</a>" }.joined())
        replies["/app"] = html("<title>Course</title><script src=/app.js></script>"); replies["/app.js"] = text((1...80).map { "play('/\($0)/lesson.m3u8')" }.joined(separator: ";"), "text/javascript")
        let site = try PageServer(replies), (progress, left, _) = try await finish(finder(site.base.appendingPathComponent("/")), 60)
        XCTAssertEqual(Set(left.map(\.name)), Set((1...80).map { "Lesson number \($0).mp4" }))
        XCTAssertNil(progress.note, "nothing is missing")
        XCTAssertEqual(site.requests.count, 61)
        // It may have its sound in another playlist, and only the engine will know about that.
        let unread = left.filter { $0.detail == nil }
        XCTAssertEqual(unread.count, 20)
        XCTAssertTrue(unread.allSatisfy { find in find.choices.count == 5 && find.choices.allSatisfy { if case .tool(find.url, "", _, _)? = $0.source { true } else { false } } })
        // What a script says may be an example, or long gone. Without a look at it, that can't be told.
        let (note, some, _) = try await finish(finder(site.base.appendingPathComponent("app")), 60)
        XCTAssertEqual(some.count, 60)
        XCTAssertEqual(note.note?.contains("may be more"), true)
    }

    /// There is one name after another to look up in a playlist like this, and nothing to gain.
    func testAPlaylistWithThousandsOfServers() async throws {
        let list = "application/vnd.apple.mpegurl", lock = NSLock()
        let site = try PageServer(["/": html("<title>Evil</title><video src=/m.m3u8></video>"), "/one.m3u8": text(Self.inner, list),
                                   "/m.m3u8": text("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=990000,RESOLUTION=1280x720\n/one.m3u8\n" + (0..<4000).map { "#EXT-X-STREAM-INF:BANDWIDTH=\(900 + $0),RESOLUTION=640x\(200 + $0)\nhttps://h\($0).tracker.example/v.m3u8\n" }.joined(), list)])
        nonisolated(unsafe) var names = 0
        let page = site.base.appendingPathComponent("/"), begun = Date()
        let f = ContentFinder(page: page, border: Border(around: page, isLocal: { _ in false }, leadsHome: { _ in lock.withLock { names += 1 }; try? await Task.sleep(for: .milliseconds(15)); return false }), reader: { _, _, _ in throw Engine.nothing })
        let (_, left, _) = try await finish(f)
        XCTAssertEqual(left.count, 1)
        XCTAssertLessThan(names, 20)
        XCTAssertLessThan(Date().timeIntervalSince(begun), 5)
    }

    func testManyVideosOfTheSameName() {
        var finds = Finds(most: 5000), page = URL(string: "https://example.com/")!
        func find(_ n: Int) -> Found { Found(id: 0, kind: .video, name: "Film.mp4", url: URL(string: "https://example.com/\(n)/film.mp4")!, page: page, request: RequestSpec(url: page)) }
        let begun = Date()
        for n in 0..<5000 { finds.add(find(n), .init(tip: Tip(url: page, way: .media, page: page))) }
        let news = finds.news()
        XCTAssertEqual(Set(news.map(\.name)).count, 5000)
        XCTAssertEqual(news.last?.name, "Film (5000).mp4")
        for id in 0..<2500 { finds.lose(id) }
        XCTAssertEqual(finds.news().filter { !$0.isGone }.first?.name, "Film.mp4")
        XCTAssertNil(finds.add(find(5000), .init(tip: Tip(url: page, way: .media, page: page))), "there is an end to it")
        XCTAssertLessThan(Date().timeIntervalSince(begun), 4)
        page = page.appendingPathComponent("x")
    }

    func testPagesFullOfLinks() {
        let text = String(repeating: "<a href=a.zip>a</a><img src=b.jpg><a href=ftp://c.d/e>f</a>", count: 30_000), page = PageScan.html(text, at: here, most: 1000)
        XCTAssertLessThanOrEqual(page.references.count, 1000)
        XCTAssertLessThanOrEqual(page.extras.count, 1000)
        XCTAssertEqual(PageScan.html(text, at: here).references.count, 60_000, "a copy of the page needs all of them")
    }

    func testScanningCanBeStopped() async throws {
        let count = 100_000, text = (0..<count).map { "'https://a.com/\($0)'" }.joined(separator: " "), page = here
        let task = Task { () -> Int in try? await Task.sleep(for: .seconds(9)); return PageScan.addresses(in: text, at: page, most: .max).count }
        task.cancel()
        let found = await task.value
        XCTAssertLessThan(found, count / 2, "nobody waits for it any more")
        let few = (0..<300).map { "https://a.com/\($0)" + String(repeating: "x", count: 1500) }.joined(separator: " ")
        let slow = Task { () -> Int in try? await Task.sleep(for: .seconds(9)); return PageScan.addresses(in: few, at: page).count }
        slow.cancel()
        let some = await slow.value
        XCTAssertLessThan(some, 150, "a few long ones take as much time as many short ones")
        // The same for a page. But a copy of one mustn't lack anything because somebody has pressed "Pause" in the middle of it.
        for (body, most) in [(String(repeating: "<a href=a.zip>a</a>", count: count), 1 << 20), ("<style>" + String(repeating: "url(a) ", count: count) + "</style>", 1 << 20)] {
            let scans = [most, .max].map { most in Task { () -> Int in try? await Task.sleep(for: .seconds(9)); return PageScan.html(body, at: page, most: most).references.count } }
            scans.forEach { $0.cancel() }
            let (search, copy) = (await scans[0].value, await scans[1].value)
            XCTAssertLessThan(search, count / 2)
            XCTAssertEqual(copy, count)
        }
        let brackets = Date()
        _ = PageScan.addresses(in: String(repeating: "https://a.com/" + String(repeating: ")", count: 7000) + " ", count: 140), at: here)
        XCTAssertLessThan(Date().timeIntervalSince(brackets), 5)
    }

    func testLeavesOutYouTube() async throws {
        let site = try PageServer(["/": html("<title>Blog</title><a href='https://www.youtube.com/watch?v=aqz-KE-bpKQ'>Watch the film</a><a href='https://www.youtube.com/@somebody'>Our channel</a><a href=/a.zip>a</a>"), "/a.zip": file("application/zip"),
                                   "/embed": html("<title>Blog</title><iframe src='https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ'></iframe><a href=/a.zip>a</a>"), "/script": html("<script>play('https:\\/\\/youtu.be\\/dQw4w9WgXcQ')</script>"),
                                   "/channel": html("<title>Blog</title><script type=application/ld+json>{\"sameAs\":[\"https://www.youtube.com/@somebody\"]}</script><iframe src=/player/1></iframe><iframe src=/player/2></iframe><iframe src='https://player.vimeo.com/video/22439234'></iframe>"),
                                   "/player/1": html("<iframe src='//www.youtube.com/embed/dQw4w9WgXcQ'></iframe>"), "/player/2": html("a player")])
        func look(_ path: String, _ leavesOut: Bool, _ leads: [Lead] = []) async throws -> ([Found], Engine) {
            let page = URL(string: site.base.absoluteString + path)!, engine = Engine { page, _ in Self.film("7", "Film", heights: [720], at: page.host == "127.0.0.1" ? "https://www.youtube.com/watch?v=dQw4w9WgXcQ" : page.absoluteString) }
            let f = ContentFinder(page: page, leads: leads, border: Border(around: page, leavesOutYouTube: leavesOut, isLocal: { _ in false }, leadsHome: { _ in false })) { p, _, o in try await engine.read(p, o) }
            return (try await finish(f).left, engine)
        }
        // Otherwise, all of it counts.
        let (usual, _) = try await look("/", false)
        XCTAssertEqual(usual.count, 3)
        let leads = ["https://www.youtube.com/watch?v=abcdefghijk", "https://rr1.googlevideo.com/videoplayback?id=1", "https://m.youtube.com/x.zip"].map { Lead(url: URL(string: $0)!, way: .link, text: "x") } + [Lead(url: URL(string: "https://manifest.googlevideo.com/a.m3u8")!, way: .stream), Lead(url: URL(string: "https://www.youtube.com/embed/abcdefghijk")!, way: .frame)]
        for path in ["/", "/embed", "/script"] {
            let (left, engine) = try await look(path, true, leads)
            XCTAssertEqual(left.map(\.name), path == "/script" ? [] : ["a.zip"], path)
            // It follows what is built into a page, so it only gets to see pages without anything of theirs.
            XCTAssertEqual(engine.asked.map(\.path), path == "/" ? ["/"] : [], path)
            XCTAssertTrue(engine.options.allSatisfy { $0.contains("default,-youtube.*") })
        }
        // What is inside of pages counts too. For websites that the engine knows, it may do what it does there, but not go wherever
        // a post leads: without its own part for YouTube, it would treat that as a page like any other.
        let (_, engine) = try await look("/channel", true)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: zip(engine.asked.map(\.path), engine.options.map { $0.last ?? "" })), ["/channel": "default,-youtube.*", "/player/2": "default,-youtube.*", "/video/22439234": "default,-youtube.*,-generic"])
        // Nobody knows what is on a page that can't be read.
        let shy = try await look("/missing", true), other = try await look("/missing", false)
        XCTAssertEqual([shy.1.asked.count, other.1.asked.count], [0, 1])
        XCTAssertEqual(Border(around: nil, leavesOutYouTube: false).options(isRead: false), [])
        let f = ContentFinder(page: URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")!, border: Border(around: nil, leavesOutYouTube: true)) { _, _, _ in XCTFail("asked"); return [:] }
        let (progress, none, _) = try await finish(f)
        XCTAssertTrue(none.isEmpty && progress.problem != nil)
        let offer = await MediaInspector.inspect(RequestSpec(url: URL(string: "https://manifest.googlevideo.com/api/a.m3u8")!), on: URL(string: "https://example.com/")!, leavesOutYouTube: true)
        XCTAssertTrue(offer.choices.isEmpty && offer.problem != nil)
    }

    /// The browser says who it is in every message, and the later ones can have more to say.
    func testCookiesThatComeLater() async throws {
        let site = try PageServer(["/": html("<title>Members</title><a href=/open.zip>a</a>"), "/open.zip": file("application/zip"), "/film.mp4": file("video/mp4"), "/early.mp4": file("video/mp4")], needs: ["/film.mp4": "pass=ok", "/early.mp4": "pass=ok"])
        func at(_ path: String) -> URL { site.base.appendingPathComponent(path) }
        let f = finder(at("/"), [Lead(url: at("early.mp4"), way: .link, text: "Early")], visitor: RequestSpec(url: at("/"), cookies: [.init(name: "login", value: "x", domain: "127.0.0.1")]))
        let first = try await finish(f)
        XCTAssertEqual(first.left.map(\.name), ["open.zip"])
        XCTAssertEqual(first.gone.map(\.name), ["early.mp4"])
        f.add([Lead(url: at("film.mp4"), way: .link, text: "Film")], cookies: [.init(name: "pass", value: "ok", domain: "127.0.0.1"), .init(name: "login", value: "y", domain: "127.0.0.1")])
        var news: [Int: Found] = [:]
        while true { let (p, n) = f.news(); n.forEach { news[$0.id] = $0 }; if p.isDone { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(Set(news.values.filter { !$0.isGone && $0.size != nil }.map(\.url.lastPathComponent)), ["early.mp4", "film.mp4", "open.zip"], "what had been refused gets another chance")
        XCTAssertEqual(news.values.first { $0.url.lastPathComponent == "open.zip" }?.request.cookies.map { $0.name + "=" + $0.value }.sorted(), ["login=y", "pass=ok"])
    }

    /// An advert in a frame can name addresses on the page's own website. In a browser, the user's login doesn't go there either.
    func testOthersDoNotGetTheUsersLogin() async throws {
        let zip = file("application/zip"), list = "application/vnd.apple.mpegurl"
        let site = try PageServer(["/own.zip": zip, "/lead.zip": zip, "/frame.zip": zip, "/inner": html("<a href=/inner.zip>x</a>"), "/inner.zip": zip, "/both.zip": zip, "/landed.zip": zip, "/v.m3u8": text(Self.inner, list), "/": html("<title>Shop</title><a href=/own.zip>x</a>"), "/files/7": zip], needs: ["/both.zip": "login=x", "/files/7": "login=x"])
        let home = site.base.absoluteString
        let ad = try PageServer(["/ad": html("<a href=\(home)/frame.zip>x</a><iframe src=\(home)/inner></iframe><video src=\(home)/v.m3u8></video><a href=/jump.zip>x</a>"), "/jump.zip": .init(body: Data(), headers: ["Location": home + "/landed.zip"], status: 302)])
        let page = site.base.appendingPathComponent("/"), frame = URL(string: "http://localhost:\(ad.base.port!)/ad")!
        func at(_ path: String) -> URL { site.base.appendingPathComponent(path) }
        let engine = Engine { _, _ in throw Engine.nothing }
        nonisolated(unsafe) var visitors: [String: [String]] = [:]
        let lock = NSLock()
        let leads = [Lead(url: frame, way: .frame), Lead(url: at("lead.zip"), way: .link, page: frame), Lead(url: at("both.zip"), way: .link, page: frame), Lead(url: at("embed/7"), way: .frame, page: frame), Lead(url: at("files/7"), way: .link, page: frame)]
        let f = ContentFinder(page: page, leads: leads, visitor: RequestSpec(url: page, cookies: [.init(name: "login", value: "x", domain: "127.0.0.1"), .init(name: "ad", value: "1", domain: "localhost")]), border: Border(around: page, isLocal: { _ in false }, leadsHome: { _ in false })) { p, who, o in
            lock.withLock { visitors[p.path] = who?.cookies.map(\.name) }
            return try await engine.read(p, o)
        }
        let first = try await finish(f)
        XCTAssertEqual(site.cookies["/own.zip"], ["login=x"])
        for path in ["/lead.zip", "/frame.zip", "/inner", "/inner.zip", "/landed.zip", "/v.m3u8", "/both.zip", "/files/7"] { XCTAssertEqual(site.cookies[path].map(Set.init), [""], path) }
        XCTAssertEqual(ad.cookies["/ad"], ["ad=1"], "its own cookies are another matter")
        XCTAssertEqual(visitors["/embed/7"], ["ad"])
        XCTAssertEqual(visitors["/"], ["login", "ad"])
        XCTAssertEqual(Set(first.left.map(\.url.lastPathComponent)), ["own.zip", "lead.zip", "frame.zip", "inner.zip", "jump.zip", "v.m3u8"])
        XCTAssertTrue(first.left.allSatisfy { $0.request.cookies.contains { $0.name == "login" } == ($0.url.path == "/own.zip") }, "the download would do the same")

        // Once the page names it itself, it counts for real. New cookies don't change anything for the others.
        f.add([Lead(url: at("both.zip"), way: .link, page: page), Lead(url: at("v.m3u8"), way: .stream, page: page), Lead(url: at("files/7"), way: .link, page: page)], cookies: [.init(name: "login", value: "x2", domain: "127.0.0.1"), .init(name: "pass", value: "login=x", domain: "127.0.0.1")])
        var all = Dictionary(uniqueKeysWithValues: (first.left + first.gone).map { ($0.id, $0) })
        while true { let (p, n) = f.news(); n.forEach { all[$0.id] = $0 }; if p.isDone { break }; try await Task.sleep(for: .milliseconds(10)) }
        let left = all.values.filter { !$0.isGone }
        XCTAssertEqual(Set(left.filter { $0.request.cookies.contains { $0.value == "x2" } }.map(\.url.path)), ["/own.zip", "/both.zip", "/v.m3u8", "/files/7"])
        XCTAssertEqual(left.count, 8)
    }

    /// Names alone don't tell whose a server is.
    func testWhoseWordCounts() {
        func isInside(_ frame: String, _ page: String, _ cookies: [BrowserCookie] = []) -> Bool {
            let page = URL(string: page)!
            return ContentSearch(page: page, title: nil, leads: [], visitor: RequestSpec(url: page, cookies: cookies), proxy: nil, renew: nil, border: Border(around: page), reader: { _, _, _ in [:] }).isInside(URL(string: frame)!)
        }
        XCTAssertTrue(isInside("https://player.example.com/x", "https://www.example.com/"))
        XCTAssertTrue(isInside("https://example.com/x", "https://shop.example.com/"))
        XCTAssertFalse(isInside("https://ads.example.net/x", "https://www.example.com/"))
        XCTAssertFalse(isInside("https://b.github.io/x", "https://a.github.io/"))
        XCTAssertFalse(isInside("https://notexample.com/x", "https://example.com/"))
        // No browser would accept a cookie for everybody at github.io.
        XCTAssertFalse(isInside("https://a.example.com/x", "https://b.example.com/", [.init(name: "a", value: "1", domain: "example.com", hostOnly: true)]))
        XCTAssertTrue(isInside("https://a.example.com/x", "https://b.example.com/", [.init(name: "a", value: "1", domain: ".example.com", hostOnly: false)]))
    }

    /// The engine asks YouTube as a stranger first. What Downpour itself asks before that mustn't give the user away.
    func testYouTubeSeesAStranger() {
        let mine = [BrowserCookie(name: "SID", value: "me", domain: ".youtube.com", hostOnly: false), .init(name: "PREF", value: "me", domain: "www.youtube.com"), .init(name: "pass", value: "1", domain: "files.example.com")]
        for page in ["https://www.youtube.com/watch?v=dQw4w9WgXcQ", "https://www.youtube.com/"].compactMap(URL.init(string:)) { for comesLater in [false, true] {
            let s = ContentSearch(page: page, title: nil, leads: [], visitor: RequestSpec(url: page, cookies: comesLater ? [] : mine), proxy: nil, renew: nil, border: Border(around: page), reader: { _, _, _ in [:] })
            if comesLater { s.add([], mine) }
            XCTAssertEqual(s.spec(for: Tip(url: page, way: .link, page: page)).cookies, [])
            XCTAssertEqual(s.spec(for: Tip(url: URL(string: "https://files.example.com/a.zip")!, way: .link, page: page)).cookies.map(\.name), ["pass"], "everybody else gets theirs")
            XCTAssertEqual(s.visitor(isForeign: false).cookies, mine, "what the engine can fall back on")
        } }
    }

    /// Streams and the engine's finds are downloaded with cookies as well.
    func testNewCookiesForWhatIsInTheList() async throws {
        let cdn = try PageServer(["/v.m3u8": text(Self.inner, "application/vnd.apple.mpegurl")]), site = try PageServer(["/": html("<title>Lesson</title><video src='http://localhost:\(cdn.base.port!)/v.m3u8'></video>")]), page = site.base.appendingPathComponent("/")
        let f = ContentFinder(page: page, visitor: RequestSpec(url: page, cookies: [.init(name: "login", value: "old", domain: "127.0.0.1")]), border: Border(around: page, isLocal: { _ in false }, leadsHome: { _ in false }), reader: { _, _, _ in Self.film("7", "Film", heights: [720], at: "http://127.0.0.1/7", urls: ["https://cdn.example/7.mp4"], seconds: 500) })
        var all = Dictionary(uniqueKeysWithValues: try await finish(f).left.map { ($0.id, $0) })
        XCTAssertEqual(all.values.map { $0.request.cookies.map(\.value) }, [["old"], ["old"]])
        f.add([], cookies: [.init(name: "login", value: "new", domain: "127.0.0.1")])
        while true { let (p, n) = f.news(); n.forEach { all[$0.id] = $0 }; if p.isDone { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(all.values.map { $0.request.cookies.map(\.value) }, [["new"], ["new"]])
    }
}
