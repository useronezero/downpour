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

    /// A link stands in a sentence, and not everybody writes a space in front of it and after it.
    func testLinksWithSomethingRightNextToThem() {
        let rain = "https://e.com/rain.zip"
        for text in ["(\(rain))", "(\(rain)).", "The file (\(rain)) is ready", "(see \(rain))", "'\(rain)'", "“\(rain)”", "‘\(rain)’,", "„\(rain)“", "«\(rain)»", "`\(rain)`", "**\(rain)**", "[\(rain)]", "{\(rain)},", "|\(rain)|", "\(rain)…", "\(rain)”",
                     "Link:\(rain)", "url=\(rain)", "[Rain](\(rain))", "[Rain](\(rain)), and", "[Rain](\(rain)).", "![](\(rain))", "1)\(rain)",
                     "下载：\(rain)。", "下载\(rain)，谢谢", "（\(rain)）", "「\(rain)」", "【\(rain)】", "\(rain)」", "\(rain)。", "\(rain)）", "→\(rain)", "《雨》\(rain)；", "\(rain)！", "حمل \(rain)، شكرا"] {
            XCTAssertEqual(Links.find(in: text).map(\.absoluteString), [rain], text); XCTAssertEqual(Links.entered(text).map(\.absoluteString), [rain], text); XCTAssertEqual(copied(text, isAsked: true), [rain], text); XCTAssertEqual(Links.obstacles(in: text, desk: ServiceDesk()), [], text)
        }
        // Brackets and other signs that are part of the address, and another address in it.
        for s in ["https://en.example/Foo_(bar)", "https://e.com/Don't%20Stop.mp3", "https://web.archive.org/web/2020/https://e.com/rain.zip", "https://e.com/go?url=https://e.com/rain.zip", "https://e.com/a(1)b.zip", "https://e.com/get?sig=aGVsbG8=", "https://youtu.be/abcdefghij_", "https://e.com/rain/"] {
            for text in [s, "(\(s))", "See \(s).", "[x](\(s))", "“\(s)”"] { XCTAssertEqual(Links.find(in: text).map(\.absoluteString), [s], text) }
        }
        XCTAssertEqual(Links.find(in: "See https://e.com/1)%20Intro.pdf.").map(\.absoluteString), ["https://e.com/1)%20Intro.pdf"])
        XCTAssertEqual(Links.find(in: "(https://e.com/photo[01-03])").count, 3); XCTAssertEqual(Links.entered("e.com/go?url=https://e.com/rain.zip").map(\.absoluteString), ["https://e.com/go?url=https://e.com/rain.zip"])
        // What only looks as if there were one in it.
        for s in ["blob:https://e.com/1-2", "data:text/html,https://e.com/rain.zip", "git+https://e.com/rain.git", "sftp://e.com/rain.zip"] { XCTAssertEqual(Links.entered(s), [], s); XCTAssertEqual(Links.entered("（\(s)）"), [], s) }
        XCTAssertEqual(Links.obstacles(in: "“sftp://e.com/rain.zip”", desk: ServiceDesk()), [.scheme("sftp")]); XCTAssertEqual(Links.obstacles(in: "下载：sftp://e.com/rain.zip", desk: ServiceDesk()), [.scheme("sftp")])
        // A page in a language without spaces is still a long text with a link in it.
        XCTAssertEqual(copied("下载：" + rain), [rain]); XCTAssertEqual(copied(String(repeating: "雨", count: 1200) + rain + "。"), [])
    }

    /// What people paste: letters, chats, forums, programs and the source of pages, in any language.
    func testLinksInTextsFromEverywhere() {
        let rain = "https://e.com/rain.zip"
        func found(_ s: String) -> [String] { Links.find(in: s).map(\.absoluteString) }
        for text in ["\(rain)(12MB)", "\(rain)[1]", "\(rain)[Rain]", "[[\(rain)|Rain]]", "\(rain)|12 MB|", "[url]\(rain)[/url]", "[url=\(rain)]Rain[/url]", "\(rain)\\", "{\"url\":\"https:\\/\\/e.com\\/rain.zip\"}", "view-source:\(rain)", "chrome-extension://abc/\(rain)", "Rain\(rain)", "\u{2066}\(rain)\u{2069}", "\u{FEFF}\(rain)\u{200B}",
                     "请点击\(rain)下载，密码1234", "\(rain)をダウンロード", "\(rain)에서 받으세요", "ดาวน์โหลดที่\(rain)นะครับ", "\(rain)—it’s large"] { XCTAssertEqual(found(text), [rain], text) }
        // Several without a space between them.
        for text in ["https://e.com/a.zip,https://e.com/b.zip", "https://e.com/a.zip、https://e.com/b.zip", "https://e.com/a.ziphttps://e.com/b.zip", "[A](https://e.com/a.zip)[B](https://e.com/b.zip)", "[![A](https://e.com/a.zip)](https://e.com/b.zip)", "https://https://e.com/a.zip https://e.com/b.zip"] { XCTAssertEqual(found(text), ["https://e.com/a.zip", "https://e.com/b.zip"], text) }
        // An address that is written with the letters of a language can go on behind a comma.
        for (text, address) in [("https://e.com/雨.zip，谢谢", "https://e.com/雨.zip"), ("https://e.com/资料（完整版）.rar", "https://e.com/资料（完整版）.rar"), ("https://e.com/report（1）.pdf", "https://e.com/report（1）.pdf"), ("https://e.com/s/1a2b（12MB）", "https://e.com/s/1a2b"), ("https://e.com/你好，世界.zip。", "https://e.com/你好，世界.zip"), ("https://e.com/Rain雨.zip", "https://e.com/Rain雨.zip"), ("https://e.com/Straße", "https://e.com/Straße"), ("https://youtu.be/aqz-KE-bpKQを見て。", "https://youtu.be/aqz-KE-bpKQ"), ("https://ja.wikipedia.org/wiki/T細胞", "https://ja.wikipedia.org/wiki/T細胞"), ("https://e.com/s/1a2b提取码：x1y2复制", "https://e.com/s/1a2b"), ("https://e.com/rain.svg(1).png", "https://e.com/rain.svg(1).png")] { XCTAssertEqual(found(text), [Links.url(address)!.absoluteString], text) }
        XCTAssertEqual(found("https://e.com/rain.z[01-03]").count, 3)
        XCTAssertEqual(found("<a href='https://e.com/get?a=1&amp;b=2'>"), ["https://e.com/get?a=1&b=2"])
        // Behind a link there is often what it is called.
        for (link, name) in [("https://drive.google.com/file/d/1AbC/view?usp=sharing", "Lecture.pdf"), ("https://mega.nz/file/x1#key", "Rain.mkv"), ("https://we.tl/t-AbC", "Photos.zip"), ("https://e.com/get/1", "My songs (2).zip"), (rain, "or fog.zip")] {
            for text in ["\(link) \(name)", "\(name) \(link)", "\(link) \(name)\n\(link) \(name)"] { XCTAssertEqual(found(text), [link], text); XCTAssertEqual(Links.entered(text).map(\.absoluteString), [link], text) }
        }
        // What makes a torrent known can come after its name.
        for s in ["magnet:?dn=Film.mkv[eztv]&xt=urn:btih:0123456789abcdef0123456789abcdef01234567", "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Rain&tr=http://t.test/a&tr=https://u.test/b"] { XCTAssertEqual(found("[x](\(s))"), [Links.url(s)!.absoluteString]); XCTAssertEqual(found("下载：\(s)").count, 1) }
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
        XCTAssertEqual(copied(text), []); XCTAssertEqual(copied(text, isAsked: true), []); XCTAssertLessThan(Date().timeIntervalSince(start), 15)
        let list = (0..<3000).map { "https://example.org/\($0).zip" }.joined(separator: "\n"), again = Date()
        XCTAssertEqual(copied(list, isAsked: true).count, 3000); XCTAssertEqual(copied(list).count, 2000, "at most"); XCTAssertEqual(Links.entered(list).count, 3000); XCTAssertLessThan(Date().timeIntervalSince(again), 15)
    }

    /// The README shows "downpour://add?url=https://example.com/file.zip", and that is how people write it in their scripts.
    func testLinksFromScripts() {
        let signed = "https://example.com/get?file=7&name=a%26b.zip&token=x%2Fy%3D"
        for s in ["https://example.com/file.zip", signed, "https://example.com/a%2Fb.zip", "https://example.com/get?name=a%26b.zip", "https://mega.nz/file/x1#key", "http://example.com/a?b=1&url=https://example.com/c?d=2&e=3", "ftp://example.com/My%20File.zip"] {
            var parts = URLComponents(string: "downpour://add")!; parts.queryItems = [URLQueryItem(name: "url", value: s)]
            let whole = s.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!, slashes = s.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "/")))!
            for link in ["downpour://add?url=" + s, "downpour://add?url=" + whole, "downpour://add?url=" + slashes, "downpour://add?from=script&url=" + whole, parts.string!] { XCTAssertEqual(URL(string: link).flatMap(Links.handedOver)?.absoluteString, s, link) }
        }
        // JavaScript has one that leaves "&" alone.
        XCTAssertEqual(Links.handedOver(URL(string: "downpour://add?url=https://example.com/get?name=My%2520File.zip")!)?.absoluteString, "https://example.com/get?name=My%20File.zip")
        for s in ["downpour://add", "downpour://add?url=", "downpour://add?uri=https://example.com/a.zip"] { XCTAssertNil(Links.handedOver(URL(string: s)!)?.host, s) }
    }

    /// Downpour looks at whatever is copied, and people copy data, programs and logs all day long. Those are full of colons.
    func testDataAndProgramsDoNotTakeMuchLongerThanALetter() {
        /// The work, and not the time, which also depends on what else the Mac is doing.
        func work(_ line: String) -> Double {
            let text = String(repeating: line + "\n", count: 100_000 / line.utf8.count)
            return (0..<3).map { _ in let start = clock(); _ = copied(text); return Double(clock() - start) }.min()!
        }
        let letter = work("It rained all night, and in the morning the marsh was full of frogs, and of people who were looking for them.")
        for line in [#"{"id": 1024, "name": "Rain", "at": "12:30:05", "tags": ["a:b", "c"], "size": null, "isOpen": true}"#, #"    func rain(at time: Date, for seconds: Int = 5) -> [String: Any] { isOpen ? ["a": time] : [:] }"#,
                     "2027-01-02 02:59:38 /usr/lib/rain/main.js:12:5 warning: it rains, see src/rain.ts:104 and src/fog.ts:7", "a:hover { color: red; margin: 0 auto; } li::before { content: '-'; } td { width: 50%; }"] { XCTAssertLessThan(work(line) / letter, 8, line) }
    }

    /// Any web page can put something on the clipboard once somebody has clicked there, and Downpour looks at that by itself.
    func testManyPatternsDoNotTakeForEver() {
        for text in [(0..<60).map { "http://a\($0).co/[0-9999].zip" }.joined(separator: " "), (0..<60).map { "http://a\($0).co/[1-9999][1-2].zip" }.joined(separator: " "), (0..<60).map { "a\($0):[0-9999]" }.joined(separator: " "), "http://a.co/[0-9999].zip?" + String(repeating: "x", count: 30_000)] {
            let start = Date()
            _ = copied(text); _ = Links.find(in: text); _ = Links.entered(text); _ = Links.obstacles(in: text, desk: ServiceDesk())
            XCTAssertLessThan(Date().timeIntervalSince(start), 15, String(text.prefix(40)))
        }
        // Nobody who means it notices anything of that.
        XCTAssertEqual(Links.entered("https://e.com/photo[0001-9000].jpg").count, 9000)
        let some = "https://e.com/a[1-100].jpg https://e.com/b.zip\nhttps://e.com/c[01-20]-[a-c].jpg, e.com/d[10-1].jpg"
        XCTAssertEqual(Links.entered(some).count, 171); XCTAssertEqual(Links.obstacles(in: some, desk: ServiceDesk()), [])
        // Together they would be too many, and whoever has entered them hears of it.
        let many = "https://e.com/a[1-9000].jpg https://e.com/b[1-9000].jpg https://e.com/c.zip"
        XCTAssertEqual(Links.entered(many).count, 9001); XCTAssertEqual(Links.obstacles(in: many, desk: ServiceDesk()), [.tooMany])
        // An address with a signature can be long.
        let signed = "https://e.com/rain.zip?signature=" + String(repeating: "0a1b2c3d", count: 2000); XCTAssertEqual(Links.entered(signed).map(\.absoluteString), [signed])
    }
}
