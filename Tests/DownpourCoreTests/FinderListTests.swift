import ImageIO
import XCTest
@testable import DownpourCore

final class FinderListTests: XCTestCase {
    private let page = URL(string: "https://fieldguide.example/marsh")!

    private func find(_ id: Int, _ name: String, _ kind: ContentFinder.Kind = .other, title: String? = nil, size: Int64? = nil, choices: [MediaChoice] = []) -> ContentFinder.Found {
        let url = URL(string: "https://files.example/\(id)/")!.appendingPathComponent(name)
        return .init(id: id, kind: kind, name: name, title: title, url: url, page: page, size: size, choices: choices, request: RequestSpec(url: url))
    }
    private func choice(_ label: String, _ size: Int64? = nil, ext: String = "mp4") -> MediaChoice {
        let list = URL(string: "https://video.example/\(label).m3u8")!
        return .init(id: label, label: label, size: size, ext: ext, source: .hls(playlist: list, audio: nil), url: list)
    }
    private func ids(_ list: FinderList, _ kind: ContentFinder.Kind? = nil, _ words: String = "") -> [Int] { list.groups(kind, matching: words).flatMap(\.ids) }

    // MARK: Order

    func testVideosComeFirstAndNothingChangesPlaces() {
        var list = FinderList()
        XCTAssertTrue(list.add([find(0, "map.pdf", .document), find(1, "a.jpg", .picture), find(2, "film.mp4", .video)]))
        XCTAssertEqual(ids(list), [2, 1, 0])
        // Later finds join their own type, at the end. The rest stays in the same order.
        XCTAssertTrue(list.add([find(3, "song.mp3", .audio), find(4, "b.jpg", .picture), find(5, "clip.mp4", .video), find(6, "setup.exe", .program), find(7, "x.zip", .archive), find(8, "y.dat")]))
        XCTAssertEqual(ids(list), [2, 5, 3, 1, 4, 0, 7, 6, 8])
        XCTAssertEqual(list.groups().map(\.kind), [.video, .audio, .picture, .document, .archive, .program, .other])
        // Knowing more about something moves nothing.
        XCTAssertFalse(list.add([find(1, "a.jpg", .picture, size: 900)]))
        XCTAssertEqual(list[1]?.size, 900)
        XCTAssertEqual(ids(list), [2, 5, 3, 1, 4, 0, 7, 6, 8])
    }

    func testCountsFollowWhatIsThere() {
        var list = FinderList()
        list.add([find(0, "a.jpg", .picture), find(1, "b.jpg", .picture), find(2, "c", .other)])
        XCTAssertEqual([list.count, list.count(of: .picture), list.count(of: .other), list.count(of: .video)], [3, 2, 1, 0])
        var gone = find(0, "a.jpg", .picture)
        gone.isGone = true
        list.tick([0, 1], true)
        XCTAssertTrue(list.add([gone]))
        XCTAssertFalse(list.add([gone]), "it can't go twice")
        XCTAssertEqual([list.count, list.count(of: .picture)], [2, 1])
        XCTAssertEqual(list.ticked, [1], "what is gone can't be downloaded")
        // It turned out to be a video. In the order of discovery, it comes before the one that was found later.
        list.add([find(5, "z.mp4", .video)])
        list.add([find(2, "c.mp4", .video)])
        XCTAssertEqual(ids(list), [2, 5, 1])
        XCTAssertEqual(list.count(of: .other), 0)
    }

    func testLookingForWords() {
        var list = FinderList()
        list.add([find(0, "Café-menu.pdf", .document, title: "What we serve"), find(1, "marsh.jpg", .picture, title: "The marsh at dawn"), find(2, "dawn chorus.mp3", .audio)])
        XCTAssertEqual(ids(list, nil, "cafe"), [0])
        XCTAssertEqual(ids(list, nil, "DAWN"), [2, 1], "in the name of one and the title of the other")
        XCTAssertEqual(ids(list, .picture, "dawn"), [1])
        XCTAssertEqual(ids(list, nil, "  at   marsh "), [1], "all of the words, in any order")
        XCTAssertEqual(ids(list, nil, "fieldguide"), [], "the page they are all on says nothing about one of them")
        XCTAssertTrue(list.groups(.picture, matching: "menu").isEmpty)
    }

    func testTwoThousandAreNoProblem() {
        var list = FinderList()
        list.add((0..<2000).map { find($0, "DSC_\($0).jpg", $0 % 3 == 0 ? .document : .picture, title: "A picture of the marsh, number \($0)") })
        let start = Date()
        for i in 0..<20 { list.add([find(i, "DSC_\(i).jpg", i % 3 == 0 ? .document : .picture, size: 10)]); XCTAssertEqual(ids(list).count, 2000) }
        XCTAssertLessThan(Date().timeIntervalSince(start) / 20, 0.02)
        XCTAssertEqual(ids(list, nil, "marsh 1999"), [1999])
    }

    // MARK: Ticks

    func testTheOnlyVideoIsTicked() {
        var list = FinderList()
        list.add([find(0, "a.jpg", .picture)])
        XCTAssertEqual(list.ticked, [])
        list.add([find(1, "film.mp4", .video)])
        XCTAssertEqual(list.ticked, [1])
        list.add([find(2, "advert.mp4", .video)])
        XCTAssertEqual(list.ticked, [], "with two there is no telling")
        var gone = find(2, "advert.mp4", .video)
        gone.isGone = true
        list.add([gone])
        XCTAssertEqual(list.ticked, [1])
        // From the first tick on, the user decides.
        list.tick([1], false)
        list.add([gone, find(3, "b.jpg", .picture)])
        XCTAssertEqual(list.ticked, [])
        list.tick([0, 3, 99], true)
        list.add([find(4, "c.mp4", .video)])
        XCTAssertEqual(list.ticked, [0, 3], "and there is no number 99")
    }

    /// The engine knows the video that the page has a file of, and stands for both from now on.
    func testWhatTheUserWantsMovesOn() {
        func gone(_ id: Int, _ heir: Int?) -> ContentFinder.Found { var f = find(id, "old.mp4", .video); (f.isGone, f.heir) = (true, heir); return f }
        let film = find(5, "Film.mp4", .video, choices: [choice("1080p", 900), choice("720p60", 500), choice("360p", 90), choice("Audio only", 9, ext: "m4a")])
        var list = FinderList()
        list.add([find(0, "movie.mp4", .video, choices: [choice("720p", 400), choice("240p", 30)]), find(1, "a.zip", .archive), find(2, "b.zip", .archive), find(3, "c.jpg", .picture)])
        list.tick([0, 1], true)
        list.choose(choice("720p"), for: 0)
        list.add([gone(0, 5), film])
        XCTAssertEqual(list.ticked, [1, 5], "the new one comes after the one that goes")
        XCTAssertEqual(list.choice(for: 5)?.label, "720p60")
        // One that the user has already.
        list.setTaken([1, 3])
        list.tick([2], true)
        list.add([gone(1, 2), gone(3, nil)])
        XCTAssertEqual([list.taken, list.ticked], [[2], [5]])
        // Their own word about the other one counts, and so does "no".
        list.add([find(6, "x.mp4", .video, choices: [choice("1080p"), choice("360p")]), find(7, "y.mp4", .video)])
        list.choose(choice("360p"), for: 6)
        list.add([gone(6, 5), gone(7, 99)])
        XCTAssertEqual(list.choice(for: 5)?.label, "720p60")
        XCTAssertEqual(list.ticked, [5])
        // Before the user has touched anything, the only video is ticked, unless they have it.
        var new = FinderList()
        new.add([find(0, "movie.mp4", .video)])
        new.setTaken([0])
        new.add([gone(0, 5), film])
        XCTAssertEqual([new.taken, new.ticked], [[5], []])
    }

    func testWhatHasBeenTaken() {
        var list = FinderList()
        list.add([find(0, "film.mp4", .video), find(1, "a.pdf", .document), find(2, "b.pdf", .document)])
        list.setTaken([0])
        XCTAssertEqual(list.ticked, [])
        list.add([find(3, "c.pdf", .document)])
        XCTAssertEqual(list.ticked, [], "the user has the only video already")
        XCTAssertEqual(list.selectable(of: ids(list)), [1, 2, 3])
        list.setTaken([1, 2, 3])
        XCTAssertEqual(list.selectable(of: ids(list)), [0, 1, 2, 3], "all of it once more")
    }

    // MARK: Qualities

    func testTheUsualQuality() {
        func usual(_ labels: String...) -> String? {
            var list = FinderList()
            list.add([find(0, "film.mp4", .video, choices: labels.map { choice($0, ext: $0 == "Audio only" ? "m4a" : "mp4") })])
            return list.choice(for: 0)?.label
        }
        XCTAssertEqual(usual("4K60", "1440p", "1080p", "720p", "Audio only"), "1080p")
        XCTAssertEqual(usual("4K", "1080p60", "1080p"), "1080p60")
        XCTAssertEqual(usual("4K", "1440p", "720p"), "4K", "without 1080p, the best")
        XCTAssertEqual(usual("720p", "480p"), "720p")
        XCTAssertEqual(usual("Best quality", "Audio only"), "Best quality")
        XCTAssertNil(usual())
    }

    func testReadingLabels() {
        func height(_ label: String, _ ext: String = "mp4") -> FinderList.Quality? { .init(choice(label, ext: ext)) }
        XCTAssertEqual(["8K", "4K60", "1440p", "1080p60", "360p"].map { height($0) }, [.height(4320), .height(2160), .height(1440), .height(1080), .height(360)])
        XCTAssertEqual(height("Audio only", "m4a"), .sound)
        XCTAssertEqual(["Video", "Best quality", "", "p", "K", "3K", "99999999999999999999p", "MP4 file", "１０８０p"].map { height($0) }, Array(repeating: nil, count: 9))
        XCTAssertEqual([FinderList.Quality.height(4320), .height(2160), .height(720), .sound].map(\.name), ["8K", "4K", "720p", "Audio only"])
    }

    func testOneQualityForSeveral() {
        var list = FinderList()
        list.add([
            find(0, "a.mp4", .video, choices: [choice("4K", 900), choice("1080p60", 300), choice("720p", 150), choice("Audio only", 10, ext: "m4a")]),
            find(1, "b.mp4", .video, choices: [choice("1440p", 500), choice("480p", 80)]),
            find(2, "c.mp4", .video, choices: [choice("1080p", 310)]),
            find(3, "d.mp4", .video, choices: [choice("Best quality")]),
            find(4, "e.pdf", .document, size: 7),
        ])
        XCTAssertEqual(list.qualities(of: 0..<5).map(\.name), ["4K", "1440p", "1080p", "720p", "480p", "Audio only"])
        XCTAssertEqual(list.qualities(of: [2, 4]).map(\.name), ["1080p"])
        func labels() -> [String?] { (0..<5).map { list.choice(for: $0)?.label } }
        XCTAssertEqual(labels(), ["1080p60", "1440p", "1080p", "Best quality", nil])
        list.choose(.height(720), for: 0..<5)
        XCTAssertEqual(labels(), ["720p", "480p", "1080p", "Best quality", nil], "the best up to 720p, or the smallest there is")
        list.choose(.sound, for: 0..<5)
        XCTAssertEqual(labels(), ["Audio only", "480p", "1080p", "Best quality", nil], "the others have no sound of their own")
        list.choose(.height(2160), for: [0])
        list.choose(choice("480p"), for: 1)
        XCTAssertEqual(labels(), ["4K", "480p", "1080p", "Best quality", nil])
        // The choice survives when more becomes known about the video.
        list.add([find(1, "b.mp4", .video, choices: [choice("1440p", 501), choice("720p", 200), choice("480p", 81)])])
        XCTAssertEqual(list.choice(for: 1)?.size, 81)
        // And if that quality is gone, the usual one is back.
        list.add([find(1, "b.mp4", .video, choices: [choice("1080p", 400), choice("360p", 50)])])
        XCTAssertEqual(list.choice(for: 1)?.label, "1080p")
    }

    // MARK: Downloading

    func testSizes() {
        var list = FinderList()
        list.add([find(0, "a.mp4", .video, size: 5, choices: [choice("1080p", 300), choice("720p")]), find(1, "b.pdf", .document, size: 40), find(2, "c.pdf", .document), find(3, "d", size: .max), find(4, "e", size: -7)])
        XCTAssertEqual((0..<3).map { list.size(of: $0) }, [300, 40, nil])
        XCTAssertTrue(list.size(of: [0, 1]) == (340, true))
        XCTAssertTrue(list.size(of: [0, 2]) == (300, false))
        XCTAssertTrue(list.size(of: [1, 3, 4]) == (.max, true), "a silly size must not stop the app")
        list.choose(choice("720p"), for: 0)
        XCTAssertNil(list.size(of: 0), "the size of another quality is no help")
    }

    func testWhatIsOffered() throws {
        let folder = URL(fileURLWithPath: "/tmp/there"), cookie = BrowserCookie(name: "session", value: "s3cret", domain: "files.example")
        var list = FinderList(), file = find(0, "one.zip", .archive, size: 900), film = find(1, "Vol. 2.mp4", .video, choices: [choice("1080p", 300), choice("Audio only", 10, ext: "m4a")])
        file.request = RequestSpec(url: file.url, referrer: "https://player.example/frame?id=7", userAgent: "Browser", headers: ["X-Key": "k", "Accept": "*/*"], cookies: [cookie])
        film.request = RequestSpec(url: film.url, referrer: "https://fieldguide.example/marsh", userAgent: "Browser", headers: ["X-Key": "k", "Accept": "*/*"], cookies: [cookie])
        list.add([file, film])

        // A plain file is asked for exactly as the browser did.
        let one = try XCTUnwrap(list.offer(for: 0, in: folder))
        XCTAssertEqual(one.request, file.request)
        XCTAssertEqual([one.name, one.size.map(String.init), one.folder?.path, one.page?.absoluteString], ["one.zip", "900", "/tmp/there", page.absoluteString])
        XCTAssertNil(one.source)

        // A video comes from where its quality is. That is another server, which gets to know less.
        let two = try XCTUnwrap(list.offer(for: 1))
        XCTAssertEqual(two.request.url.absoluteString, "https://video.example/1080p.m3u8")
        XCTAssertEqual(two.source, film.choices[0].source)
        XCTAssertEqual([two.name, two.size.map(String.init)], ["Vol. 2.mp4", "300"])
        XCTAssertNil(two.folder)
        XCTAssertFalse(two.needsTitle)
        film.needsTitle = true
        list.add([film])
        XCTAssertEqual(list.offer(for: 1)?.needsTitle, true, "the download asks for it")
        XCTAssertEqual(two.request.headers, ["Accept": "*/*"])
        XCTAssertEqual(two.request.referrer, "https://fieldguide.example/")
        XCTAssertEqual(two.request.cookies, [cookie], "a cookie knows where it belongs")
        list.choose(.sound, for: [1])
        XCTAssertEqual(list.offer(for: 1)?.name, "Vol. 2.m4a")
        XCTAssertNil(list.offer(for: 2))
    }

    func testCaptions() {
        func caption(_ name: String, _ title: String?) -> String? { FinderList.caption(of: find(0, name, title: title)) }
        XCTAssertEqual(caption("DSC_1040.jpg", " The  marsh\n at dawn "), "The marsh at dawn")
        XCTAssertEqual(caption("8f3a9c.mp4", "Épisode 3"), "Épisode 3")
        XCTAssertEqual(caption("a.zip", "雨の音"), "雨の音")
        XCTAssertNil(caption("north-loop.pdf", "North loop"))
        XCTAssertNil(caption("Größe.pdf", "grosse") ?? caption("Cafe_menu.pdf", "Café Menu"), "only written another way")
        XCTAssertNil(caption("report.pdf", "PDF"))
        for title in [nil, "", "  ", "-", "Download", "Click here", "https://files.example/x"] { XCTAssertNil(caption("report-2026.pdf", title), title ?? "nil") }
        XCTAssertEqual(caption("x.pdf", String(repeating: "long ", count: 100_000))?.count, 200)
    }
}

final class ThumbnailTests: XCTestCase {
    /// A real picture, as a file.
    private func png(_ width: Int, _ height: Int) throws -> Data {
        let g = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        g.setFillColor(red: 0, green: 0.5, blue: 0.6, alpha: 1)
        g.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData(), to = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(to, try XCTUnwrap(g.makeImage()), nil)
        CGImageDestinationFinalize(to)
        return data as Data
    }
    private func found(_ url: URL, _ kind: ContentFinder.Kind = .picture, picture: URL? = nil, size: Int64? = nil, page: URL, cookies: [BrowserCookie] = []) -> ContentFinder.Found {
        .init(id: 0, kind: kind, name: url.lastPathComponent, url: url, page: page, size: size, picture: picture, request: RequestSpec(url: url, referrer: page.absoluteString, headers: ["X-Key": "secret"], cookies: cookies))
    }

    func testFetchesAsTheRightVisitor() async throws {
        let picture = PageServer.Reply(type: "image/png", body: try png(1200, 800))
        // The same machine under another name is another server.
        let other = try PageServer(["/poster.png": picture, "/moved.png": picture]), elsewhere = URL(string: "http://localhost:\(other.base.port!)/poster.png")!
        let site = try PageServer(["/big.png": picture, "/film.mp4": .init(type: "video/mp4", body: Data(count: 9)), "/text.png": .init(body: Data("not a picture".utf8)),
                                   "/here.png": .init(body: Data(), headers: ["Location": elsewhere.deletingLastPathComponent().appendingPathComponent("moved.png").absoluteString], status: 302)])
        let page = site.base.appendingPathComponent("album/7"), t = Thumbnails(on: page)

        let small = await t.picture(of: found(site.base.appendingPathComponent("big.png"), page: page), side: 200)
        XCTAssertEqual(small.map { [$0.width, $0.height] }, [200, 133])
        XCTAssertEqual(site.referrers["/big.png"], page.absoluteString)

        let poster = await t.picture(of: found(site.base.appendingPathComponent("film.mp4"), .video, picture: elsewhere, page: page), side: 90)
        XCTAssertEqual(poster?.width, 90)
        XCTAssertEqual(other.referrers["/poster.png"], site.base.absoluteString + "/", "the page's full address is none of its business")
        XCTAssertFalse(site.requests.contains("/film.mp4"), "the video itself is no picture")

        let moved = await t.picture(of: found(site.base.appendingPathComponent("here.png"), page: page), side: 90)
        XCTAssertEqual(moved?.width, 90)
        XCTAssertEqual(other.referrers["/moved.png"], site.base.absoluteString + "/", "nor when the first server sends us there")

        let nothing = await t.picture(of: found(site.base.appendingPathComponent("text.png"), page: page), side: 90)
        XCTAssertNil(nothing)
        let missing = await t.picture(of: found(site.base.appendingPathComponent("gone.png"), page: page), side: 90)
        XCTAssertNil(missing)
    }

    /// Many servers hand out a cookie with every picture. Apple's jars crash if somebody else puts something into one at the same moment.
    func testAServerThatSetsACookieWithEveryPicture() async throws {
        let one = try png(8, 8), site = try PageServer(Dictionary(uniqueKeysWithValues: (0..<250).map { ("/\($0).png", PageServer.Reply(type: "image/png", body: one, headers: ["Set-Cookie": "seen=\($0); Path=/"])) }))
        let visitor = (0..<12).map { BrowserCookie(name: "mine\($0)", value: "v", domain: "127.0.0.1") }, page = site.base
        for _ in 0..<12 {
            let t = Thumbnails(on: page), list = (0..<250).map { found(page.appendingPathComponent("\($0).png"), page: page, cookies: visitor) }
            let got = await withTaskGroup(of: Bool.self) { g in list.forEach { f in g.addTask { await t.picture(of: f, side: 8) != nil } }; return await g.reduce(0) { $0 + ($1 ? 1 : 0) } }
            XCTAssertEqual(got, 250)
        }
        XCTAssertTrue(site.cookies.values.joined().allSatisfy { $0.contains("mine0=v") && $0.contains("mine11=v") })
    }

    /// What was found by one visitor is asked for with their cookies only, also if others are being served at the same time.
    func testEverybodyKeepsTheirCookies() async throws {
        let one = PageServer.Reply(type: "image/png", body: try png(8, 8)), site = try PageServer(Dictionary(uniqueKeysWithValues: (0..<90).map { ("/\($0).png", one) })), page = site.base, t = Thumbnails(on: page)
        await withTaskGroup(of: Void.self) { g in
            for n in 0..<90 { let f = found(page.appendingPathComponent("\(n).png"), page: page, cookies: [.init(name: "who", value: "\(n % 30)", domain: "127.0.0.1")]); g.addTask { let p = await t.picture(of: f, side: 8); XCTAssertNotNil(p) } }
        }
        for n in 0..<90 { XCTAssertEqual(site.cookies["/\(n).png"], ["who=\(n % 30)"]) }
    }

    func testAPageOnTheInternetGetsNothingFromHome() async throws {
        let picture = PageServer.Reply(type: "image/png", body: try png(300, 200)), router = try PageServer(["/a.png": picture, "/b.png": picture])
        let web = try PageServer(["/hop.png": .init(body: Data(), headers: ["Location": router.base.absoluteString.replacingOccurrences(of: "127.0.0.1", with: "localhost") + "/b.png"], status: 302), "/fine.png": picture])
        // The server called 127.0.0.1 plays the internet, and the one called localhost the router.
        let page = web.base, t = Thumbnails(border: Border(around: page, isLocal: { $0 == "localhost" }, leadsHome: { _ in false }))
        let inside = URL(string: "http://localhost:\(router.base.port!)/a.png")!
        for url in [inside, web.base.appendingPathComponent("hop.png")] { let none = await t.picture(of: found(url, page: page), side: 50); XCTAssertNil(none, url.absoluteString) }
        XCTAssertEqual(router.requests, [])
        let fine = await t.picture(of: found(web.base.appendingPathComponent("fine.png"), page: page), side: 50)
        XCTAssertNotNil(fine)
    }

    func testWhatIsNotAskedFor() throws {
        let page = URL(string: "https://fieldguide.example/")!
        func address(_ s: String, _ kind: ContentFinder.Kind = .picture, picture: String? = nil, size: Int64? = nil) -> String? {
            Thumbnails.address(for: found(URL(string: s)!, kind, picture: picture.flatMap(URL.init(string:)), size: size, page: page))?.absoluteString
        }
        XCTAssertEqual(address("https://x.example/a.jpg"), "https://x.example/a.jpg")
        XCTAssertEqual(address("https://x.example/a.jpg", picture: "https://x.example/small/a.jpg"), "https://x.example/small/a.jpg")
        XCTAssertNil(address("https://x.example/photo/delete/a.jpg"), "looking must not delete it")
        XCTAssertNil(address("https://x.example/film.mp4", .video))
        XCTAssertNil(address("ftp://x.example/a.jpg"))
        XCTAssertNil(address("https://x.example/a.jpg", picture: "file:///etc/passwd"))
        XCTAssertNil(address("https://x.example/poster.tif", size: 80 << 20), "too much for a stamp")
        XCTAssertEqual(address("https://x.example/poster.tif", picture: "https://x.example/s.jpg", size: 80 << 20), "https://x.example/s.jpg")
    }

    func testSurvivesBadPictures() throws {
        let good = try png(40, 30)
        XCTAssertNotNil(Thumbnails.shrink(good, to: 20))
        for bad in [Data(), Data("GIF89a".utf8), good.prefix(20), Data(repeating: 0xFF, count: 5000)] { XCTAssertNil(Thumbnails.shrink(bad, to: 20)) }
        // Says that it is 60,000 pixels wide and high, which would take 14 GB to unpack.
        var bomb = good
        bomb.replaceSubrange(16..<24, with: [0, 0, 0xEA, 0x60, 0, 0, 0xEA, 0x60])
        XCTAssertNil(Thumbnails.shrink(bomb, to: 20))
    }

    func testAFewAtATimeAndNotWhatIsGone() async throws {
        let one = PageServer.Reply(type: "image/png", body: try png(300, 200))
        let site = try PageServer(Dictionary(uniqueKeysWithValues: (0..<60).map { ("/\($0).png", one) })), t = Thumbnails(on: site.base)
        let page = site.base, list = (0..<60).map { found(site.base.appendingPathComponent("\($0).png"), page: page) }
        let jobs = list.map { f in Task { await t.picture(of: f, side: 50) } }
        // Everything but the last few has scrolled away before its turn came.
        jobs.prefix(50).forEach { $0.cancel() }
        var got = 0
        for j in jobs { if await j.value != nil { got += 1 } }
        XCTAssertGreaterThanOrEqual(got, 10)
        XCTAssertLessThan(site.requests.count, 30, "fetched pictures that nobody was looking at")
        // The line has cleared, and there is room for more.
        let again = await t.picture(of: list[0], side: 50)
        XCTAssertNotNil(again)
    }
}
