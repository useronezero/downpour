import XCTest
@testable import DownpourCore

/// What Downpour makes of a clipboard, and of what somebody writes into the field for links.
final class CopiedLinksTests: XCTestCase {
    private var home: URL!
    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("copied-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: home) }

    /// A service that knows one host, and is never asked for anything.
    private func desk() throws -> ServiceDesk {
        let hosts = try JSONSerialization.jsonObject(with: JSONEncoder().encode([ServiceHost(name: "hoster", domains: ["hoster.test"], patterns: ["hoster\\.test/file/[a-z0-9]+"]), ServiceHost(name: "scribd", domains: ["scribd.com"], patterns: ["scribd\\.com/document/\\d+"])]))
        try JSONSerialization.data(withJSONObject: ["real-debrid": ["hosts": hosts, "read": Date().timeIntervalSinceReferenceDate]]).write(to: home.appendingPathComponent("file-hosts.json"))
        let desk = ServiceDesk(home: home) { _, _, _ in fatalError("asked a service") }
        desk.use([(.realDebrid, { XCTFail("read the key"); return nil })], proxy: nil)
        return desk
    }
    private func copied(_ text: String?, _ html: String? = nil, _ desk: ServiceDesk = ServiceDesk(), isAsked: Bool = false) -> [String] {
        Links.copied(text: text, html: html.map { Data($0.utf8) }, settings: Settings(), desk: desk, isAsked: isAsked).map(\.url.absoluteString)
    }

    /// It comes by itself, so there must be no doubt. People copy addresses all day long, mostly to send them to somebody.
    func testTheCardOnlyComesForDownloads() throws {
        for s in ["https://example.org/rain.zip", "https://example.org/map.pdf?x=1#page=2", "http://example.org/a/song.MP3", "ftp://example.org/disk.iso", "https://raw.githubusercontent.com/a/b/main/rain.zip", "https://github.com/a/b/releases/download/v1.2/Rain.dmg", "https://sourceforge.net/projects/rain/files/1.0/rain.zip/download", "https://www.dropbox.com/s/abc/map.pdf?dl=0",
                  "https://www.youtube.com/watch?v=aqz-KE-bpKQ", "https://youtu.be/aqz-KE-bpKQ?t=10", "https://www.youtube.com/shorts/aqz-KE-bpKQ", "https://vimeo.com/123456789", "https://www.instagram.com/reel/Cxyz123/", "https://www.tiktok.com/@a/video/7123456789012345678", "https://streamable.com/abc12"] { XCTAssertEqual(copied(s), [s], s) }
        for s in ["https://example.org/", "https://example.org/news/2026", "https://example.org/index.html", "https://example.org/download?id=5", "https://example.org/v1.2.3", "Hello", "rain.zip", "example.org/rain.zip", "/Users/kim/rain.zip", "file:///Users/kim/rain.zip", "mailto:a@example.org",
                  // Mostly copied to be passed on.
                  "https://example.org/photo.jpg", "https://raw.githubusercontent.com/a/b/main/README.md", "https://example.org/robots.txt",
                  // Pages about a file.
                  "https://github.com/a/b/blob/main/README.md", "https://github.com/a/b/blob/main/src/index.ts", "https://gitlab.com/a/b/-/blob/main/map.pdf", "https://en.wikipedia.org/wiki/File:Rain.ogg", "https://commons.wikimedia.org/wiki/Datei:Regen.jpg", "https://example.org/rain.zip/",
                  // Not every page of a site with videos is one.
                  "https://www.youtube.com/@downpour", "https://www.youtube.com/feed/subscriptions", "https://www.youtube.com/playlist?list=PL1", "https://x.com/kim", "https://x.com/kim/status/1234567890", "https://www.reddit.com/r/mac/comments/abc/rain/", "https://www.linkedin.com/in/kim/", "https://www.instagram.com/kim/", "https://www.facebook.com/kim", "https://soundcloud.com/kim",
                  // Nobody could fetch these without a service.
                  "https://hoster.test/file/x1", "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Rain"] { XCTAssertEqual(copied(s), [], s) }
        let desk = try desk()
        for s in ["https://hoster.test/file/x1", "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Rain"] { XCTAssertEqual(copied(s, nil, desk), [s]) }
        // People read there, and only bring Downpour a link if they want the file.
        let read = "https://www.scribd.com/document/123456/Rain"; XCTAssertEqual(copied(read, nil, desk), []); XCTAssertEqual(copied(read, nil, desk, isAsked: true), [read])
    }

    /// Somebody has copied an article, or a piece of a program.
    func testALongTextIsNotAboutTheLinkInIt() throws {
        let words = String(repeating: "It rained all night. ", count: 60), link = "https://example.org/rain.zip"
        XCTAssertEqual(copied("It rained all night. This is how it sounded: \(link)"), [link]); XCTAssertEqual(copied(words + link), []); XCTAssertEqual(copied(words, "<p>\(words)<a href=\"\(link)\">so</a></p>"), [])
        XCTAssertEqual(copied(words + link, isAsked: true), [link], "but whoever opens the window for links wants one")
        // An address can be long by itself.
        let trackers = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Rain" + (1...40).map { "&tr=udp%3A%2F%2Ftracker\($0).example.org%3A1337%2Fannounce" }.joined(), signed = link + "?signature=" + String(repeating: "0a1b2c3d", count: 300)
        XCTAssertEqual(copied(trackers, nil, try desk()), [trackers]); XCTAssertEqual(copied(signed), [signed]); XCTAssertEqual(copied("Here it is: " + signed), [signed])
        // A table with something to download in every line is about nothing else.
        let table = (1...20).map { "Recording \($0)  \(String(repeating: "with a few words about it ", count: 6))" }.joined(separator: "\n"), html = (1...20).map { "<tr><td><a href=\"https://example.org/\($0).mp3\">Recording</a></td></tr>" }.joined()
        XCTAssertEqual(copied(table, html).count, 20)
    }

    func testAPictureInATextIsNoDownload() {
        XCTAssertEqual(copied("https://example.org/a.png\nhttps://example.org/b.png").count, 2, "copied for themselves")
        XCTAssertEqual(copied("Like this one: https://example.org/a.png"), [])
        XCTAssertEqual(copied("Like this one: https://example.org/a.zip"), ["https://example.org/a.zip"])
        // A picture that was copied in a browser brings its address along.
        for isAsked in [false, true] { XCTAssertEqual(copied(nil, "<meta charset='utf-8'><img src=\"https://example.org/a.png\"/>", isAsked: isAsked), []) }
    }

    /// Somebody has opened the window for links, so it is worth guessing a little more.
    func testWhatIsInTheWindowForLinks() throws {
        let asked = { (s: String) in self.copied(s, isAsked: true) }
        for s in ["https://example.org/rain.zip", "https://example.org/photo.jpg", "https://example.org/notes.txt", "https://www.youtube.com/watch?v=aqz-KE-bpKQ", "https://x.com/kim/status/1234567890", "https://twitter.com/kim/status/1234567890?s=20", "https://www.reddit.com/r/mac/comments/abc/rain/", "https://www.instagram.com/p/Cxyz/", "https://www.facebook.com/watch/?v=123",
                  "https://www.linkedin.com/posts/kim_rain-activity-1", "https://soundcloud.com/kim/rain", "https://vm.tiktok.com/ZM123/", "https://github.com/a/b/blob/main/map.pdf", "https://drive.google.com/file/d/1AbC/view?usp=sharing"] { XCTAssertEqual(asked(s), [s], s) }
        for s in ["https://example.org/news", "https://x.com/kim", "https://x.com/settings", "https://www.reddit.com/r/mac/", "https://www.linkedin.com/in/kim/", "https://www.youtube.com/@downpour", "https://soundcloud.com/you/likes", "https://soundcloud.com/kim/sets/rain", "Hello", "rain.zip", "and/or",
                  "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Rain"] { XCTAssertEqual(asked(s), [], s) }
        // Nobody writes "https://" in a letter. But files in folders look much the same.
        XCTAssertEqual(asked("downloads.example.org/files/rain.zip"), ["https://downloads.example.org/files/rain.zip"])
        XCTAssertEqual(asked("Get it from example.org/rain.zip."), ["https://example.org/rain.zip"])
        for s in ["old.files/rain.zip", "Rain.app/Contents/icon.png", "node.js/rain.zip", "./a/rain.zip", "example.org/news"] { XCTAssertEqual(asked(s), [], s) }
        // In a text, a picture counts as well, and what is there twice only once.
        XCTAssertEqual(asked("Look at https://example.org/a.png, and https://example.org/a.png!"), ["https://example.org/a.png"])
        let ten = (1...10).map { "https://example.org/\($0).zip" }
        XCTAssertEqual(asked(ten.joined(separator: "\n")), ten); XCTAssertEqual(asked(ten.joined(separator: " ") + " https://example.org/about"), ten)
        XCTAssertEqual(copied("magnet:?xt=urn:btih:00&dn=Rain", nil, try desk(), isAsked: true).count, 1)
    }

    /// Asking for the page would only save the page.
    func testAPageThatShowsAFileStandsForIt() {
        func asksFor(_ s: String) -> String { Links.Copied(url: URL(string: s)!).offer.request.url.absoluteString }
        XCTAssertEqual(asksFor("https://github.com/a/b/blob/main/map.pdf"), "https://github.com/a/b/raw/main/map.pdf")
        XCTAssertEqual(asksFor("https://www.dropbox.com/s/abc/map.pdf?dl=0"), "https://www.dropbox.com/s/abc/map.pdf?dl=1")
        XCTAssertEqual(asksFor("https://example.org/map.pdf?dl=0"), "https://example.org/map.pdf?dl=0")
        let page = URL(string: "https://github.com/a/b/blob/main/map.pdf")!, video = URL(string: "https://streamable.com/abc12")!
        XCTAssertEqual(Links.Copied(url: page).offer.page, page); XCTAssertEqual(Links.Copied(url: page).name, "map.pdf"); XCTAssertEqual(Links.Copied(url: URL(string: "https://sourceforge.net/projects/rain/files/rain.zip/download")!).name, "rain.zip"); XCTAssertNil(Links.Copied(url: URL(string: "https://example.org/a.zip")!).offer.page)
        XCTAssertEqual(Links.Copied(url: video).name, "Video"); XCTAssertEqual(Links.Copied(url: URL(string: "https://rumble.com/v1abc-rain.html")!).name, "Video"); XCTAssertEqual(Links.Copied(url: URL(string: "https://example.org/a/download")!).name, "example.org/…/download"); XCTAssertEqual(Links.Copied(url: video, text: "Rain").offer.name, "Rain.mp4"); XCTAssertNotNil(Links.Copied(url: video).offer.source, "would save the page")
    }

    func testWhatIsWrittenIntoTheField() {
        let all = { (s: String) in Links.entered(s).map(\.absoluteString) }
        XCTAssertEqual(all("example.com/rain.zip"), ["https://example.com/rain.zip"]); XCTAssertEqual(all("  www.example.com \n"), ["https://www.example.com"]); XCTAssertEqual(all("http://example.com/rain.zip"), ["http://example.com/rain.zip"])
        XCTAssertEqual(all("nas.local:8080/rain.zip"), ["https://nas.local:8080/rain.zip"]); XCTAssertEqual(all("192.168.1.5/rain.zip"), ["https://192.168.1.5/rain.zip"]); XCTAssertEqual(all("localhost:80/rain.zip"), ["https://localhost:80/rain.zip"])
        XCTAssertEqual(all("example.com/a.zip\nhttps://example.com/b.zip, example.com/a.zip"), ["https://example.com/a.zip", "https://example.com/b.zip"])
        XCTAssertEqual(all("example.com/photo[01-20].jpg").count, 20); XCTAssertEqual(all("https://example.com/photo[01-20].jpg").first, "https://example.com/photo01.jpg")
        for s in ["", "rain", "Good rain. And/or fog, e.g. 1.5 mm", "kim@example.com", "https://", "https:", "C:\\rain.zip", "a.b", "..", "v1.2.3"] { XCTAssertEqual(all(s), [], s) }
        XCTAssertEqual(all("It rained. Example.com says so."), [], "a word with a dot in a text is no address")
    }

    func testWhyNothingCanBeDownloaded() throws {
        let without = ServiceDesk(), with = try desk(), magnet = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Rain"
        let said = { (s: String) in Links.obstacles(in: s, desk: without) }
        XCTAssertEqual(said("rain"), [.noLink]); XCTAssertEqual(said("https://"), [.noLink]); XCTAssertEqual(said("Note: rain, data: fog, file"), [.noLink])
        XCTAssertEqual(said("sftp://example.com/rain.zip"), [.scheme("sftp")]); XCTAssertEqual(said("HTPS://example.com/rain.zip"), [.scheme("htps")]); XCTAssertEqual(said("blob:https://example.com/1-2"), [.insideBrowser]); XCTAssertEqual(said("file:///Users/kim/rain.zip"), [.onThisMac])
        XCTAssertEqual(said("https://example.com/[1-99999].jpg"), [.tooMany]); XCTAssertEqual(said("example.com/[1-99999].jpg"), [.tooMany])
        XCTAssertEqual(said(magnet), [.needsService]); XCTAssertEqual(Links.obstacles(in: magnet, desk: with), [])
        for s in ["", " \n", "https://example.com/rain.zip", "example.com", "nas.local:8080/rain.zip", "See https://example.com/rain.zip: it is good", "https://example.com/[1-9].jpg", "https://example.com/[ab-cd].jpg"] { XCTAssertEqual(said(s), [], s) }
        XCTAssertEqual(said("https://example.com/a.zip\nsftp://example.com/b.zip\nfile:///c.zip"), [.scheme("sftp"), .onThisMac])
    }

    func testALongTextIsReadQuickly() {
        let text = String(repeating: "Some words and example.org, a.b/c, and photo[1-9000]. ", count: 18_000), start = Date() // about 1 MB
        XCTAssertEqual(copied(text), []); XCTAssertEqual(copied(text, isAsked: true), []); XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        let list = (0..<3000).map { "https://example.org/\($0).zip" }.joined(separator: "\n"), again = Date()
        XCTAssertEqual(copied(list, isAsked: true).count, 2000, "at most"); XCTAssertEqual(Links.entered(list).count, 3000); XCTAssertLessThan(Date().timeIntervalSince(again), 3)
    }
}
