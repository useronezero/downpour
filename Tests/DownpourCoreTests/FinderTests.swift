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
        /// The way it is hidden, what is written in the page, and the name it should be found under.
        let places: [(how: String, markup: String, name: String, files: [String: PageServer.Reply])] = [
            ("a link", "<a href='/f/link.zip'>Archive</a>", "link.zip", ["/f/link.zip": zip]),
            ("a link that names the file", "<a href='/get/7' download='manual.pdf'>x</a>", "manual.pdf", ["/get/7": pdf]),
            ("a link whose answer names it", "<a href='/download?id=8'>Get it</a>", "report.docx", ["/download?id=8": file("application/octet-stream", 5000, ["Content-Disposition": "attachment; filename=\"report.docx\""])]),
            ("a link with the name in its parameters", "<a href='/get.php?file=notes.epub&x=1'>x</a>", "notes.epub", ["/get.php?file=notes.epub&x=1": file("application/octet-stream")]),
            ("a page behind a download button", "<a href='/downloads/tool'>Download</a>", "tool-1.2.dmg", ["/downloads/tool": html("<p>It starts soon. <a href='/f/tool-1.2.dmg'>Or click here</a>"), "/f/tool-1.2.dmg": file()]),
            ("a player", "<video src='/f/in-player.mp4' poster='/f/poster.jpg'></video>", "in-player.mp4", ["/f/in-player.mp4": video]),
            ("its poster", "", "poster.jpg", ["/f/poster.jpg": photo]),
            ("a source", "<audio><source src='f/in-source.mp3'></audio>", "in-source.mp3", ["/f/in-source.mp3": sound]),
            ("a player without a file name", "<video src='/play?id=31'></video>", "Hiding places.mp4", ["/play?id=31": video]),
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
            ("a stream in that data", "", "Hiding places (2).mp4", ["/live/hidden.m3u8": playlist]),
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
        for p in places { XCTAssertTrue(left.contains { $0.name == p.name }, "not found: \(p.how) (\(p.name))") }
        XCTAssertGreaterThanOrEqual(places.count, 25)
        XCTAssertNil(progress.problem)
        XCTAssertEqual(left.count, places.count, "and nothing else: \(left.map(\.name).filter { n in !places.contains { $0.name == n } }), gone: \(gone.map(\.name))")
    }
}
