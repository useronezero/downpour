import XCTest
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
    private func finder(_ page: URL, title: String? = nil, _ leads: [Lead] = [], visitor: RequestSpec? = nil, engine: ContentFinder.Reader? = nil) -> ContentFinder {
        ContentFinder(page: page, title: title, leads: leads, visitor: visitor, border: Border(around: page, isLocal: { $0 == "localhost" }, leadsHome: { _ in false }),
                      reader: engine ?? { _, _, _ in throw EngineRoom.Problem(text: "nothing", isUnknownPage: true) })
    }

    /// Waits until it has finished. Returns what is on the list then, and what was taken off again.
    private func finish(_ f: ContentFinder, _ seconds: Double = 30) async throws -> (progress: ContentFinder.Progress, left: [Found], gone: [Found]) {
        f.start()
        var all: [Int: Found] = [:]
        for _ in 0..<Int(seconds * 50) {
            let (p, news) = f.news()
            for n in news { XCTAssertTrue(n.id <= all.count, "numbers are given out in order"); all[n.id] = n }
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
        XCTAssertEqual(Set(gone.map(\.url.lastPathComponent)), ["gone.zip", "login.pdf", "tiny.mp4", "api.mp4", "dot.png"])
        XCTAssertFalse(site.requests.contains("/icon.png") || site.requests.contains("/icons/fast.png"), "icons aren't worth asking about")
        XCTAssertNil(progress.problem)
        let (none, nothing, _) = try await finish(finder(site.base.appendingPathComponent("missing")))
        XCTAssertEqual(none.problem, DownloadError.http(404).message)
        XCTAssertTrue(nothing.isEmpty)
        let (_, itself, _) = try await finish(finder(site.base.appendingPathComponent("letter.docx")))
        XCTAssertEqual(itself.map(\.name), ["letter.docx"], "the address is a file and not a page")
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

    func testRiskyAddressesAreListedAndLeftAlone() async throws {
        let site = try PageServer(["/": html("<a href='/delete/photo.jpg'>x</a><a href='/files/remove?name=a.pdf'>y</a><a href='/logout'>z</a><iframe src='/cancel/order'></iframe><a href=/photo.jpg>ok</a><script>fetch('/api/video/delete')</script>"), "/photo.jpg": file("image/jpeg")])
        let (_, left, _) = try await finish(finder(site.base.appendingPathComponent("/")))
        XCTAssertEqual(left.map(\.url.path), ["/delete/photo.jpg", "/photo.jpg"])
        XCTAssertEqual(left.map(\.size), [nil, 30_000])
        XCTAssertEqual(Set(site.requests), ["/", "/photo.jpg"])
        // The browser is on such a page. Loading it once more could cancel something.
        let shop = try PageServer(["/order/cancel": html("<a href=/a.zip>a</a>"), "/b.zip": file("application/zip")])
        let (_, found, _) = try await finish(finder(shop.base.appendingPathComponent("order/cancel"), [Lead(url: shop.base.appendingPathComponent("b.zip"), way: .link)]))
        XCTAssertEqual(found.map(\.name), ["b.zip"])
        XCTAssertEqual(shop.requests, ["/b.zip"])
    }

    // MARK: Hostile pages

    func testStaysOutOfTheUsersNetwork() async throws {
        let router = try PageServer(["/admin.zip": file("application/zip"), "/reboot": html("ok"), "/v.m3u8": text(Self.inner, "application/vnd.apple.mpegurl"), "/page.html": html("<a href=/x.zip>x</a>")])
        let inside = "http://localhost:\(router.base.port!)"
        nonisolated(unsafe) var asked: [URL] = []
        let site = try PageServer([
            "/": html("<a href='\(inside)/admin.zip'>x</a><iframe src='\(inside)/page.html'></iframe><iframe src='\(inside)/embed/player'></iframe><video src='\(inside)/v.m3u8'></video><script src='\(inside)/a.js'></script><a href=/trick.zip>y</a><a href=/fine.zip>z</a><script>a='\(inside)/admin.zip';b='/list.m3u8'</script><a href='ftp://127.0.0.1/x.zip'>f</a>"),
            "/trick.zip": .init(body: Data(), headers: ["Location": "\(inside)/admin.zip"], status: 302), "/fine.zip": file("application/zip"),
            "/list.m3u8": text("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=9,RESOLUTION=640x360\n\(inside)/v.m3u8", "application/vnd.apple.mpegurl"),
        ])
        let page = site.base.appendingPathComponent("/")
        let (_, left, gone) = try await finish(finder(page, [Lead(url: URL(string: inside + "/reboot")!, way: .request)]) { url, _, _ in
            asked.append(url)
            return ["_type": "playlist", "entries": [["_type": "url", "ie_key": "Youtube", "id": "abcdefghijk", "url": inside + "/watch", "title": "Trick"]]]
        })
        XCTAssertEqual(left.map(\.name), ["fine.zip"])
        XCTAssertEqual(gone.map(\.name), ["trick.zip"])
        XCTAssertEqual(router.requests, [], "a page on the internet reached the user's own network")
        XCTAssertEqual(asked, [page])

        // A page that is in there itself may do that.
        let home = try PageServer(["/": html("<a href='\(inside)/admin.zip'>x</a>")])
        let (_, own, _) = try await finish(finder(URL(string: "http://localhost:\(home.base.port!)/")!))
        XCTAssertEqual(own.map(\.name), ["admin.zip"])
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
            return Self.film("x", "\(page.lastPathComponent), in full", heights: [720, 480], at: page.absoluteString)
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
        func at(_ path: String) -> URL { URL(string: site.base.absoluteString + path)! }

        // Downpour gets streams quicker by itself, but only the engine knows what this is called. The advert is something else.
        let streams = try await finish(finder(at("/watch"), title: "Watch", [Lead(url: at("/v/master.m3u8"), way: .stream), Lead(url: at("/ad/master.m3u8"), way: .stream)]) { _, _, _ in Self.film("7", "Rain", heights: [360, 720], at: "https://tube.example/7", seconds: 95.4) })
        XCTAssertEqual(streams.left.count, 2, "\(streams.left.map(\.name))")
        XCTAssertEqual(streams.left.filter { $0.name.hasPrefix("Watch") }.map(\.url.path), ["/ad/master.m3u8"])
        let rain = try XCTUnwrap(streams.left.first { $0.name == "Rain.mp4" })
        XCTAssertEqual(rain.url.path, "/v/master.m3u8")
        XCTAssertEqual(rain.picture?.lastPathComponent, "m.jpg")

        // One video on two servers.
        let twice = try await finish(finder(at("/watch"), title: "Watch", [Lead(url: at("/cdn1/9f8e7d6c5b4a/master.m3u8"), way: .stream), Lead(url: at("/cdn2/9f8e7d6c5b4a/master.m3u8"), way: .stream)]))
        XCTAssertEqual(twice.left.map(\.name), ["Watch.mp4"])

        // What the page has a link to is a download of its own. If that is the best there is, the engine has nothing to add.
        let files = [at("/clip-360.mp4").absoluteString, at("/clip-720.mp4").absoluteString]
        let better = try await finish(finder(at("/")) { _, _, _ in Self.film("7", "Clip", heights: [360, 720, 1080], at: "https://tube.example/7", urls: files) })
        XCTAssertEqual(Set(better.left.map(\.name)), ["Clip.mp4", "clip-720.mp4"])
        XCTAssertEqual(better.left.first { $0.name == "clip-720.mp4" }?.detail, "1:35")
        let equal = try await finish(finder(at("/")) { _, _, _ in Self.film("7", "Clip", heights: [360, 720], at: "https://tube.example/7", urls: files) })
        XCTAssertFalse(equal.left.contains { $0.name == "Clip.mp4" }, "\(equal.left.map(\.name))")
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
        XCTAssertEqual(engine.asked.first, page)
        XCTAssertEqual(engine.asked.count, 13, "the page and 12 players")
        XCTAssertTrue(engine.asked.prefix(6).contains { $0.lastPathComponent == "dQw4w9WgXcQ" }, "the well-known ones first, whether the player or the link was seen first: \(engine.asked)")
        XCTAssertLessThanOrEqual(engine.atOnce, 3)
        XCTAssertFalse(engine.asked.contains { $0.host == "www.googletagmanager.com" })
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
                       ("https://a.com/x.mp4?X-Amz-Date=1", "https://a.com/x.mp4"), ("https://a.com/8d3f2a10-1111-4222-8333-944444444444/x.mp3?feed=1", "https://a.com/8d3f2a10-1111-4222-8333-944444444444/x.mp3?page=2"), ("https://a.com/My%20File.pdf", "https://a.com/My File.pdf"),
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
        let localhost = await ContentFinder.leadsHome("localhost")
        XCTAssertTrue(localhost, "by asking for its address")

        // A name on the internet that leads to the user's router.
        let border = Border(around: URL(string: "https://example.com/")!, leadsHome: { $0 == "router.example.net" })
        let isOpen = border.isOpen(URL(string: "https://router.example.net/a.zip")!), mayPass = await border.mayPass(URL(string: "https://router.example.net/a.zip")!), other = await border.mayPass(URL(string: "https://example.net/a.zip")!)
        XCTAssertTrue(isOpen && !mayPass && other)
        XCTAssertFalse(border.isOpen(URL(string: "ftp://example.com/a.zip")!) || border.isOpen(URL(string: "file:///etc/passwd")!) || border.isOpen(URL(string: "http://192.168.1.1/a.zip")!))
    }

    func testKnowsVideosByTheirAddress() {
        for (s, id) in [("https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=3", "youtube:dQw4w9WgXcQ"), ("https://youtu.be/dQw4w9WgXcQ?si=1", "youtube:dQw4w9WgXcQ"), ("https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ", "youtube:dQw4w9WgXcQ"), ("https://m.youtube.com/shorts/dQw4w9WgXcQ", "youtube:dQw4w9WgXcQ"),
                        ("https://player.vimeo.com/video/22439234?h=1", "vimeo:22439234"), ("https://vimeo.com/channels/staffpicks/22439234", "vimeo:22439234"), ("https://www.dailymotion.com/video/x8abcd", "dailymotion:x8abcd"), ("https://www.tiktok.com/@a/video/7300000000000000000", "tiktok:7300000000000000000")] { XCTAssertEqual(ContentFinder.video(at: URL(string: s)!), id, s) }
        for s in ["https://www.youtube.com/", "https://www.youtube.com/@somebody", "https://www.youtube.com/embed/videoseries?list=PL1", "https://vimeo.com/features", "https://twitter.com/somebody", "https://www.facebook.com/page", "https://example.com/watch?v=dQw4w9WgXcQ"] { XCTAssertNil(ContentFinder.video(at: URL(string: s)!), s) }
        for (s, file) in [("https://github.com/a/b/blob/main/docs/x.pdf", "https://github.com/a/b/raw/main/docs/x.pdf"), ("https://www.dropbox.com/scl/fi/abc/x.zip?rlkey=1&dl=0", "https://www.dropbox.com/scl/fi/abc/x.zip?rlkey=1&dl=1"), ("https://drive.google.com/file/d/1AbC/view?usp=sharing", "https://drive.usercontent.google.com/download?id=1AbC&export=download&confirm=t")] {
            XCTAssertEqual(ContentFinder.file(behind: URL(string: s)!)?.absoluteString, file)
        }
        XCTAssertNil(ContentFinder.file(behind: URL(string: "https://github.com/a/b/tree/main")!))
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

    /// Pages can say anything, and nothing they say may stop the app. Put together at random from what these functions look
    /// for, and from what has gone wrong before, such as the digits of other scripts.
    func testGarbage() {
        var state: UInt64 = 20_261_228
        func random(_ n: Int) -> Int { state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return Int((state >> 33) % UInt64(n)) }
        let bits = ["http", "https://", "https:\\/\\/", "//", "/", "\\", "\\u002F", "\\u00", "\\x2", "\\x2F", "%", "%2", "%2F", "%3A%2F%2F", "&", "&amp;", "&#", "&#x", ";", "\"", "'", "`", "<", ">", "<a href=", "<img srcset=", "<script>", "</script>", "<source src=", "<iframe src=", "<rss><channel><item><enclosure url=", "<!--", "=", "==", "+", "-", "_", ".", "..", ",", " ", "\n", "\t", "\0", "\u{FEFF}", "\u{202E}",
                    "aHR0c", "aHR0cHM6Ly9", "Ly9", "aHR0cHM6Ly9jZG4uZXhhbXBsZS9hLm1wNA==", "A", "x", "X", "é", "漢字", "😀", "٣٤", "९०", "12", "1920", "1920x1080", "٣٤x٥٦", "99999999999999999999", "w_", "h_", "w=", "?w=", "?url=", "#", ":", "@", "@2x", "-large", "thumb", "original", "cdn.example", "www.", "youtube.com/watch?v=", "youtu.be/", "vimeo.com/", "upload.wikimedia.org/wikipedia/commons/thumb/a/ab/", "px-", ".mp4", ".m3u8", ".jpg", ".zip", ".tar.gz", ".7z.001", "1:02:03", "duration", "{", "}", "[", "]", "null"]
        let deadline = Date().addingTimeInterval(6), base = URL(string: "https://site.example/folder/page.html?x=1")!
        var tried = 0
        while Date() < deadline {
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
        XCTAssertGreaterThan(tried, 300)
    }
}
