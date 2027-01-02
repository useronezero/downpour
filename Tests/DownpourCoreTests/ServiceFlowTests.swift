import XCTest
@testable import DownpourCore

/// A link service that does as it is told.
private final class PlayedService: LinkService, @unchecked Sendable {
    let id: ServiceID
    private let lock = NSLock()
    private var _calls: [String] = []
    /// What it answers, one after the other. The last answer is given again and again.
    var toLink: [Result<ServiceAnswer, ServiceProblem>] = [.failure(ServiceProblem(.unsupported))]
    var toTorrent: [Result<ServiceAnswer, ServiceProblem>] = [.failure(ServiceProblem(.gone))]
    var addresses: [URL] = [], connections: Int?, isSecret: Bool?
    init(_ id: ServiceID) { self.id = id }

    var calls: [String] { lock.withLock { _calls } }
    private func note(_ s: String) { lock.withLock { _calls.append(s) } }
    private func next<T>(_ list: inout [T]) -> T { lock.withLock { list.count > 1 ? list.removeFirst() : list[0] } }

    func account() async throws -> ServiceAccount { ServiceAccount(name: "kim", isPremium: true, until: nil) }
    func hosts() async throws -> [ServiceHost] { [ServiceHost(name: "hoster", domains: ["hoster.test", "github.com"], patterns: ["hoster\\.test/file/[a-z0-9]+", "github"]), ServiceHost(name: "down", domains: ["down.test"], isUp: false)] }
    func open(_ link: URL, password: String?) async throws -> ServiceAnswer { note("open \(link.path) \(password ?? "-")"); return try next(&toLink).get() }
    func look(atLink ticket: String) async throws -> ServiceAnswer { note("look \(ticket)"); return try next(&toLink).get() }
    func add(_ torrent: TorrentSource) async throws -> String { if case .file(let d, _) = torrent { note("add file \(d.count)") } else { note("add magnet") }; return "t1" }
    func look(atTorrent ticket: String) async throws -> ServiceAnswer { note("look \(ticket)"); return try next(&toTorrent).get() }
    func remove(_ ticket: String) async throws { note("remove \(ticket)") }
    func choose(_ files: [String], of ticket: String) async throws { note("choose \(files.joined(separator: ","))") }
    func address(of file: RemoteFile) async throws -> DirectAddress { note("address \(file.id)"); return DirectAddress(url: next(&addresses), connections: connections, isSecret: isSecret) }
}

@MainActor
final class ServiceFlowTests: XCTestCase {
    private var home: URL!
    private var first: PlayedService!, second: PlayedService!
    private let link = URL(string: "https://www.hoster.test/file/abc123")!, magnet = URL(string: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Rain+songs")!

    override func setUp() async throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("service-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        (first, second) = (PlayedService(.realDebrid), PlayedService(.torBox))
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: home) }

    private func center(_ services: [ServiceID] = [.realDebrid, .torBox]) async throws -> DownloadCenter {
        let (first, second) = (first!, second!), support = home.appendingPathComponent("support")
        let c = DownloadCenter(home: support, desk: ServiceDesk(home: support) { id, _, _ in id == .realDebrid ? first : second })
        c.settings.folder = home.appendingPathComponent("Downloads").path
        c.settings.sortByCategory = false
        c.settings.services = services.map { ServiceChoice($0, isOn: true) }
        c.serviceKey = { _ in "key" }
        // Each says by itself which hosts it knows, and either can be the first.
        try await until { c.desk.services(for: self.link).count == services.count }
        return c
    }
    private func until(_ seconds: Double = 25, _ test: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !test() { if Date() > end { XCTFail("timed out", file: file, line: line); throw CancellationError() }; try await Task.sleep(for: .milliseconds(30)) }
    }
    private func remote(_ path: String, _ id: String = "1", _ size: Int64? = nil) -> RemoteFile { RemoteFile(id: id, path: path, size: size, ticket: "t1") }
    private func file(_ name: String) -> URL { home.appendingPathComponent("Downloads/" + name) }
    private func offer(_ url: URL) -> DownloadCenter.Offer { .init(request: RequestSpec(url: url, referrer: "https://forum.test/secret", headers: ["Authorization": "mine"], cookies: [BrowserCookie(name: "a", value: "b", domain: "hoster.test")])) }

    func testWhoGetsALink() async throws {
        let c = try await center()
        func who(_ s: String) -> [ServiceID] { c.desk.services(for: URL(string: s)!) }
        XCTAssertEqual(who("https://hoster.test/file/abc"), [.realDebrid, .torBox])
        XCTAssertEqual(who("https://cdn.www.HOSTER.test/file/abc"), [.realDebrid, .torBox])
        for s in ["https://hoster.test/", "https://hoster.test/about", "https://nothoster.test/file/abc", "https://hoster.test.evil.example/file/abc", "https://github.com/a/b/releases/c.zip", "https://down.test/file/abc", "ftp://hoster.test/file/abc"] { XCTAssertEqual(who(s), [], s) }
        XCTAssertEqual(c.desk.domains, ["hoster.test"], "neither ordinary sites nor what is down")
        // What is known of the hosts is still there after a restart, without asking anybody.
        try await until { ((try? String(contentsOf: self.home.appendingPathComponent("support/file-hosts.json"), encoding: .utf8)) ?? "").contains("real-debrid") }
        let again = ServiceDesk(home: home.appendingPathComponent("support")) { _, _, _ in XCTFail("asked for the key"); return self.first }
        again.use([(.realDebrid, { XCTFail("read the key"); return "key" })], proxy: nil)
        XCTAssertEqual(again.services(for: link), [.realDebrid])
    }

    func testALinkGoesToTheFirstThatCan() async throws {
        let server = try MiniServer(size: 3_000_000), c = try await center()
        second.toLink = [.success(.working(ticket: "w1", .init(stage: .fetching, share: 0.3, bytesPerSecond: 5e6, name: "Rain.zip", pause: 0.1))), .success(.ready(ticket: "w1", [remote("Rain.zip", "7", 3_000_000)]))]
        second.addresses = [server.url]
        second.connections = 3
        let d = c.add(offer(link))
        XCTAssertEqual(c.twin(of: d) == nil, true)
        c.begin(d)
        try await until { d.live.isElsewhere && d.live.fraction == 0.3 }
        XCTAssertEqual(d.live.phase, .processing("TorBox is fetching it")); XCTAssertEqual(d.live.speedElsewhere, 5e6)
        XCTAssertEqual(d.speed, 0, "nothing arrives here yet")
        try await until { d.status == .finished && d.record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: file("Rain.zip")), server.body)
        XCTAssertEqual(first.calls, ["open /file/abc123 -"]); XCTAssertEqual(second.calls, ["open /file/abc123 -", "look w1", "address 7"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: d.record.part.path), "leftovers")
        XCTAssertFalse(try String(contentsOf: home.appendingPathComponent("support/downloads.json"), encoding: .utf8).contains("127.0.0.1"), "the address is in the list")
    }

    func testAnAddressThatExpiresIsAskedForAgain() async throws {
        let old = try MiniServer(size: 6_000_000), new = try MiniServer(size: 6_000_000), c = try await center([.realDebrid])
        old.speed = 120_000 // for each connection
        first.toLink = [.success(.ready(ticket: "", [remote("Rain.zip")]))]
        first.addresses = [old.url, new.url]
        let d = c.add(offer(link)); c.begin(d)
        try await until { d.live.received > 1_500_000 }
        old.status = 403; old.silentFrom = 0
        let had = d.live.received; d.job?.reconnect()
        try await until { d.status == .finished && d.record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: file("Rain.zip")), new.body)
        XCTAssertEqual(first.calls.filter { $0.hasPrefix("address") }.count, 2); XCTAssertGreaterThan(had, 1_000_000)
        // Not everybody says that with the same number.
        for status in [400, 410] {
            let old = try MiniServer(size: 100_000), new = try MiniServer(size: 100_000); old.status = status; first.addresses = [old.url, new.url]
            let e = c.add(offer(URL(string: "https://hoster.test/file/other\(status)")!)); c.begin(e); try await until { [.finished, .failed].contains(e.status) && e.record.ready == nil }
            XCTAssertEqual(e.status, .finished, "\(status): \(String(describing: e.record.error))")
        }
    }

    /// TorBox puts the user's key into the addresses of files. That doesn't go into any file here, and the download goes on all the same.
    func testAnAddressWithTheKeyInItIsNotWrittenDown() async throws {
        let server = try MiniServer(size: 4_000_000), c = try await center([.realDebrid]), key = "0a1b2c3d-my-key"
        (server.speed, server.needs) = (100_000, "token=" + key)
        first.toLink = [.success(.ready(ticket: "", [remote("Rain.zip")]))]
        (first.addresses, first.isSecret) = ([URL(string: server.url.absoluteString + "?token=" + key)!], true)
        let d = c.add(offer(link)); c.begin(d)
        try await until { d.live.received > 700_000 }
        await withCheckedContinuation { done in c.shutDown { done.resume() } }
        let all = try FileManager.default.subpathsOfDirectory(atPath: home.path)
        XCTAssertTrue(all.contains { $0.hasSuffix(".state") }, "\(all)")
        XCTAssertEqual(all.filter { (try? Data(contentsOf: home.appendingPathComponent($0)))?.range(of: Data(key.utf8)) != nil }, [])
        server.speed = 0
        let again = try await center([.realDebrid]), e = try XCTUnwrap(again.downloads.first)
        try await until { e.status == .finished && e.record.ready == nil }
        XCTAssertEqual(try Data(contentsOf: file("Rain.zip")), server.body); XCTAssertEqual(server.strangers, 0, "asked without it")
    }

    /// TorBox gives out an address before its servers know of it. For about a second, they say that it isn't valid.
    func testAnAddressThatIsTooNew() async throws {
        let server = try MiniServer(size: 3_000_000), c = try await center([.realDebrid]); server.early = 2
        first.toLink = [.success(.ready(ticket: "", [remote("Rain.zip")]))]; (first.addresses, first.connections, first.isSecret) = ([URL(string: server.url.absoluteString + "?token=k")!], 4, true)
        let d = c.add(offer(link)); c.begin(d); try await until { [.finished, .failed].contains(d.status) && d.record.ready == nil }
        XCTAssertEqual(d.status, .finished, String(describing: d.record.error)); XCTAssertEqual(try Data(contentsOf: file("Rain.zip")), server.body)
        XCTAssertEqual(server.greedy, 0, "took it for a server that has no parts"); XCTAssertEqual(first.calls.filter { $0.hasPrefix("address") }.count, 1, "a newer one is no better")
    }

    func testChoosingFromATorrent() async throws {
        let server = try MiniServer(size: 400_000), c = try await center([.realDebrid])
        let all = [remote("Rain songs/Side A/Drizzle.mp3", "1", 400_000), remote("Rain songs/Side A/Mist.mp3", "2", 400_000), remote("Rain songs/../../../evil.sh", "3", 400_000), remote("Rain songs/cover.jpg", "4", 400_000)]
        first.toTorrent = [.success(.working(ticket: "t1", .init(stage: .looking, pause: 0.1))), .success(.choice(ticket: "t1", all)), .success(.working(ticket: "t1", .init(stage: .fetching, share: 0.5, pause: 0.1))), .success(.ready(ticket: "t1", all))]
        first.addresses = [server.url]
        let d = c.add(offer(magnet), provisional: true); c.begin(d)
        XCTAssertEqual(d.record.name, "Rain songs")
        try await until { d.contents.count == 4 }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(first.calls.contains { $0.hasPrefix("choose") }, "didn’t wait for the user")
        c.confirm(d, name: "Rain songs", folder: home.appendingPathComponent("Downloads"), later: false, files: [all[0].path, all[2].path, all[3].path])
        try await until { d.status == .finished && d.record.ready == nil }
        XCTAssertTrue(first.calls.contains("choose 1,3,4"), "\(first.calls)")
        let folder = file("Rain songs"), there = try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted()
        XCTAssertEqual(there.filter { $0.contains(".") && !$0.hasSuffix("/") }.map { ($0 as NSString).lastPathComponent }.sorted(), ["Drizzle.mp3", "cover.jpg", "evil.sh"])
        XCTAssertTrue(there.contains("Side A/Drizzle.mp3"), "\(there)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("evil.sh").path)); XCTAssertFalse(FileManager.default.fileExists(atPath: file("evil.sh").path))
        XCTAssertEqual(d.record.total, 1_200_000)
    }

    func testSayingNoLeavesNothingBehind() async throws {
        let c = try await center([.realDebrid]); first.toTorrent = [.success(.choice(ticket: "t1", [remote("a"), remote("b", "2")]))]
        let d = c.add(offer(magnet), provisional: true); c.begin(d); try await until { d.contents.count == 2 }
        c.remove([d], deleteFiles: false); try await until { self.first.calls.last == "remove t1" && !FileManager.default.fileExists(atPath: d.record.part.path) }
        // One that the user has agreed to stays, whatever becomes of it here.
        let e = c.add(offer(magnet)); c.begin(e); try await until { self.first.calls.filter { $0 == "add magnet" }.count == 2 && self.first.calls.last!.hasPrefix("look") }; c.remove([e], deleteFiles: false); try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(first.calls.filter { $0 == "remove t1" }.count, 1)
    }

    func testAServiceThatNeedsABreakGetsOne() async throws {
        let server = try MiniServer(size: 100_000), c = try await center([.realDebrid]); first.addresses = [server.url]
        first.toLink = [.failure(ServiceProblem(.tooFast, pause: 3)), .success(.ready(ticket: "", [remote("A.zip")]))]
        let a = c.add(offer(link)), b = c.add(offer(URL(string: "https://hoster.test/file/other")!)); c.begin(a); try await until { if case .processing(let s) = a.live.phase { s.contains("wants a break") } else { false } }
        c.begin(b); try await until { a.status == .finished && b.status == .finished }
        XCTAssertEqual(first.calls.filter { $0.hasPrefix("open") }.count, 3, "asked again too soon: \(first.calls)")
        // When it is over for today, that is what the next one hears as well.
        first.toLink = [.failure(ServiceProblem(.hostLimit))]; let d = c.add(offer(link)), e = c.add(offer(link)); for x in [d, e] { c.begin(x); try await until { x.status == .failed }; XCTAssertEqual(x.record.error, .service("Real-Debrid has reached its limit for this site today.")) }
        XCTAssertEqual(first.calls.filter { $0.hasPrefix("open") }.count, 4)
    }

    func testATorrentGoesOnAfterARestart() async throws {
        let server = try MiniServer(size: 500_000), c = try await center([.realDebrid])
        first.toTorrent = [.success(.working(ticket: "t1", .init(stage: .queued, pause: 0.1)))]
        let d = c.add(offer(magnet)); c.begin(d)
        try await until { d.live.isElsewhere && self.first.calls.filter { $0 == "look t1" }.count > 1 }
        await withCheckedContinuation { done in c.shutDown { done.resume() } }
        first.toTorrent = [.success(.ready(ticket: "t1", [remote("One.mkv", "5", 500_000)]))]; first.addresses = [server.url]
        let again = try await center([.realDebrid]), e = try XCTUnwrap(again.downloads.first)
        try await until { e.status == .finished && e.record.ready == nil }
        XCTAssertEqual(e.record.name, "One.mkv", "one file goes by its own name"); XCTAssertEqual(try Data(contentsOf: file("One.mkv")), server.body); XCTAssertEqual(first.calls.filter { $0 == "add magnet" }.count, 1, "added twice")
    }

    func testWhatAServiceHasPackedIsTakenAsItIs() async throws {
        let server = try MiniServer(size: 300_000), c = try await center([.realDebrid]), all = [remote("Rain songs/a.mp3", "1"), remote("Rain songs/b.mp3", "2"), remote("Rain songs/c.mp3", "3")]; first.addresses = [server.url]
        first.toTorrent = [.success(.choice(ticket: "t1", all)), .success(.ready(ticket: "t1", [remote("Rain songs.rar", "9")]))]
        let d = c.add(offer(magnet), provisional: true); c.begin(d); try await until { d.contents.count == 3 }
        c.confirm(d, name: d.record.name, folder: home.appendingPathComponent("Downloads"), later: false, files: ["Rain songs/a.mp3", "Rain songs/c.mp3"]); try await until { d.status == .finished && d.record.ready == nil }
        XCTAssertEqual(d.record.name, "Rain songs.rar"); XCTAssertEqual(try Data(contentsOf: file("Rain songs.rar")), server.body)
        // A name that the user has given stays, but has to have the right ending.
        first.toTorrent = [.success(.ready(ticket: "t1", [remote("Rain songs/a.mp3", "1"), remote("Rain songs/b.mp3", "2")]))]; let e = c.add(offer(magnet), provisional: true); c.begin(e); try await until { e.contents.count == 2 }
        c.confirm(e, name: "My song", folder: home.appendingPathComponent("Downloads"), later: false, files: ["Rain songs/b.mp3"]); try await until { e.status == .finished && e.record.ready == nil }; XCTAssertEqual(e.record.name, "My song.mp3")
    }

    /// If Real-Debrid has fewer links than there are files, nobody knows in which folders they were, and of some not even what they are called. It was told what to fetch, so it is what
    /// the user has chosen.
    func testWhatWasChosenArrivesWhateverItIsCalledThen() async throws {
        let server = try MiniServer(size: 200_000), c = try await center([.realDebrid]); first.addresses = [server.url]
        let all = [remote("Rain songs/Side A/1.mp3", "1"), remote("Rain songs/Side B/2.mp3", "2"), remote("Rain songs/3.mp3", "3"), remote("Rain songs/4.mp3", "4"), remote("Rain songs/cover.jpg", "5")]
        let links = [remote("Rain songs/3.mp3", "a"), remote("Rain songs/2.mp3", "b"), RemoteFile(id: "c", path: "Rain songs/Rain songs (3)", size: nil, ticket: "t1", isNamed: false)]
        first.toTorrent = [.success(.choice(ticket: "t1", all)), .success(.ready(ticket: "t1", links))]
        let d = c.add(offer(magnet), provisional: true); c.begin(d); try await until { d.contents.count == 5 }
        c.confirm(d, name: d.record.name, folder: home.appendingPathComponent("Downloads"), later: false, files: all.dropLast().map(\.path)); try await until { d.status == .finished && d.record.ready == nil }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: d.record.file.path).sorted(), ["2.mp3", "3.mp3", "Rain songs (3)"])
    }

    /// Somebody has thrown the key out of their keychain. They should hear about that, and not that nobody can do it.
    func testAKeyThatIsNotThere() async throws {
        let c = try await center([.realDebrid]); c.serviceKey = { _ in nil }
        for url in [magnet, link] {
            let d = c.add(offer(url)); c.begin(d); try await until { d.status == .failed }
            XCTAssertEqual(d.record.error, .service("Real-Debrid: There is no key for it in your keychain any more. Enter it again."))
        }
        XCTAssertEqual(first.calls, [])
        // It is there, but the user has told macOS not to give it out. Whoever else can do it does it.
        c.serviceKey = { _ in throw CocoaError(.userCancelled) }
        let d = c.add(offer(magnet)); c.begin(d); try await until { d.status == .failed }
        XCTAssertEqual(d.record.error, .service("Real-Debrid: macOS didn’t let Downpour read its key. Choose “Always Allow” when it asks."))
        let server = try MiniServer(size: 100_000), both = try await center(); (second.toLink, second.addresses) = ([.success(.ready(ticket: "", [remote("A.zip")]))], [server.url])
        both.serviceKey = { id in if id == .realDebrid { throw CocoaError(.userCancelled) }; return "key" }
        let e = both.add(offer(link)); both.begin(e); try await until { [.finished, .failed].contains(e.status) && e.record.ready == nil }; XCTAssertEqual(e.status, .finished, "\(String(describing: e.record.error))")
    }

    func testATorrentFileBecomesWhatItHolds() async throws {
        let server = try MiniServer(size: 200_000), torrent = Data("d8:announce3:abce".utf8), c = try await center([.realDebrid])
        first.toTorrent = [.success(.ready(ticket: "t1", [remote("Two/a.txt", "1", 200_000), remote("Two/b.txt", "2", 200_000)]))]; first.addresses = [server.url]
        let d = c.add(.init(request: RequestSpec(url: URL(string: "https://tracker.test/two.torrent")!), torrent: torrent)); c.begin(d)
        try await until { d.status == .finished && d.record.ready == nil }
        XCTAssertEqual(first.calls.first, "add file \(torrent.count)"); XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: d.record.file.path).sorted(), ["a.txt", "b.txt"])
    }

    func testWhatNobodyCanDo() async throws {
        let c = try await center([.realDebrid]); first.toLink = [.failure(ServiceProblem(.premium))]
        // The host is only made up, so the ordinary way leads nowhere either. Then the service's reason says more.
        let d = c.add(offer(link)); c.begin(d)
        try await until { d.status == .failed }
        XCTAssertEqual(d.record.error, .service("This Real-Debrid account isn’t premium, or not any more.")); XCTAssertEqual(c.desk.resting(for: link)[.realDebrid]?.kind, .premium)
        let again = c.add(offer(link)); c.begin(again); try await until { again.status == .failed }; XCTAssertEqual(first.calls.count, 1, "asked again in vain"); XCTAssertEqual(again.record.error, d.record.error)
        first.toLink = [.failure(ServiceProblem(.password)), .success(.ready(ticket: "", [remote("Locked.zip")]))]
        c.servicesChanged(); let e = c.add(offer(link)); c.begin(e); try await until { e.status == .failed }; XCTAssertEqual(e.record.error, .passwordRequired)
        let server = try MiniServer(size: 100_000); first.addresses = [server.url]; c.unlock(e, password: "rain"); try await until { e.status == .finished }; XCTAssertTrue(first.calls.contains("open /file/abc123 rain"))
        let none = try await center([]), m = none.add(offer(magnet)); none.begin(m)
        try await until { m.status == .failed }
        guard case .service(let why)? = m.record.error else { return XCTFail("\(String(describing: m.record.error))") }
        XCTAssertTrue(why.contains("Torrents need a link service"), why)
    }

    func testWhatIsWorthDownloadingOfWhatWasCopied() async throws {
        let c = try await center()
        func copied(_ text: String?, _ html: String? = nil) -> [String] { Links.copied(text: text, html: html.map { Data($0.utf8) }, settings: c.settings, desk: c.desk).map(\.url.absoluteString) }
        XCTAssertEqual(copied("https://example.org/news"), []); XCTAssertEqual(copied("see https://example.org/a.zip, and https://hoster.test/file/x1."), ["https://example.org/a.zip", "https://hoster.test/file/x1"])
        XCTAssertEqual(copied("https://example.org/index.html"), []); XCTAssertEqual(copied("https://example.org/photo.jpg"), [], "mostly copied to be passed on"); XCTAssertEqual(copied(magnet.absoluteString).count, 1)
        let html = "<meta charset='utf-8'><p>Two <a href=\"https://hoster.test/file/a1#key\">first</a> <img src=\"https://example.org/i.png\"> <a href=\"/relative.zip\">x</a> <a href='https://example.org/b.mp4'>film</a> <a href=\"magnet:?xt=urn:btih:00&amp;dn=Fog\">m</a>"
        XCTAssertEqual(copied("Two first film m", html), ["https://hoster.test/file/a1#key", "https://example.org/b.mp4", "magnet:?xt=urn:btih:00&dn=Fog"])
        XCTAssertEqual(Links.Copied(url: magnet).name, "Rain songs"); XCTAssertEqual(Links.Copied(url: link, text: "Part 1").name, "Part 1")
    }
}
